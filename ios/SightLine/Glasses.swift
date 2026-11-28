import MWDATCamera
import MWDATCore
import MWDATMockDevice
import SwiftUI

/// Live connection to Meta glasses through the Wearables Device Access Toolkit:
/// register SightLine with the Meta AI app, open a device session, and stream the glasses camera.
/// The latest frame is kept so a scan (or, later, the voice agent) can look at what the user sees right now.
@MainActor
@Observable
final class Glasses {
    enum Phase: Equatable {
        case notRegistered      // SightLine isn't linked to the Meta AI app yet
        case registering
        case noGlasses          // registered, but no glasses are connected and awake
        case ready              // glasses available, not streaming
        case connecting
        case live               // frames are flowing
        case paused             // the glasses paused the stream (e.g. a tap on the touchpad)
    }

    /// Bluetooth bandwidth is fixed, so fewer frames per second means each frame gets more detail.
    enum Quality: String, CaseIterable, Identifiable {
        case smooth, balanced, sharp, still
        var id: String { rawValue }
        var short: String {
            switch self {
            case .smooth: return "Smooth"
            case .balanced: return "Balanced"
            case .sharp: return "Sharp"
            case .still: return "Max"
            }
        }
        var label: String {
            switch self {
            case .smooth: return "Smooth (15 fps)"
            case .balanced: return "Balanced (7 fps)"
            case .sharp: return "Sharp (7 fps, HD)"
            case .still: return "Max detail (2 fps, HD)"
            }
        }
        var resolution: StreamingResolution {
            switch self {
            case .smooth, .balanced: return .medium
            case .sharp, .still: return .high
            }
        }
        var fps: UInt {
            switch self {
            case .smooth: return 15
            case .balanced, .sharp: return 7
            case .still: return 2
            }
        }
    }

    /// What the most recent scan actually sent: a full photo from the glasses, or a stream frame as a fallback.
    struct CaptureInfo: Equatable {
        var kind: String
        var ms: Int
        var size: CGSize
    }

    private(set) var phase: Phase = .notRegistered
    private(set) var latestFrame: UIImage?
    /// Frames actually received per second over the last 2 seconds (the SDK lowers it when bandwidth is short).
    private(set) var measuredFPS: Double = 0
    private(set) var lastCapture: CaptureInfo?
    var quality: Quality = Quality(rawValue: UserDefaults.standard.string(forKey: "glassesQuality") ?? "") ?? .sharp {
        didSet {
            UserDefaults.standard.set(quality.rawValue, forKey: "glassesQuality")
            if quality != oldValue, camera != nil { restartCamera() }
        }
    }
    private(set) var deviceName: String?
    private(set) var usingMock = false
    var error: String?

    @ObservationIgnored private let wearables = Wearables.shared
    /// Created up front so it is already tracking devices when the user taps Go live.
    @ObservationIgnored private let selector: AutoDeviceSelector
    @ObservationIgnored private var session: DeviceSession?
    @ObservationIgnored private var camera: MWDATCamera.Camera?
    @ObservationIgnored private var sessionTokens = ListenerTokenBag()
    @ObservationIgnored private var streamTokens = ListenerTokenBag()
    @ObservationIgnored private var registration: RegistrationState = .unavailable
    @ObservationIgnored private var devices: [DeviceIdentifier] = []
    @ObservationIgnored private var photoWaiter: CheckedContinuation<UIImage?, Never>?
    @ObservationIgnored private var frameTimes: [Date] = []

    static func configure() {
        do { try Wearables.configure() } catch { print("Wearables configure failed: \(error)") }
    }

    init() {
        selector = AutoDeviceSelector(wearables: Wearables.shared)
        registration = wearables.registrationState
        devices = wearables.devices
        recomputePhase()
        Task { [weak self] in
            guard let stream = self?.wearables.registrationStateStream() else { return }
            for await state in stream {
                self?.registration = state
                self?.recomputePhase()
            }
        }
        Task { [weak self] in
            guard let stream = self?.wearables.devicesStream() else { return }
            for await ids in stream {
                guard let self else { return }
                self.devices = ids
                self.deviceName = ids.first.flatMap { self.wearables.deviceForIdentifier($0)?.nameOrId() }
                self.recomputePhase()
            }
        }
    }

    // MARK: - Registration

    /// Opens the Meta AI app so the user can allow SightLine; Meta AI calls back via sightline://.
    func register() {
        guard registration != .registering else { return }
        Task {
            do { try await wearables.startRegistration() } catch { self.error = "\(error)" }
        }
    }

    /// Forward Meta AI's callback URL to the toolkit. Returns true if it was one of the toolkit's URLs.
    static func handle(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(where: { $0.name == "metaWearablesAction" }) else { return false }
        Task { _ = try? await Wearables.shared.handleUrl(url) }
        return true
    }

    // MARK: - Live stream

    func goLive() {
        guard session == nil, phase != .connecting else { return }
        error = nil
        phase = .connecting
        Task {
            // The selector can lag the device list by a moment; give it a few seconds to pick the glasses.
            if selector.activeDevice == nil {
                for _ in 0..<30 where selector.activeDevice == nil { try? await Task.sleep(for: .milliseconds(100)) }
            }
            openSession()
        }
    }

    private func openSession() {
        do {
            let s = try wearables.createSession(deviceSelector: selector)
            session = s
            phase = .connecting
            let states = s.stateStream()
            Task { [weak self] in
                for await state in states {
                    await self?.sessionChanged(state)
                    if state == .stopped { break }
                }
            }
            s.errorPublisher.listen { [weak self] err in
                Task { @MainActor in self?.error = err.localizedDescription }
            }.store(in: sessionTokens)
            try s.start()
        } catch {
            self.error = error.localizedDescription
            teardown()
        }
    }

