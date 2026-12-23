import CoreImage
import Foundation
import XCTest
@testable import LightsmithKit

/// The owner's blind white balance checks (Dec 10): one photo at two white balances, pick the one
/// you'd keep. Every photo is rendered as Auto opens it (its exposure, tone and regions) at the
/// white balances its session needs; blind pairs, sides shuffled, with some shown again later
/// swapped (`repeats`), go into `build/wb-pairs/index.html`, which records each choice (or "looks
/// the same to me": can't tell, or can and doesn't mind; or "skip": don't judge by this one, an
/// outlier, as the owner used "looks the same" on Dec 21) with how long it took, and saves the
/// answers as JSON. Sessions (LIGHTSMITH_WB_SESSION):
/// - `auto` (default): is Auto where the owner would keep it? Auto against Auto ±`mireds` and
///   ±`tint`, and Auto's skin tint halved (against Auto and against the camera).
/// - `camera`: how steady the eye is and how often it leaves the camera's white balance. The
///   camera against Auto, ±`mireds`, ±`smallMireds` and ±`tint`.
/// - `owner`: are the owner's edits good targets? Their own white balance (on Auto's edit
///   otherwise) against Auto's, on their edited photos where the two differ. (Dec 20, against a
///   prototype that moved skin warmth onto the Skin layer, nearly Auto: the owner's 18 to 6.)
/// - `exposure`: is Auto's brightness where the owner would keep it? Auto against Auto ±`stops`
///   and ±`smallStops`, its Highlights, Shadows and the rest as Auto set them.
/// - `iphone`: area tone (Dec 21): Auto against Auto with its Shadows at 0 and area tone's dark
///   areas on (`IPhoneBrightness`), dark areas as deep as the iPhone's, the Subject and people
///   held back 40 % (owner, Dec 21: dark clothes and hair lost detail). Then (Dec 21) its bright
///   side against it, on the photos whose bright areas it moves (LIGHTSMITH_ONLY). Now: Auto
///   (Smart Contrast) against Auto before it (`auto-old`).
/// - `push`: the owner's technique (Dec 22): Auto against push and recover (`IPhoneBrightness`,
///   `ContrastMode.pushRecover`).
/// - `stretch`: Auto against recover, then stretch (Dec 22): Contrast giving back the spread
///   Highlights and Shadows took, in proportion to their recovery (`ContrastMode.stretch`).
///
/// Photos: `samples/` (RAF, NEF, DNG) and `samples/edits/`, each name once; LIGHTSMITH_ONLY (names,
/// comma-separated) keeps only those. Needs LIGHTSMITH_SAMPLES=1:
///
///     tools/auto-tests.sh WhiteBalancePairsTests
///     LIGHTSMITH_WB_SESSION=camera LIGHTSMITH_ONLY=DSCF1013,DSCF1168 tools/auto-tests.sh WhiteBalancePairsTests
final class WhiteBalancePairsTests: XCTestCase {
    static let longEdge = 900.0
    /// The shifts: about the camera's own error on the owner's edits (9 mireds), and a tint the
    /// owner's portraits move by. The owner's eye stopped between them (Dec 10: 15 mireds the
    /// same way 12 times in 13 repeats, 8 mireds 1 in 6).
    static let mireds = 15.0
    static let smallMireds = 8.0
    static let tint = 6.0
    /// Exposure shifts (EV): about Auto's error on the owner's 33 edits (0.30), and half that.
    static let stops = 1.0 / 3, smallStops = 1.0 / 6
    /// Auto under this far from the camera (mireds, tint) isn't paired against it: no difference.
    static let autoMinMireds = 3.0, autoMinTint = 2.0
    /// Auto's tint at least this far from as shot (the skin rule's) is shown halved.
    static let halfTintMin = 4.0
    static func repeats(_ session: String) -> Int { ["exposure", "iphone", "push", "stretch"].contains(session) ? 8 : 10 }

