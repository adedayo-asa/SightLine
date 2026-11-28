import SwiftUI

@MainActor
@Observable
final class AppModel {
    enum Mode: String, CaseIterable { case scan, compare }

    var serverURL: String = UserDefaults.standard.string(forKey: "serverURL") ?? "http://172.20.10.2:8000" {
        didSet { UserDefaults.standard.set(serverURL, forKey: "serverURL") }
    }
    var token: String = UserDefaults.standard.string(forKey: "token") ?? "" {
        didSet { UserDefaults.standard.set(token, forKey: "token") }
    }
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

    func analyze(_ image: UIImage) async {
        guard !busy else { return }
        busy = true
        error = nil
        photo = image
        defer { busy = false }

        let start = Date()
        do {
            let res = try await API.analyze(image: image, mode: mode.rawValue, server: serverURL, token: token)
            report = res.uiData
            timings = res.timingsMs
            roundTripMs = Int(Date().timeIntervalSince(start) * 1000)
            speaker.play(base64: res.audioBase64, fallbackText: res.uiData.spokenResponse)
            // After a first scan, the next photo is naturally a "how did I do" check.
            if mode == .scan, !res.uiData.clutterItems.isEmpty { mode = .compare }
        } catch {
            self.error = "Couldn't reach the server at \(serverURL). \(error.localizedDescription)"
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

    func reset() async {
        report = nil
        photo = nil
        timings = [:]
        roundTripMs = nil
        mode = .scan
        await API.reset(server: serverURL, token: token)
    }
}
