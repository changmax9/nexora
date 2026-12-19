import AppKit
import SwiftUI

public enum LiquidControlMotion {
    public static func scale(
        isHovering: Bool, isPressed: Bool, reduceMotion: Bool,
        hoverScale: Double = 1.025, pressedScale: Double = 0.975
    ) -> Double {
        guard !reduceMotion else {
            return 1
        }
        if isPressed {
            return pressedScale
        }
        return isHovering ? hoverScale : 1
    }
}

public enum LiquidControlInteractionPolicy {
    public static let usesNativeButtonPressState = true
    public static let usesSupplementalDragGesture = false
    public static let nestsInteractiveGlassInsideButton = false
    public static let usesNativeButtonAction = true
    public static let triggersActionOnPressDown = false
    public static let minimumHitTarget: Double = 40
}

public enum ToolbarControlMetrics {
    public static let visibleSize: Double = 34
    public static let hitTarget = LiquidControlInteractionPolicy.minimumHitTarget
}

public enum ToolbarControlAppearancePolicy {
    public static let runningCoreSymbol = "checkmark"
    public static let stoppedCoreSymbol = "arrow.clockwise"
    public static let runningCoreUsesSolidGreenSurface = false
    public static let runningCoreUsesWhiteSymbol = false
    public static let quickEditUsesPlainIcon = false
    public static let quickEditUsesCompactGlassSurface = true
    public static let quickEditUsesSingleInteractiveSurface = true
    public static let quickEditSymbol = "pencil"
    public static let controlCornerRadius: Double = 11
}

public enum SelectionControlMotion {
    public static let labelScale: Double = 1

    public static func indicatorScale(
        isHovering: Bool,
        isPressed: Bool,
        reduceMotion: Bool
    ) -> Double {
        guard !reduceMotion else {
            return 1
        }
        if isPressed {
            return 0.92
        }
        return isHovering ? 1.08 : 1
    }
}

public enum ModeRowInteractionPolicy {
    public static let usesFullRowHitTarget = true
    public static let animatesIndicatorOnly = true
    public static let usesNativeButtonAction = true
    public static let triggersActionOnPressDown = false
    public static let minimumHitHeight: Double = 40
}

package struct LiquidGlassButtonStyle: ButtonStyle {
    private let radius: CGFloat
    private let tint: Color?
    private let hoverScale: Double
    private let pressedScale: Double

    package init(radius: CGFloat = 12, tint: Color? = nil, hoverScale: Double = 1.025, pressedScale: Double = 0.975) {
        self.radius = radius
        self.tint = tint
        self.hoverScale = hoverScale
        self.pressedScale = pressedScale
    }

    package func makeBody(configuration: Configuration) -> some View {
        LiquidGlassButtonBody(
            label: configuration.label,
            isPressed: configuration.isPressed,
            radius: radius,
            tint: tint,
            hoverScale: hoverScale,
            pressedScale: pressedScale
        )
    }
}

private struct LiquidIconButtonStyle: ButtonStyle {
    let visibleSize: CGFloat
    let hitTarget: CGFloat
    let tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            Color.clear
                .frame(width: hitTarget, height: hitTarget)

            LiquidGlassButtonBody(
                label: configuration.label
                    .frame(width: visibleSize, height: visibleSize),
                isPressed: configuration.isPressed,
                radius: visibleSize == ToolbarControlMetrics.visibleSize
                    ? ToolbarControlAppearancePolicy.controlCornerRadius : visibleSize * 0.34,
                tint: tint,
                hoverScale: 1.025,
                pressedScale: 0.94
            )
            .frame(width: visibleSize, height: visibleSize)
        }
        .contentShape(Rectangle())
    }
}

struct CoreStatusToolbarButton: View {
    let symbol: String
    let isRunning: Bool
    let accessibilityTitle: String
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        LiquidIconButton(
            title: accessibilityTitle, symbol: symbol,
            tint: isRunning ? Color(red: 0.35, green: 0.81, blue: 0.64).opacity(0.30) : nil,
            action: action
        )
        .foregroundStyle(isRunning ? palette.green : palette.secondaryText)
    }
}

struct GlassActionPopoverButton: View {
    struct Entry {
        let title: String?
        let symbol: String?
        let isEnabled: Bool
        let action: (() -> Void)?

        static func item(
            _ title: String,
            symbol: String,
            isEnabled: Bool = true,
            action: @escaping () -> Void
        ) -> Entry {
            Entry(
                title: title,
                symbol: symbol,
                isEnabled: isEnabled,
                action: action
            )
        }

