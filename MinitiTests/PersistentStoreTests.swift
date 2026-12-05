import CoreData
import Foundation
import SwiftData
import XCTest
#if IOS_TEST_TARGET
@testable import MinitiMobile
#else
@testable import miniti
#endif

/// Roadmap P0.2: the store open never crashes, never touches the file, and classifies
/// failures without leaking content.
final class PersistentStoreTests: XCTestCase {
    private var scratchDirectory: URL!

    override func setUpWithError() throws {
        scratchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("miniti-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratchDirectory)
    }

    private var storeURL: URL { scratchDirectory.appendingPathComponent("scratch.store") }

    // MARK: Opening

    func testFreshTemporaryStoreOpensReady() throws {
        let state = PersistentStore.open(schema: PersistentStore.schema, url: storeURL)
        guard case .ready = state else {
            return XCTFail("expected ready, got \(state)")
        }
        XCTAssertNotNil(state.container)
        XCTAssertNil(state.failure)
        XCTAssertNil(state.readOnlyContainer)
    }

    @MainActor
    func testExistingStoreReopensWithItsMeetings() throws {
        let first = PersistentStore.open(schema: PersistentStore.schema, url: storeURL)
        guard case .ready(let container) = first else {
            return XCTFail("expected ready on first open")
        }
        let meeting = Meeting(title: "Reopen me")
        meeting.endTime = Date()
        container.mainContext.insert(meeting)
        try container.mainContext.save()

        let second = PersistentStore.open(schema: PersistentStore.schema, url: storeURL)
        guard case .ready(let reopened) = second else {
            return XCTFail("expected ready on second open")
        }
        let count = try reopened.mainContext.fetchCount(FetchDescriptor<Meeting>())
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testRecordingCheckpointTimerPersistsFinalsAndSkipsUnchangedTicks() async throws {
        let container = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        container.mainContext.autosaveEnabled = false
        let state = AppState(); state.modelContext = container.mainContext
        state.currentMeeting = Meeting(title: "timer checkpoint")
        state.liveSegments = [.init(id: UUID(), text: "finalized before abrupt exit", speaker: 0, timestamp: 1, isFinal: true),
            .init(id: UUID(), text: "interim is best effort", speaker: 0, timestamp: 2, isFinal: false)]
        var writes = 0
        state.persistenceSaveHandler = { try $0.save(); writes += 1 }
        state.isRecording = true
        state.startTranscriptCheckpoints()
        defer { state.isRecording = false }
        let start = Date()
        try await TestSupport.waitUntil(timeout: 8) { writes == 1 }
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
        let reopened = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<Meeting>()).first?.segments.map(\.text), ["finalized before abrupt exit"])
        // Same production tick action, repeated without waiting another five seconds.
        for _ in 0..<10 { state.saveCurrentMeetingIfNeeded(onlyIfChanged: true) }
        await Task.yield()
        XCTAssertEqual(writes, 1, "unchanged transcript must not add disk commits")
    }

    @MainActor
    func testCheckpointDiskCostBenchmark() async throws {
        let container = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        container.mainContext.autosaveEnabled = false
        let state = AppState(); state.modelContext = container.mainContext
        for count in [100, 1_000, 3_600] {
            state.currentMeeting = Meeting(title: "checkpoint \(count)")
            state.liveSegments = (0..<count).map { .init(id: UUID(), text: "A finalized sentence for checkpoint measurement \($0).", speaker: $0 % 2, timestamp: Double($0), isFinal: true) }
            var commits: [Double] = []
            state.persistenceSaveHandler = { context in
                let start = Date(); try context.save(); commits.append(Date().timeIntervalSince(start) * 1_000)
            }
            var totals: [Double] = []
            for step in 0..<4 {
                if step > 0 { state.liveSegments.append(.init(id: UUID(), text: "New checkpoint sentence \(step)", speaker: 0, timestamp: Double(count + step), isFinal: true)) }
                let start = Date()
                let saved = await state.saveCurrentMeetingAndWait()
                XCTAssertTrue(saved)
                totals.append(Date().timeIntervalSince(start) * 1_000)
            }
            print("CK1 segments=\(count) total_ms=\(totals) commit_ms=\(commits)")
        }
        let reopened = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        XCTAssertEqual(try reopened.mainContext.fetchCount(FetchDescriptor<Meeting>()), 3)
    }

