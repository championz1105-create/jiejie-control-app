import Foundation
import Network

/// Self-test for the external loopback route: listen on an ephemeral port,
/// then connect to 10.7.0.1:<port> and check our own nonce comes back.
/// If an external loopback VPN (sing-box / Clash Mi / WireGuard loopback
/// config) is reflecting 10.7.0.1 to this device, the nonce returns.
/// This app itself contains no tunnel and requests no VPN entitlement.
enum LoopbackProbe {
    static func check(timeoutSeconds: Double = 3) async -> Bool {
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "loopback-probe")
            var finished = false
            func finish(_ ok: Bool, listener: NWListener?, conn: NWConnection?) {
                queue.async {
                    guard !finished else { return }
                    finished = true
                    conn?.cancel()
                    listener?.cancel()
                    continuation.resume(returning: ok)
                }
            }
            do {
                let listener = try NWListener(using: .tcp)
                listener.newConnectionHandler = { inbound in
                    inbound.start(queue: queue)
                    inbound.receive(minimumIncompleteLength: 1, maximumLength: 64) { data, _, _, _ in
                        if let data {
                            inbound.send(content: data, completion: .contentProcessed { _ in })
                        }
                    }
                }
                listener.stateUpdateHandler = { state in
                    guard case .ready = state, let port = listener.port else { return }
                    let conn = NWConnection(host: "10.7.0.1", port: port, using: .tcp)
                    conn.stateUpdateHandler = { cState in
                        switch cState {
                        case .ready:
                            conn.send(content: nonce, completion: .contentProcessed { _ in
                                conn.receive(minimumIncompleteLength: 16, maximumLength: 64) { data, _, _, _ in
                                    finish(data == nonce, listener: listener, conn: conn)
                                }
                            })
                        case .failed, .cancelled:
                            finish(false, listener: listener, conn: conn)
                        default:
                            break
                        }
                    }
                    conn.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                        finish(false, listener: listener, conn: conn)
                    }
                }
                listener.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeoutSeconds + 1) {
                    finish(false, listener: listener, conn: nil)
                }
            } catch {
                continuation.resume(returning: false)
            }
        }
    }
}
