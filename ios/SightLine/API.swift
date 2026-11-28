import UIKit

struct Report: Decodable {
    var clutterItems: [String]
    var quickActions: [String]
    var scentProfile: String
    var scentReason: String
    var spokenResponse: String
    var clearedItems: [String]
}

struct AnalyzeResponse: Decodable {
    var uiData: Report
    var audioBase64: String?
    var timingsMs: [String: Int]
    var mode: String
}

enum APIError: LocalizedError {
    case badToken
    var errorDescription: String? { "The server rejected the access token. Check it in Settings." }
}

enum API {
    /// Matches the server's default; smaller images upload faster and get a quicker reply from Claude.
    static let maxEdge: CGFloat = 1024

    static func jpeg(from image: UIImage) -> Data? {
        let size = image.size
        let scale = min(1, maxEdge / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))  // also bakes in orientation, converts HEIC
        }
        return resized.jpegData(compressionQuality: 0.8)
    }

    static func analyze(image: UIImage, mode: String, previous: [String], server: String, token: String) async throws -> AnalyzeResponse {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespaces))?.appending(path: "analyze") else {
            throw URLError(.badURL)
        }
        guard let jpeg = jpeg(from: image) else { throw URLError(.cannotDecodeContentData) }

        let boundary = "sightline-\(UUID().uuidString)"
        var body = Data()
        func add(_ s: String) { body.append(Data(s.utf8)) }
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"mode\"\r\n\r\n\(mode)\r\n")
        // The cloud backend is stateless, so the app sends the last scan's clutter list for "Check progress".
        let previousJSON = String(data: (try? JSONEncoder().encode(previous)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"previous\"\r\n\r\n\(previousJSON)\r\n")
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"frame.jpg\"\r\n")
        add("Content-Type: image/jpeg\r\n\r\n")
        body.append(jpeg)
        add("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("true", forHTTPHeaderField: "ngrok-skip-browser-warning")
        req.setValue(clean(token), forHTTPHeaderField: "X-SightLine-Token")

        let (data, resp) = try await URLSession.shared.upload(for: req, from: body)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 401 { throw APIError.badToken }
            throw URLError(.badServerResponse)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(AnalyzeResponse.self, from: data)
    }

    static func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Checks the URL and token together, returning a message to show in Settings.
    static func check(server: String, token: String) async -> String {
        guard let url = URL(string: clean(server))?.appending(path: "check") else { return "That URL isn't valid." }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(clean(token), forHTTPHeaderField: "X-SightLine-Token")
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            switch (resp as? HTTPURLResponse)?.statusCode {
            case 200: return "Connected. URL and token are both correct."
            case 401: return "Server reached, but the token is wrong. Paste it again from start.sh."
            case 404: return "Server reached, but it's an old version. Restart it with ./start.sh."
            case let code?: return "Server replied with error \(code)."
            case nil: return "No response from the server."
            }
        } catch {
            return "Can't reach the server. Check the URL and that start.sh is running. (\(error.localizedDescription))"
        }
    }

    static func reset(server: String, token: String) async {
        guard let url = URL(string: clean(server))?.appending(path: "reset") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(clean(token), forHTTPHeaderField: "X-SightLine-Token")
        _ = try? await URLSession.shared.data(for: req)
    }
}
