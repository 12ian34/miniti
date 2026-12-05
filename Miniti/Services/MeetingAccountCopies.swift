import Foundation
import SwiftData

/// Runs only after the account review has minted consent and confirmed its destination.
/// The pending mapping survives the source meeting, lost responses and app restarts.
@MainActor
final class MeetingAccountCopies {
    let context: ModelContext
    private let commit: (@escaping () -> Void) -> Bool
    private(set) var blocked = false
    var didChange: () -> Void = {}
    var didReidentify: (UUID, UUID) -> Void = { _, _ in }
    private var pendingNavigation: [(UUID, UUID)] = []

    private func publish() {
        let remaps = pendingNavigation
        pendingNavigation = []
        for (old, new) in remaps { didReidentify(old, new) }
        didChange()
    }

    init(context: ModelContext, commit: @escaping (@escaping () -> Void) -> Bool) {
        self.context = context
        self.commit = commit
    }

    private func save(_ mutation: @escaping () -> Void) throws {
        blocked = !commit(mutation)
        guard !blocked else { throw CloudSyncError.server(code: "copy_local_save_failed", status: 0) }
        publish()
    }

    func retryCommit() {
        guard blocked else { return }
        blocked = !commit({})
        if !blocked { publish() }
    }

    func records() throws -> [MeetingAccountCopy] { try context.fetch(FetchDescriptor<MeetingAccountCopy>()) }

