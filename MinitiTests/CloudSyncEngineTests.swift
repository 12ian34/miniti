import Foundation
import SwiftData
import XCTest
#if IOS_TEST_TARGET
@testable import MinitiMobile
#else
@testable import miniti
#endif

/// A server in memory with the same rules as `/api/sync/*`: revision CAS, tombstones, the
/// trim guard, external-id uniqueness, a change feed with a retained window.
/// Holds named transport calls until released, so a test can act while a request is in flight.
final class CallGate: @unchecked Sendable {
    var holdNames: Set<String> = []
    private(set) var held = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait(_ name: String) async {
        guard holdNames.contains(name) else { return }
        held += 1
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        let waiting = waiters
        waiters = []
        held = 0
        holdNames = []
        waiting.forEach { $0.resume() }
    }
}

final class FakeCloudTransport: CloudSyncTransport, @unchecked Sendable {
    let gate = CallGate()

    struct Row {
        var revision: Int
        var deleted: Bool
        var updatedAt: Date
        var transcriptRevision: Int
        var document: [String: Any]
    }

    var rows: [UUID: Row] = [:]
    var changes: [(seq: Int, id: UUID)] = []
    var seq = 0
    var oldestRetainedSeq = 1
    var calls: [String] = []
    var respectsTaskCancellation = false
    var cancelNext = false
    /// Store documents the way `/api/sync` does (`lib/syncDocument.ts`): null external keys
    /// are dropped, external ids trimmed, the title cut to 500 and an empty language stored
    /// as "en". Off by default so older tests keep their exact documents.
    var appliesServerDocumentRules = false
    /// Rewrites a document before it is stored, to stand in for another client that writes
    /// the same content in a different shape.
    var reshapeStored: ((inout [String: Any]) -> Void)?
    /// JavaScript `slice(0, n)`: UTF-16 units, as the server counts.
    static func slice(_ text: String, _ limit: Int) -> String {
        let units = Array(text.utf16)
        return units.count <= limit ? text : String(decoding: units.prefix(limit), as: UTF16.self)
    }
    var refusesForeignOwner = false
    var failNext: CloudSyncError?
    /// An error the engine has no case for, to reach its last catch.
    var failNextUnknown: Error?
    var failStatus: CloudSyncError?
    var failManifest: CloudSyncError?
    var omitBatchRows = false
    var omittedBatchIDs: Set<UUID> = []
    var tooLargeTitles: Set<String> = []
    /// Rejects a document by its notes, so one device's content is too large while
    /// another device's copy of the same meeting uploads normally.
    var tooLargeNotes: Set<String> = []
    var tier = "pro"
    var accountCloud: (enabled: Bool?, version: Int) = (nil, 0)
    /// Runs after a put is accepted and before the result is returned (simulates the user
    /// acting while an upload is in flight).
    var onPut: ((UUID) -> Void)?

    func setAccountCloud(enabled: Bool) async throws -> Int {
        calls.append("setAccountCloud:\(enabled)")
        try throwIfArmed()
        accountCloud = (enabled, accountCloud.version + 1)
        return accountCloud.version
    }

    private func throwIfArmed() throws {
        if respectsTaskCancellation { try Task.checkCancellation() }
        if cancelNext { cancelNext = false; throw CancellationError() }
        if let error = failNext { failNext = nil; throw error }
        if let error = failNextUnknown { failNextUnknown = nil; throw error }
    }

    private func record(_ id: UUID) -> Int { seq += 1; changes.append((seq, id)); return seq }

    func seed(_ document: [String: Any], updatedAt: Date, transcriptRevision: Int = 0) -> UUID {
        let id = UUID(uuidString: document["id"] as! String)!
        rows[id] = Row(revision: 1, deleted: false, updatedAt: updatedAt, transcriptRevision: transcriptRevision, document: document)
        _ = record(id)
        return id
    }

    /// SM1.5: the proposed backend change. Stored documents are unchanged; served documents
    /// carry explicit nulls for the two external keys the server drops when storing.
    var servesExplicitExternalNulls = false
    private func served(_ document: [String: Any]) -> [String: Any] {
        guard servesExplicitExternalNulls else { return document }
        var filled = document
        for key in ["external_source", "external_id"] where filled[key] == nil { filled[key] = NSNull() }
        return filled
    }
    private func state(_ id: UUID, _ row: Row) -> CloudMeetingState {
        CloudMeetingState(id: id, revision: row.revision, deleted: row.deleted, updatedAt: row.updatedAt, document: row.deleted ? nil : served(row.document))
    }

    func manifest() async throws -> CloudManifest {
        calls.append("manifest"); await gate.wait("manifest"); try throwIfArmed()
        if let failManifest { throw failManifest }
        return CloudManifest(entries: rows.map { CloudManifestEntry(id: $0.key, revision: $0.value.revision, updatedAt: $0.value.updatedAt, deleted: $0.value.deleted) }, latestSeq: seq)
    }

    func changes(since: Int, limit: Int) async throws -> CloudChangesPage {
        calls.append("changes:\(since)"); await gate.wait("changes"); try throwIfArmed()
        if since == 0 || since < oldestRetainedSeq - 1 { throw CloudSyncError.cursorExpired }
        let page = changes.filter { $0.seq > since }.prefix(limit + 1)
        let hasMore = page.count > limit
        let slice = Array(page.prefix(limit))
        var last: [UUID: Int] = [:]
        for c in slice { last[c.id] = c.seq }
        let out = last.compactMap { id, s -> CloudChange? in
            guard let row = rows[id] else { return nil }
            return CloudChange(seq: s, id: id, revision: row.revision, deleted: row.deleted, updatedAt: row.updatedAt, document: row.deleted ? nil : served(row.document))
        }.sorted { $0.seq < $1.seq }
        return CloudChangesPage(changes: out, nextSince: slice.last?.seq ?? since, hasMore: hasMore, latestSeq: seq)
    }

    func fetchMeeting(id: UUID) async throws -> CloudMeetingState? {
        calls.append("get"); try throwIfArmed()
        return rows[id].map { state(id, $0) }
    }

    func fetchMeetings(ids: [UUID]) async throws -> [CloudMeetingState] {
        calls.append("batch:\(ids.count)"); await gate.wait("batch"); try throwIfArmed()
        return omitBatchRows ? [] : ids.filter { !omittedBatchIDs.contains($0) }.compactMap { id in rows[id].map { state(id, $0) } }
    }

    func putMeeting(id: UUID, baseRevision: Int, document data: Data, restoreDeleted: Bool = false) async throws -> CloudPutResult {
        calls.append("put"); await gate.wait("put"); try throwIfArmed()
        if refusesForeignOwner { return .ownedElsewhere }
        var document = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if appliesServerDocumentRules {
            for key in ["external_source", "external_id"] {
                let limit = key == "external_source" ? 64 : 512
                if let value = (document[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                    document[key] = Self.slice(value, limit)
                } else { document.removeValue(forKey: key) }
            }
            if let title = document["title"] as? String { document["title"] = Self.slice(title, 500) }
            let language = (document["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            document["language"] = language.isEmpty ? "en" : Self.slice(language, 16)
        }
        reshapeStored?(&document)
        if tier != "pro" { throw CloudSyncError.proRequired }
        if let title = document["title"] as? String, tooLargeTitles.contains(title) { return .tooLarge }
        if let notes = document["notes"] as? String, tooLargeNotes.contains(notes) { return .tooLarge }
        let updatedAt = MeetingSyncDocument.date(document["updated_at"]) ?? Date()
        let transcriptRevision = (document["transcript_revision"] as? NSNumber)?.intValue ?? 0
        if let source = document["external_source"] as? String, let external = document["external_id"] as? String {
            for (otherID, other) in rows where otherID != id && !other.deleted && (other.document["external_source"] as? String) == source && (other.document["external_id"] as? String) == external {
                return .externalDuplicate(existing: state(otherID, other))
            }
        }
        if let existing = rows[id] {
            if existing.revision != baseRevision || (existing.deleted && !restoreDeleted) || existing.transcriptRevision > transcriptRevision {
                return .conflict(state(id, existing))
            }
            let row = Row(revision: existing.revision + 1, deleted: false, updatedAt: updatedAt, transcriptRevision: transcriptRevision, document: document)
            rows[id] = row
            _ = record(id)
            onPut?(id)
            return .ok(revision: row.revision)
        }
        rows[id] = Row(revision: 1, deleted: false, updatedAt: updatedAt, transcriptRevision: transcriptRevision, document: document)
        _ = record(id)
        onPut?(id)
        return .ok(revision: 1)
    }

    func deleteMeeting(id: UUID, baseRevision: Int) async throws -> CloudDeleteResult {
        calls.append("delete"); await gate.wait("delete"); try throwIfArmed()
        guard var row = rows[id] else { return .ok(revision: 0) }
        if row.deleted { return .ok(revision: row.revision) }
        if row.revision != baseRevision { return .conflict(state(id, row)) }
        row.revision += 1; row.deleted = true; row.updatedAt = Date(); row.document = [:]
        rows[id] = row
        _ = record(id)
        return .ok(revision: row.revision)
    }

    func status() async throws -> CloudStatus {
        calls.append("status"); await gate.wait("status"); try throwIfArmed()
        if let failStatus { throw failStatus }
        let live = rows.values.filter { !$0.deleted }
        return CloudStatus(tier: tier, syncAllowed: tier == "pro", bytes: live.count * 1000, meetingCount: live.count, latestSeq: seq, email: nil, connectedApps: 0, tokens: 0)
    }

    func deleteCloudCopy() async throws {
        calls.append("deleteCloudCopy"); try throwIfArmed()
        rows = [:]; changes = []
    }

    func remoteDelete(_ id: UUID) {
        guard var row = rows[id] else { return }
        row.revision += 1; row.deleted = true; row.updatedAt = Date(); row.document = [:]
        rows[id] = row
        _ = record(id)
    }

    func remoteEdit(_ id: UUID, updatedAt: Date, _ change: (inout [String: Any]) -> Void) {
        guard var row = rows[id] else { return }
        change(&row.document)
        row.document["updated_at"] = MeetingSyncDocument.formatter.string(from: updatedAt)
        row.revision += 1; row.updatedAt = updatedAt
        if let r = (row.document["transcript_revision"] as? NSNumber)?.intValue { row.transcriptRevision = r }
        rows[id] = row
        _ = record(id)
    }
}

@MainActor
final class TestCloudHost: CloudSyncHost {
    let container: ModelContainer
    let context: ModelContext
    var pause: CloudSyncPause?
    var liveMeetingID: UUID?
    var allowSelectedUpload = false
    var cloudUploadProtectedMeetingID: UUID? { allowSelectedUpload ? nil : liveMeetingID }
    var fetchFails = false
    var commitFails = false
    var cloudAccountID: String? = "acct_test"
    var copies: MeetingAccountCopies?
    var copyTransport: MeetingCopyTransport?
    var ownership: MeetingOwnershipController?
    var cloudOwnershipActive: Bool { ownership?.active ?? false }
    var cloudOwnershipReady: Bool { copies?.blocked != true && (ownership?.ready(for: cloudAccountID) ?? true) }
    func cloudReconcileOwnershipIdentity() { copies?.retryCommit(); _ = ownership?.observe(account: cloudAccountID) }
    func cloudProcessAccountCopies() async throws {
        guard let copies, let copyTransport, let account = cloudAccountID else { return }
        try await copies.process(account: account, credential: 1, transport: copyTransport,
            isCurrent: { self.cloudAccountID == account }, maySend: { _ in true })
    }
    func cloudReconcileAccountCopy(_ state: CloudMeetingState) throws -> Bool {
        guard let copies, let account = cloudAccountID else { return false }
        return try copies.reconcile(state, account: account)
    }
    func cloudAllows(_ meeting: Meeting) -> Bool { ownership?.allows(meeting, account: cloudAccountID) ?? true }
    func cloudAllows(_ tombstone: MeetingTombstone) -> Bool { ownership?.allows(tombstone, account: cloudAccountID) ?? true }
    var deleted: Set<UUID> = []
    var inserted: [UUID] = []
    var changedCount = 0
    var changedMeetingIDs: [UUID] = []
    var tierChanges: [Bool] = []
    var fetchedMeetingRows = 0

    init() throws {
        container = try TestSupport.makeInMemoryContainer()
        context = ModelContext(container)
    }

    var cloudModelContext: ModelContext? { context }
    var cloudPauseReason: CloudSyncPause? { pause }
    func isMeetingDeleted(_ id: UUID) -> Bool { deleted.contains(id) }
    func cloudRemoveLocally(_ meeting: Meeting) { deleted.insert(meeting.id); context.delete(meeting) }
    func cloudCommit(_ mutate: @escaping () -> Void) -> Bool { mutate(); if commitFails { return false }; do { try context.save(); return true } catch { return false } }
    func cloudFetchMeetings(_ descriptor: FetchDescriptor<Meeting>) -> [Meeting]? {
        guard !fetchFails, let rows = try? context.fetch(descriptor) else { return nil }
        fetchedMeetingRows += rows.count
        return rows
    }
    func cloudFetchTombstones() -> [MeetingTombstone]? { try? context.fetch(FetchDescriptor<MeetingTombstone>()) }
    func cloudDidInsertMeetings(_ meetings: [Meeting]) { inserted += meetings.map(\.id) }
    func cloudDidChangeMeetings(_ updated: [Meeting]) { changedCount += 1; changedMeetingIDs += updated.map(\.id) }
    func cloudTierChanged(isPro: Bool) { tierChanges.append(isPro) }

    /// What the app does on a user delete: bookkeeping, tombstone when the cloud knows, delete.
    func userDelete(_ meeting: Meeting) {
        deleted.insert(meeting.id)
        if meeting.cloudRevision > 0 { context.insert(MeetingTombstone(id: meeting.id, cloudRevision: meeting.cloudRevision)) }
        context.delete(meeting)
        try? context.save()
    }

    func meeting(_ id: UUID) -> Meeting? {
        (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })))?.first
    }

    func allMeetings() -> [Meeting] { (try? context.fetch(FetchDescriptor<Meeting>())) ?? [] }
}

@MainActor
final class CloudSyncEngineTests: XCTestCase {
    private var host: TestCloudHost!
    private var transport: FakeCloudTransport!
    private var engine: CloudSyncEngine!
    private var clock = Date(timeIntervalSince1970: 1_790_100_000)

    override func setUp() async throws {
        host = try TestCloudHost()
        transport = FakeCloudTransport()
        engine = CloudSyncEngine()
        engine.host = host
        engine.transport = transport
        engine.defaults = UserDefaults(suiteName: "CloudSyncEngineTests-\(UUID().uuidString)")!
        engine.sleep = { _ in }
        engine.now = { [unowned self] in self.clock }
    }

    @discardableResult
    private func finished(_ title: String, start: TimeInterval = 1_790_000_000, segments: Int = 2, excluded: Bool = false) -> Meeting {
        let meeting = Meeting(title: title, startTime: Date(timeIntervalSince1970: start), endTime: Date(timeIntervalSince1970: start + 600))
        for i in 0..<segments { meeting.segments.append(TranscriptSegment(text: "\(title) line \(i)", speaker: i % 2, timestamp: Double(i), isFinal: true)) }
        meeting.syncExcluded = excluded
        host.context.insert(meeting)
        try? host.context.save()
        return meeting
    }

    private func remoteDocument(_ id: UUID = UUID(), title: String, updatedAt: Date) -> [String: Any] {
        [
            "schema_version": 1, "id": id.uuidString.lowercased(), "title": title,
            "start_time": "2026-09-20T09:00:00.000Z", "end_time": "2026-09-20T09:30:00.000Z",
            "updated_at": MeetingSyncDocument.formatter.string(from: updatedAt), "language": "en", "transcript_revision": 0,
            "segments": [["id": UUID().uuidString.lowercased(), "speaker": 0, "text": "From the other device", "start": 0.0, "final": true, "confidence": 1.0]],
            "speaker_names": ["0": "Remote"], "summary": "Remote summary", "action_items": ["Call back"], "notes": "", "pinned": false,
        ]
    }

    private func tick() async { clock = clock.addingTimeInterval(10); await settle(); await engine.sync(reason: "test") }

