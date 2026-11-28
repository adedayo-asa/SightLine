import Foundation

/// Built into the app so it works with no setup: the cloud backend's address and the app key it expects.
/// The app key only gates the SightLine backend; the Anthropic and ElevenLabs keys stay in Cloudflare.
enum Config {
    static let serverURL = "https://sightline.WORKERS_SUBDOMAIN.workers.dev"
    static let appKey = "JHTRa5GrlYSxq4hhLkzrsBZ2JqGaPIC6"
}
