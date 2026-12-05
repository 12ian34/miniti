import Foundation
import SwiftData

/// Local, store-scoped ownership state. Row fences and this checkpoint save together.
@Model
final class MeetingOwnershipState {
    var key: String = "meeting-ownership-v1"
    var policyLatched: Bool = false
    var observedAccountID: String?
    /// Retained across credential clearing; never inferred from a sync revision.
    var eligibilityAccountID: String?
    var initializedAccountsJSON: String = "[]"
    // Retain only the row boundary observed before activation, never accountless later rows.
    var signedOutBoundaryAccount: String?
    var signedOutBoundaryIDsJSON: String?
    var signedOutTombstoneIDsJSON: String?

    init() {}

    var initializedAccounts: Set<String> {
        get { Set((try? JSONDecoder().decode([String].self, from: Data(initializedAccountsJSON.utf8))) ?? []) }
        set { initializedAccountsJSON = String(data: (try? JSONEncoder().encode(newValue.sorted())) ?? Data("[]".utf8), encoding: .utf8) ?? "[]" }
    }
}

struct DataOwnershipCapability: Decodable, Equatable, Sendable {
    let revision: Int
    let ready: Bool
}

struct MeetingOwnershipRequestIdentity: Equatable {
    let account: String
    let credential: Int
}

/// Owns the identity invariant independently of whether an account-review sheet appeared.
@MainActor
final class MeetingOwnershipController {
    private(set) var state: MeetingOwnershipState?
    private(set) var blocked = false
    private(set) var generation = 0
    private weak var context: ModelContext?
    private var commit: ((@escaping () -> Void) -> Bool)?

    var active: Bool { blocked || state?.policyLatched == true }

    func configure(context: ModelContext, commit: @escaping (@escaping () -> Void) -> Bool) {
        if self.context === context, state != nil { self.commit = commit; return }
        self.context = context; self.commit = commit; state = nil
        generation += 1
        do {
            let rows = try context.fetch(FetchDescriptor<MeetingOwnershipState>())
            guard rows.count <= 1 else { blocked = true; return }
            if let existing = rows.first { state = existing; blocked = false }
            else {
                let created = MeetingOwnershipState()
                state = created
                blocked = !commit { context.insert(created) }
            }
        } catch { blocked = true }
    }

    /// Call at first observation, even while provenance initialization is pending.
    /// A nil observation stamps the old row boundary before accountless recordings accrue.
    @discardableResult
    func observe(account: String?, latch: Bool = false) -> Bool {
        guard let context, let state, let commit else { return false }
        let changed = state.observedAccountID != account
        if !changed, !blocked, !latch || state.policyLatched { return true }
        if changed || (latch && !state.policyLatched) { generation += 1 }
        do {
            let prior = state.observedAccountID
            let captureBoundary = changed && prior != nil && account == nil && !state.policyLatched && !latch
            let restoreBoundary = latch && !state.policyLatched && prior == nil && state.signedOutBoundaryAccount != nil
            let needsRows = captureBoundary || restoreBoundary || (changed && (state.policyLatched || latch) && prior != nil)
            let rows = needsRows ? try context.fetch(FetchDescriptor<Meeting>()) : []
            let tombstones = needsRows ? try context.fetch(FetchDescriptor<MeetingTombstone>()) : []
            func ids(_ json: String?) throws -> Set<UUID> {
                guard !restoreBoundary || json != nil else { throw CloudSyncError.unavailable }
                return Set(try JSONDecoder().decode([UUID].self, from: Data((json ?? "[]").utf8)))
            }
            let boundaryRows = try ids(state.signedOutBoundaryIDsJSON)
            let boundaryTombstones = try ids(state.signedOutTombstoneIDsJSON)
            blocked = !commit {
                if captureBoundary {
                    state.signedOutBoundaryAccount = prior
                    state.signedOutBoundaryIDsJSON = String(data: (try? JSONEncoder().encode(rows.filter { $0.cloudAccountID == nil }.map(\.id))) ?? Data("[]".utf8), encoding: .utf8)
                    state.signedOutTombstoneIDsJSON = String(data: (try? JSONEncoder().encode(tombstones.filter { $0.cloudAccountID == nil }.map(\.id))) ?? Data("[]".utf8), encoding: .utf8)
                }
                let owner = restoreBoundary ? state.signedOutBoundaryAccount : prior
                if (changed && (state.policyLatched || latch) && prior != nil) || restoreBoundary, let owner {
                    for row in rows where row.cloudAccountID == nil && (!restoreBoundary || boundaryRows.contains(row.id)) {
                        row.cloudAccountID = owner
                        row.cloudOwnershipInitialized = true
                    }
                    for tombstone in tombstones where tombstone.cloudAccountID == nil && (!restoreBoundary || boundaryTombstones.contains(tombstone.id)) {
                        tombstone.cloudAccountID = owner
                    }
                }
                if restoreBoundary || (changed && account != nil) {
                    state.signedOutBoundaryAccount = nil
                    state.signedOutBoundaryIDsJSON = nil
                    state.signedOutTombstoneIDsJSON = nil
                }
                state.policyLatched = state.policyLatched || latch
                state.observedAccountID = account
                if let account { state.eligibilityAccountID = account }
            }
            return !blocked
        } catch { blocked = true; return false }
    }