    /// A refreshPause that opens the gates kicks an async pass; wait for it before asserting.
    private func settle() async {
        // A kicked pass starts on a later main-actor turn: give it a moment to begin, then wait.
        try? await Task.sleep(nanoseconds: 20_000_000)
        for _ in 0..<400 where engine.isRunning { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testBusySyncRetriesQuietlyAndPreservesTheEdit() async throws {
        let meeting = finished("Pending folder edit")
        var waits: [TimeInterval] = []
        engine.sleep = { waits.append($0) }
        transport.failNext = .busy(retryAfter: 2)
        await engine.sync(reason: "change")
        XCTAssertEqual(waits, [2])
        XCTAssertNotNil(transport.rows[meeting.id])
        XCTAssertFalse(engine.log.contains { $0.kind == .error })
        XCTAssertNil(engine.lastError)
    }

    func testPersistentBusyHasBoundedRetriesAndKeepsLocalWorkForNextPoll() async throws {
        let meeting = finished("Keep this edit")
        var waits = 0
        engine.sleep = { _ in waits += 1 }
        transport.failManifest = .busy(retryAfter: 2)
        await engine.sync(reason: "change")
        XCTAssertEqual(waits, 2)
        XCTAssertFalse(engine.isRunning)
        XCTAssertFalse(engine.log.contains { $0.kind == .error })
        XCTAssertNil(engine.lastError)
        transport.failManifest = nil
        await engine.sync(reason: "poll")
        XCTAssertNotNil(transport.rows[meeting.id])
    }

    // MARK: 3.6.0 automatic completion and truthful status

    func testStoppedSelectedMeetingUploadsOnLifecycleChangeWithoutOpeningSettings() async throws {
        let meeting = finished("Stopped and visible")
        host.liveMeetingID = meeting.id
        await engine.sync(reason: "poll")
        XCTAssertNil(transport.rows[meeting.id])
        XCTAssertEqual(engine.protectedMeetingCount, 1)
        host.allowSelectedUpload = true
        engine.noteLifecycleChange()
        await settle()
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, meeting.title)
        XCTAssertEqual(engine.status?.meetingCount, 1)
        XCTAssertEqual(engine.pendingUploadCount, 0)
        XCTAssertEqual(host.liveMeetingID, meeting.id)
    }

    func testAutomaticChangesRefreshCountWithoutManualSyncAndNoopPollUsesFreshness() async throws {
        await engine.sync(reason: "poll")
        XCTAssertEqual(engine.status?.meetingCount, 0)
        let meeting = finished("Automatic")
        engine.noteLocalChange()
        await settle()
        XCTAssertEqual(engine.status?.meetingCount, 1)
        let count = transport.calls.filter { $0 == "status" }.count
        await engine.sync(reason: "poll")
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, count)
        clock = clock.addingTimeInterval(CloudSyncEngine.statusFreshness)
        XCTAssertTrue(engine.statusIsStale)
        await engine.sync(reason: "poll")
        XCTAssertFalse(engine.statusIsStale)
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, count + 1)
        host.userDelete(meeting)
        engine.noteLocalChange()
        await settle()
        XCTAssertEqual(engine.status?.meetingCount, 0)
        XCTAssertEqual(engine.pendingRemovalCount, 0)
    }

    func testFailedCountRefreshRetainsAcceptedUploadAndMarksCountLastKnown() async throws {
        await engine.sync(reason: "poll")
        let checked = engine.statusFetchedAt
        transport.failStatus = .offline
        let meeting = finished("Saved remotely")
        await engine.sync(reason: "change")
        XCTAssertEqual(meeting.cloudRevision, 1)
        XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting))
        XCTAssertEqual(engine.status?.meetingCount, 0)
        XCTAssertEqual(engine.statusFetchedAt, checked)
        XCTAssertTrue(engine.statusRefreshFailed)
        XCTAssertTrue(engine.statusIsStale)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertEqual(engine.pendingUploadCount, 0)
        transport.failStatus = nil
        await engine.sync(reason: "poll")
        XCTAssertEqual(engine.status?.meetingCount, 1)
        XCTAssertFalse(engine.statusRefreshFailed)
    }

    func testFailedLocalScanOrSaveDoesNotUploadOrClaimFreshCheck() async throws {
        let meeting = finished("Uncommitted scan")
        host.fetchFails = true
        await engine.sync(reason: "change")
        XCTAssertNil(engine.lastSyncedAt)
        XCTAssertTrue(engine.scanFailed)
        XCTAssertFalse(transport.calls.contains("put"))
        host.fetchFails = false
        host.commitFails = true
        await engine.sync(reason: "change")
        XCTAssertNil(engine.lastSyncedAt)
        XCTAssertFalse(transport.calls.contains("put"))
        host.commitFails = false
        await engine.sync(reason: "poll")
        XCTAssertEqual(transport.rows[meeting.id]?.revision, 1)
        XCTAssertFalse(engine.scanFailed)
    }

    func testResumeDuringUploadNeverCertifiesNewerTranscriptOrAppliesConflict() async throws {
        let meeting = finished("Before resume")
        transport.gate.holdNames = ["put"]
        let task = Task { await self.engine.sync(reason: "change") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        host.liveMeetingID = meeting.id
        meeting.endTime = nil
        meeting.segments.append(TranscriptSegment(text: "New speech", speaker: 0, timestamp: 601, isFinal: true))
        try host.context.save()
        transport.gate.release()
        await task.value
        XCTAssertEqual(meeting.segments.last?.text, "New speech")
        XCTAssertNil(meeting.endTime)
        XCTAssertNotEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting))
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, 1)
        XCTAssertEqual(engine.protectedMeetingCount, 1)
    }

    func testEditDuringAcceptedUploadSchedulesSuccessorAndKeepsLatestContent() async throws {
        let meeting = finished("First revision")
        transport.onPut = { [unowned self] id in
            self.transport.onPut = nil
            meeting.title = "Second revision"
            try? self.host.context.save()
            self.engine.noteLocalChange()
        }
        await engine.sync(reason: "change")
        await settle()
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, "Second revision")
        XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting))
        XCTAssertEqual(engine.pendingUploadCount, 0)
        XCTAssertEqual(engine.status?.meetingCount, 1)
    }

    func testSelectedStoppedMeetingKeepsLocalStateWhenRemoteConflictArrives() async throws {
        let meeting = finished("Visible local")
        host.liveMeetingID = meeting.id
        host.allowSelectedUpload = true
        _ = transport.seed(remoteDocument(meeting.id, title: "Remote", updatedAt: clock.addingTimeInterval(100)), updatedAt: clock.addingTimeInterval(100))
        await engine.sync(reason: "change")
        XCTAssertEqual(meeting.title, "Visible local")
        XCTAssertEqual(engine.pendingUploadCount, 1)
        XCTAssertEqual(engine.idleLabel, "Changes waiting to sync")
        host.liveMeetingID = nil
        engine.noteLifecycleChange()
        await settle()
        XCTAssertEqual(meeting.title, "Remote")
        XCTAssertEqual(engine.pendingUploadCount, 0)
    }

    func testACommitDuringPullKeepsNewerLocalEditsAndRerunsAutomatically() async throws {
        let meeting = finished("Before pull")
        await engine.sync(reason: "change")
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(1)) { $0["title"] = "Remote edit" }
        transport.gate.holdNames = ["changes"]
        let task = Task { await self.engine.sync(reason: "poll") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        clock = clock.addingTimeInterval(20)
        meeting.title = "Local edited during pull"
        try host.context.save()
        engine.noteLocalChange()
        transport.gate.release()
        await task.value
        await settle()
        XCTAssertEqual(meeting.title, "Local edited during pull")
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, meeting.title)
        XCTAssertEqual(engine.pendingUploadCount, 0)
    }

    func testCommittedEditDeferralDoesNotStampSuccessBeforeItsFailedRerun() async throws {
        let meeting = finished("Before held pull")
        await engine.sync(reason: "change")
        let previousCheck = engine.lastSyncedAt
        let statusCalls = transport.calls.filter { $0 == "status" }.count
        transport.gate.holdNames = ["changes"]
        let task = Task { await self.engine.sync(reason: "poll") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        clock = clock.addingTimeInterval(20)
        meeting.title = "Saved during pull"
        try host.context.save()
        engine.noteLocalChange()
        transport.failManifest = .offline
        transport.gate.release()
        await task.value
        await settle()
        XCTAssertEqual(engine.phase, .paused(.offline))
        XCTAssertEqual(engine.lastSyncedAt, previousCheck)
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, statusCalls)
        XCTAssertEqual(meeting.title, "Saved during pull")
        transport.failManifest = nil
        await engine.sync(reason: "poll")
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, meeting.title)
        XCTAssertGreaterThan(try XCTUnwrap(engine.lastSyncedAt), try XCTUnwrap(previousCheck))
    }

    func testFailedPulledCommitDoesNotAdvanceCursorAndRetriesDurability() async throws {
        await engine.sync(reason: "poll")
        let cursorKey = CloudSyncEngine.cursorKey("acct_test")
        let before = engine.defaults.integer(forKey: cursorKey)
        // Ensure a change strictly beyond the initial cursor.
        _ = transport.seed(remoteDocument(title: "First", updatedAt: clock), updatedAt: clock)
        let remote = transport.seed(remoteDocument(title: "Second", updatedAt: clock), updatedAt: clock)
        transport.gate.holdNames = ["changes"]
        let task = Task { await self.engine.sync(reason: "poll") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        host.commitFails = true
        transport.gate.release()
        await task.value
        XCTAssertEqual(engine.defaults.integer(forKey: cursorKey), before)
        XCTAssertTrue(engine.scanFailed)
        host.commitFails = false
        await engine.sync(reason: "poll")
        XCTAssertNotNil(host.meeting(remote))
        XCTAssertGreaterThan(engine.defaults.integer(forKey: cursorKey), before)
        XCTAssertFalse(engine.scanFailed)
    }

    func testChangesBeyondTheFivePassCapAreNotDropped() async throws {
        let meeting = finished("Revision 0")
        var changes = 0
        transport.onPut = { [unowned self] _ in
            guard changes < 6 else { self.transport.onPut = nil; return }
            changes += 1
            meeting.title = "Revision \(changes)"
            try? self.host.context.save()
            self.engine.noteLocalChange()
        }
        await engine.sync(reason: "change")
        await settle()
        XCTAssertEqual(changes, 6)
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, "Revision 6")
        XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting))
        XCTAssertEqual(engine.pendingUploadCount, 0)
    }

    func testFailedLifecycleReconcileRetainsSkippedIncomingChangesForNextPoll() async throws {
        let meeting = finished("Before remote change")
        await engine.sync(reason: "change")
        host.liveMeetingID = meeting.id
        host.allowSelectedUpload = true
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(10)) { $0["title"] = "Remote while selected" }
        await engine.sync(reason: "poll")
        XCTAssertEqual(meeting.title, "Before remote change")
        let skippedCursor = engine.defaults.integer(forKey: CloudSyncEngine.cursorKey("acct_test"))
        XCTAssertEqual(skippedCursor, transport.seq)

        host.liveMeetingID = nil
        transport.failNext = .offline
        engine.noteLifecycleChange()
        await settle()
        XCTAssertEqual(engine.phase, .paused(.offline))
        XCTAssertEqual(meeting.title, "Before remote change")
        let manifests = transport.calls.filter { $0 == "manifest" }.count
        await engine.sync(reason: "poll")
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, manifests + 1)
        XCTAssertEqual(meeting.title, "Remote while selected")
    }

    func testUnsavedEditDuringHeldPullCannotBeOverwrittenBeforeItsSaveNotification() async throws {
        let meeting = finished("Before pull")
        await engine.sync(reason: "change")
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(10)) { $0["title"] = "Remote edit" }
        let cursorKey = CloudSyncEngine.cursorKey("acct_test")
        let previousCursor = engine.defaults.integer(forKey: cursorKey)
        let previousCheck = engine.lastSyncedAt
        let statusCalls = transport.calls.filter { $0 == "status" }.count
        transport.gate.holdNames = ["changes"]
        let task = Task { await self.engine.sync(reason: "poll") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        clock = clock.addingTimeInterval(20)
        meeting.title = "Unsaved local edit"
        XCTAssertTrue(host.context.hasChanges)
        // Deliberately no context.save or noteLocalChange: this is the UI-to-save window.
        transport.gate.release()
        await task.value
        XCTAssertEqual(meeting.title, "Unsaved local edit")
        XCTAssertEqual(engine.defaults.integer(forKey: cursorKey), previousCursor)
        XCTAssertTrue(engine.waitingForLocalEdits)
        XCTAssertEqual(engine.idleLabel, "Waiting for local edits to save")
        XCTAssertEqual(engine.lastSyncedAt, previousCheck)
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, statusCalls)
        await engine.sync(reason: "poll")
        XCTAssertFalse(engine.waitingForLocalEdits)
        XCTAssertEqual(meeting.title, "Unsaved local edit")
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, "Unsaved local edit")
        XCTAssertEqual(engine.pendingUploadCount, 0)
    }

    func testUnsavedEditsDuringManifestAndBatchDoNotClaimCompletedChecks() async throws {
        let meeting = finished("Saved before check")
        await engine.sync(reason: "change")
        for heldCall in ["manifest", "batch"] {
            clock = clock.addingTimeInterval(20)
            transport.remoteEdit(meeting.id, updatedAt: clock) { $0["notes"] = "remote notes" }
            engine.resetBookkeepingCursorOnly()
            let completedAt = engine.lastSyncedAt
            let statusCalls = transport.calls.filter { $0 == "status" }.count
            transport.gate.holdNames = [heldCall]
            let checking = Task { await self.engine.sync(reason: "poll") }
            try await TestSupport.waitUntil { self.transport.gate.held == 1 }
            clock = clock.addingTimeInterval(20)
            meeting.notes = "unsaved during " + heldCall
            transport.gate.release()
            await checking.value
            XCTAssertTrue(engine.waitingForLocalEdits, heldCall)
            XCTAssertEqual(engine.lastSyncedAt, completedAt, heldCall)
            XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, statusCalls, heldCall)
            XCTAssertEqual(meeting.notes, "unsaved during " + heldCall)
            await engine.sync(reason: "poll")
            XCTAssertFalse(engine.waitingForLocalEdits, heldCall)
            XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, "unsaved during " + heldCall)
        }
    }

    func testStopLifecycleCoalescesChecksAndOnlyReconcilesSkippedIncomingRows() async throws {
        let meeting = finished("Recording")
        host.liveMeetingID = meeting.id
        _ = transport.seed(remoteDocument(title: "Other device", updatedAt: clock), updatedAt: clock)
        await engine.sync(reason: "poll")
        transport.calls = []
        host.allowSelectedUpload = true
        engine.noteLifecycleChange()
        engine.noteLifecycleChange()
        engine.noteLifecycleChange()
        await settle()
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, 1)
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, 0, "stop eligibility does not require a manifest")
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, 1, "accepted upload refreshes count once")
        XCTAssertNil(engine.pendingChangesCaption)
        transport.calls = []
        engine.noteLifecycleChange() // final AI completion with no incoming change skipped
        await settle()
        XCTAssertTrue(transport.calls.isEmpty)

        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(30)) { $0["title"] = "Remote while selected" }
        await engine.sync(reason: "poll")
        XCTAssertEqual(meeting.title, "Recording")
        transport.calls = []
        host.liveMeetingID = nil
        engine.noteLifecycleChange()
        engine.noteLifecycleChange()
        await settle()
        XCTAssertEqual(meeting.title, "Remote while selected")
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, 1, "release retries the skipped row once")
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, 0, "unchanged manifest does not re-fetch a fresh count")
    }

    func testCredentialInvalidationPreservesReconcileForProtectedIncomingChanges() async throws {
        let meeting = finished("Before repair")
        await engine.sync(reason: "change")
        host.liveMeetingID = meeting.id
        host.allowSelectedUpload = true
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(20)) { $0["title"] = "Remote before repair" }
        await engine.sync(reason: "poll")
        XCTAssertEqual(meeting.title, "Before repair")
        let cursor = engine.defaults.integer(forKey: CloudSyncEngine.cursorKey("acct_test"))
        engine.invalidatePasses(reason: "same-account credential replacement")
        XCTAssertEqual(engine.defaults.integer(forKey: CloudSyncEngine.cursorKey("acct_test")), cursor)
        host.liveMeetingID = nil
        engine.noteLifecycleChange()
        await engine.sync(reason: "poll")
        XCTAssertEqual(meeting.title, "Remote before repair")
    }

    func testProtectedRowMissingFromManifestReuploadsAfterSelectionReleases() async throws {
        let meeting = finished("Keep local copy")
        await engine.sync(reason: "change")
        host.liveMeetingID = meeting.id
        host.allowSelectedUpload = true
        transport.rows = [:] // server purged the cloud copy, retaining its sequence watermark
        engine.resetBookkeepingCursorOnly()
        await engine.sync(reason: "poll")
        XCTAssertGreaterThan(meeting.cloudRevision, 0, "protected row is not repointed during reconciliation")
        XCTAssertNil(transport.rows[meeting.id])
        host.liveMeetingID = nil
        engine.noteLifecycleChange()
        await settle()
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, "Keep local copy")
        XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting))
    }

    func testPendingCaptionOmitsZeroOperations() async throws {
        let meeting = finished("Waiting to upload")
        transport.gate.holdNames = ["put"]
        let uploading = Task { await self.engine.sync(reason: "change") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        XCTAssertEqual(engine.pendingChangesCaption, "This device: 1 upload waiting.")
        transport.gate.release()
        await uploading.value
        host.userDelete(meeting)
        transport.gate.holdNames = ["delete"]
        let deleting = Task { await self.engine.sync(reason: "change") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        XCTAssertEqual(engine.pendingChangesCaption, "This device: 1 removal waiting.")
        transport.gate.release()
        await deleting.value
        XCTAssertNil(engine.pendingChangesCaption)
    }

    // MARK: Push

    func testExclusionDuringTheFirstUploadKeepsLocalContentAndDeletesTheAcceptedCopy() async throws {
        let meeting = finished("Keep here")
        let id = meeting.id
        transport.gate.holdNames = ["put"]
        let syncing = Task { await engine.sync(reason: "test") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        XCTAssertTrue(engine.isUploading(id))
        XCTAssertEqual(meeting.cloudRevision, 0)
        meeting.syncExcluded = true
        try host.context.save()
        transport.gate.release()
        await syncing.value
        XCTAssertFalse(engine.isUploading(id))
        await settle()
        XCTAssertTrue(meeting.syncExcluded)
        XCTAssertEqual(host.meeting(id)?.title, "Keep here")
        XCTAssertEqual(meeting.cloudRevision, 0)
        XCTAssertNil(meeting.syncFingerprint)
        XCTAssertTrue(transport.rows[id]?.deleted == true)
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, 1)
        XCTAssertTrue(try host.context.fetch(FetchDescriptor<MeetingTombstone>()).isEmpty)
    }

    func testAnExcludedMeetingSurvivesRemoteChangesAndDeletionDuringReconcile() async throws {
        let meeting = finished("Keep local title", excluded: true)
        _ = transport.seed(remoteDocument(meeting.id, title: "Do not apply", updatedAt: clock), updatedAt: clock)
        await tick()
        XCTAssertEqual(host.meeting(meeting.id)?.title, "Keep local title")
        XCTAssertTrue(meeting.syncExcluded)
        XCTAssertTrue(transport.rows[meeting.id]?.deleted == true)
        XCTAssertFalse(transport.calls.contains("put"))
        await tick()
        XCTAssertNotNil(host.meeting(meeting.id), "the cloud deletion must not delete the excluded local original")
    }

    func testAQueuedUploadIsSkippedWhenExcludedDuringAnEarlierUpload() async throws {
        _ = finished("First")
        let second = finished("Second", start: 1_790_000_700)
        transport.onPut = { _ in second.syncExcluded = true }
        await tick()
        XCTAssertNil(transport.rows[second.id])
        XCTAssertTrue(second.syncExcluded)
    }

    func testAnExplicitPutOnCloudRestoresTheExcludedOriginalButOrdinarySyncDoesNot() async throws {
        let meeting = finished("Original")
        await tick()
        meeting.syncExcluded = true
        host.context.insert(MeetingTombstone(id: meeting.id, cloudRevision: meeting.cloudRevision))
        meeting.cloudRevision = 0
        meeting.syncFingerprint = nil
        try host.context.save()
        await tick()
        XCTAssertTrue(transport.rows[meeting.id]?.deleted == true)
        XCTAssertNotNil(host.meeting(meeting.id))
        meeting.syncExcluded = false
        meeting.cloudRestoreRequested = true
        meeting.syncStateRaw = "pending_folder_refresh"
        try host.context.save()
        engine.noteLocalChange()
        await tick()
        XCTAssertFalse(transport.rows[meeting.id]?.deleted ?? true)
        XCTAssertEqual(host.meeting(meeting.id)?.title, "Original")
        XCTAssertFalse(meeting.cloudRestoreRequested)
        XCTAssertNil(meeting.syncStateRaw)
        XCTAssertEqual(meeting.cloudRevision, 3)
    }

    func testUndoCloudExclusionBeforeSyncPreservesBothCopies() async throws {
        let meeting = finished("Restored before removal")
        await tick()
        let state = AppState()
        state.modelContext = host.context
        state.cloudSyncEnabled = false
        XCTAssertTrue(state.setMeetingExcludedFromCloud(meeting, excluded: true))
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 1)
        XCTAssertTrue(state.setMeetingExcludedFromCloud(meeting, excluded: false))
        XCTAssertTrue(host.cloudFetchTombstones()?.isEmpty == true)
        engine.noteLocalChange()
        transport.calls.removeAll()
        await tick()
        await tick()
        XCTAssertNotNil(host.meeting(meeting.id))
        XCTAssertFalse(transport.rows[meeting.id]?.deleted ?? true)
        XCTAssertFalse(transport.calls.contains("delete"))
        XCTAssertFalse(meeting.cloudRestoreRequested)
    }

    func testStaleCloudOnlyRemovalCannotDeleteARestoredLocalMeeting() async throws {
        let meeting = finished("Restored on older app")
        await tick()
        host.context.insert(MeetingTombstone(id: meeting.id, cloudRevision: meeting.cloudRevision))
        meeting.cloudRestoreRequested = true
        meeting.syncFingerprint = nil
        try host.context.save()
        engine.noteLocalChange()
        transport.calls.removeAll()
        await tick()
        await tick()
        XCTAssertNotNil(host.meeting(meeting.id))
        XCTAssertFalse(transport.rows[meeting.id]?.deleted ?? true)
        XCTAssertFalse(transport.calls.contains("delete"))
        XCTAssertTrue(host.cloudFetchTombstones()?.isEmpty == true)
    }

    func testThousandMeetingFolderUpgradeUsesBoundedLocalFetches() async throws {
        let count = 1_000
        for index in 0..<count {
            let meeting = finished("Upgrade \(index)", start: 1_790_000_000 + Double(index), segments: 0)
            let document = MeetingSyncDocument.encode(meeting, segments: [])
            _ = transport.seed(document, updatedAt: meeting.updatedAt ?? clock)
            meeting.cloudRevision = 1
            meeting.syncFingerprint = MeetingSyncDocument.fingerprint(of: meeting)
            meeting.syncedContentFingerprint = nil
            meeting.syncedFolderFingerprint = nil
            MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        }
        try host.context.save()
        host.fetchedMeetingRows = 0
        let start = Date()
        await tick()
        let elapsed = Date().timeIntervalSince(start)
        print("FOLDER_UPGRADE_PROFILE: \(count) meetings, \(host.fetchedMeetingRows) fetched rows, \(elapsed)s")
        XCTAssertLessThan(host.fetchedMeetingRows, count * 30, "Single-ID lookups must not fetch the full history per row")
        XCTAssertEqual(host.allMeetings().count, count)
        XCTAssertEqual(engine.pendingFolderRefreshCount, 0)
        XCTAssertTrue(host.allMeetings().allSatisfy { $0.syncedFolderFingerprint != nil })
    }

    func testFirstSyncUploadsFinishedMeetingsOnly() async throws {
        let a = finished("Alpha")
        let b = finished("Beta", start: 1_790_000_700)
        let excluded = finished("Private", excluded: true)
        let live = Meeting(title: "Live", startTime: Date())
        host.context.insert(live)
        let stopped = finished("Stopped but open")
        host.liveMeetingID = stopped.id
        try host.context.save()

        await tick()

        XCTAssertEqual(Set(transport.rows.keys), [a.id, b.id])
        XCTAssertEqual(a.cloudRevision, 1)
        XCTAssertEqual(b.cloudRevision, 1)
        XCTAssertNotNil(a.syncedAt)
        XCTAssertNotNil(a.syncFingerprint)
        XCTAssertEqual(a.syncFingerprint, a.localFingerprint)
        XCTAssertEqual(excluded.cloudRevision, 0)
        XCTAssertEqual(live.cloudRevision, 0)
        XCTAssertEqual(stopped.cloudRevision, 0)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertNotNil(engine.lastSyncedAt)
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Alpha")
        XCTAssertEqual((transport.rows[a.id]?.document["segments"] as? [[String: Any]])?.count, 2)
        XCTAssertTrue(transport.calls.first == "manifest", "a fresh device reconciles before pushing")
        // Nothing dirty: the next pass makes no put.
        let puts = transport.calls.filter { $0 == "put" }.count
        await tick()
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, puts)
    }

    func testLocalEditIsPushedAgainstTheCloudRevision() async throws {
        let a = finished("Alpha")
        await tick()
        a.title = "Alpha renamed"
        a.isPinned = true
        try host.context.save()
        await tick()
        XCTAssertEqual(transport.rows[a.id]?.revision, 2)
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Alpha renamed")
        XCTAssertEqual(a.cloudRevision, 2)
        XCTAssertEqual(a.updatedAt, clock, "the engine stamps the edit when it notices it")
    }

    func testLegacyMeetingKeepsItsOwnTimestampOnFirstObservation() async throws {
        let a = finished("Old")
        a.insightsUpdatedAt = Date(timeIntervalSince1970: 1_790_005_000)
        try host.context.save()
        await tick()
        XCTAssertEqual(a.updatedAt, Date(timeIntervalSince1970: 1_790_005_000))
    }

    func testFolderOnlyEditPreservesUnseenRemoteNotes() async throws {
        let meeting = finished("Customer call")
        await tick()
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(5)) {
            $0["notes"] = "Notes edited on the older client"
        }
        MeetingSyncDocument.prepareFolderEdit(meeting)
        let folder = UUID()
        meeting.folderID = folder; meeting.folderManual = true
        try host.context.save()
        clock = clock.addingTimeInterval(60)
        await engine.sync(reason: "test")
        XCTAssertEqual(meeting.notes, "Notes edited on the older client")
        XCTAssertEqual(meeting.folderID, folder)
        XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, meeting.notes)
        XCTAssertEqual(transport.rows[meeting.id]?.document["folder_id"] as? String, folder.uuidString.lowercased())
    }

    func testFolderOnlyEditsPreserveRemoteNotesBeyondPushBatchAndDuringReconcile() async throws {
        let meetings = (0...CloudSyncEngine.pushBatch).map { finished("Bulk \($0)", segments: 0) }
        await tick()
        for reconcile in [false, true] {
            for meeting in meetings {
                transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(5)) {
                    $0["notes"] = "Unseen remote edit \(reconcile)"
                }
                MeetingSyncDocument.prepareFolderEdit(meeting)
                meeting.folderID = UUID(); meeting.folderManual = true
            }
            try host.context.save()
            clock = clock.addingTimeInterval(60)
            if reconcile {
                // Fresh engine has no feed cursor, so it must reconcile before pushing.
                engine = CloudSyncEngine(); engine.host = host; engine.transport = transport
                engine.defaults = UserDefaults(suiteName: "FolderReconcile-\(UUID())")!
                engine.sleep = { _ in }; engine.now = { [unowned self] in self.clock }
            }
            await engine.sync(reason: "test")
            for meeting in meetings {
                XCTAssertEqual(meeting.notes, "Unseen remote edit \(reconcile)")
                XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, meeting.notes)
                XCTAssertEqual(transport.rows[meeting.id]?.document["folder_id"] as? String, meeting.folderID?.uuidString.lowercased())
            }
        }
    }

    func testContentEditsPreserveRemoteFolderMovesAcrossPushPullAndReconcile() async throws {
        let meetings = (0...CloudSyncEngine.pushBatch).map { finished("Call \($0)", segments: 0) }
        await tick()
        for reconcile in [false, true] {
            let folder = UUID()
            for meeting in meetings {
                transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(5)) {
                    $0["folder_id"] = folder.uuidString.lowercased()
                    $0["folder_manual"] = true
                }
                meeting.notes = "Local notes \(reconcile)"
            }
            try host.context.save()
            clock = clock.addingTimeInterval(60)
            if reconcile { engine.resetBookkeepingCursorOnly() }
            await engine.sync(reason: "test")
            for meeting in meetings {
                XCTAssertEqual(meeting.folderID, folder)
                XCTAssertEqual(meeting.notes, "Local notes \(reconcile)")
                XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, meeting.notes)
                XCTAssertEqual(transport.rows[meeting.id]?.document["folder_id"] as? String, folder.uuidString.lowercased())
            }
        }
    }

    func testUpgradeFetchesSameRevisionFolderBeforeUploadingLocalNotes() async throws {
        for dirtyBeforeUpgrade in [false, true] {
          for hasLegacyExtras in [false, true] {
            let meeting = finished("Old client", segments: 0)
            await tick()
            let remoteFolder = UUID(), staleFolder = UUID()
            // The server accepted old-client notes but ignored its echoed stale folder.
            transport.rows[meeting.id]?.document["folder_id"] = remoteFolder.uuidString.lowercased()
            transport.rows[meeting.id]?.document["folder_manual"] = true
            meeting.folderID = nil; meeting.folderManual = nil
            meeting.syncExtraJSON = hasLegacyExtras ? "{\"folder_id\":\"\(staleFolder.uuidString)\",\"folder_manual\":true}" : nil
            meeting.syncedContentFingerprint = nil; meeting.syncedFolderFingerprint = nil
            meeting.syncFingerprint = MeetingSyncDocument.fingerprint(of: meeting)
            meeting.localFingerprint = meeting.syncFingerprint
            if dirtyBeforeUpgrade { meeting.notes = "Local edit" }
            MeetingSyncDocument.promoteLegacyFolderFields(meeting)
            XCTAssertEqual(meeting.syncStateRaw, "pending_folder_refresh")
            meeting.notes = "Local edit"
            try host.context.save()
            await tick()
            XCTAssertEqual(meeting.folderID, remoteFolder)
            XCTAssertEqual(meeting.notes, "Local edit")
            XCTAssertEqual(transport.rows[meeting.id]?.document["folder_id"] as? String, remoteFolder.uuidString.lowercased())
            XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, "Local edit")
            XCTAssertNil(meeting.syncStateRaw)
          }
        }
    }

    func testUnavailableUpgradeFolderFetchIsTruthfulBoundedAndManuallyRetryable() async throws {
        let meeting = finished("Legacy without folder", segments: 0)
        await tick()
        meeting.syncedContentFingerprint = nil; meeting.syncedFolderFingerprint = nil
        MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        meeting.notes = "Retain local work"
        try host.context.save()
        transport.omitBatchRows = true
        await tick()
        XCTAssertEqual(engine.pendingFolderRefreshCount, 1)
        XCTAssertTrue(engine.skippedMeetingIDs.isEmpty)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertEqual(engine.folderRefreshIssueTitles, [meeting.title])
        let count = transport.calls.filter { $0 == "manifest" || $0.hasPrefix("batch:") }.count
        await engine.sync(reason: "poll")
        await engine.sync(reason: "foreground")
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" || $0.hasPrefix("batch:") }.count, count, "Activation cannot reset a row's backoff")
        XCTAssertEqual(meeting.notes, "Retain local work")
        let remoteFolder = UUID()
        transport.rows[meeting.id]?.document["folder_id"] = remoteFolder.uuidString.lowercased()
        transport.omitBatchRows = false
        await engine.sync(reason: "manual")
        XCTAssertEqual(meeting.folderID, remoteFolder)
        XCTAssertEqual(meeting.notes, "Retain local work")
        XCTAssertNil(meeting.syncStateRaw)
        XCTAssertEqual(engine.pendingFolderRefreshCount, 0)
    }

    func testUnreadableUpgradeRowDoesNotBlockHealthySyncAndStopsAutomaticRetries() async throws {
        let held = finished("Unreadable")
        let healthy = finished("Healthy")
        let incoming = finished("Incoming")
        await tick()
        held.syncedContentFingerprint = nil; held.syncedFolderFingerprint = nil
        MeetingSyncDocument.promoteLegacyFolderFields(held)
        held.notes = "Held edit"
        healthy.notes = "First independent edit"
        try host.context.save()
        let savedEnd = transport.rows[held.id]?.document["end_time"]
        transport.rows[held.id]?.document["end_time"] = nil
        transport.remoteEdit(incoming.id, updatedAt: clock.addingTimeInterval(5)) { $0["notes"] = "Still downloads" }
        await tick()
        XCTAssertEqual(transport.rows[healthy.id]?.document["notes"] as? String, "First independent edit")
        XCTAssertEqual(held.syncStateRaw, "pending_folder_refresh")
        XCTAssertEqual(incoming.notes, "Still downloads")
        XCTAssertEqual(engine.phase, .idle)
        for _ in 0..<2 {
            clock = clock.addingTimeInterval(301)
            await engine.sync(reason: "poll")
        }
        let attempts = transport.calls.filter { $0.hasPrefix("batch:") }.count
        XCTAssertEqual(attempts, 3)
        clock = clock.addingTimeInterval(1000)
        healthy.notes = "Still uploads"
        try host.context.save()
        await engine.sync(reason: "foreground")
        XCTAssertEqual(transport.calls.filter { $0.hasPrefix("batch:") }.count, attempts)
        XCTAssertEqual(transport.rows[healthy.id]?.document["notes"] as? String, "Still uploads")
        transport.rows[held.id]?.document["end_time"] = savedEnd
        await engine.sync(reason: "manual")
        XCTAssertNil(held.syncStateRaw)
        XCTAssertEqual(transport.rows[held.id]?.document["notes"] as? String, "Held edit")
        XCTAssertTrue(engine.folderRefreshIssueTitles.isEmpty)
    }

    func testUpgradeFolderBookkeepingDoesNotNotifyMarkdownContentChanges() async throws {
        let meeting = finished("Existing export")
        await tick()
        meeting.syncedContentFingerprint = nil; meeting.syncedFolderFingerprint = nil
        MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        try host.context.save()
        let folder = UUID()
        transport.rows[meeting.id]?.document["folder_id"] = folder.uuidString.lowercased()
        host.changedMeetingIDs = []
        await tick()
        XCTAssertEqual(meeting.folderID, folder)
        XCTAssertFalse(host.changedMeetingIDs.contains(meeting.id), "No export callback for a folder-only or baseline-only refresh")
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(5)) { $0["notes"] = "Actual remote content edit" }
        await tick()
        XCTAssertTrue(host.changedMeetingIDs.contains(meeting.id), "Real content edits still refresh the export")
    }

    func testExplicitRestoreStillReadsUnknownRemoteFolderBeforeUploading() async throws {
        let meeting = finished("Restore pending folder")
        await tick()
        meeting.syncedContentFingerprint = nil; meeting.syncedFolderFingerprint = nil
        MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        let folder = UUID()
        transport.rows[meeting.id]?.document["folder_id"] = folder.uuidString.lowercased()
        meeting.cloudRevision = 0; meeting.cloudRestoreRequested = true
        meeting.syncFingerprint = nil; meeting.notes = "Explicit local copy"
        try host.context.save()
        await tick()
        XCTAssertEqual(meeting.folderID, folder)
        XCTAssertEqual(transport.rows[meeting.id]?.document["folder_id"] as? String, folder.uuidString.lowercased())
        XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, "Explicit local copy")
    }

    func testDeleteDuringPendingFolderRestoreKeepsExplicitLocalCopy() async throws {
        let meeting = finished("Restore during delete")
        await tick()
        meeting.syncedContentFingerprint = nil; meeting.syncedFolderFingerprint = nil
        MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        meeting.cloudRestoreRequested = true; meeting.cloudRevision = 0
        meeting.syncFingerprint = nil; meeting.notes = "Keep this local copy"
        try host.context.save()
        transport.gate.holdNames = ["batch"]
        let task = Task { await self.engine.sync(reason: "manual") }
        try await TestSupport.waitUntil { self.transport.gate.held > 0 }
        transport.remoteDelete(meeting.id)
        transport.gate.release()
        await task.value
        XCTAssertFalse(host.deleted.contains(meeting.id))
        XCTAssertEqual(transport.rows[meeting.id]?.deleted, false)
        XCTAssertEqual(transport.rows[meeting.id]?.document["notes"] as? String, "Keep this local copy")
    }

    func testUndoneFolderEditCannotOverrideLaterRemoteMove() async throws {
        let meeting = finished("Undo")
        await tick()
        MeetingSyncDocument.prepareFolderEdit(meeting)
        meeting.folderID = UUID()
        meeting.folderID = nil
        XCTAssertFalse(MeetingSyncDocument.hasOnlyPendingFolderEdit(meeting))
        try host.context.save()
        let remoteFolder = UUID()
        transport.remoteEdit(meeting.id, updatedAt: clock.addingTimeInterval(5)) {
            $0["folder_id"] = remoteFolder.uuidString.lowercased()
            $0["folder_manual"] = true
        }
        await tick()
        XCTAssertEqual(meeting.folderID, remoteFolder, "calls: \(transport.calls), engine: \(engine.log.map(\.detail)), revision: \(meeting.cloudRevision)")
        XCTAssertNil(meeting.folderEditContentFingerprint)
    }

    func testConflictRemoteNewerReplacesLocalAndLocalNewerWins() async throws {
        let a = finished("Alpha")
        await tick()
        // Another device renames after us: remote wins.
        transport.remoteEdit(a.id, updatedAt: clock.addingTimeInterval(100)) { $0["title"] = "Remote title" }
        a.title = "Local title"
        try host.context.save()
        clock = clock.addingTimeInterval(10)   // local stamp is older than the remote edit
        await engine.sync(reason: "test")
        XCTAssertEqual(a.title, "Remote title")
        XCTAssertEqual(a.cloudRevision, transport.rows[a.id]?.revision)
        XCTAssertEqual(host.changedCount > 0, true)

        // Now the local edit is newer than the remote one: local wins after a retry.
        transport.remoteEdit(a.id, updatedAt: clock.addingTimeInterval(5)) { $0["title"] = "Remote again" }
        clock = clock.addingTimeInterval(60)
        a.title = "Local wins"
        try host.context.save()
        await engine.sync(reason: "test")
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Local wins")
        XCTAssertEqual(a.cloudRevision, transport.rows[a.id]?.revision)
    }

    func testAMeetingsOwnStampEchoedByTheCloudIsNotANewerEdit() async throws {
        // 2026-10-21: a device that lost its sync bookkeeping (or lagged behind a wave of pushes)
        // compared its microsecond stamp with the cloud's millisecond echo of that same stamp,
        // called every meeting "newer", and re-uploaded the whole library as conflicts.
        let a = finished("Alpha")
        await tick()
        let stamp = clock.addingTimeInterval(100)
        transport.remoteEdit(a.id, updatedAt: stamp) { _ in }      // same content, newer revision
        let remoteRevision = try XCTUnwrap(transport.rows[a.id]?.revision)
        a.updatedAt = stamp.addingTimeInterval(0.0004)             // our copy of that stamp, 0.4 ms "later"
        a.syncFingerprint = nil                                    // looks dirty
        try host.context.save()
        engine.clearLog()
        await engine.sync(reason: "test")
        XCTAssertFalse(engine.log.contains { $0.kind == .conflict }, "\(engine.log.map(\.detail))")
        XCTAssertEqual(transport.rows[a.id]?.revision, remoteRevision, "nothing was pushed")
        XCTAssertEqual(a.cloudRevision, remoteRevision)
        XCTAssertEqual(a.syncFingerprint, MeetingSyncDocument.fingerprint(of: a), "the cloud copy was taken as synced")
        // A real later edit still wins.
        XCTAssertTrue(CloudSyncEngine.isNewer(stamp.addingTimeInterval(0.002), than: stamp))
        XCTAssertFalse(CloudSyncEngine.isNewer(stamp.addingTimeInterval(0.0009), than: stamp))
        XCTAssertEqual(CloudSyncEngine.stamp(Date(timeIntervalSince1970: 1_790_000_000.1234)).timeIntervalSince1970, 1_790_000_000.123, accuracy: 0.0000001)
    }

    func testTrimGuardNeverLetsAStaleTranscriptReplaceTheServer() async throws {
        let a = finished("Alpha", segments: 3)
        await tick()
        // The other device trimmed to one segment.
        transport.remoteEdit(a.id, updatedAt: clock.addingTimeInterval(100)) {
            $0["transcript_revision"] = 3
            $0["segments"] = [["speaker": 0, "text": "only one", "start": 0.0]]
        }
        // We rename locally with the old transcript, and even with a newer stamp.
        clock = clock.addingTimeInterval(500)
        a.title = "Renamed on stale transcript"
        try host.context.save()
        await engine.sync(reason: "test")
        XCTAssertEqual(a.segments.count, 1, "the server's trimmed transcript was applied locally")
        XCTAssertEqual(a.transcriptRevision, 3)
        XCTAssertEqual(a.title, "Renamed on stale transcript", "the local rename survives the merge")
        XCTAssertEqual(transport.rows[a.id]?.transcriptRevision, 3)
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Renamed on stale transcript", "and is pushed with the merged transcript")
        XCTAssertEqual(a.cloudRevision, transport.rows[a.id]?.revision)
    }

    func testTooLargeIsSkippedUntilTheMeetingChanges() async throws {
        let a = finished("huge")
        transport.tooLargeTitles = ["huge"]
        await tick()
        XCTAssertEqual(a.syncStateRaw, "skipped_too_large")
        XCTAssertTrue(engine.skippedMeetingIDs.contains(a.id))
        let puts = transport.calls.filter { $0 == "put" }.count
        await tick()
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, puts, "not retried while unchanged")
        a.title = "small now"
        try host.context.save()
        await tick()
        XCTAssertNil(a.syncStateRaw)
        XCTAssertEqual(a.cloudRevision, 1)
        XCTAssertFalse(engine.skippedMeetingIDs.contains(a.id))
    }

    func testExternalDuplicateIsReplacedByTheExistingCloudMeeting() async throws {
        let existingID = transport.seed(remoteDocument(title: "Imported on the Mac", updatedAt: clock).merging(["external_source": "granola", "external_id": "csv-1"]) { $1 }, updatedAt: clock)
        let local = finished("Imported on the phone")
        local.externalSource = "granola"
        local.externalID = "csv-1"
        try host.context.save()
        await tick()
        XCTAssertNil(host.meeting(local.id))
        XCTAssertEqual(host.meeting(existingID)?.title, "Imported on the Mac")
        XCTAssertEqual(host.allMeetings().count, 1)
    }

    // MARK: Pull

    func testPullInsertsRemoteMeetingsAndIgnoresOurOwnEcho() async throws {
        let a = finished("Alpha")
        await tick()
        let remoteID = transport.seed(remoteDocument(title: "From the phone", updatedAt: clock), updatedAt: clock)
        await tick()
        let pulled = try XCTUnwrap(host.meeting(remoteID))
        XCTAssertEqual(pulled.title, "From the phone")
        XCTAssertEqual(pulled.summaryText, "Remote summary")
        XCTAssertEqual(pulled.segments.count, 1)
        XCTAssertEqual(pulled.cloudRevision, 1)
        XCTAssertEqual(pulled.syncFingerprint, MeetingSyncDocument.fingerprint(of: pulled))
        XCTAssertEqual(host.inserted, [remoteID])
        XCTAssertEqual(host.allMeetings().count, 2)
        XCTAssertEqual(a.cloudRevision, 1)
        await tick()
        XCTAssertEqual(host.allMeetings().count, 2, "no duplicates on later pulls")
        XCTAssertEqual(host.inserted.count, 1)
    }

    func testRemoteDeleteRemovesTheLocalCopyAndLocalDeleteSendsATombstone() async throws {
        let a = finished("Alpha")
        let b = finished("Beta", start: 1_790_000_700)
        await tick()
        transport.remoteDelete(a.id)
        await tick()
        XCTAssertNil(host.meeting(a.id))
        XCTAssertTrue(host.deleted.contains(a.id))

        host.userDelete(b)
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 1)
        await tick()
        XCTAssertEqual(transport.rows[b.id]?.deleted, true)
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 0)
    }

    func testLocalDeleteStillWinsWhenAnotherDeviceEditedAfterwards() async throws {
        let a = finished("Alpha")
        await tick()
        transport.remoteEdit(a.id, updatedAt: clock.addingTimeInterval(100)) { $0["title"] = "Edited elsewhere" }
        host.userDelete(a)
        await tick()
        XCTAssertEqual(transport.rows[a.id]?.deleted, true)
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 0)
    }

    func testRemoteUpdateLeavesANewerDirtyLocalEditAloneAndPushesIt() async throws {
        let a = finished("Alpha")
        await tick()
        transport.remoteEdit(a.id, updatedAt: clock.addingTimeInterval(5)) { $0["title"] = "Remote" }
        clock = clock.addingTimeInterval(60)
        a.title = "Local newer"
        try host.context.save()
        await engine.sync(reason: "test")
        XCTAssertEqual(a.title, "Local newer")
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Local newer")
    }

    func testExpiredCursorFallsBackToTheManifest() async throws {
        let a = finished("Alpha")
        await tick()
        let remoteID = transport.seed(remoteDocument(title: "Added while away", updatedAt: clock), updatedAt: clock)
        transport.oldestRetainedSeq = transport.seq + 1
        await tick()
        XCTAssertNotNil(host.meeting(remoteID))
        XCTAssertEqual(a.cloudRevision, 1)
        XCTAssertTrue(transport.calls.filter { $0 == "manifest" }.count >= 2)
    }

    func testRepeatedCursorExpiryStopsImmediateRetriesAndRecoversOnLaterPoll() async throws {
        _ = finished("Saved")
        await engine.sync(reason: "change")
        let checkedAt = engine.lastSyncedAt
        transport.calls = []
        // Simulate a temporarily inconsistent server watermark: even the newly fetched
        // manifest cursor is too old for the retained feed.
        transport.oldestRetainedSeq = transport.seq + 10
        await engine.sync(reason: "poll")
        await settle()
        XCTAssertFalse(engine.isRunning)
        XCTAssertEqual(transport.calls.filter { $0.hasPrefix("changes:") }.count, 2)
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, 1)
        XCTAssertEqual(transport.calls.filter { $0 == "status" }.count, 0)
        XCTAssertEqual(engine.lastSyncedAt, checkedAt)
        if case .failed = engine.phase {} else { XCTFail("repeated expiry must remain visibly unfinished") }
        let callsAfterFailure = transport.calls.count
        await settle()
        XCTAssertEqual(transport.calls.count, callsAfterFailure, "no self-scheduled debounce loop after repeated expiry")
        transport.oldestRetainedSeq = 1
        clock = clock.addingTimeInterval(60)
        await engine.sync(reason: "poll")
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertGreaterThan(try XCTUnwrap(engine.lastSyncedAt), try XCTUnwrap(checkedAt))
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, 2, "required reconciliation survives until the next trigger")
    }

    func testReconcileReuploadsMeetingsTheCloudForgotInsteadOfDeleting() async throws {
        let a = finished("Alpha")
        await tick()
        transport.rows = [:]
        transport.changes = []
        transport.seq = 0
        engine.resetBookkeepingCursorOnly()
        await tick()
        XCTAssertNotNil(host.meeting(a.id))
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Alpha")
    }

    func testReconcileAppliesNewerRemoteAndKeepsNewerLocal() async throws {
        let a = finished("Alpha")
        let b = finished("Beta", start: 1_790_000_700)
        await tick()
        transport.remoteEdit(a.id, updatedAt: clock.addingTimeInterval(100)) { $0["title"] = "Alpha from the cloud" }
        transport.remoteEdit(b.id, updatedAt: clock.addingTimeInterval(5)) { $0["title"] = "Beta from the cloud" }
        clock = clock.addingTimeInterval(60)
        b.title = "Beta local newer"
        try host.context.save()
        engine.resetBookkeepingCursorOnly()
        await engine.sync(reason: "test")
        XCTAssertEqual(a.title, "Alpha from the cloud")
        XCTAssertEqual(b.title, "Beta local newer")
        XCTAssertEqual(transport.rows[b.id]?.document["title"] as? String, "Beta local newer")
    }

    // MARK: Gates

    func testPausedMakesNoCalls() async throws {
        finished("Alpha")
        host.pause = .privateMode
        await tick()
        XCTAssertTrue(transport.calls.isEmpty)
        XCTAssertEqual(engine.phase, .paused(.privateMode))
        host.pause = nil
        engine.refreshPause()
        XCTAssertEqual(engine.phase, .idle)
    }

    /// 3.10.0 SE1: what the user reads never contains a type name or an internal code.
    func testSyncFailuresUsePlainLinesNeverTypeNamesOrCodes() async throws {
        struct Unmapped: Error {}
        finished("Alpha")
        transport.failNextUnknown = Unmapped()
        await tick()
        XCTAssertEqual(engine.phase, .failed("Could not sync. Trying again."))
        XCTAssertNil(engine.lastError)
        for failure in [CloudSyncError.server(code: "url_error_-1005", status: 0), .server(code: "http_503", status: 503),
                        .signIn("server(code: \"weird\", status: 418)")] {
            await tick()
            XCTAssertEqual(engine.phase, .idle, "The next poll retries")
            transport.failNext = failure
            await tick()
            XCTAssertEqual(engine.phase, .failed("Could not sync. Trying again."), "A real server failure still shows a failure line")
            XCTAssertNil(engine.lastError)
        }
        XCTAssertTrue(engine.isRetryingAfterFailure, "A removal waiting on this pass reads as retrying")
        await tick()
        XCTAssertFalse(engine.isRetryingAfterFailure)
        transport.failNext = .signInDelayed
        await tick()
        XCTAssertEqual(engine.phase, .paused(.offline), "A locked key or a server fault while signing in waits like offline")
        await tick()
        transport.failNext = .signInUnusable
        await tick()
        guard case .failed(let line) = engine.phase else { return XCTFail("\(engine.phase)") }
        XCTAssertTrue(line.hasSuffix("can no longer sign in. Open Settings, Account to sign in again."), line)
        await tick()
        transport.failNext = .rateLimited
        await tick()
        XCTAssertEqual(engine.phase, .failed("Too many requests, trying again later"))
        let shown = engine.log.map { $0.title + " " + ($0.detail ?? "") }.joined(separator: "\n")
        for forbidden in ["Unmapped", "ServiceError", "url_error", "http_503", "weird", "\u{2014}", "&"] {
            XCTAssertFalse(shown.contains(forbidden), "\(forbidden) in the Cloud log:\n\(shown)")
        }
    }

    func testProRequiredPausesAndTellsTheHost() async throws {
        finished("Alpha")
        transport.tier = "free"
        await tick()
        XCTAssertEqual(engine.phase, .paused(.notPro))
        XCTAssertEqual(host.tierChanges, [false])
    }

    func testOfflineAndRevokedAreReportedNotFatal() async throws {
        finished("Alpha")
        transport.failNext = .offline
        await tick()
        XCTAssertEqual(engine.phase, .paused(.offline))
        await tick()
        XCTAssertEqual(engine.phase, .idle)
        transport.failNext = .server(code: "http_401", status: 401)
        await tick()
        if case .failed = engine.phase {} else { XCTFail("a transient 401 is reported, not sticky: \(engine.phase)") }
        await tick()
        XCTAssertEqual(engine.phase, .idle)
        transport.failNext = .revoked
        await tick()
        XCTAssertEqual(engine.phase, .paused(.deviceRemoved))
        await tick()
        XCTAssertEqual(engine.phase, .paused(.deviceRemoved), "stays paused until bookkeeping is reset")
        engine.resetBookkeeping()
        await settle()
        transport.failNext = .notEnrolled
        await tick()
        XCTAssertEqual(engine.phase, .paused(.notEnrolled))
    }

    func testResetBookkeepingForgetsTheCloudButKeepsMeetings() async throws {
        let a = finished("Alpha")
        host.userDelete(finished("Gone", start: 1_790_000_700))
        await tick()
        XCTAssertEqual(a.cloudRevision, 1)
        host.pause = .notEnrolled   // signed out: the reset must not kick a pass
        engine.resetBookkeeping()
        XCTAssertEqual(a.cloudRevision, 0)
        XCTAssertNil(a.syncFingerprint)
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 0)
        XCTAssertNotNil(host.meeting(a.id))
        XCTAssertEqual(engine.phase, .paused(.notEnrolled))
        host.pause = nil
        engine.refreshPause()   // gates open again: kicks a pass on its own
        await settle()
        XCTAssertEqual(a.cloudRevision, transport.rows[a.id]?.revision, "re-attached to whatever the cloud holds now")
        XCTAssertEqual(transport.rows[a.id]?.revision, 1, "identical content is re-attached through the manifest, not uploaded again")
        XCTAssertNotNil(a.syncFingerprint)
    }

    func testNewSaveDoesNotCancelAnUploadStartedByTheDebounce() async throws {
        let meeting = finished("Before edit")
        transport.respectsTaskCancellation = true
        transport.gate.holdNames = ["put"]
        defer { transport.gate.release() }
        engine.noteLocalChange()
        try await TestSupport.waitUntil { self.transport.gate.held > 0 }
        meeting.title = "After edit"
        try host.context.save()
        engine.noteLocalChange()
        // Let the replacement debounce request its pass while the first upload is held.
        try await Task.sleep(nanoseconds: 30_000_000)
        transport.gate.release()
        await settle()
        XCTAssertEqual(transport.rows[meeting.id]?.document["title"] as? String, "After edit")
        XCTAssertNil(engine.lastError)
        XCTAssertFalse(engine.log.contains { $0.kind == .error }, "a local edit must not cancel the preceding upload")
    }

    func testCancelledRequestRemainsPendingWithoutReportingFailureOrSuccess() async throws {
        let meeting = finished("Retry automatically")
        transport.cancelNext = true
        await engine.sync(reason: "test")
        XCTAssertNil(engine.lastSyncedAt)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertFalse(engine.log.contains { $0.kind == .error })
        await engine.sync(reason: "poll")
        XCTAssertNotNil(transport.rows[meeting.id])
        XCTAssertNotNil(engine.lastSyncedAt)
    }

    func testCancelledStatusReadDoesNotPublishACompletedCheck() async throws {
        finished("Uploaded")
        transport.respectsTaskCancellation = true
        transport.gate.holdNames = ["status"]
        defer { transport.gate.release() }
        let checking = Task { await self.engine.sync(reason: "test", refreshStatus: true) }
        try await TestSupport.waitUntil { self.transport.gate.held > 0 }
        checking.cancel()
        transport.gate.release()
        await checking.value
        XCTAssertNil(engine.lastSyncedAt)
        XCTAssertNil(engine.statusFetchedAt)
        XCTAssertNil(engine.lastError)
        XCTAssertEqual(engine.phase, .idle)
        await engine.sync(reason: "poll", refreshStatus: true)
        XCTAssertNotNil(engine.statusFetchedAt)
    }

    func testNoteLocalChangeDebouncesIntoOneSync() async throws {
        finished("Alpha")
        engine.noteLocalChange()
        engine.noteLocalChange()
        engine.noteLocalChange()
        try await Task.sleep(nanoseconds: 50_000_000)
        while case .pushing = engine.phase { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, 1)
    }
}

