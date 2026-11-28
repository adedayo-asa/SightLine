import PhotosUI
import SwiftUI

@main
struct SightLineApp: App {
    @State private var model = AppModel()
    var body: some Scene {
        WindowGroup { ContentView().environment(model) }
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
            .navigationTitle("SightLine")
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

    private var controls: some View {
        @Bindable var model = model
        return VStack(spacing: 10) {
            Picker("Mode", selection: $model.mode) {
                Text("Scan room").tag(AppModel.Mode.scan)
                Text("Check progress").tag(AppModel.Mode.compare)
            }
            .pickerStyle(.segmented)

            Toggle(isOn: Binding(get: { model.watching }, set: { on in Task { await model.setWatching(on) } })) {
                Label("Auto-analyze glasses photos", systemImage: "eyeglasses")
            }

            HStack {
                PhotosPicker(selection: $pick, matching: .images) {
                    Label("Pick photo", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button { Task { await model.reset() } } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if let photo = model.photo {
            Image(uiImage: photo)
                .resizable().scaledToFill()
                .frame(maxWidth: .infinity).frame(height: 220).clipped()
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
        let order = ["prep", "claude", "tts", "total"]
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
