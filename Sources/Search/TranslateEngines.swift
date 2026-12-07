import Foundation
import NaturalLanguage

// Multi-engine translation client for opt-in local AI (Ollama, LM Studio),
// cloud LLMs (OpenAI, Anthropic, Gemini, OpenRouter, Custom OpenAI-compatible)
// and DeepL. Apple's on-device Translation framework remains the default path
// in Translate.swift and never calls into this file.
//
// Security: ephemeral cookie-free session, no redirects (so API keys never
// leave their intended host), HTTPS-only for remote endpoints, loopback HTTP
// permitted only for local engines or test mocks, and key scrubbing on errors.

enum TranslateEngineError: LocalizedError, Equatable {
    case missingKey(TranslateEngine)
    case invalidEndpoint
    case http(Int, String)
    case unreadableResponse
    case network(String)

    var errorDescription: String? {
        switch self {
        case .missingKey(let engine):
            return "Add an API key for \(engine.fallbackTitle) in Settings › Browsing › Pages."
        case .invalidEndpoint:
            return "The translation server address must use HTTPS (or localhost for local models)."
        case .http(let code, let detail):
            return detail.isEmpty ? "The translation service returned HTTP \(code)." : "\(detail) (\(code))"
        case .unreadableResponse:
            return "The translation service returned an unexpected response."
        case .network(let message):
            return message
        }
    }
}