    @MainActor
    func testCheckpointSnapshotInvalidatesForSavedAndUnsavedExternalEdits() async throws {
        let container = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        container.mainContext.autosaveEnabled = false
        let state = AppState(); state.modelContext = container.mainContext
        let meeting = Meeting(title: "cache invalidation")
        state.currentMeeting = meeting
        let line = AppState.LiveSegment(id: UUID(), text: "live source of truth", speaker: 0, timestamp: 1, isFinal: true)
        state.liveSegments = [line]
        let initial = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(initial)
        for saveOutsideQueue in [true, false] {
            meeting.segments[0].text = "external edit"
            if saveOutsideQueue { try container.mainContext.save() }
            state.liveSegments = [line, .init(id: UUID(), text: "new tail", speaker: 1, timestamp: 2, isFinal: true)]
            let saved = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(saved)
            XCTAssertEqual(meeting.segments.first { $0.id == line.id }?.text, line.text)
        }
        // A same-count relationship replacement dirties the Meeting, not the old
        // segments. It must not reuse a baseline that still contains the old IDs.
        meeting.segments = meeting.segments.map {
            TranscriptSegment(text: "replacement", speaker: $0.speaker, timestamp: $0.timestamp, isFinal: true)
        }
        let restored = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(restored)
        XCTAssertEqual(Set(meeting.segments.map(\.id)), Set(state.liveSegments.map(\.id)))
        XCTAssertEqual(meeting.segments.first { $0.id == line.id }?.text, line.text)
        let reopened = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        XCTAssertTrue(try reopened.mainContext.fetch(FetchDescriptor<Meeting>()).first?.segments.contains { $0.text == line.text } == true)
    }

    @MainActor
    func testCheckpointDoesNotCacheAnInterveningWrite() async throws {
        let container = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        container.mainContext.autosaveEnabled = false
        let state = AppState(); state.modelContext = container.mainContext
        let meeting = Meeting(title: "intervening write")
        state.currentMeeting = meeting
        state.liveSegments = [.init(id: UUID(), text: "live truth", speaker: 0, timestamp: 1, isFinal: true)]
        let initial = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(initial)
        for saveDuringPlan in [true, false] {
            state.checkpointPlanTestHook = {
                meeting.segments[0].text = "intervening change"
                if saveDuringPlan { try? container.mainContext.save() }
            }
            let raced = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(raced)
            state.checkpointPlanTestHook = nil
            let repaired = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(repaired)
            XCTAssertEqual(meeting.segments.first?.text, "live truth")
        }
    }

