import CoreGraphics
import Foundation
import ImageIO
import Security

/// Finds a page's panels by showing the page to Claude and asking, with the reader's own Anthropic API key.
///
/// Reading a page is something a detector can't do: it tells a painting on a wall from a panel, keeps a
/// caption with its picture, and sees a panel that has no border at all. The cost is that the page is sent
/// to Anthropic, each page is billed to the reader's key, and an answer takes a few seconds. It is off
/// until the reader turns it on in Settings, and the app keeps every answer like a hand-set panel, so a page is only ever asked once.
public struct ClaudePanelReader: Sendable {
    public enum Model: String, CaseIterable, Sendable {
        case haiku = "claude-haiku-5-5"
        case sonnet = "claude-sonnet-5-5"
        case opus = "claude-opus-5-5"
        case fable = "claude-fable-5-2"

        public var title: String {
            switch self {
            case .haiku: return "Claude Haiku 5.5 — fastest, cheapest"
            case .sonnet: return "Claude Sonnet 5.5"
            case .opus: return "Claude Opus 5.5"
            case .fable: return "Claude Fable 5.2 — most capable, most expensive"
            }
        }

        /// The models that can hand a declined request to another model themselves.
        var fallsBack: Bool { self != .haiku }
    }

    public enum Failure: Error, LocalizedError, Sendable {
        case keyRejected
        case declined
        case busy
        case unreachable(String)
        case server(Int, String)
        case unreadable

        public var errorDescription: String? {
            switch self {
            case .keyRejected: return "Anthropic didn’t accept the API key. Check it in Settings."
            case .declined: return "Claude declined to read this page."
            case .busy: return "Anthropic is limiting requests for this key right now."
            case .unreachable(let why): return "Couldn’t reach Anthropic: \(why)"
            case .server(let status, let message): return "Anthropic answered with an error (\(status)): \(message)"
            case .unreadable: return "Claude’s answer couldn’t be understood."
            }
        }
    }

    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let version = "2026-10-21"
    /// Long side of the picture sent. Lettering stays readable and the page costs a few thousand tokens.
    private static let longSide = 1600

    private let apiKey: String
    private let model: Model

    public init(apiKey: String, model: Model) {
        self.apiKey = apiKey
        self.model = model
    }

    /// The panels of a page in reading order, in unit coordinates, with their sides moved onto the drawn
    /// borders. `[PanelDetector.wholePage]` when the page is one picture.
    public func panels(in image: CGImage, direction: ReadingDirection) async throws -> [CGRect] {
        guard let picture = Self.jpeg(of: image) else { throw Failure.unreadable }
        let text = try await ask(picture: picture, direction: direction)
        struct Answer: Decodable {
            struct Box: Decodable { var x0, y0, x1, y1: Double }
            var panels: [Box]
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(text.utf8)) else { throw Failure.unreadable }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let boxes = answer.panels
            .map { CGRect(x: min($0.x0, $0.x1), y: min($0.y0, $0.y1), width: abs($0.x1 - $0.x0), height: abs($0.y1 - $0.y0)).intersection(unit) }
            .filter { !$0.isNull && $0.width > 0.02 && $0.height > 0.02 }
        // No panels, or one that is the page: shown whole.
        if boxes.isEmpty || (boxes.count == 1 && boxes[0].width * boxes[0].height > 0.8) { return [PanelDetector.wholePage] }
        return PanelDetector.fitted(boxes, to: image)
    }