    /// Save the source row boundary before clearing credentials or committing a transfer.
    /// A failed network request may keep the same account; these stamps remain valid there.
    func checkpointDeparture() -> Bool {
        guard let context, let state, let commit else { return false }
        guard let account = state.observedAccountID else { return !blocked }
        do {
            let rows = try context.fetch(FetchDescriptor<Meeting>()).filter { $0.cloudAccountID == nil }
            let tombstones = try context.fetch(FetchDescriptor<MeetingTombstone>()).filter { $0.cloudAccountID == nil }
            let rowIDs = String(data: try JSONEncoder().encode(rows.map(\.id)), encoding: .utf8)
            let tombstoneIDs = String(data: try JSONEncoder().encode(tombstones.map(\.id)), encoding: .utf8)
            blocked = !commit {
                if state.policyLatched {
                    for row in rows { row.cloudAccountID = account; row.cloudOwnershipInitialized = true }
                    for tombstone in tombstones { tombstone.cloudAccountID = account }
                }
                state.signedOutBoundaryAccount = account
                state.signedOutBoundaryIDsJSON = rowIDs
                state.signedOutTombstoneIDsJSON = tombstoneIDs
            }
            return !blocked
        } catch { blocked = true; return false }
    }

    func ready(for account: String?) -> Bool {
        guard !blocked, let state else { return false }
        if !state.policyLatched { return true }
        guard let account, state.observedAccountID == account, state.eligibilityAccountID == account else { return false }
        return state.initializedAccounts.contains(account)
    }

    func allows(_ meeting: Meeting, account: String?) -> Bool {
        guard ready(for: account) else { return false }
        return !active || meeting.cloudAccountID == nil || meeting.cloudAccountID == account
    }

    func allows(_ tombstone: MeetingTombstone, account: String?) -> Bool {
        guard ready(for: account) else { return false }
        return !active || tombstone.cloudAccountID == account
    }

    /// Manifest reads are permitted with the account's Cloud switch off. Definitive
    /// authenticated no-cloud responses initialize unknown/local rows; transient failures do not.
    func initialize(account: String, stillAuthorized: () -> Bool = { true }, manifest: () async throws -> CloudManifest) async -> Bool {
        guard let state, state.policyLatched, !blocked, state.observedAccountID == account else { return false }
        if ready(for: account) { return true }
        let ticket = generation
        let ids: Set<UUID>
        do { ids = Set(try await manifest().entries.map(\.id)) }
        catch CloudSyncError.proRequired { ids = [] }
        catch CloudSyncError.notAvailableYet { ids = [] }
        catch CloudSyncError.requiresManaged { ids = [] } // caller already established the account
        catch { return false }
        guard !Task.isCancelled, stillAuthorized(), ticket == generation, state.observedAccountID == account, let context, let commit else { return false }
        do {
            let rows = try context.fetch(FetchDescriptor<Meeting>())
            let tombstones = try context.fetch(FetchDescriptor<MeetingTombstone>())
            blocked = !commit {
                for row in rows where !row.cloudOwnershipInitialized && row.endTime != nil {
                    if row.cloudAccountID == nil, ids.contains(row.id) { row.cloudAccountID = account }
                    row.cloudOwnershipInitialized = true
                }
                for tombstone in tombstones where tombstone.cloudAccountID == nil { tombstone.cloudAccountID = account }
                var initialized = state.initializedAccounts
                initialized.insert(account); state.initializedAccounts = initialized
            }
            return !blocked
        } catch { blocked = true; return false }
    }
}

/// Durable consent/item mapping, independent of the source row's lifetime.
@Model
final class MeetingAccountCopy {
    var id: UUID = UUID()
    var sourceID: UUID
    var destinationID: UUID
    var sourceAccount: String
    var destinationAccount: String?
    var grantID: String
    var transferTargetHash: String?
    var expiresAt: Date
    var state: String = "pending"
    var sentFingerprint: String?
    var sentDocument: Data?
    var folderJSON: String?
    var notice: String?
    var finishedAt: Date?

    init(sourceID: UUID, sourceAccount: String, grantID: String, expiresAt: Date) {
        self.sourceID = sourceID
        self.destinationID = UUID()
        self.sourceAccount = sourceAccount
        self.grantID = grantID
        self.expiresAt = expiresAt
    }
}

struct AccountDataPolicy: Decodable, Equatable, Sendable {
    var revision: Int?
    var meeting: DataOwnershipCapability?
    var integration: DataOwnershipCapability?
    var ready: Bool { revision == 1 && meeting == .init(revision: 1, ready: true) && integration == .init(revision: 1, ready: true) }
    enum CodingKeys: String, CodingKey {
        case revision = "data_ownership_policy", meeting = "meeting_ownership", integration = "integration_ownership"
    }
}

/// Created by explicit review; passed only to the reviewed account mutation, never token repair.
struct AccountChangeAcknowledgement: Equatable, Sendable {
    var grantID: String? = nil
    func adding(to body: [String: Any]) -> [String: Any] {
        var body = body
        body["account_change_policy"] = 1
        if let grantID { body["grant_id"] = grantID }
        return body
    }
}

struct AccountMeetingReview: Identifiable {
    struct Row: Identifiable {
        let id: UUID
        let title: String
        let recordedHere: Bool
    }
    let id = UUID()
    let account: String?
    let credential: Int
    let rows: [Row]
    let retainedCount: Int
    let canCopy: Bool
    var connectionCounts: [String: Int] = [:]
}

struct AccountMeetingChoice {
    let review: AccountMeetingReview
    let selectedIDs: Set<UUID>
}
