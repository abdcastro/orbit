import Foundation
import CoreGraphics
import Accelerate

/// A self-contained lossless WebP (VP8L) encoder.
/// macOS can read WebP but not write it, so Halo ships its own encoder.
/// Uses the subtract-green and predictor transforms plus simple run-length backward
/// references, with per-channel canonical Huffman coding.
enum WebPEncoder {

    static func encode(_ source: CGImage) throws -> Data {
        var image = source
        let maxDim = 16383
        if image.width > maxDim || image.height > maxDim {
            let s = Double(maxDim) / Double(max(image.width, image.height))
            image = try scaled(image, width: Int(Double(image.width) * s), height: Int(Double(image.height) * s))
        }
        let (pixels, width, height, hasAlpha) = try argbPixels(image)
        var px = pixels

        // Subtract green transform.
        for i in 0..<px.count {
            let p = px[i]
            let g = (p >> 8) & 0xff
            let r = (((p >> 16) & 0xff) &- g) & 0xff
            let b = ((p & 0xff) &- g) & 0xff
            px[i] = (p & 0xff00ff00) | (r << 16) | b
        }

        // Predictor transform.
        let sizeBits = 4
        let (residual, modes, tilesW) = predict(px, width: width, height: height, sizeBits: sizeBits)

        var w = BitWriter()
        w.write(0x2f, 8)
        w.write(UInt32(width - 1), 14)
        w.write(UInt32(height - 1), 14)
        w.write(hasAlpha ? 1 : 0, 1)
        w.write(0, 3)

        // Transform: subtract green (type 2)
        w.write(1, 1); w.write(2, 2)
        // Transform: predictor (type 0)
        w.write(1, 1); w.write(0, 2)
        w.write(UInt32(sizeBits - 2), 3)
        writeEntropyImage(&w, modes, width: tilesW, isMain: false)
        // No more transforms
        w.write(0, 1)

        writeEntropyImage(&w, residual, width: width, isMain: true)
        w.flush()

        var chunk = w.bytes
        let chunkSize = chunk.count
        if chunk.count % 2 == 1 { chunk.append(0) }

        var out = Data()
        out.append(contentsOf: Array("RIFF".utf8))
        out.append(le32(UInt32(4 + 8 + chunk.count)))
        out.append(contentsOf: Array("WEBP".utf8))
        out.append(contentsOf: Array("VP8L".utf8))
        out.append(le32(UInt32(chunkSize)))
        out.append(contentsOf: chunk)
        return out
    }

    // MARK: Pixels

