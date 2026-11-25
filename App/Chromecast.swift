import FPVUI
import GoogleCast
import SwiftUI

/// Sends the live goggle video to a Chromecast. The Chromecast fetches the HLS stream from this phone
/// over the Wi-Fi and plays it with Google's standard receiver, so nothing needs registering with Google.
final class Chromecast: NSObject, GCKSessionManagerListener {
    static let shared = Chromecast()
    /// The live stream to play once a Chromecast is picked.
    var stream: URL?

    @MainActor func setUp() {
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        GCKCastContext.setSharedInstanceWith(options)
        GCKCastContext.sharedInstance().sessionManager.add(self)
        LiveExtras.chromecast = { url in
            Chromecast.shared.stream = url
            return AnyView(CastButton())
        }
    }

    private func play() {
        guard let stream, let client = GCKCastContext.sharedInstance().sessionManager.currentCastSession?.remoteMediaClient else { return }
        let info = GCKMediaInformationBuilder(contentURL: stream)
        info.streamType = .live
        info.contentType = "application/x-mpegURL"
        info.hlsVideoSegmentFormat = .FMP4
        let about = GCKMediaMetadata(metadataType: .movie)
        about.setString("FPV goggles, live", forKey: kGCKMetadataKeyTitle)
        info.metadata = about
        client.loadMedia(info.build())
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKCastSession) { play() }
    func sessionManager(_ sessionManager: GCKSessionManager, didResumeCastSession session: GCKCastSession) { play() }
}

/// Google's own cast button: it finds the Chromecasts on the Wi-Fi and shows the list to pick from.
struct CastButton: UIViewRepresentable {
    func makeUIView(context: Context) -> GCKUICastButton {
        GCKCastContext.sharedInstance().discoveryManager.startDiscovery()
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
        button.tintColor = .tintColor
        return button
    }
    func updateUIView(_ uiView: GCKUICastButton, context: Context) {}
}
