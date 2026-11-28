import SwiftUI

@MainActor
@Observable
final class AppModel {
    enum Mode: String, CaseIterable { case scan, compare }

    /// Optional overrides for testing against the laptop server (start.sh). Empty means use the built-in cloud backend.
    var customServerURL: String = UserDefaults.standard.string(forKey: "customServerURL") ?? "" {
        didSet { UserDefaults.standard.set(customServerURL, forKey: "customServerURL") }
    }
    var customToken: String = UserDefaults.standard.string(forKey: "customToken") ?? "" {
        didSet { UserDefaults.standard.set(customToken, forKey: "customToken") }
    }
    var serverURL: String { API.clean(customServerURL).isEmpty ? Config.serverURL : customServerURL }
    var token: String { API.clean(customServerURL).isEmpty ? Config.appKey : customToken }
    var usingCloud: Bool { API.clean(customServerURL).isEmpty }
    private var lastClutter: [String] = []
    var mode: Mode = .scan
    var photo: UIImage?
    var report: Report?
    var timings: [String: Int] = [:]
    var roundTripMs: Int?
    var busy = false
    var error: String?
    var watching = false

    private let speaker = Speaker()
    private var watcher: PhotoWatcher?
    /// Live connection to the Meta glasses camera (Wearables Device Access Toolkit).
    let glasses: Glasses
    /// Spoken conversation with Michael, the SightLine agent.
    let talk = Talk()
    /// Listens for "Michael" while no conversation is running.
    let wake = WakeWord()
    /// When the glasses connect: go live and have Michael ask what we're cleaning.
    var autoStart: Bool = UserDefaults.standard.object(forKey: "autoStart") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoStart, forKey: "autoStart") }
    }
    /// Listen for "Michael" while SightLine is open.
    var wakeWordOn: Bool = UserDefaults.standard.object(forKey: "wakeWordOn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(wakeWordOn, forKey: "wakeWordOn"); if wakeWordOn { wake.start() } else { wake.stop() } }
    }
    /// Michael notices progress by himself while you tidy (real-time awareness).
    var watchProgress: Bool = UserDefaults.standard.object(forKey: "watchProgress") as? Bool ?? true {
        didSet { UserDefaults.standard.set(watchProgress, forKey: "watchProgress") }
    }
    /// What the user calls their assistant. It's the wake word, the name in greetings and every label.
    var assistantName: String = AppModel.cleanName(UserDefaults.standard.string(forKey: "assistantName") ?? "") ?? "Michael" {
        didSet {
            UserDefaults.standard.set(assistantName, forKey: "assistantName")
            wake.name = assistantName
        }
    }
    /// One word, letters only, 2-14 characters: what works reliably as a wake word. Nil if unusable.
    static func cleanName(_ raw: String) -> String? {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").first.map(String.init) ?? ""
        let letters = word.filter { $0.isLetter || $0 == "-" || $0 == "'" }
        guard (2...14).contains(letters.count) else { return nil }
        return letters.prefix(1).uppercased() + letters.dropFirst()
    }
    static let suggestedNames = ["Michael", "Ava", "Nova", "Leo", "Sage", "Iris"]

    /// The assistant's voice and speaking speed, used in conversations and for spoken scan results.
    var voiceID: String = UserDefaults.standard.string(forKey: "voiceID") ?? VoiceOption.fallback.id {
        didSet { UserDefaults.standard.set(voiceID, forKey: "voiceID") }
    }
    var voiceSpeed: Double = UserDefaults.standard.object(forKey: "voiceSpeed") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(voiceSpeed, forKey: "voiceSpeed") }
    }
    @ObservationIgnored private var lastObservation = Date.distantPast
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var lastRemark = ""
    @ObservationIgnored private var autoWentLive = false
    @ObservationIgnored private var greeted = false

    init() {
        Glasses.configure() // must run before any other toolkit call
        glasses = Glasses()
        talk.attach(self)
        talk.onEnded = { [weak self] in
            guard let self, self.wakeWordOn else { return }
            self.wake.start() // back to listening for "Michael"
        }
        wake.name = assistantName
        wake.onWake = { [weak self] rest in self?.startConversation(firstQuestion: rest) }
        glasses.onPhaseChange = { [weak self] phase in self?.glassesChanged(phase) }
        glasses.onSettledOnNewView = { [weak self] in Task { await self?.observeIfUseful() } }
        if wakeWordOn { wake.start() }
    }

    /// Start talking to Michael (from the button, the wake word, or the glasses connecting).
    /// Turns the camera on too, so he can see.
    func startConversation(firstQuestion: String?) {
        wake.stop() // free the microphone for the conversation
        if glasses.phase == .ready { glasses.goLive() }
        talk.start(firstQuestion: firstQuestion)
    }

    /// Real-time awareness: the wearer settled on a new view during a conversation, after a scan.
    /// Ask the cloud whether anything flagged has been tidied; if so, update the cards and let Michael say it.
    /// At most one check every 15 s, never while someone is talking or a scan is running.
    private func observeIfUseful() async {
        guard watchProgress, talk.canInterject, !busy, !observing, !lastClutter.isEmpty,
              Date().timeIntervalSince(lastObservation) > 15,
              let frame = glasses.latestFrame else { return }
        observing = true
        lastObservation = Date()
        defer { observing = false }
        do {
            let o = try await API.observe(image: frame, flagged: lastClutter, lastRemark: lastRemark,
                                          server: serverURL, token: token)
            Log.d("observe: notable=\(o.notable) cleared=\(o.cleared) in \(o.ms ?? -1) ms")
            guard o.notable, !o.say.isEmpty else { return }
            lastRemark = o.say
            if !o.cleared.isEmpty, var r = report {
                r.clearedItems += o.cleared.filter { !r.clearedItems.contains($0) }
                r.clutterItems.removeAll { o.cleared.contains($0) }
                report = r
                lastClutter.removeAll { o.cleared.contains($0) }
            }
            talk.cameraNoticed(o.say)
        } catch {
            Log.d("observe failed: \(error)")
        }
    }

    /// Play a short sample in a voice (Settings preview).
    func previewVoice(_ id: String) async {
        let audio = try? await API.speakPreview(voice: id, speed: voiceSpeed,
                                                text: "Hi, I'm \(assistantName). What are we cleaning today?",
                                                server: serverURL, token: token)
        speaker.play(base64: audio, fallbackText: "Hi, I'm \(assistantName). What are we cleaning today?")
    }

    /// The scripted opening: glasses connect -> go live -> Michael asks what we're cleaning.
    /// Once per app launch, so pressing Stop doesn't make it start again on its own.
    private func glassesChanged(_ phase: Glasses.Phase) {
        guard autoStart else { return }
        switch phase {
        case .ready where !autoWentLive:
            autoWentLive = true
            glasses.goLive()
        case .live where !greeted && !talk.active:
            greeted = true
            startConversation(firstQuestion: nil)
        default:
            break
        }
    }

    /// What the user is looking at for the agent: a fresh glasses photo if live, else the last photo.
    private func currentView() async -> UIImage? {
        if glasses.phase == .live { return await glasses.capture() }
        return photo
    }

    /// The agent's look tool.
    func lookForAgent(_ question: String) async throws -> String {
        glasses.markChecked()
        guard let image = await currentView() else {
            throw ClientToolErrorText.noView
        }
        photo = image
        return try await API.look(image: image, question: question, server: serverURL, token: token)
    }

    /// The agent's scan_room tool: run the scan (cards update on screen) and describe it for the agent to say.
    func scanForAgent(progress: Bool) async throws -> String {
        guard let image = await currentView() else { throw ClientToolErrorText.noView }
        glasses.markChecked()
        mode = progress && canCheckProgress ? .compare : .scan
        await analyze(image)
        guard let r = report else { throw ClientToolErrorText.failed }
        var parts = ["Summary to say: \(r.spokenResponse)"]
        if !r.clearedItems.isEmpty { parts.append("Cleared: \(r.clearedItems.joined(separator: "; "))") }
        if !r.clutterItems.isEmpty { parts.append("Still to do: \(r.clutterItems.joined(separator: "; "))") }
        if !r.quickActions.isEmpty { parts.append("Actions: \(r.quickActions.joined(separator: "; "))") }
        if !r.scentProfile.isEmpty { parts.append("Scent: \(r.scentProfile)") }
        return parts.joined(separator: "\n")
    }

    /// Scan whatever the glasses are looking at right now: a full-quality still if possible, else the latest frame.
    /// Anything Reset would clear; when false the button is greyed out so a tap never seems to do nothing.
    var hasSomethingToReset: Bool { report != nil || photo != nil || !lastClutter.isEmpty || !timings.isEmpty }
    /// Briefly true after Reset, to show a "Cleared" confirmation.
    var justReset = false

    /// Whether there is an earlier scan to compare against ("Check progress").
    var canCheckProgress: Bool { !lastClutter.isEmpty }

    func scanLive(_ mode: Mode) async {
        Log.d("scanLive \(mode) busy=\(busy) phase=\(glasses.phase)")
        self.mode = mode
        guard let image = await glasses.capture() else {
            error = "No picture from the glasses yet. Make sure they're on and live."
            return
        }
        await analyze(image)
        if let ms = glasses.lastCapture?.ms { timings["capture"] = ms }
    }

    /// The newest photo that arrived while a scan was running; analyzed as soon as that scan finishes.
    private var pending: UIImage?

    func analyze(_ image: UIImage) async {
        Log.d("analyze start busy=\(busy)")
        guard !busy else {
            pending = image  // keep only the latest: it's the freshest view of the room
            return
        }
        busy = true
        error = nil
        photo = image
        defer {
            busy = false
            if let next = pending {
                pending = nil
                Task { await analyze(next) }
            }
        }

        let start = Date()
        do {
            let res = try await API.analyze(image: image, mode: mode.rawValue, previous: lastClutter,
                                            voice: voiceID, speed: voiceSpeed,
                                            server: serverURL, token: token)
            report = res.uiData
            if !res.uiData.clutterItems.isEmpty || !res.uiData.clearedItems.isEmpty {
                lastClutter = res.uiData.clutterItems
            }
            timings = res.timingsMs
            roundTripMs = Int(Date().timeIntervalSince(start) * 1000)
            Log.d("analyze done in \(roundTripMs ?? -1) ms")
            // In Talk mode the agent speaks the result itself.
            if !talk.active { speaker.play(base64: res.audioBase64, fallbackText: res.uiData.spokenResponse) }
            // After a first scan, the next photo is naturally a "how did I do" check.
            if mode == .scan, !res.uiData.clutterItems.isEmpty { mode = .compare }
        } catch APIError.badToken where usingCloud {
            // Only a build without ios/Secrets.xcconfig (or a stale key) gets here; there's nothing to fix in Settings.
            self.error = "This build of SightLine is missing its app key. Rebuild with ios/Secrets.xcconfig."
            speaker.say("I can't connect right now.")
        } catch {
            Log.d("analyze failed: \(error)")
            self.error = usingCloud
                ? "Couldn't reach SightLine. Check your internet connection. \(error.localizedDescription)"
                : "Couldn't reach the server at \(serverURL). \(error.localizedDescription)"
            speaker.say("I can't reach the server right now.")
        }
    }

    func setWatching(_ on: Bool) async {
        if on {
            let w = PhotoWatcher { [weak self] image in
                guard let self else { return }
                Task { await self.analyze(image) }
            }
            if await w.start() {
                watcher = w
                watching = true
            } else {
                watching = false
                error = "SightLine needs full photo library access to see photos from the glasses. Change it in Settings > Privacy > Photos."
            }
        } else {
            watcher?.stop()
            watcher = nil
            watching = false
        }
    }

    func reset() {
        Log.d("reset")
        speaker.stop()
        report = nil
        photo = nil
        timings = [:]
        roundTripMs = nil
        error = nil
        mode = .scan
        lastClutter = []
        pending = nil
        glasses.clearLastCapture()
        glasses.error = nil
        let server = serverURL, token = token
        Task { await API.reset(server: server, token: token) } // the cloud keeps no state; this is for the laptop server
        justReset = true
        Task { try? await Task.sleep(for: .seconds(2)); justReset = false }
    }
}

/// Errors the agent's tools report back, phrased for the agent to relay.
enum ClientToolErrorText: LocalizedError {
    case noView, failed, unknownTool(String)
    var errorDescription: String? {
        switch self {
        case .unknownTool(let name): return "SightLine has no tool called \(name)."
        case .noView: return "The glasses camera isn't live and there's no photo yet. Ask the user to tap Go live."
        case .failed: return "The scan didn't come back. Ask the user to try again."
        }
    }
}