        static var separator: Entry {
            Entry(
                title: nil,
                symbol: nil,
                isEnabled: false,
                action: nil
            )
        }
    }

    let entries: [Entry]
    let accessibilityTitle: String
    let accent: Color
    @State private var isPresented = false
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        LiquidIconButton(
            title: accessibilityTitle, symbol: ToolbarControlAppearancePolicy.quickEditSymbol,
            tint: isPresented ? accent.opacity(0.32) : nil
        ) {
            isPresented.toggle()
        }
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Label(accessibilityTitle, systemImage: "pencil")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                ForEach(entries.indices, id: \.self) { index in
                    let entry = entries[index]
                    if let title = entry.title {
                        GlassActionPopoverRow(title: title, symbol: entry.symbol ?? "", isEnabled: entry.isEnabled) {
                            isPresented = false
                            entry.action?()
                        }
                    } else {
                        Divider().padding(.horizontal, 12).padding(.vertical, 4)
                    }
                }
            }
            .padding(8)
            .frame(width: 248)
            .tint(accent)
            .accentColor(accent)
            .environment(\.clashGlassReduceMotion, reduceMotion)
            .onKeyPress(.escape) { isPresented = false; return .handled }
        }
    }
}

struct GlassActionPopoverRow: View {
    let title: String
    let symbol: String
    let isEnabled: Bool
    var subtitle: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 16)
                    .foregroundStyle(isEnabled ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11, weight: .regular, design: .rounded))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(isEnabled ? .primary : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, subtitle == nil ? 0 : 10)
            .frame(minHeight: 32)
        }
        .buttonStyle(LiquidRowStyle())
        .disabled(!isEnabled)
    }
}

private struct LiquidGlassButtonBody<Label: View>: View {
    let label: Label
    let isPressed: Bool
    let radius: CGFloat
    let tint: Color?
    let hoverScale: Double
    let pressedScale: Double
    @State private var isHovering = false
    @Environment(\.clashGlassReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let hovered = isHovering && enabled
        let scale = LiquidControlMotion.scale(
            isHovering: hovered, isPressed: isPressed, reduceMotion: reduceMotion,
            hoverScale: hoverScale, pressedScale: pressedScale
        )
        // Only the visible surface moves. Press/release still belongs to the native Button.
        ZStack {
            label
                .modifier(LiquidControlSurface(radius: radius, tint: tint, highlighted: hovered, pressed: isPressed))
                .scaleEffect(x: scale, y: isPressed && !reduceMotion ? scale * 0.97 : scale)
                .offset(y: hovered && !isPressed && !reduceMotion ? -1 : 0)
                .brightness(hovered && !isPressed ? 0.025 : 0)
                .opacity(enabled ? 1 : 0.58)
        }
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.18), value: hovered)
        .animation(reduceMotion ? nil : .spring(duration: isPressed ? 0.16 : 0.30, bounce: isPressed ? 0 : 0.23),
                   value: isPressed)
        .onHover { isHovering = $0 }
    }
}

struct LiquidIconButton: View {
    let title: String
    let symbol: String
    var tint: Color? = nil
    var size: CGFloat = CGFloat(ToolbarControlMetrics.visibleSize)
    var inProgress = false
    let action: () -> Void
    @Environment(\.clashGlassReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            ZStack {
                if inProgress {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.43, weight: .bold))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                }
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.12), value: symbol)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: inProgress)
        }
        .buttonStyle(LiquidIconButtonStyle(
            visibleSize: size,
            hitTarget: max(size, CGFloat(LiquidControlInteractionPolicy.minimumHitTarget)),
            tint: tint
        ))
        .help(title)
        .accessibilityLabel(title)
    }
}

struct LiquidActionButton: View {
    let title: String
    let symbol: String
    var tint: Color? = nil
    var compact = false
    var wrapsTitle = false
    let action: () -> Void

    var body: some View {
        let height: CGFloat = compact ? 28 : 34
        Button(action: action) {
            let label = Label(title, systemImage: symbol)
                .font(.system(size: compact ? 11 : 13, weight: .bold, design: .rounded))
                .padding(.horizontal, compact ? 10 : 14)
            if wrapsTitle {
                label
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                    .frame(minHeight: height)
            } else {
                label.frame(height: height)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(LiquidGlassButtonStyle(radius: compact ? 10 : 12, tint: tint))
        .accessibilityLabel(title)
    }
}
