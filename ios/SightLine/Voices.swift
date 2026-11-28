import Foundation

/// The voices Michael can use (ElevenLabs default voices, so they work on every account).
struct VoiceOption: Identifiable, Hashable {
    let id: String
    let name: String
    let blurb: String

    static let all: [VoiceOption] = [
        VoiceOption(id: "JBFqnCBsd6RMkjVDRZzb", name: "George", blurb: "Warm, British"),
        VoiceOption(id: "onwK4e9ZLuTAKqWW03F9", name: "Daniel", blurb: "Steady, British"),
        VoiceOption(id: "Xb7hH8MSUJpSbSDYk0k2", name: "Alice", blurb: "Clear, British"),
        VoiceOption(id: "pFZP5JQG7iQjIQuC4Bku", name: "Lily", blurb: "Velvety, British"),
        VoiceOption(id: "SAz9YHcvj6GT2YYXdXww", name: "River", blurb: "Relaxed, neutral"),
        VoiceOption(id: "bIHbv24MWmeRgasZH58o", name: "Will", blurb: "Upbeat, American"),
    ]
    static let fallback = all[0]
    static func named(_ id: String) -> VoiceOption { all.first { $0.id == id } ?? fallback }
}