    /// A white balance from as shot (mireds warmer, tint units), and exposure from Auto's (EV).
    struct Variant {
        let name: String
        let mireds: Double
        let tint: Double
        var stops = 0.0
    }

    /// One kind of pair: on up to `count` of the photos `on` keeps, `ref` against one of `others`.
    struct Recipe {
        let kind: String
        let ref: String
        let others: [String]
        let count: Int
        var on: ([String: Any]) -> Bool = { _ in true }
    }

    static func autoMoved(_ p: [String: Any]) -> Bool {
        let a = p["auto"] as! [String: Double]
        return abs(a["mireds"]!) >= autoMinMireds || abs(a["tint"]!) >= autoMinTint
    }

    static func autoTinted(_ p: [String: Any]) -> Bool { abs((p["auto"] as! [String: Double])["tint"]!) >= halfTintMin }

    static func recipes(_ session: String) -> [Recipe] {
        switch session {
        case "camera":
            return [
                Recipe(kind: "auto", ref: "camera", others: ["auto"], count: 25, on: autoMoved),
                Recipe(kind: "temperature", ref: "camera", others: ["warmer", "cooler"], count: 14),
                Recipe(kind: "temperature-small", ref: "camera", others: ["warmer-small", "cooler-small"], count: 21),
                Recipe(kind: "tint", ref: "camera", others: ["magenta", "green"], count: 8),
            ]
        case "owner":
            return [Recipe(kind: "owner", ref: "owner", others: ["auto"], count: 40, on: { $0["ownerDiffers"] as! Bool })]
        case "iphone":
            return [Recipe(kind: "smart-contrast", ref: "auto-old", others: ["auto"], count: 35)]
        case "push":
            return [Recipe(kind: "push", ref: "auto", others: ["push"], count: 35)]
        case "stretch":
            return [Recipe(kind: "stretch", ref: "auto", others: ["stretch"], count: 35)]
        case "exposure":
            return [
                Recipe(kind: "exposure", ref: "auto", others: ["auto-brighter", "auto-darker"], count: 40),
                Recipe(kind: "exposure-small", ref: "auto", others: ["auto-brighter-small", "auto-darker-small"], count: 15),
            ]
        default:
            return [
                Recipe(kind: "half-tint", ref: "auto", others: ["auto-halftint"], count: 15, on: autoTinted),
                Recipe(kind: "half-tint-camera", ref: "camera", others: ["auto-halftint"], count: 15, on: autoTinted),
                Recipe(kind: "auto-temperature", ref: "auto", others: ["auto-warmer", "auto-cooler"], count: 30),
                Recipe(kind: "auto-tint", ref: "auto", others: ["auto-magenta", "auto-green"], count: 12),
            ]
        }
    }

    /// Every white balance a session can show, from as shot, for a photo where Auto set
    /// (`m`, `t`).
    static func variants(auto m: Double, _ t: Double) -> [Variant] {
        [
            Variant(name: "camera", mireds: 0, tint: 0),
            Variant(name: "auto", mireds: m, tint: t),
            Variant(name: "warmer", mireds: mireds, tint: 0),
            Variant(name: "cooler", mireds: -mireds, tint: 0),
            Variant(name: "warmer-small", mireds: smallMireds, tint: 0),
            Variant(name: "cooler-small", mireds: -smallMireds, tint: 0),
            Variant(name: "magenta", mireds: 0, tint: tint),
            Variant(name: "green", mireds: 0, tint: -tint),
            Variant(name: "auto-warmer", mireds: m + mireds, tint: t),
            Variant(name: "auto-cooler", mireds: m - mireds, tint: t),
            Variant(name: "auto-magenta", mireds: m, tint: t + tint),
            Variant(name: "auto-green", mireds: m, tint: t - tint),
            Variant(name: "auto-halftint", mireds: m, tint: t / 2),
            Variant(name: "auto-brighter", mireds: m, tint: t, stops: stops),
            Variant(name: "auto-darker", mireds: m, tint: t, stops: -stops),
            Variant(name: "auto-brighter-small", mireds: m, tint: t, stops: smallStops),
            Variant(name: "auto-darker-small", mireds: m, tint: t, stops: -smallStops),
        ]
    }