    private static func le32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)])
    }

    private static func scaled(_ img: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw HaloError("Couldn't resize image.")
        }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let out = ctx.makeImage() else { throw HaloError("Couldn't resize image.") }
        return out
    }

    private static func argbPixels(_ img: CGImage) throws -> ([UInt32], Int, Int, Bool) {
        guard let format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32,
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                                renderingIntent: .defaultIntent) else {
            throw HaloError("Unsupported image format.")
        }
        let buffer = try vImage_Buffer(cgImage: img, format: format)
        defer { buffer.free() }
        let w = Int(buffer.width), h = Int(buffer.height)
        var out = [UInt32](repeating: 0, count: w * h)
        var alpha = false
        let base = buffer.data.assumingMemoryBound(to: UInt8.self)
        out.withUnsafeMutableBufferPointer { dst in
            for y in 0..<h {
                let row = base + y * buffer.rowBytes
                for x in 0..<w {
                    let p = row + x * 4
                    let r = UInt32(p[0]), g = UInt32(p[1]), b = UInt32(p[2]), a = UInt32(p[3])
                    if a != 255 { alpha = true }
                    dst[y * w + x] = (a << 24) | (r << 16) | (g << 8) | b
                }
            }
        }
        return (out, w, h, alpha)
    }

    // MARK: Predictor

    @inline(__always) private static func avg2(_ a: UInt32, _ b: UInt32) -> UInt32 {
        (((a ^ b) & 0xfefefefe) >> 1) &+ (a & b)
    }

    @inline(__always) private static func ch(_ p: UInt32, _ s: UInt32) -> Int { Int((p >> s) & 0xff) }

    @inline(__always) private static func select(_ L: UInt32, _ T: UInt32, _ TL: UInt32) -> UInt32 {
        var pL = 0, pT = 0
        for s in [UInt32(24), 16, 8, 0] {
            let est = ch(L, s) + ch(T, s) - ch(TL, s)
            pL += abs(est - ch(L, s))
            pT += abs(est - ch(T, s))
        }
        return pL < pT ? L : T
    }

    @inline(__always) private static func clamp(_ v: Int) -> UInt32 { UInt32(max(0, min(255, v))) }

    @inline(__always) private static func clampAddSubFull(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> UInt32 {
        var out: UInt32 = 0
        for s in [UInt32(24), 16, 8, 0] {
            out |= clamp(ch(a, s) + ch(b, s) - ch(c, s)) << s
        }
        return out
    }

    @inline(__always) private static func clampAddSubHalf(_ a: UInt32, _ b: UInt32) -> UInt32 {
        var out: UInt32 = 0
        for s in [UInt32(24), 16, 8, 0] {
            let av = ch(a, s), bv = ch(b, s)
            out |= clamp(av + (av - bv) / 2) << s
        }
        return out
    }

    @inline(__always) private static func sub(_ a: UInt32, _ b: UInt32) -> UInt32 {
        let ag = 0x00ff00ff &+ (a & 0xff00ff00) &- (b & 0xff00ff00)
        let rb = 0xff00ff00 &+ (a & 0x00ff00ff) &- (b & 0x00ff00ff)
        return (ag & 0xff00ff00) | (rb & 0x00ff00ff)
    }

    @inline(__always) private static func cost(_ r: UInt32) -> Int {
        var c = 0
        for s in [UInt32(24), 16, 8, 0] {
            c += abs(Int(Int8(bitPattern: UInt8((r >> s) & 0xff))))
        }
        return c
    }

    @inline(__always)
    private static func prediction(_ mode: Int, _ px: UnsafeBufferPointer<UInt32>, _ i: Int, _ w: Int) -> UInt32 {
        let L = px[i - 1], T = px[i - w], TL = px[i - w - 1], TR = px[i - w + 1]
        switch mode {
        case 0: return 0xff000000
        case 1: return L
        case 2: return T
        case 3: return TR
        case 4: return TL
        case 5: return avg2(avg2(L, TR), T)
        case 6: return avg2(L, TL)
        case 7: return avg2(L, T)
        case 8: return avg2(TL, T)
        case 9: return avg2(T, TR)
        case 10: return avg2(avg2(L, TL), avg2(T, TR))
        case 11: return select(L, T, TL)
        case 12: return clampAddSubFull(L, T, TL)
        default: return clampAddSubHalf(avg2(L, T), TL)
        }
    }

    private static func predict(_ pixels: [UInt32], width w: Int, height h: Int, sizeBits: Int)
        -> (residual: [UInt32], modes: [UInt32], tilesW: Int) {
        let bs = 1 << sizeBits
        let tw = (w + bs - 1) >> sizeBits, th = (h + bs - 1) >> sizeBits
        var modes = [UInt32](repeating: 0, count: tw * th)
        var residual = [UInt32](repeating: 0, count: w * h)
        let candidates = [1, 2, 3, 4, 5, 7, 10, 11, 12, 13]

        pixels.withUnsafeBufferPointer { px in
            residual.withUnsafeMutableBufferPointer { res in
                for ty in 0..<th {
                    for tx in 0..<tw {
                        let x0 = tx * bs, y0 = ty * bs
                        let x1 = min(w, x0 + bs), y1 = min(h, y0 + bs)
                        // Pick the best mode for the interior (x>0, y>0) pixels of the tile.
                        var bestMode = 1
                        if y1 > 1 && x1 > 1 {
                            var bestCost = Int.max
                            for m in candidates {
                                var c = 0
                                var y = max(1, y0)
                                while y < y1 {
                                    var x = max(1, x0)
                                    let row = y * w
                                    while x < x1 {
                                        let i = row + x
                                        c += cost(sub(px[i], prediction(m, px, i, w)))
                                        x += 1
                                    }
                                    if c >= bestCost { break }
                                    y += 1
                                }
                                if c < bestCost { bestCost = c; bestMode = m }
                            }
                        }
                        modes[ty * tw + tx] = UInt32(bestMode) << 8
                        for y in y0..<y1 {
                            for x in x0..<x1 {
                                let i = y * w + x
                                let pred: UInt32
                                if y == 0 { pred = x == 0 ? 0xff000000 : px[i - 1] }
                                else if x == 0 { pred = px[i - w] }
                                else { pred = prediction(bestMode, px, i, w) }
                                res[i] = sub(px[i], pred)
                            }
                        }
                    }
                }
            }
        }
        return (residual, modes, tw)
    }

    // MARK: Entropy-coded image

    private enum Token {
        case literal(UInt32)
        case copy(length: Int, distCode: Int)
    }

    private static func forEachToken(_ px: UnsafeBufferPointer<UInt32>, width: Int, _ body: (Token) -> Void) {
        let n = px.count
        var i = 0
        while i < n {
            var best = 0, bestCode = 0
            if i > 0 {
                let v = px[i - 1]
                var l = 0
                while i + l < n && l < 4096 && px[i + l] == v { l += 1 }
                if l > best { best = l; bestCode = 2 }
            }
            if i >= width {
                var l = 0
                while i + l < n && l < 4096 && px[i + l] == px[i + l - width] { l += 1 }
                if l > best { best = l; bestCode = 1 }
            }
            if best >= 3 {
                body(.copy(length: best, distCode: bestCode))
                i += best
            } else {
                body(.literal(px[i]))
                i += 1
            }
        }
    }

    /// Prefix-codes a length or distance value (>= 1) into (symbol, extraBitCount, extraBits).
    @inline(__always) private static func prefix(_ value: Int) -> (Int, Int, Int) {
        let n = value - 1
        if n < 4 { return (n, 0, 0) }
        let h = 63 - n.leadingZeroBitCount
        let second = (n >> (h - 1)) & 1
        let eb = h - 1
        return (2 * h + second, eb, n & ((1 << eb) - 1))
    }

    private static func writeEntropyImage(_ w: inout BitWriter, _ pixels: [UInt32], width: Int, isMain: Bool) {
        w.write(0, 1)               // no color cache
        if isMain { w.write(0, 1) } // no meta prefix codes

        var hG = [Int](repeating: 0, count: 280)
        var hR = [Int](repeating: 0, count: 256)
        var hB = [Int](repeating: 0, count: 256)
        var hA = [Int](repeating: 0, count: 256)
        var hD = [Int](repeating: 0, count: 40)

        pixels.withUnsafeBufferPointer { px in
            forEachToken(px, width: width) { t in
                switch t {
                case .literal(let p):
                    hG[Int((p >> 8) & 0xff)] += 1
                    hR[Int((p >> 16) & 0xff)] += 1
                    hB[Int(p & 0xff)] += 1
                    hA[Int(p >> 24)] += 1
                case .copy(let len, let dc):
                    hG[256 + prefix(len).0] += 1
                    hD[prefix(dc).0] += 1
                }
            }
        }

        let cG = Huffman.writeCode(&w, freq: hG)
        let cR = Huffman.writeCode(&w, freq: hR)
        let cB = Huffman.writeCode(&w, freq: hB)
        let cA = Huffman.writeCode(&w, freq: hA)
        let cD = Huffman.writeCode(&w, freq: hD)

        pixels.withUnsafeBufferPointer { px in
            forEachToken(px, width: width) { t in
                switch t {
                case .literal(let p):
                    cG.emit(&w, Int((p >> 8) & 0xff))
                    cR.emit(&w, Int((p >> 16) & 0xff))
                    cB.emit(&w, Int(p & 0xff))
                    cA.emit(&w, Int(p >> 24))
                case .copy(let len, let dc):
                    let (ls, lb, le) = prefix(len)
                    cG.emit(&w, 256 + ls)
                    if lb > 0 { w.write(UInt32(le), lb) }
                    let (ds, db, de) = prefix(dc)
                    cD.emit(&w, ds)
                    if db > 0 { w.write(UInt32(de), db) }
                }
            }
        }
    }
}