    @MainActor
    func testCheckpointFailureHandoffAndDeletionReopenActualDisk() async throws {
        let container = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
            configurations: ModelConfiguration(url: storeURL))
        container.mainContext.autosaveEnabled = false
        let state = AppState(); state.modelContext = container.mainContext
        let first = Meeting(title: "first")
        let second = Meeting(title: "second")
        func line(_ text: String, _ position: Double) -> AppState.LiveSegment {
            .init(id: UUID(), text: text, speaker: 0, timestamp: position, isFinal: true)
        }
        func diskRows() throws -> [(id: UUID, texts: [String])] {
            let reopened = try ModelContainer(for: Meeting.self, TranscriptSegment.self,
                configurations: ModelConfiguration(url: storeURL))
            // Copy values before the reopened context is released.
            return try reopened.mainContext.fetch(FetchDescriptor<Meeting>()).map { ($0.id, $0.segments.map(\.text)) }
        }
        state.currentMeeting = first; state.liveSegments = [line("durable", 1)]
        let initial = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(initial)
        state.persistenceSaveHandler = { _ in throw CocoaError(.fileWriteUnknown) }
        state.liveSegments.append(line("retry tail", 2))
        let failed = await state.saveCurrentMeetingAndWait(); XCTAssertFalse(failed)
        XCTAssertEqual(try diskRows().first?.texts, ["durable"])
        state.persistenceSaveHandler = { try $0.save() }
        state.saveCurrentMeetingIfNeeded(onlyIfChanged: true)
        state.liveSegments.append(line("latest first", 3))
        state.saveCurrentMeetingIfNeeded(onlyIfChanged: true)
        state.currentMeeting = second; state.liveSegments = [line("second meeting", 1)]
        let recovered = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(recovered)
        let rows = try diskRows()
        XCTAssertEqual(Set(rows.first { $0.id == first.id }!.texts), ["durable", "retry tail", "latest first"])
        XCTAssertEqual(rows.first { $0.id == second.id }?.texts, ["second meeting"])
        state.currentMeeting = first; state.liveSegments = [line("must not resurrect", 4)]
        state.saveCurrentMeetingIfNeeded()
        state.noteMeetingDeleted(first, createTombstone: false)
        container.mainContext.delete(first); try container.mainContext.save()
        state.currentMeeting = second; state.liveSegments = [line("second still here", 2)]
        let fenced = await state.saveCurrentMeetingAndWait(); XCTAssertTrue(fenced)
        XCTAssertEqual(try diskRows().map(\.id), [second.id])
    }

    @MainActor
    func testReleased311StorePreservesContentAndAcceptsLanguageAndNameEvidence() throws {
        let id = UUID(), tombstoneID = UUID()
        try autoreleasepool {
            let released = try ModelContainer(for: ReleasedStore311.Meeting.self, ReleasedStore311.TranscriptSegment.self, ReleasedStore311.MeetingTombstone.self,
                configurations: ModelConfiguration(url: storeURL))
            let meeting = ReleasedStore311.Meeting(id: id, title: "Released 3.11 meeting", endTime: Date(),
                segments: [ReleasedStore311.TranscriptSegment(text: "Original words", speaker: 1, timestamp: 12, isFinal: true, sourceRaw: "system")],
                summaryText: "Existing summary", notes: "Existing notes")
            meeting.language = "ru"; meeting.speakerNamesJSON = #"{"1":"Sarah Chen"}"#
            meeting.speakerEmailsJSON = #"{"1":"sarah@example.com"}"#
            meeting.syncExcluded = true; meeting.cloudRevision = 9
            meeting.automaticCompletionID = UUID(); meeting.automaticCompletionOwner = "byok"
            meeting.syncExtraJSON = #"{"future_field":"keep"}"#
            released.mainContext.insert(meeting)
            released.mainContext.insert(ReleasedStore311.MeetingTombstone(id: tombstoneID, cloudRevision: 4))
            try released.mainContext.save()
        }
        try autoreleasepool {
            let upgraded = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let meeting = try XCTUnwrap(upgraded.mainContext.fetch(FetchDescriptor<Meeting>()).first)
            XCTAssertEqual(meeting.id, id); XCTAssertEqual(meeting.title, "Released 3.11 meeting")
            XCTAssertEqual(meeting.notes, "Existing notes"); XCTAssertEqual(meeting.summaryText, "Existing summary")
            XCTAssertEqual(meeting.speakerNames["1"], "Sarah Chen"); XCTAssertEqual(meeting.speakerEmails["1"], "sarah@example.com")
            XCTAssertTrue(meeting.speakerNameEvidence.isEmpty); XCTAssertNil(meeting.transcriptionModeRaw)
            XCTAssertNil(meeting.segments.first?.languageCodeRaw); XCTAssertNil(meeting.segments.first?.languageEvidenceRaw)
            XCTAssertEqual(meeting.language, "ru"); XCTAssertTrue(meeting.syncExcluded); XCTAssertEqual(meeting.cloudRevision, 9)
            XCTAssertNotNil(meeting.automaticCompletionID); XCTAssertEqual(meeting.syncExtraJSON, #"{"future_field":"keep"}"#)
            let tombstone = try XCTUnwrap(upgraded.mainContext.fetch(FetchDescriptor<MeetingTombstone>()).first)
            XCTAssertEqual(tombstone.id, tombstoneID); XCTAssertEqual(tombstone.cloudRevision, 4); XCTAssertNil(tombstone.cloudAccountID)
            tombstone.cloudAccountID = "A"
            XCTAssertNil(meeting.cloudAccountID); XCTAssertFalse(meeting.cloudOwnershipInitialized); XCTAssertNil(meeting.cloudOriginRaw)
            let ownership = MeetingOwnershipState(); ownership.policyLatched = true; ownership.observedAccountID = "A"; ownership.eligibilityAccountID = "A"
            ownership.initializedAccounts = ["A"]; upgraded.mainContext.insert(ownership)
            meeting.cloudAccountID = "A"; meeting.cloudOwnershipInitialized = true
            meeting.transcriptionModeRaw = "automatic"; meeting.speakerNameEvidence = ["1": "attendee"]
            meeting.segments.first?.languageCodeRaw = "ru"; meeting.segments.first?.languageEvidenceRaw = "detected"
            try upgraded.mainContext.save()
        }
        try autoreleasepool {
            let reopened = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let meeting = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<Meeting>()).first)
            XCTAssertEqual(try reopened.mainContext.fetch(FetchDescriptor<MeetingTombstone>()).first?.cloudAccountID, "A")
            XCTAssertEqual(meeting.cloudAccountID, "A"); XCTAssertTrue(meeting.cloudOwnershipInitialized)
            let ownership = try XCTUnwrap(reopened.mainContext.fetch(FetchDescriptor<MeetingOwnershipState>()).first)
            XCTAssertTrue(ownership.policyLatched); XCTAssertEqual(ownership.eligibilityAccountID, "A"); XCTAssertEqual(ownership.initializedAccounts, ["A"])
            XCTAssertEqual(meeting.segments.first?.text, "Original words")
            XCTAssertEqual(meeting.segments.first?.languageCodeRaw, "ru")
            XCTAssertEqual(meeting.speakerNameEvidence["1"], "attendee")
            XCTAssertEqual(meeting.transcriptionModeRaw, "automatic")
            let wire = MeetingSyncDocument.encode(meeting, segments: meeting.segments)
            let roundtrip = try XCTUnwrap(MeetingSyncDocument.decode(wire))
            let copyContainer = try TestSupport.makeInMemoryContainer()
            XCTAssertEqual(MeetingSyncDocument.makeMeeting(roundtrip, in: copyContainer.mainContext).speakerNameEvidence["1"], "attendee")
        }
    }

    @MainActor
    func testOwnershipIdentityFenceSurvivesDiskReopenBeforeInitialization() throws {
        let id = UUID()
        try autoreleasepool {
            let container = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let context = container.mainContext
            context.autosaveEnabled = false
            context.insert(Meeting(id: id, title: "Unpushed", endTime: Date()))
            let ownership = MeetingOwnershipController()
            ownership.configure(context: context) { mutate in mutate(); do { try context.save(); return true } catch { return false } }
            XCTAssertTrue(ownership.observe(account: "A", latch: true))
            XCTAssertFalse(ownership.ready(for: "A"))
        }
        try autoreleasepool {
            let container = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let context = container.mainContext
            let ownership = MeetingOwnershipController()
            ownership.configure(context: context) { mutate in mutate(); do { try context.save(); return true } catch { return false } }
            XCTAssertTrue(ownership.observe(account: "B"))
            let row = try XCTUnwrap(context.fetch(FetchDescriptor<Meeting>()).first)
            XCTAssertEqual(row.id, id); XCTAssertEqual(row.cloudAccountID, "A")
            XCTAssertFalse(ownership.allows(row, account: "B"))
        }
        try autoreleasepool {
            let container = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let state = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<MeetingOwnershipState>()).first)
            XCTAssertEqual(state.observedAccountID, "B"); XCTAssertTrue(state.policyLatched)
            XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<Meeting>()).first?.cloudAccountID, "A")
        }
    }

    @MainActor
    func testPendingCopyReopensAndReidentifiesOnceAfterLostAcknowledgement() throws {
        let originalID = UUID(), destinationID = UUID(), folderID = UUID()
        try autoreleasepool {
            let container = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let context = container.mainContext
            context.autosaveEnabled = false
            let row = Meeting(id: originalID, title: "Saved original", endTime: Date())
            row.cloudAccountID = "A"; row.folderID = folderID
            row.automaticCompletionOwner = "A"; row.automaticCompletionExportedAt = Date()
            row.notes = "Keep notes"; context.insert(row)
            let copies = MeetingAccountCopies(context: context) { mutate in mutate(); do { try context.save(); return true } catch { return false } }
            try copies.prepare(ids: [originalID], source: "A", grant: .init(id: "grant", expiresAt: Date().addingTimeInterval(604800)))
            try copies.bind(grant: "grant", destination: "B")
            let pending = try XCTUnwrap(copies.records().first)
            pending.destinationID = destinationID
            var document = MeetingSyncDocument.encode(row, segments: [])
            document["id"] = destinationID.uuidString.lowercased()
            document["folder_id"] = NSNull(); document["folder_manual"] = NSNull()
            pending.sentDocument = try JSONSerialization.data(withJSONObject: document)
            pending.sentFingerprint = MeetingSyncDocument.fingerprint(of: row)
            try context.save() // crash boundary: request persisted, response not applied
        }
        try autoreleasepool {
            let container = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let context = container.mainContext
            let copies = MeetingAccountCopies(context: context) { mutate in mutate(); do { try context.save(); return true } catch { return false } }
            let pending = try XCTUnwrap(copies.records().first)
            XCTAssertEqual(pending.destinationID, destinationID)
            let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(pending.sentDocument)) as? [String: Any])
            let answer = CloudMeetingState(id: destinationID, revision: 3, deleted: false, updatedAt: nil, document: doc)
            XCTAssertTrue(try copies.reconcile(answer, account: "B"))
            XCTAssertFalse(try copies.reconcile(answer, account: "B"))
        }
        try autoreleasepool {
            let container = try ModelContainer(for: PersistentStore.schema, configurations: ModelConfiguration(url: storeURL))
            let rows = try container.mainContext.fetch(FetchDescriptor<Meeting>())
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.id, destinationID); XCTAssertEqual(row.cloudAccountID, "B")
            XCTAssertEqual(row.notes, "Keep notes"); XCTAssertEqual(row.folderID, folderID); XCTAssertEqual(row.folderLocalOnly, true)
            XCTAssertEqual(row.automaticCompletionOwner, "A"); XCTAssertNotNil(row.automaticCompletionExportedAt)
            XCTAssertEqual(try container.mainContext.fetch(FetchDescriptor<MeetingAccountCopy>()).first?.state, "copied")
            XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<MeetingTombstone>()).isEmpty)
        }
    }

    func testGarbageFileFailsAndIsLeftByteForByteIntact() throws {
        var garbage = Data(count: 4096)
        for i in 0..<garbage.count { garbage[i] = UInt8((i * 31 + 7) & 0xFF) }
        try garbage.write(to: storeURL)

        let state = PersistentStore.open(schema: PersistentStore.schema, url: storeURL)
        guard case .failed(let failure, _) = state else {
            return XCTFail("expected failure opening a non-database file, got ready")
        }
        XCTAssertEqual(failure.category, .corruption, failure.summary)
        XCTAssertEqual(try Data(contentsOf: storeURL), garbage, "the store file must never be modified")
        XCTAssertFalse(failure.summary.contains(NSHomeDirectory()), "log summary must not carry the home path")
    }

    // MARK: Header preflight

    func testForeignHeaderDetection() throws {
        try Data("definitely not sqlite".utf8).write(to: storeURL)
        XCTAssertTrue(PersistentStoreOpenFailure.fileHasForeignHeader(at: storeURL))

        try Data("SQLite format 3\0trailing bytes".utf8).write(to: storeURL)
        XCTAssertFalse(PersistentStoreOpenFailure.fileHasForeignHeader(at: storeURL))

        try Data().write(to: storeURL)
        XCTAssertFalse(PersistentStoreOpenFailure.fileHasForeignHeader(at: storeURL), "an empty file is not evidence of corruption")

        XCTAssertFalse(PersistentStoreOpenFailure.fileHasForeignHeader(at: scratchDirectory.appendingPathComponent("missing.store")))
    }

    // MARK: Classification

    func testMigrationCodesClassifyAsMigration() {
        for code in [NSPersistentStoreIncompatibleVersionHashError, NSMigrationMissingMappingModelError, NSPersistentStoreIncompatibleSchemaError] {
            let error = NSError(domain: NSCocoaErrorDomain, code: code, userInfo: nil)
            let failure = PersistentStoreOpenFailure.classify(error)
            XCTAssertEqual(failure.category, .migration, "code \(code)")
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.domain, NSCocoaErrorDomain)
        }
    }

    func testMigrationIsDetectedThroughAnUnderlyingError() {
        let underlying = NSError(domain: NSCocoaErrorDomain, code: NSMigrationError, userInfo: [NSLocalizedFailureReasonErrorKey: "Cannot migrate store in-place"])
        let wrapper = NSError(domain: "SwiftData.SwiftDataError", code: 1, userInfo: [NSUnderlyingErrorKey: underlying])
        let failure = PersistentStoreOpenFailure.classify(wrapper)
        XCTAssertEqual(failure.category, .migration)
        XCTAssertEqual(failure.domain, NSCocoaErrorDomain)
        XCTAssertEqual(failure.reason, "Cannot migrate store in-place")
    }

    func testSQLiteDomainAndCorruptTextClassifyAsCorruption() {
        let sqlite = NSError(domain: "NSSQLiteErrorDomain", code: 26, userInfo: [NSLocalizedDescriptionKey: "file is not a database"])
        XCTAssertEqual(PersistentStoreOpenFailure.classify(sqlite).category, .corruption)

        let corrupt = NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError, userInfo: nil)
        XCTAssertEqual(PersistentStoreOpenFailure.classify(corrupt).category, .corruption)

        let textual = NSError(domain: "Custom", code: 9, userInfo: [NSLocalizedDescriptionKey: "database disk image is malformed"])
        XCTAssertEqual(PersistentStoreOpenFailure.classify(textual).category, .corruption)
    }

    func testPosixAndFileErrorsClassifyAsIO() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 13, userInfo: nil)
        XCTAssertEqual(PersistentStoreOpenFailure.classify(posix).category, .io)

        let space = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: nil)
        XCTAssertEqual(PersistentStoreOpenFailure.classify(space).category, .io)

        let textual = NSError(domain: "Custom", code: 1, userInfo: [NSLocalizedDescriptionKey: "You don't have permission to save the file"])
        XCTAssertEqual(PersistentStoreOpenFailure.classify(textual).category, .io)
    }

    func testUnrecognisedErrorsClassifyAsUnknown() {
        let error = NSError(domain: "Custom", code: 42, userInfo: [NSLocalizedDescriptionKey: "something else happened"])
        let failure = PersistentStoreOpenFailure.classify(error)
        XCTAssertEqual(failure.category, .unknown)
        XCTAssertEqual(failure.reason, "something else happened")
    }

    func testHeaderPreflightWinsOverAnOpaqueError() throws {
        try Data("not sqlite at all".utf8).write(to: storeURL)
        let opaque = NSError(domain: "SwiftData.SwiftDataError", code: 1, userInfo: nil)
        XCTAssertEqual(PersistentStoreOpenFailure.classify(opaque, storeURL: storeURL).category, .corruption)
        XCTAssertEqual(PersistentStoreOpenFailure.classify(opaque).category, .unknown)
    }

    func testUnreadableStoreOrUnwritableFolderClassifiesAsIO() throws {
        let opaque = NSError(domain: "SwiftData.SwiftDataError", code: 1, userInfo: nil)

        // Existing store the process cannot read.
        try Data("SQLite format 3\0".utf8).write(to: storeURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storeURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: storeURL.path) }
        XCTAssertTrue(PersistentStoreOpenFailure.storeIsInaccessible(at: storeURL))
        XCTAssertEqual(PersistentStoreOpenFailure.classify(opaque, storeURL: storeURL).category, .io)

        // Missing store in a folder the process cannot write (a sandbox denial looks like this).
        let lockedDirectory = scratchDirectory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDirectory.path) }
        let missing = lockedDirectory.appendingPathComponent("missing.store")
        XCTAssertTrue(PersistentStoreOpenFailure.storeIsInaccessible(at: missing))
        XCTAssertEqual(PersistentStoreOpenFailure.classify(opaque, storeURL: missing).category, .io)

        // A missing store in a writable folder is not an access problem.
        XCTAssertFalse(PersistentStoreOpenFailure.storeIsInaccessible(at: scratchDirectory.appendingPathComponent("new.store")))
        XCTAssertEqual(PersistentStoreOpenFailure.classify(opaque, storeURL: scratchDirectory.appendingPathComponent("new.store")).category, .unknown)
    }

    func testReasonRedactsHomeDirectoryAndCapsLength() {
        let path = "/Users/someone/Library/Application Support/default.store"
        let error = NSError(domain: "Custom", code: 1, userInfo: [NSLocalizedFailureReasonErrorKey: "cannot open \(path)\nsecond line"])
        let reason = PersistentStoreOpenFailure.redactedReason(error)
        XCTAssertFalse(reason.contains("/Users/someone"))
        XCTAssertTrue(reason.contains("~/Library/Application Support/default.store"))
        XCTAssertFalse(reason.contains("\n"))

        let long = NSError(domain: "Custom", code: 1, userInfo: [NSLocalizedDescriptionKey: String(repeating: "x", count: 500)])
        XCTAssertEqual(PersistentStoreOpenFailure.redactedReason(long).count, 201)
    }

    func testEveryCategoryHasUserCopy() {
        for category in PersistentStoreOpenFailure.Category.allCases {
            XCTAssertFalse(category.userDescription.isEmpty)
            XCTAssertEqual(category.userDescription, category.userDescription.lowercased(), "recovery copy is lowercase like every other gate screen")
        }
    }

    // MARK: AppState integration

    @MainActor
    func testNotePersistentStorePublishesFailureAndClearsOnReady() throws {
        let appState = AppState()
        let failure = PersistentStoreOpenFailure(category: .corruption, domain: "NSSQLiteErrorDomain", code: 26, reason: "file is not a database")
        appState.notePersistentStore(.failed(failure, readOnly: nil))
        XCTAssertEqual(appState.persistentStoreFailure, failure)

        // Same failure twice is idempotent.
        appState.notePersistentStore(.failed(failure, readOnly: nil))
        XCTAssertEqual(appState.persistentStoreFailure, failure)

        let container = try ModelContainer(for: Meeting.self, TranscriptSegment.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        appState.notePersistentStore(.ready(container))
        XCTAssertNil(appState.persistentStoreFailure)
    }
}

