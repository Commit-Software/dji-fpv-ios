import AVFoundation
import FPVKit
import SwiftUI
#if os(iOS)
import UIKit

/// Things the app itself adds to the live screen. Chromecast needs Google's Cast SDK, which is linked
/// into the app and not into this package, so the app hands its cast button in here at launch.
public enum LiveExtras {
    /// Makes the Chromecast button, given the address of the live HLS stream to play.
    @MainActor public static var chromecast: ((URL) -> AnyView)?
}

/// Ties the goggle feed to the screen and the web stream: the raw bytes go into the parser, each
/// finished frame is both shown on screen and offered to the browser stream.
@MainActor
final class LiveModel: ObservableObject {
    @Published var size: String?
    @Published var frames = 0
    /// Playing the recorded test clip in place of the goggles.
    @Published var testing = false
    private let feed = TestFeed()
    let cast = Cast()
    let display = AVSampleBufferDisplayLayer()
    private let parser = H264Parser()
    private let jpeg = JPEGTap()
    private let hls = HLSWriter()
    private var hlsStarted = false
    private let small = HLSWriter(pieceFrames: 12, window: 6)
    private let shrinker = Shrinker()
    private var smallStarted = false
    private unowned let link: GogglesLink

    init(link: GogglesLink) {
        self.link = link
        display.videoGravity = .resizeAspect
        cast.hls = hls
        cast.small = small
        // The 720p copy: every decoded picture is encoded again smaller and goes to its own HLS stream.
        jpeg.onImage = { [weak self] image in self?.shrinker.encode(image) }
        shrinker.onSample = { [weak self] sample, key in
            Task { @MainActor in
                guard let self else { return }
                if !self.smallStarted, key, let format = CMSampleBufferGetFormatDescription(sample) {
                    self.small.start(format: format); self.smallStarted = true
                }
                if self.smallStarted { self.small.append(sample) }
            }
        }
        small.onNote = { line in Task { @MainActor in Store.log("small " + line) } }
        hls.onNote = { line in Task { @MainActor in Store.log(line) } }
        parser.onSize = { [weak self] w, h in Task { @MainActor in self?.size = "\(w)x\(h)" } }
        parser.onSample = { [weak self] sample, key in
            guard let self else { return }
            if self.display.status != .failed { self.display.enqueue(sample) }
            self.frames += 1
            self.jpeg.decode(sample)
            // Start the HLS stream on the first keyframe, then feed every frame.
            if !self.hlsStarted, key, let format = CMSampleBufferGetFormatDescription(sample) {
                self.hls.start(format: format); self.hlsStarted = true
            }
            if self.hlsStarted { self.hls.append(sample) }
        }
        jpeg.onJPEG = { [weak self] data in Task { @MainActor in self?.cast.publish(data) } }
        link.onVideo = { [weak self] data in self?.parser.parse(data) }
    }

    func start() {
        parser.reset()
        hlsStarted = false
        smallStarted = false
        if display.status == .failed { display.flush() }
        link.start()
        UIApplication.shared.isIdleTimerDisabled = true // keep the screen on while the feed runs
    }

    /// Play the recorded clip through everything the goggle feed goes through.
    func startTest() {
        guard let feed else { return }
        parser.reset()
        hlsStarted = false
        smallStarted = false
        testing = true
        UIApplication.shared.isIdleTimerDisabled = true
        feed.start { [weak self] data in self?.parser.parse(data) }
    }

    func stop() {
        feed?.stop()
        testing = false
        link.stop()
        jpeg.stop()
        hls.stop()
        small.stop()
        shrinker.stop()
        hlsStarted = false
        smallStarted = false
        cast.stop()
        display.flushAndRemoveImage()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func toggleCast() {
        if cast.running { cast.stop() } else { cast.start() }
    }
}

/// Shows the decoded goggle video.
struct DisplayView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> UIView { Host(layer: layer) }
    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Host: UIView {
        init(layer: AVSampleBufferDisplayLayer) {
            super.init(frame: .zero)
            backgroundColor = .black
            self.layer.addSublayer(layer)
            self.displayLayer = layer
        }
        required init?(coder: NSCoder) { fatalError() }
        private var displayLayer: AVSampleBufferDisplayLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            // Grab the shared layer whichever host is on screen (windowed or full screen).
            if let dl = displayLayer {
                if dl.superlayer !== layer { layer.addSublayer(dl) }
                dl.frame = bounds
            }
        }
    }
}

/// The live tab: the goggle picture, and sending it to other screens.
struct LiveScreen: View {
    @StateObject private var model: LiveModel
    @ObservedObject private var link: GogglesLink
    @ObservedObject private var accessories: Accessories
    @State private var full = false
    @State private var began = false
    private let auto: Bool
    private let test: Bool

    /// `auto` starts the picture and the sharing at once (used when the app is launched for a check);
    /// with `test` it plays the recorded clip, so no goggles are needed.
    init(link: GogglesLink, accessories: Accessories, auto: Bool = false, test: Bool = false) {
        _model = StateObject(wrappedValue: LiveModel(link: link))
        (self.link, self.accessories, self.auto, self.test) = (link, accessories, auto, test)
    }

