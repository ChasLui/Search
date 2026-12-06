import Foundation

// A bookmarks file, as every browser exports one: Chrome, Safari, Firefox,
// Arc and the rest all write the same old Netscape format, an HTML page of
// nested lists. It is the one way in from a browser Search can't read
// directly, or from another Mac.
//
//     <DT><H3>Folder</H3>
//     <DL><p>
//         <DT><A HREF="https://example.com/">Example</A>
//     </DL><p>
//
// Read loosely, as browsers write it loosely: tags in any case, paragraphs
// and closing tags left out, attributes in any order. Only http and https
// addresses are kept, as the other imports do.

enum BookmarksFile {
    /// Links a read left out for not being web addresses (javascript:
    /// bookmarklets, file: and the like), for Replace Bookmarks… to say.
    final class Dropped { var count = 0 }

    /// A cancellable form used by the file importer. The progress closure gets
    /// stage names and work deltas, never bookmark contents.
    static func read(
        _ url: URL,
        control: ImportFile.Control,
        progress: (String, Int, Int?) -> Void = { _, _, _ in },
        dropped: Dropped? = nil
    ) throws -> [Bookmark]? {
        let data = try ImportFile.readData(url, control: control) { completed, total in
            progress("Reading bookmark file", completed, total)
        }
        try control.checkCancellation()
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
              text.range(of: "<DL", options: .caseInsensitive) != nil
        else { return nil }
        return try parse(text, control: control, progress: progress, dropped: dropped)
    }

    static func parse(_ text: String) -> [Bookmark] {
        (try? parse(text, control: ImportFile.Control())) ?? []
    }

    static func parse(
        _ text: String,
        control: ImportFile.Control,
        progress: (String, Int, Int?) -> Void = { _, _, _ in },
        dropped: Dropped? = nil
    ) throws -> [Bookmark] {
        try control.checkCancellation()

        var stack: [(title: String?, nodes: [Bookmark])] = []
        var root: [Bookmark] = []
        var heading: String?
        var bar = false

        func append(_ node: Bookmark) {
            if stack.isEmpty { root.append(node) } else { stack[stack.count - 1].nodes.append(node) }
        }

        var copy = text
        try copy.withUTF8 { bytes in
            let count = bytes.count
            guard let base = bytes.baseAddress, count > 0 else { return }

            var pos = 0
            var parsedThrough = 0
            var tagsSinceCheck = 0

            while pos < count {
                guard let ltPtr = memchr(base + pos, 0x3C, count - pos) else { break }
                let lt = UnsafeRawPointer(base).distance(to: ltPtr)
                let after = lt + 1
                guard after < count else { break }

                let b1 = bytes[after]
                var handled = false

                if (b1 | 0x20) == 0x61, after + 1 < count, !isWordByte(bytes[after + 1]) {
                    if let gtPtr = memchr(base + after + 1, 0x3E, count - (after + 1)) {
                        let openClose = UnsafeRawPointer(base).distance(to: gtPtr)
                        if let closeRange = findClosingTag(bytes, from: openClose + 1, tag0: 0x61, tag1: nil) {
                            let attrs = UnsafeBufferPointer(rebasing: bytes[(after + 1)..<openClose])
                            let body = UnsafeBufferPointer(rebasing: bytes[(openClose + 1)..<closeRange.start])
                            let title = clean(body)
                            if let href = extractAttribute(hrefName, in: attrs) {
                                if let url = webAddress(href) {
                                    append(.site(title.isEmpty ? (url.host() ?? href) : title, url))
                                } else {
                                    dropped?.count += 1
                                }
                            }
                            pos = closeRange.end
                            parsedThrough = pos
                            handled = true
                        }
                    }
                } else if (b1 | 0x20) == 0x68, after + 2 < count, bytes[after + 1] == 0x33, !isWordByte(bytes[after + 2]) {
                    if let gtPtr = memchr(base + after + 2, 0x3E, count - (after + 2)) {
                        let openClose = UnsafeRawPointer(base).distance(to: gtPtr)
                        if let closeRange = findClosingTag(bytes, from: openClose + 1, tag0: 0x68, tag1: 0x33) {
                            let attrs = UnsafeBufferPointer(rebasing: bytes[(after + 2)..<openClose])
                            let body = UnsafeBufferPointer(rebasing: bytes[(openClose + 1)..<closeRange.start])
                            heading = clean(body)
                            bar = extractAttribute(toolbarName, in: attrs)?.lowercased() == "true"
                            pos = closeRange.end
                            parsedThrough = pos
                            handled = true
                        }
                    }
                } else {
                    let closing = b1 == 0x2F
                    let dlStart = closing ? after + 1 : after
                    if dlStart + 1 < count,
                       (bytes[dlStart] | 0x20) == 0x64,
                       (bytes[dlStart + 1] | 0x20) == 0x6C,
                       (dlStart + 2 == count || !isWordByte(bytes[dlStart + 2])),
                       let gtPtr = memchr(base + dlStart + 2, 0x3E, count - (dlStart + 2)) {
                        let closeGT = UnsafeRawPointer(base).distance(to: gtPtr)
                        if !closing {
                            if stack.count >= 64 {
                                stack.append((nil, []))
                            } else if heading == nil, stack.isEmpty, root.isEmpty {
                                stack.append((nil, []))
                            } else if bar, stack.count <= 1 {
                                stack.append((nil, []))
                            } else {
                                stack.append((heading ?? "Folder", []))
                            }
                            heading = nil
                            bar = false
                        } else if let list = stack.popLast() {
                            if let title = list.title { append(.folder(title, list.nodes)) }
                            else if stack.isEmpty { root += list.nodes }
                            else { stack[stack.count - 1].nodes += list.nodes }
                        }
                        pos = closeGT + 1
                        parsedThrough = pos
                        handled = true
                    }
                }

                if handled {
                    tagsSinceCheck += 1
                    if tagsSinceCheck >= 64 {
                        tagsSinceCheck = 0
                        progress("Parsing bookmarks", parsedThrough, count)
                        try control.checkCancellation()
                    }
                } else {
                    pos = after
                }
            }

            try control.checkCancellation()
            progress("Parsing bookmarks", count, count)
        }

        while let list = stack.popLast() {
            try control.checkCancellation()
            if let title = list.title { append(.folder(title, list.nodes)) }
            else if stack.isEmpty { root += list.nodes }
            else { stack[stack.count - 1].nodes += list.nodes }
        }
        return root
    }

