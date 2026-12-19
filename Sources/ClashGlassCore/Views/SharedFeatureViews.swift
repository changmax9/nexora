import SwiftUI

enum PageSurfaceMetrics {
    static let horizontalInset: CGFloat = 28
    static let topInset: CGFloat = 28

    static func contentWidth(availableWidth: CGFloat) -> CGFloat {
        max(0, availableWidth - horizontalInset * 2)
    }
}

enum FeatureToolbarLayoutMetrics {
    static let searchWidth: CGFloat = 280
    static let customLeadingWidth: CGFloat = 560
    static let actionSpacing: CGFloat = 10
    static let minimumGap: CGFloat = 12
    static let compactRowSpacing: CGFloat = 10

    static func actionsWidth(count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * CGFloat(ToolbarControlMetrics.hitTarget)
            + CGFloat(count - 1) * actionSpacing
    }

    static func requiredHorizontalWidth(leadingWidth: CGFloat, actionCount: Int) -> CGFloat {
        leadingWidth + (actionCount > 0 ? minimumGap : 0) + actionsWidth(count: actionCount)
    }
}

/// Keep fading rows inside the animated area below a disclosure's header.
struct ClippedDisclosureContent<Content: View>: View {
    let isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            if isExpanded {
                VStack(spacing: 0, content: content)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: isExpanded ? nil : 0, alignment: .top)
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
    }
}

struct FeaturePage<Content: View>: View {
    var searchText: Binding<String>? = nil
    var toolbarLeading: AnyView? = nil
    let placeholder: String
    let actions: [FeatureAction]
    var toolbarTrailing: AnyView? = nil
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            featureToolbar
            .frame(maxWidth: .infinity)
            .frame(minHeight: CGFloat(ToolbarControlMetrics.hitTarget))
            .padding(.top, 6)
            .padding(.horizontal, PageSurfaceMetrics.horizontalInset)

            GeometryReader { proxy in
                ScrollView(.vertical) {
                    content
                        .frame(
                            width: PageSurfaceMetrics.contentWidth(availableWidth: proxy.size.width),
                            alignment: .topLeading
                        )
                        .padding(.top, PageSurfaceMetrics.topInset)
                        .padding(.horizontal, PageSurfaceMetrics.horizontalInset)
                        .padding(.bottom, 96)
                }
                .scrollContentBackground(.hidden)
                .background(Color.clear)
                .scrollIndicators(.hidden)
                .mask(alignment: .top) {
                    // Keep the fade strictly shorter than topInset (28 pt) so unscrolled content stays crisp.
                    VStack(spacing: 0) {
                        LinearGradient(
                            colors: [.clear, .black],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 18)
                        Color.black
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var featureToolbar: some View {
        if toolbarLeading != nil || searchText != nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    preferredLeadingControl
                    Spacer(minLength: FeatureToolbarLayoutMetrics.minimumGap)
                    actionButtons
                }

                VStack(alignment: .leading, spacing: FeatureToolbarLayoutMetrics.compactRowSpacing) {
                    flexibleLeadingControl
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        actionButtons
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                actionButtons
            }
        }
    }

    @ViewBuilder
    private var preferredLeadingControl: some View {
        if let toolbarLeading {
            toolbarLeading
                .frame(width: FeatureToolbarLayoutMetrics.customLeadingWidth, alignment: .leading)
        } else if let searchText {
            SearchCapsule(text: searchText, placeholder: placeholder)
                .frame(width: FeatureToolbarLayoutMetrics.searchWidth)
        }
    }

    @ViewBuilder
    private var flexibleLeadingControl: some View {
        if let toolbarLeading {
            toolbarLeading
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if let searchText {
            SearchCapsule(text: searchText, placeholder: placeholder)
                .frame(maxWidth: FeatureToolbarLayoutMetrics.searchWidth, alignment: .leading)
        }
    }

    private var actionButtons: some View {
        Group {
            if #available(macOS 26, *) {
                GlassEffectContainer(spacing: FeatureToolbarLayoutMetrics.actionSpacing) {
                    actionButtonRow
                }
            } else {
                actionButtonRow
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var actionButtonRow: some View {
        HStack(spacing: FeatureToolbarLayoutMetrics.actionSpacing) {
            ForEach(actions) { action in
                LiquidIconButton(
                    title: action.title,
                    symbol: action.symbol,
                    size: 32,
                    action: action.action
                )
                .disabled(action.isDisabled)
            }
            if let toolbarTrailing {
                toolbarTrailing
            }
        }
    }
}

struct FeatureAction: Identifiable {
    // Keep button state alive when labels, progress, or runtime data refresh.
    let id: String
    let title: String
    let symbol: String
    var isDisabled = false
    let action: () -> Void
}

struct SearchCapsule: View {
    @Binding var text: String
    let placeholder: String
    var clearLabel: String = AppLanguage.system.text(.clearSearch)
    @FocusState private var focused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.tertiaryText)
            TextField(placeholder, text: $text)
                .focused($focused)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.tertiaryText)
                        .frame(width: 22, height: 22)
                        .contentShape(Circle())
                }
                .buttonStyle(LiquidRowStyle(radius: 11))
                .accessibilityLabel(clearLabel)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .modifier(LiquidFieldSurface(radius: 16, focused: focused))
    }
}

struct PillSegment<Value: Identifiable>: View {
    let values: [Value]
    @Binding var selection: Value.ID
    var compact = false
    let title: (Value) -> String
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered: Value.ID?

    var body: some View {
        let palette = GlassPalette(colorScheme: colorScheme)
        HStack(spacing: 3) {
            ForEach(values) { value in
                let selected = selection == value.id
                Button {
                    selection = value.id
                } label: {
                    Text(title(value))
                        .font(.system(size: compact ? 11 : 12, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .frame(height: compact ? 25 : 27)
                        .padding(.horizontal, compact ? 12 : 11)
                }
                .buttonStyle(LiquidChoiceStyle(selected: selected, hovering: hovered == value.id))
                .liquidSelectionAnchor(selected)
                .onHover { inside in
                    if inside { hovered = value.id }
                    else if hovered == value.id { hovered = nil }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .modifier(LiquidSelectionTrack {
            Color.clear.modifier(LiquidControlSurface(
                radius: 16, tint: palette.rose.opacity(colorScheme == .dark ? 0.42 : 0.31),
                highlighted: hovered == selection
            ))
        })
        .padding(3)
        .background { LiquidControlWell(radius: 17) }
    }
}

struct StatusChip: View {
    let text: String
    let symbol: String?
    var tint: Color? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .bold))
            }
            Text(text)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .foregroundStyle(tint ?? .secondary)
        .background((tint ?? Color.secondary).opacity(0.12), in: Capsule(style: .continuous))
    }
}

struct EmptyGlassState: View {
    let title: String
    let symbol: String

    var body: some View {
        GlassCard(radius: 16, padding: 26, interactive: false) {
            VStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
        }
    }
}
