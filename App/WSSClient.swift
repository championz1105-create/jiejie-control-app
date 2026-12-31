import Combine
import Foundation
import Network

/// WSS client to our own cloud endpoint only (host locked in
/// LockedHosts; a changed URL field cannot redirect the token or
/// frames). Optional bearer token is read from the Keychain.
///
/// Reliability (v7):
/// - `connected` is only true after the WebSocket handshake actually
///   opens (delegate didOpen), never optimistically on connect().
/// - Ping uses a once-guard + 7s pong timeout: iOS 27 can call the
///   sendPing handler twice on a dying socket (double-resume crash)
///   or never (half-open socket never detected). Both are handled.
/// - Reconnect backoff has jitter, resets only after 30s stable, and
///   NWPathMonitor reconnects immediately on network change.
/// - Frames are binary, one unacked at a time; a newer frame replaces
///   any unsent older one (latest-frame-wins, no stale queue). The
///   dedupe fingerprint is committed only on cloud ack.
/// - Adaptive quality from ack RTT: slow link -> smaller/softer
///   frames; static screen -> one sharp settle frame, then silence.
/// Manual disconnect / both gates off / 全部停下 stop reconnecting
/// immediately. Reconnecting never turns a gate on.
@MainActor
final class WSSClient: NSObject, ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var statusLine = "未连接"
    @Published private(set) var lastPingRttMs: Int?
    @Published private(set) var frameAckRttMs: Int?
    @Published private(set) var reconnects = 0
    @Published private(set) var framesPushed = 0
    @Published private(set) var framesDroppedStale = 0

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var receiveTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var inFlight: [String: Task<Void, Never>] = [:]
    private let executor: CommandExecutor
    private let gates: Gates
    private let device: DeviceController

    private var lastURL: URL?
    private var generation = 0
    private var reconnectCap: Double = 1
    private var connectedAt: Date?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?

    // Frame backpressure state.
    private var frameSeq = 0
    private var unackedSeq: Int?
    private var unackedSince: Date?
    private var pendingFrame: SharingFrame?
    private var lastFrameSentAt: Date?
    private var lastChangeAt = Date()
    private var sharpSettled = true

    init(executor: CommandExecutor, gates: Gates, device: DeviceController) {
        self.executor = executor
        self.gates = gates
        self.device = device
        super.init()
        startPathMonitor()
    }

    private func stateEvent(_ type: String, sharing: Bool? = nil,
                            control: Bool? = nil, protocol proto: Int? = nil) -> StateEvent {
        StateEvent(type: type, sharing: sharing ?? gates.sharingOn,
                   control: control ?? gates.controlOn, protocol: proto,
                   diagnostics: device.diagnostics,
                   frameAckRttMs: frameAckRttMs, reconnects: reconnects)
    }

    func connect(to url: URL) {
        guard url.scheme == "wss", url.host == LockedHosts.cloud,
              url.path == "/jiejie" else {
            statusLine = "云端地址锁死了，只能连我们自己的"
            return
        }
        lastURL = url
        reconnectCap = 1
        openSocket(to: url)
    }

    /// Gate turned on: connect if we have a locked URL and are not
    /// already connected/connecting. Never opens a gate by itself.
    func connectIfNeeded() {
        guard !connected, !connecting else { return }
        let url = lastURL ?? URL(string: LockedHosts.cloudURL)!
        connect(to: url)
    }

    private func openSocket(to url: URL) {
        teardownSocket()
        generation += 1
        let gen = generation
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if let tokenData = KeychainStore.load(.wssToken),
           let token = String(data: tokenData, encoding: .utf8), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: self,
                                 delegateQueue: .main)
        self.session = session
        let ws = session.webSocketTask(with: request)
        task = ws
        connected = false
        connecting = true
        statusLine = "连云端中…"
        ws.resume()
        receiveTask = Task { [weak self] in await self?.receiveLoop(generation: gen) }
        startFramePusher(generation: gen)
        startPing(generation: gen)
        // Handshake watchdog: a socket that never opens is not
        // "connected"; fail it into the reconnect path.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, gen == self.generation, self.connecting,
                  !self.connected else { return }
            self.teardownSocket()
            self.scheduleReconnect(generation: gen)
        }
    }

    private func scheduleReconnect(generation gen: Int) {
        connected = false
        connecting = false
        connectedAt = nil
        guard gen == generation, let url = lastURL, gates.anyOn else {
            if lastURL != nil { statusLine = "连接断了" }
            return
        }
        // Full jitter in [cap/2, cap]: fixed delays would reconnect
        // in lockstep after a cloud restart.
        let delay = reconnectCap / 2 + Double.random(in: 0...(reconnectCap / 2))
        reconnectCap = min(reconnectCap * 2, 15)
        reconnects += 1
        statusLine = "连接断了，\(String(format: "%.1f", delay)) 秒后重连"
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled,
                  gen == self.generation, self.gates.anyOn,
                  self.lastURL == url else { return }
            self.openSocket(to: url)
        }
    }

    private func noteStableIfNeeded() {
        if let connectedAt, Date().timeIntervalSince(connectedAt) >= 30 {
            reconnectCap = 1
        }
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status)|\(path.availableInterfaces.map { "\($0.type)" }.joined(separator: ","))"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let changed = self.lastPathSignature != nil
                    && self.lastPathSignature != signature
                self.lastPathSignature = signature
                guard changed, path.status == .satisfied,
                      self.gates.anyOn, self.lastURL != nil else { return }
                // Network switched (Wi-Fi <-> cellular): don't wait
                // for a ping to notice; reconnect now.
                self.reconnectTask?.cancel()
                if let url = self.lastURL { self.openSocket(to: url) }
            }
        }
        monitor.start(queue: DispatchQueue(label: "jiejie.pathmonitor"))
    }

    /// 15s ping with once-guard + 7s timeout race (see header).
    private func startPing(generation gen: Int) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, gen == self.generation, let ws = self.task,
                      self.connected else { continue }
                let started = Date()
                let ok = await Self.pingOnce(ws, timeoutSeconds: 7)
                guard gen == self.generation else { return }
                if ok {
                    self.lastPingRttMs = Int(Date().timeIntervalSince(started) * 1000)
                    self.noteStableIfNeeded()
                } else {
                    self.teardownSocket()
                    self.scheduleReconnect(generation: gen)
                    return
                }
            }
        }
    }

    private nonisolated static func pingOnce(
        _ ws: URLSessionWebSocketTask, timeoutSeconds: Double
    ) async -> Bool {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private var cont: CheckedContinuation<Bool, Never>?
            func install(_ c: CheckedContinuation<Bool, Never>) {
                lock.lock(); cont = c; lock.unlock()
            }
            func finish(_ value: Bool) {
                lock.lock()
                guard !done else { lock.unlock(); return }
                done = true
                let c = cont; cont = nil
                lock.unlock()
                c?.resume(returning: value)
            }
        }
        let once = Once()
        return await withCheckedContinuation { cont in
            once.install(cont)
            ws.sendPing { error in once.finish(error == nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                once.finish(false)
            }
        }
    }

    /// Adaptive frame pusher with ack backpressure.
    private func startFramePusher(generation gen: Int) {
        frameTask?.cancel()
        frameTask = Task { [weak self] in
            var lastDiagnostics = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, gen == self.generation, self.task != nil
                else { return }
                if lastDiagnostics.duration(to: ContinuousClock.now) >= .seconds(5) {
                    lastDiagnostics = ContinuousClock.now
                    if self.connected { self.announceState() }
                }
                guard self.connected, self.gates.sharingOn else { continue }
                // Ack timeout: a lost ack must not wedge the stream.
                if let since = self.unackedSince,
                   Date().timeIntervalSince(since) > 2 {
                    self.unackedSeq = nil
                    self.unackedSince = nil
                }
                guard self.unackedSeq == nil else { continue }
                if let pending = self.pendingFrame {
                    self.pendingFrame = nil
                    self.sendFrame(pending, generation: gen)
                    continue
                }
                // Pace by link quality: fast link ~8fps moving,
                // slow link ~3fps; static screen checked at 2.5fps.
                let rtt = self.frameAckRttMs ?? 120
                let moving = Date().timeIntervalSince(self.lastChangeAt) < 1
                let minInterval = moving ? (rtt > 350 ? 0.32 : 0.12) : 0.4
                if let last = self.lastFrameSentAt,
                   Date().timeIntervalSince(last) < minInterval { continue }
                // Static settle: one sharp frame after motion stops,
                // then dedupe silence.
                let wantSharp = !moving && !self.sharpSettled
                let profile: (scale: Double, quality: Double) =
                    wantSharp ? (0.65, 0.90)
                    : (rtt > 350 ? (0.4, 0.72) : (0.5, 0.84))
                if let frame = await self.executor.nextSharingFrame(
                    scale: profile.scale, quality: profile.quality,
                    force: wantSharp) {
                    guard self.gates.sharingOn, gen == self.generation,
                          self.connected else { continue }
                    if self.unackedSeq != nil {
                        // Newest wins; the older unsent frame is dropped.
                        if self.pendingFrame != nil { self.framesDroppedStale += 1 }
                        self.pendingFrame = frame
                    } else {
                        self.sendFrame(frame, generation: gen)
                    }
                }
            }
        }
    }

    private func sendFrame(_ frame: SharingFrame, generation gen: Int) {
        guard let ws = task, connected, gates.sharingOn else { return }
        frameSeq += 1
        let seq = frameSeq
        let header: [String: Any] = [
            "type": "frame", "seq": seq,
            "foregroundBundleId": frame.foregroundBundleId,
            "payload": "jpeg", "sharp": frame.sharp,
        ]
        guard let data = BinaryEnvelope.encode(header: header, payload: frame.jpeg)
        else { return }
        unackedSeq = seq
        unackedSince = Date()
        lastFrameSentAt = Date()
        if !frame.sharp { lastChangeAt = Date(); sharpSettled = false }
        else { sharpSettled = true }
        pendingCommit[seq] = frame.fingerprint
        ws.send(.data(data)) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                if error != nil {
                    self.pendingCommit.removeValue(forKey: seq)
                    if self.unackedSeq == seq {
                        self.unackedSeq = nil; self.unackedSince = nil
                    }
                    self.teardownSocket()
                    self.scheduleReconnect(generation: gen)
                }
                // Fingerprint commits only when the cloud acks.
            }
        }
    }

    private var pendingCommit: [Int: [UInt8]] = [:]

    private func handleFrameAck(seq: Int) {
        guard unackedSeq == seq else { return }
        if let since = unackedSince {
            frameAckRttMs = Int(Date().timeIntervalSince(since) * 1000)
        }
        unackedSeq = nil
        unackedSince = nil
        framesPushed += 1
        if let print = pendingCommit.removeValue(forKey: seq) {
            executor.commitPushedFingerprint(print)
        }
        noteStableIfNeeded()
    }

    private func teardownSocket() {
        receiveTask?.cancel(); receiveTask = nil
        frameTask?.cancel(); frameTask = nil
        pingTask?.cancel(); pingTask = nil
        for (_, t) in inFlight { t.cancel() }
        inFlight.removeAll()
        unackedSeq = nil; unackedSince = nil
        pendingFrame = nil; pendingCommit.removeAll()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        connected = false
        connecting = false
    }

    func disconnect() {
        generation += 1
        reconnectTask?.cancel(); reconnectTask = nil
        lastURL = nil
        reconnectCap = 1
        teardownSocket()
        if statusLine != "未连接" { statusLine = "已断开" }
    }

    func sharingCut() {
        for (id, t) in inFlight where id.hasPrefix("shot:") {
            t.cancel(); inFlight.removeValue(forKey: id)
        }
        pendingFrame = nil
        send(stateEvent("state", sharing: false))
    }

    func controlCut() {
        for (id, t) in inFlight where id.hasPrefix("cmd:") {
            t.cancel(); inFlight.removeValue(forKey: id)
        }
        send(stateEvent("state", control: false))
    }

    func announceState() {
        if connected { send(stateEvent("state")) }
    }

    private func receiveLoop(generation gen: Int) async {
        while let ws = task, gen == generation, !Task.isCancelled {
            do {
                let message = try await ws.receive()
                guard gen == generation else { return }
                noteStableIfNeeded()
                guard case .string(let text) = message,
                      let data = text.data(using: .utf8) else { continue }
                // Frame ack is not a command.
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["type"] as? String == "frame_ack",
                   let seq = obj["seq"] as? Int {
                    handleFrameAck(seq: seq)
                    continue
                }
                guard let cmd = try? JSONDecoder().decode(CloudCommand.self, from: data)
                else { continue }
                let key = (cmd.type == "screenshot" || cmd.type == "calibrate"
                    ? "shot:" : "cmd:") + cmd.id
                guard inFlight[key] == nil else { continue }
                inFlight[key] = Task { [weak self] in
                    guard let self else { return }
                    let result = await self.executor.execute(cmd)
                    self.inFlight.removeValue(forKey: key)
                    if cmd.type == "screenshot", result.ok, !self.gates.sharingOn { return }
                    guard gen == self.generation, self.connected else { return }
                    self.sendResult(result)
                }
            } catch {
                guard gen == generation, !Task.isCancelled else { return }
                teardownSocket()
                scheduleReconnect(generation: gen)
                return
            }
        }
    }

    private func sendResult(_ result: CommandResult) {
        guard let ws = task, connected else { return }
        if let payload = result.screenshotData {
            var header: [String: Any] = [
                "id": result.id, "type": "result", "ok": result.ok,
                "payload": result.screenshotIsJPEG ? "jpeg" : "png",
                "timingsMs": result.timingsMs,
            ]
            if let fg = result.foregroundBundleId { header["foregroundBundleId"] = fg }
            if let data = BinaryEnvelope.encode(header: header, payload: payload) {
                ws.send(.data(data)) { _ in }
                return
            }
        }
        var obj: [String: Any] = [
            "id": result.id, "type": "result", "ok": result.ok,
            "timingsMs": result.timingsMs,
        ]
        if let e = result.error { obj["error"] = e }
        if let fg = result.foregroundBundleId { obj["foregroundBundleId"] = fg }
        if let d = result.detail { obj["detail"] = d }
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let text = String(data: data, encoding: .utf8) {
            ws.send(.string(text)) { _ in }
        }
    }

    private func send<T: Encodable>(_ value: T) {
        guard let ws = task, connected,
              let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { _ in }
    }
}

extension WSSClient: URLSessionWebSocketDelegate {
    nonisolated func urlSession(_ session: URLSession,
                                webSocketTask: URLSessionWebSocketTask,
                                didOpenWithProtocol protocol: String?) {
        Task { @MainActor [weak self] in
            guard let self, self.task === webSocketTask else { return }
            self.connected = true
            self.connecting = false
            self.connectedAt = Date()
            self.statusLine = "已连接 \(LockedHosts.cloud)"
            self.send(self.stateEvent("hello", protocol: 3))
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                webSocketTask: URLSessionWebSocketTask,
                                didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
                                reason: Data?) {
        Task { @MainActor [weak self] in
            guard let self, self.task === webSocketTask else { return }
            let gen = self.generation
            self.teardownSocket()
            self.scheduleReconnect(generation: gen)
        }
    }
}
