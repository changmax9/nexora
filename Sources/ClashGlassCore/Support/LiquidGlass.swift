import SwiftUI

enum GlassCardMotion {
    static func scale(isHovering: Bool, reduceMotion: Bool) -> Double {
        guard !reduceMotion else {
            return 1
        }
        return isHovering ? 1.004 : 1
    }

    static func verticalOffset(isHovering: Bool, reduceMotion: Bool) -> Double {
        guard !reduceMotion else {
            return 0
        }
        return isHovering ? -1 : 0
    }

    static func shadowOpacity(isHovering: Bool, reduceMotion: Bool) -> Double {
        guard isHovering else {
            return 0
        }
        return reduceMotion ? 0.08 : 0.12
    }
}

enum GlassCardVisualMetrics {
    static let usesStableGlassMaterial = true
    static let clipsContentToRoundedShape = true
    static let shadowRadius: CGFloat = 12
    static let shadowVerticalOffset: CGFloat = 4
    static let overflowAllowance = shadowRadius + abs(shadowVerticalOffset)
    static let minimumPageInset = overflowAllowance + 12
}

struct GlassPalette {
    let colorScheme: ColorScheme
    let accent: Color

    init(colorScheme: ColorScheme, accent: Color = .accentColor) {
        self.colorScheme = colorScheme
        self.accent = accent
    }

    var background: Color {
        colorScheme == .dark ? .black : .white
    }

    var cardFill: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.055)
            : Color.black.opacity(0.035)
    }

    var cardStroke: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.16)
            : Color.black.opacity(0.14)
    }

    var primaryText: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.96)
            : Color.black.opacity(0.94)
    }

    var secondaryText: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.70)
            : Color.black.opacity(0.68)
    }

    var tertiaryText: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.46)
            : Color.black.opacity(0.48)
    }

    var rose: Color {
        accent
    }

    var brown: Color {
        accent
    }

    var selectionTrack: Color {
        rose.opacity(colorScheme == .dark ? 0.08 : 0.07)
    }

    var selectionFill: Color {
        rose.opacity(colorScheme == .dark ? 0.26 : 0.18)
    }

    var selectionHover: Color {
        rose.opacity(colorScheme == .dark ? 0.12 : 0.10)
    }

    var selectionStroke: Color {
        rose.opacity(colorScheme == .dark ? 0.46 : 0.40)
    }

    var green: Color {
        colorScheme == .dark
            ? Color(red: 0.39, green: 0.91, blue: 0.65)
            : Color(red: 0.08, green: 0.46, blue: 0.29)
    }

    func latencyColor(for latency: Int?) -> Color {
        switch ProxyLatencyTier(latencyMilliseconds: latency) {
        case .fast:
            green
        case .moderate:
            .orange
        case .slow:
            .red
        case nil:
            tertiaryText
        }
    }

    var shadow: Color {
        colorScheme == .dark
            ? Color.clear
            : Color.black.opacity(0.14)
    }
}

struct GlassCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.clashGlassReduceMotion) private var reduceMotion
    @State private var isHovering = false
    let radius: CGFloat
    let padding: CGFloat
    let selectionTint: Color?
    let interactive: Bool
    @ViewBuilder let content: Content

    init(
        radius: CGFloat = 26,
        padding: CGFloat = 28,
        selectionTint: Color? = nil,
        interactive: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.radius = radius
        self.padding = padding
        self.selectionTint = selectionTint
        self.interactive = interactive
        self.content = content()
    }

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        let activeHover = interactive && isHovering
        let card = content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(TileGlassSurface(radius: radius, interactive: interactive))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                if let selectionTint {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    selectionTint.opacity(0.95),
                                    selectionTint.opacity(0.42),
                                    selectionTint.opacity(0.85),
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 2
                        )
                        .shadow(color: selectionTint.opacity(0.28), radius: 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            activeHover ? palette.selectionStroke.opacity(0.5) : palette.cardStroke.opacity(0.7),
                            lineWidth: 0.8
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))

        if interactive {
            card
                .scaleEffect(GlassCardMotion.scale(isHovering: activeHover, reduceMotion: reduceMotion))
                .offset(y: GlassCardMotion.verticalOffset(isHovering: activeHover, reduceMotion: reduceMotion))
                .brightness(activeHover ? 0.018 : 0)
                .shadow(
                    color: palette.shadow.opacity(
                        GlassCardMotion.shadowOpacity(isHovering: activeHover, reduceMotion: reduceMotion)
                    ),
                    radius: GlassCardVisualMetrics.shadowRadius,
                    y: GlassCardVisualMetrics.shadowVerticalOffset
                )
                .onHover { isHovering = $0 }
                .animation(
                    reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.74),
                    value: activeHover
                )
        } else {
            card
        }
    }
}