extension CloudSyncEngineTests {
    func testDeleteDuringTheFirstUploadLeavesATombstoneSoTheCloudCopyGoesToo() async throws {
        let a = finished("Alpha")
        let host = self.host!
        transport.onPut = { [weak transport] id in
            // The user deletes the meeting while its PUT is on the wire (cloudRevision still 0).
            if let meeting = host.meeting(id) { host.userDelete(meeting) }
            transport?.onPut = nil
        }
        await tick()
        XCTAssertNil(host.meeting(a.id))
        XCTAssertEqual(transport.rows[a.id]?.deleted, true, "the copy uploaded during the delete is tombstoned on the next pass")
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 0)
    }

    func testThePollOnlyScansAfterACommitAndEveryFifthTime() async throws {
        let a = finished("Alpha")
        await engine.sync(reason: "launch")
        let puts = transport.calls.filter { $0 == "put" }.count
        a.title = "Changed without a commit notice"
        try host.context.save()
        await engine.sync(reason: "poll")
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, puts, "a plain poll pulls without fingerprinting")
        engine.noteLocalChange()
        try await Task.sleep(nanoseconds: 30_000_000)
        while case .pushing = engine.phase { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Changed without a commit notice")
        a.title = "Changed again"
        try host.context.save()
        for _ in 0..<4 { await engine.sync(reason: "poll") }
        XCTAssertNotEqual(transport.rows[a.id]?.document["title"] as? String, "Changed again")
        await engine.sync(reason: "poll")
        XCTAssertEqual(transport.rows[a.id]?.document["title"] as? String, "Changed again", "the fifth poll runs a full scan")
    }

    func testPrivateModeMidBacklogStopsTheRemainingUploads() async throws {
        for i in 0..<5 { finished("Meeting \(i)", start: 1_790_000_000 + Double(i) * 1000) }
        let host = self.host!
        transport.onPut = { [weak transport] _ in
            host.pause = .privateMode
            transport?.onPut = nil
        }
        await tick()
        XCTAssertEqual(transport.rows.count, 1, "nothing else leaves the device once private mode is on")
        XCTAssertEqual(engine.phase, .paused(.privateMode))
    }

    func testDocumentsWithoutAnEndTimeAreIgnored() async throws {
        var doc = remoteDocument(title: "Still recording elsewhere", updatedAt: clock)
        doc["end_time"] = NSNull()
        let id = transport.seed(doc, updatedAt: clock)
        await tick()
        XCTAssertNil(host.meeting(id))
    }

    // MARK: Pass authority (R3, 2026-10-27)

    private func cursor(for account: String) -> Int { engine.defaults.integer(forKey: CloudSyncEngine.cursorKey(account)) }

    func testAnAccountSwitchDuringAPullDiscardsTheOldAccountsAnswer() async throws {
        _ = transport.seed(remoteDocument(title: "A1", updatedAt: clock), updatedAt: clock)
        await tick()
        XCTAssertEqual(host.allMeetings().map(\.title), ["A1"])
        let cursorA = cursor(for: "acct_test")
        XCTAssertGreaterThan(cursorA, 0)

        // A second meeting appears on A; its pull is held while the device switches to B.
        _ = transport.seed(remoteDocument(title: "A2", updatedAt: clock), updatedAt: clock)
        transport.gate.holdNames = ["changes"]
        let syncing = Task { await engine.sync(reason: "test") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        let transportB = FakeCloudTransport()
        host.cloudAccountID = "acct_b"
        engine.transport = transportB
        engine.resetBookkeeping()
        transport.gate.release()
        await syncing.value
        await settle()

        XCTAssertFalse(host.allMeetings().contains { $0.title == "A2" }, "A's page must not land under B")
        XCTAssertEqual(cursor(for: "acct_test"), cursorA, "A's cursor is not advanced by a stale pass")
        XCTAssertEqual(transportB.calls.first, "manifest", "B's own reconciliation ran after the stale pass left")
        XCTAssertGreaterThan(cursor(for: "acct_b"), 0, "B's cursor comes from B's manifest")
        if case .failed = engine.phase { XCTFail("a superseded pass is not a failure") }
        if case .paused = engine.phase { XCTFail("nor a pause") }
    }

    func testAStaleErrorAfterAToBToADoesNotPauseOrMarkTheDevice() async throws {
        _ = transport.seed(remoteDocument(title: "A1", updatedAt: clock), updatedAt: clock)
        await tick()
        for stale in [CloudSyncError.proRequired, .revoked] {
            transport.gate.holdNames = ["changes"]
            transport.failNext = stale
            let syncing = Task { await engine.sync(reason: "test") }
            try await TestSupport.waitUntil { self.transport.gate.held == 1 }
            // A to B and back to A while A's first request is outstanding.
            let transportB = FakeCloudTransport()
            host.cloudAccountID = "acct_b"; engine.transport = transportB; engine.resetBookkeeping()
            host.cloudAccountID = "acct_test"; engine.transport = transport; engine.resetBookkeeping()
            transport.gate.release()
            await syncing.value
            await settle()
            if case .paused(let reason) = engine.phase { XCTFail("the stale \(stale) paused the current account: \(reason)") }
            XCTAssertTrue(host.tierChanges.isEmpty, "no tier verdict from a stale answer")
            XCTAssertEqual(engine.phase, .idle)
        }
    }

    func testACredentialReplacementDuringAnUploadDoesNotMarkTheMeetingSyncedFromTheStaleAnswer() async throws {
        let meeting = finished("Local")
        transport.gate.holdNames = ["put"]
        let syncing = Task { await engine.sync(reason: "test") }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        // Same account, new credential (a key repair or a reauthentication): the pass loses its authority.
        engine.invalidatePasses(reason: "credential changed")
        transport.gate.release()
        transport.gate.holdNames = ["manifest"]
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        XCTAssertEqual(meeting.cloudRevision, 0, "old upload receipt must not commit before the replacement authority checks the server")
        XCTAssertNil(meeting.syncFingerprint)
        XCTAssertNil(engine.lastSyncedAt)
        XCTAssertFalse(engine.log.contains { $0.kind == .uploaded }, "the stale .ok was not applied as an upload")

        transport.gate.release()
        transport.gate.holdNames = ["batch"]
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        XCTAssertEqual(meeting.cloudRevision, 0, "even the new manifest must fetch the actual server document before confirming it")
        XCTAssertNil(meeting.syncFingerprint)
        transport.gate.release()
        await syncing.value
        await settle()

        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, 1, "a new-authority read can confirm the previously accepted server write without writing it twice")
        XCTAssertEqual(transport.calls.filter { $0 == "manifest" }.count, 2, "initial manifest plus replacement-authority reconciliation")
        XCTAssertEqual(transport.calls.filter { $0.hasPrefix("batch:") }.count, 1)
        XCTAssertEqual(meeting.cloudRevision, 1, "settled only after fetching the cloud document under replacement authority")
        XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting))
    }

    func testAStaleStatusAnswerIsNotKept() async throws {
        _ = transport.seed(remoteDocument(title: "A1", updatedAt: clock), updatedAt: clock)
        await tick()
        transport.gate.holdNames = ["status"]
        let syncing = Task { await engine.sync(reason: "test", refreshStatus: true) }
        try await TestSupport.waitUntil { self.transport.gate.held == 1 }
        let transportB = FakeCloudTransport()
        _ = transportB.seed(remoteDocument(title: "B1", updatedAt: clock), updatedAt: clock)
        _ = transportB.seed(remoteDocument(title: "B2", updatedAt: clock), updatedAt: clock)
        host.cloudAccountID = "acct_b"; engine.transport = transportB; engine.resetBookkeeping()
        transport.gate.release()
        await syncing.value
        await settle()
        // B holds its two meetings plus A1, which the reset made local and B's pass uploaded.
        XCTAssertEqual(engine.status?.meetingCount, 3, "the status shown is B's own, never A's stale answer")
    }
}


