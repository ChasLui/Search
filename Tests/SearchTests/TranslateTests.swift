import AppKit
import Foundation
import WebKit
import XCTest
@testable import Search

/// Translate Page's sentence marks, language checks, glossary, batch protocol,
/// DeepL mapping, keychain test storage, and site rules: pure functions.
final class TranslateTests: XCTestCase {
    func testJoinedMarksEachPartButTheFirst() {
        XCTAssertEqual(PageTranslator.joined(["Visit", "the museum", "today."], gaps: [false, true, true]),
                       "Visit [1]the museum [2]today.")
        XCTAssertEqual(PageTranslator.joined(["un", "deux"], gaps: [false, false]), "un[1]deux")
        XCTAssertEqual(PageTranslator.joined(["seul"], gaps: [false]), "seul")
    }

    func testJoinedRefusesTextThatLooksLikeAMark() {
        XCTAssertNil(PageTranslator.joined(["See note", "[3]", "below"], gaps: [false, true, true]))
        XCTAssertNil(PageTranslator.joined(["Paris[12] is", "big"], gaps: [false, true]))
        XCTAssertNotNil(PageTranslator.joined(["Paris [a] is", "big"], gaps: [false, true]))
    }

    func testSplitBackIntoPieces() {
        XCTAssertEqual(PageTranslator.split("Visitez [1]le musée [2]aujourd'hui.", count: 3), ["Visitez", "le musée", "aujourd'hui."])
        XCTAssertEqual(PageTranslator.split("a[1][2]c", count: 3), ["a", "", "c"])
        XCTAssertEqual(PageTranslator.split("seul", count: 1), ["seul"])
    }

    func testSplitRefusesLostMovedOrExtraMarks() {
        XCTAssertNil(PageTranslator.split("Visitez le musée [2]aujourd'hui.", count: 3), "a mark lost")
        XCTAssertNil(PageTranslator.split("Visitez [2]le musée [1]aujourd'hui.", count: 3), "out of order")
        XCTAssertNil(PageTranslator.split("Visitez [1]le [1]musée [2]aujourd'hui.", count: 3), "one twice")
        XCTAssertNil(PageTranslator.split("[1]a[2]b[3]c", count: 3), "one more")
    }

    func testRoundTripThroughAStandIn() {
        let parts = ["Le", "Louvre", "est à", "Paris", "."]
        let gaps = [false, true, true, true, false]
        guard let line = PageTranslator.joined(parts, gaps: gaps) else { return XCTFail("no line") }
        XCTAssertEqual(PageTranslator.split("[fr→en] " + line, count: parts.count), ["[fr→en] Le", "Louvre", "est à", "Paris", "."])
    }

    func testBlocksKeepTheirOwnLanguageOnlyWhenClear() {
        let english = "The quick brown fox jumps over the lazy dog while the band plays on the square."
        let german = "Der schnelle braune Fuchs springt über den faulen Hund, während die Kapelle auf dem Platz spielt."
        let short = "OK merci"
        XCTAssertEqual(PageTranslator.languages(of: [english, german, short], page: "fr"), ["en", "de", "fr"])
    }

    func testShortCJKJapaneseKoreanBlocksDetectedAccurately() {
        let samples = [
            "沉浸式双语翻译测试段落",
            "これは日本語のテスト見出しです",
            "한국어 번역 테스트 문장입니다",
            "Use SwiftUI and WebKit 来构建高性能原生应用",
            "OK merci",
        ]
        XCTAssertEqual(PageTranslator.languages(of: samples, page: "en"), ["zh-Hans", "ja", "ko", "zh-Hans", "en"])
        // Short Chinese on an <html lang="en"> page must NOT fall back to English hint.
        let detectedShort = PageTranslator.detect("请帮我翻译", hint: "en").map(PageTranslator.code)
        XCTAssertEqual(detectedShort, "zh-Hans")
    }

    func testPageLanguageFallsBackToTheLangAttribute() {
        XCTAssertEqual(PageTranslator.detect("", hint: "fr-FR").map(PageTranslator.code), "fr")
        XCTAssertEqual(PageTranslator.detect("Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.", hint: "en").map(PageTranslator.code), "fr")
        XCTAssertNil(PageTranslator.detect("", hint: nil))
    }

