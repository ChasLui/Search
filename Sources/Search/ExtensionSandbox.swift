import Foundation
import UniformTypeIdentifiers
import WebKit

/// The pages an extension's manifest lists under "sandbox", served as Chrome
/// serves them: apart from the extension's origin, without its APIs or
/// storage, and allowed to eval, Manifest V3's one way to run code given as
/// text. Zotero Connector runs its translators so (#1236). WebKit ignores the
/// key, so they loaded as ordinary extension pages, where eval is refused.
/// The shim points the extension's frames on such a page here.
@available(macOS 15.4, *)
@MainActor
final class ExtensionSandbox: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "chrome-extension-sandbox"
    /// Chrome's for sandbox pages, as WebKit reads it: an opaque origin, and
    /// no script-src, the directive WebKit's extension modes strip
    /// 'unsafe-eval' and 'unsafe-inline' from, so eval and inline script are
    /// left to the page's own policy. No fetching: the extension's view lets
    /// its pages read the sites it was granted, cookies and all, and code a
    /// sandbox page is given must not do that itself. (A frame it navigates
    /// elsewhere has the reach of any site the extension frames.) The scheme
    /// is named beside 'self' for the reason widened gives.
    nonisolated static let policy = "sandbox allow-scripts allow-forms allow-popups allow-modals; script-src-elem 'self' \(scheme): 'unsafe-inline'; script-src-attr 'unsafe-inline'; connect-src 'none'; child-src 'self' \(scheme):"

    let id: String
    let folder: URL
    let pages: Set<String>
    private let standardizedFolderPath: String
    private let resolvedFolderPath: String
    private var activeTasks: Set<ObjectIdentifier> = []

    init(id: String, folder: URL, pages: Set<String>) {
        self.id = id
        self.folder = folder
        self.pages = pages
        self.standardizedFolderPath = folder.standardizedFileURL.path
        self.resolvedFolderPath = folder.resolvingSymlinksInPath().path
    }

    /// Put on each view Search makes for the extension's pages (a tab, a
    /// popup, the side panel, an offscreen document). Put on the controller's
    /// configuration before the controller was made, it was never asked
    /// (macOS 27.2).
    static func attach(_ configuration: WKWebViewConfiguration, for context: WKWebExtensionContext) {
        let manifest = context.webExtension.manifest
        guard let pages = sandboxPages(manifest), !pages.isEmpty,
              configuration.urlSchemeHandler(forURLScheme: scheme) == nil
        else { return }
        let id = context.uniqueIdentifier
        configuration.setURLSchemeHandler(ExtensionSandbox(id: id, folder: (Extensions.owner(of: context) ?? Extensions.shared).package(id), pages: pages), forURLScheme: scheme)
        // WebKit's Manifest V3 mode (2) strips 'unsafe-eval' from script-src
        // in every document of the view, the sandbox page's own policy
        // included (Zotero's asks for it); its Manifest V2 mode (1) keeps it.
        // WebKit since 322449@main applies the mode only to extension
        // schemes, and then this isn't needed. Private, so only where WebKit
        // has it, and only where mode 1 reads the extension's own pages'
        // policy as mode 2 would (mayLeaveEvalToFrames).
        if mayLeaveEvalToFrames(manifest), configuration.responds(to: NSSelectorFromString("_setContentSecurityPolicyModeForExtension:")) {
            configuration.setValue(1, forKey: "contentSecurityPolicyModeForExtension")
        }
    }

    /// A Manifest V3 extension whose pages' policy has nothing the two modes
    /// read differently: every directive they restrict allows only the
    /// package and WebAssembly, as Chrome requires; one policy, not several
    /// split by commas. WebKit's default policy qualifies. (On macOS 15.4's
    /// WebKit, mode 2 also drops 'wasm-unsafe-eval', which Chrome allows.)
    nonisolated static func mayLeaveEvalToFrames(_ manifest: [String: Any]) -> Bool {
        guard (manifest["manifest_version"] as? Int) == 3 else { return false }
        guard let given = manifest["content_security_policy"] else { return true }
        // One string, as Manifest V2 wrote it, is one WebKit may read either way.
        guard let policies = given as? [String: Any] else { return false }
        guard let pagesPolicy = policies["extension_pages"] else { return true }
        guard let text = pagesPolicy as? String, !text.contains(",") else { return false }
        let scripts: Set = ["script-src", "script-src-elem", "script-src-attr", "worker-src", "object-src", "default-src"]
        let allowed: Set = ["'self'", "'wasm-unsafe-eval'", "'none'"]
        return text.split(separator: ";").allSatisfy { directive in
            let words = directive.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            guard let name = words.first, scripts.contains(name) else { return true }
            return words.dropFirst().allSatisfy(allowed.contains)
        }
    }

    /// The manifest's sandbox pages, as paths inside the package.
    nonisolated static func sandboxPages(_ manifest: [String: Any]) -> Set<String>? {
        guard let pages = (manifest["sandbox"] as? [String: Any])?["pages"] as? [String] else { return nil }
        return Set(pages.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }.filter { !$0.isEmpty })
    }

    /// A page's own policy, its 'self' read as Chrome reads it. The sandbox
    /// pages are the extension's there; here they come from this scheme, and
    /// 'self' is no match for it from outside, nor from inside once the
    /// frame's sandbox attribute has made the origin opaque. The scheme
    /// serves an extension only its own files. A sandbox page's scripts are
    /// let in by script-src-elem: WebKit's extension modes strip the scheme
    /// from script-src.
    nonisolated static func widened(_ page: String, scripts: Bool = false) -> String {
        page.replacing(#/<meta\b[^>]*\bcontent-security-policy\b[^>]*>/#.ignoresCase()) { tag in
            var policy = String(tag.output)
            if scripts, !policy.localizedCaseInsensitiveContains("script-src-elem") {
                policy.replace(#/script-src(\s[^;"]*'self'[^;"]*)/#.ignoresCase()) { "\($0.output.0); script-src-elem\($0.output.1)" }
            }
            return policy.replacing(#/'self'(?! chrome-extension-sandbox:)/#.ignoresCase(), with: "'self' \(scheme):")
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let document = task.request.mainDocumentURL
        let taskID = ObjectIdentifier(task)
        activeTasks.insert(taskID)
        let id = self.id
        let folder = self.folder
        let standardizedFolderPath = self.standardizedFolderPath
        let resolvedFolderPath = self.resolvedFolderPath
        let pages = self.pages
        let extensionScheme = Extensions.scheme
        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                Self.loadPayload(url, for: document, id: id, folder: folder,
                                 standardizedFolderPath: standardizedFolderPath,
                                 resolvedFolderPath: resolvedFolderPath, pages: pages,
                                 extensionScheme: extensionScheme)
            }.value
            guard let self, self.activeTasks.remove(taskID) != nil else { return }
            guard let loaded,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: loaded.headers)
            else {
                task.didFailWithError(URLError(.fileDoesNotExist))
                return
            }
            task.didReceive(response)
            task.didReceive(loaded.body)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        activeTasks.remove(ObjectIdentifier(task))
    }

    func serve(_ url: URL, for document: URL?) -> (HTTPURLResponse, Data)? {
        guard let loaded = Self.loadPayload(url, for: document, id: id, folder: folder,
                                            standardizedFolderPath: standardizedFolderPath,
                                            resolvedFolderPath: resolvedFolderPath, pages: pages,
                                            extensionScheme: Extensions.scheme),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: loaded.headers)
        else { return nil }
        return (response, loaded.body)
    }

    private struct Payload: Sendable {
        let headers: [String: String]
        let body: Data
    }

    nonisolated private static func loadPayload(_ url: URL, for document: URL?, id: String, folder: URL,
                                                standardizedFolderPath: String, resolvedFolderPath: String,
                                                pages: Set<String>, extensionScheme: String) -> Payload? {
        guard url.scheme == Self.scheme, url.host() == id,
              let document, document.scheme == extensionScheme, document.host() == id
        else { return nil }
        let name = url.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let file = folder.appendingPathComponent(name).standardizedFileURL
        guard file.path.hasPrefix(standardizedFolderPath + "/"),
              (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
              file.resolvingSymlinksInPath().path.hasPrefix(resolvedFolderPath + "/"),
              var body = try? Data(contentsOf: file)
        else { return nil }
        let script = ["js", "mjs"].contains(file.pathExtension.lowercased())
        let type = script ? "text/javascript; charset=utf-8" : UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        if type == "text/html" {
            guard pages.contains(String(file.path.dropFirst(standardizedFolderPath.count + 1))) else { return nil }
            if let html = String(data: body, encoding: .utf8) {
                body = Data(Self.widened(html.replacingOccurrences(of: "<script src=\"/\(ExtensionShims.file)\"></script>", with: ""), scripts: true).utf8)
            }
        }
        let headers = [
            "Content-Type": type,
            "Content-Security-Policy": Self.policy,
            "X-Content-Type-Options": "nosniff",
        ]
        return Payload(headers: headers, body: body)
    }
}
