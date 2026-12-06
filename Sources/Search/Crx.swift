import Foundation
import CryptoKit
import Security
import zlib

// Chrome extensions, straight from the Chrome Web Store.
//
// An extension there is a .crx: a zip with a signed header in front of it.
// It is fetched from the same public update address every Chromium browser
// asks, the header is checked, and the zip is unpacked into the app's own
// folder for WebKit to load.
//
// The check that matters: a Chrome extension's id is not a name anybody
// chose — it is the first sixteen bytes of the SHA-256 of its public key,
// written as letters a to p. So the header must carry a public key that
// hashes to the id that was asked for, and a signature by that key over the
// zip that came with it. A file that was altered on the way, or an
// extension passed off under another's id, fails one or the other.

enum Crx {
    enum Refused: LocalizedError {
        case notAnID, download(Int), empty, notCrx, unsignedOrWrong, unpack, theme

        var errorDescription: String? {
            switch self {
            case .notAnID: return "That isn't a Chrome Web Store link or extension id"
            case .download(let code): return "The Chrome Web Store answered \(code)"
            case .empty: return "The Chrome Web Store has nothing for that id — it may have been taken down, or only exist for old versions of Chrome"
            case .notCrx: return "What came back isn't a Chrome extension"
            case .unsignedOrWrong: return "The extension's signature doesn't hold up"
            case .unpack: return "The extension couldn't be unpacked"
            case .theme: return "Chrome themes aren't supported in Search. Colour a space from its menu › Colour…, or choose a new tab's picture in Settings › Themes"
            }
        }
    }

    /// A Chrome theme: a manifest with "theme", which only Chrome's own
    /// window draws from. Search has nothing to paint with it, so it would
    /// install and change nothing (idea 1326): refused, saying where
    /// Search's own colours are.
    static func isTheme(_ folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return manifest["theme"] != nil
    }

    /// The version of Chrome the store is told it is talking to, and the one
    /// extensions see in navigator.userAgent (ExtensionShims). Some set a
    /// minimum; the store refuses to hand those to a browser that says it
    /// is older, and some turn a feature off below a version: 1Password
    /// opens its popup to unlock only from Chrome 149, so at 140 its button
    /// in a field did nothing while it was locked (#685). Kept at Chrome's
    /// stable version (156 on 24 Oct 2026); look again every few releases.
    static let chromeVersion = "156.0.0.0"

    /// The id Chrome gives a folder loaded unpacked, from its real path:
    /// native messaging hosts shipped for such a folder list this id. The
    /// manifest's "key" is ignored, as nothing checks it and store keys are
    /// public, so a folder could otherwise take any extension's id.
    static func unpackedID(for folder: URL) -> String {
        letters(SHA256.hash(data: Data(realPath(of: folder).utf8)).prefix(16))
    }

    /// Where a folder really is, every link on the way resolved.
    static func realPath(of folder: URL) -> String {
        realpath(folder.path, nil).map { real in defer { free(real) }; return String(cString: real) } ?? folder.standardizedFileURL.path
    }

