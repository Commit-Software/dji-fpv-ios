import FPVKit
import SwiftUI
#if canImport(ExternalAccessory)
import ExternalAccessory
#endif

/// A look at what MFi accessory is plugged into the phone, to learn what the DJI goggles advertise.
/// iOS only reveals an accessory if the app declares one of the protocol strings it offers
/// (see `UISupportedExternalAccessoryProtocols` in project.yml), but once one matches, the accessory's
/// full advertised list comes back.
@MainActor
final class Accessories: ObservableObject {
    struct Seen: Identifiable {
        var id: Int
        var name: String
        var maker: String
        var model: String
        var protocols: [String]
    }

    @Published var seen: [Seen] = []
    @Published var checked = false
    /// Whether the DJI goggles are plugged in and talking to the phone.
    var goggles: Bool { seen.contains { $0.protocols.contains(GogglesLink.protocolString) } }
    #if canImport(ExternalAccessory) && os(iOS)
    private let manager = EAAccessoryManager.shared()
    #endif
    private var watching = false

    func start() {
        guard !watching else { return }
        watching = true
        #if canImport(ExternalAccessory) && os(iOS)
        manager.registerForLocalNotifications()
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .EAAccessoryDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .EAAccessoryDidDisconnect, object: nil)
        #endif
        scan()
    }

    @objc private func changed() { scan() }

    func scan() {
        checked = true
        #if canImport(ExternalAccessory) && os(iOS)
        seen = manager.connectedAccessories.map {
            Seen(id: $0.connectionID, name: $0.name, maker: $0.manufacturer, model: $0.modelNumber, protocols: $0.protocolStrings)
        }
        Store.log("accessories: " + (seen.isEmpty ? "none" :
            seen.map { "\($0.name) / \($0.maker) / \($0.model) :: \($0.protocols.joined(separator: ", "))" }.joined(separator: " | ")))
        #else
        seen = []
        #endif
    }
}