    private var running: Bool { if model.testing { return true }; if case .running = link.state { return true }; return false }
    private var opening: Bool { if case .opening = link.state { return true }; return false }

    @ViewBuilder private var picture: some View {
        DisplayView(layer: model.display)
            .background(.black)
            .overlay {
                if opening {
                    VStack(spacing: 10) { ProgressView().tint(.white); Text("Opening the goggles").font(.subheadline).foregroundStyle(.white) }
                } else if !running {
                    VStack(spacing: 8) {
                        Image(systemName: "eyeglasses").font(.system(size: 40)).foregroundStyle(.white.opacity(0.55))
                        Text("Nothing playing").font(.subheadline).foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if model.testing { Chip(text: "Test clip", icon: "testtube.2", color: Theme.warm).padding(10) }
            }
            .overlay(alignment: .bottomTrailing) {
                if running {
                    Button { full.toggle() } label: {
                        Image(systemName: full ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.body.weight(.semibold)).padding(10).background(.black.opacity(0.5), in: Circle()).foregroundStyle(.white)
                    }
                    .padding(10)
                }
            }
    }

    var body: some View {
        Group {
            if full {
                picture.ignoresSafeArea().background(Color.black.ignoresSafeArea())
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        picture
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
                        source
                        if running { ShareCard(cast: model.cast) }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 24)
                }
            }
        }
        .navigationTitle("Live")
        .toolbar(full ? .hidden : .visible, for: .navigationBar)
        .toolbar(full ? .hidden : .visible, for: .tabBar)
        .statusBarHidden(full)
        .onAppear {
            guard auto, !began else { return }
            began = true
            if test { model.startTest() } else { model.start() }
            model.cast.start()
        }
    }

    /// Where the picture comes from, and the button to start or stop it.
    @ViewBuilder private var source: some View {
        if running || opening {
            Card {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.testing ? "Playing the test clip" : "Live from the goggles").font(.headline)
                        Text([model.size.map { $0.replacingOccurrences(of: "x", with: " × ") }, "25 frames a second"].compactMap { $0 }.joined(separator: " · "))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Stop") { full = false; model.stop() }.buttonStyle(SoftButtonStyle(color: .red))
                }
                Text("Turn the phone sideways and tap the arrows on the picture for full screen.").font(.footnote).foregroundStyle(.secondary)
            }
        } else if accessories.goggles {
            Card {
                HStack(spacing: 8) { Chip(text: "Goggles connected", icon: "checkmark.circle.fill", color: Theme.good); Spacer() }
                Button { model.start() } label: { Label("Show the goggle video", systemImage: "play.fill") }.buttonStyle(BigButtonStyle())
                if case .stopped(let why) = link.state { Text(why).font(.footnote).foregroundStyle(.secondary) }
            }
            testOffer
        } else {
            Card {
                Label("Plug in the goggles", systemImage: "cable.connector").font(.headline)
                Text("Connect the goggles to the phone with a USB-C cable and turn them on. Close DJI Fly first: only one app can use the goggles at a time.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button { accessories.scan() } label: { Label("Look again", systemImage: "arrow.clockwise") }.buttonStyle(SoftButtonStyle())
            }
            testOffer
        }
    }

    private var testOffer: some View {
        Card {
            Label("No goggles to hand?", systemImage: "testtube.2").font(.headline)
            Text("Play a recorded stretch of goggle video to try the full screen, the Wi-Fi sharing and the casting.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button { model.startTest() } label: { Label("Play the test clip", systemImage: "play.fill") }.buttonStyle(SoftButtonStyle())
        }
    }
}

/// Sending the picture to other screens: a browser on the Wi-Fi, a video app, or a Chromecast.
struct ShareCard: View {
    @ObservedObject var cast: Cast

    var body: some View {
        Card {
            Toggle(isOn: Binding(get: { cast.running }, set: { on in if on { cast.start() } else { cast.stop() } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Watch on another screen", systemImage: "tv").font(.headline)
                    Text(cast.running ? "\(cast.viewers) watching in a browser" : "Share it with devices on the same Wi-Fi")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .tint(Theme.accent)
            if cast.running {
                Divider()
                if let button = LiveExtras.chromecast, let stream = URL(string: cast.url + "live.m3u8") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Chromecast").font(.subheadline.weight(.semibold))
                            Text("Tap the icon and pick the TV or display").font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        button(stream).frame(width: 44, height: 36)
                    }
                    Divider()
                }
                address("In a web browser", cast.url)
                address("In a video app such as VLC", cast.url + "live.m3u8")
                Text("A TV or cast device runs a few seconds behind the goggles.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func address(_ title: String, _ value: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(value).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1).minimumScaleFactor(0.7)
            }
            Spacer()
            Button { UIPasteboard.general.string = value } label: { Image(systemName: "doc.on.doc") }.buttonStyle(SoftButtonStyle())
        }
    }
}
#endif