    func testCodesAndNames() {
        XCTAssertEqual(PageTranslator.code(Locale.Language(identifier: "fr-FR")), "fr")
        XCTAssertEqual(PageTranslator.code(Locale.Language(identifier: "zh-Hant")), "zh-Hant")
        XCTAssertEqual(PageTranslator.name("fr"), "French")
        XCTAssertTrue(PageTranslator.same(Locale.Language(identifier: "en-US"), Locale.Language(identifier: "en")))
        XCTAssertFalse(PageTranslator.same(Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "zh-Hant")))
    }

    func testGlossaryParsingAndPromptFormatting() {
        let raw = """
        # comment ignored
        WebKit=WebKit
        RAG => 检索增强生成
        SwiftUI
        webkit = DuplicateIgnored
        LLM → 大语言模型; Agent=智能体
        """
        let entries = TranslateGlossary.parse(raw)
        XCTAssertEqual(entries, [
            TranslateGlossaryEntry(source: "WebKit", target: "WebKit"),
            TranslateGlossaryEntry(source: "RAG", target: "检索增强生成"),
            TranslateGlossaryEntry(source: "SwiftUI", target: "SwiftUI"),
            TranslateGlossaryEntry(source: "LLM", target: "大语言模型"),
            TranslateGlossaryEntry(source: "Agent", target: "智能体"),
        ])
        let prompt = TranslateGlossary.promptBlock(for: raw)
        XCTAssertTrue(prompt.contains("Keep \"WebKit\" verbatim"))
        XCTAssertTrue(prompt.contains("\"RAG\" -> \"检索增强生成\""))
    }

    func testStructuredLLMBatchParsingAndTagCollisionAvoidance() {
        let inputs = ["Hello </seg> world", "Second line"]
        let tag = TranslateClient.chooseTag(for: inputs)
        XCTAssertNotEqual(tag, "seg")

        let reply = """
        ```xml
        <\(tag) id="0">你好 </seg> 世界</\(tag)>
        <\(tag) id="1">第二行</\(tag)>
        ```
        """
        XCTAssertEqual(TranslateClient.parseBatchResponse(reply, count: 2, tag: tag), ["你好 </seg> 世界", "第二行"])
        // Missing segment fails cleanly so caller can bisect.
        XCTAssertNil(TranslateClient.parseBatchResponse("<\(tag) id=\"0\">只有一段</\(tag)>", count: 2, tag: tag))
        // Single-segment plain text fallback works for small local models.
        XCTAssertEqual(TranslateClient.parseBatchResponse("你好世界", count: 1, tag: "seg"), ["你好世界"])

        // DeepSeek-R1 / Qwen3 <think> blocks, uppercase <SEG ID>, and empty-segment rejection.
        let thinking = "<think>Let me translate carefully...</think>\n<SEG ID=\"0\">第一句</SEG>\n<SEG ID=\"1\">第二句</SEG>"
        XCTAssertEqual(
            TranslateClient.parseBatchResponse(thinking, count: 2, tag: "seg", originals: ["First", "Second"]),
            ["第一句", "第二句"]
        )
        XCTAssertNil(
            TranslateClient.parseBatchResponse("<seg id=\"0\">第一句</seg><seg id=\"1\"></seg>", count: 2, tag: "seg", originals: ["First", "Second"]),
            "Empty translation for non-empty input must fail batch check"
        )
    }

    func testDeepLCodeMappingAndEndpointSecurity() {
        XCTAssertEqual(TranslateClient.deepLTargetCode("zh-Hans"), "ZH-HANS")
        XCTAssertEqual(TranslateClient.deepLTargetCode("zh-Hant"), "ZH-HANT")
        XCTAssertEqual(TranslateClient.deepLTargetCode("en"), "EN-US")
        XCTAssertEqual(TranslateClient.deepLSourceCode("zh-Hans"), "ZH")
        XCTAssertEqual(TranslateClient.deepLSourceCode("fr-FR"), "FR")

        let mockSaved = TranslateEngine.mockBaseURL
        TranslateEngine.mockBaseURL = nil
        defer { TranslateEngine.mockBaseURL = mockSaved }

        XCTAssertEqual(
            TranslateClient.resolvedBaseURL(for: .deepL, customEndpoint: "", apiKey: "abc123:fx")?.host(),
            "api-free.deepl.com"
        )
        XCTAssertEqual(
            TranslateClient.resolvedBaseURL(for: .deepL, customEndpoint: "", apiKey: "abc123")?.host(),
            "api.deepl.com"
        )
        XCTAssertNil(TranslateClient.resolvedBaseURL(for: .customOpenAI, customEndpoint: "http://evil.example.com/v1", apiKey: nil))
        XCTAssertNotNil(TranslateClient.resolvedBaseURL(for: .customOpenAI, customEndpoint: "http://127.0.0.1:8080/v1", apiKey: nil))
        XCTAssertNotNil(TranslateClient.resolvedBaseURL(for: .customOpenAI, customEndpoint: "https://api.deepseek.com/v1", apiKey: nil))
        XCTAssertNil(TranslateClient.resolvedBaseURL(for: .ollama, customEndpoint: "https://remote.example.com/v1", apiKey: nil))
        XCTAssertNotNil(TranslateClient.resolvedBaseURL(for: .ollama, customEndpoint: "http://127.0.0.1:11434/v1", apiKey: nil))
        XCTAssertTrue(TranslateClient.isLoopbackHost("[::1]"))
        XCTAssertTrue(TranslateClient.isLoopbackHost("::1"))
        XCTAssertNotNil(TranslateClient.resolvedBaseURL(for: .ollama, customEndpoint: "http://[::1]:11434/v1", apiKey: nil))

        // Query-preserving path append (e.g. Azure OpenAI gateways).
        let azureBase = URL(string: "https://my-resource.openai.azure.com/openai/deployments/gpt4/?api-version=2024-06-01")!
        let resolvedAzure = TranslateClient.resolvedBaseURL(for: .customOpenAI, customEndpoint: azureBase.absoluteString, apiKey: nil)
        XCTAssertNotNil(resolvedAzure)
        let appended = TranslateClient.appendingPath("chat/completions", to: resolvedAzure!)
        XCTAssertEqual(appended.path, "/openai/deployments/gpt4/chat/completions")
        XCTAssertEqual(appended.query, "api-version=2024-06-01")

        // Curated language list available even without Apple list (macOS 14 / LLM engines).
        let merged = TranslateLanguages.merged(for: .openAI, appleSupported: [])
        XCTAssertTrue(merged.contains("zh-Hans") && merged.contains("en") && merged.contains("cs") && merged.contains("sv"))
    }

    @MainActor
    func testPerEngineModelEndpointIsolationAndStableCacheKeys() {
        TestWorld.enter()
        let prefs = Preferences()
        prefs.setTranslateModel("qwen2.5:7b", for: .ollama)
        prefs.setTranslateEndpoint("http://127.0.0.1:11434/v1", for: .ollama)
        prefs.setTranslateModel("gpt-4o-mini", for: .openAI)
        prefs.setTranslateEndpoint("https://api.deepseek.com/v1", for: .customOpenAI)

        XCTAssertEqual(prefs.translateModel(for: .ollama), "qwen2.5:7b")
        XCTAssertEqual(prefs.translateModel(for: .openAI), "gpt-4o-mini")
        XCTAssertEqual(prefs.translateModel(for: .anthropic), "")
        XCTAssertEqual(prefs.translateEndpoint(for: .ollama), "http://127.0.0.1:11434/v1")
        XCTAssertEqual(prefs.translateEndpoint(for: .customOpenAI), "https://api.deepseek.com/v1")

        let a = TranslateOptions(
            mode: .bilingual, style: .border, scope: .smart, engine: .customOpenAI,
            model: "m1", customEndpoint: "https://a.example.com/v1", tone: .accurate, glossary: "WebKit=WebKit",
            hoverTrigger: .option, inputEnabled: true, inputTarget: "", selectionButton: false, subtitlesEnabled: true
        )
        var b = a
        b.customEndpoint = "https://b.example.com/v1"
        XCTAssertNotEqual(a.cacheKeyPrefix, b.cacheKeyPrefix, "Different endpoints must not share cache keys")
        var c = a
        c.glossary = "WebKit=内核"
        XCTAssertNotEqual(a.cacheKeyPrefix, c.cacheKeyPrefix, "Different glossaries must not share cache keys")
    }

    func testInputTargetResolutionAndSiteHostNormalization() {
        XCTAssertEqual(
            PageTranslator.code(PageTranslator.resolveInputTarget(detected: Locale.Language(identifier: "zh-Hans"), pageHint: "en", configured: "")),
            "en"
        )
        XCTAssertEqual(
            PageTranslator.code(PageTranslator.resolveInputTarget(detected: Locale.Language(identifier: "en"), pageHint: "ja", configured: "")),
            "ja"
        )
        XCTAssertEqual(
            PageTranslator.code(PageTranslator.resolveInputTarget(detected: Locale.Language(identifier: "zh-Hans"), pageHint: "en", configured: "fr")),
            "fr"
        )
        XCTAssertEqual(TranslateSiteRule.host(from: URL(string: "https://www.GitHub.com/ChasLui/Search")), "github.com")
        XCTAssertNil(TranslateSiteRule.host(from: URL(string: "file:///tmp/a.html")))
    }

    @MainActor
    func testTranslateKeysStorageAndScrubbing() {
        TestWorld.enter()
        TranslateKeys.forgetAll()
        defer { TranslateKeys.forgetAll() }

        XCTAssertEqual(TranslateKeys.save("sk-test-secret-9876", for: .openAI), .kept)
        XCTAssertEqual(TranslateKeys.key(for: .openAI), "sk-test-secret-9876")
        XCTAssertEqual(TranslateKeys.hint(for: .openAI), "••••9876")
        let scrubbed = TranslateKeys.scrub("Bad key sk-test-secret-9876 rejected", key: "sk-test-secret-9876")
        XCTAssertFalse(scrubbed.contains("sk-test-secret-9876"))
        XCTAssertTrue(scrubbed.contains("••••9876"))
        TranslateKeys.forget(.openAI)
        XCTAssertNil(TranslateKeys.key(for: .openAI))
    }
}

