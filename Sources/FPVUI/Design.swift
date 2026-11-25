import SwiftUI

/// The look shared by every screen: one accent colour, rounded cards, and a few building blocks.
enum Theme {
    static let accent = Color(red: 0.13, green: 0.58, blue: 0.98)
    static let good = Color(red: 0.20, green: 0.78, blue: 0.45)
    static let warm = Color(red: 1.0, green: 0.62, blue: 0.20)
    static let corner = 16.0
    /// The dark surfaces of the editor.
    static let stage = Color(white: 0.05)
    static let panel = Color(white: 0.12)
    static let raised = Color(white: 0.18)
}

/// A rounded box that groups things that belong together.
struct Card<Content: View>: View {
    var padding = 16.0
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }
}

/// A small coloured label saying what state something is in.
struct Chip: View {
    let text: String
    var icon: String?
    var color = Theme.accent

    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon) }
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 8).padding(.vertical, 4)
        .foregroundStyle(color)
        .background(color.opacity(0.15), in: Capsule())
    }
}

/// The heading above a group of cards.
struct Heading: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.title3.weight(.bold))
            Spacer()
            if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(.top, 8)
    }
}

/// The one main thing to do on a screen.
struct BigButtonStyle: ButtonStyle {
    var color = Theme.accent
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(.white)
            .background(color.opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.35),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// A quieter button for the second choice.
struct SoftButtonStyle: ButtonStyle {
    var color = Theme.accent
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .foregroundStyle(color.opacity(enabled ? 1 : 0.4))
            .background(color.opacity(configuration.isPressed ? 0.25 : 0.14), in: Capsule())
    }
}

/// What a screen shows when there is nothing in it yet, with the way forward.
struct EmptyNote<Action: View>: View {
    let icon: String
    let title: String
    let text: String
    @ViewBuilder var action: Action

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 44)).foregroundStyle(Theme.accent)
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            action.padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }
}

/// Something in progress, with what it is doing.
struct BusyCard: View {
    let title: String
    var detail: String?
    var fraction: Double?
    var stop: (() -> Void)?

    var body: some View {
        Card {
            HStack(spacing: 12) {
                if fraction == nil { ProgressView() }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if let stop { Button("Stop", action: stop).buttonStyle(SoftButtonStyle(color: .red)) }
            }
            if let fraction { ProgressView(value: fraction).tint(Theme.accent) }
        }
    }
}
