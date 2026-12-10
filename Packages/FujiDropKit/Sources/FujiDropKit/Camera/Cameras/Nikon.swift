import Foundation

extension Cameras {
    /// Nikon: Bayer bodies. No traits of its own yet: the D5200 and D7200 start at Core Image's
    /// own brightness and noise defaults (the generic camera's), which put the sample NEFs within
    /// ±0.16 EV of the camera's JPEG (docs/CAMERAS-PLAN.md), until more frames calibrate them.
    public static let nikon = Make(
        id: "nikon", displayName: "Nikon", names: ["NIKON"], showsNameWithModel: true,
        rawExtensions: ["NEF"],
        normalize: Nikon.modelName,
        recognizes: Nikon.isModel,
        bodies: Nikon.bodies,
        sensorFor: { _ in Nikon.bayer },
        traits: CameraTraits(),
        makerNotes: Nikon.makerNotes,
        usbSetup: "nothing to set: the D5200 and D7200 connect as they are.")

    enum Nikon {
        /// A NEF's Picture Control and Active D-Lighting, for Info only: both shape the camera's
        /// JPEG, not the RAW, so nothing to push (agreed Dec 9, 2026; docs/CAMERAS-PLAN.md).
        @Sendable static func makerNotes(_ bytes: Data) -> MakerNotes? {
            guard let note = NikonMakerNote(makerNote: bytes) else { return nil }
            return MakerNotes(settings: [CameraSetting("Picture Control", note.pictureControlDisplayName),
                                         CameraSetting("Active D-Lighting", note.activeDLightingName)].compactMap { $0 })
        }

        static let bayer = Sensor(id: "nikon-bayer", pattern: .bayer)
        static let apsC24 = Sensor(id: "nikon-dx-24", pattern: .bayer, megapixels: 24)

        static let bodies: [Body] = [
            Body("D5200", sensor: apsC24),
            Body("D7200", sensor: apsC24),
        ]

        /// "NIKON D7200" → "D7200"; "NIKON Z 6" → "Z 6".
        @Sendable static func modelName(_ name: String) -> String {
            Cameras.dropping(["NIKON CORPORATION", "NIKON"], from: name)
        }

        /// A Nikon body named without the maker, as a device may be: "D7200", "D850", "Z6_3", "DF".
        @Sendable static func isModel(_ name: String) -> Bool {
            name.range(of: #"^(D\d{1,4}[A-Z]?|Z ?\d*[A-Z_0-9 ]*|DF)$"#, options: .regularExpression) != nil
        }
    }
}
