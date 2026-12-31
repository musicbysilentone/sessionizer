import CoreVideo
import Foundation

/// Hledá v okně Abletonu svislou čáru přehrávání.
///
/// Dva případy:
/// 1. Obraz stojí a čára jede (začátek skladby): čára je tam, kde se obraz právě změnil.
/// 2. Obraz jede a čára stojí (plynulý Follow): čára stojí, ale po obou stranách se obraz hýbe.
///    Tím se odliší od pevných okrajů panelů, které mají pohyb nejvýš z jedné strany.
final class HledacCary {
    private let rows = 90
    private var width = 0
    private var cur: [Int32] = []
    private var prev: [Int32] = []
    private var activity: [Float] = []
    private var hasPrev = false
    private var pending = -1
    private var pendingCount = 0

    /// Poslední známá poloha v pixelech okna.
    private(set) var position: Double?

    func reset() {
        hasPrev = false
        position = nil
        pending = -1
        pendingCount = 0
    }

    func process(_ buffer: CVPixelBuffer) -> Double? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return position }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 200, h > 200 else { return position }

        if w != width {
            width = w
            cur = [Int32](repeating: 0, count: rows * w)
            prev = cur
            activity = [Float](repeating: 0, count: w)
            reset()
        }

        let top = Double(h) * 0.20
        let span = Double(h) * 0.45
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        cur.withUnsafeMutableBufferPointer { out in
            for r in 0..<rows {
                let y = Int(top + span * Double(r) / Double(rows))
                let line = bytes + y * stride
                let o = r * w
                for x in 0..<w {
                    let p = line + x * 4
                    out[o + x] = (Int32(p[0]) + 2 * Int32(p[1]) + Int32(p[2])) / 4
                }
            }
        }
        defer {
            swap(&cur, &prev)
            hasPrev = true
        }
        guard hasPrev else { return position }
        analyse(w)
        return position
    }

    private func analyse(_ w: Int) {
        let d = 4
        let threshold: Int32 = 14
        var act = [Float](repeating: 0, count: w)
        var score = [Float](repeating: 0, count: w)

        cur.withUnsafeBufferPointer { c in
            prev.withUnsafeBufferPointer { p in
                for x in 0..<w {
                    var diff: Int32 = 0
                    var i = x
                    for _ in 0..<rows {
                        diff += abs(c[i] - p[i])
                        i += w
                    }
                    act[x] = Float(diff) / Float(rows)
                }
                for x in d..<(w - d) {
                    var bright: Float = 0, dark: Float = 0
                    var bSum: Float = 0, bSq: Float = 0, dSum: Float = 0, dSq: Float = 0
                    var i = x
                    for _ in 0..<rows {
                        let v = c[i], l = v - c[i - d], r = v - c[i + d]
                        let f = Float(v)
                        if l > threshold && r > threshold {
                            bright += 1; bSum += f; bSq += f * f
                        } else if l < -threshold && r < -threshold {
                            dark += 1; dSum += f; dSq += f * f
                        }
                        i += w
                    }
                    let useBright = bright >= dark
                    let n = useBright ? bright : dark
                    if n < Float(rows) * 0.4 { continue }
                    let mean = (useBright ? bSum : dSum) / n
                    let variance = (useBright ? bSq : dSq) / n - mean * mean
                    if variance < 400 { score[x] = n / Float(rows) }
                }
            }
        }

        var active = 0
        var prefix = [Float](repeating: 0, count: w + 1)
        for x in 0..<w {
            activity[x] = max(activity[x] * 0.9, act[x])
            if activity[x] > 2 { active += 1 }
            prefix[x + 1] = prefix[x] + activity[x]
        }
        let scrolling = Float(active) / Float(w) > 0.12

        var best = -1
        var bestWeight: Float = 0.35
        for x in 70..<(w - 70) where score[x] > 0 {
            var weight = score[x]
            if scrolling {
                let left = (prefix[x - 6] - prefix[x - 60]) / 54
                let right = (prefix[x + 60] - prefix[x + 6]) / 54
                weight *= min(1, min(left, right) / 1.5)
                if act[x] > 6 { weight *= 0.3 }
            } else if act[x] < 3 {
                continue
            }
            if weight > bestWeight { bestWeight = weight; best = x }
        }
        guard best >= 0 else { return }

        // Střed čáry, která je široká několik pixelů.
        var lo = best, hi = best
        while lo - 1 > 0, best - lo < 3, score[lo - 1] >= score[best] * 0.9 { lo -= 1 }
        while hi + 1 < w, hi - best < 3, score[hi + 1] >= score[best] * 0.9 { hi += 1 }
        let center = Double(lo + hi) / 2

        if let now = position, abs(center - now) <= 2 {
            if !scrolling { position = center }
            pendingCount = 0
            return
        }
        if !scrolling, let now = position, center > now, center - now < Double(w) * 0.03 {
            position = center
            pendingCount = 0
            return
        }
        // Větší skok přijmeme, až když se potvrdí ve více snímcích.
        let tolerance = scrolling ? 2 : Int(Double(w) * 0.03)
        if pending >= 0, abs(best - pending) <= tolerance {
            pendingCount += 1
        } else {
            pendingCount = 1
        }
        pending = best
        if pendingCount >= (scrolling ? 5 : 3) {
            position = center
            pendingCount = 0
        }
    }
}