    private func meeting(_ id: UUID) throws -> Meeting? {
        try context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })).first
    }

    /// Called after mint, before attach. Selection itself is supplied by the review, never inferred here.
    func prepare(ids: Set<UUID>, source: String, grant: MeetingExportGrant,
                 folders: [UUID: MeetingFolder] = [:]) throws {
        guard !blocked, !ids.isEmpty, grant.expiresAt > Date() else { throw CloudSyncError.unavailable }
        let existing = try records()
        let rows = try ids.map { id -> Meeting in
            guard let row = try meeting(id), row.endTime != nil, row.cloudOriginRaw != "downloaded",
                  row.cloudAccountID == nil || row.cloudAccountID == source,
                  !existing.contains(where: { $0.sourceID == id && $0.state == "pending" }) else {
                throw CloudSyncError.server(code: "copy_selection_changed", status: 0)
            }
            return row
        }
        try save {
            for row in rows {
                let copy = MeetingAccountCopy(sourceID: row.id, sourceAccount: source, grantID: grant.id, expiresAt: grant.expiresAt)
                if let id = row.folderID, let folder = folders[id], let data = try? JSONEncoder().encode(folder) {
                    copy.folderJSON = String(data: data, encoding: .utf8)
                }
                row.cloudAccountID = source
                row.cloudOwnershipInitialized = true
                self.context.insert(copy)
            }
        }
    }

    /// Only call after proving the account reached by this same transfer/grant.
    func bind(grant: String, destination: String) throws {
        let copies = try records().filter { $0.grantID == grant && $0.state == "pending" }
        guard !blocked, copies.allSatisfy({ $0.destinationAccount == nil || $0.destinationAccount == destination }),
              copies.allSatisfy({ $0.sourceAccount != destination }) else { throw CloudSyncError.superseded }
        try save { for copy in copies { copy.destinationAccount = destination } }
    }

    /// One bounded pass; unavailable/Cloud-off/free accounts retain consent until expiry.
    func process(account: String, credential: Int, transport: MeetingCopyTransport,
                 now: Date = Date(), isCurrent: () -> Bool, maySend: (Meeting) -> Bool,
                 preserveFolder: (MeetingAccountCopy, Meeting) -> Bool = { _, _ in true }) async throws {
        guard !blocked else { throw CloudSyncError.unavailable }
        let pending = try records().filter { $0.state == "pending" }.sorted { $0.expiresAt < $1.expiresAt }
        let expired = pending.filter { $0.expiresAt <= now }
        if !expired.isEmpty { try save { for copy in expired { copy.state = "expired"; copy.sentDocument = nil } } }
        var attempted = 0
        var unavailableGrants: Set<String> = []
        for copy in pending where copy.state == "pending" && copy.destinationAccount == account {
            if attempted >= 25 { break }
            if unavailableGrants.contains(copy.grantID) { continue }
            guard !Task.isCancelled, isCurrent() else { throw CloudSyncError.superseded }
            guard let local = try meeting(copy.sourceID), local.cloudAccountID == copy.sourceAccount else {
                // An in-flight or lost-response copy must still reconcile a later cloud result.
                if copy.sentDocument == nil { try save { copy.state = "cancelled" } }
                continue
            }
            guard !local.syncExcluded, maySend(local) else { continue }
            if copy.sentDocument == nil {
                var document = MeetingSyncDocument.encode(local, segments: local.segments)
                document["id"] = copy.destinationID.uuidString.lowercased()
                // Source-account folder IDs never become destination catalog memberships.
                document["folder_id"] = NSNull(); document["folder_manual"] = NSNull()
                let data = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
                let fingerprint = MeetingSyncDocument.fingerprint(of: local)
                try save { copy.sentDocument = data; copy.sentFingerprint = fingerprint }
            }
            guard let document = copy.sentDocument else { continue }
            let result: MeetingCopyResult
            attempted += 1
            do {
                result = try await transport.copyMeeting(destinationID: copy.destinationID, sourceID: copy.sourceID,
                    sourceAccount: copy.sourceAccount, grant: copy.grantID, document: document, account: account, credential: credential)
            } catch {
                guard isCurrent() else { throw CloudSyncError.superseded }
                // Ordinary sync can recover an already-created copy from its change feed.
                // Keep the mapping and exact request; the next poll retries consent, not a new item.
                if error is CancellationError { throw error }
                if case CloudSyncError.server(let code, _) = error,
                   ["grant_unavailable", "grant_bound_elsewhere"].contains(code) {
                    unavailableGrants.insert(copy.grantID)
                    continue
                }
                return
            }
            guard !Task.isCancelled, isCurrent(), copy.modelContext != nil, copy.destinationAccount == account else { throw CloudSyncError.superseded }
            switch result {
            case .copied(let state):
                try settle(copy, state: state, account: account, preserveFolder: preserveFolder)
            case .alreadyPresent:
                try save { copy.state = "already_present"; copy.sentDocument = nil }
            case .destinationIDTaken:
                try save { copy.destinationID = UUID(); copy.sentDocument = nil; copy.sentFingerprint = nil }
            case .noLongerAvailable:
                try save { copy.state = "unavailable"; copy.sentDocument = nil }
            case .tooLarge:
                try save { copy.state = "too_large"; copy.sentDocument = nil }
            }
        }
    }

    /// Before an ordinary pull inserts a proposed destination ID, settle it into its source row.
    /// Throws on a local commit failure so that the engine must retain its cursor.
    func reconcile(_ state: CloudMeetingState, account: String,
                   preserveFolder: (MeetingAccountCopy, Meeting) -> Bool = { _, _ in true }) throws -> Bool {
        let id = state.id
        let rows = try context.fetch(FetchDescriptor<MeetingAccountCopy>(predicate: #Predicate {
            $0.destinationID == id && $0.destinationAccount == account
        }))
        guard let copy = rows.first(where: { ["pending", "expired"].contains($0.state) }) else { return false }
        guard rows.count == 1, !blocked else { throw CloudSyncError.unavailable }
        if state.deleted { try save { copy.state = "unavailable"; copy.sentDocument = nil }; return true }
        try settle(copy, state: state, account: account, preserveFolder: preserveFolder)
        return true
    }

    private func settle(_ copy: MeetingAccountCopy, state: CloudMeetingState, account: String,
                        preserveFolder: (MeetingAccountCopy, Meeting) -> Bool) throws {
        guard !blocked, copy.destinationAccount == account, state.id != copy.sourceID, state.revision > 0,
              !state.deleted, let doc = state.document, let decoded = MeetingSyncDocument.decode(doc), decoded.id == state.id else {
            throw CloudSyncError.server(code: "copy_unreadable", status: 0)
        }
        let source = try meeting(copy.sourceID)
        let destination = try meeting(state.id)
        guard destination == nil || source === destination else {
            // Never overwrite another local object or silently drop an original's edits.
            throw CloudSyncError.server(code: "copy_local_collision", status: 0)
        }
        if let source {
            guard source.cloudAccountID == copy.sourceAccount else { throw CloudSyncError.superseded }
            guard preserveFolder(copy, source) else { throw CloudSyncError.server(code: "copy_folder_save_failed", status: 0) }
            let unchanged = !source.syncExcluded && copy.sentFingerprint == MeetingSyncDocument.fingerprint(of: source)
            pendingNavigation.append((source.id, state.id))
            try save {
                // Keep the existing object, its exclusions and source-owned delivery receipts.
                if source.folderID != nil { source.folderLocalOnly = true }
                if unchanged { MeetingSyncDocument.apply(decoded, to: source, in: self.context, replaceSegments: true) }
                source.id = state.id
                // Retain receipt identity/owner, but a local re-ID must not restage completion delivery.
                if var marker = source.webhookCompletion { marker.phase = .cancelled; source.webhookCompletion = marker }
                source.automaticCompletionSuspended = true
                source.cloudAccountID = account
                source.cloudOwnershipInitialized = true
                source.cloudRevision = state.revision
                source.cloudRestoreRequested = false
                source.syncStateRaw = nil
                source.folderEditContentFingerprint = nil
                MeetingSyncDocument.recordSyncBaseline(source, remote: decoded, in: self.context)
                source.syncFingerprint = unchanged ? MeetingSyncDocument.fingerprint(of: source) : nil
                source.localFingerprint = MeetingSyncDocument.fingerprint(of: source)
                if source.syncExcluded {
                    self.context.insert(MeetingTombstone(id: state.id, cloudRevision: state.revision, cloudAccountID: account))
                    source.cloudRevision = 0; source.syncFingerprint = nil; source.syncedAt = nil
                }
                copy.destinationID = state.id
                copy.state = "copied"
                copy.sentDocument = nil
            }
        } else {
            // The person deleted the source during/after dispatch. Preserve deletion on B too.
            try save {
                self.context.insert(MeetingTombstone(id: state.id, cloudRevision: state.revision, cloudAccountID: account))
                copy.destinationID = state.id; copy.state = "cancelled"; copy.sentDocument = nil
            }
        }
    }
}


extension Notification.Name {
    static let minitiMeetingReidentified = Notification.Name("minitiMeetingReidentified")
}
