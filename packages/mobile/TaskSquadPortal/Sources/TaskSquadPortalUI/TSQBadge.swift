import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// A status or label capsule. Colours follow DESIGN.md §2.3: the label in the
/// status colour on a 15% tint of it, with a faint rim, so no badge is a solid
/// block and a list stays calm while its states remain distinct.
public struct TSQBadge: View {
    public enum Variant { case `default`, secondary, outline, success, warning, danger }
    let text: String
    var variant: Variant = .secondary
    public init(_ text: String, variant: Variant = .secondary) { self.text = text; self.variant = variant }
    public init(status: String) {
        let presentation = StatusPresentation(status)
        text = presentation.label
        switch presentation.tone {
        case .success: variant = .success
        case .info: variant = .default
        case .warning: variant = .warning
        case .danger: variant = .danger
        case .neutral: variant = presentation.variant == .outline ? .outline : .secondary
        }
    }

    public var body: some View {
        Text(text).font(Font.footnote.weight(.semibold)).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .foregroundStyle(foreground)
            .background(fill, in: Capsule())
            .overlay { Capsule().strokeBorder(rim, lineWidth: 1) }
            .contentTransition(.interpolate)
            .animation(.easeOut(duration: TSQTheme.motionBase), value: text)
    }
    /// The status colour, or nil for the neutral variants.
    private var hue: Color? {
        switch variant {
        case .default: TSQTheme.brand
        case .success: TSQTheme.green
        case .warning: TSQTheme.amber
        case .danger: TSQTheme.red
        case .secondary, .outline: nil
        }
    }
    private var foreground: Color { hue ?? (variant == .outline ? TSQTheme.mutedForeground : TSQTheme.foreground) }
    private var fill: Color {
        if let hue { return hue.opacity(0.15) }
        return variant == .outline ? .clear : TSQTheme.muted
    }
    private var rim: Color {
        if let hue { return hue.opacity(0.3) }
        return variant == .outline ? TSQTheme.border : .clear
    }
}