// Stored declarations and initializers copied (blank whitespace normalized) from released 3.11.0
// 9b86e70a:Miniti/Models/Meeting.swift. Computed helpers are deliberately omitted.
// Snapshot SHA256: d83bd2683d79a996fbb4d8348d468c7c949110c9df6949c8bd70cc87e2e78d2a
private enum ReleasedStore311 {
@Model
final class Meeting {
    var id: UUID
    var title: String
    var startTime: Date
    var endTime: Date?
    @Relationship(deleteRule: .cascade) var segments: [TranscriptSegment]
    var summaryText: String?
    var actionItems: [String]
    var keyDecisions: [String]
    var topics: [String]
    var discussionFlow: [String] = []
    var notes: String = ""
    var transcriptEditedAt: Date?
    /// Name of the markdown file this meeting was last exported as, so a later export
    /// after a rename replaces it instead of leaving two files (2.11.0).
    var lastExportedMarkdownFilename: String?
    /// Device-local webhook handoff. Never encoded into the cloud document.
    var webhookCompletionJSON: String?
    /// Device-local completed export checkpoint, never synced.
    var automaticCompletionExportedAt: Date?
    var automaticCompletionMarkdownExportedAt: Date?
    /// Snapshot of the export choice at Stop. Enabling exports later is not a bulk export.
    var automaticCompletionMarkdownRequested: Bool?
    var automaticCompletionMarkdownFingerprint: String?
    /// A recovered resumed draft must wait for a new Stop before refreshing exports.
    var automaticCompletionSuspended: Bool?
    var automaticCompletionID: UUID?
    var automaticCompletionOwner: String?
    var transcriptRevision: Int = 0
    var isPinned: Bool = false
    var insightsUpdatedAt: Date?

