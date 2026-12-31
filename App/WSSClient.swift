import Combine
import Foundation

/// WSS client to our own cloud endpoint only. The URL is configurable in
/// the UI and defaults to a non-routable placeholder, so a fresh install
/// connects nowhere. Optional bearer token is read from the Keychain.
@MainActor
final class WSSClient: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var statusLine = "未连接"

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var inFlight: [String: Task<Void, Never>] = [:]
    private let executor: CommandExecutor
    private let gates: Gates
    private let device: DeviceController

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
        disconnect()
        guard url.scheme == "wss", !Self.isPlaceholder(url) else {
            statusLine = "先填我们云端的 wss 地址"
            return
        }
        var request = URLRequest(url: url)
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
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        startFramePusher()
    }

    /// Sharing frames: at most 4fps, only while the blue gate is on,
    /// only when the picture changed (static dedupe in the device
    /// layer). The cloud keeps just the newest frame; sister fetches
    /// on demand, so a higher push rate costs bandwidth, not token,
    /// and the newest frame is at most ~250ms behind the screen.
    private func startFramePusher() {
        frameTask?.cancel()
        frameTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.task != nil else { return }
                tick += 1
                // Diagnostics heartbeat every ~5s: inputReady/ready/
                // frame age, so sister side sees readiness drop/recover.
                if tick % 20 == 0 { self.announceState() }
                guard self.gates.sharingOn else { continue }
                if let frame = await self.executor.nextSharingFrame() {
                    // Re-check the gate after capture: a cut during
                    // capture must not let this frame out.
                    guard self.gates.sharingOn else { continue }
                    self.send(frame)
                }
            }
        }
    }

    /// Full disconnect: socket closed, in-flight commands cancelled.
    /// Called when both gates are off and when the user taps 断开.
    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        frameTask?.cancel()
        frameTask = nil
        for (_, t) in inFlight { t.cancel() }
        inFlight.removeAll()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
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

    private func receiveLoop() async {
        while let ws = task, !Task.isCancelled {
            do {
                let message = try await ws.receive()
                guard case .string(let text) = message,
                      let data = text.data(using: .utf8),
                      let cmd = try? JSONDecoder().decode(CloudCommand.self, from: data)
                else { continue }
                let key = (cmd.type == "screenshot" || cmd.type == "calibrate"
                    ? "shot:" : "cmd:") + cmd.id
                inFlight[key] = Task { [weak self] in
                    guard let self else { return }
                    let result = await self.executor.execute(cmd)
                    self.inFlight.removeValue(forKey: key)
                    // A screenshot result must not go out if sharing was
                    // cut while it was being produced.
                    if cmd.type == "screenshot", result.ok, !self.gates.sharingOn { return }
                    self.send(result)
                }
            } catch {
                connected = false
                statusLine = "连接断了"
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
