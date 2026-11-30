import SwiftUI

/// Tracks whether any ExpandedReaderView is on screen. Two containers host
/// one (the main split view's overlay and the newspaper view); the main
/// window's key monitor needs to know either is up so it can route arrow
/// keys to the reader instead of letting them fall through to hidden lists.
@MainActor
enum ExpandedReaderPresence {
    static var count = 0
    static var isActive: Bool { count > 0 }
}

/// Same idea for the newspaper view's reader popout modal.
@MainActor
enum ReaderPopoutPresence {
    static var count = 0
    static var isActive: Bool { count > 0 }
}

/// Reports the measured width of the floating control cluster so the reader
/// header can inset the headline by the real overlap instead of a hardcoded
/// estimate.
private struct FloatingControlsWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ExpandedReaderView: View {
    @EnvironmentObject private var feedStore: FeedStore
    @EnvironmentObject private var settings: SettingsStore
    @Binding var isExpanded: Bool
    @Binding var showReaderPane: Bool
    @State private var displayModeOverride: ReaderDisplayMode?
    /// Measured width of the floating control cluster, including its
    /// trailing padding; passed to ReaderView for headline insetting.
    @State private var floatingControlsWidth: CGFloat = 0

    private var displayMode: ReaderDisplayMode {
        displayModeOverride ?? settings.defaultReaderMode
    }

    var body: some View {
        GeometryReader { geometry in
            let viewportWidth = geometry.size.width
            // Add margins when viewport exceeds threshold
            // Center the 900pt reading column at any window width. The old
            // >1200 gate left the column pinned to the left edge between
            // ~900 and 1200pt wide.
            let horizontalMargin: CGFloat = max(0, (viewportWidth - 900) / 2)

            ZStack(alignment: .topTrailing) {
                ReaderView(
                    isExpanded: true,
                    expandedMargin: horizontalMargin,
                    floatingControlsWidth: floatingControlsWidth,
                    modeOverride: $displayModeOverride
                )

                // The controls float over the header's top-right corner
                // instead of occupying their own full-width bar, so the
                // headline starts at the top of the pane. The header's
                // material background sits behind them.
                HStack(spacing: 12) {
                    Picker("", selection: Binding(
                        get: { displayMode },
                        set: { displayModeOverride = $0 }
                    )) {
                        ForEach(ReaderDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 104)

                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            isExpanded = false
                        }
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(6)
                            .background(.ultraThinMaterial)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 8)
                    .help("Return to three-pane view")

                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            isExpanded = false
                            showReaderPane = false
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Hide reader")
                }
                .padding(.trailing, 16)
                .padding(.top, 8)
                // Measure the cluster's real footprint (with its trailing
                // padding) so the header's headline inset tracks control
                // sizing instead of a frozen 220pt estimate.
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: FloatingControlsWidthKey.self,
                            value: proxy.size.width
                        )
                    }
                )
            }
            .onPreferenceChange(FloatingControlsWidthKey.self) { width in
                floatingControlsWidth = width
            }
            .onAppear { ExpandedReaderPresence.count += 1 }
            .onDisappear { ExpandedReaderPresence.count -= 1 }
            .onReceive(NotificationCenter.default.publisher(for: .collapseExpandedReader)) { _ in
                withAnimation(.easeInOut(duration: 0.25)) { isExpanded = false }
            }
            .focusable()
            // The focusable wrapper exists only for key handling; without
            // this, macOS paints the accent-colored focus ring around the
            // entire reader (a blue border around the window content).
            .focusEffectDisabled()
            .onKeyPress { key in
                switch key.key {
                case .escape:
                    withAnimation(.easeInOut(duration: 0.25)) { isExpanded = false }
                    return .handled
                // Up/down scroll the article (like everywhere else in the
                // app); left/right move between stories.
                case .upArrow:
                    NotificationCenter.default.post(name: .scrollReader, object: nil, userInfo: ["direction": -1])
                    return .handled
                case .downArrow:
                    NotificationCenter.default.post(name: .scrollReader, object: nil, userInfo: ["direction": 1])
                    return .handled
                case .leftArrow:
                    feedStore.navigateArticle(direction: -1)
                    return .handled
                case .rightArrow:
                    feedStore.navigateArticle(direction: 1)
                    return .handled
                default:
                    break
                }
                let char = key.characters.lowercased()
                switch char {
                case "k":
                    feedStore.navigateArticle(direction: -1)
                    return .handled
                case "j":
                    feedStore.navigateArticle(direction: 1)
                    return .handled
                case "s":
                    feedStore.toggleStarCurrentArticle()
                    return .handled
                case "u":
                    feedStore.toggleReadCurrentArticle()
                    return .handled
                case "o":
                    feedStore.openCurrentArticleInBrowser()
                    return .handled
                default:
                    return .ignored
                }
            }
        }
    }
}