    var managedSessionId: String?
    var language: String = "en"

    var folderID: UUID?
    var folderManual: Bool?
    var folderLocalOnly: Bool?
    /// Baseline content for a pending folder-only edit; never sent over sync.
    var folderEditContentFingerprint: String?
    /// Last accepted cloud components, for independent content/folder merges. Local only.
    var syncedContentFingerprint: String?
    var syncedFolderFingerprint: String?
    var calendarEventId: String?
    /// The calendar event's own title, kept even if the meeting is renamed, so `title:`
    /// search finds the call by what the calendar called it (2.11.0; nil before).
    var calendarEventTitle: String?
    var attendeesJSON: String?

    // Import provenance. Optional fields keep existing SwiftData stores lightweight-migratable.
    var externalSource: String?
    var externalID: String?
    var externalURL: String?
    var importedAt: Date?
    /// Where the audio was captured (`RecordingDevice` raw value), set when a recording starts
    /// and carried through the cloud as `recorded_on`. Nil for meetings from before 3.1.0,
    /// which the device filter therefore never matches.
    var recordedOnRaw: String?

    // MEDDPICC fields
    var meddpiccMetrics: String?
    var meddpiccEconomicBuyer: String?
    var meddpiccDecisionCriteria: String?
    var meddpiccDecisionProcess: String?
    var meddpiccPaperProcess: String?
    var meddpiccIdentifiedPain: String?
    var meddpiccChampion: String?
    var meddpiccCompetition: String?

