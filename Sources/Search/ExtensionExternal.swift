import Foundation

// A website talking to an extension that lists it (#496).
//
// An extension's manifest can name websites under `externally_connectable`,
// and those pages may send it messages: claude.ai hands Claude in Chrome its
// sign-in that way, with chrome.runtime.sendMessage(extensionId, …). WebKit
// already does the work: it puts a `browser.runtime` in the page's own world,
// and what a listed page sends reaches the extension's
// runtime.onMessageExternal with the page's origin and address as the sender
// (a page that isn't listed is answered with nothing). What it doesn't do is
// name it `chrome`, the name every page written for Chrome calls.
//
// WebKit gives every page that `browser` once any extension is loaded, so the
// name can't simply follow it: a `chrome` on every site would tell them all
// this is Chrome. Only a page some loaded extension lists, by the same rules
// as Chrome's match patterns, gets `chrome.runtime` — the same two calls,
// with Chrome's callbacks as well as promises — and only if it has no
// `chrome` of its own. Each page checks its own URL against the list.
// Search rebuilds that list when its loaded extension contexts change.
//
// A message for an extension that isn't there, or doesn't list the page,
// fails as in Chrome ("Receiving end does not exist") instead of going to
// WebKit, which answers it with nothing. claude.ai's sign-in tries Anthropic's
// own build of Claude in Chrome first and takes any answer but a refusal for
// done: given nothing, it never asked the real one and spun for good.

//
// Recall's website picks the name it calls its extension by from the browser's
// user agent, so in Search it calls the one inside its Safari app, heard
// nothing, and said the extension isn't installed (idea 1159). `SafariName`.

enum ExtensionExternal {
    struct SafariName: Equatable {
        let origin: String
        let safari: String
        let store: String
    }

    nonisolated static let safariNames = [
        SafariName(origin: "https://app.recall.it", safari: "com.wiki.recall.SafariExtension.Extension (25UGTC8NG3)",
                   store: "ldbooahljamnocpaahaidnmlgfklbben"),
    ]

    nonisolated static func safariNames(for ids: Set<String>) -> [SafariName] {
        safariNames.filter { ids.contains($0.store) }
    }

    private enum ScriptCache {
        case stale
        case ready(String?)
    }

    @MainActor private static var cachedScripts: [UUID: ScriptCache] = [:]

    @available(macOS 15.4, *)
    @MainActor static func contextsChanged(for owner: Extensions) {
        cachedScripts[owner.profile] = .stale
    }

    /// The `externally_connectable` patterns of every extension loaded now,
    /// those Chrome would take and no others, by the extension's id.
    @available(macOS 15.4, *)
    @MainActor static func listings(for owner: Extensions) -> [String: [String]] {
        var found: [String: [String]] = [:]
        for (id, context) in owner.contexts {
            let patterns = patterns(in: context.webExtension.manifest)
            if !patterns.isEmpty { found[id] = Array(Set(patterns)).sorted() }
        }
        return found
    }

    nonisolated static func patterns(in manifest: [String: Any]) -> [String] {
        let listed = manifest["externally_connectable"] as? [String: Any]
        return ((listed?["matches"] as? [String]) ?? []).filter(allowed)
    }

