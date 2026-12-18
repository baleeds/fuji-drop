import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

/// The people split between the faces (docs/PER-PERSON-PLAN.md): where each face's person is, for
/// Portrait's per-person adjustments. From the spike in tools/person-split (variant D).
///
/// Each face's person grows from seeds: the face's outline, and the limbs of the skeleton whose
/// nose, eyes and ears are in it (Vision's body pose). A skeleton with no face, or an instance mask
/// holding no seed (Vision's person instances), is a faceless person: their body is no face's, so
/// only All adjusts it. Every pixel of the people goes to the seed it's nearest by a path inside
/// them that pays for crossing the picture's edges, in that person's face widths; an instance mask
/// holding one seed gives its pixels to that seed. Worked out on a grid at most `Tuning.grid` long,
/// then brought up to the decode along the picture (`CIGuidedFilter`).
///
/// A share is smooth and covers more than the person: a face's person is its share × the person
/// mask (or the skin, or a face part), so their outline is the mask's own.
public struct PeopleSplit: @unchecked Sendable {
    /// Each face's share (`FaceParts.faces` order), 0…1, 8-bit, over the decode's extent. Saved as
    /// the masks are (`MaskFile` keeps only what's over 0).
    public let shares: [CIImage]

    /// The share of the faces in `faces` together (nil for none, or none of them split).
    public func share<S: Sequence<Int>>(of faces: S) -> CIImage? {
        faces.filter(shares.indices.contains).map { shares[$0] }.reduce(nil) { sum, share in
            sum.map { $0.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: share]) } ?? share
        }
    }

    /// The spike's values (tools/person-split/README.md).
    enum Tuning {
        /// The grid's long side.
        static let grid = 400
        /// A crossing's cost per unit of the picture's edge strength (Lab gradient, 1 at its 90th
        /// percentile on people), capped at `edgeCap`; and per unit the person mask falls short of
        /// 0.5 (leaving the people).
        static let edgeCost: Float = 4, edgeCap: Float = 3, outsideCost: Float = 30
        /// Above a face's top past this many face widths a path pays `abovePenalty` per width.
        static let aboveAllowance: Float = 0.6, abovePenalty: Float = 3
        /// Inside an instance mask holding one seed: that seed's distance times `instanceOwn`;
        /// every other seed's plus `instanceOther`.
        static let instanceOwn: Float = 0.3, instanceOther: Float = 5
        /// The softmax's temperature, in face widths.
        static let tau: Float = 0.12
        /// `CIGuidedFilter`'s radius (decode pixels) and epsilon.
        static let guidedRadius = 8.0, guidedEpsilon = 1e-3
        /// A joint counts from this confidence; a head point (nose, eyes, ears) for matching from `headConfidence`.
        static let jointConfidence: Float = 0.35, headConfidence: Float = 0.4
        /// An instance with no seed is a faceless person when it covers this share of the grid.
        static let facelessInstance = 0.01
    }

    // MARK: Measuring

    /// Splits `person` (the people, 0…1 at the decode's size, `PeopleMask.person`) between
    /// `faces`' faces, with what Vision found (`found`) over `picture` (the RGBA8 sRGB decode they
    /// were all measured from). Nil without faces.
    static func measure(picture: CGImage, person: CIImage, faces: FaceParts, found: PeopleFound) -> PeopleSplit? {
        guard !faces.faces.isEmpty else { return nil }
        let w = picture.width, h = picture.height
        let grid = Grid(width: w, height: h)
        let k = grid.scale
        // The picture's own (sRGB-encoded) values, not colour-managed.
        let raw = CIImage(cgImage: picture, options: [.colorSpace: NSNull()])
        let small = grid.sample(raw.clampedToExtent().applyingGaussianBlur(sigma: 1 / k).cropped(to: raw.extent), channels: 3)
        let p = grid.sample(person, channels: 1)
        let cost = Self.cost(small: small, people: p, grid: grid)

        var seeds = faces.faces.map { face -> Seed in
            let oval = FaceMeshTopology.faceOval.compactMap { face.points.indices.contains($0) ? face.points[$0] : nil }
            return Seed(cells: Set(grid.filled(oval.map { CGPoint(x: $0.x * k, y: $0.y * k) })),
                        scale: Float(face.width * k), top: Float(face.bounds.minY * k))
        }
        let match = Self.match(faces.faces, found.poses)
        // Each skeleton's limbs on the people.
        let limbs = found.poses.map { grid.limbs($0, scale: k).filter { p[$0] > 0.3 } }
        for (i, j) in match { seeds[i].cells.formUnion(limbs[j]) }
        for (j, pose) in found.poses.enumerated() where !match.values.contains(j) {
            let cells = limbs[j]
            guard cells.count >= 6 else { continue }
            let shoulders = pose.shoulderWidth.map { Float($0 * k) / 2.2 } ?? Float(pose.bounds.width * k) / 2
            seeds.append(Seed(cells: Set(cells), scale: max(shoulders, 8 * Float(k)), top: Float(pose.bounds.minY * k)))
        }
        // A cell two seeds claim (an arm across a chest) is neither's.
        var claims = [Int: Int]()
        for s in seeds { for c in s.cells { claims[c, default: 0] += 1 } }
        let contested = Set(claims.filter { $0.value > 1 }.keys)
        for i in seeds.indices { seeds[i].cells.subtract(contested) }

        // Instances: one holding one seed is that seed's; one holding none is a faceless person.
        var owner = [Int](repeating: -1, count: grid.count), strength = [Float](repeating: 0, count: grid.count)
        for inst in found.instances {
            let held = seeds.map { s -> Float in
                s.cells.isEmpty ? 0 : s.cells.reduce(0) { $0 + inst[$1] } / Float(s.cells.count)
            }
            let inside = inst.indices.filter { inst[$0] > 0.5 }
            let index: Int
            if held.allSatisfy({ $0 < 0.05 }) {
                // Its sure middle (the cells whose 5×5 neighbours are all well inside).
                let core = inside.filter { c in
                    let x = c % grid.width, y = c / grid.width
                    return (-2...2).allSatisfy { dy in (-2...2).allSatisfy { dx in grid.index(x + dx, y + dy).map { inst[$0] > 0.7 } ?? false } }
                }
                guard Double(inside.count) > Tuning.facelessInstance * Double(grid.count), core.count >= 6 else { continue }
                seeds.append(Seed(cells: Set(core), scale: Float(Double(inside.count).squareRoot()) / 4,
                                  top: Float(inside.map { $0 / grid.width }.min() ?? 0)))
                index = seeds.count - 1
            } else {
                // One seed mostly inside and no other: an instance holding two people is no help.
                let ranked = held.indices.sorted { held[$0] > held[$1] }
                guard held[ranked[0]] >= 0.5, ranked.count < 2 || held[ranked[1]] <= 0.3 else { continue }
                index = ranked[0]
            }
            for c in inside where inst[c] > strength[c] { owner[c] = index; strength[c] = inst[c] }
        }

        // Each seed's distance in its face widths (the seeds side by side), then the softmax
        // across seeds; only the faces' weights are kept (a faceless person only takes a share).
        let results = Distances(count: seeds.count), allSeeds = seeds, owners = owner
        DispatchQueue.concurrentPerform(iterations: allSeeds.count) { i in
            let s = allSeeds[i], scale = max(s.scale, 1)
            var d = grid.distances(from: s.cells, cost: cost)
            for c in d.indices {
                var v = d[c] / scale
                let y = Float(c / grid.width)
                v += Tuning.abovePenalty * max(s.top - Tuning.aboveAllowance * scale - y, 0) / scale
                if owners[c] >= 0 { v = owners[c] == i ? v * Tuning.instanceOwn : v + Tuning.instanceOther }
                d[c] = v
            }
            results.set(i, d)
        }
        let distances = results.all
        var weights = [[Float]](repeating: [Float](repeating: 0, count: grid.count), count: faces.faces.count)
        for c in 0..<grid.count {
            let best = distances.reduce(Float.infinity) { min($0, $1[c]) }
            guard best.isFinite else { continue }
            var total: Float = 0
            for (i, d) in distances.enumerated() {
                let e = d[c].isFinite ? exp(-(d[c] - best) / Tuning.tau) : 0
                total += e
                if i < weights.count { weights[i][c] = e }
            }
            for i in weights.indices { weights[i][c] /= total }
        }

        // Each face's share up to the decode along the picture (`CIGuidedFilter`, as in the spike:
        // the shares must stay a partition of unity, which a linear filter keeps), rendered over the
        // area it covers.
        let extent = raw.extent
        let black = CIImage(color: .black).cropped(to: extent)
        var shares: [CIImage] = []
        for (i, weight) in weights.enumerated() {
            // `CIGuidedFilter` brings the grid's weight up to its guide's size itself (by their
            // extents, so both finite). No CIFilterBuiltins wrapper for it: by name.
            let guided = EditRenderer.lumaImage(weight, width: grid.width, height: grid.height)
                .applyingFilter("CIGuidedFilter", parameters: [
                    "inputGuideImage": raw,
                    "inputRadius": Tuning.guidedRadius,
                    "inputEpsilon": Tuning.guidedEpsilon,
                ])
                .applyingFilter("CIColorClamp")
                // `CIGuidedFilter` puts its result in red alone; the 8-bit plane is the luma, so
                // grey it first (red alone made every share 0.299 of itself, Dec 18).
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                ])
            let covered = grid.covered(weights[i], people: p, pad: Tuning.guidedRadius + 2 / k, height: h).intersection(extent).integral
            let share = covered.isEmpty ? nil : MaskPlane.eightBit(guided.cropped(to: covered))?.image
            shares.append((share?.composited(over: black) ?? black).cropped(to: extent))
        }
        return PeopleSplit(shares: shares)
    }

    /// Each seed's distances, filled side by side.
    private final class Distances: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [[Float]]
        init(count: Int) { values = Array(repeating: [], count: count) }
        func set(_ i: Int, _ d: [Float]) { lock.withLock { values[i] = d } }
        var all: [[Float]] { lock.withLock { values } }
    }

    struct Seed {
        var cells: Set<Int>
        /// The person's face width (or a skeleton's equivalent), grid cells.
        var scale: Float
        /// Its top, grid rows.
        var top: Float
    }

    /// The cost of crossing each grid cell: more across the picture's edges, and out of the people.
    static func cost(small: [Float], people p: [Float], grid: Grid) -> [Float] {
        let n = grid.count, w = grid.width, h = grid.height
        var lab = [[Float]](repeating: [Float](repeating: 0, count: n), count: 3)
        for i in 0..<n {
            // L scaled to 0…255 as in 8-bit Lab (the spike's), so lightness edges weigh as they did there.
            let l = SRGB.lab(Double(small[i * 3]), Double(small[i * 3 + 1]), Double(small[i * 3 + 2]))
            lab[0][i] = Float(l.x * 2.55); lab[1][i] = Float(l.y); lab[2][i] = Float(l.z)
        }
        var edge = [Float](repeating: 0, count: n)
        for y in 0..<h {
            for x in 0..<w {
                let x0 = max(x - 1, 0), x1 = min(x + 1, w - 1), y0 = max(y - 1, 0), y1 = min(y + 1, h - 1)
                var sum: Float = 0
                for c in lab {
                    // Sobel.
                    let gx = (c[y0 * w + x1] + 2 * c[y * w + x1] + c[y1 * w + x1]) - (c[y0 * w + x0] + 2 * c[y * w + x0] + c[y1 * w + x0])
                    let gy = (c[y1 * w + x0] + 2 * c[y1 * w + x] + c[y1 * w + x1]) - (c[y0 * w + x0] + 2 * c[y0 * w + x] + c[y0 * w + x1])
                    sum += (gx * gx + gy * gy).squareRoot()
                }
                edge[y * w + x] = sum
            }
        }
        let onPeople = edge.indices.filter { p[$0] > 0.5 }.map { edge[$0] }
        let norm = onPeople.isEmpty ? 1 : max(percentile(onPeople, 0.9), 1e-6)
        return (0..<n).map { i in
            1 + Tuning.edgeCost * min(edge[i] / norm, Tuning.edgeCap) + Tuning.outsideCost * max(0.5 - p[i], 0)
        }
    }

    /// Each face paired with the skeleton whose head is in it: two or more of its nose, eyes and
    /// ears inside the face's box widened by a third, the most first, then the nearest nose.
    /// [face index: pose index].
    static func match(_ faces: [FaceParts.Face], _ poses: [PeopleFound.Pose]) -> [Int: Int] {
        var pairs: [(inside: Int, distance: Double, face: Int, pose: Int)] = []
        for (i, f) in faces.enumerated() {
            let b = f.bounds.insetBy(dx: -f.bounds.width / 3, dy: -f.bounds.height / 3)
            for (j, pose) in poses.enumerated() {
                let head = pose.head
                let inside = head.filter { b.contains($0) }.count
                guard inside >= 2 else { continue }
                let nose = pose.joints[.nose]?.point ?? pose.headCenter!
                pairs.append((inside, hypot(nose.x - f.bounds.midX, nose.y - f.bounds.midY) / max(f.width, 1), i, j))
            }
        }
        pairs.sort { ($0.inside, -$0.distance) > ($1.inside, -$1.distance) }
        var match = [Int: Int](), used = Set<Int>()
        for pair in pairs where match[pair.face] == nil && !used.contains(pair.pose) {
            match[pair.face] = pair.pose
            used.insert(pair.pose)
        }
        return match
    }

    // MARK: The grid

    struct Grid {
        let width: Int, height: Int
        /// Grid cells per decode pixel.
        let scale: Double
        var count: Int { width * height }

        init(width w: Int, height h: Int) {
            scale = min(1, Double(Tuning.grid) / Double(max(w, h, 1)))
            width = max(1, Int((Double(w) * scale).rounded()))
            height = max(1, Int((Double(h) * scale).rounded()))
        }

        /// `image` (at the decode's size, origin 0) brought down to the grid: `channels` values a
        /// cell, rows top first, raw (not colour-managed).
        func sample(_ image: CIImage, channels: Int) -> [Float] {
            let e = image.extent
            let rgba = EyeShadows.sample(image, CGAffineTransform(scaleX: Double(width) / e.width, y: Double(height) / e.height),
                                         width: width, height: height)
            return (0..<count * channels).map { rgba[$0 / channels * 4 + $0 % channels] }
        }

        func index(_ x: Int, _ y: Int) -> Int? {
            x >= 0 && y >= 0 && x < width && y < height ? y * width + x : nil
        }

        /// The cells inside a polygon (grid coordinates, top-left origin).
        func filled(_ polygon: [CGPoint]) -> [Int] {
            let inside = EyeShadows.fill(polygon, width, height)
            return inside.indices.filter { inside[$0] > 0.5 }
        }

        /// The cells along a line (grid coordinates).
        func line(_ a: CGPoint, _ b: CGPoint) -> [Int] {
            let steps = max(1, Int(max(abs(b.x - a.x), abs(b.y - a.y)).rounded(.up)))
            return (0...steps).compactMap { s in
                let t = Double(s) / Double(steps)
                return index(Int((a.x + (b.x - a.x) * t).rounded()), Int((a.y + (b.y - a.y) * t).rounded()))
            }
        }

        /// A skeleton's limbs (both ends seen) and its neck, on the grid; `scale` grid cells a pixel.
        func limbs(_ pose: PeopleFound.Pose, scale k: Double) -> [Int] {
            func at(_ j: PeopleFound.Joint) -> CGPoint? { pose.joints[j].map { CGPoint(x: $0.point.x * k, y: $0.point.y * k) } }
            var out: [Int] = []
            for (a, b) in PeopleFound.limbs { if let p = at(a), let q = at(b) { out += line(p, q) } }
            if let l = at(.leftShoulder), let r = at(.rightShoulder), let head = pose.headCenter {
                out += line(CGPoint(x: (l.x + r.x) / 2, y: (l.y + r.y) / 2), CGPoint(x: head.x * k, y: head.y * k))
            }
            return out
        }

        /// Geometric Dijkstra from `seeds` (8 neighbours, a step costing its two cells' mean
        /// times its length): each cell's least cost to reach.
        func distances(from seeds: Set<Int>, cost: [Float]) -> [Float] {
            var d = [Float](repeating: .infinity, count: count)
            var heap = MinHeap()
            for s in seeds { d[s] = 0; heap.push(0, s) }
            let diagonal = Float(2).squareRoot()
            while let (dist, c) = heap.pop() {
                guard dist <= d[c] else { continue }
                let x = c % width, y = c / width
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        guard let n = index(x + dx, y + dy) else { continue }
                        let step = (cost[c] + cost[n]) / 2 * (dx != 0 && dy != 0 ? diagonal : 1)
                        let next = dist + step
                        if next < d[n] { d[n] = next; heap.push(next, n) }
                    }
                }
            }
            return d
        }

        /// The decode's area (Core Image coordinates: origin at the bottom left) where a face's
        /// weight on the people is above a level's worth, grown by `pad` decode pixels. Empty if none.
        func covered(_ weight: [Float], people p: [Float], pad: Double, height h: Int) -> CGRect {
            var x0 = width, y0 = height, x1 = -1, y1 = -1
            for c in 0..<count where weight[c] * p[c] > 1 / 255 {
                let x = c % width, y = c / width
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
            guard x1 >= 0 else { return .null }
            let px0 = Double(x0) / scale - pad, px1 = Double(x1 + 1) / scale + pad
            let py0 = Double(y0) / scale - pad, py1 = Double(y1 + 1) / scale + pad
            return CGRect(x: px0, y: Double(h) - py1, width: px1 - px0, height: py1 - py0)
        }
    }

    /// A binary min-heap of (cost, cell).
    struct MinHeap {
        private var items: [(Float, Int)] = []
        mutating func push(_ cost: Float, _ cell: Int) {
            items.append((cost, cell))
            var i = items.count - 1
            while i > 0 {
                let parent = (i - 1) / 2
                guard items[parent].0 > items[i].0 else { break }
                items.swapAt(parent, i)
                i = parent
            }
        }
        mutating func pop() -> (Float, Int)? {
            guard let top = items.first else { return nil }
            let last = items.removeLast()
            if !items.isEmpty {
                items[0] = last
                var i = 0
                while true {
                    let l = 2 * i + 1, r = l + 1
                    var m = i
                    if l < items.count, items[l].0 < items[m].0 { m = l }
                    if r < items.count, items[r].0 < items[m].0 { m = r }
                    guard m != i else { break }
                    items.swapAt(m, i)
                    i = m
                }
            }
            return top
        }
    }
}

