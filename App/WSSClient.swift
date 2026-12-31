import Combine
import Foundation

/// WSS client to our own cloud endpoint only. The URL is configurable in
/// the UI and defaults to a non-routable placeholder, so a fresh install
/// connects nowhere. Optional bearer token is read from the Keychain.
///
/// Reliability (v6): a dropped socket reconnects by itself with backoff
/// (1s -> 15s cap) for as long as at least one gate is on, and a 15s
/// WebSocket ping detects a silently dead connection instead of waiting
/// for the next command to fail. Manual disconnect / both gates off /
/// 全部停下 stop reconnecting immediately. Reconnecting never turns a
/// gate on: gates are read fresh on every command and every frame.
@MainActor
final class WSSClient: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var statusLine = "未连接"

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var inFlight: [String: Task<Void, Never>] = [:]
    private let executor: CommandExecutor
    private let gates: Gates
    private let device: DeviceController

    /// Last URL the user connected to; reconnects reuse it. Cleared on
    /// manual disconnect so a stopped client stays stopped.
    private var lastURL: URL?
    /// Bumped on every connect/disconnect so stale receive/ping loops
    /// from a replaced socket cannot touch the new one.
    private var generation = 0
    private var reconnectDelay: Double = 1

    init(executor: CommandExecutor, gates: Gates, device: DeviceController) {
        self.executor = executor
        self.gates = gates
        self.device = device
    }

    private func stateEvent(_ type: String, sharing: Bool? = nil,
                            control: Bool? = nil, protocol proto: Int? = nil) -> StateEvent {
        StateEvent(type: type, sharing: sharing ?? gates.sharingOn,
                   control: control ?? gates.controlOn, protocol: proto,
                   diagnostics: device.diagnostics)
    }

    static var isPlaceholder: (URL) -> Bool = { $0.host == "example.invalid" }

    func connect(to url: URL) {
        guard url.scheme == "wss", !Self.isPlaceholder(url) else {
            statusLine = "先填我们云端的 wss 地址"
            return
        }
        lastURL = url
        reconnectDelay = 1
        openSocket(to: url)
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
        let ws = URLSession.shared.webSocketTask(with: request)
        task = ws
        ws.resume()
        connected = true
        statusLine = "已连接 \(url.host ?? "")"
        send(stateEvent("hello", protocol: 2))
        receiveTask = Task { [weak self] in await self?.receiveLoop(generation: gen) }
        startFramePusher(generation: gen)
        startPing(generation: gen)
    }

    /// Socket dropped (not by us): reconnect with backoff while a gate
    /// is on. In-flight commands are cancelled, never replayed; the
    /// cloud's idempotent result cache answers sister's same-id retry.
    private func scheduleReconnect(generation gen: Int) {
        guard gen == generation, let url = lastURL, gates.anyOn else {
            connected = false
            if lastURL != nil { statusLine = "连接断了" }
            return
        }
        connected = false
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 15)
        statusLine = "连接断了，\(Int(delay)) 秒后重连"
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled,
                  gen == self.generation, self.gates.anyOn,
                  self.lastURL == url else { return }
            self.openSocket(to: url)
        }
    }

    /// 15s WebSocket ping: a half-open socket (Wi-Fi switch, NAT drop)
    /// fails here within ~15s and reconnects, instead of looking
    /// connected until the next command times out.
    private func startPing(generation gen: Int) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, gen == self.generation, let ws = self.task
                else { return }
                let ok = await withCheckedContinuation { cont in
                    ws.sendPing { error in cont.resume(returning: error == nil) }
                }
                guard gen == self.generation else { return }
                if ok {
                    self.reconnectDelay = 1
                } else {
                    self.teardownSocket()
                    self.scheduleReconnect(generation: gen)
                    return
                }
            }
        }
    }

    /// Sharing frames, adaptive rate: ~160ms after a pushed frame
    /// (picture moving, sister may be watching), ~320ms when nothing
    /// changed or sharing is off (static screen costs almost nothing).
    /// Only changed pictures are pushed (static dedupe in the device
    /// layer); the cloud keeps just the newest frame and sister fetches
    /// on demand, so push rate costs bandwidth, not tokens.
    private func startFramePusher(generation gen: Int) {
        frameTask?.cancel()
        frameTask = Task { [weak self] in
            var lastDiagnostics = ContinuousClock.now
            var interval: Double = 0.32
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, gen == self.generation, self.task != nil
                else { return }
                // Diagnostics heartbeat every ~5s: inputReady/ready/
                // frame age, so sister side sees readiness drop/recover.
                if lastDiagnostics.duration(to: ContinuousClock.now) >= .seconds(5) {
                    lastDiagnostics = ContinuousClock.now
                    self.announceState()
                }
                guard self.gates.sharingOn else { interval = 0.32; continue }
                if let frame = await self.executor.nextSharingFrame() {
                    // Re-check the gate after capture: a cut during
                    // capture must not let this frame out.
                    guard self.gates.sharingOn, gen == self.generation
                    else { continue }
                    self.send(frame)
                    interval = 0.16
                } else {
                    interval = 0.32
                }
            }
        }
    }

    private func teardownSocket() {
        receiveTask?.cancel()
        receiveTask = nil
        frameTask?.cancel()
        frameTask = nil
        pingTask?.cancel()
        pingTask = nil
        for (_, t) in inFlight { t.cancel() }
        inFlight.removeAll()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    /// Full disconnect: socket closed, in-flight commands cancelled,
    /// no auto-reconnect. Called when both gates are off and when the
    /// user taps 断开 / 全部停下.
    func disconnect() {
        generation += 1
        reconnectTask?.cancel()
        reconnectTask = nil
        lastURL = nil
        reconnectDelay = 1
        teardownSocket()
        if connected { statusLine = "已断开" }
        connected = false
    }

    /// Sharing switched off: cancel in-flight screenshot work so no frame
    /// can still be uploaded, and tell the cloud the picture channel is cut.
    func sharingCut() {
        for (id, t) in inFlight where id.hasPrefix("shot:") {
            t.cancel()
            inFlight.removeValue(forKey: id)
        }
        send(stateEvent("state", sharing: false))
    }

    /// Control switched off: cancel in-flight input commands so no
    /// tap/swipe/type/open can still land, and tell the cloud.
    func controlCut() {
        for (id, t) in inFlight where id.hasPrefix("cmd:") {
            t.cancel()
            inFlight.removeValue(forKey: id)
        }
        send(stateEvent("state", control: false))
    }

    func announceState() {
        send(stateEvent("state"))
    }

    private func receiveLoop(generation gen: Int) async {
        while let ws = task, gen == generation, !Task.isCancelled {
            do {
                let message = try await ws.receive()
                guard gen == generation else { return }
                reconnectDelay = 1
                guard case .string(let text) = message,
                      let data = text.data(using: .utf8),
                      let cmd = try? JSONDecoder().decode(CloudCommand.self, from: data)
                else { continue }
                let key = (cmd.type == "screenshot" || cmd.type == "calibrate"
                    ? "shot:" : "cmd:") + cmd.id
                // Duplicate id already running: never execute twice.
                guard inFlight[key] == nil else { continue }
                inFlight[key] = Task { [weak self] in
                    guard let self else { return }
                    let result = await self.executor.execute(cmd)
                    self.inFlight.removeValue(forKey: key)
                    // A screenshot result must not go out if sharing was
                    // cut while it was being produced.
                    if cmd.type == "screenshot", result.ok, !self.gates.sharingOn { return }
                    guard gen == self.generation else { return }
                    self.send(result)
                }
            } catch {
                guard gen == generation, !Task.isCancelled else { return }
                teardownSocket()
                scheduleReconnect(generation: gen)
                return
            }
        }
    }

    private func send<T: Encodable>(_ value: T) {
        guard let ws = task, let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { _ in }
    }
}
