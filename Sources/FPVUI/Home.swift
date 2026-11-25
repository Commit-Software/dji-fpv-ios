import FPVKit
import SwiftUI

/// The app's two halves: the videos made from flying days, and the live picture from the goggles.
public struct HomeView: View {
    @StateObject private var store = Store()
    @StateObject private var devices = Devices()
    @StateObject private var accessories = Accessories()
    @StateObject private var link = GogglesLink()
    @State private var tab = Tab.videos
    @State private var path: [String] = []
    @State private var autoLive = false
    @State private var autoTest = false

    enum Tab { case videos, live }

    public init() {
        // FPV_LIVE=1 or FPV_TEST=1 at launch opens the live tab and starts it (TEST plays the recorded
        // clip, with no goggles), so it can be checked from the Mac.
        let env = ProcessInfo.processInfo.environment
        _autoLive = State(initialValue: env["FPV_LIVE"] != nil)
        _autoTest = State(initialValue: env["FPV_TEST"] != nil)
        _tab = State(initialValue: env["FPV_LIVE"] != nil || env["FPV_TEST"] != nil || env["FPV_SHOW"] == "live" ? .live : .videos)
    }

    public var body: some View {
        TabView(selection: $tab) {
            NavigationStack(path: $path) {
                VideosScreen(store: store, devices: devices, path: $path)
                    .navigationDestination(for: String.self) { id in
                        if let session = store.sessions.first(where: { $0.id == id }) {
                            EditorView(session: session, store: store).id(id)
                        }
                    }
            }
            .tabItem { Label("Videos", systemImage: "film.stack") }
            .tag(Tab.videos)

            NavigationStack {
                #if os(iOS)
                LiveScreen(link: link, accessories: accessories, auto: autoLive || autoTest, test: autoTest)
                #else
                Text("The live picture needs an iPhone.")
                #endif
            }
            .tabItem { Label("Live", systemImage: "dot.radiowaves.left.and.right") }
            .tag(Tab.live)
        }
        .tint(Theme.accent)
        .task {
            devices.onMoved = { store.reload() }
            accessories.start()
        }
        .task {
            // Notice a known card or device being plugged in.
            while !Task.isCancelled {
                await devices.check()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}