    private static let idExpression = try! NSRegularExpression(pattern: "(?<![a-z])([a-p]{32})(?![a-z])")
    private static let storeDetailExpression = try! NSRegularExpression(pattern: #"^/detail/(?:[^/]+/)?([a-p]{32})(?:/.*)?$"#)
    private static let webstoreDetailExpression = try! NSRegularExpression(pattern: #"^/webstore/detail/(?:[^/]+/)?([a-p]{32})(?:/.*)?$"#)

    /// Thirty-two letters from a to p, wherever they are — a bare id, a store
    /// link, an old chrome.google.com/webstore link.
    static func id(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = idExpression.firstMatch(in: text.lowercased(), range: range),
              let found = Range(match.range(at: 1), in: text)
        else { return nil }
        return text[found].lowercased()
    }

    /// The extension a store page is about: the id in its /detail/ path
    /// and nowhere else — the listing the page shows is that one. Only on
    /// the store itself, over https, with nothing before its host.
    static func storeID(of url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else { return nil }
        let host = url.host()?.lowercased() ?? ""
        let expression: NSRegularExpression
        switch host {
        case "chromewebstore.google.com": expression = storeDetailExpression
        case "chrome.google.com": expression = webstoreDetailExpression
        default: return nil
        }
        let path = url.path
        guard let match = expression.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let found = Range(match.range(at: 1), in: path)
        else { return nil }
        return String(path[found])
    }

    static func downloadURL(for id: String) -> URL {
        var parts = URLComponents(string: "https://clients2.google.com/service/update2/crx")!
        parts.queryItems = [
            URLQueryItem(name: "response", value: "redirect"),
            URLQueryItem(name: "prodversion", value: chromeVersion),
            URLQueryItem(name: "acceptformat", value: "crx3"),
            URLQueryItem(name: "x", value: "id=\(id)&installsource=ondemand&uc"),
        ]
        return parts.url!
    }

    /// Asking the store whether there is a newer version, as Chrome asks it
    /// (extensions/browser/updater: manifest_fetch_data.cc for `x`,
    /// update_query_params.cc for the rest, the traffic headers from
    /// extension_downloader.cc), the way Chrome's own "Update" button asks:
    /// installsource=ondemand, in the foreground. Asked as a background
    /// check, without it, the store answered `noupdate` for Bitwarden from
    /// 19 Nov 2026, whatever version was named and from Chrome's own update
    /// protocol too, while handing 2026.11.0 to every new install (most
    /// likely a rollout in stages, idea 992). Search has no Update button,
    /// so it asks as one: an update gets what a new install gets. No ping,
    /// brand or language: nothing about the person or their use.
    static func updateCheckRequest(id: String, version: String, base: String = updateBase) -> URLRequest? {
        guard var parts = URLComponents(string: base) else { return nil }
        #if arch(arm64)
        let arch = "arm64", nacl = "arm"
        #else
        let arch = "x64", nacl = "x86-64"
        #endif
        let query: [(String, String)] = [
            ("response", "updatecheck"),
            ("os", "mac"),
            ("arch", arch),
            ("os_arch", arch == "arm64" ? "arm64" : "x86_64"),
            ("nacl_arch", nacl),
            ("prod", "chromecrx"),
            ("prodchannel", ""),
            ("prodversion", chromeVersion),
            ("acceptformat", "crx3"),
            ("x", "id=\(id)&v=\(version)&installsource=ondemand&installedby=internal&uc"),
        ]
        // x is one parameter holding its own & and =, escaped as Chrome
        // sends it; URLQueryItem would leave them bare.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        parts.percentEncodedQuery = query.map { name, value in
            name + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("fg", forHTTPHeaderField: "X-Goog-Update-Interactivity")
        request.setValue(id, forHTTPHeaderField: "X-Goog-Update-AppId")
        request.setValue("chromecrx-\(chromeVersion)", forHTTPHeaderField: "X-Goog-Update-Updater")
        return request
    }

    /// Where updates are asked about; a test run may point it elsewhere
    /// (the bench's ext-check), to see a failed check retried.
    static var updateBase = "https://clients2.google.com/service/update2/crx"

    static func validatedCodebaseURL(_ raw: String, allowedBase: String = updateBase) -> URL? {
        let unescaped = raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        guard let url = URL(string: unescaped),
              url.user == nil, url.password == nil,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        let baseURL = URL(string: allowedBase)
        let baseHost = baseURL?.host?.lowercased()
        let baseScheme = baseURL?.scheme?.lowercased()
        if let baseHost, host == baseHost, scheme == (baseScheme ?? "https") {
            return url
        }
        guard scheme == "https" else { return nil }
        if host == "clients2.google.com" || host == "clients2.googleusercontent.com" || host.hasSuffix(".googleusercontent.com") {
            return url
        }
        return nil
    }

    static func fetch(_ id: String, from directURL: URL? = nil, using session: URLSession = ProxyNetwork.session) async throws -> Data {
        var request = URLRequest(url: directURL ?? downloadURL(for: id))
        request.timeoutInterval = 60
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Refused.download(http.statusCode)
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard !data.isEmpty else { throw Refused.empty }
        return data
    }

    /// A slice of the CRX3 containing the zip authenticated for `id`.
    static func verifiedZip(_ crx: Data, id: String) throws -> Data {
        guard crx.count > 12, crx.starts(with: "Cr24".utf8) else { throw Refused.notCrx }
        let version = le32(crx, 4)
        guard version == 3 else { throw Refused.notCrx }
        let headerSize = Int(le32(crx, 8))
        guard headerSize <= crx.count - 12 else { throw Refused.notCrx }
        let header = crx.dropFirst(12).prefix(headerSize)
        let zip = crx[header.endIndex...]

        // CrxFileHeader: 2 = sha256_with_rsa proofs, 3 = sha256_with_ecdsa
        // proofs, 10000 = signed_header_data (SignedData: 1 = crx_id).
        let fields = try protobuf(header)
        guard let signedHeader = fields.first(where: { $0.0 == 10000 })?.1 else { throw Refused.unsignedOrWrong }
        guard let crxID = try protobuf(signedHeader).first(where: { $0.0 == 1 })?.1,
              crxID.count == 16, letters(crxID) == id
        else { throw Refused.unsignedOrWrong }
        let proofs = try fields.filter { $0.0 == 2 }.map { try protobuf($0.1) }
        guard !proofs.isEmpty else { throw Refused.unsignedOrWrong }

        // Hash the signed parts in order so the archive never needs a second buffer.
        var hash = SHA256()
        hash.update(data: Data("CRX3 SignedData\0".utf8))
        let length = UInt32(signedHeader.count).littleEndian
        withUnsafeBytes(of: length) { hash.update(bufferPointer: $0) }
        hash.update(data: signedHeader)
        hash.update(data: zip)
        let digest = Data(hash.finalize())

        // One RSA proof, whose key is the one the id is made from, and whose
        // signature holds over the message. The store adds a proof of its
        // own; that one is fine to hold too but is not the one that counts.
        let owns = proofs.contains { proof in
            guard let key = proof.first(where: { $0.0 == 1 })?.1,
                  let signature = proof.first(where: { $0.0 == 2 })?.1,
                  letters(SHA256.hash(data: key).prefix(16)) == id
            else { return false }
            return verify(rsaSPKI: key, signature: signature, digest: digest)
        }
        guard owns else { throw Refused.unsignedOrWrong }
        return zip
    }

    static func unpack(_ zip: Data, into folder: URL) throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent("search-crx-\(UUID().uuidString)")
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }
        let out = scratch.appendingPathComponent("out", isDirectory: true)
        switch try unpackInProcess(zip, into: out, files: files) {
        case .done:
            guard files.fileExists(atPath: out.appendingPathComponent("manifest.json").path) else { throw Refused.unpack }
        case .fallback:
            try? files.removeItem(at: out)
            let archive = scratch.appendingPathComponent("x.zip")
            try zip.write(to: archive)
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", archive.path, out.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0,
                  files.fileExists(atPath: out.appendingPathComponent("manifest.json").path)
            else { throw Refused.unpack }
            let carried = files.enumerator(at: out, includingPropertiesForKeys: [.isSymbolicLinkKey])
            while let item = carried?.nextObject() as? URL {
                guard (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true
                else { throw Refused.unpack }
            }
        }
        try? files.removeItem(at: folder)
        try files.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: out, to: folder)
    }