    /// Whether Anthropic accepts a key. Asks for the list of models, which costs nothing.
    public static func check(apiKey: String) async throws {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(version, forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 30
        let (data, response) = try await send(request)
        try verify(response, data)
    }

    // MARK: The request

    private static func prompt(_ direction: ReadingDirection) -> String {
        let order = direction == .rightToLeft
            ? "right to left, top to bottom (this comic is read right to left, like manga)"
            : "left to right, top to bottom"
        return """
        This is one page of a comic book. List the panels a reader steps through when reading it panel by panel, \
        in reading order: \(order).

        A panel is one story beat: its picture together with the speech balloons and captions that belong to it. \
        Panels often have no drawn border, or sit on a black or white page; group a caption with the picture it \
        belongs to rather than listing it by itself. Things drawn inside a scene, such as a painting on a wall, a \
        screen, a letter or a sign, are not panels. A small panel set inside a bigger one is a panel of its own. \
        When a background picture runs behind the other panels, list the part of it that stands by itself.

        Give each panel's bounding box as fractions of the image: x0 and y0 are its left and top edges, x1 and y1 \
        its right and bottom edges, where 0,0 is the image's top-left corner and 1,1 its bottom-right. Include the \
        panel's border and any balloon that pokes out of it. Be as accurate as you can.

        If the page is a single picture (a cover, a splash page), or is not a story page at all (an advertisement, \
        credits, a pin-up, a text page), answer with an empty list.
        """
    }

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "panels": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": ["x0": ["type": "number"], "y0": ["type": "number"], "x1": ["type": "number"], "y1": ["type": "number"]],
                    "required": ["x0", "y0", "x1", "y1"],
                    "additionalProperties": false,
                ] as [String: Any],
            ] as [String: Any],
        ],
        "required": ["panels"],
        "additionalProperties": false,
    ]

    /// Sends the page and returns the JSON text of the answer.
    private func ask(picture: Data, direction: ReadingDirection) async throws -> String {
        var body: [String: Any] = [
            "model": model.rawValue,
            "max_tokens": 16000,
            "output_config": ["format": ["type": "json_schema", "schema": Self.schema]],
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": picture.base64EncodedString()]],
                    ["type": "text", "text": Self.prompt(direction)],
                ],
            ]],
        ]
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.version, forHTTPHeaderField: "anthropic-version")
        if model.fallsBack {
            // A page the model's safety checks decline is passed to another model in the same request.
            body["fallbacks"] = "default"
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 180

        var waited = 0.0
        while true {
            let (data, response) = try await Self.send(request)
            // Should the hand-over option be turned down for this key or model, ask again without it.
            if response.statusCode == 400, body["fallbacks"] != nil {
                body["fallbacks"] = nil
                request.setValue(nil, forHTTPHeaderField: "anthropic-beta")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                continue
            }
            // Too many requests, or Anthropic overloaded: worth waiting a moment, a couple of times.
            if [429, 500, 502, 503, 529].contains(response.statusCode), waited < 20 {
                let pause = min(15, max(2, Double(response.value(forHTTPHeaderField: "retry-after") ?? "") ?? 4))
                waited += pause
                try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
                continue
            }
            try Self.verify(response, data)
            guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadable }
            let reason = reply["stop_reason"] as? String
            if reason == "refusal" { throw Failure.declined }
            guard reason == "end_turn", let content = reply["content"] as? [[String: Any]],
                  let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String else { throw Failure.unreadable }
            return text
        }
    }

    private static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.unreachable("no answer") }
            return (data, http)
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unreachable(error.localizedDescription)
        }
    }

    private static func verify(_ response: HTTPURLResponse, _ data: Data) throws {
        switch response.statusCode {
        case 200..<300: return
        case 401, 403: throw Failure.keyRejected
        case 429: throw Failure.busy
        default:
            let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (reply?["error"] as? [String: Any])?["message"] as? String
            throw Failure.server(response.statusCode, message ?? "no details")
        }
    }

    private static func jpeg(of image: CGImage) -> Data? {
        let scale = min(1, Double(longSide) / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, small, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// The reader's Anthropic API key, kept in the keychain rather than in the app's preferences.
public enum ClaudeKey {
    private static let service = "com.patlaplante.ComicViewer.anthropic", account = "api-key"
    private static var query: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] }

    public static var stored: String? {
        var item: CFTypeRef?
        var search = query
        search[kSecReturnData] = true
        search[kSecMatchLimit] = kSecMatchLimitOne
        guard SecItemCopyMatching(search as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Saves the key; an empty one removes it. False when the keychain refused.
    @discardableResult
    public static func store(_ key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        guard !key.isEmpty else { return true }
        var item = query
        item[kSecValueData] = Data(key.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