    // Suggested questions (JSON-encoded [SuggestedQuestion])
    var suggestedQuestionsJSON: String?

    // Templates specialist view: which built-in template this meeting uses, and its filled
    // sections (JSON-encoded [String: String], section key -> text). Optional columns keep
    // existing stores lightweight-migratable.
    var insightTemplateID: String?
    var templateSectionsJSON: String?
    // JSON-encoded InsightTemplate for custom templates, so a meeting keeps rendering its
    // sections after the template is edited or deleted (2.9.0). Nil for built-ins.
    var templateDefinitionJSON: String?

    // Docs topics + their resolved lookup cards (JSON-encoded [DocTopic])
    var docTopicsJSON: String?

    // Inferred speaker names (JSON-encoded [String: String] where key is speaker ID as string)
    var speakerNamesJSON: String?

    // Speaker IDs (as strings) that the user has manually named/overridden.
    // Present entries — even if the name is the same as the inference — are excluded
    // from automatic inference merges. JSON-encoded [String] for backward compat.
    var speakerOverridesJSON: String?
    /// Speaker id to attendee email, only for picks made by hand or received from another device
    /// (3.2.0). Matches derived from the name and the attendee list are computed on read, see
    /// `speakerEmail(for:)`, so they follow a rename without bookkeeping.
    var speakerEmailsJSON: String?

