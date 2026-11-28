import AVFoundation
import Speech
import SwiftUI

/// Listens for the assistant's name (Michael unless the user renamed them) with Apple's on-device speech recognition while SightLine is open, then hands
/// over whatever was said after it ("Michael, where should this go?" -> "where should this go?").
/// Nothing leaves the phone until the wake word is heard. iOS limits one recognition request to about a
/// minute, so the listener restarts itself every 50 s and after every result.
@MainActor
@Observable
final class WakeWord {
    private(set) var listening = false
    private(set) var unavailable: String?
    var onWake: ((String) -> Void)?

    /// The wake word. Changing it restarts listening so the recognizer is primed for the new name.
    var name = "Michael" {
        didSet { if name != oldValue, listening { restart() } }
    }
    /// Words the recognizer may hear for the name (a few known mishearings for the default).
    private var names: [String] {
        let n = name.lowercased()
        let variants: [String: [String]] = ["michael": ["micheal", "michel", "mikael", "mikel"],
                                            "ava": ["eva", "aver"], "leo": ["lio"], "iris": ["irish"]]
        return [n] + (variants[n] ?? [])
    }

    @ObservationIgnored private let engine = AVAudioEngine()
    /// The phone's own language, whose on-device speech model is most likely installed.
    @ObservationIgnored private let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    /// Set when the on-device model can't load (e.g. not downloaded); then Apple's server recognition is used.
    @ObservationIgnored private var useServer = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var restartTimer: Task<Void, Never>?
    @ObservationIgnored private var settleTimer: Task<Void, Never>?
    @ObservationIgnored private var wanted = false

    /// Ask for permissions once and start listening. Safe to call repeatedly.
    func start() {
        wanted = true
        guard !listening else { return }
        Task {
            let speech = await withCheckedContinuation { cont in
                SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
            }
            let mic = await withCheckedContinuation { cont in
                AVAudioApplication.requestRecordPermission { cont.resume(returning: $0) }
            }
            guard speech == .authorized, mic else {
                unavailable = "Allow Speech Recognition and Microphone for SightLine in Settings to use the wake word."
                return
            }
            guard let recognizer, recognizer.isAvailable else {
                unavailable = "Speech recognition isn't available right now."
                return
            }
            unavailable = nil
            if wanted { beginSession() }
        }
    }

    /// Stop listening (Talk is about to use the microphone, or the app is going away).
    func stop() {
        wanted = false
        endSession()
    }

    private func beginSession() {
        guard wanted, !listening, let recognizer else { return }
        do {
            AudioSetup.activate()
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition && !useServer { req.requiresOnDeviceRecognition = true }
            req.taskHint = .search
            req.contextualStrings = [name]
            request = req

            let input = engine.inputNode
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak req] buffer, _ in
                req?.append(buffer)
            }
            engine.prepare()
            try engine.start()
            listening = true

            task = recognizer.recognitionTask(with: req) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let final = result?.isFinal ?? false
                let message = error.map { "\($0.localizedDescription) [\(($0 as NSError).domain) \(($0 as NSError).code)]" }
                Task { @MainActor in self?.handle(text: text, final: final, failure: message) }
            }
            // One request can't run forever; recycle it before iOS ends it.
            restartTimer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(50))
                await MainActor.run { self?.restart() }
            }
            Log.d("wake: listening")
        } catch {
            Log.d("wake: couldn't start: \(error)")
            endSession()
        }
    }

    private func endSession() {
        restartTimer?.cancel(); restartTimer = nil
        settleTimer?.cancel(); settleTimer = nil
        task?.cancel(); task = nil
        request?.endAudio(); request = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        listening = false
    }

    /// Restart, pausing after an error so a recognizer that keeps failing can't spin.
    private func restart(after seconds: Double = 0) {
        endSession()
        guard wanted else { return }
        if seconds == 0 { beginSession(); return }
        restartTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            await MainActor.run { self?.beginSession() }
        }
    }

    private func handle(text: String?, final: Bool, failure: String?) {
        guard listening else { return }
        if let failure {
            failures += 1
            Log.d("wake: recognizer error \(failure) (#\(failures))")
            if failures >= 6 {
                unavailable = "Couldn't start listening for \u{201C}\(name)\u{201D} on this device. Use the Talk button instead."
                stop()
                return
            }
            if failure.contains("kLSRErrorDomain 300"), !useServer {
                useServer = true // on-device model missing: fall back to Apple's speech servers
                Log.d("wake: on-device model unavailable, using server recognition")
            }
        }
        if text != nil { failures = 0 }
        if let text, let rest = afterWakeWord(in: text) {
            // Heard "Michael": wait a moment for the rest of the sentence to finish, then hand it over.
            settleTimer?.cancel()
            settleTimer = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(final ? 0 : 1200))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.fire(rest) }
            }
            if final { fire(rest) }
            return
        }
        if final || failure != nil { restart(after: failure != nil ? 2 : 0) }
    }

    private func fire(_ rest: String) {
        guard listening else { return }
        Log.d("wake: heard \(name), rest=\"\(rest)\"")
        settleTimer?.cancel()
        wanted = false
        endSession()
        onWake?(rest)
    }

    /// The words after "Michael" if it was said (case-insensitive, punctuation ignored); nil otherwise.
    func afterWakeWord(in text: String) -> String? {
        let names = self.names
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        guard let i = words.lastIndex(where: { names.contains($0) }) else { return nil }
        let original = text.split(separator: " ").map(String.init)
        let restCount = words.count - i - 1
        let rest = original.suffix(restCount).joined(separator: " ")
        return rest.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }
}

/// One audio setup for everything (wake word, Talk, scan replies): play-and-record through the glasses'
/// Bluetooth headset profile, so switching between listening and speaking never reroutes or cuts audio.
enum AudioSetup {
    static func activate(voiceChat: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: voiceChat ? .voiceChat : .default,
                                 options: [.allowBluetoothHFP, .defaultToSpeaker])
        try? session.setActive(true)
    }
}