    /// The photos: `samples/edits/` and `samples/` (some are in both: the edits' copy, beside the
    /// owner's edit, wins), LIGHTSMITH_ONLY applied.
    static var photoURLs: [URL] {
        let env = ProcessInfo.processInfo.environment
        guard env["LIGHTSMITH_SAMPLES"] == "1" else { return [] }
        let only = env["LIGHTSMITH_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        var seen = Set<String>()
        return (FilmPathProbeTests.rafs(in: "samples/edits", extensions: ["RAF", "DNG"])
            + FilmPathProbeTests.rafs(in: "samples", extensions: ["RAF", "NEF", "DNG"]))
            .filter { url in
                let name = url.deletingPathExtension().lastPathComponent
                return (only?.contains(name) ?? true) && seen.insert(name).inserted
            }
    }

    func testWhiteBalancePairs() throws {
        let urls = Self.photoURLs
        guard !urls.isEmpty else { throw XCTSkip("Set LIGHTSMITH_SAMPLES=1.") }
        let session = ProcessInfo.processInfo.environment["LIGHTSMITH_WB_SESSION"] ?? "auto"
        let recipes = Self.recipes(session)
        let shown = Set(recipes.flatMap { [$0.ref] + $0.others })
        let out = FilmPathProbeTests.repoRoot.appendingPathComponent("build/wb-pairs", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let photos = try AutoReference.eachPhoto(urls) { url -> [String: Any] in
            let source = try EditRenderer.Source(url: url)
            let sample = url.deletingPathExtension().lastPathComponent
            let folder = out.appendingPathComponent(sample, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let masks = try EditMasks.measure(source)
            let auto = try AutoAdjust.solve(source, settings: EditSettings.unedited(source)).withRegions(masks)
            let autoMireds = AutoReference.warmth(auto.settings.temperature, source: source)
            let autoTint = AutoReference.tintShift(auto.settings.tint, source: source)
            // The `owner` session's own: the owner's white balance on Auto's edit.
            var fixed: [String: EditSettings] = [:]
            var info: [String: Any] = ["ownerDiffers": false]
            if session == "owner", let owner = AutoReference.edit(for: url) {
                var s = auto.settings
                (s.temperature, s.tint) = (owner.temperature, owner.tint)
                (s[.skin].temperature, s[.skin].tint) = (owner[.skin].temperature, owner[.skin].tint)
                fixed["owner"] = s
                info["ownerDiffers"] = abs(AutoReference.warmth(s.temperature, source: source) - autoMireds) >= Self.autoMinMireds
                    || abs(AutoReference.tintShift(s.tint, source: source) - autoTint) >= Self.autoMinTint
                    || abs(s[.skin].temperature - auto.settings[.skin].temperature) * EditRenderer.Source.temperatureSliderMireds >= Self.autoMinMireds
                    || abs(s[.skin].tint - auto.settings[.skin].tint) * EditRenderer.Source.tintSliderUnits >= Self.autoMinTint
            }
            if ["iphone", "push", "stretch"].contains(session) {
                let names = session == "iphone" ? ["auto", "auto-old"] : ["auto", session]
                for v in try IPhoneBrightness.variants(source, masks: masks) where names.contains(v.name) {
                    fixed[v.name] = v.settings
                }
                info["hasPeople"] = masks.people != nil
            }
            var analyses: [EditAnalysis] = []
            let scale = source.scale(forLongEdge: Self.longEdge)
            for v in Self.variants(auto: autoMireds, autoTint) + fixed.keys.map({ Variant(name: $0, mireds: 0, tint: 0) })
                where shown.contains(v.name) {
                var s = auto.settings
                s.temperature = abs(v.mireds) < 0.01 ? nil : source.kelvin(miredOffset: v.mireds)
                s.tint = abs(v.tint) < 0.01 ? nil : source.asShotTint + v.tint
                s.exposure += v.stops
                if let f = fixed[v.name] { s = f }
                var analysis = analyses.first { $0.matches(s) }
                if analysis == nil, EditAnalysis.isNeeded(for: s) {
                    let a = try EditAnalysis.analyze(source, settings: s)
                    analyses.append(a)
                    analysis = a
                }
                let image = try EditRenderer.render(source, settings: s, scale: scale, analysis: analysis, masks: masks)
                let cg = try XCTUnwrap(EditRenderer.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                         colorSpace: SRGB.space))
                try AutoSheetTests.write(cg, to: folder.appendingPathComponent("\(v.name).jpg"))
            }
            return ["sample": sample, "asShot": ["kelvin": source.asShotTemperature, "tint": source.asShotTint],
                    "auto": ["mireds": autoMireds, "tint": autoTint], "notes": auto.notes,
                    "ownerEdited": AutoReference.edit(for: url) != nil].merging(info) { a, _ in a }
        }

        let pairs = Self.pairs(photos, recipes: recipes, repeats: Self.repeats(session))
        let data = try JSONSerialization.data(withJSONObject: [
            "created": ISO8601DateFormatter().string(from: Date()), "session": session,
            "shifts": ["mireds": Self.mireds, "smallMireds": Self.smallMireds, "tint": Self.tint,
                       "stops": Self.stops, "smallStops": Self.smallStops],
            "photos": photos, "pairs": pairs,
        ], options: [.sortedKeys])
        try data.write(to: out.appendingPathComponent("pairs.json"))
        let json = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
        try Self.page(json: json).write(to: out.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        print("Pairs (\(session)): \(out.path)/index.html (\(photos.count) photos, \(pairs.count) pairs)")
    }

    /// The pairs in the order shown, the same on every run for the same photos (seeded): each
    /// recipe on its photos, shuffled together; then `repeats` of them, sides swapped, each placed
    /// in the second half at least five pairs after its first showing.
    static func pairs(_ photos: [[String: Any]], recipes: [Recipe], repeats: Int) -> [[String: Any]] {
        var rng = SplitMix64(seed: 20261210)
        var list: [(sample: String, kind: String, ref: String, other: String)] = []
        for r in recipes {
            for p in photos.filter(r.on).shuffled(using: &rng).prefix(r.count) {
                list.append((p["sample"] as! String, r.kind, r.ref, r.others.randomElement(using: &rng)!))
            }
        }
        list.shuffle(using: &rng)
        var shown: [[String: Any]] = list.enumerated().map { i, p in
            let refLeft = Bool.random(using: &rng)
            return ["id": i, "sample": p.sample, "kind": p.kind, "ref": p.ref, "other": p.other,
                    "left": refLeft ? p.ref : p.other, "right": refLeft ? p.other : p.ref]
        }
        let firstHalf = Array(shown.prefix(shown.count / 2)).shuffled(using: &rng).prefix(repeats)
        for original in firstHalf {
            let id = original["id"] as! Int
            var again = original
            again["id"] = shown.count
            again["repeatOf"] = id
            (again["left"], again["right"]) = (original["right"], original["left"])
            let earliest = max(shown.count / 2, (shown.firstIndex { $0["id"] as! Int == id } ?? 0) + 5)
            shown.insert(again, at: Int.random(in: earliest...shown.count, using: &rng))
        }
        return shown
    }

    /// The check's page: one pair at a time on mid grey (nothing coloured near the photos), the
    /// answers kept in the browser as they're given and offered as JSON at the end, with a summary.
    /// How long a choice took is its strength, in three buckets: quick (under 3 s), medium,
    /// thoughtful (over 7 s); the owner's times on Dec 10 split in thirds near there.
    static func page(json: String) -> String {
        """
        <!doctype html><html><head><meta charset=utf-8><meta name=viewport content="width=device-width, initial-scale=1">
        <title>Which would you keep?</title><style>
        html, body { margin: 0; height: 100%; background: #777; color: #eee; font: 15px -apple-system, system-ui, sans-serif; }
        #app { display: flex; flex-direction: column; height: 100%; }
        header { display: flex; justify-content: space-between; padding: 8px 14px; color: #ddd; }
        #pair { flex: 1; display: flex; gap: 10px; padding: 0 10px; min-height: 0; align-items: center; justify-content: center; }
        #pair img { flex: 1 1 0; min-width: 0; max-height: 100%; object-fit: contain; cursor: pointer; border: 3px solid transparent; }
        #pair img:hover { border-color: #999; }
        footer { display: flex; gap: 10px; justify-content: center; padding: 12px; }
        button { font: inherit; padding: 10px 18px; border-radius: 8px; border: 0; background: #666; color: #fff; cursor: pointer; }
        button:hover { background: #555; }
        #done { padding: 24px; max-width: 900px; margin: 0 auto; line-height: 1.5; }
        #done table { border-collapse: collapse; margin: 8px 0 16px; }
        #done td, #done th { padding: 4px 14px 4px 0; text-align: left; }
        textarea { width: 100%; height: 120px; background: #666; color: #eee; border: 0; font: 12px ui-monospace, monospace; }
        .hint { color: #ccc; font-size: 13px; }
        </style></head><body><div id=app></div>
        <script type=application/json id=data>\(json)</script>
        <script>
        const data = JSON.parse(document.getElementById('data').textContent);
        const key = 'wb-pairs-' + data.created;
        let answers = JSON.parse(localStorage.getItem(key) || '[]');
        let shownAt = 0;
        const app = document.getElementById('app');
        const save = () => localStorage.setItem(key, JSON.stringify(answers));
        const speed = ms => ms < 3000 ? 'quick' : ms <= 7000 ? 'medium' : 'thoughtful';

        function show() {
          const i = answers.length;
          if (i >= data.pairs.length) return finish();
          const p = data.pairs[i];
          app.innerHTML = `<header><span>${i + 1} of ${data.pairs.length}</span>
            <span class=hint>Pick the one you'd keep. ← left · → right · ↓ looks the same to me · ↑ skip: don't judge by this one · ⌫ undo</span></header>
            <div id=pair><img id=L src="${p.sample}/${p.left}.jpg"><img id=R src="${p.sample}/${p.right}.jpg"></div>
            <footer><button id=bl>Left</button><button id=bs>Looks the same to me</button><button id=bk>Skip</button><button id=br>Right</button></footer>`;
          document.getElementById('L').onclick = document.getElementById('bl').onclick = () => answer('left');
          document.getElementById('R').onclick = document.getElementById('br').onclick = () => answer('right');
          document.getElementById('bs').onclick = () => answer('same');
          document.getElementById('bk').onclick = () => answer('skip');
          const next = data.pairs[i + 1];
          if (next) for (const v of [next.left, next.right]) new Image().src = `${next.sample}/${v}.jpg`;
          shownAt = performance.now();
        }

        function answer(side) {
          const p = data.pairs[answers.length];
          if (!p) return;
          const ms = Math.round(performance.now() - shownAt);
          answers.push({ id: p.id, choice: side === 'same' || side === 'skip' ? side : p[side], side, ms, speed: speed(ms),
                         at: new Date().toISOString() });
          save(); show();
        }

        function undo() { if (answers.length) { answers.pop(); save(); show(); } }

        document.addEventListener('keydown', e => {
          if (e.key === 'ArrowLeft') answer('left');
          else if (e.key === 'ArrowRight') answer('right');
          else if (e.key === 'ArrowDown') answer('same');
          else if (e.key === 'ArrowUp') answer('skip');
          else if (e.key === 'Backspace') { e.preventDefault(); undo(); }
        });

        const names = { camera: 'Camera', auto: 'Auto', owner: 'Your edit', 'auto-halftint': 'Auto, half tint',
          'auto-warmer': 'Auto warmer', 'auto-cooler': 'Auto cooler', 'auto-magenta': 'Auto more magenta', 'auto-green': 'Auto more green',
          warmer: 'Warmer', cooler: 'Cooler', 'warmer-small': 'A little warmer', 'cooler-small': 'A little cooler',
          magenta: 'More magenta', green: 'More green',
          'auto-brighter': 'Auto ⅓ EV brighter', 'auto-darker': 'Auto ⅓ EV darker',
          'auto-brighter-small': 'Auto ⅙ EV brighter', 'auto-darker-small': 'Auto ⅙ EV darker',
          'auto-old': 'Auto before Smart Contrast', push: 'Push and recover', stretch: 'Recover, then stretch' };
        const qmt = c => `${c.quick + c.medium + c.thoughtful} <span class=hint>(${c.quick} / ${c.medium} / ${c.thoughtful})</span>`;

        function finish() {
          const byId = Object.fromEntries(answers.map(a => [a.id, a]));
          // Repeats: the same one chosen both times ("looks the same" either time counted apart).
          let agree = 0, differ = 0, withSame = 0;
          for (const p of data.pairs.filter(p => p.repeatOf !== undefined)) {
            const a = byId[p.id], b = byId[p.repeatOf];
            if (!a || !b) continue;
            if (['same', 'skip'].includes(a.choice) || ['same', 'skip'].includes(b.choice)) withSame++;
            else if (a.choice === b.choice) agree++; else differ++;
          }
          // First showings only, by what was shown against what, each side's wins by speed.
          const tally = {};
          for (const p of data.pairs.filter(p => p.repeatOf === undefined)) {
            const a = byId[p.id]; if (!a) continue;
            const t = tally[`${p.other}|${p.ref}`] ??= { other: p.other, ref: p.ref, same: 0,
              won: { quick: 0, medium: 0, thoughtful: 0 }, lost: { quick: 0, medium: 0, thoughtful: 0 } };
            if (a.choice === 'same' || a.choice === 'skip') t.same++; else (a.choice === p.ref ? t.lost : t.won)[a.speed]++;
          }
          const rows = Object.values(tally).map(t =>
            `<tr><td>${names[t.other]} vs ${names[t.ref]}</td><td>${qmt(t.won)}</td><td>${qmt(t.lost)}</td><td>${t.same}</td></tr>`).join('');
          const result = JSON.stringify({ created: data.created, session: data.session, finished: new Date().toISOString(), answers }, null, 1);
          app.innerHTML = `<div id=done><h2>Done: ${answers.length} answers</h2>
            <p>Repeated pairs: <b>${agree}</b> the same both times, <b>${differ}</b> the other way, ${withSame} with a "looks the same".</p>
            <table><tr><th>Pair</th><th>First preferred</th><th>Second preferred</th><th>Looks the same / skipped</th></tr>${rows}</table>
            <p class=hint>In brackets: quick (under 3 s) / medium / thoughtful (over 7 s).</p>
            <p><button id=dl>Save answers</button> <button id=redo>Undo last</button></p>
            <p class=hint>Saves wb-answers.json to Downloads. Or copy:</p><textarea readonly>${result}</textarea></div>`;
          // Served by tools/pairs-server.py (on the phone): the answers saved beside the page.
          if (location.protocol.startsWith('http')) fetch('answers', { method: 'POST', body: result })
            .then(r => { if (r.ok) document.getElementById('dl').insertAdjacentHTML('afterend', ' <span class=hint>Saved on the Mac.</span>'); })
            .catch(() => {});
          document.getElementById('dl').onclick = () => {
            const a = document.createElement('a');
            a.href = URL.createObjectURL(new Blob([result], { type: 'application/json' }));
            a.download = 'wb-answers.json'; a.click();
          };
          document.getElementById('redo').onclick = undo;
        }
        show();
        </script></body></html>
        """
    }
}

/// A small seeded generator, so the pairs come out the same on every run.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
