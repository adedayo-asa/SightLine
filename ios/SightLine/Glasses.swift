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

    /// Stream settings Auto chooses between. 15 fps keeps the preview fluid; scans take a separate full
    /// photo, so per-frame detail matters less than smoothness.
    enum Quality: String, CaseIterable, Identifiable {
        case smooth, light, balanced
        var id: String { rawValue }
        var label: String {
            switch self {
            case .smooth: return "Smooth (15 fps)"
            case .light: return "Light (15 fps, lower resolution)"
            case .balanced: return "Balanced (7 fps)"
            }
        }
        var resolution: StreamingResolution {
            switch self {
            case .smooth, .balanced: return .medium
            case .light: return .low
            }
        }
        var fps: UInt {
            switch self {
            case .smooth, .light: return 15
            case .balanced: return 7
            }
        }
        /// Long edge in pixels the stream should arrive at; below this the toolkit has squeezed it.
        var expectedLongEdge: CGFloat {
            switch resolution {
            case .high: return 1280
            case .medium: return 896
            default: return 640
            }
        }
    }

    /// What the most recent scan actually sent: a full photo from the glasses, or a stream frame as a fallback.
    struct CaptureInfo: Equatable {
        var kind: String
        var ms: Int
        var size: CGSize
    }

    private(set) var phase: Phase = .notRegistered {
        didSet { if phase != oldValue { Log.d("phase \(oldValue) -> \(phase)"); onPhaseChange?(phase) } }
    }
    /// Lets the app react to the glasses connecting or going live (auto go-live and greeting).
    @ObservationIgnored var onPhaseChange: ((Phase) -> Void)?
    private(set) var latestFrame: UIImage?
    /// Frames actually received per second over the last 2 seconds (the SDK lowers it when bandwidth is short).
    private(set) var measuredFPS: Double = 0
    private(set) var lastCapture: CaptureInfo?
    /// What the stream is set to right now. Always chosen automatically from head movement,
    /// connection health and glasses heat/battery (see evaluateAuto).
    private(set) var activeQuality: Quality = UserDefaults.standard.bool(forKey: "glassesLinkLimited") ? .light : .smooth
    /// Why Auto chose the current quality, shown under the slider.
    private(set) var autoReason = ""
    /// How much the view changed between frames (0 = identical, 255 = completely different).
    private(set) var motion: Double = 0
    /// How different the current view is from the one at the last check (same 0-255 scale).
    private(set) var changeSinceCheck: Double = 0
    /// Fired when the wearer has looked at something new and held still: a good moment for Michael to look.
    @ObservationIgnored var onSettledOnNewView: (() -> Void)?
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
    // Auto-quality signals
    @ObservationIgnored private var lastThumb: [UInt8]?
    @ObservationIgnored private var checkThumb: [UInt8]?   // the view at the last check
    @ObservationIgnored private var steadySince: Date?
    /// Thresholds on the 0-255 scale; tune from the readout on real glasses.
    static let steadyBelow: Double = 6       // frame-to-frame change while holding still
    static let newViewAbove: Double = 18     // change from the last checked view that counts as "new"
    static let settleSeconds: Double = 1.5
    @ObservationIgnored private var strugglingSince: Date?
    @ObservationIgnored private var constrainedUntil = Date.distantPast
    @ObservationIgnored private var linkLimited = UserDefaults.standard.bool(forKey: "glassesLinkLimited")
    @ObservationIgnored private var restarting = false
    @ObservationIgnored private var recoveries: [Date] = []
    @ObservationIgnored private var cameraStartedAt = Date.distantPast
    @ObservationIgnored private var lastSwitch = Date.distantPast
    @ObservationIgnored private var lastEval = Date.distantPast
    @ObservationIgnored private var latestPixelMax: CGFloat = 0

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
        Log.d("goLive")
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
        Log.d("stopLive (session \(session != nil), camera \(camera != nil))")
        let cam = camera, s = session
        teardown() // clear state first so nothing that arrives during shutdown is shown
        cam?.stop()
        s?.stop()
    }

    func clearLastCapture() { lastCapture = nil }

    private func sessionChanged(_ state: DeviceSessionState) async {
        Log.d("session state \(state)")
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
            let config = StreamConfiguration(videoCodec: .raw, resolution: activeQuality.resolution, frameRate: activeQuality.fps)
            guard let cam = try s.addCamera(config: config) else {
                error = "Couldn't open the glasses camera. Try again."
                stopLive()
                return
            }
            camera = cam
            cameraStartedAt = Date()
            let stream = cam.stream
            let streamID = ObjectIdentifier(stream)
            stream.statePublisher.listen { [weak self] state in
                Task { @MainActor in
                    // A restarted camera's old stream can still report "stopped" after the new one is up.
                    guard let self, let current = self.camera?.stream, ObjectIdentifier(current) == streamID else { return }
                    Log.d("stream state \(state)")
                    switch state {
                    case .streaming: self.phase = .live
                    case .paused: self.phase = .paused
                    case .starting, .waitingForDevice: self.phase = .connecting
                    case .stopped where !self.restarting: self.stopLive()
                    default: break
                    }
                }
            }.store(in: streamTokens)
            stream.videoFramePublisher.listen { [weak self] frame in
                guard let image = frame.makeUIImage() else { return }
                Task { @MainActor in
                    // Frames still in flight after Stop (or a restart) must not bring the preview back.
                    guard let self, let current = self.camera?.stream, ObjectIdentifier(current) == streamID else { return }
                    self.received(image)
                }
            }.store(in: streamTokens)
            stream.photoDataPublisher.listen { [weak self] photo in
                let image = UIImage(data: photo.data)
                Task { @MainActor in self?.deliverPhoto(image) }
            }.store(in: streamTokens)
            stream.errorPublisher.listen { [weak self] err in
                Task { @MainActor in
                    guard let self else { return }
                    guard let current = self.camera?.stream, ObjectIdentifier(current) == streamID else { return }
                    self.deliverPhoto(nil)
                    switch err {
                    case .thermalHot, .batteryLow, .peakPowerLimit:
                        // Ease off for a minute; Auto caps at Balanced meanwhile.
                        self.constrainedUntil = Date().addingTimeInterval(60)
                        self.evaluateAuto(force: true)
                    case .videoStreamingError, .internalError, .timeout:
                        self.recover(from: err)
                    case .photoCaptureFailed:
                        break // capture() falls back to the latest frame
                    default:
                        self.error = err.localizedDescription
                    }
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
        let px = image.pixelSize
        latestPixelMax = max(px.width, px.height)
        if let thumb = Self.thumbnail(image) {
            if let last = lastThumb, last.count == thumb.count {
                var total = 0
                for i in 0..<thumb.count { total += abs(Int(thumb[i]) - Int(last[i])) }
                let diff = Double(total) / Double(thumb.count)
                motion = motion * 0.6 + diff * 0.4 // smooth out single noisy frames
            }
            lastThumb = thumb
            if checkThumb == nil { checkThumb = thumb }
            if let ref = checkThumb, ref.count == thumb.count {
                var total = 0
                for i in 0..<thumb.count { total += abs(Int(thumb[i]) - Int(ref[i])) }
                changeSinceCheck = Double(total) / Double(thumb.count)
            }
            if motion < Self.steadyBelow { steadySince = steadySince ?? now } else { steadySince = nil }
            if let since = steadySince, now.timeIntervalSince(since) >= Self.settleSeconds,
               changeSinceCheck > Self.newViewAbove {
                markChecked() // so the same view doesn't fire again
                onSettledOnNewView?()
            }
        }
        evaluateAuto()
    }

    /// Treat the current view as already looked at (after a scan, a look, or an observation).
    func markChecked() {
        checkThumb = lastThumb
        changeSinceCheck = 0
    }

    /// 24x24 grayscale copy of a frame: enough to tell "turning my head" from "looking at one thing".
    private static func thumbnail(_ image: UIImage) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side)
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? pixels : nil
    }

    // MARK: - Auto quality

    /// Every quality change needs a full camera restart (the toolkit can't reconfigure a running stream),
    /// and frequent restarts make the glasses end the stream. So Auto only steps down, and only when needed:
    /// - start at Smooth: 15 fps at 504x896
    /// - frames arriving under 60% of 15 fps, or below 504x896, for 3 s -> Light (15 fps at 360x640)
    ///   for the rest of the session: keep the preview fluid by giving up resolution, not frames
    /// - glasses hot, low on battery or at a power limit -> Balanced (7 fps) for 60 s
    /// At most one switch every 30 s. The motion score is measured but not used here; Phase 2 uses it.
    private func evaluateAuto(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastEval) > 0.5 else { return }
        lastEval = now
        guard camera != nil, !restarting, photoWaiter == nil, phase == .live,
              now.timeIntervalSince(cameraStartedAt) > 5 else { return }

        if !linkLimited, activeQuality == .smooth {
            let struggling = measuredFPS < Double(activeQuality.fps) * 0.6
                || latestPixelMax < activeQuality.expectedLongEdge * 0.9
            if struggling { strugglingSince = strugglingSince ?? now } else { strugglingSince = nil }
            if let since = strugglingSince, now.timeIntervalSince(since) > 3 { linkLimited = true }
        }

        if linkLimited, !UserDefaults.standard.bool(forKey: "glassesLinkLimited") {
            UserDefaults.standard.set(true, forKey: "glassesLinkLimited")
        }

        let target: Quality
        let reason: String
        if now < constrainedUntil {
            target = .balanced; reason = "the glasses are hot or low on battery"
        } else if linkLimited {
            target = .light; reason = "the Bluetooth link can't keep up at full resolution"
        } else {
            target = .smooth; reason = "the connection is healthy"
        }
        if autoReason != reason { autoReason = reason } // only touch observed state when it changes
        if target != activeQuality, force || now.timeIntervalSince(lastSwitch) >= 30 {
            apply(target, reason: reason)
        }
    }

    /// Reconnect the camera after a stream error, at most twice a minute; after that, report it.
    private func recover(from err: StreamError) {
        Log.d("recover from \(err)")
        let now = Date()
        recoveries.removeAll { now.timeIntervalSince($0) > 60 }
        guard recoveries.count < 2 else {
            error = "\(err.localizedDescription) Tap Go live to try again."
            stopLive()
            return
        }
        recoveries.append(now)
        error = "Camera hiccup, reconnecting…"
        restartCamera()
    }

    private func apply(_ q: Quality, reason: String) {
        guard q != activeQuality else { return }
        activeQuality = q
        lastSwitch = Date()
        strugglingSince = nil
        if camera != nil { restartCamera() }
    }

    /// Changing quality while live: drop the camera and add a new one with the new settings.
    private func restartCamera() {
        Log.d("restartCamera")
        guard let old = camera, !restarting else { return }
        restarting = true
        let oldStream = old.stream
        old.stop()
        camera = nil
        let oldTokens = streamTokens
        streamTokens = ListenerTokenBag()
        Task {
            // Adding a camera before the old one has fully stopped is what upsets the glasses.
            for _ in 0..<40 where oldStream.state != .stopped { try? await Task.sleep(for: .milliseconds(100)) }
            await oldTokens.cancelAll()
            try? await Task.sleep(for: .milliseconds(500))
            if session != nil { await startCamera() }
            restarting = false
            if error == "Camera hiccup, reconnecting…" { error = nil }
        }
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
        lastThumb = nil
        checkThumb = nil
        steadySince = nil
        changeSinceCheck = 0
        motion = 0
        strugglingSince = nil
        // If this phone's link couldn't carry full resolution before, start at Light so there's no restart.
        linkLimited = UserDefaults.standard.bool(forKey: "glassesLinkLimited")
        activeQuality = linkLimited ? .light : .smooth
        autoReason = ""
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
