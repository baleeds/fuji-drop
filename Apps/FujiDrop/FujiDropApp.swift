import SwiftUI
import TipKit

@main
struct FujiDropApp: App {
    init() {
        try? Tips.configure()
    }

    var body: some Scene {
        WindowGroup {
            ImportView()
        }
    }
}