    // Legacy single-speaker "self" marker. Kept for SwiftData backward compat with meetings
    // saved before multi-self support landed. New code should read/write `selfSpeakerIDs`.
    var selfSpeakerID: Int?

    // All speaker IDs the user has marked as themselves ("You"). JSON-encoded [Int].
    // Supports the case where diarization splits one person across multiple speaker IDs —
    // marking each of those IDs as "You" unifies their training stats and transcript label.
    var selfSpeakerIDsJSON: String?

    // Optional internal environment inference (InferredMeetingEnvironment raw value).
    // Diagnostic metadata only — never user-facing, never required to load, trim,
    // export, search, or regenerate insights. Nil (all legacy meetings) = unknown.
    var inferredEnvironmentRaw: String?

    // Cloud sync bookkeeping (3.0.0). All optional or defaulted so existing stores
    // lightweight-migrate; none of it is read while cloud sync is off.
    /// When the meeting last changed on any device, the last-writer-wins key on the wire.
    /// Set by the sync engine when it notices a fingerprint change, or from the server.
    var updatedAt: Date?
    /// When this device last agreed with the cloud copy.
    var syncedAt: Date?
    /// Server revision of the cloud copy this device last saw; 0 = never synced.
    var cloudRevision: Int = 0
    /// Fingerprint of the content the cloud copy holds (what was last pushed or pulled).
    var syncFingerprint: String?
    /// Fingerprint the engine last observed locally; a difference from `syncFingerprint`
    /// means the meeting is dirty.
    var localFingerprint: String?
    /// Never upload this meeting. Set for meetings recorded under private mode and by the
    /// per-meeting "Keep off the cloud" action.
    var syncExcluded: Bool = false
    /// Explicit user request to put a retained local original back after cloud deletion.
    /// Never populated from a downloaded sync document.
    var cloudRestoreRequested: Bool = false
    /// `skipped_too_large` or nil. Shown in Settings → Cloud.
    var syncStateRaw: String?
    /// Fields from another client (Linux) this build does not model, echoed back untouched.
    var syncExtraJSON: String?

