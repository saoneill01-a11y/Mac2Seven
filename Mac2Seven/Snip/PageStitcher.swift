import CoreGraphics
import Foundation

/// Joins pictures of a page, taken as it scrolls down, into one tall image.
///
/// It works out how far the page really moved by comparing each picture with the one before, rather than
/// trusting the distance that was asked for. Things that stay put at the bottom of the window (cookie bars,
/// chat buttons) are left out until the last picture, so they show once instead of on every piece.
actor PageStitcher {
    /// One picture, plus the average brightness of small blocks along every row (used for comparing).
    private struct Frame {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixels: [UInt8]
        let cells: [UInt8]
        let colorSpace: CGColorSpace
    }

    enum Step {
        /// The page moved and there may be more below.
        case moved
        /// Nothing (that can be matched) moved: this is the bottom of the page.
        case stopped
        /// The image is as tall as it's allowed to get.
        case full
    }

    private static let columns = 96
    /// About 400 MB while joining. A page 2,500 pixels wide can be 40,000 pixels tall.
    private static let maxPixels = 100_000_000

    private var last: Frame?
    private var output = Data()
    private var outputRows = 0
    /// How far down the page the top of `last` is, in pixels.
    private var offset = 0

    /// Starts again with the picture taken at the top of the page.
    func begin(_ image: CGImage) -> Bool {
        output = Data()
        outputRows = 0
        offset = 0
        last = Self.frame(image)
        return last != nil
    }

    /// Adds the next picture. `expected` is how many pixels the page was asked to scroll.
    func add(_ image: CGImage, expected: Int) -> Step {
        guard let a = last, let b = Self.frame(image), a.width == b.width, a.height == b.height else { return .stopped }
        guard let shift = Self.shift(from: a, to: b, expected: expected) else { return .stopped }
        append(a, upTo: a.height - Self.fixedFooter(a, b, shift: shift))
        offset += shift
        last = b
        return (outputRows + b.height) * b.width >= Self.maxPixels ? .full : .moved
    }

    /// The whole page, ending with everything in the last picture.
    func finish() -> CGImage? {
        guard let frame = last else { return nil }
        append(frame, upTo: frame.height)
        last = nil
        defer { output = Data() }
        guard let provider = CGDataProvider(data: output as CFData) else { return nil }
        return CGImage(width: frame.width, height: outputRows, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.width * 4, space: frame.colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Whether two pictures show the same thing (the page has finished moving and drawing).
    nonisolated static func same(_ a: CGImage, _ b: CGImage) async -> Bool {
        guard let a = frame(a), let b = frame(b), a.cells.count == b.cells.count else { return false }
        return zip(a.cells, b.cells).allSatisfy { abs(Int($0) - Int($1)) <= 2 }
    }

    /// Copies the rows of `frame` that aren't in the image yet, stopping before row `end`.
    private func append(_ frame: Frame, upTo end: Int) {
        let start = max(outputRows - offset, 0)
        guard end > start else { return }
        frame.pixels.withUnsafeBufferPointer { p in
            output.append(p.baseAddress! + start * frame.bytesPerRow, count: (end - start) * frame.bytesPerRow)
        }
        outputRows += end - start
    }

    // MARK: Comparing

    private static func frame(_ image: CGImage) -> Frame? {
        let w = image.width, h = image.height
        guard w >= columns, h > 0 else { return nil }
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let rowBytes = w * 4
        var pixels = [UInt8](repeating: 255, count: rowBytes * h)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        var cells = [UInt8](repeating: 0, count: columns * h)
        pixels.withUnsafeBufferPointer { p in
            cells.withUnsafeMutableBufferPointer { out in
                for y in 0..<h {
                    for c in 0..<columns {
                        let x0 = c * w / columns, x1 = (c + 1) * w / columns
                        var sum = 0
                        var i = y * rowBytes + x0 * 4
                        for _ in x0..<x1 {
                            sum += Int(p[i]) + 2 * Int(p[i + 1]) + Int(p[i + 2])
                            i += 4
                        }
                        out[y * columns + c] = UInt8(sum / (4 * (x1 - x0)))
                    }
                }
            }
        }
        return Frame(width: w, height: h, bytesPerRow: rowBytes, pixels: pixels, cells: cells, colorSpace: space)
    }

    /// How many pixels the page moved up between two pictures, or nil if it didn't.
    private static func shift(from a: Frame, to b: Frame, expected: Int) -> Int? {
        let h = a.height
        // Only blocks that changed say anything about movement; toolbars and blank areas don't.
        var changed: [Int] = []
        for i in 0..<a.cells.count where abs(Int(a.cells[i]) - Int(b.cells[i])) > 6 { changed.append(i) }
        guard changed.count > 20 else { return nil }
        let every = max(changed.count / 6000, 1)
        let sample = stride(from: 0, to: changed.count, by: every).map { changed[$0] }

        var scores = [Double](repeating: 0, count: h)
        a.cells.withUnsafeBufferPointer { pa in
            b.cells.withUnsafeBufferPointer { pb in
                for s in 1..<h {
                    var hits = 0, seen = 0
                    for i in sample {
                        let from = i + s * columns
                        guard from < pa.count else { break } // the sample is in row order
                        // Skip spots that stayed the same: something fixed (a cookie bar, say) may be covering the page.
                        if abs(Int(pa[from]) - Int(pb[from])) <= 1 { continue }
                        seen += 1
                        if abs(Int(pa[from]) - Int(pb[i])) <= 3 { hits += 1 }
                    }
                    if seen >= 20, seen * 20 >= sample.count { scores[s] = Double(hits) / Double(seen) }
                }
            }
        }
        guard let best = scores.max(), best >= 0.6 else { return nil }
        // Evenly spaced rows (tables, lists) can match at several distances; take the likeliest one.
        return scores.indices.filter { scores[$0] >= best - 0.01 }.min { abs($0 - expected) < abs($1 - expected) }
    }

    /// The height of anything that stayed in place at the bottom while the page moved.
    private static func fixedFooter(_ a: Frame, _ b: Frame, shift: Int) -> Int {
        let h = a.height
        let first = max(h - h * 3 / 10, shift)
        var top = h
        for c in 0..<columns {
            // The page's usual background in this column, so blank space above an object isn't counted as part of it.
            var counts = [Int](repeating: 0, count: 256)
            for y in 0..<first { counts[Int(a.cells[y * columns + c])] += 1 }
            let background = counts.indices.max { counts[$0] < counts[$1] } ?? 255
            var start = first, low = 255, high = 0, stayed = false
            for y in first...h {
                let v = y < h ? Int(a.cells[y * columns + c]) : 0
                if y < h, abs(v - Int(b.cells[y * columns + c])) <= 1 {
                    low = min(low, v)
                    high = max(high, v)
                    // The page's own content would have moved up by `shift`.
                    if abs(v - Int(b.cells[(y - shift) * columns + c])) > 6 { stayed = true }
                } else {
                    // A real object has some detail in it; a blank run is just background.
                    if stayed, y - start >= 12, high - low > 12 {
                        while start < y, abs(Int(a.cells[start * columns + c]) - background) <= 1 { start += 1 }
                        top = min(top, start)
                    }
                    (start, low, high, stayed) = (y + 1, 255, 0, false)
                }
            }
        }
        return h - top
    }
}
