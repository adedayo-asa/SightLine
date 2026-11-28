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
    @State private var showDetails = false
    @State private var nameDraft = ""
    @State private var nameError: String?

    private func commitName() {
        if let name = AppModel.cleanName(nameDraft) {
            model.assistantName = name
            nameDraft = name
            nameError = nil
        } else {
            nameError = "Use one word of 2 to 14 letters."
        }
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    liveCard
                    if let gError = model.glasses.error {
                        Label(gError, systemImage: "eyeglasses").font(.footnote).foregroundStyle(.red)
                    }
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.red)
                    }
                    if let r = model.report {
                        SectionLabel(text: "\(model.assistantName)'s plan")
                        cards(r)
                    }
                    photoSection
                    detailsSection
                    lensPreviews
                }
                .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 24)
            }
            .background(Theme.background.ignoresSafeArea())
            // Diagnostic: log every touch on the screen, to tell "touch never arrived" from "button didn't fire".
            .simultaneousGesture(SpatialTapGesture().onEnded { Log.d("screen touch at \(Int($0.location.x)),\(Int($0.location.y))") })
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Logo(size: 22) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                        .accessibilityLabel("Settings")
                }
            }
            // Live controls are pinned to the bottom so they're never scrolled under the top bar.
            .safeAreaInset(edge: .bottom) { liveBar }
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
        .tint(Theme.mint)
        .fontDesign(.rounded)
    }

    // MARK: - Live "lens" card

    /// The dark lens card: what the glasses see, and how to get them connected.
    private var liveCard: some View {
        let g = model.glasses
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                if g.phase == .live {
                    Circle().fill(Theme.coral).frame(width: 8, height: 8)
                    Text("LIVE").font(.caption.weight(.heavy)).tracking(1.5).foregroundStyle(Theme.coral)
                }
                Text(liveTitle(g)).font(.headline).foregroundStyle(.white)
                Spacer()
                Image(systemName: "eyeglasses").foregroundStyle(Theme.mint)
            }
            // Its own view, so 15 frames a second redraw only the preview and not the buttons around it.
            LivePreview(glasses: g)
            if g.latestFrame == nil {
                Capsule().fill(Theme.sightLine).frame(height: 3).opacity(0.8)
            }
            switch g.phase {
            case .notRegistered:
                Text("Link your Ray-Ban Meta glasses so \(model.assistantName) can see what you see.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                Button { g.register() } label: { Label("Connect glasses", systemImage: "link") }
                    .buttonStyle(PillButtonStyle())
                Text("Opens the Meta AI app. Turn on Developer Mode there first.")
                    .font(.caption).foregroundStyle(.white.opacity(0.55))
            case .registering:
                ProgressView("Waiting for Meta AI…").tint(.white).foregroundStyle(.white)
            case .noGlasses:
                Text("Connected to Meta AI. Put your glasses on and open the arms to go live.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.8))
            case .ready:
                Button { g.goLive() } label: { Label("Go live", systemImage: "video.fill") }
                    .buttonStyle(PillButtonStyle())
            case .connecting:
                ProgressView("Connecting to the glasses camera…").tint(.white).foregroundStyle(.white)
            case .live:
                Text("\(model.assistantName) can see what you see. Just talk, or use Scan below.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
            case .paused:
                Text("Paused from the glasses. Tap the touchpad to resume.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(18)
        .background(Theme.lensGradient, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous)
            .stroke(g.phase == .live ? Theme.mint.opacity(0.6) : .white.opacity(0.08), lineWidth: 1.5))
        .shadow(color: Theme.navy.opacity(0.25), radius: 18, y: 8)
    }

    private func liveTitle(_ g: Glasses) -> String {
        switch g.phase {
        case .live: return g.deviceName ?? "Your glasses"
        case .paused: return "Paused"
        case .connecting: return "Connecting"
        case .ready, .noGlasses: return g.deviceName ?? "Glasses"
        default: return "Glasses"
        }
    }

    // MARK: - Michael bar

    /// Bottom bar: Michael is always here; Scan, Progress and Stop join him while the glasses are live.
    /// Pinned to the bottom so nothing can scroll over it.
    private var liveBar: some View {
        let g = model.glasses
        let t = model.talk
        let live = g.phase == .live || g.phase == .paused || g.phase == .connecting
        return VStack(spacing: 10) {
            if model.busy {
                HStack(spacing: 8) { ProgressView(); Text("Looking…").font(.footnote).foregroundStyle(Theme.subtle) }
            }
            if case .failed(let why) = t.status {
                Label(why, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button { Log.d("tap Talk"); t.toggle() } label: {
                HStack(spacing: 12) {
                    AssistantOrb(status: t.status)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(t.active ? "\(model.assistantName) · \(t.status.label.replacingOccurrences(of: "…", with: ""))" : "Talk to \(model.assistantName)")
                            .font(.headline).foregroundStyle(.white)
                        Text(michaelSubtitle(t)).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: t.active ? "xmark" : "mic.fill").font(.headline).foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Theme.lensGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(t.active ? Theme.coral.opacity(0.7) : Theme.mint.opacity(0.35), lineWidth: 1.2))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(t.active ? "End conversation with \(model.assistantName)" : "Talk to \(model.assistantName)")
            if live {
                HStack(spacing: 10) {
                    Button { Log.d("tap Scan room"); Task { await model.scanLive(.scan) } } label: {
                        Label("Scan", systemImage: "viewfinder")
                    }
                    .buttonStyle(PillButtonStyle())
                    .disabled(model.busy || g.phase != .live)
                    Button { Log.d("tap Check progress"); Task { await model.scanLive(.compare) } } label: {
                        Label("Progress", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(PillButtonStyle(fill: Theme.mint.opacity(0.15), foreground: Theme.ink))
                    .disabled(model.busy || g.phase != .live || !model.canCheckProgress)
                    Button { Log.d("tap Stop"); g.stopLive() } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(PillButtonStyle(fill: Theme.coral.opacity(0.15), foreground: Theme.coral))
                    .frame(maxWidth: 110)
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 8)
        .background(.ultraThinMaterial)
    }

    private func michaelSubtitle(_ t: Talk) -> String {
        if t.active { return t.lastAgent ?? t.lastUser ?? "Say what you're cleaning" }
        if let why = model.wake.unavailable { return why }
        if model.wake.listening { return "Or just say \u{201C}\(model.assistantName)\u{201D}" }
        return "Your tidy-up coach"
    }

    // MARK: - Results

    private func cards(_ r: Report) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !r.clearedItems.isEmpty {
                Card(title: "Cleared", icon: "checkmark.circle.fill", tint: Theme.mint) {
                    ForEach(r.clearedItems, id: \.self) { Text($0).strikethrough().foregroundStyle(Theme.subtle) }
                }
            }
            Card(title: "Clutter spotted", icon: "square.stack.3d.up.fill", tint: Theme.coral) {
                ForEach(r.clutterItems, id: \.self) { Text($0) }
            }
            Card(title: "Do this next", icon: "arrow.right.circle.fill", tint: Color(hex: 0x3B82F6)) {
                ForEach(Array(r.quickActions.enumerated()), id: \.offset) { i, a in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(i + 1)").font(.caption.bold()).frame(width: 20, height: 20)
                            .background(Theme.mint.opacity(0.18), in: Circle())
                        Text(a)
                    }
                }
            }
            if !r.scentProfile.isEmpty {
                Card(title: "Scent", icon: "leaf.fill", tint: Color(hex: 0x9B7BEA)) {
                    Text(r.scentProfile).font(.title3.bold())
                    Text(r.scentReason).font(.subheadline).foregroundStyle(Theme.subtle)
                }
            }
            Card(title: "In your ear", icon: "waveform", tint: Theme.subtle) {
                Text("\u{201C}\(r.spokenResponse)\u{201D}").italic()
            }
        }
    }

    // MARK: - Photo (fallback when the glasses aren't live)

    private var photoSection: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "From a photo")
            VStack(alignment: .leading, spacing: 12) {
                if let photo = model.photo {
                    // A cropped (scaledToFill) image still catches taps in its hidden overflow, which with tall
                    // photos from the glasses covered the buttons above it. Draw it, but never let it take touches.
                    Image(uiImage: photo)
                        .resizable().scaledToFill()
                        .frame(maxWidth: .infinity).frame(height: 200).clipped()
                        .allowsHitTesting(false)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            if model.busy {
                                ZStack { Color.black.opacity(0.35); ProgressView("Looking…").tint(.white).foregroundStyle(.white) }
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                        }
                } else {
                    HStack(spacing: 12) {
                        Image("LogoMark").resizable().scaledToFit().frame(width: 44)
                        Text("No glasses handy? Pick a photo of the room, or let photos from your glasses come in automatically.")
                            .font(.subheadline).foregroundStyle(Theme.subtle)
                    }
                }
                if model.mode == .compare {
                    Label("Next photo checks progress against your last scan.", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(Theme.subtle)
                }
                Toggle(isOn: Binding(get: { model.watching }, set: { on in Task { await model.setWatching(on) } })) {
                    Text("Auto-analyze glasses photos").font(.subheadline)
                }
                HStack(spacing: 10) {
                    PhotosPicker(selection: $pick, matching: .images) {
                        Label("Pick photo", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(PillButtonStyle(fill: Theme.mint.opacity(0.15), foreground: Theme.ink))
                    Button { Log.d("tap Reset"); model.reset() } label: {
                        Label(model.justReset ? "Cleared" : "Reset",
                              systemImage: model.justReset ? "checkmark" : "arrow.counterclockwise")
                    }
                    .buttonStyle(PillButtonStyle(fill: Theme.hairline, foreground: Theme.ink))
                    .disabled(!model.hasSomethingToReset && !model.justReset)
                    .opacity(!model.hasSomethingToReset && !model.justReset ? 0.5 : 1)
                }
            }
            .themedCard()
        }
    }

    // MARK: - Details (diagnostics, tucked away)

    private var detailsSection: some View {
        let g = model.glasses
        return DisclosureGroup(isExpanded: $showDetails) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Auto quality: \(g.activeQuality.label)\(g.autoReason.isEmpty ? "" : ", because \(g.autoReason)")",
                      systemImage: "wand.and.stars")
                if let c = g.lastCapture {
                    Label("Last scan sent a \(c.kind), \(Int(c.size.width))×\(Int(c.size.height)), captured in \(c.ms) ms",
                          systemImage: "camera")
                }
                if !model.timings.isEmpty { timingBar }
            }
            .font(.caption).foregroundStyle(Theme.subtle)
            .padding(.top, 8)
        } label: {
            SectionLabel(text: "Details")
        }
        .themedCard()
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
        .foregroundStyle(Theme.ink)
    }

    private var lensPreviews: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "More lenses")
            HStack(spacing: 12) {
                LensTile(name: "Pitch Coach", icon: "sportscourt.fill", blurb: "Spacing & tactics from the stands")
                LensTile(name: "Horizon Scout", icon: "binoculars.fill", blurb: "Clearest viewpoint near you")
            }
        }
    }

    // MARK: - Settings

    private var settings: some View {
        @Bindable var model = model
        return NavigationStack {
            Form {
                Section {
                    HStack { Spacer(); Logo(size: 30); Spacer() }.listRowBackground(Color.clear)
                }
                Section {
                    TextField("Name", text: $nameDraft)
                        .textInputAutocapitalization(.words).autocorrectionDisabled()
                        .onSubmit(commitName)
                        .onAppear { nameDraft = model.assistantName }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(AppModel.suggestedNames, id: \.self) { n in
                                Button(n) { nameDraft = n; commitName() }
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background((model.assistantName == n ? Theme.mint : Theme.hairline).opacity(model.assistantName == n ? 0.25 : 1),
                                                in: Capsule())
                                    .foregroundStyle(Theme.ink)
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                    if let nameError { Text(nameError).font(.caption).foregroundStyle(.red) }
                } header: {
                    Text("Your assistant")
                } footer: {
                    Text("This is the name you say to start talking and the name they introduce themselves with. One short word works best.")
                }
                Section {
                    ForEach(VoiceOption.all) { v in
                        HStack {
                            Button {
                                model.voiceID = v.id
                            } label: {
                                HStack {
                                    Image(systemName: model.voiceID == v.id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(model.voiceID == v.id ? Theme.mint : Theme.subtle)
                                    VStack(alignment: .leading) {
                                        Text(v.name).foregroundStyle(Theme.ink)
                                        Text(v.blurb).font(.caption).foregroundStyle(Theme.subtle)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            Button { Task { await model.previewVoice(v.id) } } label: {
                                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(Theme.mint)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Preview \(v.name)")
                        }
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Speaking speed")
                            Spacer()
                            Text(String(format: "%.2g×", model.voiceSpeed)).foregroundStyle(Theme.subtle).monospacedDigit()
                        }
                        Slider(value: $model.voiceSpeed, in: 0.8...1.2, step: 0.05)
                    }
                } header: {
                    Text("\(model.assistantName)'s voice")
                } footer: {
                    Text("Used when you talk to \(model.assistantName) and for spoken scan results. Takes effect from the next conversation.")
                }
                Section("Behaviour") {
                    Toggle("Listen for \u{201C}\(model.assistantName)\u{201D}", isOn: $model.wakeWordOn)
                    Toggle("Greet me when the glasses connect", isOn: $model.autoStart)
                    Toggle("\(model.assistantName) notices progress as I tidy", isOn: $model.watchProgress)
                }
                Section {
                    Label(model.usingCloud ? "Using SightLine Cloud" : "Using custom server",
                          systemImage: model.usingCloud ? "cloud.fill" : "laptopcomputer")
                    Button(checking ? "Testing…" : "Test connection") {
                        checking = true
                        Task {
                            checkResult = await API.check(server: model.serverURL, token: model.token)
                            checking = false
                        }
                    }
                    .disabled(checking)
                    if let checkResult { Text(checkResult).font(.footnote) }
                } header: { Text("Connection") }
                Section {
                    Button(model.glasses.usingMock ? "Simulated glasses on" : "Use simulated glasses") {
                        model.glasses.useMockGlasses()
                    }
                    .disabled(model.glasses.usingMock)
                    DisclosureGroup("Custom server") {
                        TextField("Server URL (blank = cloud)", text: $model.customServerURL)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Access token", text: $model.customToken)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.body.monospaced())
                        Text("Only for testing against the laptop server from start.sh. Leave the URL blank to use SightLine Cloud.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text("Developer") } footer: {
                    Text("Simulated glasses are a fake Ray-Ban Meta whose camera shows a sample room.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { commitName(); showSettings = false } }
        }
        .tint(Theme.mint)
        .fontDesign(.rounded)
    }
}

struct Card<Content: View>: View {
    let title: String, icon: String, tint: Color
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.caption.bold()).foregroundStyle(tint)
                    .frame(width: 26, height: 26).background(tint.opacity(0.14), in: Circle())
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
            }
            VStack(alignment: .leading, spacing: 6) { content }
                .font(.body).foregroundStyle(Theme.ink)
        }
        .themedCard()
    }
}

struct LensTile: View {
    let name: String, icon: String, blurb: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon).font(.title3).foregroundStyle(Theme.mint)
            Text(name).font(.subheadline.bold()).foregroundStyle(Theme.ink)
            Text(blurb).font(.caption).foregroundStyle(Theme.subtle)
            Text("Coming soon").font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                .background(Theme.coral.opacity(0.15), in: Capsule()).foregroundStyle(Theme.coral)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .themedCard()
    }
}

/// The live camera preview and its stats. Kept separate so per-frame updates don't redraw the rest of the screen.
struct LivePreview: View {
    let glasses: Glasses
    var body: some View {
        if let frame = glasses.latestFrame {
            // Overlay on a fixed-size box so a wide frame can't widen the whole screen.
            Color.clear
                .frame(maxWidth: .infinity).frame(height: 250)
                .overlay { Image(uiImage: frame).resizable().scaledToFill().allowsHitTesting(false) }
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(Rectangle()) // touches inside the box only
                .overlay(alignment: .bottomLeading) {
                    let px = frame.pixelSize
                    Text(String(format: "%.0f fps · %d×%d · motion %.0f · new %.0f",
                                glasses.measuredFPS, Int(px.width), Int(px.height), glasses.motion, glasses.changeSinceCheck))
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.5), in: Capsule())
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(10)
                }
        }
    }
}
