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

    init() {
        Glasses.configure() // must run before any other toolkit call
        glasses = Glasses()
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
                                            server: serverURL, token: token)
            report = res.uiData
            if !res.uiData.clutterItems.isEmpty || !res.uiData.clearedItems.isEmpty {
                lastClutter = res.uiData.clutterItems
            }
            timings = res.timingsMs
            roundTripMs = Int(Date().timeIntervalSince(start) * 1000)
            Log.d("analyze done in \(roundTripMs ?? -1) ms")
            speaker.play(base64: res.audioBase64, fallbackText: res.uiData.spokenResponse)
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
