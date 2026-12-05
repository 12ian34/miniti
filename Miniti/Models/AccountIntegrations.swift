import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum AccountIntegrationProvider: String, CaseIterable, Codable, Sendable {
    case google, attio, twenty
    var title: String { switch self { case .google: "Google Calendar"; case .attio: "Attio"; case .twenty: "Twenty" } }
}

struct AccountConnection: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let revision: Int
}

struct AccountConnectionList: Decodable, Equatable, Sendable {
    let accountOwned: Bool
    let connections: [AccountConnection]
    let selectedID: String?
    let routingRevision: Int?
    /// The wire can also contain routing markers such as "none" or "legacy".
    var selectedConnectionID: String? { connections.first { $0.id == selectedID }?.id }
    enum CodingKeys: String, CodingKey {
        case accountOwned = "account_owned", connections, selectedID = "selected_connection_id", routingRevision = "routing_revision"
    }
}

struct AccountConnectionState {
    var list: AccountConnectionList?
    var loading = false
    var error: String?
    var notice: String?
    var selectionUncertain = false
}

/// Remember identity for prep-note retention and offline staging, never dispatch authority.
struct IntegrationSelectionSnapshot: Codable {
    let accountID: String
    let selectedID: String?
    let routingRevision: Int?

    static func load(_ provider: AccountIntegrationProvider) -> Self? {
        guard let bytes = UserDefaults.standard.data(forKey: "integrations.selection." + provider.rawValue) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: bytes)
    }
    func save(_ provider: AccountIntegrationProvider) {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "integrations.selection." + provider.rawValue)
    }
}

/// The durable destination of a queued CRM operation. Opaque IDs retain server spelling.
struct IntegrationDestination: Codable, Equatable, Sendable {
    let accountID: String
    let connectionID: String
}

struct IntegrationRequestScope: Sendable {
    let provider: AccountIntegrationProvider
    let accountID: String
    let credentialGeneration: Int
    let connectionID: String?
    let isCurrent: @MainActor @Sendable () -> Bool
    @TaskLocal static var current: IntegrationRequestScope?
}

extension MinitiAPIService {
    struct AccountDisconnectResponse: Decodable { let disconnected: Bool; let message: String? }

    func accountConnections(_ provider: AccountIntegrationProvider) async throws -> AccountConnectionList {
        let request = makeRequest(path: "/integrations/\(provider.rawValue)", deviceId: DeviceIdentifier.getOrCreateDeviceId())
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try JSONDecoder().decode(AccountConnectionList.self, from: data)
    }

    func selectAccountConnection(_ provider: AccountIntegrationProvider, id: String?) async throws -> AccountConnectionList {
        let request = makeRequest(path: "/integrations/\(provider.rawValue)", method: "POST", deviceId: DeviceIdentifier.getOrCreateDeviceId(),
                                  body: ["action": "select", "connection_id": id as Any? ?? NSNull()])
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try JSONDecoder().decode(AccountConnectionList.self, from: data)
    }

    func disconnectAccountConnection(_ provider: AccountIntegrationProvider, id: String) async throws -> String {
        let request = makeRequest(path: "/integrations/\(provider.rawValue)", method: "POST", deviceId: DeviceIdentifier.getOrCreateDeviceId(),
                                  body: ["action": "disconnect", "connection_id": id])
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let result = try JSONDecoder().decode(AccountDisconnectResponse.self, from: data)
        guard result.disconnected else { throw ServiceError.invalidResponse }
        return result.message ?? "Disconnected from this account."
    }
}

extension AppState {
    var accountConnectionsEnabled: Bool {
        meetingOwnership.state?.policyLatched == true || accountDataPolicy.revision != nil
            || UserDefaults.standard.bool(forKey: "integrations.accountOwnershipObserved")
    }

    func integrationEpoch(_ provider: AccountIntegrationProvider) -> UUID {
        if let value = integrationEpochs[provider] { return value }
        let value = UUID(); integrationEpochs[provider] = value; return value
    }

    func invalidateIntegration(_ provider: AccountIntegrationProvider, clearPreparation: Bool = false) {
        integrationEpochs[provider] = UUID()
        if provider == .google {
            clearAccountCalendarCache(clearPreparation: clearPreparation)
            hasResolvedCalendarConnection = false // Invalidated evidence is unknown until the next answer.
        }
    }

