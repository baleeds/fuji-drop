import Foundation
import XCTest
@testable import LightsmithKit

/// The owner's marked Auto misses (Mark Auto Miss, exported with File › Export Auto Misses on the
/// Mac, `AutoMissExport`) against Auto as it is now, or any of `IPhoneBrightness`' variants: for
/// each counted change, whether Auto now lands nearer the owner's fix than the Auto they marked.
/// Only marked edits, only their counted changes (`docs/AUTO-PLAN.md`; owner edits aren't ground
/// truth: read patterns across misses, not one).
///
///     LIGHTSMITH_MISSES_DIR=~/Desktop/auto-misses LIGHTSMITH_VARIANTS=auto,stretch tools/auto-tests.sh AutoMissReportTests
final class AutoMissReportTests: XCTestCase {
    func testReport() throws {
        guard let dir = ProcessInfo.processInfo.environment["LIGHTSMITH_MISSES_DIR"] else { throw XCTSkip("Set LIGHTSMITH_MISSES_DIR.") }
        let folder = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
        let entries = try LibraryCoding.decoder().decode([AutoMissExport.Entry].self, from: Data(contentsOf: folder.appendingPathComponent(AutoMissExport.fileName)))
        print("MISS \(entries.count) marked, \(entries.filter { $0.original == nil }.count) without an original")
        // Per variant and control: nearer the fix than the marked Auto, farther, about the same.
        var tally: [String: [String: (nearer: Int, farther: Int, same: Int)]] = [:]
        for entry in entries {
            guard let file = entry.original else { print("MISS \(entry.photo): no original, skipped"); continue }
            let source = try EditRenderer.Source(url: folder.appendingPathComponent(AutoMissExport.originalsFolder).appendingPathComponent(file))
            let miss = entry.miss
            let counted = miss.countedChanges(source: source)
            print("MISS \(entry.photo) (\(entry.variantName), \(miss.app), \(miss.marked.formatted(date: .abbreviated, time: .omitted)))"
                  + (miss.note.isEmpty ? "" : ": \"\(miss.note)\""))
            for c in counted { print("MISS   \(c.text)") }
            let masks = try EditMasks.measure(source)
            for variant in try IPhoneBrightness.variants(source, masks: masks) {
                var line: [String] = []
                for c in counted {
                    guard let control = EditControls.named(c.name, source: source) else {
                        line.append("\(c.name): not a slider"); continue
                    }
                    let (was, fix, now) = (control.get(miss.auto), control.get(miss.fixed), control.get(variant.settings))
                    let (before, after) = (abs(was - fix), abs(now - fix))
                    // A tenth of the miss, or a hair: about the same.
                    let slack = max(0.1 * before, 0.01)
                    var t = tally[variant.name, default: [:]][c.name, default: (0, 0, 0)]
                    let verdict: String
                    if after < before - slack { (verdict, t.nearer) = ("nearer", t.nearer + 1) }
                    else if after > before + slack { (verdict, t.farther) = ("farther", t.farther + 1) }
                    else { (verdict, t.same) = ("same", t.same + 1) }
                    tally[variant.name, default: [:]][c.name] = t
                    line.append("\(control.title) \(control.text(now)) (\(verdict))")
                }
                print("MISS   \(variant.name): " + line.joined(separator: ", "))
            }
        }
        for (variant, controls) in tally.sorted(by: { $0.key < $1.key }) {
            for (name, t) in controls.sorted(by: { $0.key < $1.key }) {
                print("MISS TALLY \(variant) \(name): nearer \(t.nearer), farther \(t.farther), same \(t.same)")
            }
        }
    }
}
