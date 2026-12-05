import SwiftUI

/// Shared account routing controls. Device automation preferences stay with their existing owners.
struct AccountConnectionPicker: View {
    @EnvironmentObject private var appState: AppState
    let provider: AccountIntegrationProvider
    @State private var pendingDisconnect: AccountConnection?
    private var state: AccountConnectionState { appState.accountConnectionStates[provider] ?? .init() }

    var body: some View {
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard) {
            if let list = state.list {
                if list.connections.isEmpty {
                    Text("No \(provider.title) connections on this account.")
                        .foregroundStyle(ColorPalette.Text.secondary)
                } else {
                    ForEach(list.connections) { connection in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(connection.label).foregroundStyle(ColorPalette.Text.primary)
                            ViewThatFits(in: .horizontal) {
                                HStack { connectionActions(connection, selected: list.selectedID == connection.id) }
                                VStack(alignment: .leading) { connectionActions(connection, selected: list.selectedID == connection.id) }
                            }
                            .disabled(state.loading || !appState.accountDataPolicy.ready)
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
            } else if state.loading {
                ProgressView("Checking connections")
            }
            if let error = state.error { Text(error).foregroundStyle(ColorPalette.Status.error) }
            if let notice = state.notice { Text(notice).foregroundStyle(ColorPalette.Text.secondary) }
            ViewThatFits(in: .horizontal) {
                HStack { refreshActions }
                VStack(alignment: .leading) { refreshActions }
            }
            Text("Stopping use affects this device. Disconnecting removes access for every device on this miniti account.")
                .font(.caption).foregroundStyle(ColorPalette.Text.secondary)
        }
        #if os(iOS)
        .buttonStyle(.borderless)
        #endif
        .task { await appState.refreshAccountConnections(provider) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name(provider == .attio ? "minitiAttioOAuthCallback" : provider == .twenty ? "minitiTwentyOAuthCallback" : "minitiGoogleOAuthCallback"))) { _ in
            Task { await appState.refreshAccountConnections(provider) }
        }
        .confirmationDialog("Disconnect \(pendingDisconnect?.label ?? provider.title) from this account?", isPresented: Binding(
            get: { pendingDisconnect != nil }, set: { if !$0 { pendingDisconnect = nil } }
        ), titleVisibility: .visible, presenting: pendingDisconnect) { connection in
            Button("Disconnect from this account", role: .destructive) {
                Task { await appState.changeAccountConnection(provider, id: connection.id, disconnect: true) }
            }
        } message: { _ in
            Text("All devices using this connection will lose access. You can connect it again later.")
        }
    }

    @ViewBuilder private func connectionActions(_ connection: AccountConnection, selected: Bool) -> some View {
        if selected {
            Text("in use on this device").foregroundStyle(ColorPalette.Text.secondary)
            Button { Task { await appState.changeAccountConnection(provider, id: nil) } } label: {
                Text("Stop using").minitiMinimumControlTarget()
            }
                .accessibilityIdentifier("connection.\(provider.rawValue).stop")
        } else {
            Button { Task { await appState.changeAccountConnection(provider, id: connection.id) } } label: {
                Text("Use on this device").minitiMinimumControlTarget()
            }
                .accessibilityIdentifier("connection.\(provider.rawValue).use.\(connection.id)")
        }
        Menu {
            Button("Disconnect from this account", role: .destructive) { pendingDisconnect = connection }
        } label: { Text("Options").minitiMinimumControlTarget() }
    }

    @ViewBuilder private var refreshActions: some View {
        Button { Task { await appState.refreshAccountConnections(provider) } } label: {
            Text("Refresh").minitiMinimumControlTarget()
        }.disabled(state.loading)
        Button { Task { await appState.connectAccountIntegration(provider) } } label: {
            Text("Connect another account").minitiMinimumControlTarget()
        }.disabled(state.loading || !appState.accountDataPolicy.ready)
    }
}