// MARK: - Bit writer

struct BitWriter {
    var bytes: [UInt8] = []
    private var acc: UInt64 = 0
    private var count = 0

    init() { bytes.reserveCapacity(1 << 16) }

    @inline(__always) mutating func write(_ value: UInt32, _ n: Int) {
        guard n > 0 else { return }
        acc |= UInt64(value & UInt32(truncatingIfNeeded: (UInt64(1) << n) - 1)) << count
        count += n
        while count >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: acc))
            acc >>= 8
            count -= 8
        }
    }

    mutating func flush() {
        if count > 0 { bytes.append(UInt8(truncatingIfNeeded: acc)); acc = 0; count = 0 }
    }
}

// MARK: - Huffman

struct HuffmanCode {
    var lengths: [UInt8]
    var codes: [UInt32]
    @inline(__always) func emit(_ w: inout BitWriter, _ s: Int) {
        let l = Int(lengths[s])
        if l > 0 { w.write(codes[s], l) }
    }
}

enum Huffman {
    static let codeLengthOrder = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]

    /// Writes a prefix code for `freq` into the stream and returns the code used for emitting symbols.
    static func writeCode(_ w: inout BitWriter, freq: [Int]) -> HuffmanCode {
        let used = freq.indices.filter { freq[$0] > 0 }
        let zero = HuffmanCode(lengths: [UInt8](repeating: 0, count: freq.count),
                               codes: [UInt32](repeating: 0, count: freq.count))
        if used.count <= 1 {
            let s = used.first ?? 0
            w.write(1, 1) // simple code
            w.write(0, 1) // one symbol
            if s < 2 { w.write(0, 1); w.write(UInt32(s), 1) } else { w.write(1, 1); w.write(UInt32(s), 8) }
            return zero // zero-bit symbol
        }
        if used.count == 2 && used[1] < 256 {
            w.write(1, 1); w.write(1, 1)
            let s0 = used[0]
            if s0 < 2 { w.write(0, 1); w.write(UInt32(s0), 1) } else { w.write(1, 1); w.write(UInt32(s0), 8) }
            w.write(UInt32(used[1]), 8)
            var code = zero
            code.lengths[used[0]] = 1; code.codes[used[0]] = 0
            code.lengths[used[1]] = 1; code.codes[used[1]] = 1
            return code
        }

        let lengths = limitedLengths(freq, maxLength: 15)
        writeNormal(&w, lengths: lengths)
        return HuffmanCode(lengths: lengths, codes: canonical(lengths))
    }

    private struct LenToken { let sym: Int; let extraBits: Int; let extra: Int }

    private static func writeNormal(_ w: inout BitWriter, lengths: [UInt8]) {
        w.write(0, 1) // normal code

        var tokens: [LenToken] = []
        var prev: UInt8 = 8
        var i = 0
        while i < lengths.count {
            let v = lengths[i]
            var run = 1
            while i + run < lengths.count && lengths[i + run] == v { run += 1 }
            var r = run
            if v == 0 {
                while r > 0 {
                    if r >= 11 { let k = min(r, 138); tokens.append(.init(sym: 18, extraBits: 7, extra: k - 11)); r -= k }
                    else if r >= 3 { tokens.append(.init(sym: 17, extraBits: 3, extra: r - 3)); r = 0 }
                    else { tokens.append(.init(sym: 0, extraBits: 0, extra: 0)); r -= 1 }
                }
            } else {
                if v != prev { tokens.append(.init(sym: Int(v), extraBits: 0, extra: 0)); prev = v; r -= 1 }
                while r > 0 {
                    if r >= 3 { let k = min(r, 6); tokens.append(.init(sym: 16, extraBits: 2, extra: k - 3)); r -= k }
                    else { tokens.append(.init(sym: Int(v), extraBits: 0, extra: 0)); r -= 1 }
                }
            }
            i += run
        }

        var clFreq = [Int](repeating: 0, count: 19)
        for t in tokens { clFreq[t.sym] += 1 }
        let usedCL = clFreq.indices.filter { clFreq[$0] > 0 }
        if usedCL.count == 1 { clFreq[usedCL[0] == 0 ? 1 : 0] = 1 }
        let clLengths = limitedLengths(clFreq, maxLength: 7)
        let clCodes = canonical(clLengths)

        var num = 19
        while num > 4 && clLengths[codeLengthOrder[num - 1]] == 0 { num -= 1 }
        w.write(UInt32(num - 4), 4)
        for k in 0..<num { w.write(UInt32(clLengths[codeLengthOrder[k]]), 3) }
        w.write(0, 1) // max_symbol = alphabet size

        for t in tokens {
            w.write(clCodes[t.sym], Int(clLengths[t.sym]))
            if t.extraBits > 0 { w.write(UInt32(t.extra), t.extraBits) }
        }
    }

    static func limitedLengths(_ freq: [Int], maxLength: Int) -> [UInt8] {
        var f = freq
        while true {
            let l = lengths(f)
            if Int(l.max() ?? 0) <= maxLength { return l }
            f = f.map { $0 == 0 ? 0 : max(1, $0 >> 1) }
        }
    }

    private static func lengths(_ f: [Int]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: f.count)
        let syms = f.indices.filter { f[$0] > 0 }
        if syms.isEmpty { return out }
        if syms.count == 1 { out[syms[0]] = 1; return out }
        var weight = syms.map { f[$0] }
        var parent = [Int](repeating: -1, count: syms.count)
        // Two-queue Huffman construction.
        let leaves = (0..<syms.count).sorted { weight[$0] != weight[$1] ? weight[$0] < weight[$1] : $0 < $1 }
        var q1 = leaves[...]
        var q2: [Int] = []
        var q2Head = 0
        func popMin() -> Int {
            if let a = q1.first, q2Head < q2.count {
                if weight[a] <= weight[q2[q2Head]] { q1 = q1.dropFirst(); return a }
                q2Head += 1; return q2[q2Head - 1]
            }
            if let a = q1.first { q1 = q1.dropFirst(); return a }
            q2Head += 1; return q2[q2Head - 1]
        }
        while (q1.count + (q2.count - q2Head)) > 1 {
            let a = popMin(), b = popMin()
            let node = weight.count
            weight.append(weight[a] + weight[b])
            parent.append(-1)
            parent[a] = node; parent[b] = node
            q2.append(node)
        }
        for (k, s) in syms.enumerated() {
            var d = 0, p = k
            while parent[p] != -1 { p = parent[p]; d += 1 }
            out[s] = UInt8(d)
        }
        return out
    }

    static func canonical(_ lengths: [UInt8]) -> [UInt32] {
        var blCount = [Int](repeating: 0, count: 16)
        for l in lengths where l > 0 { blCount[Int(l)] += 1 }
        var next = [Int](repeating: 0, count: 16)
        var code = 0
        for bits in 1...15 {
            code = (code + blCount[bits - 1]) << 1
            next[bits] = code
        }
        var out = [UInt32](repeating: 0, count: lengths.count)
        for s in lengths.indices {
            let l = Int(lengths[s])
            guard l > 0 else { continue }
            var c = UInt32(next[l]); next[l] += 1
            var r: UInt32 = 0
            for _ in 0..<l { r = (r << 1) | (c & 1); c >>= 1 }
            out[s] = r
        }
        return out
    }
}