    private enum UnpackOutcome { case done, fallback }

    private struct ZipEntry {
        let relativePath: String
        let isDirectory: Bool
        let method: UInt16
        let expectedCRC: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let dataOffset: Int
    }

    private static func unpackInProcess(_ zip: Data, into out: URL, files: FileManager) throws -> UnpackOutcome {
        try zip.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= 22 else { throw Refused.unpack }
            func u16(_ offset: Int) -> UInt16 {
                UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            }
            func u32(_ offset: Int) -> UInt32 {
                UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            let minPos = max(0, raw.count - 22 - 65535)
            var eocdOffset: Int?
            var scan = raw.count - 22
            while scan >= minPos {
                if u32(scan) == 0x06054b50 {
                    let commentLen = Int(u16(scan + 20))
                    if scan + 22 + commentLen == raw.count {
                        eocdOffset = scan
                        break
                    }
                }
                scan -= 1
            }
            guard let eocd = eocdOffset else { throw Refused.unpack }
            let diskNumber = u16(eocd + 4)
            let cdDisk = u16(eocd + 6)
            let entryCountRaw = u16(eocd + 10)
            let cdSizeRaw = u32(eocd + 12)
            let cdOffsetRaw = u32(eocd + 16)
            if diskNumber == 0xFFFF || cdDisk == 0xFFFF || entryCountRaw == 0xFFFF
                || cdSizeRaw == 0xFFFFFFFF || cdOffsetRaw == 0xFFFFFFFF {
                return .fallback
            }
            guard diskNumber == 0, cdDisk == 0 else { throw Refused.unpack }
            let entryCount = Int(entryCountRaw)
            let cdSize = Int(cdSizeRaw)
            let cdOffset = Int(cdOffsetRaw)
            guard entryCount <= 50_000, cdOffset >= 0, cdSize >= 0, cdOffset <= raw.count - cdSize else {
                throw Refused.unpack
            }
            let cdEnd = cdOffset + cdSize
            var cursor = cdOffset
            var entries: [ZipEntry] = []
            entries.reserveCapacity(entryCount)
            var totalUncompressed: Int64 = 0
            let maxTotalBytes: Int64 = 512 * 1024 * 1024

            for _ in 0..<entryCount {
                guard cursor <= cdEnd - 46, u32(cursor) == 0x02014b50 else { throw Refused.unpack }
                let flags = u16(cursor + 8)
                let method = u16(cursor + 10)
                let expectedCRC = u32(cursor + 16)
                let compSizeRaw = u32(cursor + 20)
                let uncompSizeRaw = u32(cursor + 24)
                let nameLen = Int(u16(cursor + 28))
                let extraLen = Int(u16(cursor + 30))
                let commentLen = Int(u16(cursor + 32))
                let externalAttrs = u32(cursor + 38)
                let localOffsetRaw = u32(cursor + 42)
                if compSizeRaw == 0xFFFFFFFF || uncompSizeRaw == 0xFFFFFFFF || localOffsetRaw == 0xFFFFFFFF {
                    return .fallback
                }
                if method != 0 && method != 8 { return .fallback }
                guard (flags & 0x0001) == 0 else { throw Refused.unpack }
                let headerSpan = 46 + nameLen + extraLen + commentLen
                guard headerSpan <= cdEnd - cursor else { throw Refused.unpack }
                let unixMode = (externalAttrs >> 16) & 0o170000
                if unixMode == 0o120000 || (unixMode != 0 && unixMode != 0o100000 && unixMode != 0o040000) {
                    throw Refused.unpack
                }
                let nameBuffer = UnsafeBufferPointer(
                    start: base.advanced(by: cursor + 46).assumingMemoryBound(to: UInt8.self),
                    count: nameLen
                )
                let decodedName = String(bytes: nameBuffer, encoding: .utf8)
                    ?? ((flags & 0x0800) == 0 ? String(bytes: nameBuffer, encoding: .isoLatin1) : nil)
                guard let name = decodedName, !name.isEmpty, !name.contains("\0"),
                      !name.hasPrefix("/"), !name.contains("\\")
                else { throw Refused.unpack }
                let parts = name.split(separator: "/", omittingEmptySubsequences: false)
                guard !parts.contains("..") else { throw Refused.unpack }

                let compSize = Int(compSizeRaw)
                let uncompSize = Int(uncompSizeRaw)
                totalUncompressed += Int64(uncompSize)
                guard totalUncompressed <= maxTotalBytes else { throw Refused.unpack }

                let localOffset = Int(localOffsetRaw)
                guard localOffset >= 0, localOffset <= raw.count - 30, u32(localOffset) == 0x04034b50 else {
                    throw Refused.unpack
                }
                let localNameLen = Int(u16(localOffset + 26))
                let localExtraLen = Int(u16(localOffset + 28))
                let (afterLocal, o1) = localOffset.addingReportingOverflow(30)
                let (afterName, o2) = afterLocal.addingReportingOverflow(localNameLen)
                let (dataOffset, o3) = afterName.addingReportingOverflow(localExtraLen)
                guard !o1, !o2, !o3, dataOffset >= 0, compSize >= 0, dataOffset <= raw.count - compSize else {
                    throw Refused.unpack
                }
                let isDir = name.hasSuffix("/") || unixMode == 0o040000
                let cleanPath = isDir ? String(name.dropLast(name.hasSuffix("/") ? 1 : 0)) : name
                entries.append(ZipEntry(
                    relativePath: cleanPath,
                    isDirectory: isDir,
                    method: method,
                    expectedCRC: expectedCRC,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    dataOffset: dataOffset
                ))
                cursor += headerSpan
            }

            try files.createDirectory(at: out, withIntermediateDirectories: true)
            let outRoot = out.standardizedFileURL.path
            var createdDirs: Set<String> = [outRoot]
            func ensureDir(_ dir: URL) throws {
                let path = dir.standardizedFileURL.path
                if createdDirs.contains(path) { return }
                guard path == outRoot || path.hasPrefix(outRoot + "/") else { throw Refused.unpack }
                try files.createDirectory(at: dir, withIntermediateDirectories: true)
                createdDirs.insert(path)
            }

            for entry in entries {
                if entry.relativePath.isEmpty { continue }
                let dest = out.appendingPathComponent(entry.relativePath).standardizedFileURL
                guard dest.path.hasPrefix(outRoot + "/") else { throw Refused.unpack }
                if entry.isDirectory {
                    try ensureDir(dest)
                    continue
                }
                try ensureDir(dest.deletingLastPathComponent())
                let compPtr = base.advanced(by: entry.dataOffset).assumingMemoryBound(to: UInt8.self)
                let output: Data
                if entry.method == 0 {
                    guard entry.compressedSize == entry.uncompressedSize else { throw Refused.unpack }
                    let actualCRC = entry.uncompressedSize == 0
                        ? UInt32(0)
                        : UInt32(crc32(0, compPtr, uInt(entry.uncompressedSize)))
                    guard actualCRC == entry.expectedCRC else { throw Refused.unpack }
                    output = entry.uncompressedSize == 0 ? Data() : Data(bytes: compPtr, count: entry.uncompressedSize)
                } else {
                    output = try inflateRaw(compPtr, compressedSize: entry.compressedSize,
                                            uncompressedSize: entry.uncompressedSize, expectedCRC: entry.expectedCRC)
                }
                try output.write(to: dest)
            }
            return .done
        }
    }

