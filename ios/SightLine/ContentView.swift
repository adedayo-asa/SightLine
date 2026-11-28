import PhotosUI
import SwiftUI

@main
struct SightLineApp: App {
    @State private var model = AppModel()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .onOpenURL { url in _ = Glasses.handle(url) } // Meta AI registration/permission callbacks
        }
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var pick: PhotosPickerItem?
    @State private var showSettings = false
    @State private var checking = false
    @State private var checkResult: String?

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    liveCard
                    if let gError = model.glasses.error {
                        Label(gError, systemImage: "eyeglasses").font(.footnote).foregroundStyle(.red)
                    }
                    controls
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.red)
                    }
                    preview
                    if let r = model.report { cards(r) }
                    if !model.timings.isEmpty { timingBar }
                    lensPreviews
                }
                .padding()
            }
            // Diagnostic: log every touch on the screen, to tell "touch never arrived" from "button didn't fire".
            .simultaneousGesture(SpatialTapGesture().onEnded { Log.d("screen touch at \(Int($0.location.x)),\(Int($0.location.y))") })
            .navigationTitle("SightLine")
            .navigationBarTitleDisplayMode(.inline)
            // Live controls are pinned to the bottom so they're never scrolled under the top bar.
            .safeAreaInset(edge: .bottom) { liveBar }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { settings }
            .onChange(of: pick) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                        await model.analyze(img)
                    }
                    pick = nil
                }
            }
        }
    }

    /// Live view from the glasses camera, and the button that scans what the wearer is looking at.
    private var liveCard: some View {
        let g = model.glasses
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(liveTitle(g), systemImage: g.phase == .live ? "dot.radiowaves.left.and.right" : "eyeglasses")
                    .font(.headline)
                    .foregroundStyle(g.phase == .live ? .green : .primary)
                Spacer()
            }
            // Its own view, so 15 frames a second redraw only the preview and not the buttons around it.
            LivePreview(glasses: g)
            if g.phase == .live || g.phase == .ready || g.phase == .paused {
                qualityControls(g)
            }
            if let c = g.lastCapture {
                Text("Last scan sent a \(c.kind), \(Int(c.size.width))×\(Int(c.size.height)), captured in \(c.ms) ms")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            switch g.phase {
            case .notRegistered:
                Button { g.register() } label: {
                    Label("Connect glasses", systemImage: "link").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
                Text("Opens the Meta AI app so you can let SightLine use your glasses. Turn on Developer Mode there first.")
                    .font(.caption).foregroundStyle(.secondary)
            case .registering:
                ProgressView("Waiting for Meta AI…")
            case .noGlasses:
                Text("SightLine is connected to Meta AI. Put your glasses on and open the arms to go live.")
                    .font(.subheadline).foregroundStyle(.secondary)
            case .ready:
                Button { g.goLive() } label: {
                    Label("Go live", systemImage: "video.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
            case .connecting:
                ProgressView("Connecting to the glasses camera…")
            case .live:
                Text("Use the buttons at the bottom to scan, talk or stop.")
                    .font(.caption).foregroundStyle(.secondary)
            case .paused:
                Text("Paused from the glasses. Tap the touchpad to resume.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }

    /// Bottom bar: Talk is always here; Scan, Progress and Stop join it while the glasses are live.
    /// Pinned to the bottom so nothing can scroll over it.
    private var liveBar: some View {
        let g = model.glasses
        let t = model.talk
        let live = g.phase == .live || g.phase == .paused || g.phase == .connecting
        return VStack(spacing: 8) {
            if model.busy { ProgressView("Looking…") }
            if t.active, let line = t.lastAgent ?? t.lastUser {
                Text(line).font(.footnote).lineLimit(2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if case .failed(let why) = t.status {
                Label(why, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button { Log.d("tap Talk"); t.toggle() } label: {
                Label(t.active ? "Michael: \(t.status.label)  ·  tap to end" : "Talk to Michael",
                      systemImage: t.active ? "waveform" : "mic.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(t.active ? .orange : .blue)
            if !t.active {
                if let why = model.wake.unavailable {
                    Text(why).font(.caption2).foregroundStyle(.secondary)
                } else if model.wake.listening {
                    Label("Or just say \u{201C}Michael\u{201D}", systemImage: "ear")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if live {
                HStack(spacing: 10) {
                    Button { Log.d("tap Scan room"); Task { await model.scanLive(.scan) } } label: {
                        Label("Scan", systemImage: "viewfinder").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent).tint(.green)
                    .disabled(model.busy || g.phase != .live)
                    Button { Log.d("tap Check progress"); Task { await model.scanLive(.compare) } } label: {
                        Label("Progress", systemImage: "checkmark.circle").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered).tint(.green)
                    .disabled(model.busy || g.phase != .live || !model.canCheckProgress)
                    Button(role: .destructive) { Log.d("tap Stop"); g.stopLive() } label: {
                        Label("Stop", systemImage: "stop.fill").frame(minWidth: 70, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(.regularMaterial)
    }

    /// The stream quality is always automatic; show what it picked and why.
    private func qualityControls(_ g: Glasses) -> some View {
        Label {
            Text("Auto quality: \(g.activeQuality.label)\(g.autoReason.isEmpty ? "" : ", because \(g.autoReason)")")
        } icon: {
            Image(systemName: "wand.and.stars")
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private func liveTitle(_ g: Glasses) -> String {
        switch g.phase {
        case .live: return "Live from \(g.deviceName ?? "your glasses")"
        case .paused: return "Paused"
        case .connecting: return "Connecting"
        case .ready, .noGlasses: return g.deviceName ?? "Glasses"
        default: return "Glasses"
        }
    }

    private var controls: some View {
        @Bindable var model = model
        return VStack(spacing: 10) {
            if model.mode == .compare {
                Label("Next photo checks progress against your last scan. Reset to start fresh.", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Toggle(isOn: Binding(get: { model.watching }, set: { on in Task { await model.setWatching(on) } })) {
                Label("Auto-analyze glasses photos", systemImage: "eyeglasses")
            }

            HStack {
                PhotosPicker(selection: $pick, matching: .images) {
                    Label("Pick photo", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button { Log.d("tap Reset"); model.reset() } label: {
                    Label(model.justReset ? "Cleared" : "Reset",
                          systemImage: model.justReset ? "checkmark" : "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .disabled(!model.hasSomethingToReset && !model.justReset)
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if let photo = model.photo {
            // A cropped (scaledToFill) image still catches taps in its hidden overflow, which with tall
            // photos from the glasses covered the buttons above it. Draw it, but never let it take touches.
            Image(uiImage: photo)
                .resizable().scaledToFill()
                .frame(maxWidth: .infinity).frame(height: 220).clipped()
                .allowsHitTesting(false)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay {
                    if model.busy {
                        ZStack { Color.black.opacity(0.35); ProgressView("Looking…").tint(.white).foregroundStyle(.white) }
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                }
        } else {
            ContentUnavailableView("Snap a photo with your glasses",
                                   systemImage: "eyeglasses",
                                   description: Text("Turn on auto-analyze, or pick a photo."))
                .frame(height: 220)
        }
    }

    private func cards(_ r: Report) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !r.clearedItems.isEmpty {
                Card(title: "Cleared", icon: "checkmark.circle.fill", tint: .green) {
                    ForEach(r.clearedItems, id: \.self) { Text($0).strikethrough() }
                }
            }
            Card(title: "Clutter detected", icon: "square.stack.3d.up.fill", tint: .orange) {
                ForEach(r.clutterItems, id: \.self) { Text("• \($0)") }
            }
            Card(title: "Quick actions", icon: "hand.point.right.fill", tint: .blue) {
                ForEach(Array(r.quickActions.enumerated()), id: \.offset) { i, a in Text("\(i + 1). \(a)") }
            }
            if !r.scentProfile.isEmpty {
                Card(title: "Scent profile", icon: "leaf.fill", tint: .purple) {
                    Text(r.scentProfile).font(.title3.bold())
                    Text(r.scentReason).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Card(title: "In your ear", icon: "waveform", tint: .gray) {
                Text("“\(r.spokenResponse)”").italic()
            }
        }
    }

    private var timingBar: some View {
        let order = ["capture", "prep", "claude", "tts", "total"]
        return HStack {
            ForEach(order, id: \.self) { k in
                if let v = model.timings[k] {
                    VStack { Text("\(v)ms").font(.caption.monospacedDigit().bold()); Text(k).font(.caption2) }
                        .frame(maxWidth: .infinity)
                }
            }
            if let rt = model.roundTripMs {
                VStack { Text("\(rt)ms").font(.caption.monospacedDigit().bold()); Text("round trip").font(.caption2) }
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var lensPreviews: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("More lenses").font(.headline).padding(.top, 8)
            HStack {
                LensTile(name: "Pitch Coach", icon: "sportscourt.fill", blurb: "Spacing & tactics from the stands")
                LensTile(name: "Horizon Scout", icon: "binoculars.fill", blurb: "Clearest viewpoint near you")
            }
        }
    }

    private var settings: some View {
        @Bindable var model = model
        return NavigationStack {
            Form {
                Section {
                    Label(model.usingCloud ? "Using SightLine Cloud" : "Using custom server",
                          systemImage: model.usingCloud ? "cloud.fill" : "laptopcomputer")
                }
                Section {
                    Button(checking ? "Testing…" : "Test connection") {
                        checking = true
                        Task {
                            checkResult = await API.check(server: model.serverURL, token: model.token)
                            checking = false
                        }
                    }
                    .disabled(checking)
                    if let checkResult { Text(checkResult).font(.footnote) }
                }
                Section {
                    Button(model.glasses.usingMock ? "Simulated glasses on" : "Use simulated glasses") {
                        model.glasses.useMockGlasses()
                    }
                    .disabled(model.glasses.usingMock)
                } footer: {
                    Text("For testing without real glasses: a fake Ray-Ban Meta whose camera shows a sample room.")
                }
                Section("Michael") {
                    Toggle("Listen for \u{201C}Michael\u{201D}", isOn: $model.wakeWordOn)
                    Toggle("Greet me when the glasses connect", isOn: $model.autoStart)
                    Toggle("Michael notices progress as I tidy", isOn: $model.watchProgress)
                }
                Section {
                    DisclosureGroup("Advanced: custom server") {
                        TextField("Server URL (blank = cloud)", text: $model.customServerURL)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Access token", text: $model.customToken)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.body.monospaced())
                        Text("Only for testing against the laptop server from start.sh. Leave the URL blank to use SightLine Cloud.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { showSettings = false } }
        }
    }
}

struct Card<Content: View>: View {
    let title: String, icon: String, tint: Color
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.caption.bold()).foregroundStyle(tint).textCase(.uppercase)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct LensTile: View {
    let name: String, icon: String, blurb: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.title2)
            Text(name).font(.subheadline.bold())
            Text(blurb).font(.caption).foregroundStyle(.secondary)
            Text("Coming soon").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                .background(.yellow.opacity(0.3), in: Capsule())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .opacity(0.8)
    }
}

/// The live camera preview and its stats. Kept separate so per-frame updates don't redraw the rest of the screen.
struct LivePreview: View {
    let glasses: Glasses
    var body: some View {
        if let frame = glasses.latestFrame {
            // Overlay on a fixed-size box so a wide frame can't widen the whole screen.
            Color.clear
                .frame(maxWidth: .infinity).frame(height: 260)
                .overlay { Image(uiImage: frame).resizable().scaledToFill().allowsHitTesting(false) }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle()) // touches inside the box only
                .overlay(alignment: .bottomLeading) {
                    let px = frame.pixelSize
                    Text(String(format: "%.1f fps · %d×%d · motion %.0f · new %.0f",
                                glasses.measuredFPS, Int(px.width), Int(px.height), glasses.motion, glasses.changeSinceCheck))
                        .font(.caption2.monospacedDigit().bold())
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(8)
                }
        }
    }
}