// MARK: - AppState wiring

@MainActor
final class CloudSyncAppStateTests: XCTestCase {
    func testSelectedFinishedMeetingHasDifferentUploadAndIncomingProtection() throws {
        let state = AppState()
        let meeting = Meeting(title: "Stopped", startTime: Date(), endTime: Date())
        state.currentMeeting = meeting
        state.isRecording = false
        state.isStartingMeeting = false
        state.isResumingRecording = false
        XCTAssertNil(state.cloudUploadProtectedMeetingID)
        XCTAssertTrue(state.cloudProtectsIncoming(meeting.id))
        for phase in 0..<3 {
            state.isRecording = phase == 0
            state.isStartingMeeting = phase == 1
            state.isResumingRecording = phase == 2
            XCTAssertEqual(state.cloudUploadProtectedMeetingID, meeting.id)
        }
        state.isRecording = false
        state.isStartingMeeting = false
        state.isResumingRecording = false
        state.currentMeeting = nil
        XCTAssertFalse(state.cloudProtectsIncoming(meeting.id))
    }

    func testTitleRulesAreLiteralAndPrivateModeWins() {
        let rules = ["  ", " therapy ", "[private]"]
        XCTAssertEqual(CloudExclusionPolicy.matchingRule(title: "THERAPY appointment", rules: rules), "therapy")
        XCTAssertNil(CloudExclusionPolicy.matchingRule(title: "private sale", rules: rules))
        XCTAssertNil(CloudExclusionPolicy.matchingRule(title: nil, rules: rules))
        XCTAssertTrue(CloudExclusionPolicy.excluded(privateMode: true, title: nil, rules: []))
        XCTAssertFalse(CloudExclusionPolicy.excluded(privateMode: false, title: nil, rules: rules))
    }

    func testRuleEditorTrimsRejectsDuplicatesAndShowsWhySaveIsUnavailable() {
        let key = "cloud.exclusionTitleRules"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let state = AppState()
        state.cloudExclusionRules = []
        XCTAssertNotNil(CloudRuleValidation.problem("  ", existing: []))
        XCTAssertTrue(state.addCloudExclusionRule("  Therapy  "))
        XCTAssertEqual(state.cloudExclusionRules, ["Therapy"])
        XCTAssertFalse(state.addCloudExclusionRule("therapy"))
        XCTAssertEqual(CloudRuleValidation.problem("therapy", existing: state.cloudExclusionRules), "That rule already exists.")
        XCTAssertFalse(state.addCloudExclusionRule(String(repeating: "x", count: 121)))
        XCTAssertNotNil(CloudRuleValidation.problem("new", existing: (0..<30).map(String.init)))
    }

    func testToolbarTogglePersistsAndOverridesLateRulesWithoutChangingOtherMeetings() throws {
        let keys = ["privateMode", "cloud.exclusionTitleRules", "cloudSyncEnabled"]
        let previous = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in previous { UserDefaults.standard.set(value, forKey: key) } }
        let container = try TestSupport.makeInMemoryContainer()
        let state = AppState()
        state.modelContext = container.mainContext
        state.privateModeEnabled = false
        state.cloudSyncEnabled = false
        state.cloudExclusionRules = ["therapy"]
        let meeting = Meeting(title: "Current")
        let ordinary = Meeting(title: "Other")
        container.mainContext.insert(meeting); container.mainContext.insert(ordinary)
        state.currentMeeting = meeting
        state.isRecording = true
        state.toggleMeetingCloudStorage(meeting)
        XCTAssertTrue(meeting.syncExcluded)
        XCTAssertFalse(ordinary.syncExcluded)
        XCTAssertEqual(state.meetingCloudFeedback?.message, "This meeting won't be synced to your cloud.")
        state.toggleMeetingCloudStorage(meeting)
        XCTAssertFalse(meeting.syncExcluded)
        XCTAssertTrue(meeting.cloudRestoreRequested)
        XCTAssertEqual(state.meetingCloudFeedback?.message, MeetingCloudPrivacyPresentation.uploadStatus(pause: .off))
        state.selectedCalendarEvent = try JSONDecoder().decode(MinitiAPIService.CalendarEvent.self,
            from: Data(#"{"id":"therapy-test","title":"Therapy session","start":"2026-10-29T09:00:00Z","end":"2026-10-29T09:30:00Z","attendees":[]}"#.utf8))
        XCTAssertFalse(meeting.syncExcluded, "The explicit toolbar choice wins over a late calendar rule")
        state.privateModeEnabled = true
        meeting.syncExcluded = true
        state.toggleMeetingCloudStorage(meeting)
        XCTAssertTrue(meeting.syncExcluded, "A running private recording cannot be opted into cloud")
        state.isRecording = false; state.currentMeeting = nil
    }

    func testSavedToolbarToggleQueuesDeletionAndNeverClaimsItAlreadyFinished() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let state = AppState()
        state.modelContext = container.mainContext
        let meeting = Meeting(title: "Saved", startTime: Date(), endTime: Date())
        meeting.cloudRevision = 3
        container.mainContext.insert(meeting)
        state.toggleMeetingCloudStorage(meeting)
        XCTAssertTrue(meeting.syncExcluded)
        XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<MeetingTombstone>()).first?.cloudRevision, 3)
        XCTAssertTrue(state.meetingCloudFeedback?.message.contains("removal is pending") == true)
        state.toggleMeetingCloudStorage(meeting)
        XCTAssertFalse(meeting.syncExcluded)
        XCTAssertTrue(meeting.cloudRestoreRequested)
    }

    func testRulesLatchBeforeCaptureAndLateAssociationOnlyAddsExclusionWithoutAnOverride() throws {
        let keys = ["appMode", "deepgramApiKey", "hasAcceptedTerms", "acceptedTermsVersion", "declinedTermsVersion", "privateMode", "cloud.exclusionTitleRules"]
        let previous = keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in previous { UserDefaults.standard.set(value, forKey: key) } }
        let state = AppState()
        state.appMode = .byok; state.deepgramApiKey = "test-only-no-transport"
        state.audioCaptureService = nil; state.deepgramService = nil
        state.privateModeEnabled = false; state.cloudExclusionRules = ["therapy"]
        let event = try JSONDecoder().decode(MinitiAPIService.CalendarEvent.self,
            from: Data(#"{"id":"therapy-test","title":"Therapy session","start":"2026-10-29T09:00:00Z","end":"2026-10-29T09:30:00Z","attendees":[]}"#.utf8))
        state.hasAcceptedTerms = true
        XCTAssertTrue(state.startMeetingFromEvent(event))
        XCTAssertTrue(try XCTUnwrap(state.currentMeeting).syncExcluded, "Rule applies before capture or first save")
        state.currentMeeting = nil
        state.isStartingMeeting = false // Finish the prior synthetic, capture-less start.
        XCTAssertTrue(state.startNewMeeting())
        XCTAssertFalse(try XCTUnwrap(state.currentMeeting).syncExcluded)
        state.isRecording = true; state.selectedCalendarEvent = event
        XCTAssertTrue(try XCTUnwrap(state.currentMeeting).syncExcluded)
        state.cloudExclusionRules = []; state.selectedCalendarEvent = nil
        XCTAssertTrue(try XCTUnwrap(state.currentMeeting).syncExcluded)
        state.isRecording = false; state.isStartingMeeting = false; state.currentMeeting = nil
    }

    func testPrivateModeSnapshotsTheSwitchAndPausesTheEngine() throws {
        let defaults = UserDefaults(suiteName: "CloudSyncAppStateTests-\(UUID().uuidString)")!
        let state = AppState()
        state.cloudSyncEnabled = true
        state.setPrivateMode(true, defaults: defaults)
        if state.privateModeAvailable {
            XCTAssertFalse(state.cloudSyncEnabled)
            XCTAssertEqual(state.cloudPauseReason, .off)
            state.setPrivateMode(false, defaults: defaults)
            XCTAssertTrue(state.cloudSyncEnabled, "the switch comes back with the other nine settings")
        } else {
            XCTAssertTrue(state.cloudSyncEnabled, "private mode is unavailable here, so nothing changes")
        }
        state.cloudSyncEnabled = false
    }

    func testAccountCloudSwitchDecisions() {
        typealias A = AppState.CloudAccountFlagAction
        func decide(local: Bool, pending: Bool? = nil, server: Bool?, version: Int = 1, applied: Int = 0, pro: Bool = true, privateMode: Bool = false) -> A {
            AppState.cloudAccountFlagAction(localOn: local, pending: pending, serverEnabled: server, serverVersion: version, appliedVersion: applied, isPro: pro, privateMode: privateMode)
        }
        // A choice the account has not confirmed wins over everything, including a newer server value.
        XCTAssertEqual(decide(local: true, pending: true, server: false, version: 9), .push(true))
        XCTAssertEqual(decide(local: false, pending: false, server: true, version: 9), .push(false))
        // Account never set (before 3.3.0, or new): an "on" device teaches it, an "off" device stays quiet.
        XCTAssertEqual(decide(local: true, server: nil, version: 0), .push(true))
        XCTAssertEqual(decide(local: false, server: nil, version: 0), .none)
        // Nothing new since the last applied version.
        XCTAssertEqual(decide(local: false, server: true, version: 3, applied: 3), .none)
        XCTAssertEqual(decide(local: false, server: false, version: 3, applied: 3), .none, "already agrees: no write and no change")
        XCTAssertEqual(decide(local: true, server: true, version: 3, applied: 3), .none)
        // On here, off on the account, nothing new and nothing pending: nobody owns that
        // state, so it heals to off. The opposite case stays as it is.
        XCTAssertEqual(decide(local: true, server: false, version: 3, applied: 3), .settleOff)
        // An answer older than what this device applied is stale: the user may have turned
        // cloud on and had it confirmed since. It changes nothing.
        XCTAssertEqual(decide(local: true, server: false, version: 2, applied: 5), .none)
        XCTAssertEqual(decide(local: true, server: false, version: 7, applied: 8), .none)
        XCTAssertEqual(decide(local: true, pending: true, server: false, version: 3, applied: 3), .push(true), "a pending offline choice still wins")
        XCTAssertEqual(decide(local: false, server: true, version: 3, applied: 3, pro: false), .none, "a free device waits")
        // Another device flipped it: follow. Off always applies; on waits for Pro and the end of private mode.
        XCTAssertEqual(decide(local: true, server: false, version: 4, applied: 3), .follow(false))
        XCTAssertEqual(decide(local: false, server: true, version: 4, applied: 3), .follow(true))
        XCTAssertEqual(decide(local: false, server: true, version: 4, applied: 3, pro: false), .none, "not Pro: wait, version stays unapplied")
        XCTAssertEqual(decide(local: false, server: true, version: 4, applied: 3, privateMode: true), .none, "private mode: wait")
        XCTAssertEqual(decide(local: true, server: false, version: 4, applied: 3, privateMode: true), .follow(false), "off applies even under private mode")
        // Same state, newer version: just remember it.
        XCTAssertEqual(decide(local: true, server: true, version: 4, applied: 3), .acknowledge)
        XCTAssertEqual(decide(local: false, server: false, version: 4, applied: 3), .acknowledge)
    }

    func testPauseReasonOrderAndKeepOffTheCloud() throws {
        let container = try TestSupport.makeInMemoryContainer()
        let context = ModelContext(container)
        let state = AppState()
        state.modelContext = context
        state.cloudSyncEnabled = false
        XCTAssertEqual(state.cloudPauseReason, .off)
        state.cloudSyncEnabled = true
        state.appMode = .byok
        XCTAssertEqual(state.cloudPauseReason, .notManaged)
        state.appMode = .managed
        // The test host shares the Mac's own Keychain, so it may be enrolled; either way the gate
        // after mode is enrollment, then tier, and never nil without Pro.
        XCTAssertTrue([.notEnrolled, .notPro].contains(state.cloudPauseReason), "\(String(describing: state.cloudPauseReason))")

        let meeting = Meeting(title: "Synced once", startTime: Date(), endTime: Date())
        meeting.cloudRevision = 3
        meeting.syncFingerprint = "abc"
        context.insert(meeting)
        try context.save()
        state.setMeetingExcludedFromCloud(meeting, excluded: true)
        XCTAssertTrue(meeting.syncExcluded)
        XCTAssertEqual(meeting.cloudRevision, 0)
        XCTAssertNil(meeting.syncFingerprint)
        let tombstones = try context.fetch(FetchDescriptor<MeetingTombstone>())
        XCTAssertEqual(tombstones.map(\.id), [meeting.id], "the cloud copy is removed through a tombstone")
        XCTAssertEqual(tombstones.first?.cloudRevision, 3)
        state.setMeetingExcludedFromCloud(meeting, excluded: false)
        XCTAssertFalse(meeting.syncExcluded)
        XCTAssertTrue(try context.fetch(FetchDescriptor<MeetingTombstone>()).isEmpty)

        // A user delete of a never-synced meeting leaves a tombstone only while the switch is on.
        let fresh = Meeting(title: "Never uploaded", startTime: Date(), endTime: Date())
        context.insert(fresh)
        try context.save()
        state.noteMeetingDeleted(fresh)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MeetingTombstone>()).count, 1)
        state.cloudSyncEnabled = false
    }
}


@MainActor
final class CloudPrivacyAvailabilityTests: XCTestCase {
    func testFinishedNeverSyncedMeetingDoesNotInventARemovalWhileCloudIsOffOrBYOK() throws {
        let previous = UserDefaults.standard.object(forKey: "appMode")
        let cloudBefore = UserDefaults.standard.object(forKey: "cloudSyncEnabled")
        defer {
            UserDefaults.standard.set(previous, forKey: "appMode")
            UserDefaults.standard.set(cloudBefore, forKey: "cloudSyncEnabled")
        }
        let container = try TestSupport.makeInMemoryContainer()
        let state = AppState(); state.modelContext = container.mainContext
        let meeting = Meeting(title: "Never on cloud", startTime: Date(), endTime: Date())
        container.mainContext.insert(meeting); try container.mainContext.save()
        for mode in [AppMode.managed, .byok] {
            state.appMode = mode; state.cloudSyncEnabled = false
            state.toggleMeetingCloudStorage(meeting)
            XCTAssertTrue(meeting.syncExcluded)
            XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<MeetingTombstone>()).isEmpty)
            XCTAssertEqual(state.meetingCloudFeedback?.message, "This meeting won't be synced to your cloud.")
            state.toggleMeetingCloudStorage(meeting)
            XCTAssertFalse(meeting.syncExcluded)
            XCTAssertEqual(state.meetingCloudFeedback?.message, MeetingCloudPrivacyPresentation.uploadStatus(pause: .off))
        }
    }

    func testRemovalCopyExplainsAutomaticRetryAndSettingsThatNeedAction() {
        XCTAssertEqual(MeetingCloudPrivacyPresentation.removalStatus(pause: nil, retrying: false), "Removing the cloud copy automatically. This meeting stays on this device.")
        XCTAssertTrue(MeetingCloudPrivacyPresentation.removalStatus(pause: nil, retrying: true).contains("automatically"))
        XCTAssertTrue(MeetingCloudPrivacyPresentation.removalStatus(pause: .offline, retrying: false).contains("automatically"))
        XCTAssertTrue(MeetingCloudPrivacyPresentation.removalStatus(pause: .off, retrying: false).contains("Turn on cloud sync"))
        XCTAssertTrue(MeetingCloudPrivacyPresentation.removalStatus(pause: .notEnrolled, retrying: false).contains("Sign in"))
        XCTAssertTrue(MeetingCloudPrivacyPresentation.removalStatus(pause: .privateMode, retrying: false).contains("when private mode is off"))
    }

    func testRemovalProtectionSurvivesCloudBeingDisabledDuringAnUpload() {
        XCTAssertFalse(MeetingCloudPrivacyPresentation.needsRemoval(knownCopy: false, uploadInFlight: false, canSync: false, finished: true))
        XCTAssertTrue(MeetingCloudPrivacyPresentation.needsRemoval(knownCopy: false, uploadInFlight: true, canSync: false, finished: true))
        XCTAssertTrue(MeetingCloudPrivacyPresentation.needsRemoval(knownCopy: true, uploadInFlight: false, canSync: false, finished: true))
        XCTAssertEqual(MeetingCloudPrivacyPresentation.uploadStatus(pause: .notManaged), "This meeting can sync with a managed Pro account.")
        XCTAssertEqual(MeetingCloudPrivacyPresentation.uploadStatus(pause: .notPro), "This meeting can sync when this account has Pro.")
        XCTAssertEqual(MeetingCloudPrivacyPresentation.uploadStatus(pause: nil), "Waiting to put on the cloud")
    }
}

