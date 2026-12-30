import AVFoundation
import Foundation

/// Background keep-alive via a silent audio loop (UIBackgroundModes: audio).
/// Started only while at least one gate is on; stopped when both are off,
/// so the app does not linger in the background after 全部停下.
/// iOS can still terminate the app; this is best-effort, not a guarantee.
@MainActor
final class KeepAlive {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private(set) var running = false

    func start() {
        guard !running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0

            let frames: AVAudioFrameCount = 44100
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            buffer.frameLength = frames // all zeros = silence
            player.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)

            try engine.start()
            player.play()
            self.engine = engine
            self.player = player
            running = true
        } catch {
            running = false
        }
    }

    func stop() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
