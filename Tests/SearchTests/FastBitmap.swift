import AppKit
import QuartzCore

/// Fast RGBA8 snapshot of an `NSBitmapImageRep` for unit-test pixel assertions.
/// Converts the bitmap once via `CGContext` instead of calling
/// `NSBitmapImageRep.colorAt(x:y:)?.usingColorSpace(...)` per pixel.
struct FastBitmap {
    enum Space {
        case deviceRGB
        case sRGB
    }

    let width: Int
    let height: Int
    let bytes: [UInt8] // RGBA premultiplied, top-left origin, 4 bytes per pixel

    init?(_ rep: NSBitmapImageRep, space: Space = .deviceRGB) {
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        guard w > 0, h > 0, let cgImage = rep.cgImage else { return nil }
        let colorSpace: CGColorSpace? = switch space {
        case .deviceRGB: CGColorSpaceCreateDeviceRGB()
        case .sRGB: CGColorSpace(name: CGColorSpace.sRGB)
        }
        guard let colorSpace else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: info
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.width = w
        self.height = h
        self.bytes = buf
    }

    /// Unpremultiplied RGBA in `[0, 1]`, matching `NSBitmapImageRep.colorAt(x:y:)`.
    @inline(__always)
    func rgba(_ x: Int, _ y: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        guard x >= 0, x < width, y >= 0, y < height else { return (0, 0, 0, 0) }
        let idx = (y * width + x) * 4
        let aByte = bytes[idx + 3]
        if aByte == 255 {
            return (CGFloat(bytes[idx]) / 255.0,
                    CGFloat(bytes[idx + 1]) / 255.0,
                    CGFloat(bytes[idx + 2]) / 255.0,
                    1.0)
        }
        if aByte == 0 { return (0, 0, 0, 0) }
        let a = CGFloat(aByte) / 255.0
        return (min(1.0, CGFloat(bytes[idx]) / CGFloat(aByte)),
                min(1.0, CGFloat(bytes[idx + 1]) / CGFloat(aByte)),
                min(1.0, CGFloat(bytes[idx + 2]) / CGFloat(aByte)),
                a)
    }

    /// Premultiplied RGBA in `[0, 1]` (`r*a, g*a, b*a, a`).
    @inline(__always)
    func premultiplied(_ x: Int, _ y: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        guard x >= 0, x < width, y >= 0, y < height else { return (0, 0, 0, 0) }
        let idx = (y * width + x) * 4
        return (CGFloat(bytes[idx]) / 255.0,
                CGFloat(bytes[idx + 1]) / 255.0,
                CGFloat(bytes[idx + 2]) / 255.0,
                CGFloat(bytes[idx + 3]) / 255.0)
    }

    /// Counts pixels whose RGB L1 difference exceeds `threshold` (in `[0, 3]` scale).
    static func differs(_ a: FastBitmap, _ b: FastBitmap, rows: Range<Int>? = nil, threshold: CGFloat = 0.06) -> Int {
        guard a.width == b.width, a.height == b.height else { return Int.max }
        let yStart = max(0, rows?.lowerBound ?? 0)
        let yEnd = min(a.height, rows?.upperBound ?? a.height)
        guard yStart < yEnd else { return 0 }
        let w = a.width
        let intThresh = Int(threshold * 255.0)
        var count = 0
        a.bytes.withUnsafeBufferPointer { ap in
            b.bytes.withUnsafeBufferPointer { bp in
                for y in yStart..<yEnd {
                    var idx = y * w * 4
                    for _ in 0..<w {
                        let aa = ap[idx + 3], ba = bp[idx + 3]
                        if aa == 255 && ba == 255 {
                            let dr = abs(Int(ap[idx]) - Int(bp[idx]))
                            let dg = abs(Int(ap[idx + 1]) - Int(bp[idx + 1]))
                            let db = abs(Int(ap[idx + 2]) - Int(bp[idx + 2]))
                            if dr + dg + db > intThresh { count += 1 }
                        } else {
                            let ar = aa == 0 ? 0.0 : Double(ap[idx]) / Double(aa)
                            let ag = aa == 0 ? 0.0 : Double(ap[idx + 1]) / Double(aa)
                            let ab = aa == 0 ? 0.0 : Double(ap[idx + 2]) / Double(aa)
                            let br = ba == 0 ? 0.0 : Double(bp[idx]) / Double(ba)
                            let bg = ba == 0 ? 0.0 : Double(bp[idx + 1]) / Double(ba)
                            let bb = ba == 0 ? 0.0 : Double(bp[idx + 2]) / Double(ba)
                            if abs(ar - br) + abs(ag - bg) + abs(ab - bb) > Double(threshold) { count += 1 }
                        }
                        idx += 4
                    }
                }
            }
        }
        return count
    }
}

@MainActor
enum TestRender {
    /// Forces SwiftUI / AppKit / CoreAnimation layout & commit without blind 450ms sleeps.
    static func settle(_ view: NSView, milliseconds: Int = 45) async throws {
        view.window?.layoutIfNeeded()
        view.layoutSubtreeIfNeeded()
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(milliseconds))
        view.window?.layoutIfNeeded()
        view.layoutSubtreeIfNeeded()
        CATransaction.flush()
    }
}