/// 3.10.0 SM1: several devices on one account, against a transport that stores documents
/// the way the server does. Before SM1.2 the merge compared a local-form hash with a
/// server-form hash, so untouched content looked edited.
@MainActor
final class SyncMergeFormTests: XCTestCase {
    @MainActor private final class Device {
        let host: TestCloudHost
        let engine = CloudSyncEngine()
        /// Pass an existing host and defaults for a relaunch: the store and the cursor
        /// survive, the engine's in-memory state does not.
        init(_ transport: FakeCloudTransport, clock: @escaping () -> Date, host existing: TestCloudHost? = nil, defaults: UserDefaults? = nil) throws {
            host = try existing ?? TestCloudHost()
            engine.host = host; engine.transport = transport
            engine.defaults = defaults ?? UserDefaults(suiteName: "SyncMergeFormTests-\(UUID().uuidString)")!
            engine.sleep = { _ in }
            engine.now = clock
        }
    }

    private var transport: FakeCloudTransport!
    private var clock = Date(timeIntervalSince1970: 1_790_100_000)
    private var puts: Int { transport.calls.filter { $0 == "put" }.count }

    override func setUp() async throws {
        transport = FakeCloudTransport()
        transport.appliesServerDocumentRules = true
    }

    private func device() throws -> Device { try Device(transport, clock: { [unowned self] in self.clock }) }

    private func sync(_ device: Device, passes: Int = 2) async {
        for _ in 0..<passes {
            clock = clock.addingTimeInterval(10)
            for _ in 0..<400 where device.engine.isRunning { try? await Task.sleep(nanoseconds: 5_000_000) }
            await device.engine.sync(reason: "test")
        }
    }

    private func record(on device: Device, title: String = "Planning call") -> UUID {
        let meeting = Meeting(title: title, startTime: Date(timeIntervalSince1970: 1_790_000_000), endTime: Date(timeIntervalSince1970: 1_790_000_600))
        meeting.segments.append(TranscriptSegment(text: "Hello", speaker: 0, timestamp: 0, isFinal: true))
        device.host.context.insert(meeting)
        try? device.host.context.save()
        return meeting.id
    }

    private func move(_ id: UUID, on device: Device, to folder: UUID) {
        guard let meeting = device.host.meeting(id) else { return XCTFail("missing meeting") }
        MeetingSyncDocument.prepareFolderEdit(meeting)
        meeting.folderID = folder; meeting.folderManual = true
        try? device.host.context.save()
    }

    /// Two devices share one meeting, and B has merged it once (a folder change from A).
    private func pairWithOneMerge() async throws -> (a: Device, b: Device, id: UUID) {
        let a = try device(), b = try device()
        let id = record(on: a)
        await sync(a); await sync(b)
        XCTAssertNotNil(b.host.meeting(id))
        move(id, on: a, to: UUID())
        await sync(a); await sync(b)
        XCTAssertEqual(b.host.meeting(id)?.folderID, a.host.meeting(id)?.folderID)
        return (a, b, id)
    }

    /// (a) A device that downloads two folder-only changes in a row uploads nothing.
    func testFolderOnlyChangesFromAnotherDeviceNeverCauseAnUpload() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        let before = puts
        let folder = UUID()
        move(id, on: a, to: folder)
        await sync(a)
        XCTAssertEqual(puts, before + 1, "A uploads its own folder change")
        await sync(b); await sync(b)
        XCTAssertEqual(b.host.meeting(id)?.folderID, folder)
        XCTAssertEqual(puts, before + 1, "B only downloads: its content never changed")
        await sync(a); await sync(b)
        XCTAssertEqual(puts, before + 1, "And nothing echoes back")
    }

    /// (b) Three devices after one folder change, each seeing every revision separately.
    func testThreeDevicesSettleAfterOneFolderChange() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        let c = try device()
        await sync(c)
        let before = puts
        let folder = UUID()
        move(id, on: a, to: folder)
        await sync(a, passes: 1)
        var rounds = 0
        var last = puts
        repeat {
            rounds += 1
            last = puts
            for device in [b, c, a] { await sync(device, passes: 1) }
        } while puts != last && rounds < 20
        XCTAssertLessThan(rounds, 20, "Did not settle in 20 rounds")
        XCTAssertEqual(puts - before, 1, "Exactly one upload: the original change")
        for device in [a, b, c] { XCTAssertEqual(device.host.meeting(id)?.folderID, folder) }
    }

    /// (c) A edits content; before B downloads it, B makes a later folder move. The result
    /// is A's content with B's folder, on both devices.
    func testALaterFolderMoveNeverReplacesAnotherDevicesNewerContent() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        a.host.meeting(id)?.notes = "A's new notes"
        try a.host.context.save()
        await sync(a)
        let folder = UUID()
        move(id, on: b, to: folder)
        await sync(b); await sync(a); await sync(b)
        for device in [a, b] {
            XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes")
            XCTAssertEqual(device.host.meeting(id)?.folderID, folder)
        }
    }

    /// (d) A edits content but has not uploaded; another device uploads a later folder-only
    /// change first. A's refused upload must not discard A's own edit.
    func testARefusedUploadKeepsTheDevicesOwnNewerContent() async throws {
        let a = try device(), b = try device()
        let id = record(on: a)
        await sync(a); await sync(b)
        a.host.meeting(id)?.notes = "A's new notes"
        try a.host.context.save()
        // A notices its edit (and stamps it) but cannot reach the server yet.
        transport.failNext = .offline
        await sync(a, passes: 1)
        XCTAssertEqual(transport.rows[id]?.revision, 1)
        let folder = UUID()
        move(id, on: b, to: folder)
        await sync(b)
        await sync(a); await sync(b); await sync(a)
        for device in [a, b] {
            XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes")
            XCTAssertEqual(device.host.meeting(id)?.folderID, folder)
        }
    }

    // MARK: Server-side fill (SM1.5)

    /// The backend could serve explicit nulls for the two external keys (evaluated for 3.8.0 and
    /// 3.9.0 devices and rejected, see scripts/sync-fill-eval). Whatever the server sends, a 3.10.0
    /// device must behave the same: with the nulls, without them, and when the form changes
    /// between two syncs, including while it has an edit it could not upload yet.
    func testServedExplicitNullsChangeNothingForACurrentDevice() async throws {
        // Turned on after the baselines were made without it.
        let (a, b, id) = try await pairWithOneMerge()
        let c = try device(); await sync(c)
        transport.servesExplicitExternalNulls = true
        var before = puts
        for device in [a, b, c] { await sync(device) }
        XCTAssertEqual(puts, before, "turning it on uploads nothing")
        let folder = UUID()
        move(id, on: a, to: folder)
        await sync(a, passes: 1)
        var rounds = 0, last = puts
        repeat { rounds += 1; last = puts; for device in [b, c, a] { await sync(device, passes: 1) } } while puts != last && rounds < 20
        XCTAssertEqual(puts - before, 1, "one upload, the change itself")
        // Consequence 2 and consequence 3 with the fill on.
        a.host.meeting(id)?.notes = "A's new notes"
        try a.host.context.save()
        await sync(a)
        let later = UUID()
        move(id, on: b, to: later)
        await sync(b); await sync(a); await sync(b); await sync(c)
        for device in [a, b, c] {
            XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes")
            XCTAssertEqual(device.host.meeting(id)?.folderID, later)
        }
        c.host.meeting(id)?.notes = "C's newer notes"
        try c.host.context.save()
        transport.failNext = .offline
        await sync(c, passes: 1)
        let last2 = UUID()
        move(id, on: a, to: last2)
        await sync(a); await sync(c); await sync(a); await sync(b)
        for device in [a, b, c] {
            XCTAssertEqual(device.host.meeting(id)?.notes, "C's newer notes")
            XCTAssertEqual(device.host.meeting(id)?.folderID, last2)
        }
        // Turned off again (a rollback): nothing by itself, and then real documents in the unfilled
        // form are merged, by download and by a refused upload.
        transport.servesExplicitExternalNulls = false
        before = puts
        for device in [a, b, c] { await sync(device) }
        XCTAssertEqual(puts, before)
        for (index, formAfter) in [true, false].enumerated() {
            // B has an edit it cannot send; the served form changes; A's later folder move lands first.
            transport.servesExplicitExternalNulls = !formAfter
            for device in [a, b, c] { await sync(device) }
            b.host.meeting(id)?.notes = "B's pending notes \(index)"
            try b.host.context.save()
            transport.failNext = .offline
            await sync(b, passes: 1)
            transport.servesExplicitExternalNulls = formAfter
            let moved = UUID()
            move(id, on: a, to: moved)
            await sync(a)
            await sync(b); await sync(a); await sync(c)
            for device in [a, b, c] {
                XCTAssertEqual(device.host.meeting(id)?.notes, "B's pending notes \(index)", "form changed to \(formAfter ? "filled" : "absent") while the edit was pending")
                XCTAssertEqual(device.host.meeting(id)?.folderID, moved)
            }
        }
        let settled = puts
        for device in [a, b, c] { await sync(device) }
        XCTAssertEqual(puts, settled)
        for device in [a, b, c] { XCTAssertEqual(device.engine.unchangedUploadCount, 0) }
        // A document with one real external value and the other absent or null is one content.
        var one = transport.rows[id]?.document ?? [:]
        one["external_source"] = "granola"
        var oneFilled = one
        oneFilled["external_id"] = NSNull()
        XCTAssertEqual(MeetingSyncDocument.contentFingerprint(document: oneFilled), MeetingSyncDocument.contentFingerprint(document: one))
        // The filled form has the same content identity as both existing forms.
        guard let stored = transport.rows[id]?.document else { return XCTFail("missing row") }
        var filled = stored
        filled["external_source"] = NSNull(); filled["external_id"] = NSNull()
        XCTAssertEqual(MeetingSyncDocument.contentFingerprint(document: filled), MeetingSyncDocument.contentFingerprint(document: stored))
    }

    // MARK: Mixed versions (SM1.4)

    /// What a 3.8.0 or 3.9.0 device does when a folder-only change reaches it (its code is
    /// unchanged and cannot be run here): it uploads the same document again with a later
    /// timestamp. Sent straight through the transport, as that device would.
    private func olderDeviceReuploads(_ id: UUID, editing edit: ((inout [String: Any]) -> Void)? = nil) async throws {
        guard let row = transport.rows[id] else { return XCTFail("missing cloud row") }
        clock = clock.addingTimeInterval(10)
        var document = row.document
        document["updated_at"] = ISO8601DateFormatter().string(from: clock)
        // The older device sends its local form: both external keys present and null.
        if document["external_source"] == nil { document["external_source"] = NSNull() }
        if document["external_id"] == nil { document["external_id"] = NSNull() }
        edit?(&document)
        let result = try await transport.putMeeting(id: id, baseRevision: row.revision,
            document: JSONSerialization.data(withJSONObject: document), restoreDeleted: false)
        guard case .ok = result else { return XCTFail("the older device's upload was refused") }
    }

    /// One device of each version: a folder change costs at most two uploads and then stops. The
    /// 3.10.0 device never answers the older device's re-upload with one of its own.
    func testAnOlderDevicesReuploadIsNeverAnsweredWithAnotherUpload() async throws {
        let new = try device()
        let id = record(on: new)
        await sync(new)
        let before = puts
        let folder = UUID()
        move(id, on: new, to: folder)
        await sync(new)
        XCTAssertEqual(puts, before + 1, "the folder change itself")
        try await olderDeviceReuploads(id)
        XCTAssertEqual(puts, before + 2, "the older device's echo")
        for _ in 0..<5 { await sync(new) }
        XCTAssertEqual(puts, before + 2, "and it stops: the 3.10.0 device only downloads")
        XCTAssertEqual(new.host.meeting(id)?.folderID, folder)
        XCTAssertEqual(new.engine.unchangedUploadCount, 0)
        // The same when the change starts on the older device and it then echoes again.
        try await olderDeviceReuploads(id) { $0["folder_id"] = UUID().uuidString; $0["folder_manual"] = true }
        await sync(new)
        try await olderDeviceReuploads(id)
        for _ in 0..<5 { await sync(new) }
        XCTAssertEqual(puts, before + 4, "two more, both from the older device")
        XCTAssertEqual(new.engine.unchangedUploadCount, 0)
    }

    /// The 3.10.0 device edits content. Before its upload lands, the older device re-uploads the
    /// old content with a later timestamp. The 3.10.0 device must keep its own newer edit.
    func testAnOlderDevicesReuploadNeverDiscardsThisDevicesNewerEdit() async throws {
        let new = try device()
        let id = record(on: new)
        await sync(new)
        new.host.meeting(id)?.notes = "written on the 3.10.0 device"
        try new.host.context.save()
        transport.failNext = .offline
        await sync(new, passes: 1) // The edit is stamped but cannot be sent yet.
        try await olderDeviceReuploads(id)
        for _ in 0..<3 { await sync(new) }
        XCTAssertEqual(new.host.meeting(id)?.notes, "written on the 3.10.0 device")
        XCTAssertEqual(transport.rows[id]?.document["notes"] as? String, "written on the 3.10.0 device", "and it reaches the cloud")
        let settled = puts
        for _ in 0..<3 { await sync(new) }
        XCTAssertEqual(puts, settled)
    }

    /// Two 3.10.0 devices never send an upload that changes nothing; the count sees one when it happens.
    func testTheNoChangeUploadCountIsZeroBetweenTwoCurrentDevicesAndSeesARealOne() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        move(id, on: a, to: UUID())
        await sync(a); await sync(b)
        b.host.meeting(id)?.notes = "B's notes"
        try b.host.context.save()
        await sync(b); await sync(a); await sync(b)
        XCTAssertEqual(a.engine.unchangedUploadCount, 0)
        XCTAssertEqual(b.engine.unchangedUploadCount, 0)
        // Force the situation the count exists for: a meeting marked for upload with nothing changed.
        a.host.meeting(id)?.syncFingerprint = "stale"
        try a.host.context.save()
        let before = puts
        await sync(a)
        XCTAssertEqual(puts, before + 1)
        XCTAssertEqual(a.engine.unchangedUploadCount, 1)
        XCTAssertEqual(DiagnosticTimeline.sanitize(["outcome": "success", "unchanged_uploads": "1"])["unchanged_uploads"], "1")
    }

    /// The documented limit, and that it converges: an older device that merged the meeting before
    /// keeps stale content, makes a later folder move, and replaces the 3.10.0 device's newer edit.
    /// The 3.10.0 device takes that copy (it cannot tell it from a real edit), sends nothing in
    /// answer, and both ends stay the same from then on.
    func testAnOlderDeviceReplacingANewerEditIsAcceptedOnceAndThenEverythingStops() async throws {
        let new = try device()
        let id = record(on: new)
        await sync(new)
        let stale = transport.rows[id]?.document["notes"] ?? NSNull() // What the older device still holds.
        new.host.meeting(id)?.notes = "newer notes from the 3.10.0 device"
        try new.host.context.save()
        await sync(new)
        XCTAssertEqual(transport.rows[id]?.document["notes"] as? String, "newer notes from the 3.10.0 device")
        // The older device: later folder move, its stale notes, the revision it just downloaded.
        let folder = UUID()
        try await olderDeviceReuploads(id) {
            $0["notes"] = stale; $0["folder_id"] = folder.uuidString.lowercased(); $0["folder_manual"] = true
        }
        let before = puts
        for _ in 0..<5 { await sync(new) }
        XCTAssertEqual(puts, before, "the 3.10.0 device does not answer")
        XCTAssertEqual(new.host.meeting(id)?.folderID, folder)
        XCTAssertEqual(new.host.meeting(id)?.notes ?? "", stale as? String ?? "", "the permitted loss: the older device's copy wins")
        XCTAssertEqual(transport.rows[id]?.document["notes"] as? String ?? "", stale as? String ?? "")
        XCTAssertEqual(new.engine.unchangedUploadCount, 0)
        // The older device echoes once more, as it does after any change it downloads. Still nothing.
        try await olderDeviceReuploads(id) { $0["notes"] = stale }
        for _ in 0..<5 { await sync(new) }
        XCTAssertEqual(puts, before + 1, "only the older device's echo")
        // A fresh edit on the 3.10.0 device still goes up and stays.
        new.host.meeting(id)?.notes = "written again"
        try new.host.context.save()
        await sync(new)
        XCTAssertEqual(transport.rows[id]?.document["notes"] as? String, "written again")
        XCTAssertEqual(new.engine.unchangedUploadCount, 0)
    }

    /// A meeting moved into a device-only folder is uploaded with no folder fields, which asks the
    /// server to keep the shared folder it has. Nothing changes there, and the count says so.
    func testAnUploadThatOnlyHidesADeviceOnlyFolderIsCountedAsChangingNothing() async throws {
        let a = try device()
        let id = record(on: a)
        let shared = UUID()
        await sync(a)
        move(id, on: a, to: shared)
        await sync(a)
        XCTAssertEqual(a.engine.unchangedUploadCount, 0)
        // The backend's rule: a document without folder fields keeps the stored folder.
        transport.reshapeStored = { document in
            if document["folder_id"] == nil { document["folder_id"] = shared.uuidString.lowercased(); document["folder_manual"] = true }
        }
        guard let meeting = a.host.meeting(id) else { return XCTFail("missing meeting") }
        MeetingSyncDocument.prepareFolderEdit(meeting)
        meeting.folderID = UUID(); meeting.folderLocalOnly = true
        try a.host.context.save()
        let before = puts
        await sync(a)
        XCTAssertEqual(puts, before + 1)
        XCTAssertEqual(transport.rows[id]?.document["folder_id"] as? String, shared.uuidString.lowercased(), "the cloud keeps the shared folder")
        XCTAssertEqual(a.engine.unchangedUploadCount, 1)
    }

    /// An accepted upload is counted even when its pass loses authority before the answer returns.
    func testAnAcceptedNoChangeUploadIsCountedWhenItsPassIsSuperseded() async throws {
        let a = try device()
        let id = record(on: a)
        await sync(a)
        a.host.meeting(id)?.syncFingerprint = "stale"
        try a.host.context.save()
        let engine = a.engine
        transport.onPut = { [weak transport] _ in
            transport?.onPut = nil
            engine.invalidatePasses(reason: "test")
        }
        let before = puts
        await sync(a, passes: 1)
        XCTAssertEqual(puts, before + 1, "the server accepted it")
        XCTAssertEqual(engine.unchangedUploadCount, 1)
    }

    /// Rewrites the stored baseline the way 3.9.0 left it: its own hash over the device's
    /// local document (after an upload) or over the server's copy (after a merge).
    private func leaveLegacyBaseline(_ id: UUID, on device: Device, fromServerCopy: Bool) {
        guard let meeting = device.host.meeting(id) else { return XCTFail("missing meeting") }
        let document = fromServerCopy ? (transport.rows[id]?.document ?? [:]) : MeetingSyncDocument.encode(meeting, segments: [])
        meeting.syncedContentFingerprint = MeetingSyncDocument.legacyContentFingerprint(document: document)
        try? device.host.context.save()
    }

    /// Upgrade from 3.9.0: baselines in both old forms, nothing dirty. The upgrade alone
    /// uploads nothing, and the next folder change from another device is only downloaded.
    func testUpgradeWithLegacyBaselinesUploadsNothingAndStaysClean() async throws {
        for (aFromServer, bFromServer) in [(false, true), (true, false), (false, false), (true, true)] {
            let (a, b, id) = try await pairWithOneMerge()
            leaveLegacyBaseline(id, on: a, fromServerCopy: aFromServer)
            leaveLegacyBaseline(id, on: b, fromServerCopy: bFromServer)
            let before = puts
            await sync(a); await sync(b)
            XCTAssertEqual(puts, before, "The upgrade alone uploads nothing")
            for device in [a, b] {
                let meeting = try XCTUnwrap(device.host.meeting(id))
                XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting), "Still clean")
                XCTAssertNil(meeting.syncStateRaw, "Not sent back to folder refresh")
            }
            let folder = UUID()
            move(id, on: a, to: folder)
            await sync(a); await sync(b); await sync(a); await sync(b)
            XCTAssertEqual(puts, before + 1, "Only A's own change is uploaded (\(aFromServer), \(bFromServer))")
            XCTAssertEqual(b.host.meeting(id)?.folderID, folder)
            XCTAssertEqual(b.host.meeting(id)?.syncedContentFingerprint?.hasPrefix(MeetingSyncDocument.contentFormPrefix), true,
                           "A merge replaces the old baseline with a current one")
        }
    }

    /// A meeting that is dirty at upgrade still merges exactly: A's content, B's folder.
    func testDirtyMeetingWithALegacyBaselineStillMergesExactly() async throws {
        for fromServer in [false, true] {
            let (a, b, id) = try await pairWithOneMerge()
            leaveLegacyBaseline(id, on: a, fromServerCopy: !fromServer)
            leaveLegacyBaseline(id, on: b, fromServerCopy: fromServer)
            a.host.meeting(id)?.notes = "A's new notes"
            try a.host.context.save()
            await sync(a)
            let folder = UUID()
            move(id, on: b, to: folder)
            await sync(b); await sync(a); await sync(b)
            for device in [a, b] {
                XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes", "legacy baseline from server copy: \(fromServer)")
                XCTAssertEqual(device.host.meeting(id)?.folderID, folder)
            }
        }
    }

    /// Local and server forms of one document have the same content identity, across the
    /// rules the server applies and the shapes another client may write; real differences
    /// still show.
    func testLocalAndServerFormsShareOneContentIdentity() async throws {
        let a = try device()
        let context = a.host.context
        let long = String(repeating: "e\u{301}", count: 600) // decomposed: two UTF-16 units each
        let cases: [(String, (Meeting) -> Void)] = [
            ("recorded", { _ in }),
            ("imported", { $0.externalSource = "granola"; $0.externalID = "  doc-\($0.id.uuidString)  "; $0.importedAt = Date(timeIntervalSince1970: 1_790_000_100) }),
            ("blank external id", { $0.externalSource = "granola"; $0.externalID = "   " }),
            ("long title", { $0.title = long }),
            ("empty language", { $0.language = "" }),
            ("unknown extra keys", { $0.syncExtraJSON = #"{"future_field":{"a":[1,2,null]},"other":null}"# }),
        ]
        // Another client's shape for the same content: optional keys left out, an empty
        // MEDDPICC object, no template, dates without fractional seconds.
        let plain = ISO8601DateFormatter()
        let otherClient: (inout [String: Any]) -> Void = { document in
            document.removeValue(forKey: "external_url")
            document["meddpicc"] = [String: Any]()
            document["template"] = NSNull()
            for key in ["insights_updated_at", "transcript_edited_at", "imported_at"] {
                if let date = MeetingSyncDocument.date(document[key]) { document[key] = plain.string(from: date) }
            }
        }
        for reshape in [false, true] {
            transport.reshapeStored = reshape ? otherClient : nil
            for (name, change) in cases {
                let label = "\(name), other client shape \(reshape)"
                let id = record(on: a, title: "Form \(name)")
                let meeting = try XCTUnwrap(a.host.meeting(id))
                change(meeting)
                try context.save()
                await sync(a)
                let local = MeetingSyncDocument.encode(meeting, segments: [])
                var stored = try XCTUnwrap(transport.rows[id]?.document, label)
                stored["segments"] = [[String: Any]]()
                let remote = try XCTUnwrap(MeetingSyncDocument.decode(stored), label)
                let current = MeetingSyncDocument.contentFingerprint(document: local)
                XCTAssertEqual(current, MeetingSyncDocument.contentFingerprint(remote: remote, in: context), label)
                // A 3.9.0 baseline, taken from the local document or from the server's copy.
                for baseline in [local, stored].map(MeetingSyncDocument.legacyContentFingerprint(document:)) {
                    XCTAssertTrue(MeetingSyncDocument.content(ofRemote: remote, matches: baseline, local: local, in: context), label)
                }
                XCTAssertTrue(MeetingSyncDocument.content(of: local, matches: MeetingSyncDocument.legacyContentFingerprint(document: local)), label)
                if !reshape, !["imported", "long title", "empty language"].contains(name) {
                    XCTAssertTrue(MeetingSyncDocument.content(of: local, matches: MeetingSyncDocument.legacyContentFingerprint(document: stored)), label)
                }
                var edited = stored; edited["notes"] = "changed"
                let editedRemote = try XCTUnwrap(MeetingSyncDocument.decode(edited))
                XCTAssertNotEqual(current, MeetingSyncDocument.contentFingerprint(remote: editedRemote, in: context), label)
                for baseline in [local, stored].map(MeetingSyncDocument.legacyContentFingerprint(document:)) {
                    XCTAssertFalse(MeetingSyncDocument.content(ofRemote: editedRemote, matches: baseline, local: local, in: context), label)
                }
                var retitled = stored; retitled["title"] = "Another title"
                XCTAssertFalse(MeetingSyncDocument.content(ofRemote: try XCTUnwrap(MeetingSyncDocument.decode(retitled)),
                                                           matches: MeetingSyncDocument.legacyContentFingerprint(document: local), local: local, in: context), label)
                var moved = stored; moved["folder_id"] = UUID().uuidString.lowercased(); moved["folder_manual"] = true
                XCTAssertEqual(current, MeetingSyncDocument.contentFingerprint(remote: try XCTUnwrap(MeetingSyncDocument.decode(moved)), in: context), "A folder is not content")
            }
        }
        XCTAssertFalse(MeetingSyncDocument.content(of: [:], matches: "legacy-content-unverified"))
    }

    /// Another client stores the same content in a different shape. After merging it, a
    /// later folder move still must not replace a newer edit (consequence 2).
    func testAnotherClientsDocumentShapeIsNotAnEdit() async throws {
        transport.reshapeStored = { document in
            document.removeValue(forKey: "external_url")
            document["meddpicc"] = [String: Any]()
            document["template"] = NSNull()
        }
        let (a, b, id) = try await pairWithOneMerge()
        let before = puts
        a.host.meeting(id)?.notes = "A's new notes"
        try a.host.context.save()
        await sync(a)
        let folder = UUID()
        move(id, on: b, to: folder)
        var trace: [String] = ["A edit \(puts - before)"]
        for (name, device) in [("b", b), ("a", a), ("b", b), ("a", a)] { await sync(device); trace.append("\(name) \(puts - before)") }
        for device in [a, b] {
            XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes")
            XCTAssertEqual(device.host.meeting(id)?.folderID, folder)
        }
        // A's edit, B's first attempt (refused, then merged) and B's move. Nothing after that.
        XCTAssertEqual(trace, ["A edit 1", "b 3", "a 3", "b 3", "a 3"])
    }

    /// A 3.9.0 baseline taken before the server cut the title, trimmed the external id or
    /// defaulted the language. The device's own offline edit must survive a later
    /// folder-only change from another device.
    func testLegacyBaselineOfANormalisedMeetingKeepsTheDevicesOwnEdit() async throws {
        let changes: [(String, (Meeting) -> Void)] = [
            ("long title", { $0.title = String(repeating: "x", count: 600) }),
            ("untrimmed external id", { $0.externalSource = "granola"; $0.externalID = "  doc-123  " }),
            ("empty language", { $0.language = "" }),
        ]
        for (name, change) in changes {
            let a = try device(), b = try device()
            let id = record(on: a, title: "Legacy \(name)")
            change(try XCTUnwrap(a.host.meeting(id)))
            try a.host.context.save()
            await sync(a); await sync(b)
            leaveLegacyBaseline(id, on: a, fromServerCopy: false)
            a.host.meeting(id)?.notes = "A's new notes"
            try a.host.context.save()
            transport.failNext = .offline
            await sync(a, passes: 1)
            let folder = UUID()
            move(id, on: b, to: folder)
            await sync(b)
            await sync(a); await sync(b); await sync(a)
            for device in [a, b] {
                XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes", name)
                XCTAssertEqual(device.host.meeting(id)?.folderID, folder, name)
            }
        }
    }

    /// Three devices upgraded from 3.9.0 with one local-form and two server-form baselines,
    /// the mix that could keep echoing. Each device sees each revision by itself.
    func testThreeUpgradedDevicesWithMixedBaselinesSettle() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        let c = try device()
        await sync(c)
        leaveLegacyBaseline(id, on: a, fromServerCopy: false)
        leaveLegacyBaseline(id, on: b, fromServerCopy: true)
        leaveLegacyBaseline(id, on: c, fromServerCopy: true)
        let before = puts
        let folder = UUID()
        move(id, on: a, to: folder)
        await sync(a, passes: 1)
        var rounds = 0, last = puts
        repeat {
            rounds += 1; last = puts
            for device in [c, b, a] { await sync(device, passes: 1) }
        } while puts != last && rounds < 20
        XCTAssertLessThan(rounds, 20, "Did not settle in 20 rounds")
        XCTAssertEqual(puts - before, 1, "Exactly one upload: the original change")
        for device in [a, b, c] { XCTAssertEqual(device.host.meeting(id)?.folderID, folder) }
    }

    /// After the upgrade's first pass, a 3.9.0 baseline is in the current form, so a later
    /// offline rename of a title the server had cut is still recognised as this device's edit.
    func testRenamingATitleTheServerCutSurvivesALaterFolderChangeElsewhere() async throws {
        let a = try device(), b = try device()
        let id = record(on: a, title: String(repeating: "x", count: 600))
        await sync(a); await sync(b)
        leaveLegacyBaseline(id, on: a, fromServerCopy: false)
        let before = puts
        await sync(a, passes: 1) // the first pass after upgrading
        XCTAssertEqual(puts, before, "Rewriting a baseline uploads nothing")
        XCTAssertEqual(a.host.meeting(id)?.syncedContentFingerprint?.hasPrefix(MeetingSyncDocument.contentFormPrefix), true)
        a.host.meeting(id)?.title = "Renamed by A"
        try a.host.context.save()
        transport.failNext = .offline
        await sync(a, passes: 1)
        let folder = UUID()
        move(id, on: b, to: folder)
        await sync(b)
        await sync(a); await sync(b); await sync(a)
        for device in [a, b] {
            XCTAssertEqual(device.host.meeting(id)?.title, "Renamed by A")
            XCTAssertEqual(device.host.meeting(id)?.folderID, folder)
        }
    }

    /// B's 3.9.0 baseline was taken from a copy in another client's shape, which none of
    /// B's own forms reproduces. B has not touched the content, so A's newer notes win
    /// even though B's folder move is later.
    func testAnOldBaselineInAnotherClientsShapeDoesNotMakeUntouchedContentWin() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        var sparse = try XCTUnwrap(transport.rows[id]?.document)
        sparse.removeValue(forKey: "external_url"); sparse["meddpicc"] = [String: Any](); sparse["template"] = NSNull()
        let meeting = try XCTUnwrap(b.host.meeting(id))
        meeting.syncedContentFingerprint = MeetingSyncDocument.legacyContentFingerprint(document: sparse)
        try b.host.context.save()
        XCTAssertNil(MeetingSyncDocument.currentContentBaseline(replacingLegacy: meeting), "No local form matches it")
        a.host.meeting(id)?.notes = "A's new notes"
        try a.host.context.save()
        await sync(a)
        let folder = UUID()
        move(id, on: b, to: folder)
        await sync(b); await sync(a); await sync(b)
        for device in [a, b] {
            XCTAssertEqual(device.host.meeting(id)?.notes, "A's new notes")
            XCTAssertEqual(device.host.meeting(id)?.folderID, folder)
        }
    }

    // MARK: SM1.3 download first when behind

    /// The 2026-11-14 shape: a Mac that stopped with folder edits pending comes back after
    /// another device filed the same meetings the same way. It downloads first and finds
    /// nothing left to send: no uploads and no refused uploads.
    func testADeviceThatIsBehindDownloadsFirstAndSendsNothingThatIsAlreadyThere() async throws {
        let a = try device(), b = try device()
        let ids = (0..<6).map { record(on: a, title: "Meeting \($0)") }
        await sync(a); await sync(b)
        let folder = UUID()
        // A files them, then stops before uploading.
        for id in ids { move(id, on: a, to: folder) }
        // B files the same meetings into the same folder and uploads.
        for id in ids { move(id, on: b, to: folder) }
        await sync(b)
        // A comes back much later: a new engine, as after a relaunch.
        clock = clock.addingTimeInterval(4 * 24 * 3600)
        let relaunched = try Device(transport, clock: { [unowned self] in self.clock }, host: a.host, defaults: a.engine.defaults)
        let before = puts
        await sync(relaunched)
        XCTAssertEqual(puts, before, "Nothing uploaded and nothing refused")
        for id in ids {
            let meeting = try XCTUnwrap(a.host.meeting(id))
            XCTAssertEqual(meeting.folderID, folder)
            XCTAssertEqual(meeting.syncFingerprint, MeetingSyncDocument.fingerprint(of: meeting), "Clean after the download")
        }
    }

    /// Downloading first never swallows a real local edit: it still uploads in the same pass.
    func testADeviceThatIsBehindStillUploadsAGenuinelyNewerEdit() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        let folder = UUID()
        move(id, on: b, to: folder)
        await sync(b)
        clock = clock.addingTimeInterval(3600)
        a.host.meeting(id)?.notes = "Written after waking"
        try a.host.context.save()
        let relaunched = try Device(transport, clock: { [unowned self] in self.clock }, host: a.host, defaults: a.engine.defaults)
        let before = puts
        await sync(relaunched, passes: 1)
        XCTAssertEqual(puts, before + 1, "One upload, accepted first time: the download came first")
        XCTAssertEqual(transport.rows[id]?.document["notes"] as? String, "Written after waking")
        XCTAssertEqual(a.host.meeting(id)?.folderID, folder, "B's folder was merged in, not overwritten")
        await sync(b)
        XCTAssertEqual(b.host.meeting(id)?.notes, "Written after waking")
    }

    /// An up-to-date device keeps today's order: upload, then download.
    func testAnUpToDateDeviceStillUploadsBeforeDownloading() async throws {
        let (a, _, id) = try await pairWithOneMerge()
        a.host.meeting(id)?.notes = "Edit while in step"
        try a.host.context.save()
        transport.calls = []
        await sync(a, passes: 1)
        let order = transport.calls.filter { $0 == "put" || $0.hasPrefix("changes") }
        XCTAssertTrue(order.contains { $0.hasPrefix("changes") }, "\(transport.calls)")
        XCTAssertEqual(order.first, "put", "\(transport.calls)")
    }

    /// A download that must wait for unsaved local changes (a recording in progress) does
    /// not hold finished meetings back.
    func testADeferredDownloadDoesNotHoldUploadsBack() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        move(id, on: b, to: UUID())
        await sync(b)
        clock = clock.addingTimeInterval(3600)
        a.host.meeting(id)?.notes = "Finished meeting edit"
        try a.host.context.save()
        let relaunched = try Device(transport, clock: { [unowned self] in self.clock }, host: a.host, defaults: a.engine.defaults)
        // Hold the download, then leave something unsaved in the store while it waits, as
        // live transcript rows are during a recording.
        transport.gate.holdNames = ["changes"]
        transport.calls = []
        let pass = Task { await relaunched.engine.sync(reason: "test") }
        for _ in 0..<400 where transport.gate.held == 0 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(transport.gate.held, 1, "The pass downloads first")
        XCTAssertFalse(transport.calls.contains("put"))
        a.host.context.insert(Meeting(title: "Live", startTime: clock))
        XCTAssertTrue(a.host.context.hasChanges)
        transport.gate.release()
        await pass.value
        XCTAssertTrue(transport.calls.contains("put"), "The deferred download did not stop the upload: \(transport.calls)")
        XCTAssertEqual(transport.rows[id]?.document["notes"] as? String, "Finished meeting edit")
    }

    /// A rejected upload (too large) stores the fingerprint of what it tried to send. That
    /// must not make the meeting look in step: its unsynced notes survive another
    /// device's folder change, also after the skip is lifted and the meeting is changed
    /// and changed back.
    func testARejectedUploadIsNotInStepAndKeepsItsEdit() async throws {
        for liftSkipFirst in [false, true] {
            let (a, b, id) = try await pairWithOneMerge()
            let meeting = try XCTUnwrap(a.host.meeting(id))
            meeting.notes = "Long unsynced notes"
            try a.host.context.save()
            transport.tooLargeNotes = ["Long unsynced notes"]
            await sync(a)
            XCTAssertEqual(meeting.syncStateRaw, "skipped_too_large")
            if liftSkipFirst {
                // Pin, let a scan notice (which lifts the skip) while offline, then unpin:
                // the content is again exactly what was rejected.
                meeting.isPinned.toggle()
                try a.host.context.save()
                transport.failNext = .offline
                await sync(a, passes: 1)
                XCTAssertNil(meeting.syncStateRaw)
                meeting.isPinned.toggle()
                try a.host.context.save()
            }
            let folder = UUID()
            let revision = try XCTUnwrap(transport.rows[id]?.revision)
            move(id, on: b, to: folder)
            await sync(b)
            XCTAssertEqual(transport.rows[id]?.revision, revision + 1, "B's folder change reached the server")
            XCTAssertEqual(transport.rows[id]?.document["folder_id"] as? String, folder.uuidString.lowercased())
            await sync(a)
            XCTAssertEqual(meeting.notes, "Long unsynced notes", "The rejected edit is still here (skip lifted first: \(liftSkipFirst))")
            XCTAssertEqual(meeting.folderID, folder, "And B's folder arrived")
            transport.tooLargeNotes = []
        }
        // A folder move made while skipped is no witness that only the folder changed.
        let (a, _, id) = try await pairWithOneMerge()
        let meeting = try XCTUnwrap(a.host.meeting(id))
        meeting.notes = "Long unsynced notes"
        try a.host.context.save()
        transport.tooLargeNotes = ["Long unsynced notes"]
        await sync(a)
        MeetingSyncDocument.prepareFolderEdit(meeting)
        XCTAssertNil(meeting.folderEditContentFingerprint)
    }

    /// After a pause the next pass starts as a device that is behind and downloads first.
    func testAPauseLeavesTheDeviceBehind() async throws {
        let (a, b, id) = try await pairWithOneMerge()
        move(id, on: b, to: UUID())
        await sync(b)
        // A pauses, then resumes with an edit: the resumed pass must download first.
        a.host.pause = .off
        a.engine.refreshPause()
        a.host.meeting(id)?.notes = "Edit while paused"
        try a.host.context.save()
        a.host.pause = nil
        transport.calls = []
        await sync(a, passes: 1)
        let order = transport.calls.filter { $0 == "put" || $0.hasPrefix("changes") }
        XCTAssertTrue(order.first?.hasPrefix("changes") == true, "\(transport.calls)")
        XCTAssertEqual(order.filter { $0 == "put" }.count, 1, "One upload, accepted first time")
    }
}

