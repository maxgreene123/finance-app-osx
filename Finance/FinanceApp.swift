import FinanceCore
import SwiftUI

@main
struct FinanceApp: App {
    @State private var store = Store()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if store.hasData || store.isConnected {
                    RootView()
                } else {
                    WelcomeView()
                }
            }
            .environment(store)
            .alert(item: $store.notice) { n in
                Alert(title: Text(n.title), message: Text(n.message))
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { Task { await store.syncIfStale() } }
            }
        }
    }
}

enum AppTab: Hashable {
    case overview, activity, accounts, search
}

struct RootView: View {
    @Environment(Store.self) private var store
    @State private var tab: AppTab = {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-tab"), i + 1 < args.count {
            return ["activity": .activity, "accounts": .accounts, "search": .search][args[i + 1]] ?? .overview
        }
        #endif
        return .overview
    }()

    var body: some View {
        TabView(selection: $tab) {
            Tab("Overview", systemImage: "chart.pie.fill", value: .overview) {
                OverviewView(tab: $tab)
            }
            Tab("Activity", systemImage: "list.bullet.rectangle.portrait.fill", value: .activity) {
                ActivityView()
            }
            .badge(store.pendingCount)
            Tab("Accounts", systemImage: "building.columns.fill", value: .accounts) {
                AccountsView()
            }
            Tab(value: .search, role: .search) {
                SearchView()
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            SyncAccessory()
        }
    }
}

/// Net worth and sync status above the tab bar. Tap to sync.
struct SyncAccessory: View {
    @Environment(Store.self) private var store
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        Button {
            Task { await store.sync() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: store.isSyncing ? "arrow.triangle.2.circlepath" : statusSymbol)
                    .symbolEffect(.rotate, isActive: store.isSyncing)
                    .foregroundStyle(statusColor)
                    .font(.body.weight(.semibold))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(formatMoney(store.netWorth))
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if placement != .inline {
                        Text("Net worth").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if placement != .inline {
                    status.font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!store.isConnected)
        .animation(.snappy, value: store.netWorth)
    }

    private var statusSymbol: String {
        if !store.itemsNeedingAttention.isEmpty { return "exclamationmark.triangle.fill" }
        return store.isConnected ? "checkmark.circle.fill" : "sparkles"
    }

    private var statusColor: Color {
        if store.isSyncing { return .accentColor }
        if !store.itemsNeedingAttention.isEmpty { return .orange }
        return store.isConnected ? .green : .purple
    }

    @ViewBuilder private var status: some View {
        if store.isSyncing {
            Text("Syncing…")
        } else if !store.isConnected {
            Text("Demo data")
        } else if let last = store.lastSync {
            Text("Updated \(last, format: .relative(presentation: .named))")
        } else {
            Text("Tap to sync")
        }
    }
}
