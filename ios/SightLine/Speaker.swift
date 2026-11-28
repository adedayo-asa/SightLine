import AVFoundation

/// Plays the server's MP3 over whatever audio route is active (the glasses, when paired over Bluetooth).
/// Falls back to on-device speech if the server sent no audio, so the user always hears something.
@MainActor
final class Speaker {
    private var player: AVAudioPlayer?
    private let synth = AVSpeechSynthesizer()

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    func play(base64: String?, fallbackText: String) {
        stop()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        if let base64, let data = Data(base64Encoded: base64), let p = try? AVAudioPlayer(data: data) {
            player = p
            p.play()
        } else {
            say(fallbackText)
        }
    }

    func say(_ text: String) {
        let u = AVSpeechUtterance(string: text)
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        synth.speak(u)
    }

    func stop() {
        player?.stop()
        synth.stopSpeaking(at: .immediate)
    }
}
