import Foundation
import JavaScriptCore
import WebKit
import XCTest
import zlib
@testable import Search

@available(macOS 15.4, *)
@MainActor
final class NetExtOptTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    private func makeCookie(_ name: String, value: String = "v", domain: String, path: String = "/",
                            secure: Bool = false, expires: Date? = nil,
                            extra: [HTTPCookiePropertyKey: Any] = [:]) -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if secure { props[.secure] = "TRUE" }
        if let expires { props[.expires] = expires }
        for (k, v) in extra { props[k] = v }
        return HTTPCookie(properties: props)!
    }

    func testCookieCacheDomainIndexCoalescingAndIsolation() async {
        let storeA = WKWebsiteDataStore.nonPersistent()
        let storeB = WKWebsiteDataStore.nonPersistent()
        let jarA = storeA.httpCookieStore
        let jarB = storeB.httpCookieStore

        for i in 0..<300 {
            await jarA.setCookie(makeCookie("noise\(i)", domain: "noise\(i).example.com"))
        }
        await jarA.setCookie(makeCookie("hostOnly", domain: "api.target.example"))
        await jarA.setCookie(makeCookie("domainWide", domain: ".target.example"))
        await jarA.setCookie(makeCookie("secureOnly", domain: ".target.example", secure: true))
        await jarA.setCookie(makeCookie("subPath", domain: "api.target.example", path: "/v1"))
        await jarA.setCookie(makeCookie("expired", domain: ".target.example", expires: Date(timeIntervalSinceNow: -60)))
        await jarA.setCookie(makeCookie("part", domain: ".target.example", secure: true,
                                        extra: [HTTPCookiePropertyKey("StoragePartition"): "other.example"]))
        await jarB.setCookie(makeCookie("otherStore", domain: ".target.example"))

        let httpsURL = URL(string: "https://api.target.example/v1/items")!
        let httpURL = URL(string: "http://api.target.example/v1/items")!
        let subURL = URL(string: "https://sub.api.target.example/v1/items")!

        ExtensionFetch.invalidateCookieCache(for: storeA)
        ExtensionFetch.invalidateCookieCache(for: storeB)
        let beforeStats = ExtensionFetch.cookieCacheStats(for: storeA)

        let concurrentResults = await withTaskGroup(of: [String].self) { group in
            for _ in 0..<20 {
                group.addTask { @MainActor in
                    await ExtensionFetch.cookies(for: httpsURL, in: storeA).map(\.name).sorted()
                }
            }
            var out: [[String]] = []
            for await names in group { out.append(names) }
            return out
        }
        for names in concurrentResults {
            XCTAssertEqual(names, ["domainWide", "hostOnly", "secureOnly", "subPath"])
        }
        let afterStats = ExtensionFetch.cookieCacheStats(for: storeA)
        XCTAssertEqual(afterStats.fetches - beforeStats.fetches, 1)
        XCTAssertGreaterThanOrEqual(afterStats.hits - beforeStats.hits, 19)

        let httpNames = await ExtensionFetch.cookies(for: httpURL, in: storeA).map(\.name).sorted()
        XCTAssertEqual(httpNames, ["domainWide", "hostOnly", "subPath"])

        let subNames = await ExtensionFetch.cookies(for: subURL, in: storeA).map(\.name).sorted()
        XCTAssertEqual(subNames, ["domainWide", "secureOnly"])

        let storeBNames = await ExtensionFetch.cookies(for: httpsURL, in: storeB).map(\.name).sorted()
        XCTAssertEqual(storeBNames, ["otherStore"])

        await jarA.setCookie(makeCookie("fresh", domain: "api.target.example"))
        ExtensionFetch.invalidateCookieCache(for: storeA)
        let refreshed = await ExtensionFetch.cookies(for: httpsURL, in: storeA).map(\.name).sorted()
        XCTAssertEqual(refreshed, ["domainWide", "fresh", "hostOnly", "secureOnly", "subPath"])
    }

    func testKeepSkipsAllCookiesOnHTTPSNonDeletionAndInvalidatesSynchronously() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("keep-ext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest: [String: Any] = [
            "manifest_version": 3, "name": "Keep", "version": "1",
            "host_permissions": ["https://keep.example/*", "http://keep.example/*"],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        context.setPermissionStatus(.grantedExplicitly, for: try WKWebExtension.MatchPattern(string: "https://keep.example/*"))
        context.setPermissionStatus(.grantedExplicitly, for: try WKWebExtension.MatchPattern(string: "http://keep.example/*"))

        let store = WKWebsiteDataStore.nonPersistent()
        let httpsURL = URL(string: "https://keep.example/login")!
        let setResponse = HTTPURLResponse(
            url: httpsURL, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "a=1; Path=/; Secure, b=2; Path=/; Secure, c=3; Path=/; Secure"]
        )!

        await ExtensionFetch.keep(setResponse, in: store, for: context)
        let statsAfterSet = ExtensionFetch.cookieCacheStats(for: store)
        XCTAssertEqual(statsAfterSet.fetches, 0)

        let immediate = await ExtensionFetch.cookies(for: httpsURL, in: store).map(\.name).sorted()
        XCTAssertEqual(immediate, ["a", "b", "c"])

        let httpOverwrite = HTTPURLResponse(
            url: URL(string: "http://keep.example/login")!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "a=evil; Path=/"]
        )!
        await ExtensionFetch.keep(httpOverwrite, in: store, for: context)
        let afterHTTP = await ExtensionFetch.cookies(for: httpsURL, in: store)
        XCTAssertEqual(afterHTTP.first(where: { $0.name == "a" })?.value, "1")

        let deleteResponse = HTTPURLResponse(
            url: httpsURL, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": "b=; Path=/; Max-Age=0; Secure"]
        )!
        await ExtensionFetch.keep(deleteResponse, in: store, for: context)
        let afterDelete = await ExtensionFetch.cookies(for: httpsURL, in: store).map(\.name).sorted()
        XCTAssertEqual(afterDelete, ["a", "c"])
    }

    func testUTF8ChunkBoundarySplittingAndBinaryDetection() {
        let ascii = Data("hello world".utf8)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(ascii), ascii.count)

        let emoji = Data("hi🚀".utf8)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(emoji), emoji.count)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(emoji.prefix(emoji.count - 1)), 2)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(emoji.prefix(emoji.count - 2)), 2)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(emoji.prefix(emoji.count - 3)), 2)

        let twoByte = Data("abé".utf8)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(twoByte.prefix(twoByte.count - 1)), 2)

        let threeByte = Data("x中".utf8)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(threeByte.prefix(threeByte.count - 1)), 1)
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(threeByte.prefix(threeByte.count - 2)), 1)

        let loneLead = Data([0xF0, 0x9F])
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(loneLead), 0)

        let invalid = Data([0xFF, 0xFE, 0x80])
        XCTAssertEqual(ExtensionFetch.splitCompleteUTF8Prefix(invalid), invalid.count)

        XCTAssertFalse(ExtensionFetch.isLikelyBinary(mimeType: "application/json"))
        XCTAssertFalse(ExtensionFetch.isLikelyBinary(mimeType: "text/event-stream"))
        XCTAssertTrue(ExtensionFetch.isLikelyBinary(mimeType: "image/png"))
        XCTAssertTrue(ExtensionFetch.isLikelyBinary(mimeType: "application/octet-stream"))
        XCTAssertTrue(ExtensionFetch.isLikelyBinary(mimeType: "application/wasm"))
    }

    func testCompiledHeaderRulesMatchLegacyAndBypassSlowLane() async {
        var rules: [[String: Any]] = []
        for i in 1...450 {
            rules.append([
                "id": i,
                "priority": (i % 5) + 1,
                "action": [
                    "type": "modifyHeaders",
                    "requestHeaders": [
                        ["header": "X-Site-\(i)", "operation": "set", "value": "v\(i)"],
                        ["header": "Origin", "operation": "remove"],
                    ],
                ],
                "condition": [
                    "requestDomains": ["site\(i).example"],
                    "resourceTypes": ["xmlhttprequest"],
                ],
            ])
        }
        rules.append([
            "id": 900, "priority": 10,
            "action": ["type": "modifyHeaders", "requestHeaders": [
                ["header": "X-Shared", "operation": "append", "value": "first"],
                ["header": "X-Site-42", "operation": "set", "value": "override"],
            ]],
            "condition": ["requestDomains": ["site42.example"], "urlFilter": "|https://api.site42.example/v1/"],
        ])
        rules.append([
            "id": 901, "priority": 8,
            "action": ["type": "modifyHeaders", "requestHeaders": [
                ["header": "X-Shared", "operation": "append", "value": "second"],
                ["header": "X-Shared", "operation": "set", "value": "ignored"],
            ]],
            "condition": ["requestDomains": ["site42.example"]],
        ])
        rules.append([
            "id": 902, "priority": 9,
            "action": ["type": "allow"],
            "condition": ["requestDomains": ["site42.example"], "urlFilter": "/allow-me^"],
        ])
        rules.append([
            "id": 903, "priority": 3,
            "action": ["type": "modifyHeaders", "requestHeaders": [
                ["header": "Origin", "operation": "set", "value": "https://evil.example"],
                ["header": "X-Local", "operation": "set", "value": "ok"],
            ]],
            "condition": ["requestDomains": ["localhost"]],
        ])
        rules.append([
            "id": 904, "priority": 4,
            "action": ["type": "modifyHeaders", "requestHeaders": [
                ["header": "X-Wild", "operation": "set", "value": "yes"],
            ]],
            "condition": ["requestDomains": ["wild.example"], "urlFilter": "/api/*/item|"],
        ])

        let compiled = ExtensionFetch.CompiledHeaderRules.compile(rules)
        let testURLs = [
            URL(string: "https://api.site42.example/v1/data")!,
            URL(string: "https://api.site42.example/v1/allow-me?q=1")!,
            URL(string: "https://site100.example/test")!,
            URL(string: "https://unmatched.example/test")!,
            URL(string: "http://localhost:41595/ping")!,
            URL(string: "https://wild.example/api/123/item")!,
        ]
        for url in testURLs {
            let legacy = ExtensionFetch.headerChanges(rules, url: url, method: "POST")
            let fast = compiled.evaluate(url: url, method: "POST")
            XCTAssertEqual(fast, legacy, url.absoluteString)
        }

        let fastPlan = compiled.candidatePlan(forHost: "api.site42.example")
        XCTAssertFalse(fastPlan.needsSlowLane)
        let emptyPlan = compiled.candidatePlan(forHost: "unmatched.example")
        XCTAssertTrue(emptyPlan.indices.isEmpty)
        let wildPlan = compiled.candidatePlan(forHost: "wild.example")
        XCTAssertTrue(wildPlan.needsSlowLane)

        let fiftyResults = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<50 {
                group.addTask {
                    let changes = compiled.evaluate(url: testURLs[0], method: "POST")
                    return changes?.count ?? -1
                }
            }
            var counts: [Int] = []
            for await count in group { counts.append(count) }
            return counts
        }
        let expectedCount = ExtensionFetch.headerChanges(rules, url: testURLs[0], method: "POST")?.count ?? -1
        XCTAssertEqual(fiftyResults, Array(repeating: expectedCount, count: 50))
    }

    func testNoteAutoclosureSkipsEvaluationWhenNotTesting() {
        let priorCount = ExtensionFetch.trace.count
        defer {
            if ExtensionFetch.trace.count > priorCount {
                ExtensionFetch.trace.removeLast(ExtensionFetch.trace.count - priorCount)
            }
        }
        var evaluated = false
        ExtensionFetch.note({
            evaluated = true
            return ["k": "v"]
        }(), enabled: false)
        XCTAssertFalse(evaluated)

        ExtensionFetch.note({
            evaluated = true
            return ["k": "v"]
        }(), enabled: true)
        XCTAssertTrue(evaluated)
    }

    func testInProcessZipUnpackAndSecurityRejections() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("zip-opt-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let largeJS = String(repeating: "const value = 'hello world 1234567890';\n", count: 2000)
        let validZip = buildZip([
            ZipSpec(name: "manifest.json", data: Data(#"{"manifest_version":3,"name":"Z","version":"1.0"}"#.utf8), deflate: false),
            ZipSpec(name: "lib/app.js", data: Data(largeJS.utf8), deflate: true),
            ZipSpec(name: "empty.txt", data: Data(), deflate: true),
            ZipSpec(name: "café.txt", data: Data("résumé".utf8), deflate: true),
        ])
        let dest = root.appendingPathComponent("valid", isDirectory: true)
        try Crx.unpack(validZip, into: dest)
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("lib/app.js"), encoding: .utf8), largeJS)
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("empty.txt")), Data())
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("café.txt"), encoding: .utf8), "résumé")

        let symlinkZip = buildZip([
            ZipSpec(name: "manifest.json", data: Data("{}".utf8), deflate: false),
            ZipSpec(name: "evil.js", data: Data("/etc/passwd".utf8), deflate: false, unixMode: 0o120777),
        ])
        let symlinkDest = root.appendingPathComponent("symlink", isDirectory: true)
        XCTAssertThrowsError(try Crx.unpack(symlinkZip, into: symlinkDest)) {
            guard case Crx.Refused.unpack = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        XCTAssertFalse(files.fileExists(atPath: symlinkDest.path))

        let slipZip = buildZip([
            ZipSpec(name: "manifest.json", data: Data("{}".utf8), deflate: false),
            ZipSpec(name: "../escape.txt", data: Data("nope".utf8), deflate: false),
        ])
        let slipDest = root.appendingPathComponent("slip", isDirectory: true)
        XCTAssertThrowsError(try Crx.unpack(slipZip, into: slipDest)) {
            guard case Crx.Refused.unpack = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("escape.txt").path))

        let badCRCZip = buildZip([
            ZipSpec(name: "manifest.json", data: Data("{}".utf8), deflate: true, corruptCRC: true),
        ])
        let crcDest = root.appendingPathComponent("badcrc", isDirectory: true)
        XCTAssertThrowsError(try Crx.unpack(badCRCZip, into: crcDest)) {
            guard case Crx.Refused.unpack = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    func testValidatedCodebaseURLAndHeldUpdateSkip() async {
        XCTAssertEqual(
            Crx.validatedCodebaseURL("https://clients2.googleusercontent.com/crx/blobs/abc?a=1&amp;b=2")?.absoluteString,
            "https://clients2.googleusercontent.com/crx/blobs/abc?a=1&b=2"
        )
        XCTAssertNil(Crx.validatedCodebaseURL("http://clients2.googleusercontent.com/crx/blobs/abc"))
        XCTAssertNil(Crx.validatedCodebaseURL("https://evil.example/crx/blobs/abc"))
        XCTAssertNil(Crx.validatedCodebaseURL("https://user:pass@clients2.googleusercontent.com/crx/blobs/abc"))

        let extensions = Extensions.shared
        var item = Installed(id: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", name: "Held",
                             version: "1.0", enabled: false, fromStore: true, permissions: [])
        item.heldUpdate = "2.0"

        let tracker = UpdateCodebaseTracker()
        ProxyNetwork.testProtocols = [CodebaseTestProtocol.self]
        CodebaseTestProtocol.tracker = tracker
        defer {
            ProxyNetwork.testProtocols = []
            CodebaseTestProtocol.tracker = nil
        }

        let backgroundOk = await extensions.update(item, manual: false)
        XCTAssertTrue(backgroundOk)
        XCTAssertEqual(tracker.urls.count, 1)
        XCTAssertEqual(tracker.urls.first?.host, "clients2.google.com")

        let manualResult = await extensions.update(item, manual: true)
        XCTAssertFalse(manualResult)
        XCTAssertEqual(tracker.urls.count, 3)
        XCTAssertEqual(tracker.urls.last?.absoluteString, "https://clients2.googleusercontent.com/crx/blobs/direct-blob?x=1&y=2")
    }

    func testPreparePreExtractsStaticHeaderRulesAndSinglePassBOM() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("prep-opt-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }

        let noHeaders = root.appendingPathComponent("no-headers", isDirectory: true)
        try files.createDirectory(at: noHeaders, withIntermediateDirectories: true)
        let blockRules: [[String: Any]] = [["id": 1, "action": ["type": "block"], "condition": ["urlFilter": "ads"]]]
        try JSONSerialization.data(withJSONObject: blockRules).write(to: noHeaders.appendingPathComponent("block.json"))
        let manifest1: [String: Any] = [
            "manifest_version": 3, "name": "NoHeaders", "version": "1",
            "declarative_net_request": ["rule_resources": [["id": "b", "enabled": true, "path": "block.json"]]],
        ]
        try JSONSerialization.data(withJSONObject: manifest1).write(to: noHeaders.appendingPathComponent("manifest.json"))
        try "const café = 1;\n".write(to: noHeaders.appendingPathComponent("utf8.js"), atomically: true, encoding: .utf8)
        try "#!/usr/bin/env node\nconst café = 1;\n".write(to: noHeaders.appendingPathComponent("cli.js"), atomically: true, encoding: .utf8)
        try ExtensionShims.prepare(noHeaders, fresh: true)

        XCTAssertFalse(files.fileExists(atPath: noHeaders.appendingPathComponent(ExtensionShims.staticHeadersFile).path))
        let shim1 = try String(contentsOf: noHeaders.appendingPathComponent(ExtensionShims.file), encoding: .utf8)
        XCTAssertTrue(shim1.contains(#"if ("no" === "no""#))
        let utf8Bytes = try Data(contentsOf: noHeaders.appendingPathComponent("utf8.js"))
        XCTAssertTrue(utf8Bytes.starts(with: [0xEF, 0xBB, 0xBF]))
        let cliBytes = try Data(contentsOf: noHeaders.appendingPathComponent("cli.js"))
        XCTAssertTrue(cliBytes.starts(with: [0x23, 0x21]))

        let withHeaders = root.appendingPathComponent("with-headers", isDirectory: true)
        try files.createDirectory(at: withHeaders, withIntermediateDirectories: true)
        let headerRules: [[String: Any]] = [
            ["id": 1, "action": ["type": "modifyHeaders", "requestHeaders": [["header": "X-Test", "operation": "set", "value": "1"]]],
             "condition": ["requestDomains": ["example.com"]]],
            ["id": 2, "action": ["type": "allow"], "condition": ["urlFilter": "ok"]],
            ["id": 3, "action": ["type": "modifyHeaders", "requestHeaders": [["header": "X-Drop", "operation": "set", "value": "1"]]],
             "condition": ["regexFilter": "^https://.*", "requestDomains": ["bad.example"]]],
        ]
        try JSONSerialization.data(withJSONObject: headerRules).write(to: withHeaders.appendingPathComponent("hdr.json"))
        let manifest2: [String: Any] = [
            "manifest_version": 3, "name": "WithHeaders", "version": "1",
            "declarative_net_request": ["rule_resources": [["id": "h", "enabled": true, "path": "hdr.json"]]],
        ]
        try JSONSerialization.data(withJSONObject: manifest2).write(to: withHeaders.appendingPathComponent("manifest.json"))
        try ExtensionShims.prepare(withHeaders, fresh: true)

        let cachedData = try Data(contentsOf: withHeaders.appendingPathComponent(ExtensionShims.staticHeadersFile))
        let cached = try XCTUnwrap(JSONSerialization.jsonObject(with: cachedData) as? [String: [[String: Any]]])
        XCTAssertEqual(cached["h"]?.compactMap { $0["id"] as? Int }, [1, 2])
        let shim2 = try String(contentsOf: withHeaders.appendingPathComponent(ExtensionShims.file), encoding: .utf8)
        XCTAssertTrue(shim2.contains(#"if ("yes" === "no""#))
    }

    func testJSShimWebSocketBatchingNativeSanitizerAndFetchMultiplexing() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("ExtensionWorkerRecovery/shim-harness.js")
        let harness = try String(contentsOf: fixture, encoding: .utf8)
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("const console = { log() {}, error() {} };\n" + harness)
        js.evaluateScript("""
        const fixture = recoveryFixture(false);
        Object.assign(globalThis, fixture.root);
        window = globalThis; top = globalThis;
        class ServiceWorkerGlobalScope { static [Symbol.hasInstance](x) { return x === globalThis; } }
        class Event { constructor(type) { this.type = type; } }
        class MessageEvent extends Event { constructor(type, init) { super(type); Object.assign(this, init); } }
        class EventTarget { dispatchEvent() { return true; } }
        class DOMException extends Error { constructor(m, n) { super(m); this.name = n; } }
        globalThis.WebSocket = function () {};
        globalThis.URL = class {
          constructor(href) {
            this.href = String(href);
            const m = /^([a-z-]+:)(?:\\/\\/([^\\/?#]+))?([^?#]*)(\\?[^#]*)?(#.*)?$/i.exec(this.href);
            this.protocol = m ? m[1].toLowerCase() : "https:";
            this.hostname = m && m[2] ? m[2].split(":")[0] : "";
            this.origin = this.protocol + "//" + (m && m[2] ? m[2] : "");
            this.pathname = m && m[3] ? m[3] : "/";
            this.search = m && m[4] ? m[4] : "";
            this.hash = m && m[5] ? m[5] : "";
          }
        };
        globalThis.location = { protocol: "chrome-extension:", href: "chrome-extension://ext/bg.js", origin: "chrome-extension://ext", pathname: "/bg.js" };
        globalThis.navigator = { userAgent: "TestUA" };
        globalThis.Headers = class {
          constructor(init) { this._entries = init ? Object.entries(init) : []; }
          [Symbol.iterator]() { return this._entries[Symbol.iterator](); }
        };
        globalThis.Request = class {
          constructor(input, init = {}) {
            this.url = typeof input === "string" ? input : input.url;
            this.method = (init.method || (typeof input === "object" && input.method) || "GET").toUpperCase();
            this.credentials = init.credentials || "same-origin";
            this.redirect = init.redirect || "follow";
            this.headers = new Headers(init.headers);
            this.signal = init.signal || null;
            this._body = init.body;
          }
          clone() { return this; }
          async arrayBuffer() { return new ArrayBuffer(0); }
        };
        globalThis.ReadableStream = class {
          constructor(underlying) {
            this._chunks = [];
            this._closed = false;
            this._controller = {
              desiredSize: 0,
              enqueue: (c) => this._chunks.push(c),
              close: () => { this._closed = true; },
              error: (e) => { this._err = e; },
            };
            underlying.start(this._controller);
          }
        };
        globalThis.Response = class {
          constructor(body, init) { this.body = body; this.status = init.status; this.headers = init.headers; }
          static error() { return { type: "error" }; }
        };
        globalThis.atob = (s) => {
          const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
          let out = "", bits = 0, val = 0;
          for (const ch of s.replace(/=+$/, "")) {
            const idx = chars.indexOf(ch);
            if (idx < 0) continue;
            val = (val << 6) | idx; bits += 6;
            if (bits >= 8) { bits -= 8; out += String.fromCharCode((val >> bits) & 255); }
          }
          return out;
        };
        globalThis.btoa = (s) => {
          const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
          let out = "";
          for (let i = 0; i < s.length; i += 3) {
            const a = s.charCodeAt(i), b = i + 1 < s.length ? s.charCodeAt(i + 1) : 0, c = i + 2 < s.length ? s.charCodeAt(i + 2) : 0;
            out += chars[a >> 2] + chars[((a & 3) << 4) | (b >> 4)] + (i + 1 < s.length ? chars[((b & 15) << 2) | (c >> 6)] : "=") + (i + 2 < s.length ? chars[c & 63] : "=");
          }
          return out;
        };
        globalThis.fetch = () => Promise.resolve("original");
        const nativeCalls = [];
        chrome.runtime.sendNativeMessage = (app, msg) => { nativeCalls.push(msg); return Promise.resolve({ value: true }); };
        chrome.runtime.getURL = (p) => "chrome-extension://ext/" + String(p || "").replace(/^\\//, "");
        chrome.runtime.getManifest = () => ({});
        const portsByName = {};
        chrome.runtime.connectNative = (name) => {
          const port = fixture.makePort();
          (portsByName[name] = portsByName[name] || []).push(port);
          return port;
        };
        """)
        let script = ExtensionShims.script
            .replacingOccurrences(of: "__SEARCH_WORKER_GENERATION__", with: "0")
            .replacingOccurrences(of: "__SEARCH_HAS_STATIC_HEADER_RULES__", with: "no")
        js.evaluateScript(script)
        XCTAssertNil(js.exception?.toString())

        js.evaluateScript("""
        const ws = new WebSocket("wss://echo.test/");
        const wsPort = portsByName["search.socket"][0];
        wsPort.onMessage.fire({ opened: "v1" });
        globalThis.wsReceived = [];
        ws.binaryType = "arraybuffer";
        ws.onmessage = (e) => {
          if (typeof e.data === "string") wsReceived.push("t:" + e.data);
          else wsReceived.push("b:" + Array.from(new Uint8Array(e.data)).join(","));
          if (e.data === "stop") ws.close();
        };
        wsPort.onMessage.fire({ batch: [["t", "one"], ["b", btoa("\\x01\\x02\\x03")], ["t", "two"]] });
        ws.send("a");
        ws.send("b");
        ws.send(new Uint8Array([4, 5]));
        globalThis.bufferedBeforeFlush = ws.bufferedAmount;
        """)
        for _ in 0..<20 { js.evaluateScript("void 0") }
        XCTAssertNil(js.exception?.toString())
        XCTAssertEqual(js.evaluateScript("JSON.stringify(wsReceived)")?.toString(), #"["t:one","b:1,2,3","t:two"]"#)
        XCTAssertGreaterThan(js.evaluateScript("bufferedBeforeFlush")?.toInt32() ?? 0, 0)
        XCTAssertEqual(js.evaluateScript("ws.bufferedAmount")?.toInt32(), 0)
        XCTAssertEqual(js.evaluateScript("portsByName['search.socket'][0].posts.filter(m => m && m.sendBatch).length")?.toInt32(), 1)

        js.evaluateScript("""
        globalThis.fetchResponses = [];
        fetch("https://api.example.com/a", { method: "POST", body: "hello-utf8" }).then(r => fetchResponses.push(r));
        fetch("https://api.example.com/b", { method: "GET" }).then(r => fetchResponses.push(r));
        """)
        for _ in 0..<20 { js.evaluateScript("void 0") }
        XCTAssertNil(js.exception?.toString())
        XCTAssertEqual(js.evaluateScript("portsByName['search.fetch'].length")?.toInt32(), 1)
        js.evaluateScript("""
        const fPort = portsByName["search.fetch"][0];
        const fetches = fPort.posts.filter(m => m && m.fetch);
        globalThis.fetchCount = fetches.length;
        globalThis.firstHasBodyText = fetches[0].bodyText === "hello-utf8" && fetches[0].body === undefined && fetches[0].mux === true;
        globalThis.secondHasNoRulesArray = fetches[1].headerRules === undefined && typeof fetches[1].rulesVersion === "number";
        fPort.onMessage.fire({ id: fetches[0].fetch, head: { status: 200, statusText: "OK", headers: [], url: "https://api.example.com/a", redirected: false } });
        fPort.onMessage.fire({ id: fetches[0].fetch, text: "ok-body", end: true });
        """)
        for _ in 0..<20 { js.evaluateScript("void 0") }
        XCTAssertNil(js.exception?.toString())
        XCTAssertEqual(js.evaluateScript("fetchCount")?.toInt32(), 2)
        XCTAssertEqual(js.evaluateScript("firstHasBodyText")?.toBool(), true)
        XCTAssertEqual(js.evaluateScript("secondHasNoRulesArray")?.toBool(), true)
        XCTAssertEqual(js.evaluateScript("fetchResponses[0].body._closed")?.toBool(), true)
        XCTAssertEqual(js.evaluateScript("fetchResponses[0].body._chunks.length")?.toInt32(), 1)

        js.evaluateScript("""
        const huge = "x".repeat(65536);
        chrome.bookmarks.create({ title: huge, drop: undefined, badNum: NaN, inf: Infinity, arr: [1, undefined, () => {}], custom: { toJSON() { return "ok"; } } });
        globalThis.lastNativeArgs = nativeCalls[nativeCalls.length - 1].args[0];
        let circularThrew = false;
        try { const c = {}; c.self = c; chrome.bookmarks.create(c); } catch (e) { circularThrew = e instanceof TypeError; }
        let bigIntThrew = false;
        try { chrome.bookmarks.create({ n: 1n }); } catch (e) { bigIntThrew = e instanceof TypeError; }
        globalThis.sanitizerChecks = JSON.stringify({
          sameRef: lastNativeArgs.title === huge,
          omitted: !("drop" in lastNativeArgs),
          nanNull: lastNativeArgs.badNum === null,
          infNull: lastNativeArgs.inf === null,
          arrLen: lastNativeArgs.arr.length,
          arrNull: lastNativeArgs.arr[1] === null && lastNativeArgs.arr[2] === null,
          custom: lastNativeArgs.custom === "ok",
          circularThrew,
          bigIntThrew,
        });
        """)
        XCTAssertNil(js.exception?.toString())
        XCTAssertEqual(
            js.evaluateScript("sanitizerChecks")?.toString(),
            #"{"sameRef":true,"omitted":true,"nanNull":true,"infNull":true,"arrLen":3,"arrNull":true,"custom":true,"circularThrew":true,"bigIntThrew":true}"#
        )
    }

    private struct ZipSpec {
        let name: String
        let data: Data
        let deflate: Bool
        var unixMode: UInt32 = 0o100644
        var corruptCRC: Bool = false
    }

    private func buildZip(_ specs: [ZipSpec]) -> Data {
        var out = Data()
        var central = Data()
        func appendLE16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        func appendLE32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        for spec in specs {
            let nameData = Data(spec.name.utf8)
            var crc: UInt32 = spec.data.isEmpty ? 0 : spec.data.withUnsafeBytes { raw in
                UInt32(crc32(0, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), uInt(spec.data.count)))
            }
            if spec.corruptCRC { crc ^= 0x12345678 }
            let payload: Data
            let method: UInt16
            if spec.deflate {
                method = 8
                payload = deflateRaw(spec.data)
            } else {
                method = 0
                payload = spec.data
            }
            let localOffset = UInt32(out.count)
            appendLE32(&out, 0x04034b50)
            appendLE16(&out, 20)
            appendLE16(&out, 0x0800)
            appendLE16(&out, method)
            appendLE16(&out, 0)
            appendLE16(&out, 0)
            appendLE32(&out, crc)
            appendLE32(&out, UInt32(payload.count))
            appendLE32(&out, UInt32(spec.data.count))
            appendLE16(&out, UInt16(nameData.count))
            appendLE16(&out, 0)
            out.append(nameData)
            out.append(payload)

            appendLE32(&central, 0x02014b50)
            appendLE16(&central, (3 << 8) | 20)
            appendLE16(&central, 20)
            appendLE16(&central, 0x0800)
            appendLE16(&central, method)
            appendLE16(&central, 0)
            appendLE16(&central, 0)
            appendLE32(&central, crc)
            appendLE32(&central, UInt32(payload.count))
            appendLE32(&central, UInt32(spec.data.count))
            appendLE16(&central, UInt16(nameData.count))
            appendLE16(&central, 0)
            appendLE16(&central, 0)
            appendLE16(&central, 0)
            appendLE16(&central, 0)
            appendLE32(&central, spec.unixMode << 16)
            appendLE32(&central, localOffset)
            central.append(nameData)
        }
        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(central.count)
        out.append(central)
        appendLE32(&out, 0x06054b50)
        appendLE16(&out, 0)
        appendLE16(&out, 0)
        appendLE16(&out, UInt16(specs.count))
        appendLE16(&out, UInt16(specs.count))
        appendLE32(&out, cdSize)
        appendLE32(&out, cdOffset)
        appendLE16(&out, 0)
        return out
    }

    private func deflateRaw(_ input: Data) -> Data {
        var stream = z_stream()
        deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                      ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&stream) }
        var out = Data(count: max(64, input.count + 64))
        let total: Int = input.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                stream.next_in = UnsafeMutablePointer(mutating: inBuf.baseAddress?.assumingMemoryBound(to: UInt8.self))
                stream.avail_in = uInt(input.count)
                stream.next_out = outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                stream.avail_out = uInt(outBuf.count)
                deflate(&stream, Z_FINISH)
                return Int(stream.total_out)
            }
        }
        return out.prefix(total)
    }
}

private final class UpdateCodebaseTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []
    var urls: [URL] { lock.withLock { recorded } }
    func record(_ url: URL) { lock.withLock { recorded.append(url) } }
}

private final class CodebaseTestProtocol: URLProtocol {
    nonisolated(unsafe) static var tracker: UpdateCodebaseTracker?
    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return host == "clients2.google.com" || host == "clients2.googleusercontent.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.tracker?.record(url)
        if url.host == "clients2.google.com" {
            let xml = #"<?xml version="1.0" encoding="UTF-8"?><gupdate><app appid="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" status="ok"><updatecheck status="ok" version="2.0" codebase="https://clients2.googleusercontent.com/crx/blobs/direct-blob?x=1&amp;y=2"/></app></gupdate>"#
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/xml"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(xml.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