/// What Vision found of each person while measuring the people (`PeopleMask.measure`), for
/// splitting them between the faces (`PeopleSplit`). Not saved.
struct PeopleFound: Sendable {
    /// Body poses (`VNDetectHumanBodyPoseRequest`), in decode pixels (top-left origin).
    var poses: [Pose] = []
    /// Person instance masks (`VNGeneratePersonInstanceMaskRequest`: the whole frame's, at most
    /// four, then those of crops round the faces they don't hold), each 0…1 on the split's grid
    /// (`PeopleSplit.Grid`), zero outside its crop.
    var instances: [[Float]] = []

    /// Finds the people in `cg` (the decode): their poses over the whole frame, and their
    /// instances, again on a crop round each face of `faces` (pixels, top-left origin; largest
    /// first, at most `maxCrops`) whose middle no instance found so far holds, where it's one of a
    /// few. `handler`: one already on `cg` (`PeopleMask.segmentEveryone`'s), so the picture is
    /// prepared once. Empty where Vision fails: telling people apart is extra.
    static func find(in cg: CGImage, handler: VNImageRequestHandler? = nil, faces: [CGRect]) -> PeopleFound {
        let w = cg.width, h = cg.height, picture = CGRect(x: 0, y: 0, width: w, height: h)
        let grid = PeopleSplit.Grid(width: w, height: h)
        guard !faces.isEmpty else { return PeopleFound() }
        let handler = handler ?? VNImageRequestHandler(cgImage: cg, options: [:])
        let poses = VNDetectHumanBodyPoseRequest(), instances = VNGeneratePersonInstanceMaskRequest()
        try? VisionGate.perform([poses, instances], on: handler)
        var found = PeopleFound(poses: (poses.results ?? []).map { Pose($0, size: picture.size) },
                                instances: gridInstances(instances, handler: handler, crop: picture, size: picture.size, grid: grid))
        for f in faces.filter({ $0.width >= 8 }).sorted(by: { $0.width > $1.width }).prefix(maxCrops) {
            guard let middle = grid.index(Int(f.midX * grid.scale), Int(f.midY * grid.scale)),
                  !found.instances.contains(where: { $0[middle] > 0.5 }) else { continue }
            let r = bodyCrop(face: f).integral.intersection(picture)
            guard r.width >= 32, r.height >= 32, let image = cg.cropping(to: r) else { continue }
            let request = VNGeneratePersonInstanceMaskRequest()
            let cropHandler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? VisionGate.perform([request], on: cropHandler)) != nil else { continue }
            found.instances += gridInstances(request, handler: cropHandler, crop: r, size: picture.size, grid: grid)
        }
        return found
    }

    /// The crop round a face (pixels, top-left origin) that takes in their body, for a pass where
    /// they're one of a few.
    static func bodyCrop(face f: CGRect) -> CGRect {
        CGRect(x: f.midX - f.width * 3, y: f.minY - f.height * 1.5, width: f.width * 6, height: f.height * 10)
    }

    /// At most this many instance passes on crops.
    static let maxCrops = 24

    /// A performed instance request's people, each 0…1 on `grid`: `crop` is the part of the
    /// picture (`size`, pixels, top-left origin) it ran on; zero outside it.
    private static func gridInstances(_ request: VNGeneratePersonInstanceMaskRequest, handler: VNImageRequestHandler,
                                      crop: CGRect, size: CGSize, grid: PeopleSplit.Grid) -> [[Float]] {
        guard let observation = request.results?.first else { return [] }
        let picture = CGRect(origin: .zero, size: size)
        let black = CIImage(color: .black).cropped(to: picture)
        return observation.allInstances.compactMap { i in
            guard let buffer = try? observation.generateScaledMaskForImage(forInstances: IndexSet(integer: i), from: handler)
            else { return nil }
            let mask = CIImage(cvPixelBuffer: buffer)
            // Into the picture's Core Image coordinates (origin bottom left).
            let placed = mask.transformed(by: CGAffineTransform(scaleX: crop.width / mask.extent.width, y: crop.height / mask.extent.height)
                .concatenating(CGAffineTransform(translationX: crop.minX, y: size.height - crop.maxY)))
            return grid.sample(placed.composited(over: black).cropped(to: picture), channels: 1)
        }
    }

    enum Joint: CaseIterable, Sendable {
        case nose, leftEye, rightEye, leftEar, rightEar, leftShoulder, rightShoulder, leftElbow, rightElbow,
             leftWrist, rightWrist, leftHip, rightHip, leftKnee, rightKnee, leftAnkle, rightAnkle

        var vision: VNHumanBodyPoseObservation.JointName {
            switch self {
            case .nose: return .nose
            case .leftEye: return .leftEye
            case .rightEye: return .rightEye
            case .leftEar: return .leftEar
            case .rightEar: return .rightEar
            case .leftShoulder: return .leftShoulder
            case .rightShoulder: return .rightShoulder
            case .leftElbow: return .leftElbow
            case .rightElbow: return .rightElbow
            case .leftWrist: return .leftWrist
            case .rightWrist: return .rightWrist
            case .leftHip: return .leftHip
            case .rightHip: return .rightHip
            case .leftKnee: return .leftKnee
            case .rightKnee: return .rightKnee
            case .leftAnkle: return .leftAnkle
            case .rightAnkle: return .rightAnkle
            }
        }

        static let head: [Joint] = [.nose, .leftEye, .rightEye, .leftEar, .rightEar]
    }

    /// The limbs drawn as seeds.
    static let limbs: [(Joint, Joint)] = [
        (.leftShoulder, .rightShoulder), (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist), (.leftShoulder, .leftHip),
        (.rightShoulder, .rightHip), (.leftHip, .rightHip), (.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
        (.rightHip, .rightKnee), (.rightKnee, .rightAnkle),
    ]

    struct Pose: Sendable {
        /// The joints seen (at least `PeopleSplit.Tuning.jointConfidence`), decode pixels.
        var joints: [Joint: (point: CGPoint, confidence: Float)]

        /// The head's points seen well enough to match a face by.
        var head: [CGPoint] {
            Joint.head.compactMap { j in joints[j].flatMap { $0.confidence >= PeopleSplit.Tuning.headConfidence ? $0.point : nil } }
        }

        /// The middle of `head`, if any.
        var headCenter: CGPoint? {
            let head = self.head
            guard !head.isEmpty else { return nil }
            return CGPoint(x: head.map(\.x).reduce(0, +) / Double(head.count), y: head.map(\.y).reduce(0, +) / Double(head.count))
        }

        var shoulderWidth: Double? {
            guard let l = joints[.leftShoulder]?.point, let r = joints[.rightShoulder]?.point else { return nil }
            return hypot(l.x - r.x, l.y - r.y)
        }

        /// The joints' bounds.
        var bounds: CGRect {
            let ps = joints.values.map(\.point)
            guard let x0 = ps.map(\.x).min(), let x1 = ps.map(\.x).max(), let y0 = ps.map(\.y).min(), let y1 = ps.map(\.y).max()
            else { return .zero }
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }

        /// From Vision's observation over a picture `size` (pixels).
        init(_ observation: VNHumanBodyPoseObservation, size: CGSize) {
            var joints: [Joint: (point: CGPoint, confidence: Float)] = [:]
            let points = (try? observation.recognizedPoints(.all)) ?? [:]
            for j in Joint.allCases {
                guard let p = points[j.vision], p.confidence >= PeopleSplit.Tuning.jointConfidence else { continue }
                joints[j] = (CGPoint(x: p.location.x * size.width, y: (1 - p.location.y) * size.height), p.confidence)
            }
            self.joints = joints
        }

        init(joints: [Joint: (point: CGPoint, confidence: Float)]) { self.joints = joints }
    }
}
