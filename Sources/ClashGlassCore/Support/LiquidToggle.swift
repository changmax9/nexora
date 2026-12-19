import SwiftUI

/// The track stays fixed. Its lens stretches toward the destination and settles
/// back to a circle, even when a second click reverses an in-flight spring.
struct SwitchLensGeometry: Equatable {
    let width: CGFloat
    let height: CGFloat
    let offset: CGFloat

    init(track: CGSize, progress: CGFloat, pressure: CGFloat) {
        let inset: CGFloat = 3
        let t = min(1, max(0, progress))
        let p = min(1, max(0, pressure))
        let travel = 4 * t * (1 - t)
        let diameter = track.height - 2 * inset
        width = diameter * (1 + 0.26 * travel + 0.18 * p)
        height = diameter * (1 - 0.06 * travel + 0.03 * p)
        offset = inset + (track.width - 2 * inset - width) * t
    }
}

struct LiquidToggle: View {
    let title: String
    let isOn: Bool
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(title) }
            .buttonStyle(LiquidSwitchStyle(isOn: isOn, compact: compact))
            .accessibilityRepresentation {
                Toggle(title, isOn: Binding(get: { isOn }, set: { if $0 != isOn { action() } }))
                    .toggleStyle(.switch)
            }
    }
}

private struct LiquidSwitchStyle: ButtonStyle {
    let isOn: Bool
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        SwitchTrack(isOn: isOn, pressed: configuration.isPressed,
                    track: compact ? CGSize(width: 46, height: 27) : CGSize(width: 52, height: 30))
    }
}

private struct SwitchTrack: View {
    let isOn: Bool
    let pressed: Bool
    let track: CGSize
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.clashGlassReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

    var body: some View {
        let hover = enabled && hovering
        let accent = Color.accentColor
        ZStack(alignment: .leading) {
            Color.clear
                .modifier(LiquidControlSurface(radius: track.height / 2, tint: isOn ? accent.opacity(0.83) : nil,
                                               highlighted: hover, pressed: pressed))
                .overlay {
                    Capsule().fill(isOn ? accent.opacity(0.36) : Color.primary.opacity(0.055))
                        .allowsHitTesting(false)
                }
            if differentiate {
                Image(systemName: isOn ? "checkmark" : "minus")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: track.width - track.height)
                    .frame(width: track.width, alignment: isOn ? .leading : .trailing)
            }
            SwitchLens(progress: isOn ? 1 : 0, pressure: reduceMotion ? 0 : (pressed ? 1 : (hover ? 0.28 : 0)),
                       track: track, solid: solid)
        }
        .frame(width: track.width, height: track.height)
        .scaleEffect(!reduceMotion && hover && !pressed ? 1.035 : 1)
        .animation(reduceMotion ? nil : .smooth(duration: 0.27), value: isOn)
        .animation(reduceMotion ? nil : .spring(duration: 0.23, bounce: 0.16), value: pressed)
        .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.10), value: hover)
        .opacity(enabled ? 1 : 0.68)
        .frame(width: track.width, height: LiquidControlInteractionPolicy.minimumHitTarget)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct SwitchLens: View, Animatable {
    var progress: CGFloat
    var pressure: CGFloat
    let track: CGSize
    let solid: Bool

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(progress, pressure) }
        set {
            progress = newValue.first
            pressure = newValue.second
        }
    }

    var body: some View {
        let lens = SwitchLensGeometry(track: track, progress: progress, pressure: pressure)
        let shape = Capsule(style: .continuous)
        shape
            .fill(.white.opacity(solid ? 1 : 0.92))
            .overlay {
                shape.strokeBorder(.white.opacity(solid ? 0.97 : 0.38), lineWidth: 0.8)
                shape.strokeBorder(.black.opacity(solid ? 0.32 : 0.16), lineWidth: solid ? 0.8 : 0.45)
            }
            .frame(width: lens.width, height: lens.height)
            .shadow(color: .black.opacity(0.13), radius: 2.2 - pressure, y: 1.2)
            .offset(x: lens.offset)
    }
}