    private static let hrefName: [UInt8] = Array("href".utf8)
    private static let toolbarName: [UInt8] = Array("personal_toolbar_folder".utf8)

    @inline(__always)
    private static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) || b == 0x5F || b >= 0x80
    }

    @inline(__always)
    private static func isSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x0B
    }

    private static func findClosingTag(
        _ bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        tag0: UInt8,
        tag1: UInt8?
    ) -> (start: Int, end: Int)? {
        guard let base = bytes.baseAddress else { return nil }
        let count = bytes.count
        var pos = start
        while pos < count {
            guard let ltPtr = memchr(base + pos, 0x3C, count - pos) else { return nil }
            let lt = UnsafeRawPointer(base).distance(to: ltPtr)
            if lt + 2 < count, bytes[lt + 1] == 0x2F, (bytes[lt + 2] | 0x20) == tag0 {
                var i = lt + 3
                if let tag1 {
                    guard i < count, bytes[i] == tag1 else { pos = lt + 1; continue }
                    i += 1
                }
                while i < count, isSpace(bytes[i]) { i += 1 }
                if i < count, bytes[i] == 0x3E {
                    return (lt, i + 1)
                }
            }
            pos = lt + 1
        }
        return nil
    }

    private static func extractAttribute(_ target: [UInt8], in attrs: UnsafeBufferPointer<UInt8>) -> String? {
        guard let base = attrs.baseAddress else { return nil }
        let count = attrs.count
        let targetCount = target.count
        var i = 0
        while i < count {
            while i < count, isSpace(attrs[i]) { i += 1 }
            let nameStart = i
            while i < count, !isSpace(attrs[i]), attrs[i] != 0x3D { i += 1 }
            let nameLen = i - nameStart
            while i < count, isSpace(attrs[i]) { i += 1 }
            guard i < count else { break }
            guard attrs[i] == 0x3D else { continue }
            i += 1
            while i < count, isSpace(attrs[i]) { i += 1 }
            guard i < count else { break }

            let valStart: Int
            let valEnd: Int
            let quote = attrs[i]
            if quote == 0x22 || quote == 0x27 {
                i += 1
                valStart = i
                if let endPtr = memchr(base + i, Int32(quote), count - i) {
                    valEnd = UnsafeRawPointer(base).distance(to: endPtr)
                    i = valEnd + 1
                } else {
                    valEnd = count
                    i = count
                }
            } else {
                valStart = i
                while i < count, !isSpace(attrs[i]), attrs[i] != 0x3E { i += 1 }
                valEnd = i
            }

            if nameLen == targetCount {
                var match = true
                for k in 0..<targetCount {
                    let b = attrs[nameStart + k]
                    let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if lb != target[k] { match = false; break }
                }
                if match {
                    return decodeBytes(UnsafeBufferPointer(rebasing: attrs[valStart..<valEnd]))
                }
            }
        }
        return nil
    }

    private static func webAddress(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme else { return nil }
        let lower = scheme.lowercased()
        guard lower == "http" || lower == "https" else { return nil }
        if lower == scheme { return url }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = lower
        return parts.url
    }

    private static func clean(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return "" }
        let decoded: String
        if memchr(base, 0x3C, bytes.count) == nil {
            decoded = decodeBytes(bytes)
        } else {
            var stripped: [UInt8] = []
            stripped.reserveCapacity(bytes.count)
            var i = 0
            while i < bytes.count {
                if let ltPtr = memchr(base + i, 0x3C, bytes.count - i) {
                    let lt = UnsafeRawPointer(base).distance(to: ltPtr)
                    if lt > i { stripped.append(contentsOf: bytes[i..<lt]) }
                    if let gtPtr = memchr(base + lt + 1, 0x3E, bytes.count - (lt + 1)) {
                        i = UnsafeRawPointer(base).distance(to: gtPtr) + 1
                    } else {
                        stripped.append(contentsOf: bytes[lt..<bytes.count])
                        break
                    }
                } else {
                    stripped.append(contentsOf: bytes[i..<bytes.count])
                    break
                }
            }
            decoded = stripped.withUnsafeBufferPointer { decodeBytes($0) }
        }
        return decoded.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeBytes(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return "" }
        guard memchr(base, 0x26, bytes.count) != nil else {
            return String(decoding: bytes, as: UTF8.self)
        }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        let count = bytes.count
        var i = 0
        while i < count {
            guard let ampPtr = memchr(base + i, 0x26, count - i) else {
                out.append(contentsOf: bytes[i..<count])
                break
            }
            let amp = UnsafeRawPointer(base).distance(to: ampPtr)
            if amp > i { out.append(contentsOf: bytes[i..<amp]) }
            let searchLimit = min(count, amp + 14)
            var semi = -1
            var j = amp + 1
            while j < searchLimit {
                let b = bytes[j]
                if b == 0x3B { semi = j; break }
                if b == 0x26 || isSpace(b) { break }
                j += 1
            }
            if semi > amp + 1, let consumed = decodeEntity(bytes, start: amp + 1, end: semi, into: &out) {
                i = consumed
            } else {
                out.append(0x26)
                i = amp + 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func decodeEntity(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int, into out: inout [UInt8]) -> Int? {
        let len = end - start
        if bytes[start] == 0x23 {
            guard len >= 2 else { return nil }
            let hex = bytes[start + 1] == 0x78
            let dStart = hex ? start + 2 : start + 1
            guard dStart < end else { return nil }
            var value: UInt32 = 0
            for idx in dStart..<end {
                let b = bytes[idx]
                let digit: UInt32
                if b >= 0x30 && b <= 0x39 {
                    digit = UInt32(b - 0x30)
                } else if hex && b >= 0x61 && b <= 0x66 {
                    digit = UInt32(b - 0x61 + 10)
                } else if hex && b >= 0x41 && b <= 0x46 {
                    digit = UInt32(b - 0x41 + 10)
                } else {
                    return nil
                }
                let (mul, o1) = value.multipliedReportingOverflow(by: hex ? 16 : 10)
                let (sum, o2) = mul.addingReportingOverflow(digit)
                if o1 || o2 { return nil }
                value = sum
            }
            guard let scalar = Unicode.Scalar(value) else { return nil }
            for u in scalar.utf8 { out.append(u) }
            return end + 1
        }

        @inline(__always)
        func eq(_ literal: StaticString) -> Bool {
            guard len == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { p in
                for k in 0..<len {
                    let b = bytes[start + k]
                    let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if lb != p[k] { return false }
                }
                return true
            }
        }

        switch len {
        case 2:
            if eq("lt") { out.append(0x3C); return end + 1 }
            if eq("gt") { out.append(0x3E); return end + 1 }
        case 3:
            if eq("amp") { out.append(0x26); return end + 1 }
        case 4:
            if eq("quot") { out.append(0x22); return end + 1 }
            if eq("apos") { out.append(0x27); return end + 1 }
            if eq("nbsp") { out.append(0x20); return end + 1 }
        default:
            break
        }
        return nil
    }

    // MARK: - writing one

    /// A profile's bookmarks as a bookmarks page, written as Chrome writes
    /// its own (bookmark_html_writer.cc), the shape every browser and every
    /// bookmark-tidying tool expects: the same header, and the top level
    /// in a "Bookmarks bar" folder marked PERSONAL_TOOLBAR_FOLDER, which
    /// `parse` lifts back to the top — so a file exported, tidied somewhere
    /// else and brought back in replacing comes back as it went. No dates
    /// (Search keeps none) and no icons (they would make a few thousand
    /// bookmarks a file of megabytes).
    static func html(_ roots: [Bookmark]) -> String {
        var out = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>

        """
        func line(_ depth: Int, _ text: String) { out += String(repeating: "    ", count: depth) + text + "\n" }
        func write(_ nodes: [Bookmark], _ depth: Int) {
            for node in nodes {
                if let url = node.url {
                    line(depth, "<DT><A HREF=\"\(SpacesExport.escape(url))\">\(SpacesExport.escape(node.title))</A>")
                } else {
                    line(depth, "<DT><H3>\(SpacesExport.escape(node.title))</H3>")
                    line(depth, "<DL><p>")
                    write(node.children ?? [], depth + 1)
                    line(depth, "</DL><p>")
                }
            }
        }
        line(1, "<DT><H3 PERSONAL_TOOLBAR_FOLDER=\"true\">Bookmarks bar</H3>")
        line(1, "<DL><p>")
        write(roots, 2)
        line(1, "</DL><p>")
        out += "</DL><p>\n"
        return out
    }
}