/// The account cloud switch is written one request at a time, in the order the choices were
/// made, and only for the account each choice was made under (3.10.0 CS1.4).
@MainActor
final class AccountCloudSwitchWriterTests: XCTestCase {
    private typealias Owner = AccountCloudSwitchWriter.Owner

    /// A server stand-in whose writes finish only when the test releases them.
    @MainActor
    private final class Server {
        var received: [String] = []
        var outcomes: [String] = []
        var current: Owner? = Owner(account: "A", generation: 1)
        var failNext = false
        private var gates: [CheckedContinuation<Void, Never>] = []
        private var version = 0

        func write(_ on: Bool, _ owner: Owner) async throws -> Int {
            received.append("\(owner.account):\(on ? "on" : "off")")
            await withCheckedContinuation { gates.append($0) }
            if failNext { failNext = false; throw URLError(.timedOut) }
            version += 1
            return version
        }

        func release() async {
            for _ in 0..<50 where gates.isEmpty { await Task.yield() }
            XCTAssertFalse(gates.isEmpty, "a write was expected to be in flight")
            if !gates.isEmpty { gates.removeFirst().resume() }
            for _ in 0..<20 { await Task.yield() }
        }

        func note(_ outcome: AccountCloudSwitchWriter.Outcome) {
            switch outcome {
            case .confirmed(let on, let owner, let version): outcomes.append("confirmed \(owner.account):\(on ? "on" : "off") v\(version)")
            case .superseded(let on): outcomes.append("superseded \(on ? "on" : "off")")
            case .dropped: outcomes.append("dropped")
            case .failed: outcomes.append("failed")
            }
        }
    }

    private func request(_ writer: AccountCloudSwitchWriter, _ server: Server, _ on: Bool, owner: Owner? = nil) {
        writer.request(on, owner: owner ?? server.current!,
                       currentOwner: { server.current },
                       write: { try await server.write($0, $1) },
                       finished: { server.note($0) })
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func testALaterChoiceWaitsForTheWriteBeforeIt() async {
        let writer = AccountCloudSwitchWriter(), server = Server()
        request(writer, server, true)
        await settle()
        request(writer, server, false)
        await settle()
        // The second write has not been sent: the server cannot apply them out of order.
        XCTAssertEqual(server.received, ["A:on"])
        XCTAssertEqual(writer.latestValue, false)
        await server.release()
        XCTAssertEqual(server.received, ["A:on", "A:off"])
        XCTAssertEqual(server.outcomes, ["superseded on"], "the older write must not confirm")
        await server.release()
        XCTAssertEqual(server.outcomes, ["superseded on", "confirmed A:off v2"])
        XCTAssertNil(writer.latestValue)
    }

    func testTheSameChoiceIsSentOnce() async {
        let writer = AccountCloudSwitchWriter(), server = Server()
        // Several usage checks finishing in the same turn at launch.
        request(writer, server, true)
        request(writer, server, true)
        await settle()
        request(writer, server, true)
        await server.release()
        await settle()
        XCTAssertEqual(server.received, ["A:on"])
        XCTAssertEqual(server.outcomes, ["confirmed A:on v1"])
    }

    func testOnlyTheLatestWaitingChoiceIsSent() async {
        let writer = AccountCloudSwitchWriter(), server = Server()
        request(writer, server, true)
        await settle()
        request(writer, server, false)
        request(writer, server, true)
        await server.release()
        await server.release()
        XCTAssertEqual(server.received, ["A:on", "A:on"], "the off in the middle was replaced before it was sent")
        XCTAssertEqual(server.outcomes, ["superseded on", "confirmed A:on v2"])
    }

    func testAChoiceIsNeverSentAsAnotherAccount() async {
        let writer = AccountCloudSwitchWriter(), server = Server()
        let a = Owner(account: "A", generation: 1)
        // The choice is made on A; the device has moved to B before the write is sent.
        server.current = Owner(account: "B", generation: 2)
        request(writer, server, true, owner: a)
        await settle()
        XCTAssertEqual(server.received, [], "nothing may be written with B's sign-in")
        XCTAssertEqual(server.outcomes, ["dropped"])

        // The same account with a new credential is a different owner too.
        server.current = Owner(account: "A", generation: 2)
        request(writer, server, true, owner: a)
        await settle()
        XCTAssertEqual(server.received, [])
        XCTAssertEqual(server.outcomes, ["dropped", "dropped"])
    }

    func testAnAnswerThatArrivesAfterAnAccountChangeConfirmsNothing() async {
        let writer = AccountCloudSwitchWriter(), server = Server()
        request(writer, server, true)
        await settle()
        server.current = Owner(account: "B", generation: 2)
        await server.release()
        XCTAssertEqual(server.received, ["A:on"])
        XCTAssertEqual(server.outcomes, ["dropped"])

        // B's own choice still goes out afterwards.
        request(writer, server, false)
        await server.release()
        XCTAssertEqual(server.received, ["A:on", "B:off"])
        XCTAssertEqual(server.outcomes, ["dropped", "confirmed B:off v2"])
    }

    func testEachWriteIsNumberedAboveTheLast() {
        let suite = "cloud-flag-intent-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let t = Date(timeIntervalSince1970: 1_763_121_600)
        let first = AppState.nextCloudFlagIntent(account: "A", now: t, defaults: defaults)
        XCTAssertEqual(first, 1_763_121_600_000)
        // The same millisecond, and a clock that went back, still count upwards.
        XCTAssertEqual(AppState.nextCloudFlagIntent(account: "A", now: t, defaults: defaults), first + 1)
        XCTAssertEqual(AppState.nextCloudFlagIntent(account: "A", now: t.addingTimeInterval(-3600), defaults: defaults), first + 2)
        XCTAssertEqual(AppState.nextCloudFlagIntent(account: "A", now: t.addingTimeInterval(1), defaults: defaults), first + 1000)
        // The server holds a higher number than this device remembers (reinstall with a
        // slow clock): the next write goes above it.
        AppState.noteCloudFlagIntent(first + 50_000, account: "A", defaults: defaults)
        XCTAssertEqual(AppState.nextCloudFlagIntent(account: "A", now: t.addingTimeInterval(2), defaults: defaults), first + 50_001)
        AppState.noteCloudFlagIntent(5, account: "A", defaults: defaults)
        XCTAssertEqual(AppState.nextCloudFlagIntent(account: "A", now: t.addingTimeInterval(2), defaults: defaults), first + 50_002)
        // Each account has its own numbering.
        XCTAssertEqual(AppState.nextCloudFlagIntent(account: "B", now: t, defaults: defaults), first)
    }

    func testAFailedWriteConfirmsNothingAndTheNextOneStillRuns() async {
        let writer = AccountCloudSwitchWriter(), server = Server()
        server.failNext = true
        request(writer, server, true)
        await server.release()
        XCTAssertEqual(server.outcomes, ["failed"])
        XCTAssertNil(writer.latestValue)
        // The pending mark stays with the caller, and the next usage check asks again.
        request(writer, server, true)
        await server.release()
        XCTAssertEqual(server.received, ["A:on", "A:on"])
        XCTAssertEqual(server.outcomes, ["failed", "confirmed A:on v1"])
    }
}

@MainActor
final class MeetingOwnershipTests: XCTestCase {
    private func setup() throws -> (TestCloudHost, MeetingOwnershipController) {
        let host = try TestCloudHost(), ownership = MeetingOwnershipController()
        host.ownership = ownership
        ownership.configure(context: host.context) { [weak host] mutate in host?.cloudCommit(mutate) ?? false }
        return (host, ownership)
    }
    private func row(_ host: TestCloudHost, owner: String? = nil) -> Meeting {
        let meeting = Meeting(title: "Synthetic ownership", endTime: Date())
        meeting.cloudAccountID = owner
        host.context.insert(meeting); try? host.context.save()
        return meeting
    }
    private func initialize(_ ownership: MeetingOwnershipController, account: String, ids: [UUID] = []) async -> Bool {
        await ownership.initialize(account: account) {
            CloudManifest(entries: ids.map { CloudManifestEntry(id: $0, revision: 1, updatedAt: nil, deleted: false) }, latestSeq: 0)
        }
    }

    func testLegacyTransitionsDoNotStampUntilActivationAndManifestNeverReassignsOwner() async throws {
        let (host, ownership) = try setup()
        let legacy = row(host), known = row(host, owner: "A")
        XCTAssertTrue(ownership.observe(account: "A"))
        XCTAssertTrue(ownership.observe(account: "B"))
        XCTAssertNil(legacy.cloudAccountID)
        XCTAssertTrue(ownership.observe(account: "B", latch: true))
        XCTAssertFalse(ownership.ready(for: "B"))
        let completed = await initialize(ownership, account: "B", ids: [legacy.id, known.id])
        XCTAssertTrue(completed)
        XCTAssertEqual(legacy.cloudAccountID, "B"); XCTAssertEqual(known.cloudAccountID, "A")
        XCTAssertTrue(ownership.allows(legacy, account: "B")); XCTAssertFalse(ownership.allows(known, account: "B"))
    }

