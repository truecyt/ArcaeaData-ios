import ArcaeaCore
import SwiftUI
import UIKit

@MainActor
struct MainTabView: View {
    private enum Tab: CaseIterable, Hashable {
        case library, scores

        var title: LocalizedStringKey {
            switch self {
            case .library: return "曲库"
            case .scores: return "查分"
            }
        }

        var icon: String {
            switch self {
            case .library: return "music.note.list"
            case .scores: return "chart.bar"
            }
        }
    }

    @State private var selection: Tab = .library

    private var usesCustomBottomBar: Bool {
        if #available(iOS 18.0, *) {
            return UIDevice.current.userInterfaceIdiom == .pad
        }
        return false
    }

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack {
                LibraryView()
            }
            .toolbar(usesCustomBottomBar ? .hidden : .automatic, for: .tabBar)
            .toolbarBackground(Ink.color(Ink.surface), for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .tabItem { Label(Tab.library.title, systemImage: Tab.library.icon) }
            .tag(Tab.library)

            NavigationStack {
                LocalBestView()
            }
            .toolbar(usesCustomBottomBar ? .hidden : .automatic, for: .tabBar)
            .toolbarBackground(Ink.color(Ink.surface), for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            .tabItem { Label(Tab.scores.title, systemImage: Tab.scores.icon) }
            .tag(Tab.scores)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if usesCustomBottomBar {
                bottomBar
            }
        }
    }

    // Keep a single TabView and the actual size classes when an iPad window resizes.
    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider()
                .overlay(Ink.color(Ink.line))
            HStack(spacing: 0) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    Button {
                        selection = tab
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: tab.icon)
                                .font(.body.weight(.semibold))
                                .accessibilityHidden(true)
                            Text(tab.title)
                                .font(.caption.weight(selection == tab ? .semibold : .regular))
                        }
                        .foregroundStyle(Ink.color(selection == tab ? Ink.primary : Ink.muted))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == tab ? .isSelected : [])
                }
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .background(Ink.color(Ink.surface))
    }
}
