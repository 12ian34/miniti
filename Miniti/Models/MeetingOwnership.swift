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

    init() {}

    var initializedAccounts: Set<String> {
        get { Set((try? JSONDecoder().decode([String].self, from: Data(initializedAccountsJSON.utf8))) ?? []) }
        set { initializedAccountsJSON = String(data: (try? JSONEncoder().encode(newValue.sorted())) ?? Data("[]".utf8), encoding: .utf8) ?? "[]" }
    }
}

struct DataOwnershipCapability: Decodable, Equatable {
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
            let rows = changed && (state.policyLatched || latch) && prior != nil
                ? try context.fetch(FetchDescriptor<Meeting>()) : []
            let tombstones = changed && (state.policyLatched || latch) && prior != nil
                ? try context.fetch(FetchDescriptor<MeetingTombstone>()) : []
            blocked = !commit {
                if changed, state.policyLatched || latch, let prior {
                    for row in rows where row.cloudAccountID == nil {
                        row.cloudAccountID = prior
                        row.cloudOwnershipInitialized = true
                    }
                    for tombstone in tombstones where tombstone.cloudAccountID == nil { tombstone.cloudAccountID = prior }
                }
                state.policyLatched = state.policyLatched || latch
                state.observedAccountID = account
                if let account { state.eligibilityAccountID = account }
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