/// Real loopback HTTP tests for OpenAI / Anthropic / Gemini / DeepL / retry / bisection.
final class TranslateEngineTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    private final class MockHTTPServer: @unchecked Sendable {
        let port: UInt16
        private let fd: Int32
        private let lock = NSLock()
        private var stopped = false

        init(handler: @escaping @Sendable (String, String) -> (Int, String)) throws {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { throw NSError(domain: "TranslateEngineTests", code: 1) }
            var yes: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(sock, 16) == 0 else {
                close(sock)
                throw NSError(domain: "TranslateEngineTests", code: 2)
            }
            var assigned = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &assigned) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(sock, $0, &len)
                }
            }
            self.port = UInt16(bigEndian: assigned.sin_port)
            self.fd = sock
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                while true {
                    let client = Darwin.accept(sock, nil, nil)
                    if client < 0 { break }
                    guard let self, !self.isStopped else { close(client); break }
                    DispatchQueue.global(qos: .userInitiated).async {
                        Self.handle(client: client, handler: handler)
                    }
                }
            }
        }

        private var isStopped: Bool {
            lock.lock(); defer { lock.unlock() }
            return stopped
        }

        func stop() {
            lock.lock(); stopped = true; lock.unlock()
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }

        private static func handle(client: Int32, handler: @Sendable (String, String) -> (Int, String)) {
            defer { Darwin.close(client) }
            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 8192)
            var expectedBodyLen: Int?
            var headerEndIdx: Int?
            while true {
                let n = Darwin.read(client, &buf, buf.count)
                if n <= 0 { break }
                raw.append(contentsOf: buf[0..<n])
                if headerEndIdx == nil, let range = raw.range(of: Data("\r\n\r\n".utf8)) {
                    headerEndIdx = range.upperBound
                    let headerStr = String(data: raw[..<range.lowerBound], encoding: .utf8) ?? ""
                    for line in headerStr.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            expectedBodyLen = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
                        }
                    }
                }
                if let hEnd = headerEndIdx, raw.count - hEnd >= (expectedBodyLen ?? 0) { break }
            }
            let reqStr = String(data: raw, encoding: .utf8) ?? ""
            let parts = reqStr.components(separatedBy: "\r\n\r\n")
            let head = parts.first ?? ""
            let body = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
            let (status, respBody) = handler(head, body)
            let bodyData = Data(respBody.utf8)
            let resp = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            _ = resp.withCString { Darwin.write(client, $0, strlen($0)) }
            _ = bodyData.withUnsafeBytes { Darwin.write(client, $0.baseAddress!, bodyData.count) }
        }
    }

    func testOpenAIAnthropicGeminiDeepLAndRetryScrubbing() async throws {
        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock(); defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let deepLCounter = AtomicCounter()
        let openAICounter = AtomicCounter()

        let server = try MockHTTPServer { head, body in
            let firstLine = head.components(separatedBy: "\r\n").first ?? ""
            if firstLine.contains("/openAI/chat/completions") {
                let call = openAICounter.next()
                // Force bisection on first batch call by returning malformed XML,
                // then answer single-item fallback calls properly.
                if call == 1 && body.contains("id=\\\"1\\\"") {
                    return (200, #"{"choices":[{"message":{"content":"malformed output"}}]}"#)
                }
                let reply = body.contains("First") ? "<seg id=\"0\">第一段</seg>" : "<seg id=\"0\">第二段</seg>"
                let escaped = reply.replacingOccurrences(of: "\"", with: "\\\"")
                return (200, "{\"choices\":[{\"message\":{\"content\":\"\(escaped)\"}}]}")
            }
            if firstLine.contains("/anthropic/messages") {
                guard head.lowercased().contains("x-api-key: sk-anth-test") else {
                    return (401, #"{"error":{"message":"Invalid key sk-anth-test"}}"#)
                }
                return (200, #"{"content":[{"type":"text","text":"<seg id=\"0\">你好世界</seg>"}]}"#)
            }
            if firstLine.contains("/gemini/models/") {
                guard head.lowercased().contains("x-goog-api-key: gem-key-123") else {
                    return (401, #"{"error":{"message":"Bad key"}}"#)
                }
                return (200, #"{"candidates":[{"content":{"parts":[{"thought":true,"text":"thinking"},{"text":"<seg id=\"0\">双子座译文</seg>"}]}}]}"#)
            }
            if firstLine.contains("/deepL/translate") {
                let n = deepLCounter.next()
                if n == 1 {
                    return (429, #"{"message":"Rate limited"}"#)
                }
                return (200, #"{"translations":[{"text":"深度译文一"},{"text":"深度译文二"}]}"#)
            }
            if firstLine.contains("/openRouter/chat/completions") {
                return (401, #"{"error":{"message":"Unauthorized key sk-secret-abcdef"}}"#)
            }
            return (404, #"{"error":{"message":"not found"}}"#)
        }
        defer { server.stop() }

        TranslateEngine.mockBaseURL = URL(string: "http://127.0.0.1:\(server.port)")
        defer { TranslateEngine.mockBaseURL = nil }

        func makeOpts(_ engine: TranslateEngine) -> TranslateOptions {
            TranslateOptions(
                mode: .bilingual, style: .border, scope: .smart, engine: engine,
                model: "", customEndpoint: "", tone: .technical, glossary: "WebKit=WebKit",
                hoverTrigger: .option, inputEnabled: true, inputTarget: "",
                selectionButton: false, subtitlesEnabled: true
            )
        }

        // OpenAI with automatic bisection recovery
        let openAIOut = try await TranslateClient.shared.translate(
            ["First paragraph", "Second paragraph"], from: "en", to: "zh-Hans",
            options: makeOpts(.openAI), apiKey: "sk-openai-123"
        )
        XCTAssertEqual(openAIOut, ["第一段", "第二段"])

        // Anthropic
        let anthOut = try await TranslateClient.shared.translate(
            ["Hello world"], from: "en", to: "zh-Hans",
            options: makeOpts(.anthropic), apiKey: "sk-anth-test"
        )
        XCTAssertEqual(anthOut, ["你好世界"])

        // Gemini (skips thought parts)
        let gemOut = try await TranslateClient.shared.translate(
            ["Gemini test"], from: "en", to: "zh-Hans",
            options: makeOpts(.gemini), apiKey: "gem-key-123"
        )
        XCTAssertEqual(gemOut, ["双子座译文"])

        // DeepL (retries HTTP 429 automatically)
        let deepLOut = try await TranslateClient.shared.translate(
            ["One", "Two"], from: "en", to: "zh-Hans",
            options: makeOpts(.deepL), apiKey: "dl-key:fx"
        )
        XCTAssertEqual(deepLOut, ["深度译文一", "深度译文二"])

        // Key scrubbing on 401
        do {
            _ = try await TranslateClient.shared.translate(
                ["Test"], from: "en", to: "zh-Hans",
                options: makeOpts(.openRouter), apiKey: "sk-secret-abcdef"
            )
            XCTFail("Expected HTTP 401 error")
        } catch let err as TranslateEngineError {
            guard case .http(let code, let msg) = err else { return XCTFail("Unexpected error \(err)") }
            XCTAssertEqual(code, 401)
            XCTAssertFalse(msg.contains("sk-secret-abcdef"))
            XCTAssertTrue(msg.contains("••••cdef"))
        }
    }
}

/// Real WKWebView translation runs: bilingual mode, instant mode/style switching,
/// smart content filtering, hover/input/selection interactive features, and site rules.
@MainActor
final class TranslateRunTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        setenv("SEARCH_TRANSLATE_FAKE", "1", 1)
        super.setUp()
    }

    private static let french = """
        <html><body><p>Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.</p>
        <p>Le musée est ouvert tous les jours sauf le mardi, de neuf heures à dix-huit heures.</p>
        <script>window.fixtureReady = true</script></body></html>
        """

    private static let richPage = """
        <html lang="fr"><head><title>Musée du Louvre</title></head><body>
        <nav id="topnav"><a href="#home">Accueil du site</a></nav>
        <main>
          <article>
            <p id="p1">Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.</p>
            <p id="p2">Utilisez <code>git status</code> et visitez <a href="#louvre">le musée du Louvre</a> aujourd'hui.</p>
            <p id="math"><span class="katex">E = mc^2</span></p>
            <p id="url">https://example.com/docs/guide</p>
          </article>
        </main>
        <input id="box" type="text" value="请帮我翻译这段输入内容">
        <script>window.fixtureReady = true</script>
        </body></html>
        """

    private func loadTab(html: String, url: String = "https://translate-run.invalid/", shy: Bool = false) async throws -> Tab {
        _ = NSApplication.shared
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = shy ? .nonPersistent() : .default()
        let tab = Tab(shy: shy, configuration: cfg)
        tab.web.loadHTMLString(html, baseURL: URL(string: url))
        for _ in 0..<200 {
            if (try? await tab.web.evaluateJavaScript("window.fixtureReady")) as? Bool == true { return tab }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out loading fixture page")
        throw CancellationError()
    }

    func testExistingRulesSurviveAnExplicitPause() {
        let store = Store.settings
        let keys = ["translate.automatic", PageTranslator.alwaysKey]
        let saved = keys.map { store.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { store.set(value, forKey: key) } }
        keys.forEach(store.removeObject(forKey:))
        XCTAssertFalse(Preferences().automaticTranslation)
        store.set(["ja"], forKey: PageTranslator.alwaysKey)
        let migrated = Preferences()
        XCTAssertTrue(migrated.automaticTranslation)
        migrated.automaticTranslation = false
        let restored = Preferences()
        XCTAssertFalse(restored.automaticTranslation)
        XCTAssertEqual(restored.translateAlways, ["ja"])
    }

    func testAutomaticTranslationHonorsRulesAndPause() async throws {
        let tab = try await loadTab(html: Self.french)
        tab.didCommit()
        let prefs = Shared.prefs
        let saved = (prefs.automaticTranslation, prefs.translateAlways, prefs.translateTarget)
        defer {
            tab.translationGone(sleeping: false)
            (prefs.automaticTranslation, prefs.translateAlways, prefs.translateTarget) = saved
        }
        prefs.translateTarget = "en"
        prefs.translateAlways = ["fr"]
        prefs.automaticTranslation = false
        tab.translateIfWanted()
        XCTAssertNil(tab.translator)
        let privateTab = Tab(shy: true, bench: true)
        privateTab.setAlwaysTranslates("ja", true)
        XCTAssertTrue(privateTab.alwaysTranslates("ja"))
        XCTAssertFalse(prefs.automaticTranslation)
        XCTAssertEqual(prefs.translateAlways, ["fr"])

        prefs.automaticTranslation = true
        tab.translateIfWanted()
        // Pause before the asynchronous language sample comes back.
        prefs.automaticTranslation = false
        _ = try await tab.web.evaluateJavaScript("document.body.innerText")
        XCTAssertNil(tab.translator)
        tab.setAlwaysTranslates("fr", true)
        XCTAssertTrue(prefs.automaticTranslation)
        tab.translateIfWanted()
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(tab.translation, TranslationMark(from: "fr", to: "en", phase: .done))
    }

    func testRevealingExistingMenuTextAndRestoringIt() async throws {
        let tab = try await loadTab(html: Self.french)
        let web = tab.web
        defer { tab.translationGone(sleeping: false) }
        _ = try await web.evaluateJavaScript("""
            document.body.insertAdjacentHTML('beforeend', `
              <section role="tabpanel" id="panel" aria-hidden="true">
                <a id="games">Jeux</a><div id="nested" hidden>Cartes</div>
                <span translate="no" id="skip">Marque</span>
                <p hidden id="shown" style="display: block">Livres</p>
              </section>`); true
            """)
        XCTAssertNotNil(PageTranslator.start(tab, to: Locale.Language(identifier: "en"), mode: .replace))
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(25))
        }
        func check(_ expression: String) async throws {
            for _ in 0..<150 {
                if try await web.evaluateJavaScript(expression) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTFail(expression)
        }
        try await check("games.textContent === 'Jeux'")
        _ = try await web.evaluateJavaScript("panel.setAttribute('aria-hidden', 'false'); true")
        try await check("games.textContent === '[fr→en] Jeux' && nested.textContent === 'Cartes'")
        try await check("shown.textContent === '[fr→en] Livres'")
        _ = try await web.evaluateJavaScript("nested.hidden = false; true")
        try await check("nested.textContent === '[fr→en] Cartes' && skip.textContent === 'Marque'")
        _ = try await web.evaluateJavaScript("panel.setAttribute('aria-hidden','true'); panel.removeAttribute('aria-hidden'); true")
        try await Task.sleep(for: .milliseconds(500))
        try await check("games.textContent === '[fr→en] Jeux'")
        tab.translator?.end(restore: true)
        try await check("games.textContent === 'Jeux' && nested.textContent === 'Cartes'")
    }

    func testARunLeftByANewPageMarksNothing() async throws {
        let shown = try await loadTab(html: Self.french)
        XCTAssertNotNil(PageTranslator.start(shown, to: Locale.Language(identifier: "en")))
        for _ in 0..<200 where shown.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(shown.translation, TranslationMark(from: "fr", to: "en", phase: .done))
        shown.translationGone(sleeping: false)

        // The page goes while the first collect is still out in the page.
        let left = try await loadTab(html: Self.french)
        XCTAssertNotNil(PageTranslator.start(left, to: Locale.Language(identifier: "en")))
        left.translationGone(sleeping: false)
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(left.translator)
        XCTAssertNil(left.translation)
    }

    func testBilingualInjectionThemeSwitchInstantModeSwitchAndExactRestore() async throws {
        PageTranslator.clearSharedCache()
        let tab = try await loadTab(html: Self.richPage)
        let beforeHTML = try await tab.web.evaluateJavaScript("document.body.innerHTML") as? String

        let tr = try XCTUnwrap(PageTranslator.start(tab, to: Locale.Language(identifier: "en"), mode: .bilingual, style: .border, scope: .smart))
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(tab.translation?.phase, .done)

        // Bilingual mode: original text node stays untouched and .search-tr-wrap is rendered cleanly below.
        let p1Orig = try await tab.web.evaluateJavaScript("document.getElementById('p1').firstChild.nodeValue") as? String
        let p1Wrap = try await tab.web.evaluateJavaScript("document.querySelector('#p1 .search-tr-wrap')?.textContent || ''") as? String
        XCTAssertEqual(p1Orig, "Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.")
        XCTAssertTrue(p1Wrap?.hasPrefix("[fr→en] Bonjour") == true, "Got: \(p1Wrap ?? "")")

        // Inline <code> and clickable <a> preserved inside bilingual block.
        let p2Code = try await tab.web.evaluateJavaScript("document.querySelector('#p2 .search-tr-wrap .search-tr-code')?.textContent || ''") as? String
        let p2Link = try await tab.web.evaluateJavaScript("document.querySelector('#p2 .search-tr-wrap a.search-tr-link')?.getAttribute('href') || ''") as? String
        XCTAssertEqual(p2Code, "git status")
        XCTAssertEqual(p2Link, "#louvre")

        // Smart scope skips <nav>, KaTeX math, and raw URLs.
        let navWraps = try await tab.web.evaluateJavaScript("document.querySelectorAll('#topnav .search-tr-wrap').length") as? Int
        let mathWraps = try await tab.web.evaluateJavaScript("document.querySelectorAll('#math .search-tr-wrap').length") as? Int
        let urlWraps = try await tab.web.evaluateJavaScript("document.querySelectorAll('#url .search-tr-wrap').length") as? Int
        XCTAssertEqual(navWraps, 0)
        XCTAssertEqual(mathWraps, 0)
        XCTAssertEqual(urlWraps, 0)

        // Style switching updates root attribute live.
        tr.applyLivePreferences(style: .blur)
        try await Task.sleep(for: .milliseconds(120))
        let rootStyle = try await tab.web.evaluateJavaScript("document.documentElement.getAttribute('data-search-tr-style')") as? String
        XCTAssertEqual(rootStyle, "blur")

        // Instant mode switch bilingual -> replace uses ZERO extra requests and leaves zero injected wraps.
        let requestsBefore = tr.report["requests"] as? Int ?? 0
        tr.applyLivePreferences(mode: .replace)
        try await Task.sleep(for: .milliseconds(150))
        let wrapsInReplace = try await tab.web.evaluateJavaScript("document.querySelectorAll('.search-tr-wrap').length") as? Int
        let p1Replaced = try await tab.web.evaluateJavaScript("document.getElementById('p1').textContent") as? String
        XCTAssertEqual(wrapsInReplace, 0)
        XCTAssertTrue(p1Replaced?.hasPrefix("[fr→en] Bonjour") == true)
        XCTAssertEqual(tr.report["requests"] as? Int ?? -1, requestsBefore)

        // Switch back replace -> bilingual with ZERO extra requests.
        tr.applyLivePreferences(mode: .bilingual)
        try await Task.sleep(for: .milliseconds(150))
        let wrapsBack = try await tab.web.evaluateJavaScript("document.querySelectorAll('#p1 .search-tr-wrap').length") as? Int
        let p1OrigAgain = try await tab.web.evaluateJavaScript("document.getElementById('p1').firstChild.nodeValue") as? String
        XCTAssertEqual(wrapsBack, 1)
        XCTAssertEqual(p1OrigAgain, "Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.")
        XCTAssertEqual(tr.report["requests"] as? Int ?? -1, requestsBefore)

        // Show Original restores exact original DOM with zero trace.
        tr.end(restore: true)
        try await Task.sleep(for: .milliseconds(200))
        let afterHTML = try await tab.web.evaluateJavaScript("document.body.innerHTML") as? String
        let styleEl = try await tab.web.evaluateJavaScript("document.getElementById('__search_tr_style') === null") as? Bool
        XCTAssertEqual(afterHTML, beforeHTML)
        XCTAssertEqual(styleEl, true)
    }

    func testHoverParagraphInputBoxAndSelectionPopup() async throws {
        let tab = try await loadTab(html: Self.richPage)
        // Ensure interactive script is active in Web.world (installed via StaticArmScripts.translatorAnnounce).
        let ready = try await tab.web.callAsyncJavaScript("return !!window.__searchTrInteractive", in: nil, contentWorld: Web.world) as? Bool
        XCTAssertEqual(ready, true)

        // 1. Hover-to-translate single paragraph and toggle off.
        _ = try await tab.web.callAsyncJavaScript(
            "return window.__searchTrInteractive.triggerHoverForTest('#p1')",
            in: nil, contentWorld: Web.world
        )
        var hoverText = ""
        for _ in 0..<80 {
            hoverText = (try? await tab.web.evaluateJavaScript("document.querySelector('#p1 .search-tr-hover-wrap')?.textContent || ''")) as? String ?? ""
            if hoverText.contains("Bonjour") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(hoverText.contains("Bonjour"), "Expected hover bilingual text, got: \(hoverText)")

        // Trigger again removes hover block.
        _ = try await tab.web.callAsyncJavaScript(
            "return window.__searchTrInteractive.triggerHoverForTest('#p1')",
            in: nil, contentWorld: Web.world
        )
        let afterToggle = try await tab.web.evaluateJavaScript("document.querySelectorAll('#p1 .search-tr-hover-wrap').length") as? Int
        XCTAssertEqual(afterToggle, 0)

        // 2. Input box translation replaces field text in-place.
        _ = try await tab.web.callAsyncJavaScript(
            "return window.__searchTrInteractive.triggerInputForTest('#box')",
            in: nil, contentWorld: Web.world
        )
        var boxVal = ""
        for _ in 0..<80 {
            boxVal = (try? await tab.web.evaluateJavaScript("document.getElementById('box').value")) as? String ?? ""
            if boxVal.contains("→en]") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(boxVal, "[zh-Hans→en] 请帮我翻译这段输入内容")

        // 3. Selection popup creates closed Shadow DOM host.
        _ = try await tab.web.evaluateJavaScript("""
            var r = document.createRange();
            r.selectNodeContents(document.getElementById('p1'));
            var s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
            true;
            """)
        tab.translateSelection()
        var popupExists = false
        for _ in 0..<80 {
            popupExists = (try? await tab.web.evaluateJavaScript("!!document.getElementById('__search_tr_popup_host')")) as? Bool ?? false
            if popupExists { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(popupExists)
    }

    func testPerSiteRulesAndPrivateTabIsolation() async throws {
        let prefs = Shared.prefs
        let savedAlways = prefs.translateAlwaysSites
        let savedNever = prefs.translateNeverSites
        defer {
            prefs.translateAlwaysSites = savedAlways
            prefs.translateNeverSites = savedNever
        }
        prefs.translateAlwaysSites = []
        prefs.translateNeverSites = []

        let regular = try await loadTab(html: Self.french, url: "https://www.example.org/article", shy: false)
        XCTAssertEqual(regular.translateHost, "example.org")
        regular.setAlwaysTranslatesSite("example.org", true)
        XCTAssertTrue(regular.alwaysTranslatesSite("example.org"))
        XCTAssertTrue(prefs.translateAlwaysSites.contains("example.org"))
        regular.setNeverTranslatesSite("example.org", true)
        XCTAssertFalse(regular.alwaysTranslatesSite("example.org"))
        XCTAssertTrue(regular.neverTranslatesSite("example.org"))
        XCTAssertFalse(prefs.translateAlwaysSites.contains("example.org"))

        // Private tab rules stay strictly in memory.
        let shy = try await loadTab(html: Self.french, url: "https://secret.example.net/doc", shy: true)
        shy.setAlwaysTranslatesSite("secret.example.net", true)
        XCTAssertTrue(shy.alwaysTranslatesSite("secret.example.net"))
        XCTAssertFalse(prefs.translateAlwaysSites.contains("secret.example.net"))
    }

    func testSettingsIndexAndShortcutsCoverImmersiveTranslation() throws {
        let language = Language.shared
        let beforeLang = language.selection
        defer { language.select(beforeLang) }

        language.select(.english)
        XCTAssertTrue(SettingsIndex.find("bilingual").contains { $0.id == "translate.displayMode" })
        XCTAssertTrue(SettingsIndex.find("hover").contains { $0.id == "translate.hoverTrigger" })
        XCTAssertTrue(SettingsIndex.find("triple space").contains { $0.id == "translate.inputEnabled" })
        XCTAssertTrue(SettingsIndex.find("subtitle").contains { $0.id == "translate.subtitles" })
        XCTAssertTrue(SettingsIndex.find("deepl").contains { $0.id == "translate.engine" })

        language.select(.simplifiedChinese)
        XCTAssertTrue(SettingsIndex.find("双语").contains { $0.id == "translate.displayMode" })
        XCTAssertTrue(SettingsIndex.find("悬停").contains { $0.id == "translate.hoverTrigger" })
        XCTAssertTrue(SettingsIndex.find("字幕").contains { $0.id == "translate.subtitles" })

        let cmd = try XCTUnwrap(Command.named("view.translate"))
        XCTAssertEqual(cmd.baseKey, KeyCombo("t", option: true))
        XCTAssertEqual(cmd.localizedTitle, "翻译网页")
    }

    func testVideoBilingualSubtitlesOnYouTubeCaptionContainer() async throws {
        let html = """
        <html lang="fr"><body>
        <div class="ytp-caption-window-container">
          <div class="caption-window">
            <span class="ytp-caption-segment">Bonjour tout le monde, bienvenue sur la chaîne.</span>
          </div>
        </div>
        <script>window.fixtureReady = true</script>
        </body></html>
        """
        let tab = try await loadTab(html: html)
        // Push interactive config with subtitles enabled so observer attaches immediately.
        _ = try await tab.web.callAsyncJavaScript(
            "if (window.__searchTrInteractive) __searchTrInteractive.configure({ subtitlesEnabled: true }); return true;",
            in: nil, contentWorld: Web.world
        )
        var subText = ""
        for _ in 0..<80 {
            subText = (try? await tab.web.evaluateJavaScript("document.querySelector('.search-tr-sub')?.textContent || ''")) as? String ?? ""
            if !subText.isEmpty { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(subText.contains("[fr→") && subText.contains("Bonjour tout le monde"), "Got subtitle: \(subText)")

        // Disabling subtitles removes injected overlay cleanly.
        _ = try await tab.web.callAsyncJavaScript(
            "if (window.__searchTrInteractive) __searchTrInteractive.configure({ subtitlesEnabled: false }); return true;",
            in: nil, contentWorld: Web.world
        )
        let remaining = try await tab.web.evaluateJavaScript("document.querySelectorAll('.search-tr-sub').length") as? Int
        XCTAssertEqual(remaining, 0)
    }

    func testYouTubeSubtitleClearsImmediatelyOnSpeechPause() async throws {
        let html = """
        <html lang="fr"><body>
        <div class="ytp-caption-window-container">
          <div class="caption-window">
            <span class="ytp-caption-segment">Bonjour tout le monde.</span>
          </div>
        </div>
        <script>window.fixtureReady = true</script>
        </body></html>
        """
        let tab = try await loadTab(html: html)
        _ = try await tab.web.callAsyncJavaScript(
            "if (window.__searchTrInteractive) __searchTrInteractive.configure({ subtitlesEnabled: true }); return true;",
            in: nil, contentWorld: Web.world
        )
        var subText = ""
        for _ in 0..<80 {
            subText = (try? await tab.web.evaluateJavaScript("document.querySelector('.search-tr-sub')?.textContent || ''")) as? String ?? ""
            if !subText.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(subText.isEmpty)

        // Remove caption segment (speech pause) -> translated overlay must vanish.
        _ = try await tab.web.evaluateJavaScript("document.querySelector('.ytp-caption-segment').remove(); true")
        var cleared = false
        for _ in 0..<40 {
            let count = (try? await tab.web.evaluateJavaScript("document.querySelectorAll('.search-tr-sub').length")) as? Int ?? -1
            if count == 0 { cleared = true; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(cleared, "Subtitle overlay must clear when caption segments disappear")
    }

    func testRestartTranslationRaceNeverLosesNewTranslator() async throws {
        PageTranslator.clearSharedCache()
        let tab = try await loadTab(html: Self.richPage)
        // Start French->English, then immediately restart French->Japanese before restore finishes.
        PageTranslator.start(tab, to: Locale.Language(identifier: "en"), mode: .bilingual, style: .border, scope: .fullPage)
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        PageTranslator.start(tab, to: Locale.Language(identifier: "ja"), mode: .bilingual, style: .clean, scope: .smart)
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tab.translation, TranslationMark(from: "fr", to: "ja", phase: .done))
        let wrap = try await tab.web.evaluateJavaScript("document.querySelector('#p1 .search-tr-wrap')?.textContent || ''") as? String
        XCTAssertTrue(wrap?.hasPrefix("[fr→ja] Bonjour") == true, "Expected clean restart into Japanese, got: \(wrap ?? "")")
        let wrapCount = try await tab.web.evaluateJavaScript("document.querySelectorAll('#p1 .search-tr-wrap').length") as? Int
        XCTAssertEqual(wrapCount, 1)
    }

    func testReactDynamicUpdatesNeverStackDuplicateBilingualWraps() async throws {
        let html = """
        <html lang="fr"><body>
        <h1 id="counter">Compteur : 0</h1>
        <p id="lead">Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.</p>
        <script>
          window.__bump = function(n) { document.getElementById('counter').firstChild.nodeValue = 'Compteur : ' + n; };
          window.fixtureReady = true;
        </script>
        </body></html>
        """
        let tab = try await loadTab(html: html)
        PageTranslator.start(tab, to: Locale.Language(identifier: "en"), mode: .bilingual, style: .border, scope: .smart)
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        for i in 1...4 {
            _ = try await tab.web.evaluateJavaScript("window.__bump(\(i)); true")
            try await Task.sleep(for: .milliseconds(420))
        }
        let wrapCount = try await tab.web.evaluateJavaScript("document.querySelectorAll('#counter .search-tr-wrap').length") as? Int
        let wrapText = try await tab.web.evaluateJavaScript("document.querySelector('#counter .search-tr-wrap')?.textContent || ''") as? String
        XCTAssertEqual(wrapCount, 1, "Dynamic React updates must replace prior bilingual wrap instead of stacking")
        XCTAssertEqual(wrapText, "[fr→en] Compteur : 4")
    }

    func testBrSeparatedLinesSafeLinksAndHexWords() async throws {
        let html = """
        <html lang="fr"><body>
        <main>
          <div id="lines">Première ligne française.<br>Deuxième ligne française.</div>
          <a id="card" href="https://example.com/card"><p id="cardp">Texte dans une carte cliquable avec <span class="inner">lien</span>.</p></a>
          <p id="jslink">Cliquez <a href="javascript:alert(1)">ici maintenant</a> pour continuer.</p>
          <p id="hexword">defaced</p>
          <p id="sha">4e25480e</p>
        </main>
        <script>window.fixtureReady = true</script>
        </body></html>
        """
        let tab = try await loadTab(html: html)
        PageTranslator.start(tab, to: Locale.Language(identifier: "en"), mode: .bilingual, style: .border, scope: .smart)
        for _ in 0..<200 where tab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        // <br>-separated lines: first wrap sits BEFORE <br>, second wrap sits AFTER <br>.
        let brOrder = try await tab.web.evaluateJavaScript("""
            (function(){
              var nodes = Array.from(document.getElementById('lines').childNodes);
              var brIdx = nodes.findIndex(function(n){ return n.nodeName === 'BR'; });
              var w1 = nodes.findIndex(function(n){ return n.nodeType === 1 && n.classList.contains('search-tr-wrap'); });
              var w2 = nodes.findLastIndex(function(n){ return n.nodeType === 1 && n.classList.contains('search-tr-wrap'); });
              return [w1, brIdx, w2];
            })()
            """) as? [Int]
        XCTAssertNotNil(brOrder)
        if let brOrder, brOrder.count == 3 {
            XCTAssertGreaterThan(brOrder[0], 0)
            XCTAssertLessThan(brOrder[0], brOrder[1], "First line translation must appear before <br>")
            XCTAssertGreaterThan(brOrder[2], brOrder[1], "Second line translation must appear after <br>")
        }

        // No nested <a> inside #card and no javascript: href in #jslink.
        let nestedAnchors = try await tab.web.evaluateJavaScript("document.querySelectorAll('#card .search-tr-wrap a').length") as? Int
        let jsAnchors = try await tab.web.evaluateJavaScript("document.querySelectorAll('#jslink .search-tr-wrap a').length") as? Int
        XCTAssertEqual(nestedAnchors, 0)
        XCTAssertEqual(jsAnchors, 0)

        // Real English hex-letter word "defaced" IS translated; commit SHA "4e25480e" is skipped.
        let hexWraps = try await tab.web.evaluateJavaScript("document.querySelectorAll('#hexword .search-tr-wrap').length") as? Int
        let shaWraps = try await tab.web.evaluateJavaScript("document.querySelectorAll('#sha .search-tr-wrap').length") as? Int
        XCTAssertEqual(hexWraps, 1)
        XCTAssertEqual(shaWraps, 0)
    }

    func testDocTokenAndDirtyInputGuardPreventCrossPageOrTypingOverwrite() async throws {
        let tab = try await loadTab(html: Self.richPage)
        // Wrong docToken must be ignored by applyHover and applyInput.
        _ = try await tab.web.callAsyncJavaScript(
            "window.__searchTrInteractive.applyInput(1, 'SHOULD_NOT_APPLY', '', 'wrong-token'); return true;",
            in: nil, contentWorld: Web.world
        )
        let untouched = try await tab.web.evaluateJavaScript("document.getElementById('box').value") as? String
        XCTAssertEqual(untouched, "请帮我翻译这段输入内容")

        // Dirty input: if user keeps typing after sending, applyInput must not clobber their new text.
        let token = try await tab.web.callAsyncJavaScript("return window.__searchTrInteractive.token", in: nil, contentWorld: Web.world) as? String ?? ""
        _ = try await tab.web.evaluateJavaScript("document.getElementById('box').style.outline = '2px solid green'; true")
        _ = try await tab.web.callAsyncJavaScript("""
            var el = document.getElementById('box');
            window.__searchTrInteractive.triggerInputForTest('#box');
            el.value = '用户继续输入的新内容';
            return true;
            """, in: nil, contentWorld: Web.world)
        try await Task.sleep(for: .milliseconds(250))
        let keptNewTyping = try await tab.web.evaluateJavaScript("document.getElementById('box').value") as? String
        let restoredOutline = try await tab.web.evaluateJavaScript("document.getElementById('box').style.outline") as? String
        XCTAssertEqual(keptNewTyping, "用户继续输入的新内容")
        XCTAssertFalse(token.isEmpty)
        XCTAssertEqual(restoredOutline, "2px solid green")
    }
}
