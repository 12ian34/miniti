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
    var maySettle: (Meeting) -> Bool = { _ in true }
    var willReidentify: (UUID) -> Bool = { _ in true }
    var didDefer: (UUID, UUID) -> Void = { _, _ in }
    private var inboundAccount: String?
    private var inboundIndex: [UUID: [MeetingAccountCopy]]?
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
        inboundIndex = nil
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

    private func finish(_ copy: MeetingAccountCopy, as state: String) {
        copy.state = state; copy.finishedAt = Date(); copy.sentDocument = nil
    }

    private func fail(_ copy: MeetingAccountCopy, reason: String) throws {
        try save { self.finish(copy, as: "unavailable"); copy.notice = reason }
    }

    private func meeting(_ id: UUID) throws -> Meeting? {
        try context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })).first
    }

    /// Called after mint, before attach. Selection itself is supplied by the review, never inferred here.
    func prepare(ids: Set<UUID>, source: String, grant: MeetingExportGrant,
                 folders: [UUID: MeetingFolder] = [:], targetHash: String? = nil) throws {
        guard !blocked, !ids.isEmpty, grant.expiresAt > Date() else { throw CloudSyncError.unavailable }
        try validateSelection(ids: ids, source: source)
        let rows = try ids.compactMap { try meeting($0) }
        try save {
            for row in rows {
                let copy = MeetingAccountCopy(sourceID: row.id, sourceAccount: source, grantID: grant.id, expiresAt: grant.expiresAt)
                copy.transferTargetHash = targetHash
                if let id = row.folderID, let folder = folders[id], let data = try? JSONEncoder().encode(folder) {
                    copy.folderJSON = String(data: data, encoding: .utf8)
                }
                row.cloudAccountID = source
                row.cloudOwnershipInitialized = true
                self.context.insert(copy)
            }
        }
    }

    func validateSelection(ids: Set<UUID>, source: String, allowingGrant: String? = nil) throws {
        let existing = try records()
        for id in ids {
            guard let row = try meeting(id), row.endTime != nil, !row.syncExcluded, maySettle(row), row.cloudOriginRaw != "downloaded",
                  row.cloudAccountID == nil || row.cloudAccountID == source,
                  !existing.contains(where: { $0.sourceID == id && $0.state == "pending" && $0.grantID != allowingGrant }) else {
                throw CloudSyncError.server(code: "copy_selection_changed", status: 0)
            }
        }
    }

    /// A new explicit Continue replaces earlier unbound consent. Cancel on the sheet never calls this.
    func withdrawUnbound(except retainedGrant: String? = nil) throws {
        let rows = try records().filter {
            $0.destinationAccount == nil && $0.state == "pending" && $0.grantID != retainedGrant
        }
        guard !rows.isEmpty else { return }
        let now = Date()
        try save {
            for row in rows {
                if row.sentDocument != nil {
                    // The server may have committed despite a lost reply. Stop sending while
                    // retaining the incoming-ID fence used by expired unconfirmed copies.
                    row.expiresAt = min(row.expiresAt, now)
                    self.finish(row, as: "expired")
                } else { self.finish(row, as: "cancelled") }
            }
        }
    }

    func cancelUnbound(grant: String) throws {
        let rows = try records().filter { $0.grantID == grant && $0.destinationAccount == nil && $0.state == "pending" }
        try save { for row in rows { self.finish(row, as: "cancelled") } }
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
        let cutoff = now.addingTimeInterval(-30 * 86400)
        let old = try context.fetch(FetchDescriptor<MeetingAccountCopy>(predicate: #Predicate {
            $0.finishedAt != nil && $0.finishedAt! < cutoff && $0.state != "expired"
        }))
        if !old.isEmpty { try save { for copy in old { self.context.delete(copy) } } }
        let pending = try context.fetch(FetchDescriptor<MeetingAccountCopy>(predicate: #Predicate { $0.state == "pending" }, sortBy: [SortDescriptor(\.expiresAt)]))
        let expired = pending.filter { $0.expiresAt <= now }
        if !expired.isEmpty { try save { for copy in expired { copy.state = "expired"; copy.finishedAt = now; copy.sentDocument = nil } } }
        var attempted = 0
        var unavailableGrants: Set<String> = []
        for copy in pending where copy.state == "pending" && (copy.destinationAccount == account || (copy.destinationAccount == nil && copy.sourceAccount != account)) {
            if attempted >= 25 { break }
            if unavailableGrants.contains(copy.grantID) { continue }
            guard !Task.isCancelled, isCurrent() else { throw CloudSyncError.superseded }
            guard let local = try meeting(copy.sourceID), local.cloudAccountID == copy.sourceAccount else {
                // An in-flight or lost-response copy must still reconcile a later cloud result.
                if copy.sentDocument == nil { try save { self.finish(copy, as: "cancelled") } }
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
                guard copy.state == "pending" else { continue }
                // Ordinary sync can recover an already-created copy from its change feed.
                // Keep the mapping and exact request; the next poll retries consent, not a new item.
                if error is CancellationError { throw error }
                if case CloudSyncError.server(let code, _) = error, code == "copy_unreadable" {
                    try fail(copy, reason: code)
                    continue
                }
                if case CloudSyncError.server(let code, _) = error,
                   ["grant_unavailable", "grant_bound_elsewhere"].contains(code) {
                    unavailableGrants.insert(copy.grantID)
                    continue
                }
                return
            }
            guard !Task.isCancelled, isCurrent(), copy.modelContext != nil, (copy.destinationAccount == nil || copy.destinationAccount == account) else { throw CloudSyncError.superseded }
            guard copy.state == "pending" else { continue } // consent may have been withdrawn during transport
            switch result {
            case .copied(let state):
                if copy.destinationAccount == nil { try bind(grant: copy.grantID, destination: account) }
                try settle(copy, state: state, account: account, preserveFolder: preserveFolder)
            case .alreadyPresent:
                try save { self.finish(copy, as: "already_present") }
            case .destinationIDTaken:
                try save { copy.destinationID = UUID(); copy.sentDocument = nil; copy.sentFingerprint = nil }
            case .noLongerAvailable:
                try save { self.finish(copy, as: "unavailable") }
            case .tooLarge:
                try save { self.finish(copy, as: "too_large") }
            }
        }
    }

    /// Before an ordinary pull inserts a proposed destination ID, settle it into its source row.
    /// Throws on a local commit failure so that the engine must retain its cursor.
    func reconcile(_ state: CloudMeetingState, account: String,
                   preserveFolder: (MeetingAccountCopy, Meeting) -> Bool = { _, _ in true }) throws -> Bool {
        if inboundIndex == nil || inboundAccount != account {
            let rows = try context.fetch(FetchDescriptor<MeetingAccountCopy>(predicate: #Predicate {
                $0.state == "pending" || $0.state == "expired"
            }))
            inboundIndex = Dictionary(grouping: rows.filter { $0.destinationAccount == nil || $0.destinationAccount == account }, by: \.destinationID)
            inboundAccount = account
        }
        guard let rows = inboundIndex?[state.id], let copy = rows.first else { return false }
        guard !blocked else { throw CloudSyncError.unavailable }
        if rows.count != 1 {
            try save { for row in rows { self.finish(row, as: "unavailable"); row.notice = "copy_mapping_collision" } }
            return true
        }
        if copy.destinationAccount == nil {
            if copy.expiresAt > Date() { didDefer(state.id, copy.sourceID) }
            return true
        }
        if state.deleted { try save { self.finish(copy, as: "unavailable") }; return true }
        try settle(copy, state: state, account: account, preserveFolder: preserveFolder)
        return true
    }

    private func settle(_ copy: MeetingAccountCopy, state: CloudMeetingState, account: String,
                        preserveFolder: (MeetingAccountCopy, Meeting) -> Bool) throws {
        guard !blocked, copy.destinationAccount == account, state.id != copy.sourceID, state.revision > 0,
              !state.deleted, let doc = state.document, let decoded = MeetingSyncDocument.decode(doc), decoded.id == state.id else {
            try fail(copy, reason: "copy_unreadable")
            return
        }
        let source = try meeting(copy.sourceID)
        let destination = try meeting(state.id)
        guard destination == nil || source === destination else {
            // Never overwrite another local object or silently drop an original's edits.
            try fail(copy, reason: "copy_local_collision")
            return
        }
        if let source {
            guard source.cloudAccountID == copy.sourceAccount else { try fail(copy, reason: "copy_source_changed"); return }
            guard maySettle(source), willReidentify(source.id) else {
                didDefer(copy.destinationID, source.id)
                return
            }
            let folderPreserved = preserveFolder(copy, source)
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
                // Changed local content must use the normal conflict/merge path against B,
                // with the sent document as its baseline, not silently overwrite the replay.
                source.cloudRevision = unchanged ? state.revision : 0
                source.cloudRestoreRequested = false
                source.syncStateRaw = nil
                source.folderEditContentFingerprint = nil
                if !unchanged, let sent = copy.sentDocument,
                   let original = try? JSONSerialization.jsonObject(with: sent) as? [String: Any] {
                    MeetingSyncDocument.recordSyncBaseline(source, document: original)
                } else { MeetingSyncDocument.recordSyncBaseline(source, remote: decoded, in: self.context) }
                source.syncFingerprint = unchanged ? MeetingSyncDocument.fingerprint(of: source) : nil
                source.localFingerprint = unchanged ? MeetingSyncDocument.fingerprint(of: source) : copy.sentFingerprint
                if source.syncExcluded {
                    self.context.insert(MeetingTombstone(id: state.id, cloudRevision: state.revision, cloudAccountID: account))
                    source.cloudRevision = 0; source.syncFingerprint = nil; source.syncedAt = nil
                }
                copy.destinationID = state.id
                self.finish(copy, as: "copied")
                if !folderPreserved { copy.notice = "folder_unavailable" }
            }
        } else {
            // The person deleted the source during/after dispatch. Preserve deletion on B too.
            try save {
                self.context.insert(MeetingTombstone(id: state.id, cloudRevision: state.revision, cloudAccountID: account))
                copy.destinationID = state.id; self.finish(copy, as: "cancelled")
            }
        }
    }
}


extension Notification.Name {
    static let minitiMeetingReidentified = Notification.Name("minitiMeetingReidentified")
}
