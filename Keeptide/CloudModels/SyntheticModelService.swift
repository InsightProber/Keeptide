#if DEBUG
import Foundation

/// Synthetic providers' answers to the requests a person makes, for a Debug build's UI tests, from connections kept in
/// memory: Anthropic's Messages and OpenAI's Responses, each streamed as its provider streams them, from this Mac.
/// Nothing leaves the Mac. Each key the synthetic model lister takes, one with "-synthetic-" in it, is answered as it
/// says: one with "-offline-" in it can't reach the provider, and any key without "-synthetic-" can't either; one with
/// "-refused-" in it isn't taken, as a key revoked since it was added; one with "-holds-" in it sends its first word
/// and then holds the rest until the request is stopped, so that a test sees a request under way. Otherwise the text
/// in an image is "Synthetic text in image", a text is translated as "Synthetic translation: " and the text, and an
/// image read and translated in one request is answered with both, each between its tags.
final class SyntheticModelService: URLProtocol {
    /// What the synthetic providers read in every image.
    private static let textInImage = "Synthetic text in image"
    /// What the synthetic providers write before the text they translate.
    private static let translationPrefix = "Synthetic translation: "

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let wire = Wire(url) else { return answer(url, status: 404, chunks: []) }
        let key = wire.key(of: request) ?? ""
        guard key.contains("-synthetic-"), !key.contains("-offline-") else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        guard !key.contains("-refused-") else {
            return answer(url, status: 401, chunks: [Self.json(wire.rejection)], contentType: "application/json")
        }
        let body = Self.body(of: request).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let asked = Asked(body ?? [:], wire: wire)
        let reply = asked.reply
        // The first word comes on its own, and the rest after it.
        let split = reply.firstIndex(of: " ") ?? reply.endIndex
        let parts = [String(reply[..<split]), String(reply[split...])].filter { !$0.isEmpty }
        let events = wire.events(model: asked.model, parts: parts, input: asked.tokens,
                                 output: max(1, reply.count / 4))
        guard key.contains("-holds-") else { return answer(url, status: 200, chunks: events.all) }
        answer(url, status: 200, chunks: events.beforeHolding, finishes: false)
    }

    override func stopLoading() {}

    /// Answers with `status` and `chunks`, each as it comes, and ends the answer unless it holds the rest.
    private func answer(_ url: URL, status: Int, chunks: [Data], contentType: String = "text/event-stream",
                        finishes: Bool = true) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": contentType])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        if finishes { client?.urlProtocolDidFinishLoading(self) }
    }

    /// The body a request carries, given whole or as a stream.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    fileprivate static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// What a request asked for: the model, its instructions, the text it was given, and whether it was given an image.
    private struct Asked {
        let model: String
        let instructions: String
        let texts: [String]
        let hasImage: Bool

        init(_ body: [String: Any], wire: Wire) {
            model = body["model"] as? String ?? ""
            var texts: [String] = []
            var hasImage = false
            let (instructionsKey, inputKey) = switch wire {
            case .anthropic: ("system", "messages")
            case .openAI: ("instructions", "input")
            }
            instructions = body[instructionsKey] as? String ?? ""
            for message in body[inputKey] as? [[String: Any]] ?? [] {
                for part in message["content"] as? [[String: Any]] ?? [] {
                    switch part["type"] as? String {
                    case "text", "input_text": texts.append(part["text"] as? String ?? "")
                    case "image", "input_image": hasImage = true
                    default: break
                    }
                }
            }
            self.texts = texts
            self.hasImage = hasImage
        }

        /// The synthetic answer: the text in the image, a translation of the text, or both between their tags.
        var reply: String {
            let translated = SyntheticModelService.translationPrefix
            guard hasImage else { return translated + texts.joined(separator: "\n") }
            let read = SyntheticModelService.textInImage
            guard instructions.contains("<\(PromptTask.translationTag)>") else { return read }
            let text = PromptTask.imageTextTag
            let translation = PromptTask.translationTag
            return "<\(text)>\(read)</\(text)><\(translation)>\(translated)\(read)</\(translation)>"
        }

        /// Roughly how many tokens the request took, an image as many as a small one does.
        var tokens: Int {
            max(1, (instructions.count + texts.reduce(0) { $0 + $1.count }) / 4 + (hasImage ? 1_000 : 0))
        }
    }

    /// How a provider's requests and streamed answers are shaped, told by where a request goes.
    private enum Wire {
        case anthropic
        case openAI

        init?(_ url: URL) {
            switch (url.host(), url.path()) {
            case ("api.anthropic.com", "/v1/messages"): self = .anthropic
            case ("api.openai.com", "/v1/responses"): self = .openAI
            default: return nil
            }
        }

        /// The header the key goes in, with the key.
        func key(of request: URLRequest) -> String? {
            switch self {
            case .anthropic: request.value(forHTTPHeaderField: "x-api-key")
            case .openAI: request.value(forHTTPHeaderField: "Authorization")
            }
        }

        /// What the provider answers a key it doesn't take with.
        var rejection: [String: Any] {
            switch self {
            case .anthropic:
                ["type": "error", "error": ["type": "authentication_error", "message": "invalid x-api-key"]]
            case .openAI:
                ["error": ["message": "Incorrect API key provided.", "type": "invalid_request_error",
                           "param": NSNull(), "code": "invalid_api_key"]]
            }
        }

        /// A streamed answer of `parts` from `model`, each a delta of its own, that used `input` and `output` tokens:
        /// all of it, and what comes before the rest is held.
        func events(model: String, parts: [String], input: Int,
                    output: Int) -> (all: [Data], beforeHolding: [Data]) {
            switch self {
            case .anthropic:
                let start = Self.event("message_start", [
                    "type": "message_start",
                    "message": ["id": "msg_synthetic", "type": "message", "role": "assistant", "model": model,
                                "content": [], "stop_reason": NSNull(),
                                "usage": ["input_tokens": input, "output_tokens": 1]],
                ])
                let block = Self.event("content_block_start", [
                    "type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""],
                ])
                let deltas = parts.map { part in
                    Self.event("content_block_delta", [
                        "type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": part],
                    ])
                }
                let end = [
                    Self.event("content_block_stop", ["type": "content_block_stop", "index": 0]),
                    Self.event("message_delta", [
                        "type": "message_delta", "delta": ["stop_reason": "end_turn", "stop_sequence": NSNull()],
                        "usage": ["output_tokens": output],
                    ]),
                    Self.event("message_stop", ["type": "message_stop"]),
                ]
                return ([start, block] + deltas + end, [start, block] + deltas.prefix(1))
            case .openAI:
                let created = Self.event("response.created", [
                    "type": "response.created", "sequence_number": 0,
                    "response": ["id": "resp_synthetic", "object": "response", "status": "in_progress",
                                 "model": model, "output": [], "usage": NSNull()],
                ])
                let deltas = parts.enumerated().map { index, part in
                    Self.event("response.output_text.delta", [
                        "type": "response.output_text.delta", "sequence_number": index + 1,
                        "item_id": "msg_synthetic", "output_index": 0, "content_index": 0, "delta": part,
                    ])
                }
                let completed = Self.event("response.completed", [
                    "type": "response.completed", "sequence_number": parts.count + 1,
                    "response": ["id": "resp_synthetic", "status": "completed",
                                 "usage": ["input_tokens": input, "output_tokens": output,
                                           "total_tokens": input + output]],
                ])
                return ([created] + deltas + [completed], [created] + deltas.prefix(1))
            }
        }

        /// A server-sent event named `name` carrying `data` as JSON.
        private static func event(_ name: String, _ data: [String: Any]) -> Data {
            Data("event: \(name)\ndata: ".utf8) + SyntheticModelService.json(data) + Data("\n\n".utf8)
        }
    }
}
#endif
