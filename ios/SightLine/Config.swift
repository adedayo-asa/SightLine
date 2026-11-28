import Foundation

/// Built into the app so it works with no setup: the cloud backend's address and the app key it expects.
/// The app key comes from ios/Secrets.xcconfig (git-ignored) via Info.plist, so it never lands in the public repo.
/// It only gates the SightLine backend; the Anthropic and ElevenLabs keys stay in Cloudflare.
enum Config {
    static let serverURL = "https://sightline.sightline-worker.workers.dev"
    static let appKey = (Bundle.main.object(forInfoDictionaryKey: "SightLineAppKey") as? String) ?? ""
}
