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
    enum CodingKeys: String, CodingKey {
        case accountOwned = "account_owned", connections, selectedID = "selected_connection_id", routingRevision = "routing_revision"
    }
}

struct AccountConnectionState {
    var list: AccountConnectionList?
    var loading = false
    var error: String?
    var notice: String?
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
    var accountConnectionsEnabled: Bool { cloudOwnershipActive || accountDataPolicy.revision != nil }

    func integrationEpoch(_ provider: AccountIntegrationProvider) -> UUID {
        if let value = integrationEpochs[provider] { return value }
        let value = UUID(); integrationEpochs[provider] = value; return value
    }

    func invalidateIntegration(_ provider: AccountIntegrationProvider) {
        integrationEpochs[provider] = UUID()
        if provider == .google {
            clearAccountCalendarCache()
        }
    }

    func reconcileIntegrationIdentity() {
        let owner = clientAuthManager.status.accountID
        let generation = clientAuthManager.credentialGeneration
        guard integrationAccountID != owner || (integrationCredentialGeneration != nil && integrationCredentialGeneration != generation) else {
            integrationCredentialGeneration = generation
            return
        }
        integrationAccountID = owner; integrationCredentialGeneration = generation
        UserDefaults.standard.set(owner, forKey: "integrations.cacheAccountID")
        for provider in AccountIntegrationProvider.allCases {
            if accountConnectionsEnabled { invalidateIntegration(provider) }
            else { integrationEpochs[provider] = UUID() }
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
        let selected = accountConnectionStates[provider]?.list?.selectedID
        if accountConnectionsEnabled {
            guard let selected, destination == nil || destination == IntegrationDestination(accountID: account, connectionID: selected) else {
                throw MinitiAPIService.ServiceError.apiError(code: "connection_required", message: "Choose a \(provider.title) connection before sending.", status: 409)
            }
        } else if let destination, destination.accountID != account {
            throw MinitiAPIService.ServiceError.notEnrolled
        }
        return IntegrationRequestScope(provider: provider, accountID: account, credentialGeneration: generation,
            connectionID: accountConnectionsEnabled ? selected : nil, isCurrent: { [weak self] in
                guard let self else { return false }
                return self.clientAuthManager.status.accountID == account && self.clientAuthManager.credentialGeneration == generation
                    && self.integrationEpochs[provider] == epoch
            })
    }

    func integrationDestination(_ provider: AccountIntegrationProvider) -> IntegrationDestination? {
        guard let account = clientAuthManager.status.accountID,
              let id = accountConnectionStates[provider]?.list?.selectedID else { return nil }
        return IntegrationDestination(accountID: account, connectionID: id)
    }

    func refreshAccountConnections(_ provider: AccountIntegrationProvider) async {
        guard accountConnectionsEnabled, let service = minitiAPIService else { return }
        reconcileIntegrationIdentity()
        let account = clientAuthManager.status.accountID, generation = clientAuthManager.credentialGeneration, epoch = integrationEpoch(provider)
        accountConnectionStates[provider, default: .init()].loading = true
        do {
            let list = try await service.accountConnections(provider)
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return }
            applyAccountConnections(list, provider: provider)
        } catch {
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return }
            accountConnectionStates[provider, default: .init()].loading = false
            accountConnectionStates[provider, default: .init()].error = "Could not check \(provider.title). Try again."
        }
    }

    func applyAccountConnections(_ list: AccountConnectionList, provider: AccountIntegrationProvider) {
        let prior = accountConnectionStates[provider]?.list
        if let old = prior?.routingRevision, let new = list.routingRevision, new < old { return }
        if prior?.selectedID != list.selectedID || prior?.routingRevision != list.routingRevision { invalidateIntegration(provider) }
        accountConnectionStates[provider] = .init(list: list)
    }

    func changeAccountConnection(_ provider: AccountIntegrationProvider, id: String?, disconnect: Bool = false) async {
        guard accountConnectionsEnabled, accountConnectionStates[provider]?.loading != true, let service = minitiAPIService else { return }
        reconcileIntegrationIdentity()
        let account = clientAuthManager.status.accountID, generation = clientAuthManager.credentialGeneration
        invalidateIntegration(provider)
        let epoch = integrationEpoch(provider)
        accountConnectionStates[provider]?.list = nil
        accountConnectionStates[provider, default: .init()].loading = true
        accountConnectionStates[provider, default: .init()].error = nil
        do {
            var notice: String?
            let list: AccountConnectionList
            if disconnect, let id {
                notice = try await service.disconnectAccountConnection(provider, id: id)
                list = try await service.accountConnections(provider)
            } else { list = try await service.selectAccountConnection(provider, id: id) }
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return }
            applyAccountConnections(list, provider: provider)
            accountConnectionStates[provider]?.notice = notice
            if provider == .google, list.selectedID != nil, googleCalendarEnabled { await refreshGoogleCalendarStatus() }
        } catch {
            guard account == clientAuthManager.status.accountID, generation == clientAuthManager.credentialGeneration, integrationEpochs[provider] == epoch else { return }
            accountConnectionStates[provider, default: .init()].loading = false
            accountConnectionStates[provider, default: .init()].error = "Could not change \(provider.title). Refresh its connections and try again."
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