    func stopLive() {
        camera?.stop()
        session?.stop()
        teardown()
    }

    private func sessionChanged(_ state: DeviceSessionState) async {
        switch state {
        case .started:
            if camera == nil { await startCamera() } else if phase == .paused { phase = .live }
        case .paused:
            phase = .paused
        case .stopped:
            teardown()
        default:
            break
        }
    }

    private func startCamera() async {
        guard let s = session else { return }
        do {
            if try await wearables.checkPermissionStatus(.camera) != .granted {
                // Switches to the Meta AI app for the camera prompt, then returns to SightLine.
                guard try await wearables.requestPermission(.camera) == .granted else {
                    error = "Camera permission was denied in the Meta AI app."
                    stopLive()
                    return
                }
            }
            let config = StreamConfiguration(videoCodec: .raw, resolution: quality.resolution, frameRate: quality.fps)
            guard let cam = try s.addCamera(config: config) else {
                error = "Couldn't open the glasses camera. Try again."
                stopLive()
                return
            }
            camera = cam
            let stream = cam.stream
            stream.statePublisher.listen { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .streaming: self.phase = .live
                    case .paused: self.phase = .paused
                    case .starting, .waitingForDevice: self.phase = .connecting
                    case .stopped where self.camera != nil: self.stopLive()
                    default: break
                    }
                }
            }.store(in: streamTokens)
            stream.videoFramePublisher.listen { [weak self] frame in
                guard let image = frame.makeUIImage() else { return }
                Task { @MainActor in self?.received(image) }
            }.store(in: streamTokens)
            stream.photoDataPublisher.listen { [weak self] photo in
                let image = UIImage(data: photo.data)
                Task { @MainActor in self?.deliverPhoto(image) }
            }.store(in: streamTokens)
            stream.errorPublisher.listen { [weak self] err in
                Task { @MainActor in
                    self?.error = err.localizedDescription
                    self?.deliverPhoto(nil)
                }
            }.store(in: streamTokens)
            stream.start()
        } catch {
            self.error = error.localizedDescription
            stopLive()
        }
    }

    private func received(_ image: UIImage) {
        latestFrame = image
        let now = Date()
        frameTimes.append(now)
        frameTimes.removeAll { now.timeIntervalSince($0) > 2 }
        measuredFPS = Double(frameTimes.count) / 2
    }

    /// Changing quality while live: drop the camera and add a new one with the new settings.
    private func restartCamera() {
        camera?.stop()
        camera = nil
        let old = streamTokens
        streamTokens = ListenerTokenBag()
        Task { await old.cancelAll(); await startCamera() }
    }

    /// A full-quality still from the glasses camera, falling back to the latest stream frame
    /// if the capture doesn't start or takes longer than a few seconds.
    func capture() async -> UIImage? {
        let start = Date()
        func record(_ kind: String, _ image: UIImage?) -> UIImage? {
            if let image {
                lastCapture = CaptureInfo(kind: kind, ms: Int(Date().timeIntervalSince(start) * 1000), size: image.pixelSize)
            }
            return image
        }
        guard let stream = camera?.stream, phase == .live, photoWaiter == nil else { return record("stream frame", latestFrame) }
        guard stream.capturePhoto(format: .jpeg) else { return record("stream frame (photo refused)", latestFrame) }
        let photo: UIImage? = await withCheckedContinuation { cont in
            photoWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.deliverPhoto(nil)
            }
        }
        if let photo { return record("photo", photo) }
        return record("stream frame (photo timed out)", latestFrame)
    }

    private func deliverPhoto(_ image: UIImage?) {
        photoWaiter?.resume(returning: image)
        photoWaiter = nil
    }

    private func teardown() {
        deliverPhoto(nil)
        let oldTokens = [streamTokens, sessionTokens]
        streamTokens = ListenerTokenBag()
        sessionTokens = ListenerTokenBag()
        Task { for bag in oldTokens { await bag.cancelAll() } }
        camera = nil
        session = nil
        latestFrame = nil
        frameTimes = []
        measuredFPS = 0
        recomputePhase()
    }

    private func recomputePhase() {
        guard session == nil else { return } // live phases are driven by session/stream state
        switch registration {
        case .registering: phase = .registering
        case .registered: phase = devices.isEmpty ? .noGlasses : .ready
        default: phase = .notRegistered
        }
    }

    // MARK: - Mock glasses (simulator / no hardware)

    /// Simulated Ray-Ban Meta glasses whose camera "sees" a bundled room photo, for testing without hardware.
    func useMockGlasses() {
        guard !usingMock else { return }
        MockDeviceKit.shared.enable()
        do {
            let mock = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
            if let feed = Bundle.main.url(forResource: "mock-room", withExtension: "mp4") {
                mock.services.camera.setCameraFeed(fileURL: feed)
            }
            if let still = Bundle.main.url(forResource: "mock-room", withExtension: "jpg") {
                mock.services.camera.setCapturedImage(fileURL: still)
            }
            mock.powerOn()
            mock.unfold()
            mock.don()
            usingMock = true
        } catch {
            self.error = "Mock glasses failed: \(error)"
        }
    }
}

extension UIImage {
    /// Size in pixels (not points), which is what matters for what Claude sees.
    var pixelSize: CGSize { CGSize(width: size.width * scale, height: size.height * scale) }
}