    init(
        id: UUID = UUID(),
        title: String = "new",
        startTime: Date = Date(),
        endTime: Date? = nil,
        segments: [TranscriptSegment] = [],
        summaryText: String? = nil,
        actionItems: [String] = [],
        keyDecisions: [String] = [],
        topics: [String] = [],
        discussionFlow: [String] = [],
        notes: String = "",
        transcriptEditedAt: Date? = nil,
        transcriptRevision: Int = 0,
        isPinned: Bool = false,
        insightsUpdatedAt: Date? = nil,
        externalSource: String? = nil,
        externalID: String? = nil,
        externalURL: String? = nil,
        importedAt: Date? = nil,
        meddpiccMetrics: String? = nil,
        meddpiccEconomicBuyer: String? = nil,
        meddpiccDecisionCriteria: String? = nil,
        meddpiccDecisionProcess: String? = nil,
        meddpiccPaperProcess: String? = nil,
        meddpiccIdentifiedPain: String? = nil,
        meddpiccChampion: String? = nil,
        meddpiccCompetition: String? = nil
    ) {
        self.id = id
        self.title = title
        self.startTime = startTime
        self.endTime = endTime
        self.segments = segments
        self.summaryText = summaryText
        self.actionItems = actionItems
        self.keyDecisions = keyDecisions
        self.topics = topics
        self.discussionFlow = discussionFlow
        self.notes = notes
        self.transcriptEditedAt = transcriptEditedAt
        self.transcriptRevision = transcriptRevision
        self.isPinned = isPinned
        self.insightsUpdatedAt = insightsUpdatedAt
        self.externalSource = externalSource
        self.externalID = externalID
        self.externalURL = externalURL
        self.importedAt = importedAt
        self.meddpiccMetrics = meddpiccMetrics
        self.meddpiccEconomicBuyer = meddpiccEconomicBuyer
        self.meddpiccDecisionCriteria = meddpiccDecisionCriteria
        self.meddpiccDecisionProcess = meddpiccDecisionProcess
        self.meddpiccPaperProcess = meddpiccPaperProcess
        self.meddpiccIdentifiedPain = meddpiccIdentifiedPain
        self.meddpiccChampion = meddpiccChampion
        self.meddpiccCompetition = meddpiccCompetition
    }
}
@Model
final class TranscriptSegment {
    var id: UUID
    var text: String
    var speaker: Int
    var timestamp: TimeInterval
    var isFinal: Bool
    var confidence: Double
    /// Explicit capture source (TranscriptSource raw value). Optional and additive so
    /// existing stores lightweight-migrate; nil (all legacy segments) falls back to the
    /// reserved mic ID range where source matters.
    var sourceRaw: String?

    init(
        id: UUID = UUID(),
        text: String,
        speaker: Int = 0,
        timestamp: TimeInterval,
        isFinal: Bool = false,
        confidence: Double = 1.0,
        sourceRaw: String? = nil
    ) {
        self.id = id
        self.text = text
        self.speaker = speaker
        self.timestamp = timestamp
        self.isFinal = isFinal
        self.confidence = confidence
        self.sourceRaw = sourceRaw
    }
}
// Exact stored tombstone model from 9b86e70a; it must not acquire new client fields.
@Model
final class MeetingTombstone {
    var id: UUID
    var deletedAt: Date
    /// The cloud revision this device last saw, sent as `base_revision`.
    var cloudRevision: Int

    init(id: UUID, deletedAt: Date = Date(), cloudRevision: Int) {
        self.id = id
        self.deletedAt = deletedAt
        self.cloudRevision = cloudRevision
    }
}

}
