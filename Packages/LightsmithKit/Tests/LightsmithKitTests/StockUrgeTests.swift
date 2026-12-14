@testable import LightsmithKit
import Foundation
import XCTest

/// A7 (`docs/AUTO-PLAN.md`): the correction each stock makes you want. Auto solves on Neutral;
/// the same values on another stock should need no more slider changes. For every stock × sample,
/// the Highlights and Shadows (on top of Auto's) that bring the stock's ends back to Neutral's:
/// the mean luma of the pixels Neutral puts in its bright band (90th–97th percentile) and dark band
/// (3rd–13th): in from the clipped white and protected black, where the sliders act. At full
/// Intensity and at new edits' (70 %). Positive Highlights: the stock rolls its highlights off
/// under Neutral's; negative Shadows: its shadows sit above Neutral's. Writes `build/auto-data/stock-urge.json`. Needs LIGHTSMITH_SAMPLES=1;
/// run with `tools/auto-tests.sh StockUrgeTests`.
final class StockUrgeTests: XCTestCase {
    struct Ends { let bright: [Int], dark: [Int], low: [Int], high: [Int] }
    /// One stock on one photo at one Intensity. Slider urges ×100; `mid`: the mid-tones' luma
    /// shift; `punch`: their spread over Neutral's; `bright`, `dark`: each band's luma off
    /// Neutral's (`neutralBright`, `neutralDark`) with Auto's values alone.
    struct Row {
        let photo: String, stock: String, amount: Double
        let highlights: Double, shadows: Double, mid: Double, punch: Double
        let bright: Double, dark: Double, neutralBright: Double, neutralDark: Double
    }

    static func mean(_ l: [Float], _ idx: [Int]) -> Double {
        idx.isEmpty ? 0 : Double(idx.reduce(Float(0)) { $0 + l[$1] }) / Double(idx.count)
    }

    /// The slider value in −1…1 where `f` (increasing) reaches `target`: bisection.
    static func solve(_ target: Double, _ f: (Double) -> Double) -> Double {
        var (lo, hi) = (-1.0, 1.0)
        if f(lo) >= target { return lo }
        if f(hi) <= target { return hi }
        for _ in 0..<8 {
            let mid = (lo + hi) / 2
            if f(mid) < target { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    func testStockUrge() throws {
        let urls = AutoReference.rafs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1 (samples/*.RAF).") }
        let stocks = StockLibrary.all.filter { $0.id != StockLibrary.standardID }
        // At full strength and at the Intensity new edits open with (where stocks are usually seen).
        let amounts = [1, StockLibrary.defaultAmount]
        let rows: [[Row]] = try AutoReference.eachPhoto(urls) { url in
            let source = try EditRenderer.Source(url: url)
            let photo = url.deletingPathExtension().lastPathComponent
            let settings = EditSettings.unedited(source)
            let scene = try AutoAdjust.Scene(source, settings: settings)
            let v = scene.solve(targets: AutoTuning.targets.adjusted(for: scene.classes), settings: settings).values
            let neutral = scene.lumas(v)
            let order = neutral.indices.sorted { neutral[$0] < neutral[$1] }
            let n = order.count
            func slice(_ a: Double, _ b: Double) -> [Int] { Array(order[Int(Double(n) * a)..<Int(Double(n) * b)]) }
            let ends = Ends(bright: slice(0.90, 0.97), dark: slice(0.03, 0.13), low: slice(0.35, 0.45), high: slice(0.55, 0.65))
            let targetBright = Self.mean(neutral, ends.bright), targetDark = Self.mean(neutral, ends.dark)
            let neutralLow = Self.mean(neutral, ends.low), neutralHigh = Self.mean(neutral, ends.high)
            let neutralPunch = neutralHigh - neutralLow, neutralMid = (neutralHigh + neutralLow) / 2
            return amounts.flatMap { amount in stocks.map { stock in
                var u = v
                func at(_ h: Double, _ s: Double) -> [Float] {
                    u.highlights = h
                    u.shadows = s
                    return scene.lumas(u, stock: stock.id, amount: amount)
                }
                var (h, s) = (v.highlights, v.shadows)
                for _ in 0..<2 {
                    h = Self.solve(targetBright) { Self.mean(at($0, s), ends.bright) }
                    s = Self.solve(targetDark) { Self.mean(at(h, $0), ends.dark) }
                }
                let plain = at(v.highlights, v.shadows)
                let lo = Self.mean(plain, ends.low), hi = Self.mean(plain, ends.high)
                return Row(photo: photo, stock: stock.id, amount: amount,
                           highlights: 100 * (h - v.highlights), shadows: 100 * (s - v.shadows),
                           mid: (lo + hi) / 2 - neutralMid, punch: neutralPunch > 0.5 ? (hi - lo) / neutralPunch : 1,
                           bright: Self.mean(plain, ends.bright) - targetBright, dark: Self.mean(plain, ends.dark) - targetDark,
                           neutralBright: targetBright, neutralDark: targetDark)
            } }
        }
        var json: [[String: Any]] = []
        print("Stock urge over \(urls.count) photos (slider ×100; median, 10th–90th): mid-tone L shift, punch vs Neutral")
        func pct(_ x: [Double], _ p: Double) -> Double { Double(percentile(x.map(Float.init), p)) }
        func median(_ x: [Double]) -> Double { pct(x, 0.5) }
        for amount in amounts {
            print(String(format: "Intensity %.0f %%", amount * 100))
            for stock in stocks {
                let r = rows.joined().filter { $0.stock == stock.id && $0.amount == amount }
                let h = r.map(\.highlights), s = r.map(\.shadows), m = r.map(\.mid), p = r.map(\.punch)
                let b = r.map(\.bright), d = r.map(\.dark)
                print(String(format: "%-14@ H %+5.1f (%+5.1f…%+5.1f)  S %+5.1f (%+5.1f…%+5.1f)  mid %+5.1f  punch %.2f  ends Δ bright %+5.1f (%+5.1f…%+5.1f) dark %+5.1f (%+5.1f…%+5.1f)",
                             stock.id as NSString, median(h), pct(h, 0.1), pct(h, 0.9), median(s), pct(s, 0.1), pct(s, 0.9),
                             median(m), median(p), median(b), pct(b, 0.1), pct(b, 0.9), median(d), pct(d, 0.1), pct(d, 0.9)))
                json.append(["stock": stock.id, "amount": amount, "highlights": median(h), "shadows": median(s), "mid": median(m), "punch": median(p),
                             "photos": r.map { ["photo": $0.photo, "highlights": $0.highlights, "shadows": $0.shadows,
                                                "mid": $0.mid, "punch": $0.punch, "bright": $0.bright, "dark": $0.dark,
                                                "neutralBright": $0.neutralBright, "neutralDark": $0.neutralDark] }])
            }
        }
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: try AutoReference.dataFile("stock-urge.json"))
    }
}