    func testUnreviewedChangeWhileInitializationPendingFencesRowsAndRejoiningRestoresEligibility() async throws {
        let (host, ownership) = try setup()
        let unknown = row(host)
        XCTAssertTrue(ownership.observe(account: "A", latch: true))
        XCTAssertFalse(ownership.ready(for: "A"))
        XCTAssertTrue(ownership.observe(account: "B"))
        XCTAssertEqual(unknown.cloudAccountID, "A")
        let b = await initialize(ownership, account: "B")
        XCTAssertTrue(b); XCTAssertFalse(ownership.allows(unknown, account: "B"))
        XCTAssertTrue(ownership.observe(account: "A"))
        let a = await initialize(ownership, account: "A")
        XCTAssertTrue(a); XCTAssertTrue(ownership.allows(unknown, account: "A"))
    }

    func testSignOutBoundaryRetainsPriorAccountWithoutAttributingLaterAccountlessRows() async throws {
        let (host, ownership) = try setup()
        let previous = row(host), tombstone = MeetingTombstone(id: UUID(), cloudRevision: 3)
        host.context.insert(tombstone)
        XCTAssertTrue(ownership.observe(account: "A", latch: true))
        XCTAssertTrue(ownership.observe(account: nil))
        XCTAssertEqual(ownership.state?.eligibilityAccountID, "A")
        XCTAssertEqual(previous.cloudAccountID, "A"); XCTAssertEqual(tombstone.cloudAccountID, "A")
        let accountless = row(host)
        XCTAssertTrue(ownership.observe(account: "B"))
        let completed = await initialize(ownership, account: "B")
        XCTAssertTrue(completed)
        XCTAssertNil(accountless.cloudAccountID)
        XCTAssertTrue(ownership.allows(accountless, account: "B")); XCTAssertFalse(ownership.allows(previous, account: "B"))
        XCTAssertFalse(ownership.allows(tombstone, account: "B"))
    }

    func testDepartureCheckpointFailsClosedBeforeCredentialsCanClear() throws {
        let (host, ownership) = try setup()
        let previous = row(host)
        _ = ownership.observe(account: "A", latch: true)
        host.commitFails = true
        XCTAssertFalse(ownership.checkpointDeparture())
        XCTAssertTrue(ownership.blocked)
        XCTAssertEqual(ownership.state?.observedAccountID, "A")
        host.commitFails = false
        XCTAssertTrue(ownership.checkpointDeparture())
        XCTAssertEqual(previous.cloudAccountID, "A")
        XCTAssertEqual(ownership.state?.observedAccountID, "A", "a failed server transfer can stay on A")
    }

    func testActivationAfterLegacySignOutStampsOnlyTheRetainedBoundary() async throws {
        let (host, ownership) = try setup()
        let previous = row(host)
        let tombstone = MeetingTombstone(id: UUID(), cloudRevision: 2)
        host.context.insert(tombstone)
        _ = ownership.observe(account: "A")
        _ = ownership.observe(account: nil)
        XCTAssertNil(previous.cloudAccountID, "legacy behavior remains until activation")
        let accountless = row(host)
        // Simulate a signed-out refusal arriving on a new controller after restart.
        let reopened = MeetingOwnershipController()
        reopened.configure(context: host.context) { mutate in host.cloudCommit(mutate) }
        XCTAssertTrue(reopened.observe(account: nil, latch: true))
        XCTAssertEqual(previous.cloudAccountID, "A")
        XCTAssertEqual(tombstone.cloudAccountID, "A")
        XCTAssertNil(accountless.cloudAccountID)
        _ = reopened.observe(account: "B")
        let initialized = await initialize(reopened, account: "B")
        XCTAssertTrue(initialized)
        XCTAssertFalse(reopened.allows(previous, account: "B"))
        XCTAssertTrue(reopened.allows(accountless, account: "B"))
    }

    func testLegacyReenrollmentBeforeActivationClearsTheOldSignedOutBoundary() async throws {
        let (host, ownership) = try setup()
        let previous = row(host)
        _ = ownership.observe(account: "A")
        _ = ownership.observe(account: nil)
        _ = ownership.observe(account: "B")
        _ = ownership.observe(account: "B", latch: true)
        let initialized = await initialize(ownership, account: "B", ids: [previous.id])
        XCTAssertTrue(initialized)
        XCTAssertEqual(previous.cloudAccountID, "B", "3.11 pre-activation follow-device behavior")
    }

    func testDefinitiveNoCloudInitializesButOfflineAndOldCredentialDoNot() async throws {
        for refusal in [CloudSyncError.proRequired, .notAvailableYet, .requiresManaged] {
            let (host, ownership) = try setup()
            let unknown = row(host)
            _ = ownership.observe(account: "A", latch: true)
            let completed = await ownership.initialize(account: "A") { throw refusal }
            XCTAssertTrue(completed); XCTAssertNil(unknown.cloudAccountID)
            XCTAssertTrue(ownership.allows(unknown, account: "A"))
        }
        let (host, ownership) = try setup()
        let unknown = row(host)
        _ = ownership.observe(account: "A", latch: true)
        let offline = await ownership.initialize(account: "A") { throw CloudSyncError.offline }
        XCTAssertFalse(offline); XCTAssertFalse(ownership.ready(for: "A")); XCTAssertFalse(unknown.cloudOwnershipInitialized)
        let replaced = await ownership.initialize(account: "A", stillAuthorized: { false }) { throw CloudSyncError.proRequired }
        XCTAssertFalse(replaced)
        let repaired = await initialize(ownership, account: "A")
        XCTAssertTrue(repaired); XCTAssertNil(unknown.cloudAccountID)
        _ = ownership.observe(account: "A") // same-account key repair
        XCTAssertNil(unknown.cloudAccountID)
    }

    func testFailedReconciliationSaveBlocksUploadUntilDurableRetry() async throws {
        let (host, ownership) = try setup()
        let meeting = row(host)
        _ = ownership.observe(account: "A", latch: true)
        let initialized = await initialize(ownership, account: "A")
        XCTAssertTrue(initialized)
        host.commitFails = true
        XCTAssertFalse(ownership.observe(account: "B"))
        XCTAssertFalse(ownership.ready(for: "B")); XCTAssertFalse(ownership.allows(meeting, account: "B"))
        host.commitFails = false
        XCTAssertTrue(ownership.observe(account: "B"))
        let b = await initialize(ownership, account: "B")
        XCTAssertTrue(b); XCTAssertEqual(meeting.cloudAccountID, "A")
    }

    func testHeldManifestCannotInitializeAnotherAccount() async throws {
        let (host, ownership) = try setup()
        let meeting = row(host)
        _ = ownership.observe(account: "A", latch: true)
        let completed = await ownership.initialize(account: "A") {
            _ = ownership.observe(account: "B")
            return CloudManifest(entries: [CloudManifestEntry(id: meeting.id, revision: 1, updatedAt: nil, deleted: false)], latestSeq: 0)
        }
        XCTAssertFalse(completed); XCTAssertEqual(meeting.cloudAccountID, "A")
        XCTAssertFalse(ownership.ready(for: "B"))
    }

    func testOwnershipLatchDuringPullPreservesCursorAndPendingDeletion() async throws {
        let (host, ownership) = try setup()
        host.cloudAccountID = "A"
        _ = ownership.observe(account: "A")
        let meeting = row(host)
        let transport = FakeCloudTransport(), engine = CloudSyncEngine()
        engine.host = host; engine.transport = transport
        engine.defaults = UserDefaults(suiteName: "ownership-\(UUID())")!
        await engine.sync(reason: "manual")
        let cursorKey = CloudSyncEngine.cursorKey("A")
        let cursor = engine.defaults.integer(forKey: cursorKey)
        let deleted = Meeting(title: "Deleted in a prior session", endTime: Date())
        let id = transport.seed(MeetingSyncDocument.encode(deleted, segments: []), updatedAt: Date())
        // Hold a real pull, then latch before applying its reply. No session-only delete set.
        transport.gate.holdNames = ["changes"]
        let task = Task { await engine.sync(reason: "poll") }
        try await TestSupport.waitUntil { transport.gate.held == 1 }
        host.context.insert(MeetingTombstone(id: id, cloudRevision: 1))
        try host.context.save()
        XCTAssertTrue(ownership.observe(account: "A", latch: true))
        transport.gate.release()
        await task.value
        XCTAssertEqual(engine.defaults.integer(forKey: cursorKey), cursor)
        XCTAssertNil(host.meeting(id), "a closed ownership gate must not resurrect the pending deletion")
        XCTAssertEqual(host.cloudFetchTombstones()?.count, 1)
        XCTAssertEqual(engine.phase, .paused(.unavailable))
        let initialized = await initialize(ownership, account: "A", ids: [meeting.id, id])
        XCTAssertTrue(initialized)
        await engine.sync(reason: "manual")
        XCTAssertEqual(transport.rows[id]?.deleted, true)
        XCTAssertNil(host.meeting(id))
        XCTAssertTrue(host.cloudFetchTombstones()?.isEmpty == true)
    }

    func testOwnershipInitializationDoesNotMaskExistingPauseReasons() async throws {
        let (host, ownership) = try setup()
        host.cloudAccountID = "A"
        _ = ownership.observe(account: "A", latch: true)
        let engine = CloudSyncEngine()
        engine.host = host; engine.transport = FakeCloudTransport()
        for reason in [CloudSyncPause.off, .notEnrolled, .notPro, .notManaged] {
            host.pause = reason
            engine.refreshPause()
            XCTAssertEqual(engine.phase, .paused(reason))
            await engine.sync(reason: "poll")
            XCTAssertEqual(engine.phase, .paused(reason))
        }
    }

    func testOwnedElsewhereIsTerminalAndCannotStarveLaterUploads() async throws {
        let (host, ownership) = try setup()
        host.cloudAccountID = "A"
        let meeting = row(host)
        _ = ownership.observe(account: "A", latch: true)
        let completed = await initialize(ownership, account: "A")
        XCTAssertTrue(completed)
        let transport = FakeCloudTransport(), engine = CloudSyncEngine()
        transport.refusesForeignOwner = true
        engine.host = host; engine.transport = transport
        engine.defaults = UserDefaults(suiteName: "ownership-\(UUID())")!
        await engine.sync(reason: "manual")
        XCTAssertEqual(meeting.syncStateRaw, "skipped_owned_elsewhere")
        let count = transport.calls.filter { $0 == "put" }.count
        meeting.title = "Edited locally"; try host.context.save()
        transport.refusesForeignOwner = false
        let later = row(host)
        engine.noteLocalChange()
        await engine.sync(reason: "manual")
        XCTAssertEqual(transport.calls.filter { $0 == "put" }.count, count + 1)
        XCTAssertEqual(later.cloudAccountID, "A"); XCTAssertGreaterThan(later.cloudRevision, 0)
        XCTAssertEqual(meeting.title, "Edited locally")
    }

    func testActiveResetPreservesForeignRevisionsAndEngineDoesNotUploadOrDeleteThem() async throws {
        let (host, ownership) = try setup()
        host.cloudAccountID = "A"
        let meeting = row(host); meeting.cloudRevision = 8
        let tombstone = MeetingTombstone(id: UUID(), cloudRevision: 2)
        host.context.insert(tombstone)
        _ = ownership.observe(account: "A", latch: true)
        let a = await initialize(ownership, account: "A")
        XCTAssertTrue(a)
        let transport = FakeCloudTransport(), engine = CloudSyncEngine()
        engine.host = host; engine.transport = transport
        engine.defaults = UserDefaults(suiteName: "ownership-\(UUID())")!
        host.cloudAccountID = "B"
        engine.resetBookkeeping()
        let b = await initialize(ownership, account: "B")
        XCTAssertTrue(b)
        await engine.sync(reason: "manual")
        XCTAssertEqual(meeting.cloudAccountID, "A"); XCTAssertEqual(meeting.cloudRevision, 8)
        XCTAssertEqual(tombstone.cloudAccountID, "A"); XCTAssertNotNil(tombstone.modelContext)
        XCTAssertTrue(transport.calls.allSatisfy { !$0.hasPrefix("put") && !$0.hasPrefix("delete") })
    }
}


private final class FakeMeetingCopyTransport: MeetingCopyTransport, @unchecked Sendable {
    let gate = CallGate()
    var calls: [UUID] = []
    var documents: [Data] = []
    var result: MeetingCopyResult?
    var failure: CloudSyncError?
    var onRequest: (() -> Void)?
    func mintMeetingExport(ids: [UUID], account: String, credential: Int) async throws -> MeetingExportGrant {
        .init(id: "grant", expiresAt: Date().addingTimeInterval(604800))
    }
    func copyMeeting(destinationID: UUID, sourceID: UUID, sourceAccount: String, grant: String,
                     document: Data, account: String, credential: Int) async throws -> MeetingCopyResult {
        calls.append(destinationID); documents.append(document)
        onRequest?()
        await gate.wait("copy")
        if let failure { throw failure }
        if let result { return result }
        return .copied(.init(id: destinationID, revision: 1, deleted: false, updatedAt: Date(),
            document: try JSONSerialization.jsonObject(with: document) as? [String: Any]))
    }
}

@MainActor
final class MeetingAccountCopyTests: XCTestCase {
    func testCleanupRetainsUnfinishedRecentAndExpiredCopyFences() async throws {
        let host = try TestCloudHost()
        let copies = MeetingAccountCopies(context: host.context) { host.cloudCommit($0) }
        let now = Date()
        let cutoff = now.addingTimeInterval(-30 * 86400)
        for (grant, state, finished) in [
            ("old", "cancelled", Optional(cutoff.addingTimeInterval(-1))),
            ("boundary", "cancelled", Optional(cutoff)),
            ("recent", "copied", Optional(now)),
            ("unfinished", "unavailable", nil),
            ("fence", "expired", Optional(cutoff.addingTimeInterval(-1)))
        ] {
            let copy = MeetingAccountCopy(sourceID: UUID(), sourceAccount: "A", grantID: grant, expiresAt: now)
            copy.state = state
            copy.finishedAt = finished
            host.context.insert(copy)
        }
        try host.context.save()
        try await copies.process(account: "B", credential: 1, transport: FakeMeetingCopyTransport(),
                                 now: now, isCurrent: { true }, maySend: { _ in true })
        XCTAssertEqual(Set(try copies.records().map(\.grantID)), ["boundary", "recent", "unfinished", "fence"])
    }

    private func fixture() throws -> (TestCloudHost, MeetingAccountCopies, Meeting, FakeMeetingCopyTransport) {
        let host = try TestCloudHost()
        host.cloudAccountID = "B"
        let copies = MeetingAccountCopies(context: host.context) { [weak host] in host?.cloudCommit($0) ?? false }
        host.copies = copies
        let row = Meeting(title: "Synthetic copy", endTime: Date())
        row.cloudAccountID = "A"
        row.notes = "Keep these notes"
        row.automaticCompletionOwner = "A"
        row.automaticCompletionExportedAt = Date()
        row.segments = [TranscriptSegment(text: "hello", speaker: 0, timestamp: 0, isFinal: true)]
        host.context.insert(row); try host.context.save()
        try copies.prepare(ids: [row.id], source: "A", grant: .init(id: "grant", expiresAt: Date().addingTimeInterval(604800)))
        try copies.bind(grant: "grant", destination: "B")
        return (host, copies, row, FakeMeetingCopyTransport())
    }

    private func run(_ copies: MeetingAccountCopies, _ transport: FakeMeetingCopyTransport, account: String = "B",
                     isCurrent: () -> Bool = { true }) async throws {
        try await copies.process(account: account, credential: 1, transport: transport, isCurrent: isCurrent, maySend: { _ in true })
    }

    func testCopyReidentifiesOneObjectPreservingContentAndSourceReceipts() async throws {
        let (host, copies, row, transport) = try fixture()
        let oldID = row.id, segmentID = row.segments[0].id
        var remaps: [(UUID, UUID)] = []
        copies.didReidentify = { remaps.append(($0, $1)) }
        let app = AppState()
        let heldAI = app.beginSavedAIRequest(row, scope: "copy-test")
        XCTAssertTrue(app.savedAIRequestIsCurrent(heldAI, meeting: row))
        let expected = try XCTUnwrap(copies.records().first?.destinationID)
        try await run(copies, transport)
        XCTAssertEqual(host.allMeetings().count, 1)
        XCTAssertTrue(host.meeting(expected) === row)
        XCTAssertNil(host.meeting(oldID)); XCTAssertEqual(row.cloudAccountID, "B")
        XCTAssertEqual(row.notes, "Keep these notes"); XCTAssertEqual(row.segments[0].id, segmentID)
        XCTAssertFalse(app.savedAIRequestIsCurrent(heldAI, meeting: row))
        XCTAssertEqual(remaps.count, 1); XCTAssertEqual(remaps.first?.0, oldID); XCTAssertEqual(remaps.first?.1, expected)
        #if !IOS_TEST_TARGET
        var navigation = MainNavigationHistory(current: .meeting(oldID))
        navigation.visit(.history)
        navigation.reidentifyMeeting(oldID, as: expected)
        XCTAssertEqual(navigation.goBack(), .meeting(expected))
        #endif
        XCTAssertEqual(row.automaticCompletionOwner, "A"); XCTAssertNotNil(row.automaticCompletionExportedAt)
        XCTAssertTrue(host.cloudFetchTombstones()?.isEmpty == true, "a copy must never delete A's cloud row")
        XCTAssertEqual(try copies.records().first?.state, "copied")
        try await run(copies, transport)
        XCTAssertEqual(transport.calls.count, 1)
    }

    func testLostResponseRetriesExactDocumentAndPreservesLaterLocalEdits() async throws {
        let (host, copies, row, transport) = try fixture()
        transport.failure = .offline
        try await run(copies, transport)
        let first = try XCTUnwrap(transport.documents.first)
        XCTAssertEqual(row.cloudAccountID, "A")
        row.notes = "Edited after the request"; try host.context.save()
        transport.failure = nil
        try await run(copies, transport)
        XCTAssertEqual(transport.documents, [first, first])
        XCTAssertEqual(transport.calls[0], transport.calls[1])
        XCTAssertEqual(row.notes, "Edited after the request")
        XCTAssertNil(row.syncFingerprint, "the retained local edit still needs ordinary destination sync")
        XCTAssertEqual(host.allMeetings().count, 1)
    }

    func testHeldCopyCannotApplyAfterAnotherAccountTakesOver() async throws {
        let (host, copies, row, transport) = try fixture()
        let original = row.id
        transport.gate.holdNames = ["copy"]
        let task = Task { try await self.run(copies, transport, isCurrent: { host.cloudAccountID == "B" }) }
        try await TestSupport.waitUntil { transport.gate.held == 1 }
        host.cloudAccountID = "C"
        transport.gate.release()
        do { try await task.value; XCTFail("expected superseded") } catch { XCTAssertEqual(error as? CloudSyncError, .superseded) }
        XCTAssertEqual(row.id, original); XCTAssertEqual(row.cloudAccountID, "A")
        try await run(copies, transport, account: "C")
        XCTAssertEqual(transport.calls.count, 1)
    }

    func testLocalOnlyChoiceDuringDispatchRemovesAcceptedDestinationCopy() async throws {
        let (host, copies, row, transport) = try fixture()
        let destination = try XCTUnwrap(copies.records().first?.destinationID)
        transport.onRequest = { row.syncExcluded = true; row.notes = "Private local edit"; try? host.context.save() }
        try await run(copies, transport)
        XCTAssertEqual(row.id, destination); XCTAssertTrue(row.syncExcluded)
        XCTAssertEqual(row.notes, "Private local edit"); XCTAssertEqual(row.cloudRevision, 0)
        let tombstone = try XCTUnwrap(host.cloudFetchTombstones()?.first)
        XCTAssertEqual(tombstone.id, destination); XCTAssertEqual(tombstone.cloudAccountID, "B")
    }

    func testDeletedSourceDuringCopyCreatesOnlyDestinationTombstone() async throws {
        let (host, copies, row, transport) = try fixture()
        let destination = try XCTUnwrap(copies.records().first?.destinationID)
        transport.onRequest = { host.context.delete(row); try? host.context.save() }
        try await run(copies, transport)
        XCTAssertTrue(host.allMeetings().isEmpty)
        let tombstone = try XCTUnwrap(host.cloudFetchTombstones()?.first)
        XCTAssertEqual(tombstone.id, destination); XCTAssertEqual(tombstone.cloudAccountID, "B")
    }