final class TranslateClient: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = TranslateClient()

    private var session: URLSession {
        ProxyNetwork.kept("translate") {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
            configuration.timeoutIntervalForRequest = 45
            configuration.timeoutIntervalForResource = 120
            ProxyNetwork.stamp(configuration)
            return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Refuse redirects so credentials/keys are never forwarded elsewhere.
        completionHandler(nil)
    }

    // MARK: - URL resolution and validation

    static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return lower == "127.0.0.1" || lower == "::1" || lower == "localhost"
    }

    /// Appends a relative path segment onto `baseURL` without losing any query
    /// parameters (e.g. `?api-version=2024-06-01` on Azure/custom gateways).
    static func appendingPath(_ segment: String, to baseURL: URL) -> URL {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL.appendingPathComponent(segment)
        }
        let cleanSegment = segment.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let basePath = comps.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if basePath.hasSuffix(cleanSegment) {
            return baseURL
        }
        comps.percentEncodedPath = "/" + (basePath.isEmpty ? cleanSegment : "\(basePath)/\(cleanSegment)")
        return comps.url ?? baseURL.appendingPathComponent(segment)
    }

    static func resolvedBaseURL(for engine: TranslateEngine, customEndpoint: String, apiKey: String?) -> URL? {
        if Store.testing, let mock = TranslateEngine.mockBaseURL {
            return mock.appendingPathComponent(engine.rawValue)
        }
        let raw: String
        if engine.supportsCustomEndpoint {
            let trimmed = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            raw = trimmed.isEmpty ? engine.defaultBaseURLString : trimmed
        } else if engine == .deepL {
            let isFree = (apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(":fx")
            raw = isFree ? "https://api-free.deepl.com/v2" : "https://api.deepl.com/v2"
        } else {
            raw = engine.defaultBaseURLString
        }
        guard !raw.isEmpty, var comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty,
              comps.user == nil, comps.password == nil
        else { return nil }
        if engine == .ollama || engine == .lmStudio {
            guard (scheme == "http" || scheme == "https"), isLoopbackHost(host) else { return nil }
        } else if engine == .customOpenAI {
            if scheme == "http" {
                guard isLoopbackHost(host) else { return nil }
            } else if scheme != "https" {
                return nil
            }
        } else {
            guard scheme == "https" else { return nil }
        }
        if comps.percentEncodedPath.hasSuffix("/") && comps.percentEncodedPath.count > 1 {
            comps.percentEncodedPath = String(comps.percentEncodedPath.dropLast())
        }
        return comps.url
    }

    // MARK: - Public translation API

    /// Translates a batch of strings using the configured external/local engine.
    func translate(
        _ texts: [String],
        from sourceCode: String?,
        to targetCode: String,
        options: TranslateOptions,
        apiKey: String?,
        pageContext: String? = nil
    ) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        if options.engine.needsKey, (apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw TranslateEngineError.missingKey(options.engine)
        }
        guard let base = Self.resolvedBaseURL(for: options.engine, customEndpoint: options.customEndpoint, apiKey: apiKey) else {
            throw TranslateEngineError.invalidEndpoint
        }
        if options.engine == .deepL {
            return try await translateDeepL(texts, from: sourceCode, to: targetCode, baseURL: base, apiKey: apiKey ?? "")
        }
        return try await translateLLMChunks(
            texts,
            from: sourceCode,
            to: targetCode,
            options: options,
            baseURL: base,
            apiKey: apiKey,
            pageContext: pageContext
        )
    }

    /// Lightweight connectivity & auth verification for Settings using the
    /// user's preferred target language.
    func testConnection(options: TranslateOptions, apiKey: String?, targetCode: String = "zh-Hans") async throws -> String {
        let isEnglishTarget = PageTranslator.same(Locale.Language(identifier: targetCode), Locale.Language(identifier: "en"))
        let sample = isEnglishTarget ? "Bonjour le monde" : "Hello world"
        let source = isEnglishTarget ? "fr" : "en"
        let out = try await translate(
            [sample],
            from: source,
            to: targetCode,
            options: options,
            apiKey: apiKey,
            pageContext: nil
        )
        return out.first ?? ""
    }

    // MARK: - DeepL v2

    static func deepLTargetCode(_ code: String) -> String {
        let lower = code.lowercased()
        switch lower {
        case "zh", "zh-hans", "zh-cn", "zh-sg": return "ZH-HANS"
        case "zh-hant", "zh-tw", "zh-hk": return "ZH-HANT"
        case "en", "en-us": return "EN-US"
        case "en-gb": return "EN-GB"
        case "pt", "pt-br": return "PT-BR"
        case "pt-pt": return "PT-PT"
        default:
            let base = lower.split(separator: "-").first.map(String.init) ?? lower
            return base.uppercased()
        }
    }

    static func deepLSourceCode(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        let lower = code.lowercased()
        if lower.hasPrefix("zh") { return "ZH" }
        let base = lower.split(separator: "-").first.map(String.init) ?? lower
        return base.uppercased()
    }

    private func translateDeepL(
        _ texts: [String],
        from sourceCode: String?,
        to targetCode: String,
        baseURL: URL,
        apiKey: String
    ) async throws -> [String] {
        var results = Array(repeating: "", count: texts.count)
        let chunkSize = 40
        var offset = 0
        while offset < texts.count {
            try Task.checkCancellation()
            let end = min(offset + chunkSize, texts.count)
            let chunk = Array(texts[offset..<end])
            let endpoint = Self.appendingPath("translate", to: baseURL)
            var body: [String: Any] = [
                "text": chunk,
                "target_lang": Self.deepLTargetCode(targetCode),
                "preserve_formatting": true,
            ]
            if let src = Self.deepLSourceCode(sourceCode) {
                body["source_lang"] = src
            }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            let data = try await sendWithRetry(request, apiKey: apiKey)
            struct DeepLResponse: Decodable {
                struct Item: Decodable { let text: String }
                let translations: [Item]
            }
            guard let decoded = try? JSONDecoder().decode(DeepLResponse.self, from: data),
                  decoded.translations.count == chunk.count
            else {
                throw TranslateEngineError.unreadableResponse
            }
            for (i, item) in decoded.translations.enumerated() {
                results[offset + i] = item.text
            }
            offset = end
        }
        return results
    }

    // MARK: - Structured LLM batch translation

    static func chooseTag(for texts: [String]) -> String {
        let base = "seg"
        if !texts.contains(where: { $0.contains("</\(base)>") || $0.contains("<\(base) ") }) {
            return base
        }
        for i in 1...16 {
            let candidate = "seg\(i)"
            if !texts.contains(where: { $0.contains("</\(candidate)>") || $0.contains("<\(candidate) ") }) {
                return candidate
            }
        }
        return "trseg"
    }

    static func buildSystemPrompt(
        sourceCode: String?,
        targetCode: String,
        tag: String,
        tone: TranslateTone,
        glossary: String,
        pageContext: String?
    ) -> String {
        let targetName = PageTranslator.name(targetCode)
        let sourceDesc = sourceCode.map { PageTranslator.name($0) } ?? "the source language"
        var lines: [String] = [
            "You are a professional web page translator.",
            "Translate each numbered <\(tag) id=\"N\">...</\(tag)> segment from \(sourceDesc) into \(targetName) (\(targetCode)).",
            tone.promptInstruction,
            "Rules:",
            "1. Return ONLY the translated <\(tag) id=\"N\">...</\(tag)> segments in the exact same order and with the exact same id numbers.",
            "2. Preserve inline placeholders such as [1], [2], ⟦0⟧, code snippets, URLs, emails, and HTML/Markdown markers verbatim in natural positions.",
            "3. If a segment is already in \(targetName), return it unchanged inside its <\(tag)> tags.",
            "4. Never add explanations, notes, or markdown code fences around the output.",
        ]
        if let context = pageContext?.trimmingCharacters(in: .whitespacesAndNewlines), !context.isEmpty {
            lines.append("Page context (for disambiguation only, do not translate unless in a segment): \(String(context.prefix(160)))")
        }
        let glossaryBlock = TranslateGlossary.promptBlock(for: glossary)
        if !glossaryBlock.isEmpty {
            lines.append(glossaryBlock)
        }
        return lines.joined(separator: "\n")
    }

    static func buildUserPrompt(_ texts: [String], tag: String) -> String {
        texts.enumerated().map { idx, text in
            "<\(tag) id=\"\(idx)\">\(text)</\(tag)>"
        }.joined(separator: "\n")
    }

    /// Strips `<think>...</think>` reasoning blocks emitted by models such as
    /// DeepSeek-R1 and Qwen3 before parsing segment tags.
    static func stripThinkingBlocks(_ text: String) -> String {
        text.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: [.regularExpression, .caseInsensitive])
    }

    /// Parses `<tag id="N">...</tag>` blocks back into an array matching `count`.
    /// Returns nil if any segment is missing, malformed, or unexpectedly empty
    /// for a non-empty input so the caller can fall back safely without misaligning.
    static func parseBatchResponse(_ raw: String, count: Int, tag: String, originals: [String]? = nil) -> [String]? {
        let withoutThink = stripThinkingBlocks(raw)
        let trimmed = stripCodeFences(withoutThink).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let escapedTag = NSRegularExpression.escapedPattern(for: tag)
        let pattern = "<\(escapedTag)\\s+id=[\"']?(\\d+)[\"']?\\s*>([\\s\\S]*?)</\(escapedTag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
        let matches = regex.matches(in: trimmed, range: nsRange)
        if !matches.isEmpty {
            var map: [Int: String] = [:]
            for match in matches {
                guard match.numberOfRanges == 3,
                      let idRange = Range(match.range(at: 1), in: trimmed),
                      let bodyRange = Range(match.range(at: 2), in: trimmed),
                      let id = Int(trimmed[idRange]),
                      id >= 0 && id < count
                else { continue }
                map[id] = String(trimmed[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if map.count == count {
                let ordered = (0..<count).map { map[$0] ?? "" }
                if let originals, originals.count == count {
                    for i in 0..<count {
                        if !originals[i].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ordered[i].isEmpty {
                            return nil
                        }
                    }
                }
                return ordered
            }
        }
        if count == 1 {
            // Single-segment fallback when a small local model omits wrapper tags.
            let stripped = trimmed
                .replacingOccurrences(of: "<\(escapedTag)[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: "</\(escapedTag)>", with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { return [stripped] }
        }
        return nil
    }

    private static func stripCodeFences(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return text }
        var lines = trimmed.components(separatedBy: "\n")
        if !lines.isEmpty, lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if !lines.isEmpty, lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private func translateLLMChunks(
        _ texts: [String],
        from sourceCode: String?,
        to targetCode: String,
        options: TranslateOptions,
        baseURL: URL,
        apiKey: String?,
        pageContext: String?
    ) async throws -> [String] {
        // Pack into context-rich batches (~14 items or ~4,500 chars per batch)
        // and run up to 3 batches concurrently for cloud APIs (2 for local models).
        var chunks: [(start: Int, items: [String])] = []
        var cursor = 0
        let maxItems = options.engine.isLocal ? 8 : 14
        let maxChars = options.engine.isLocal ? 2400 : 4500
        while cursor < texts.count {
            var items: [String] = []
            var chars = 0
            let start = cursor
            while cursor < texts.count && items.count < maxItems && (items.isEmpty || chars + texts[cursor].count <= maxChars) {
                items.append(texts[cursor])
                chars += texts[cursor].count
                cursor += 1
            }
            chunks.append((start, items))
        }
        if chunks.count == 1 {
            return try await translateSingleLLMChunk(
                chunks[0].items, from: sourceCode, to: targetCode,
                options: options, baseURL: baseURL, apiKey: apiKey, pageContext: pageContext
            )
        }
        let maxConcurrent = options.engine.isLocal ? 2 : 3
        var results = Array(repeating: "", count: texts.count)
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            var nextIndex = 0
            func scheduleNext() {
                guard nextIndex < chunks.count else { return }
                let chunk = chunks[nextIndex]
                nextIndex += 1
                group.addTask {
                    let translated = try await self.translateSingleLLMChunk(
                        chunk.items, from: sourceCode, to: targetCode,
                        options: options, baseURL: baseURL, apiKey: apiKey, pageContext: pageContext
                    )
                    return (chunk.start, translated)
                }
            }
            for _ in 0..<min(maxConcurrent, chunks.count) { scheduleNext() }
            while let (start, translated) = try await group.next() {
                for (i, value) in translated.enumerated() {
                    results[start + i] = value
                }
                scheduleNext()
            }
        }
        return results
    }

    private func translateSingleLLMChunk(
        _ texts: [String],
        from sourceCode: String?,
        to targetCode: String,
        options: TranslateOptions,
        baseURL: URL,
        apiKey: String?,
        pageContext: String?
    ) async throws -> [String] {
        try Task.checkCancellation()
        let tag = Self.chooseTag(for: texts)
        let systemPrompt = Self.buildSystemPrompt(
            sourceCode: sourceCode,
            targetCode: targetCode,
            tag: tag,
            tone: options.tone,
            glossary: options.glossary,
            pageContext: pageContext
        )
        let userPrompt = Self.buildUserPrompt(texts, tag: tag)
        let raw = try await invokeLLM(
            system: systemPrompt,
            user: userPrompt,
            options: options,
            baseURL: baseURL,
            apiKey: apiKey
        )
        if let parsed = Self.parseBatchResponse(raw, count: texts.count, tag: tag, originals: texts) {
            return parsed
        }
        // Misaligned batch: recursively bisect down to single segments so no
        // paragraph is dropped or shifted.
        if texts.count > 1 {
            let mid = texts.count / 2
            let left = try await translateSingleLLMChunk(
                Array(texts[..<mid]), from: sourceCode, to: targetCode,
                options: options, baseURL: baseURL, apiKey: apiKey, pageContext: pageContext
            )
            let right = try await translateSingleLLMChunk(
                Array(texts[mid...]), from: sourceCode, to: targetCode,
                options: options, baseURL: baseURL, apiKey: apiKey, pageContext: pageContext
            )
            return left + right
        }
        return texts
    }

    private func invokeLLM(
        system: String,
        user: String,
        options: TranslateOptions,
        baseURL: URL,
        apiKey: String?
    ) async throws -> String {
        let model = options.effectiveModel
        switch options.engine {
        case .anthropic:
            let endpoint = Self.appendingPath("messages", to: baseURL)
            let estimatedTokens = min(8192, max(4096, user.count * 2))
            let body: [String: Any] = [
                "model": model,
                "max_tokens": estimatedTokens,
                "temperature": 0.2,
                "system": system,
                "messages": [["role": "user", "content": user]],
            ]
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let apiKey, !apiKey.isEmpty {
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let data = try await sendWithRetry(request, apiKey: apiKey)
            struct AnthropicResp: Decodable {
                struct Block: Decodable { let type: String?; let text: String? }
                let content: [Block]?
            }
            guard let decoded = try? JSONDecoder().decode(AnthropicResp.self, from: data),
                  let text = decoded.content?.compactMap({ $0.type == "text" ? $0.text : nil }).joined(),
                  !text.isEmpty
            else { throw TranslateEngineError.unreadableResponse }
            return text

        case .gemini:
            let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
            let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
            let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: allowed) ?? cleanModel
            let endpoint = Self.appendingPath("models/\(encodedModel):generateContent", to: baseURL)
            let body: [String: Any] = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": user]]]],
                "generationConfig": ["temperature": 0.2],
            ]
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let apiKey, !apiKey.isEmpty {
                request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let data = try await sendWithRetry(request, apiKey: apiKey)
            struct GeminiResp: Decodable {
                struct Candidate: Decodable {
                    struct Content: Decodable {
                        struct Part: Decodable { let text: String?; let thought: Bool? }
                        let parts: [Part]?
                    }
                    let content: Content?
                }
                let candidates: [Candidate]?
            }
            guard let decoded = try? JSONDecoder().decode(GeminiResp.self, from: data),
                  let parts = decoded.candidates?.first?.content?.parts
            else { throw TranslateEngineError.unreadableResponse }
            let text = parts.filter { $0.thought != true }.compactMap(\.text).joined()
            guard !text.isEmpty else { throw TranslateEngineError.unreadableResponse }
            return text

        case .openAI, .openRouter, .ollama, .lmStudio, .customOpenAI:
            let endpoint = Self.appendingPath("chat/completions", to: baseURL)
            let body: [String: Any] = [
                "model": model,
                "temperature": 0.2,
                "messages": [
                    ["role": "system", "content": system],
                    ["role": "user", "content": user],
                ],
            ]
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let apiKey, !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            if options.engine == .openRouter {
                request.setValue("Search Browser", forHTTPHeaderField: "X-Title")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let data = try await sendWithRetry(request, apiKey: apiKey)
            struct OpenAIResp: Decodable {
                struct Choice: Decodable {
                    struct Msg: Decodable { let content: String? }
                    let message: Msg?
                }
                let choices: [Choice]?
            }
            guard let decoded = try? JSONDecoder().decode(OpenAIResp.self, from: data),
                  let text = decoded.choices?.first?.message?.content,
                  !text.isEmpty
            else { throw TranslateEngineError.unreadableResponse }
            return text

        case .apple, .deepL:
            throw TranslateEngineError.unreadableResponse
        }
    }

    // MARK: - Network helper with bounded retry

    private func sendWithRetry(_ request: URLRequest, apiKey: String?) async throws -> Data {
        let maxAttempts = 3
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt + 1 < maxAttempts {
                    try await Task.sleep(for: .milliseconds(350 * (attempt + 1)))
                    continue
                }
                let cleaned = TranslateKeys.scrub(error.localizedDescription, key: apiKey)
                throw TranslateEngineError.network(cleaned)
            }
            guard let http = response as? HTTPURLResponse else {
                throw TranslateEngineError.unreadableResponse
            }
            if (200..<300).contains(http.statusCode) {
                return data
            }
            let retryable = http.statusCode == 429 || http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504
            if retryable, attempt + 1 < maxAttempts {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                let delayMs = min(max(Int((retryAfter ?? 0) * 1000), 400 * (attempt + 1)), 4000)
                try await Task.sleep(for: .milliseconds(delayMs))
                continue
            }
            let message = Self.extractErrorMessage(from: data, apiKey: apiKey)
            throw TranslateEngineError.http(http.statusCode, message)
        }
        throw TranslateEngineError.unreadableResponse
    }

    private static func extractErrorMessage(from data: Data, apiKey: String?) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                return TranslateKeys.scrub(msg, key: apiKey)
            }
            if let msg = json["message"] as? String {
                return TranslateKeys.scrub(msg, key: apiKey)
            }
        }
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return TranslateKeys.scrub(String(text.prefix(180)), key: apiKey)
        }
        return ""
    }
}

