import Combine
import SwiftUI

@main
struct JieJieControlApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let gates = Gates()
    let keepAlive = KeepAlive()
    let bridge = BridgeDeviceController()
    let executor: CommandExecutor
    let wss: WSSClient

    @Published var cloudURLText: String {
        didSet { UserDefaults.standard.set(cloudURLText, forKey: "cloud-url") }
    }
    @Published var stateBoxURLText: String {
        didSet { UserDefaults.standard.set(stateBoxURLText, forKey: StateBoxForeground.urlDefaultsKey) }
    }
    @Published var stateBoxKeyText = ""
    @Published var wssTokenText = ""
    @Published var loopbackOK: Bool?
    @Published var checkingLoopback = false
    @Published var healthForeground: String?
    @Published var healthVerifyAge: Double?
    @Published var healthError: String?

    private var cancellables: Set<AnyCancellable> = []

    init() {
        let executor = CommandExecutor(gates: gates, device: bridge)
        self.executor = executor
        self.wss = WSSClient(executor: executor, gates: gates, device: bridge)
        // Hosts are locked to our own cloud/state box; a stored
        // foreign URL from an older build is replaced, not used.
        let storedCloud = UserDefaults.standard.string(forKey: "cloud-url")
        self.cloudURLText = (storedCloud.flatMap(URL.init(string:))?.host
            == LockedHosts.cloud) ? storedCloud! : LockedHosts.cloudURL
        let storedBox = UserDefaults.standard.string(
            forKey: StateBoxForeground.urlDefaultsKey)
        self.stateBoxURLText = (storedBox.flatMap(URL.init(string:))?.host
            == LockedHosts.stateBox) ? storedBox! : LockedHosts.stateBoxURL
        // Forward nested observable changes so the dots/status refresh.
        gates.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        wss.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Pairing holds keep-alive on its own, so switching to Settings
        // to enter the code does not suspend the pairing broadcast even
        // with both gates off. Released when pairing ends and gates off.
        bridge.onPairingChange = { [weak self] pairing in
            guard let self else { return }
            if pairing { keepAlive.start() }
            else if !gates.anyOn { keepAlive.stop() }
        }
        bridge.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    func setSharing(_ on: Bool) {
        gates.setSharing(on)
        if on {
            // Never upload a frame captured while sharing was off.
            bridge.clearFrame()
            keepAlive.start()
            // 开圈自动连: cloud + phone session, no extra taps.
            wss.connectIfNeeded()
            bridge.connectIfNeeded()
        } else {
            // Cut the picture channel immediately: cancel in-flight
            // screenshots, tell the cloud, drop keep-alive if control
            // is also off, and disconnect entirely if both are off.
            wss.sharingCut()
            bridge.clearFrame()
            if !gates.anyOn && !bridge.isPairing {
                keepAlive.stop()
                wss.disconnect()
                bridge.disconnect()
            }
        }
        wss.announceState()
        objectWillChange.send()
    }

    func setControl(_ on: Bool) {
        gates.setControl(on)
        if on {
            keepAlive.start()
            wss.connectIfNeeded()
            bridge.connectIfNeeded()
        } else {
            // Cut input immediately: cancel in-flight tap/swipe/type/open.
            wss.controlCut()
            if !gates.anyOn && !bridge.isPairing {
                keepAlive.stop()
                wss.disconnect()
                bridge.disconnect()
            }
        }
        wss.announceState()
        objectWillChange.send()
    }

    func stopAll() {
        gates.stopAll()
        wss.sharingCut()
        wss.controlCut()
        bridge.clearFrame()
        keepAlive.stop()
        wss.disconnect()
        bridge.disconnect()
        objectWillChange.send()
    }

    func saveStateBoxKey() {
        let key = stateBoxKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            _ = KeychainStore.save(Data(key.utf8), for: .stateBoxKey)
            stateBoxKeyText = ""
        }
        objectWillChange.send()
    }

    var hasStateBoxKey: Bool { KeychainStore.load(.stateBoxKey) != nil }

    func saveWssToken() {
        let token = wssTokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            _ = KeychainStore.save(Data(token.utf8), for: .wssToken)
            wssTokenText = ""
        }
        objectWillChange.send()
    }

    var hasWssToken: Bool { KeychainStore.load(.wssToken) != nil }

    func connect() {
        guard let url = URL(string: cloudURLText.trimmingCharacters(in: .whitespaces)) else {
            return
        }
        wss.connect(to: url)
    }

    func refreshHealth() {
        Task {
            let h = await StateBoxForeground.health()
            healthForeground = h.bundleId
            healthVerifyAge = h.verifyAgeSeconds
            healthError = h.error
        }
        checkLoopback()
    }

    func checkLoopback() {
        checkingLoopback = true
        Task {
            loopbackOK = await LoopbackProbe.check()
            checkingLoopback = false
        }
    }
}