    private static func inflateRaw(_ input: UnsafePointer<UInt8>, compressedSize: Int,
                                   uncompressedSize: Int, expectedCRC: UInt32) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw Refused.unpack }
        defer { inflateEnd(&stream) }

        stream.next_in = UnsafeMutablePointer(mutating: input)
        stream.avail_in = uInt(compressedSize)

        if uncompressedSize == 0 {
            var scratchByte: UInt8 = 0
            let status: Int32 = withUnsafeMutablePointer(to: &scratchByte) { ptr in
                stream.next_out = ptr
                stream.avail_out = 1
                return inflate(&stream, Z_FINISH)
            }
            guard status == Z_STREAM_END, stream.total_out == 0, expectedCRC == 0 else { throw Refused.unpack }
            return Data()
        }

        var output = Data(count: uncompressedSize)
        let status: Int32 = output.withUnsafeMutableBytes { outBuf in
            guard let outBase = outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return Z_DATA_ERROR }
            stream.next_out = outBase
            stream.avail_out = uInt(uncompressedSize)
            return inflate(&stream, Z_FINISH)
        }
        guard status == Z_STREAM_END, Int(stream.total_out) == uncompressedSize else { throw Refused.unpack }
        let actualCRC: UInt32 = output.withUnsafeBytes { outBuf in
            guard let outBase = outBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return UInt32(crc32(0, outBase, uInt(uncompressedSize)))
        }
        guard actualCRC == expectedCRC else { throw Refused.unpack }
        return output
    }

    // MARK: - pieces

    private static func le32(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    /// The id's letters: each half-byte is a letter from a (0) to p (15).
    static func letters(_ bytes: some Sequence<UInt8>) -> String {
        String(bytes.flatMap { [$0 >> 4, $0 & 0x0f] }.map { Character(UnicodeScalar(UInt8(97) + $0)) })
    }

    /// Return the top-level length-delimited fields only after reading the whole message.
    private static func protobuf(_ b: Data) throws -> [(Int, Data)] {
        var out: [(Int, Data)] = []
        var i = b.startIndex
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard i < b.endIndex else { break }
                let byte = b[i]
                i += 1
                guard shift < 63 || byte <= 1 else { break }
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return value }
            }
            throw Refused.notCrx
        }
        var groups: [Int] = []
        while i < b.endIndex {
            let key = try varint()
            guard key >= 8, key <= UInt32.max else { throw Refused.notCrx }
            let field = Int(key >> 3), wire = key & 7
            switch wire {
            case 0:
                _ = try varint()
            case 1, 5:
                let width = wire == 1 ? 8 : 4
                guard width <= b.endIndex - i else { throw Refused.notCrx }
                i += width
            case 2:
                let length = try varint()
                guard length <= UInt64(b.endIndex - i) else { throw Refused.notCrx }
                let end = i + Int(length)
                if groups.isEmpty { out.append((field, b[i..<end])) }
                i = end
            case 3:
                // Match the usual protobuf nesting limit when skipping unknown groups.
                guard groups.count < 100 else { throw Refused.notCrx }
                groups.append(field)
            case 4:
                guard groups.popLast() == field else { throw Refused.notCrx }
            default:
                throw Refused.notCrx
            }
        }
        guard groups.isEmpty else { throw Refused.notCrx }
        return out
    }

    /// An RSA public key as Chrome writes it (SubjectPublicKeyInfo DER),
    /// checked against a PKCS#1 v1.5 SHA-256 signature.
    private static func verify(rsaSPKI: Data, signature: Data, digest: Data) -> Bool {
        var format = SecExternalFormat.formatOpenSSL
        var type = SecExternalItemType.itemTypePublicKey
        var items: CFArray?
        guard SecItemImport(rsaSPKI as CFData, nil, &format, &type, [], nil, nil, &items) == errSecSuccess,
              let key = (items as? [Any])?.first
        else { return false }
        return SecKeyVerifySignature(
            key as! SecKey, .rsaSignatureDigestPKCS1v15SHA256,
            digest as CFData, signature as CFData, nil
        )
    }
}