// MARK: - Script-aware language detection

enum TranslateLanguageDetector {
    /// Fast script-based identification for short non-Latin blocks (e.g. a 10-char
    /// Chinese/Japanese/Korean heading on an English page) that Apple's
    /// NLLanguageRecognizer misses below 40 characters. Latin blocks under 40 chars
    /// still fall back to `page` so mixed English/French UI labels stay consistent.
    nonisolated static func detectBlock(_ text: String, page: String, recognizer: NLLanguageRecognizer) -> String {
        if let scriptLang = distinctScriptLanguage(text, recognizer: recognizer) {
            return scriptLang
        }
        guard text.count >= 40 else { return page }
        recognizer.reset()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
              best.key != .undetermined, best.value >= 0.8
        else { return page }
        return PageTranslator.code(Locale.Language(identifier: best.key.rawValue))
    }

    nonisolated static func distinctScriptLanguage(_ text: String, recognizer: NLLanguageRecognizer? = nil) -> String? {
        var han = 0, kana = 0, hangul = 0, cyrillic = 0, arabic = 0, thai = 0, latin = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                han += 1
            } else if (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) {
                kana += 1
            } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) {
                hangul += 1
            } else if (0x0400...0x04FF).contains(v) {
                cyrillic += 1
            } else if (0x0600...0x06FF).contains(v) {
                arabic += 1
            } else if (0x0E00...0x0E7F).contains(v) {
                thai += 1
            } else if (0x0041...0x007A).contains(v) || (0x00C0...0x024F).contains(v) {
                latin += 1
            }
        }
        let nonLatin = han + kana + hangul + cyrillic + arabic + thai
        // CJK characters carry ~4x the semantic density of a single Latin letter,
        // so mixed technical sentences like "Use SwiftUI 来构建应用" still detect as CJK.
        let weighted = han * 4 + (kana + hangul) * 3 + (cyrillic + arabic + thai) * 2
        guard nonLatin >= 3, weighted >= latin else { return nil }
        if kana >= 2 && (kana + han) >= 3 { return "ja" }
        if hangul >= 3 { return "ko" }
        if han >= 3 && kana == 0 {
            let rec = recognizer ?? NLLanguageRecognizer()
            rec.reset()
            rec.processString(text)
            if let dom = rec.dominantLanguage {
                let code = PageTranslator.code(Locale.Language(identifier: dom.rawValue))
                if code == "zh-Hant" { return "zh-Hant" }
            }
            return "zh-Hans"
        }
        if thai >= 5 { return "th" }
        if arabic >= 5 { return "ar" }
        if cyrillic >= 6 {
            let rec = recognizer ?? NLLanguageRecognizer()
            rec.reset()
            rec.processString(text)
            if let dom = rec.dominantLanguage, dom != .undetermined {
                return PageTranslator.code(Locale.Language(identifier: dom.rawValue))
            }
        }
        return nil
    }
}
