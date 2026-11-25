import FPVUI
import SwiftUI

@main
struct FPVApp: App {
    init() { Chromecast.shared.setUp() }

    var body: some Scene {
        WindowGroup { HomeView() }
    }
}
