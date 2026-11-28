import Foundation
import os

/// Diagnostic log. Lines start with "SL " so they can be filtered from the device console.
/// Written to stderr, which is unbuffered, so the last lines before a problem are never lost.
enum Log {
    private static let logger = Logger(subsystem: "com.example.sightline", category: "app")
    static func d(_ message: String) {
        logger.notice("SL \(message, privacy: .public)")
        FileHandle.standardError.write(Data("SL \(message)\n".utf8))
    }
}
