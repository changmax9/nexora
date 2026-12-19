import SwiftUI

/// Nearby controls share the native sampling pass while keeping separate hit regions.
struct LiquidControlGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 0) { content }
        } else {
            content
        }
    }
}

/// The tint belongs underneath the clear lens. The symbol, text and focus ring
/// stay sharp regardless of the window's blur setting.
struct LiquidControlSurface: ViewModifier {
    nonisolated static let shadowRadius = 1.7
    var radius: CGFloat
    var tint: Color? = nil
    var highlighted = false
    var pressed = false

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityShowBorders) private var showBorders
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let hover = highlighted && !pressed
        material(content, in: shape)
            .overlay {
                if pressed {
                    shape.fill(.primary.opacity(0.055)).allowsHitTesting(false)
                }
                rim(in: shape, hover: hover)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hover)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private func rim(in shape: RoundedRectangle, hover: Bool) -> some View {
        if showBorders || contrast == .increased {
            shape.strokeBorder(Color.primary.opacity(0.76), lineWidth: 1.5)
        } else if #available(macOS 26, *), scheme == .dark && !solid {
            // Clear glass already draws a bright specular rim in dark mode.
            // Attenuate just that first point, leaving the lens and label intact.
            shape.strokeBorder(Color(white: 0.20).opacity(hover ? 0.28 : 0.48), lineWidth: 1)
        } else {
            let ink = scheme == .dark ? Color.white : Color(red: 0.14, green: 0.09, blue: 0.22)
            shape.strokeBorder(ink.opacity(hover ? 0.17 : 0.075), lineWidth: 0.65)
            if !solid {
                shape.inset(by: 0.55).strokeBorder(
                    LinearGradient(colors: [.white, .clear, .white.opacity(0.42)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.65
                )
                .opacity(hover ? 0.46 : 0.32)
            }
        }
    }

    @ViewBuilder
    private func material(_ content: Content, in shape: RoundedRectangle) -> some View {
        let base = tint ?? .white.opacity(scheme == .dark ? 0.092 : 0.22)
        let fill = base.opacity(0.37)
        if solid {
            content.background {
                shape.fill(Color(nsColor: .controlBackgroundColor))
                    .overlay { shape.fill((tint ?? .clear).opacity(0.72)) }
            }
        } else if #available(macOS 26, *) {
            // Attach glass to the label inside a GlassEffectContainer so the
            // container never composites a separate glass layer over its icon.
            // Avoid an extra offscreen compositingGroup/destinationOut blur pass per
            // control; a lightweight outer stroke preserves edge separation at 120Hz.
            content.background(fill, in: shape).glassEffect(.clear, in: shape)
                .background {
                    shape.stroke(
                        Color.black.opacity(pressed ? 0.02 : (highlighted ? 0.10 : 0.06)),
                        lineWidth: 0.75
                    )
                    .offset(y: pressed ? 0.4 : 0.75)
                    .allowsHitTesting(false)
                }
        } else {
            content.background {
                shape.fill(.ultraThinMaterial).overlay { shape.fill(fill) }
                    .shadow(color: .black.opacity(pressed ? 0 : 0.05), radius: Self.shadowRadius, y: 1)
            }
        }
    }
}

/// A shallow track for native sliders and the moving segment lens.
struct LiquidControlWell: View {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityShowBorders) private var showBorders

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let strong = showBorders || contrast == .increased
        shape.fill(solid ? Color(nsColor: .controlBackgroundColor) : .primary.opacity(scheme == .dark ? 0.052 : 0.035))
            .overlay { shape.strokeBorder(.primary.opacity(strong ? 0.76 : 0.075), lineWidth: strong ? 1.5 : 0.65) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Host the lens behind the editor. Changing focus must not replace the NSTextView
/// that owns the selection, caret and marked text.
struct LiquidFieldSurface: ViewModifier {
    var radius: CGFloat
    var focused: Bool
    @State private var hovered = false
    @Environment(\.clashGlassReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content
            .background {
                Color.clear.modifier(LiquidControlSurface(radius: radius, highlighted: enabled && hovered))
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(focused ? 0.8 : 0), lineWidth: 1.5)
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: focused)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onHover { hovered = $0 }
    }
}

/// Reserve the lens for the selection. Other rows get a flat highlight so
/// scanning a list never inserts and removes native glass on every hover.
struct LiquidRowStyle: ButtonStyle {
    var radius: CGFloat = 10
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(LiquidRowFeedback(radius: radius, selected: selected, pressed: configuration.isPressed))
    }
}

private struct LiquidRowFeedback: ViewModifier {
    let radius: CGFloat
    let selected: Bool
    let pressed: Bool
    @State private var hovered = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let active = enabled && hovered
        content
            .background {
                Group {
                    if selected {
                        Color.clear.modifier(LiquidControlSurface(
                            radius: radius, tint: Color.accentColor.opacity(0.33),
                            highlighted: active, pressed: pressed
                        ))
                    } else {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Color.accentColor.opacity(pressed ? 0.14 : (active ? 0.075 : 0)))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: active)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: pressed)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

private struct SelectionBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    func liquidSelectionAnchor(_ selected: Bool) -> some View {
        anchorPreference(key: SelectionBounds.self, value: .bounds) { selected ? $0 : nil }
    }
}

/// Keep a single lens behind the entire row. A press can retarget it while it
/// is moving, without cross-fading two pieces of glass over neighboring labels.
struct LiquidSelectionTrack<Indicator: View>: ViewModifier {
    @ViewBuilder let indicator: Indicator
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(SelectionBounds.self) { anchor in
            GeometryReader { proxy in
                if let anchor {
                    let rect = proxy[anchor]
                    indicator
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.27), value: rect)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

/// The segment track or sidebar owns the single moving lens. Individual
/// choices only change their foreground, including while the button is down.
struct LiquidChoiceStyle: ButtonStyle {
    let selected: Bool
    let hovering: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let palette = GlassPalette(colorScheme: scheme)
        configuration.label
            .foregroundStyle(selected || hovering ? palette.primaryText : palette.secondaryText)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}
