import SwiftUI

struct MainPopoverView: View {
    @ObservedObject var manager: UsageManager

    @State private var headerHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var gripHeight: CGFloat = 0
    @State private var handledUpdatesFocus = 0

    init(manager: UsageManager = .shared) {
        self._manager = ObservedObject(wrappedValue: manager)
    }

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(manager: manager, selectedTab: $manager.selectedTab)
                .readHeight { headerHeight = $0; reportFit() }

            Divider()
                .opacity(0.35)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    tabContent
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .readHeight { contentHeight = $0; reportFit() }
                }
                .frame(maxHeight: .infinity)
                // "Check for Updates…" and the header note lead to the Updates
                // card, which sits low in Settings. The menu asks while the
                // popover is still closed, so a request is also taken up when
                // this view appears or the popover opens, not only on change.
                .onAppear { showUpdatesIfAsked(proxy) }
                .onChange(of: manager.updatesFocusRequest) { _ in showUpdatesIfAsked(proxy) }
                .onChange(of: manager.isPopoverPresented) { _ in showUpdatesIfAsked(proxy) }
            }

            ResizeGrip(manager: manager)
                .readHeight { gripHeight = $0; reportFit() }
        }
        .frame(width: manager.textSize.popoverWidth, height: manager.effectivePopoverHeight)
        .background(PopoverWindowAnchor(manager: manager, contentHeight: manager.effectivePopoverHeight))
        .environment(\.textScale, manager.textSize.scale)
        // When the window is still taller than the content (it does not shrink on its
        // own), SwiftUI centers the content and the popover looks detached from the
        // menu bar. Pin it to the top; `PopoverWindowAnchor` then trims the window.
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch manager.selectedTab {
        case .overview:
            OverviewView(manager: manager)
        case .claude:
            ClaudeDetailView(manager: manager)
        case .codex:
            CodexDetailView(manager: manager)
        case .models:
            ModelBreakdownView(manager: manager)
        case .settings:
            SettingsView(manager: manager)
        }
    }

    private func showUpdatesIfAsked(_ proxy: ScrollViewProxy) {
        guard manager.updatesFocusRequest != handledUpdatesFocus else { return }
        handledUpdatesFocus = manager.updatesFocusRequest
        // Wait for the Settings tab to be laid out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            proxy.scrollTo(SettingsView.updatesAnchor, anchor: .top)
        }
    }

    /// Content height depends only on the popover width, never on its height,
    /// so feeding it back into the frame cannot oscillate.
    private func reportFit() {
        guard headerHeight > 0, contentHeight > 0 else { return }
        let dividerHeight: CGFloat = 1
        manager.reportFitHeight(headerHeight + dividerHeight + contentHeight + gripHeight)
    }
}