    func testCopyResponseLostThenPullReconcilesWithoutSecondHistoryRow() async throws {
        for reconcile in [false, true] {
            let (host, copies, row, transport) = try fixture()
            let engine = CloudSyncEngine(), cloud = FakeCloudTransport()
            engine.host = host; engine.transport = cloud
            cloud.seq = 1 // a retained watermark after a previously purged row
            engine.defaults = UserDefaults(suiteName: "copy-\(UUID())")!
            let ownership = MeetingOwnershipController()
            host.ownership = ownership
            ownership.configure(context: host.context) { host.cloudCommit($0) }
            _ = ownership.observe(account: "B", latch: true)
            _ = await ownership.initialize(account: "B") { CloudManifest(entries: [], latestSeq: 0) }
            await engine.sync(reason: "manual")
            transport.failure = .offline
            try await run(copies, transport)
            let doc = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(transport.documents.first)) as? [String: Any])
            let id = cloud.seed(doc, updatedAt: Date())
            if reconcile { engine.resetBookkeepingCursorOnly() }
            await engine.sync(reason: "manual")
            XCTAssertEqual(host.allMeetings().count, 1)
            XCTAssertTrue(host.meeting(id) === row)
            XCTAssertEqual(row.cloudAccountID, "B")
            XCTAssertEqual(try copies.records().first?.state, "copied")
        }
    }

    func testImportDuplicateAndExpiryKeepLocalOriginalAndDoNotRetry() async throws {
        let (host, copies, row, transport) = try fixture()
        let original = row.id
        transport.result = .alreadyPresent(.init(id: UUID(), revision: 4, deleted: false, updatedAt: nil, document: nil))
        try await run(copies, transport)
        try await run(copies, transport)
        XCTAssertEqual(transport.calls.count, 1); XCTAssertEqual(row.id, original); XCTAssertEqual(row.cloudAccountID, "A")
        XCTAssertEqual(host.allMeetings().count, 1); XCTAssertEqual(try copies.records().first?.state, "already_present")
        let (other, pending, local, fake) = try fixture()
        let copy = try XCTUnwrap(pending.records().first)
        copy.expiresAt = .distantPast; try other.context.save()
        try await run(pending, fake)
        XCTAssertTrue(fake.calls.isEmpty); XCTAssertEqual(copy.state, "expired"); XCTAssertEqual(local.cloudAccountID, "A")
    }

    func testDestinationIDCollisionChoosesDurableNewIDAndPrivateRowsStayLocal() async throws {
        let (host, copies, row, transport) = try fixture()
        let original = try XCTUnwrap(copies.records().first?.destinationID)
        transport.result = .destinationIDTaken
        try await run(copies, transport)
        let replacement = try XCTUnwrap(copies.records().first?.destinationID)
        XCTAssertNotEqual(replacement, original); XCTAssertNotEqual(replacement, row.id)
        row.syncExcluded = true; try host.context.save()
        try await run(copies, transport)
        XCTAssertEqual(transport.calls, [original])
        row.syncExcluded = false; try host.context.save(); transport.result = nil
        try await run(copies, transport)
        XCTAssertEqual(row.id, replacement); XCTAssertEqual(transport.calls, [original, replacement])
    }

    func testExcludedItemsDoNotConsumeTheDispatchBudget() async throws {
        let (host, copies, active, transport) = try fixture()
        var excludedIDs: Set<UUID> = []
        for i in 0..<30 {
            let row = Meeting(title: "Private \(i)", endTime: Date())
            row.cloudAccountID = "A"
            host.context.insert(row); excludedIDs.insert(row.id)
        }
        try host.context.save()
        try copies.prepare(ids: excludedIDs, source: "A", grant: .init(id: "private-grant", expiresAt: Date().addingTimeInterval(3600)))
        try copies.bind(grant: "private-grant", destination: "B")
        for row in try host.context.fetch(FetchDescriptor<Meeting>()) where excludedIDs.contains(row.id) { row.syncExcluded = true }
        try host.context.save()
        try await run(copies, transport)
        XCTAssertEqual(transport.calls.count, 1)
        XCTAssertEqual(active.cloudAccountID, "B")
        XCTAssertEqual(try copies.records().filter { $0.state == "pending" }.count, 30)
    }

    func testFolderFailureIsBestEffortAndMalformedItemDoesNotBlockOrdinarySync() async throws {
        let (host, copies, row, transport) = try fixture()
        row.folderID = UUID(); try host.context.save()
        try await copies.process(account: "B", credential: 1, transport: transport, isCurrent: { true }, maySend: { _ in true }, preserveFolder: { _, _ in false })
        XCTAssertEqual(row.cloudAccountID, "B"); XCTAssertNotNil(row.folderID)
        XCTAssertEqual(try copies.records().first?.notice, "folder_unavailable")
        let bad = Meeting(title: "Bad copy reply", endTime: Date()); bad.cloudAccountID = "A"
        host.context.insert(bad); try host.context.save()
        try copies.prepare(ids: [bad.id], source: "A", grant: .init(id: "bad", expiresAt: Date().addingTimeInterval(600)))
        try copies.bind(grant: "bad", destination: "B")
        transport.result = .copied(.init(id: UUID(), revision: 1, deleted: false, updatedAt: nil, document: nil))
        host.copyTransport = transport
        let ownership = MeetingOwnershipController(); host.ownership = ownership
        ownership.configure(context: host.context) { host.cloudCommit($0) }
        _ = ownership.observe(account: "B", latch: true)
        _ = await ownership.initialize(account: "B") { CloudManifest(entries: [], latestSeq: 0) }
        let engine = CloudSyncEngine(), cloud = FakeCloudTransport()
        engine.host = host; engine.transport = cloud; engine.defaults = UserDefaults(suiteName: "copy-failure-\(UUID())")!
        await engine.sync(reason: "manual")
        XCTAssertEqual(engine.phase, .idle)
        XCTAssertNotNil(cloud.rows[row.id], "unrelated ordinary uploads still run")
        XCTAssertEqual(try copies.records().first(where: { $0.sourceID == bad.id })?.state, "unavailable")
        XCTAssertNil(cloud.rows[bad.id])
    }

    func testProtectionAppearingDuringDispatchDefersAcknowledgementAndPull() async throws {
        let (host, copies, row, transport) = try fixture()
        let original = row.id
        var protected = false, deferred = 0
        copies.maySettle = { _ in !protected }
        copies.didDefer = { _, _ in deferred += 1 }
        transport.onRequest = { protected = true }
        try await run(copies, transport)
        XCTAssertEqual(row.id, original); XCTAssertEqual(deferred, 1)
        let pending = try XCTUnwrap(copies.records().first)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(pending.sentDocument)) as? [String: Any])
        let state = CloudMeetingState(id: pending.destinationID, revision: 1, deleted: false, updatedAt: nil, document: doc)
        XCTAssertTrue(try copies.reconcile(state, account: "B"))
        XCTAssertEqual(row.id, original); XCTAssertEqual(deferred, 2)
        protected = false
        XCTAssertTrue(try copies.reconcile(state, account: "B"))
        XCTAssertEqual(row.id, state.id); XCTAssertEqual(host.allMeetings().count, 1)
    }

    func testConcurrentEditsUseSentBaselineAndOrdinaryDestinationConflictMerge() async throws {
        let (host, copies, row, transport) = try fixture()
        row.updatedAt = Date(timeIntervalSince1970: 1); try host.context.save()
        transport.failure = .offline
        try await run(copies, transport)
        let pending = try XCTUnwrap(copies.records().first)
        var remote = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(pending.sentDocument)) as? [String: Any])
        let sentBaseline = MeetingSyncDocument.contentFingerprint(document: remote)
        remote["notes"] = "Later remote edit"
        let future = Date().addingTimeInterval(3600)
        remote["updated_at"] = MeetingSyncDocument.formatter.string(from: future)
        row.notes = "Local edit after dispatch"; try host.context.save()
        transport.failure = nil
        transport.result = .copied(.init(id: pending.destinationID, revision: 7, deleted: false, updatedAt: future, document: remote))
        try await run(copies, transport)
        XCTAssertEqual(row.syncedContentFingerprint, sentBaseline)
        XCTAssertEqual(row.cloudRevision, 0, "force the existing merge instead of overwriting revision 7")
        XCTAssertNotEqual(row.localFingerprint, MeetingSyncDocument.fingerprint(of: row), "scan must timestamp the local edit")
        let cloud = FakeCloudTransport(), engine = CloudSyncEngine()
        _ = cloud.seed(remote, updatedAt: future)
        cloud.rows[row.id]?.revision = 7
        engine.host = host; engine.transport = cloud; engine.defaults = UserDefaults(suiteName: "copy-merge-\(UUID())")!
        await engine.sync(reason: "manual")
        XCTAssertEqual(row.notes, "Later remote edit", "the ordinary both-changed timestamp rule applies")
        XCTAssertEqual(cloud.rows[row.id]?.document["notes"] as? String, "Later remote edit")
    }

    func testProductionCopyWiringDefersRecordingAndInvalidatesOldDeliveries() async throws {
        let (host, originalCopies, row, transport) = try fixture()
        transport.failure = .offline
        try await run(originalCopies, transport)
        let app = AppState()
        let oldMode = app.appModeRaw
        defer { app.appModeRaw = oldMode }
        app.appModeRaw = AppMode.managed.rawValue
        let session = TestSupport.stubbedSession()
        var credentials = TestSupport.enrolledCredentials(); credentials.accountID = "B"
        app.clientAuthManager = TestSupport.enrolledAuthManager(session: session, credentials: credentials)
        app.refreshClientAuthStatus()
        app.modelContext = host.context
        _ = app.meetingOwnership.observe(account: "B", latch: true)
        _ = await app.meetingOwnership.initialize(account: "B") { CloudManifest(entries: [], latestSeq: 0) }
        let pending = try XCTUnwrap(originalCopies.records().first)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(pending.sentDocument)) as? [String: Any])
        let state = CloudMeetingState(id: pending.destinationID, revision: 1, deleted: false, updatedAt: nil, document: doc)
        let oldID = row.id, webhookID = UUID(), crmID = UUID()
        XCTAssertTrue(app.deliveryOutbox.stageWebhook(id: webhookID, meetingID: oldID, event: "meeting.saved", body: Data("{}".utf8), destination: "https://example.invalid"))
        XCTAssertTrue(app.deliveryOutbox.stageCRM(.attio, meetingID: oldID, id: crmID))
        app.currentMeeting = row
        app.isRecording = true
        XCTAssertTrue(try app.cloudReconcileAccountCopy(state))
        XCTAssertEqual(row.id, oldID); XCTAssertNotNil(app.deliveryOutbox.item(id: webhookID))
        app.isRecording = false
        app.currentMeeting = nil
        XCTAssertTrue(try app.cloudReconcileAccountCopy(state))
        XCTAssertEqual(row.id, state.id)
        XCTAssertNil(app.deliveryOutbox.item(id: webhookID)); XCTAssertNil(app.deliveryOutbox.item(id: crmID))
    }

    func testUnboundMappingAfterAttachCrashDefersPullUntilServerConfirmsCopy() async throws {
        let (host, copies, row, transport) = try fixture()
        let pending = try XCTUnwrap(copies.records().first)
        pending.destinationAccount = nil // crash before the local post-attach bind
        try host.context.save()
        var doc = MeetingSyncDocument.encode(row, segments: row.segments)
        doc["id"] = pending.destinationID.uuidString.lowercased()
        let state = CloudMeetingState(id: pending.destinationID, revision: 1, deleted: false, updatedAt: nil, document: doc)
        let original = row.id
        XCTAssertTrue(try copies.reconcile(state, account: "B"))
        XCTAssertEqual(row.id, original, "a pull alone is not proof that this grant was bound")
        try await run(copies, transport)
        XCTAssertEqual(row.id, state.id)
        XCTAssertEqual(pending.destinationAccount, "B")
        XCTAssertEqual(try host.context.fetchCount(FetchDescriptor<Meeting>()), 1)
    }

    func testFailedAcknowledgementSaveBlocksUntilDurableRetry() async throws {
        let (host, copies, row, transport) = try fixture()
        transport.onRequest = { host.commitFails = true }
        do { try await run(copies, transport); XCTFail("expected local save failure") } catch {}
        XCTAssertTrue(copies.blocked)
        host.commitFails = false
        copies.retryCommit()
        XCTAssertFalse(copies.blocked)
        XCTAssertEqual(row.cloudAccountID, "B")
        try await run(copies, transport)
        XCTAssertEqual(transport.calls.count, 1)
    }
}

@MainActor
final class AccountMeetingReviewTests: XCTestCase {
    func testSignedOutPolicyReviewCannotAutomaticallyAcknowledgeAndPinsSelection() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        let session = TestSupport.stubbedSession()
        let app = AppState()
        let oldMode = app.appModeRaw
        defer { app.appModeRaw = oldMode }
        app.appModeRaw = AppMode.managed.rawValue
        app.clientAuthManager = TestSupport.enrolledAuthManager(session: session)
        app.refreshClientAuthStatus()
        let container = try TestSupport.makeInMemoryContainer()
        app.modelContext = container.mainContext
        let account = try XCTUnwrap(app.clientAuthStatus.accountID)
        let known = Meeting(title: "Recorded"), unknown = Meeting(title: "Older"), downloaded = Meeting(title: "Downloaded")
        for row in [known, unknown, downloaded] { row.endTime = Date(); container.mainContext.insert(row) }
        known.cloudOriginRaw = "recorded_here"
        downloaded.cloudOriginRaw = "downloaded"
        app.meetingOwnershipManifestForTesting = { CloudManifest(entries: [], latestSeq: 0) }
        app.minitiAPIService = MinitiAPIService(session: session, auth: app.clientAuthManager)
        StubURLProtocol.script = { request in
            if request.url?.path == "/api/auth/account/policy" {
                return StubURLProtocol.json(200, #"{"data_ownership_policy":1,"meeting_ownership":{"revision":1,"ready":true},"integration_ownership":{"revision":1,"ready":true}}"#)
            }
            return StubURLProtocol.json(402, #"{"error":"pro_required"}"#)
        }
        let loadedReview = try await app.makeAccountMeetingReview()
        let review = try XCTUnwrap(loadedReview)
        XCTAssertEqual(Set(review.rows.map(\.id)), [known.id, unknown.id])
        XCTAssertEqual(review.account, account)
        XCTAssertTrue(review.rows.first(where: { $0.id == known.id })?.recordedHere == true)
        do { _ = try await app.prepareAccountMeetingChange(nil, targetHash: "test"); XCTFail("review is required") }
        catch ClientAuthError.accountDataPolicy { }
        let choice = AccountMeetingChoice(review: review, selectedIDs: [])
        let acknowledgement = try await app.prepareAccountMeetingChange(choice, targetHash: "test")
        XCTAssertEqual(acknowledgement, AccountChangeAcknowledgement())
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url?.path == "/api/sync/export-grant" })
        do {
            _ = try await app.prepareAccountMeetingChange(AccountMeetingChoice(review: review, selectedIDs: [downloaded.id]), targetHash: "test")
            XCTFail("cannot add an unreviewed row")
        } catch CloudSyncError.superseded { }
        app.clientAuthManager = TestSupport.unenrolledAuthManager(session: session)
        do { _ = try await app.prepareAccountMeetingChange(choice, targetHash: "test"); XCTFail("credential changed") }
        catch CloudSyncError.superseded { }
    }
}

extension AccountMeetingReviewTests {
    func testReviewedCopyThroughAppStateMintsBeforeAttachAndRecoversLostReply() async throws {
        for loseReply in [false, true] {
            StubURLProtocol.reset()
            let session = TestSupport.stubbedSession(), app = AppState()
            let oldMode = app.appModeRaw
            defer { app.appModeRaw = oldMode; StubURLProtocol.reset() }
            app.appModeRaw = AppMode.managed.rawValue
            app.clientAuthManager = TestSupport.enrolledAuthManager(session: session)
            app.minitiAPIService = MinitiAPIService(session: session, auth: app.clientAuthManager)
            app.refreshClientAuthStatus()
            let source = try XCTUnwrap(app.clientAuthStatus.accountID)
            let container = try TestSupport.makeInMemoryContainer()
            app.modelContext = container.mainContext
            app.meetingOwnershipManifestForTesting = { CloudManifest(entries: [], latestSeq: 0) }
            let selected = Meeting(title: "Chosen", endTime: Date()), left = Meeting(title: "Left here", endTime: Date())
            selected.cloudOriginRaw = "recorded_here"
            container.mainContext.insert(selected); container.mainContext.insert(left)
            let key = ClientAuthCrypto.generateRecoveryKey()
            StubURLProtocol.script = { request in
                switch request.url?.path {
                case "/api/auth/account/policy":
                    return StubURLProtocol.json(200, #"{"data_ownership_policy":1,"meeting_ownership":{"revision":1,"ready":true},"integration_ownership":{"revision":1,"ready":true}}"#)
                case "/api/sync/export-grant":
                    return StubURLProtocol.json(201, #"{"grant_id":"xgr_fixturefixture00","expires_at":"2099-01-01T00:00:00Z"}"#)
                case "/api/auth/account/attach":
                    // The mapping must already be durable before dispatching membership change.
                    if loseReply { throw URLError(.networkConnectionLost) }
                    return StubURLProtocol.json(200, #"{"access_token":"next","account_id":"B","moved":true}"#)
                case "/api/auth/challenge": return StubURLProtocol.json(200, #"{"challenge_id":"probe","nonce":"nonce"}"#)
                case "/api/auth/token": return StubURLProtocol.json(200, #"{"access_token":"next","account_id":"B"}"#)
                case "/api/auth/account/devices": return StubURLProtocol.json(200, #"{"account_id":"B","device_cap":5,"devices":[]}"#)
                case "/api/usage": return StubURLProtocol.json(200, #"{"minutes_used":0,"minutes_limit":500,"resets_at":"2099-01-01T00:00:00Z","tier":"free","account_owns":1,"data_ownership_policy":1,"meeting_ownership":{"revision":1,"ready":true},"integration_ownership":{"revision":1,"ready":true}}"#)
                default: return StubURLProtocol.json(402, #"{"error":"pro_required"}"#)
                }
            }
            let loaded = try await app.makeAccountMeetingReview()
            let review = try XCTUnwrap(loaded)
            let success = await app.attachManagedDevice(recoveryKey: key, meetingChoice: .init(review: review, selectedIDs: [selected.id]))
            XCTAssertTrue(success, app.managedEnrollmentError ?? "failed")
            XCTAssertEqual(app.clientAuthStatus.accountID, "B")
            let copy = try XCTUnwrap(try app.meetingAccountCopies?.records().first)
            XCTAssertEqual(copy.sourceID, selected.id); XCTAssertEqual(copy.destinationAccount, "B")
            XCTAssertEqual(selected.cloudAccountID, source); XCTAssertEqual(left.cloudAccountID, source)
            let paths = StubURLProtocol.requests.compactMap { $0.url?.path }
            XCTAssertLessThan(try XCTUnwrap(paths.firstIndex(of: "/api/sync/export-grant")), try XCTUnwrap(paths.firstIndex(of: "/api/auth/account/attach")))
            XCTAssertEqual(paths.filter { $0 == "/api/auth/account/attach" }.count, 1)
            XCTAssertFalse(paths.contains("/api/auth/revoke"))
        }
    }
}

extension AccountMeetingReviewTests {
    func testRetrySelectionCanBeReconfirmedChangedOrWithdrawnWithoutHiddenCopy() async throws {
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        let session = TestSupport.stubbedSession(), app = AppState()
        let oldMode = app.appModeRaw
        defer { app.appModeRaw = oldMode }
        app.appModeRaw = AppMode.managed.rawValue
        app.clientAuthManager = TestSupport.enrolledAuthManager(session: session)
        app.minitiAPIService = MinitiAPIService(session: session, auth: app.clientAuthManager)
        app.refreshClientAuthStatus()
        let container = try TestSupport.makeInMemoryContainer()
        app.modelContext = container.mainContext
        let source = try XCTUnwrap(app.clientAuthStatus.accountID)
        let row = Meeting(title: "Chosen again", endTime: Date())
        row.cloudOriginRaw = "recorded_here"
        container.mainContext.insert(row)
        app.meetingOwnershipManifestForTesting = { CloudManifest(entries: [], latestSeq: 0) }
        StubURLProtocol.script = { request in
            if request.url?.path == "/api/auth/account/policy" {
                return StubURLProtocol.json(200, #"{"data_ownership_policy":1,"meeting_ownership":{"revision":1,"ready":true},"integration_ownership":{"revision":1,"ready":true}}"#)
            }
            if request.url?.path == "/api/sync/export-grant" {
                return StubURLProtocol.json(201, #"{"grant_id":"xgr_newlinkfixture0","expires_at":"2099-01-01T00:00:00Z"}"#)
            }
            return StubURLProtocol.json(402, #"{"error":"pro_required"}"#)
        }
        _ = try await app.makeAccountMeetingReview()
        let copies = try XCTUnwrap(app.meetingAccountCopies)
        try copies.prepare(ids: [row.id], source: source, grant: .init(id: "old", expiresAt: Date().addingTimeInterval(3600)), targetHash: "old-link")
        let loaded = try await app.makeAccountMeetingReview()
        let review = try XCTUnwrap(loaded)
        XCTAssertEqual(review.rows.map(\.id), [row.id], "unbound choices remain selectable")
        let same = try await app.prepareAccountMeetingChange(.init(review: review, selectedIDs: [row.id]), targetHash: "old-link")
        XCTAssertEqual(same?.grantID, "old", "only an explicit identical selection reuses consent")
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url?.path == "/api/sync/export-grant" })
        let renewed = try await app.prepareAccountMeetingChange(.init(review: review, selectedIDs: [row.id]), targetHash: "new-link")
        XCTAssertEqual(renewed?.grantID, "xgr_newlinkfixture0")
        XCTAssertEqual(try copies.records().first { $0.grantID == "old" }?.state, "cancelled")
        let leave = try await app.prepareAccountMeetingChange(.init(review: review, selectedIDs: []), targetHash: "new-link")
        XCTAssertNil(leave?.grantID)
        XCTAssertTrue(try copies.records().allSatisfy { $0.state == "cancelled" })
        let fake = FakeMeetingCopyTransport()
        try await copies.process(account: "C", credential: 1, transport: fake, isCurrent: { true }, maySend: { _ in true })
        XCTAssertTrue(fake.documents.isEmpty, "withdrawn consent must not transmit to another account")
    }

    func testForeignStorageControlDoesNotChangeExclusionOrQueueSourceDeletion() throws {
        let app = AppState(), container = try TestSupport.makeInMemoryContainer()
        app.modelContext = container.mainContext
        _ = app.meetingOwnership.observe(account: "B", latch: true)
        let row = Meeting(title: "A's meeting", endTime: Date())
        row.cloudAccountID = "A"; row.cloudRevision = 7; row.syncedAt = Date()
        container.mainContext.insert(row); try container.mainContext.save()
        app.toggleMeetingCloudStorage(row)
        XCTAssertFalse(app.setMeetingExcludedFromCloud(row, excluded: true))
        XCTAssertFalse(row.syncExcluded); XCTAssertEqual(row.cloudRevision, 7)
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<MeetingTombstone>()).isEmpty)
        XCTAssertNotNil(app.meetingCloudFeedback)
        let tombstone = MeetingTombstone(id: row.id, cloudRevision: 7, cloudAccountID: "A")
        container.mainContext.insert(tombstone); row.syncExcluded = true
        try container.mainContext.save()
        XCTAssertFalse(app.setMeetingExcludedFromCloud(row, excluded: false))
        XCTAssertTrue(row.syncExcluded)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<MeetingTombstone>()), 1)
    }

    func testReviewErrorsUseActionableCopy() {
        for error in [CloudSyncError.unavailable, .superseded, .rateLimited, .server(code: "copy_selection_changed", status: 0)] {
            let message = AppState.accountChangeFailure(error)
            XCTAssertFalse(message.contains("CloudSyncError")); XCTAssertFalse(message.contains("error 3"))
            XCTAssertFalse(message.isEmpty)
        }
    }
}

extension MeetingAccountCopyTests {
    func testExpiredUnboundMappingRetainsDuplicateFenceWithoutRepeatedReconcile() async throws {
        let (host, copies, row, transport) = try fixture()
        defer { withExtendedLifetime(host) {} }
        let copy = try XCTUnwrap(copies.records().first)
        copy.destinationAccount = nil
        copy.expiresAt = Date().addingTimeInterval(-31 * 86400)
        try copies.context.save()
        var deferrals = 0
        copies.didDefer = { _, _ in deferrals += 1 }
        try await run(copies, transport)
        let remote = CloudMeetingState(id: copy.destinationID, revision: 1, deleted: false, updatedAt: Date(), document: nil)
        XCTAssertTrue(try copies.reconcile(remote, account: "B"))
        XCTAssertEqual(deferrals, 0)
        XCTAssertEqual(copy.state, "expired"); XCTAssertNotNil(copy.finishedAt)
        XCTAssertTrue(transport.documents.isEmpty)
        try await copies.process(account: "B", credential: 1, transport: transport, now: Date().addingTimeInterval(40 * 86400), isCurrent: { true }, maySend: { _ in true })
        XCTAssertTrue(try copies.reconcile(remote, account: "B"))
        XCTAssertEqual(row.cloudAccountID, "A"); XCTAssertEqual(deferrals, 0)
    }
}


extension MeetingAccountCopyTests {
    func testWithdrawnDispatchedCopyKeepsFenceAfterLostOrHeldResponse() async throws {
        for response in 0...2 {
            let duringRequest = response != 0
            let (host, copies, row, transport) = try fixture()
            defer { withExtendedLifetime(host) {} }
            let copy = try XCTUnwrap(copies.records().first)
            copy.destinationAccount = nil
            try host.context.save()
            let originalID = row.id
            var remoteDocument: [String: Any]?
            transport.onRequest = {
                remoteDocument = try? JSONSerialization.jsonObject(with: transport.documents[0]) as? [String: Any]
                if duringRequest {
                    do { try copies.withdrawUnbound() } catch { XCTFail("withdrawal failed: \(error)") }
                }
            }
            if !duringRequest { transport.failure = .offline }
            if response == 2 { transport.failure = .server(code: "copy_unreadable", status: 0) }
            try await run(copies, transport)
            if !duringRequest { try copies.withdrawUnbound() }
            XCTAssertEqual(copy.state, "expired")
            XCTAssertNotNil(copy.finishedAt); XCTAssertNil(copy.sentDocument)
            XCTAssertLessThanOrEqual(copy.expiresAt, Date())
            let remote = CloudMeetingState(id: copy.destinationID, revision: 1, deleted: false, updatedAt: Date(), document: remoteDocument)
            var deferrals = 0
            copies.didDefer = { _, _ in deferrals += 1 }
            XCTAssertTrue(try copies.reconcile(remote, account: "B"))
            XCTAssertEqual(deferrals, 0)
            XCTAssertEqual(row.id, originalID)
            XCTAssertEqual(try host.context.fetchCount(FetchDescriptor<Meeting>()), 1)
            try await run(copies, transport, account: "C")
            XCTAssertEqual(transport.calls.count, 1, "withdrawal never resends on another account")
        }
    }
}
