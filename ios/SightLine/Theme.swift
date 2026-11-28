import SwiftUI

/// SightLine's look: deep navy and mint ("the sight line"), with a warm coral spark for highlights.
/// Every colour adapts to light and dark mode.
enum Theme {
    static let navy = Color(hex: 0x0A1628)
    static let deepTeal = Color(hex: 0x0F4A52)
    static let mint = Color(light: 0x13B394, dark: 0x34E3C3)
    static let coral = Color(hex: 0xFF7A50)
    static let ink = Color(light: 0x0E1B2C, dark: 0xE8EEF2)
    static let subtle = Color(light: 0x5B6B7A, dark: 0x9AAAB8)
    static let background = Color(light: 0xF4F2EC, dark: 0x0A121C)
    static let card = Color(light: 0xFFFFFF, dark: 0x132131)
    static let hairline = Color(light: 0xE4E0D6, dark: 0x22344A)

    /// The dark "lens" gradient used for the live card and Michael's button.
    static let lensGradient = LinearGradient(colors: [navy, Color(hex: 0x0E2E3F), deepTeal],
                                             startPoint: .topLeading, endPoint: .bottomTrailing)
    static let sightLine = LinearGradient(colors: [mint.opacity(0), mint, coral],
                                          startPoint: .leading, endPoint: .trailing)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
    init(light: UInt32, dark: UInt32) {
        self.init(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// The SightLine logo: the glasses-and-sight-line mark plus the wordmark.
struct Logo: View {
    var size: CGFloat = 26
    var body: some View {
        HStack(spacing: 8) {
            Image("LogoMark").resizable().scaledToFit().frame(width: size * 1.6, height: size)
            Text("SightLine").font(.system(size: size * 0.72, weight: .bold, design: .rounded)).foregroundStyle(Theme.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("SightLine")
    }
}

/// A white (or dark) rounded card with a hairline border.
struct ThemedCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
    }
}

extension View {
    func themedCard() -> some View { modifier(ThemedCard()) }
}

/// Small uppercase label above a group.
struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.caption.weight(.semibold)).tracking(1.2).foregroundStyle(Theme.subtle)
    }
}

/// A capsule button style in the brand colours.
struct PillButtonStyle: ButtonStyle {
    var fill: Color = Theme.mint
    var foreground: Color = Theme.navy
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16).frame(minHeight: 46)
            .frame(maxWidth: .infinity)
            .background(fill.opacity(configuration.isPressed ? 0.75 : 1), in: Capsule())
            .foregroundStyle(foreground)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The assistant's orb: calm when idle, breathing while listening, pulsing while speaking.
struct AssistantOrb: View {
    let status: Talk.Status
    @State private var pulse = false

    private var color: Color {
        switch status {
        case .speaking: return Theme.coral
        case .thinking: return Color(hex: 0xFFC56B)
        case .failed: return .red
        default: return Theme.mint
        }
    }
    private var animating: Bool {
        switch status {
        case .listening, .speaking, .thinking, .connecting: return true
        default: return false
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.25)).scaleEffect(animating && pulse ? 1.45 : 1)
            Circle().fill(RadialGradient(colors: [.white.opacity(0.9), color], center: .topLeading, startRadius: 1, endRadius: 22))
        }
        .frame(width: 30, height: 30)
        .onAppear { pulse = true }
        .animation(animating ? .easeInOut(duration: status == .speaking ? 0.5 : 1.1).repeatForever(autoreverses: true) : .default, value: pulse)
        .animation(.easeInOut, value: status)
    }
}