    private struct ParsedURL {
        let scheme: String
        let here: String
        let port: Int?
        let defaultPort: Int
        let target: String

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let hostname = url.host?.lowercased(), !hostname.isEmpty,
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: true)
            else { return nil }
            self.scheme = scheme
            self.here = hostname.contains(":") ? "[" + hostname + "]" : hostname
            self.port = address.port
            self.defaultPort = scheme == "https" ? 443 : 80
            let path = address.percentEncodedPath.isEmpty ? "/" : address.percentEncodedPath
            let query = address.percentEncodedQuery.flatMap { $0.isEmpty ? nil : "?" + $0 } ?? ""
            self.target = path + query
        }
    }

    /// The extensions a page still needs before it can start loading.
    nonisolated static func pendingIDs(for url: URL, in listings: [String: [String]]) -> Set<String> {
        guard !listings.isEmpty, let parsed = ParsedURL(url) else { return [] }
        return Set(listings.compactMap { id, patterns in patterns.contains { lists($0, parsed) } ? id : nil })
    }

    /// Keep this in step with `listed` below. WebKit's location omits a
    /// default port, uses an escaped path and query, and leaves out the fragment.
    nonisolated static func lists(_ pattern: String, _ url: URL) -> Bool {
        guard let parsed = ParsedURL(url) else { return false }
        return lists(pattern, parsed)
    }

    private nonisolated static func lists(_ pattern: String, _ parsed: ParsedURL) -> Bool {
        guard let separator = pattern.range(of: "://"),
              let pathStart = pattern[separator.upperBound...].firstIndex(of: "/")
        else { return false }
        let wantedScheme = pattern[..<separator.lowerBound]
        guard wantedScheme == "*" || wantedScheme == parsed.scheme else { return false }

        var host = pattern[separator.upperBound..<pathStart]
        if let colon = host.lastIndex(of: ":"), colon > host.startIndex,
           host.lastIndex(of: "]").map({ $0 < colon }) ?? true {
            let port = host[host.index(after: colon)...]
            if !port.isEmpty, port != "*" {
                guard let actual = parsed.port, actual != parsed.defaultPort, port == String(actual) else { return false }
            }
            host = host[..<colon]
        }
        if host.hasPrefix("*.") {
            let base = host.dropFirst(2)
            guard base.contains("."), parsed.here == base || parsed.here.hasSuffix("." + base) else { return false }
        } else if host != parsed.here {
            return false
        }

        let target = parsed.target
        let glob = pattern[pathStart...].split(separator: "*", omittingEmptySubsequences: false)
        guard glob.count > 1 else { return target == pattern[pathStart...] }

        let prefix = glob[0], suffix = glob[glob.count - 1]
        guard target.hasPrefix(prefix) else { return false }
        let afterPrefix = target.dropFirst(prefix.count)
        guard afterPrefix.hasSuffix(suffix) else { return false }
        var between = afterPrefix.dropLast(suffix.count)
        for piece in glob.dropFirst().dropLast() where !piece.isEmpty {
            guard let found = between.range(of: piece, options: .literal) else { return false }
            between = between[found.upperBound...]
        }
        return true
    }

    /// Chrome refuses a pattern for every site (`*://*/*`) and a wildcard
    /// over a whole top-level domain (`*.com`): a wildcard needs a domain
    /// with a dot in it, which fails closed where Chrome reads the public
    /// suffix list. Google's sites are left out too: a page there with a
    /// partial `chrome` and a Safari name is what its sign-in and reCAPTCHA
    /// look for to turn a browser away, the reason Search keeps its own
    /// names out of pages (and nothing that needs this lives there).
    nonisolated static func allowed(_ pattern: String) -> Bool {
        guard let start = pattern.range(of: "://") else { return false }
        let scheme = pattern[..<start.lowerBound]
        guard ["*", "http", "https"].contains(scheme) else { return false }
        let rest = pattern[start.upperBound...]
        var host = String(rest.prefix { $0 != "/" }).lowercased()
        guard rest.dropFirst(host.count).hasPrefix("/") else { return false }
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") { host = String(host[..<colon]) }
        guard host != "*", !host.isEmpty else { return false }
        if host.hasPrefix("*.") {
            let base = host.dropFirst(2)
            guard base.contains("."), !base.contains("*") else { return false }
        } else if host.contains("*") {
            return false
        }
        let labels = host.split(separator: ".")
        return !labels.dropLast().contains("google")
    }

    /// For the page about to load, in its own world before any of its
    /// scripts; nil with nothing listed anywhere.
    @available(macOS 15.4, *)
    @MainActor static func script(for owner: Extensions) -> String? {
        if case let .ready(script) = cachedScripts[owner.profile] { return script }
        let found = listings(for: owner)
        guard !found.isEmpty else {
            cachedScripts[owner.profile] = .ready(nil)
            return nil
        }
        let storeIDs = Set(owner.installed.filter { $0.fromStore && $0.enabled && owner.contexts[$0.id] != nil }.map(\.id))
        let generated = script(listings: found, names: safariNames(for: storeIDs))
        cachedScripts[owner.profile] = .ready(generated)
        return generated
    }

    nonisolated static func script(listings found: [String: [String]], names: [SafariName]) -> String? {
        guard !found.isEmpty else { return nil }
        let called = names.map { ["origin": $0.origin, "safari": $0.safari, "store": $0.store] }
        guard let namesData = try? JSONSerialization.data(withJSONObject: called, options: .sortedKeys),
              let namesJSON = String(data: namesData, encoding: .utf8) else {
            return nil
        }
        var exact: [String: [[Any]]] = [:]
        var wild: [String: [[Any]]] = [:]
        for id in found.keys.sorted() {
            for pattern in found[id] ?? [] {
                guard let sep = pattern.range(of: "://"),
                      let pathStart = pattern[sep.upperBound...].firstIndex(of: "/") else { continue }
                let schemeStr = pattern[..<sep.lowerBound]
                let sc: Int
                if schemeStr == "*" { sc = 0 }
                else if schemeStr == "http" { sc = 1 }
                else if schemeStr == "https" { sc = 2 }
                else { continue }
                var host = String(pattern[sep.upperBound..<pathStart])
                var port = ""
                if let colon = host.lastIndex(of: ":"), colon > host.startIndex,
                   host.lastIndex(of: "]").map({ $0 < colon }) ?? true {
                    let rawPort = String(host[host.index(after: colon)...])
                    if rawPort != "*" { port = rawPort }
                    host = String(host[..<colon])
                }
                let path = String(pattern[pathStart...])
                let pathVal: Any = path == "/*" ? NSNull() : path.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
                let entry: [Any] = [id, sc, port, pathVal]
                if host.hasPrefix("*.") {
                    let base = String(host.dropFirst(2))
                    guard base.contains(".") else { continue }
                    wild[base, default: []].append(entry)
                } else {
                    exact[host, default: []].append(entry)
                }
            }
        }
        guard !exact.isEmpty || !wild.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["e": exact, "w": wild], options: .sortedKeys),
              let indexJSON = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        let script = """
        (function (idx, names) {
          var made = window.browser, runtime = made && made.runtime;
          if (typeof window.chrome !== 'undefined' || !runtime || typeof runtime.sendMessage !== 'function') return;
          var proto = location.protocol;
          var sc = proto === 'https:' ? 2 : proto === 'http:' ? 1 : 0;
          if (!sc) return;
          var own = Object.prototype.hasOwnProperty;
          var here = location.hostname, candidates = [];
          if (own.call(idx.e, here)) candidates.push(idx.e[here]);
          var w = idx.w;
          if (w) {
            var cur = here;
            while (cur) {
              if (own.call(w, cur)) candidates.push(w[cur]);
              var dot = cur.indexOf('.');
              if (dot < 0) break;
              cur = cur.slice(dot + 1);
            }
          }
          if (!candidates.length) return;
          var port = location.port, fullPath = location.pathname + location.search;
          var matchPath = function (pieces) {
            if (!pieces) return fullPath.charCodeAt(0) === 47;
            var n = pieces.length;
            if (n === 1) return fullPath === pieces[0];
            var pre = pieces[0], suf = pieces[n - 1];
            if (pre && !fullPath.startsWith(pre)) return false;
            if (suf && (fullPath.length < pre.length + suf.length || !fullPath.endsWith(suf))) return false;
            var pos = pre.length, limit = fullPath.length - suf.length;
            for (var k = 1; k < n - 1; k++) {
              var piece = pieces[k];
              if (!piece) continue;
              var at = fullPath.indexOf(piece, pos);
              if (at < 0 || at + piece.length > limit) return false;
              pos = at + piece.length;
            }
            return true;
          };
          var reached = [];
          for (var i = 0; i < candidates.length; i++) {
            var list = candidates[i];
            for (var j = 0; j < list.length; j++) {
              var r = list[j];
              if (reached.indexOf(r[0]) >= 0) continue;
              if (r[1] && r[1] !== sc) continue;
              if (r[2] && r[2] !== port) continue;
              if (matchPath(r[3])) reached.push(r[0]);
            }
          }
          if (!reached.length) return;
          // A site asking for its Safari extension by name (SafariName): the
          // store's, if it lists this page. Such a site calls `browser`.
          names.forEach(function (name) {
            if (location.origin !== name.origin || reached.indexOf(name.store) < 0) return;
            var send = runtime.sendMessage;
            var renamed = function () {
              var args = Array.prototype.slice.call(arguments);
              if (args[0] === name.safari) args[0] = name.store;
              return send.apply(runtime, args);
            };
            try { Object.defineProperty(runtime, 'sendMessage', { value: renamed, configurable: true, writable: true, enumerable: true }); } catch (e) {}
          });
          var chromeRuntime = {
            sendMessage: function (id, message, options, callback) {
              if (typeof options === 'function') { callback = options; options = undefined; }
              var sent = reached.indexOf(id) < 0
                ? Promise.reject(new Error('Could not establish connection. Receiving end does not exist.'))
                : options === undefined ? runtime.sendMessage(id, message) : runtime.sendMessage(id, message, options);
              if (typeof callback !== 'function') return sent;
              Promise.resolve(sent).then(function (reply) { callback(reply); }, function (error) {
                chromeRuntime.lastError = { message: String(error && error.message || error) };
                try { callback(); } finally { delete chromeRuntime.lastError; }
              });
            }
          };
          if (typeof runtime.connect === 'function') {
            chromeRuntime.connect = function () { return runtime.connect.apply(runtime, arguments); };
          }
          try {
            Object.defineProperty(window, 'chrome', {
              value: { runtime: chromeRuntime }, configurable: true, writable: true, enumerable: false
            });
          } catch (e) {}
        })(\(indexJSON), \(namesJSON));
        """
        return script
    }
}