    func reconcileIntegrationIdentity() {
        if accountConnectionsEnabled { UserDefaults.standard.set(true, forKey: "integrations.accountOwnershipObserved") }
        let owner = clientAuthManager.status.accountID
        if owner == nil, case .unreadable = clientAuthManager.credentialState { return }
        let generation = clientAuthManager.credentialGeneration
        guard integrationAccountID != owner || (integrationCredentialGeneration != nil && integrationCredentialGeneration != generation) else {
            integrationCredentialGeneration = generation
            return
        }
        let changedAccount = integrationAccountID != nil && integrationAccountID != owner
        integrationAccountID = owner; integrationCredentialGeneration = generation
        UserDefaults.standard.set(owner, forKey: "integrations.cacheAccountID")
        for provider in AccountIntegrationProvider.allCases {
            if accountConnectionsEnabled { invalidateIntegration(provider, clearPreparation: changedAccount) }
            else { integrationEpochs[provider] = UUID() }
            if changedAccount { UserDefaults.standard.removeObject(forKey: "integrations.selection." + provider.rawValue) }
        }
        accountConnectionStates = [:]
        if accountConnectionsEnabled {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("crm.") && key.contains(".lastSelection.") {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    func integrationScope(_ provider: AccountIntegrationProvider, destination: IntegrationDestination? = nil) throws -> IntegrationRequestScope {
        reconcileIntegrationIdentity()
        guard let account = clientAuthManager.status.accountID else { throw MinitiAPIService.ServiceError.notEnrolled }
        let generation = clientAuthManager.credentialGeneration, epoch = integrationEpoch(provider)
        let requiresAccount = accountConnectionsEnabled || destination != nil
        let state = accountConnectionStates[provider]
        let selected = state?.list?.selectedConnectionID
        if requiresAccount {
            guard let list = state?.list, list.accountOwned else {
                throw MinitiAPIService.ServiceError.apiError(code: "connection_state_unavailable", message: "Connection information is not available yet. Try again shortly.", status: 503)
            }
            guard let selected, destination == nil || destination == IntegrationDestination(accountID: account, connectionID: selected) else {
                throw MinitiAPIService.ServiceError.apiError(code: "connection_required", message: "Choose a \(provider.title) connection before sending.", status: 409)
            }
        } else if let destination, destination.accountID != account {
            throw MinitiAPIService.ServiceError.notEnrolled
        }
        return IntegrationRequestScope(provider: provider, accountID: account, credentialGeneration: generation,
            connectionID: requiresAccount ? selected : nil, isCurrent: { [weak self] in
                guard let self else { return false }
                return self.clientAuthManager.status.accountID == account && self.clientAuthManager.credentialGeneration == generation
                    && self.integrationEpochs[provider] == epoch
            })
    }

    func integrationDestination(_ provider: AccountIntegrationProvider) -> IntegrationDestination? {
        guard let account = clientAuthManager.status.accountID else { return nil }
        let state = accountConnectionStates[provider]
        if let list = state?.list {
            guard list.accountOwned, let id = list.selectedConnectionID else { return nil }
            return .init(accountID: account, connectionID: id)
        }
        guard state?.selectionUncertain != true,
              let saved = IntegrationSelectionSnapshot.load(provider), saved.accountID == account,
              let id = saved.selectedID else { return nil }
        return .init(accountID: account, connectionID: id)
    }

    @discardableResult
    func refreshAccountConnections(_ provider: AccountIntegrationProvider, requireAccountOwned: Bool = false,
                                   refreshCalendar: Bool = true, refreshCalendarIfChanged: Bool = false) async -> Bool {
        guard accountConnectionsEnabled || requireAccountOwned, let service = minitiAPIService else { return false }
        reconcileIntegrationIdentity()
        let account = clientAuthManager.status.accountID, generation = clientAuthManager.credentialGeneration, epoch = integrationEpoch(provider)
        accountConnectionStates[provider, default: .init()].loading = true
        do {
            let list = try await service.accountConnections(provider)
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return false }
            let priorEpoch = integrationEpoch(provider)
            guard applyAccountConnections(list, provider: provider) else { return false }
            if provider == .google, googleCalendarEnabled,
               refreshCalendar || (refreshCalendarIfChanged && integrationEpoch(provider) != priorEpoch) {
                await refreshGoogleCalendarStatus(checkConnections: false)
            }
            return true
        } catch {
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return false }
            accountConnectionStates[provider, default: .init()].loading = false
            accountConnectionStates[provider, default: .init()].error = "Could not check \(provider.title). Try again."
            if provider == .google { scheduleCalendarStatusRetry() }
            return false
        }
    }

    @discardableResult
    func applyAccountConnections(_ list: AccountConnectionList, provider: AccountIntegrationProvider) -> Bool {
        guard list.accountOwned, let account = clientAuthManager.status.accountID else {
            accountConnectionStates[provider] = .init(error: "Account connections could not be confirmed. Try again.")
            return false
        }
        UserDefaults.standard.set(true, forKey: "integrations.accountOwnershipObserved")
        let prior = accountConnectionStates[provider]?.list
        if prior == nil { integrationEpochs[provider] = UUID() }
        if let old = prior?.routingRevision, let new = list.routingRevision, new < old {
            accountConnectionStates[provider]?.loading = false
            return false
        }
        let saved = IntegrationSelectionSnapshot.load(provider)
        let baseline = prior.map { IntegrationSelectionSnapshot(accountID: account, selectedID: $0.selectedConnectionID, routingRevision: $0.routingRevision) }
            ?? (saved?.accountID == account ? saved : nil)
        if let baseline, baseline.selectedID != list.selectedConnectionID || baseline.routingRevision != list.routingRevision {
            invalidateIntegration(provider, clearPreparation: baseline.selectedID != list.selectedConnectionID)
        }
        IntegrationSelectionSnapshot(accountID: account, selectedID: list.selectedConnectionID, routingRevision: list.routingRevision).save(provider)
        accountConnectionStates[provider] = .init(list: list)
        // Only retry waiting completion work; ordinary list polls must not scan History.
        if integrationCompletionWaiting {
            integrationCompletionWaiting = false
            reconcileAutomaticCompletions()
        }
        return true
    }

    func changeAccountConnection(_ provider: AccountIntegrationProvider, id: String?, disconnect: Bool = false) async {
        guard accountConnectionsEnabled, accountConnectionStates[provider]?.loading != true, let service = minitiAPIService else { return }
        reconcileIntegrationIdentity()
        let account = clientAuthManager.status.accountID, generation = clientAuthManager.credentialGeneration
        invalidateIntegration(provider)
        let epoch = integrationEpoch(provider)
        accountConnectionStates[provider]?.list = nil
        accountConnectionStates[provider, default: .init()].loading = true
        accountConnectionStates[provider, default: .init()].selectionUncertain = true
        accountConnectionStates[provider, default: .init()].error = nil
        var notice: String?
        do {
            let list: AccountConnectionList
            if disconnect, let id {
                notice = try await service.disconnectAccountConnection(provider, id: id)
                list = try await service.accountConnections(provider)
            } else { list = try await service.selectAccountConnection(provider, id: id) }
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return }
            guard applyAccountConnections(list, provider: provider) else { return }
            accountConnectionStates[provider]?.notice = notice
            if provider == .google, googleCalendarEnabled { await refreshGoogleCalendarStatus(checkConnections: false) }
        } catch {
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return }
            accountConnectionStates[provider, default: .init()].loading = false
            accountConnectionStates[provider, default: .init()].notice = notice
            accountConnectionStates[provider, default: .init()].error = notice == nil
                ? "Could not confirm the change to \(provider.title). Refresh its connections and try again."
                : "Disconnected. Could not refresh the remaining connections. Try Refresh."
            if provider == .google { scheduleCalendarStatusRetry() }
        }
    }
    func connectAccountIntegration(_ provider: AccountIntegrationProvider) async {
        guard let service = minitiAPIService else { return }
        let owner = clientAuthManager.status.accountID, generation = clientAuthManager.credentialGeneration, epoch = integrationEpoch(provider)
        do {
            let urlString: String
            let callback: String
            let device = DeviceIdentifier.getOrCreateDeviceId()
            switch provider {
            case .google:
                let response = try await service.googleConnectStart(deviceId: device); urlString = response.authURL; callback = response.callbackScheme
            case .attio:
                let response = try await service.attioConnectStart(deviceId: device); urlString = response.authURL; callback = response.callbackScheme
            case .twenty:
                let response = try await service.twentyConnectStart(deviceId: device); urlString = response.authURL; callback = response.callbackScheme
            }
            guard owner == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration,
                  integrationEpochs[provider] == epoch, callback.lowercased() == "miniti-\(provider.rawValue)", let url = URL(string: urlString) else { return }
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #elseif os(iOS)
            await UIApplication.shared.open(url)
            #endif
        } catch {
            guard owner == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration else { return }
            accountConnectionStates[provider, default: .init()].error = "Could not start \(provider.title) sign-in. Try again."
        }
    }

}
