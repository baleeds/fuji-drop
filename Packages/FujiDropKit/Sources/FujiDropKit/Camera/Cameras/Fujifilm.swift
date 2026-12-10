import Foundation

extension Cameras {
    /// Fujifilm. Every body starts as the X-T1 was calibrated (Standard's +1.13, the X-T1's noise
    /// table): Fujifilm meters its RAWs darker than Core Image's brightness and lifts its JPEGs.
    /// Bodies are X-Trans from the X-Pro1 on, apart from the Bayer ones listed; a name the make
    /// can't place counts as X-Trans, and `XTransDecoder` checks the file itself.
    public static let fujifilm = Make(
        id: "fujifilm", displayName: "Fujifilm", names: ["FUJIFILM", "FUJI"], showsNameWithModel: false,
        rawExtensions: ["RAF"],
        normalize: Fujifilm.modelName,
        recognizes: { $0.hasPrefix("X") || $0.hasPrefix("GFX") },
        bodies: Fujifilm.bodies,
        sensorFor: Fujifilm.sensor(of:),
        traits: CameraTraits(startExposure: Fujifilm.startExposure, noise: NoiseTuning.xT1),
        makerNotes: Fujifilm.makerNotes,
        usbSetup: "set its USB mode to USB CARD READER (MTP(PTP) on older bodies like the X-T1).")

    enum Fujifilm {
        /// Standard's exposure constant (`standard.stock`'s `exposureConstant`, 1.13): the median
        /// over the X-T1 samples of the exposure that puts a photo where the camera's JPEG has it
        /// (`FilmPathProbeTests`). Read from the stock so a re-bake moves it.
        static var startExposure: Double { StockLibrary.startExposure }

        /// A RAF's film simulation and DR, and the DR's push: DR200/DR400 hold the RAW 1/2 stops
        /// down and brighten the camera's JPEG to match.
        @Sendable static func makerNotes(_ bytes: Data) -> MakerNotes? {
            guard let note = FujiMakerNote(makerNote: bytes) else { return nil }
            return MakerNotes(settings: settings(film: note.filmSimulation, dynamicRange: note.effectiveDynamicRange),
                              exposurePushStops: note.dynamicRangeStops ?? 0)
        }

        /// Info's rows for a film simulation and a DR (100, 200, 400).
        static func settings(film: String?, dynamicRange: Int?) -> [CameraSetting] {
            [CameraSetting("Film simulation", film),
             CameraSetting("Dynamic range", dynamicRange.map { "DR\($0)" })].compactMap { $0 }
        }

        static let xTransII = Sensor(id: "x-trans-ii-16", pattern: .xTrans, megapixels: 16)
        /// The 40 MP X-Trans 5 HR: an X-T1 frame decodes to ~96 MB, these to ~240 MB.
        static let xTrans5HR = Sensor(id: "x-trans-5-hr-40", pattern: .xTrans, megapixels: 40)
        /// An X-Trans body the make knows only by name.
        static let xTrans = Sensor(id: "x-trans", pattern: .xTrans)
        static let bayer = Sensor(id: "fujifilm-bayer", pattern: .bayer)

        static let bodies: [Body] = [Body("X-T1", sensor: xTransII)]
            + ["X-T5", "X-T50", "X-H2", "X100VI", "X-E5"].map { Body($0, sensor: xTrans5HR) }

        /// Fujifilm's Bayer-sensor bodies (with GFX and X-A).
        static let bayerModels: Set<String> = ["X-T100", "X-T200", "X100", "X-S1", "X10", "XF1", "XF10"]

        /// Any body not known to be Bayer is X-Trans: every other X body, a RAF whose model
        /// isn't known, and a device whose name isn't a model ("camera").
        static func sensor(of model: String) -> Sensor {
            if model.hasPrefix("GFX") || model.hasPrefix("X-A") || bayerModels.contains(model) { return bayer }
            return xTrans
        }

        /// "FUJIFILM X-T1" → "X-T1"; "FinePix X100" → "X100"; "GFX 50S II" stays whole.
        @Sendable static func modelName(_ name: String) -> String {
            let s = Cameras.dropping(["FUJIFILM", "FUJI", "FINEPIX"], from: name)
            if s.hasPrefix("GFX") { return s }
            return s.split(separator: " ").first.map(String.init) ?? ""
        }
    }
}
