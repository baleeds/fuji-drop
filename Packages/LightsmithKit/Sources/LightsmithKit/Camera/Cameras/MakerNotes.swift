import Foundation

/// What a make's maker note says about a frame, as far as the app uses it: settings to show in
/// Info, and how far the camera held the RAW down (Fujifilm DR200/DR400) for the editor to
/// push back. Each make reads its own (`Make.makerNotes`).
public struct MakerNotes: Equatable, Sendable {
    /// In the order Info shows them.
    public var settings: [CameraSetting]
    /// Stops the camera underexposed the RAW, to add to a new edit's starting exposure.
    public var exposurePushStops: Double

    public init(settings: [CameraSetting], exposurePushStops: Double = 0) {
        self.settings = settings
        self.exposurePushStops = exposurePushStops
    }
}

/// One in-camera setting, labelled as the make names it: "Film simulation: Classic Chrome",
/// "Active D-Lighting: Auto".
public struct CameraSetting: Codable, Hashable, Sendable {
    public var label: String
    public var value: String

    public init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    /// Nil when the file doesn't say.
    public init?(_ label: String, _ value: String?) {
        guard let value else { return nil }
        self.init(label, value)
    }
}
