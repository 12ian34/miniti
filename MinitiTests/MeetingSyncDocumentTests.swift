import Foundation
import SwiftData
import XCTest
#if IOS_TEST_TARGET
@testable import MinitiMobile
#else
@testable import miniti
#endif

/// The wire form of a meeting (3.0.0): every field survives a round trip, ids are lowercase,
/// unknown fields from another client are echoed, and the fingerprint moves only when
/// something that syncs moves.
@MainActor
final class MeetingSyncDocumentTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUp() async throws {
        container = try TestSupport.makeInMemoryContainer()
        context = ModelContext(container)
    }

    func testSpeakerIdentityEvidenceIsOptionalAndPreservedWithoutPromotingOldNames() throws {
        let original = sampleMeeting()
        original.speakerNameEvidence = ["0": "calendar", "1": "future"]
        let doc = MeetingSyncDocument.encode(original, segments: original.segments)
        let copy = MeetingSyncDocument.makeMeeting(try XCTUnwrap(MeetingSyncDocument.decode(doc)), in: context)
        XCTAssertEqual(copy.speakerNameEvidence, original.speakerNameEvidence)
        var old = doc; old.removeValue(forKey: "speaker_name_evidence")
        MeetingSyncDocument.apply(try XCTUnwrap(MeetingSyncDocument.decode(old)), to: copy, in: context, replaceSegments: true)
        XCTAssertTrue(copy.speakerNameEvidence.isEmpty)
        XCTAssertEqual(copy.speakerNames, original.speakerNames)
    }

    func testOptionalLanguageEvidenceRoundTripsWithoutChangingTextOrSummaryLanguage() throws {
        let original = sampleMeeting()
        original.language = "en"
        original.transcriptionModeRaw = "automatic"
        original.segments[0].languageCodeRaw = "ru"
        original.segments[0].languageEvidenceRaw = "detected"
        original.segments[1].languageEvidenceRaw = "mixed"
        let document = MeetingSyncDocument.encode(original, segments: original.segments)
        let decoded = try XCTUnwrap(MeetingSyncDocument.decode(document))
        let copy = MeetingSyncDocument.makeMeeting(decoded, in: context)
        XCTAssertEqual(copy.language, "en")
        XCTAssertEqual(copy.transcriptionModeRaw, "automatic")
        XCTAssertEqual(copy.segments.first { $0.id == original.segments[0].id }?.languageCodeRaw, "ru")
        XCTAssertEqual(copy.segments.first { $0.id == original.segments[1].id }?.languageEvidenceRaw, "mixed")
        XCTAssertEqual(copy.fullTranscript, original.fullTranscript)
        var oldEdit = document
        oldEdit.removeValue(forKey: "transcription_mode")
        oldEdit["segments"] = (document["segments"] as! [[String: Any]]).map { segment in
            var segment = segment; segment.removeValue(forKey: "language_code"); segment.removeValue(forKey: "language_evidence"); return segment
        }
        MeetingSyncDocument.apply(try XCTUnwrap(MeetingSyncDocument.decode(oldEdit)), to: copy, in: context, replaceSegments: true)
        XCTAssertNil(copy.transcriptionModeRaw)
        XCTAssertTrue(copy.segments.allSatisfy { $0.languageCodeRaw == nil && $0.languageEvidenceRaw == nil })
        XCTAssertEqual(copy.language, "en")
        XCTAssertEqual(copy.fullTranscript, original.fullTranscript)
    }

    func testFixedEvidenceCompactsAtSyncCapWhileMixedEvidenceIsPreserved() throws {
        let meeting = sampleMeeting()
        let segments = (0..<1200).map { index in
            TranscriptSegment(text: String(repeating: "word ", count: 280), speaker: 0, timestamp: Double(index * 5), isFinal: true, languageCodeRaw: "fr", languageEvidenceRaw: "fixed")
        }
        func bytes(_ doc: [String: Any]) throws -> Int { try JSONSerialization.data(withJSONObject: doc).count }
        meeting.transcriptionModeRaw = "fixed" // Home selection is still legacy-equivalent.
        let compact = MeetingSyncDocument.encode(meeting, segments: segments)
        XCTAssertLessThan(try bytes(compact), 2_000_000)
        XCTAssertNil((compact["segments"] as? [[String: Any]])?.first?["language_evidence"])
        meeting.transcriptionModeRaw = "automatic"
        segments[0].languageCodeRaw = nil; segments[0].languageEvidenceRaw = "mixed"
        let explicit = MeetingSyncDocument.encode(meeting, segments: segments)
        XCTAssertEqual((explicit["segments"] as? [[String: Any]])?.first?["language_evidence"] as? String, "mixed")
        XCTAssertGreaterThan(try bytes(explicit), try bytes(compact))
        XCTAssertLessThan(try bytes(explicit), 2_000_000)
        meeting.notes = String(repeating: "x", count: 2_000_000 - (try bytes(compact)) - 20)
        meeting.transcriptionModeRaw = nil
        segments[0].languageCodeRaw = "fr"; segments[0].languageEvidenceRaw = "fixed"
        XCTAssertLessThan(try bytes(MeetingSyncDocument.encode(meeting, segments: segments)), 2_000_000)
        meeting.transcriptionModeRaw = "automatic"
        XCTAssertGreaterThan(try bytes(MeetingSyncDocument.encode(meeting, segments: segments)), 2_000_000, "Do not discard mixed/switch evidence to evade the existing 413 path")
    }

    func testMarkdownIdentityTracksTemplateAndSpeakerContextButNotAccounting() {
        let meeting = sampleMeeting()
        let initial = MeetingSyncDocument.markdownFingerprint(of: meeting)
        meeting.managedSessionId = "another-session"
        meeting.insightsUpdatedAt = Date()
        XCTAssertEqual(MeetingSyncDocument.markdownFingerprint(of: meeting), initial)
        meeting.insightTemplateID = "different-built-in"
        let changedTemplate = MeetingSyncDocument.markdownFingerprint(of: meeting)
        XCTAssertNotEqual(changedTemplate, initial)
        meeting.inferredEnvironmentRaw = "different-speaker-context"
        XCTAssertNotEqual(MeetingSyncDocument.markdownFingerprint(of: meeting), changedTemplate)
    }

    func testUpgradeQueryExcludesNeverSyncedHistoryAndCurrentBaselines() throws {
        for index in 0..<100 { context.insert(Meeting(title: "Local \(index)")) }
        let legacy = Meeting(title: "Legacy synced"); legacy.cloudRevision = 1
        let current = Meeting(title: "Current synced"); current.cloudRevision = 1; current.syncedFolderFingerprint = "baseline"
        context.insert(legacy); context.insert(current); try context.save()
        let fetched = try context.fetch(MeetingSyncDocument.legacyFolderMigrationDescriptor)
        XCTAssertEqual(fetched.map(\.id), [legacy.id])
        XCTAssertFalse(context.hasChanges)
    }

    func testUpgradePromotesFolderExtrasWithoutResurrectingExplicitUnfiled() throws {
        let meeting = sampleMeeting()
        let folder = UUID()
        meeting.syncExtraJSON = "{\"folder_id\":\"\(folder.uuidString.lowercased())\",\"folder_manual\":true,\"future_field\":42}"
        MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        XCTAssertEqual(meeting.folderID, folder)
        XCTAssertEqual(meeting.folderManual, true)
        meeting.notes = "Edited after upgrade"
        XCTAssertEqual(MeetingSyncDocument.encode(meeting, segments: []) ["folder_id"] as? String, folder.uuidString.lowercased())
        meeting.folderID = nil; meeting.folderManual = true
        MeetingSyncDocument.promoteLegacyFolderFields(meeting)
        let document = MeetingSyncDocument.encode(meeting, segments: [])
        XCTAssertTrue(document["folder_id"] is NSNull)
        XCTAssertEqual(document["future_field"] as? Int, 42)
    }

    private func sampleMeeting() -> Meeting {
        let meeting = Meeting(
            id: UUID(uuidString: "0F1E2D3C-4B5A-4C6D-8E7F-9A0B1C2D3E4F")!,
            title: "Budget review",
            startTime: Date(timeIntervalSince1970: 1_790_000_000),
            endTime: Date(timeIntervalSince1970: 1_790_001_800),
            segments: [
                TranscriptSegment(id: UUID(uuidString: "2B3C4D5E-6F7A-4B8C-9D0E-1F2A3B4C5D6E")!, text: "Hello everyone", speaker: 0, timestamp: 0.5, isFinal: true, confidence: 0.98, sourceRaw: "system"),
                TranscriptSegment(text: "Hi", speaker: DeepgramService.micSpeakerID, timestamp: 2.0, isFinal: true, confidence: 1.0, sourceRaw: "microphone"),
            ],
            summaryText: "We agreed the budget.",
            actionItems: ["Send the deck"],
            keyDecisions: ["Ship in March"],
            topics: ["budget"],
            discussionFlow: ["intro", "numbers"],
            notes: "Prep notes",
            isPinned: true,
            meddpiccMetrics: "20% faster"
        )
        meeting.language = "fr"
        meeting.calendarEventTitle = "Budget sync"
        meeting.calendarEventId = "evt_1"
        meeting.speakerNames = ["0": "Sasha"]
        meeting.speakerOverrides = ["0"]
        meeting.selfSpeakerIDs = [DeepgramService.micSpeakerID]
        meeting.attendees = [MeetingAttendee(email: "sasha@example.com", displayName: "Sasha Petrov", domain: "example.com", responseStatus: "accepted", isOrganizer: true, isSelf: false)]
        meeting.suggestedQuestions = [SuggestedQuestion(question: "Why March?", type: "challenge", context: "timing")]
        meeting.externalSource = "granola"
        meeting.externalID = "csv-1"
        meeting.importedAt = Date(timeIntervalSince1970: 1_790_002_000)
        meeting.transcriptRevision = 2
        meeting.updatedAt = Date(timeIntervalSince1970: 1_790_003_000)
        context.insert(meeting)
        return meeting
    }

    func testEncodeProducesLowercaseIdsAndEveryField() throws {
        let meeting = sampleMeeting()
        let doc = MeetingSyncDocument.encode(meeting, segments: meeting.segments)
        XCTAssertEqual(doc["schema_version"] as? Int, 1)
        XCTAssertEqual(doc["id"] as? String, "0f1e2d3c-4b5a-4c6d-8e7f-9a0b1c2d3e4f")
        XCTAssertEqual(doc["title"] as? String, "Budget review")
        XCTAssertEqual(doc["language"] as? String, "fr")
        XCTAssertEqual(doc["pinned"] as? Bool, true)
        XCTAssertEqual(doc["transcript_revision"] as? Int, 2)
        XCTAssertEqual(doc["updated_at"] as? String, "2026-09-21T15:03:20.000Z")
        let segments = try XCTUnwrap(doc["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0]["id"] as? String, "2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e")
        XCTAssertEqual(segments[0]["speaker"] as? Int, 0)
        XCTAssertEqual(segments[1]["speaker"] as? Int, DeepgramService.micSpeakerID)
        XCTAssertEqual(segments[1]["source"] as? String, "microphone")
        XCTAssertEqual(doc["speaker_names"] as? [String: String], ["0": "Sasha"])
        XCTAssertEqual(doc["self_speaker_ids"] as? [Int], [DeepgramService.micSpeakerID])
        let meddpicc = try XCTUnwrap(doc["meddpicc"] as? [String: Any])
        XCTAssertEqual(meddpicc["metrics"] as? String, "20% faster")
        XCTAssertTrue(meddpicc["champion"] is NSNull)
        let attendees = try XCTUnwrap(doc["attendees"] as? [[String: Any]])
        XCTAssertEqual(attendees.first?["name"] as? String, "Sasha Petrov")
        XCTAssertEqual(attendees.first?["is_organizer"] as? Bool, true)
        let questions = try XCTUnwrap(doc["questions"] as? [[String: Any]])
        XCTAssertEqual(questions.first?["question"] as? String, "Why March?")
        XCTAssertEqual(doc["external_id"] as? String, "csv-1")
        XCTAssertNoThrow(try MeetingSyncDocument.encodeData(meeting, segments: meeting.segments))
    }

    func testRoundTripThroughApplyKeepsEveryField() throws {
        let original = sampleMeeting()
        let doc = MeetingSyncDocument.encode(original, segments: original.segments)
        let decoded = try XCTUnwrap(MeetingSyncDocument.decode(doc))
        let copy = MeetingSyncDocument.makeMeeting(decoded, in: context)
        XCTAssertEqual(copy.id, original.id)
        XCTAssertEqual(copy.title, original.title)
        XCTAssertEqual(copy.calendarEventTitle, "Budget sync")
        XCTAssertEqual(copy.startTime, original.startTime)
        XCTAssertEqual(copy.endTime, original.endTime)
        XCTAssertEqual(copy.updatedAt, original.updatedAt)
        XCTAssertEqual(copy.language, "fr")
        XCTAssertTrue(copy.isPinned)
        XCTAssertEqual(copy.transcriptRevision, 2)
        XCTAssertEqual(copy.segments.count, 2)
        XCTAssertEqual(Set(copy.segments.map(\.id)), Set(original.segments.map(\.id)))
        XCTAssertEqual(copy.segments.sorted { $0.timestamp < $1.timestamp }.map(\.text), ["Hello everyone", "Hi"])
        XCTAssertEqual(copy.speakerNames, ["0": "Sasha"])
        XCTAssertEqual(copy.speakerOverrides, ["0"])
        XCTAssertEqual(copy.selfSpeakerIDs, [DeepgramService.micSpeakerID])
        XCTAssertEqual(copy.summaryText, "We agreed the budget.")
        XCTAssertEqual(copy.actionItems, ["Send the deck"])
        XCTAssertEqual(copy.keyDecisions, ["Ship in March"])
        XCTAssertEqual(copy.topics, ["budget"])
        XCTAssertEqual(copy.discussionFlow, ["intro", "numbers"])
        XCTAssertEqual(copy.notes, "Prep notes")
        XCTAssertEqual(copy.meddpiccMetrics, "20% faster")
        XCTAssertNil(copy.meddpiccChampion)
        XCTAssertEqual(copy.suggestedQuestions.first?.question, "Why March?")
        XCTAssertEqual(copy.attendees.first?.displayName, "Sasha Petrov")
        XCTAssertEqual(copy.attendees.first?.responseStatus, "accepted")
        XCTAssertEqual(copy.externalSource, "granola")
        XCTAssertEqual(copy.externalID, "csv-1")
        XCTAssertEqual(copy.importedAt, original.importedAt)
        XCTAssertEqual(copy.calendarEventId, "evt_1")
        XCTAssertNil(copy.syncExtraJSON)
        XCTAssertEqual(MeetingSyncDocument.fingerprint(of: copy), MeetingSyncDocument.fingerprint(of: original))
    }

    func testUnknownFieldsFromAnotherClientAreEchoedAndUppercaseIdsParse() throws {
        let meeting = sampleMeeting()
        var doc = MeetingSyncDocument.encode(meeting, segments: meeting.segments)
        doc["id"] = (doc["id"] as! String).uppercased()
        doc["investigations"] = [["topic": "pricing"]]
        doc["join_url"] = "https://meet.example"
        doc["created_at"] = "2026-09-21T03:00:00.000Z"
        let decoded = try XCTUnwrap(MeetingSyncDocument.decode(doc))
        XCTAssertEqual(decoded.id, meeting.id)
        MeetingSyncDocument.apply(decoded, to: meeting, in: context, replaceSegments: false)
        let extra = try XCTUnwrap(meeting.syncExtraJSON)
        XCTAssertTrue(extra.contains("pricing"))
        XCTAssertTrue(extra.contains("join_url"))
        let again = MeetingSyncDocument.encode(meeting, segments: meeting.segments)
        XCTAssertEqual((again["investigations"] as? [[String: String]])?.first?["topic"], "pricing")
        XCTAssertEqual(again["join_url"] as? String, "https://meet.example")
        XCTAssertEqual(again["created_at"] as? String, "2026-09-21T03:00:00.000Z")
        XCTAssertEqual(again["id"] as? String, "0f1e2d3c-4b5a-4c6d-8e7f-9a0b1c2d3e4f")
    }

    func testDecodeRejectsDocumentsTheEngineCannotApply() {
        XCTAssertNil(MeetingSyncDocument.decode(["id": "nope", "updated_at": "2026-01-01T00:00:00Z", "start_time": "2026-01-01T00:00:00Z", "segments": []]))
        XCTAssertNil(MeetingSyncDocument.decode(["id": UUID().uuidString, "start_time": "2026-01-01T00:00:00Z", "segments": []]))
        XCTAssertNil(MeetingSyncDocument.decode(["id": UUID().uuidString, "updated_at": "2026-01-01T00:00:00Z", "start_time": "2026-01-01T00:00:00Z"]))
        XCTAssertNil(MeetingSyncDocument.decode(["id": UUID().uuidString, "updated_at": "2026-01-01T00:00:00Z", "start_time": "2026-01-01T00:00:00Z", "segments": []]), "no end time: a live meeting elsewhere, never applied")
        XCTAssertNotNil(MeetingSyncDocument.decode(["id": UUID().uuidString, "updated_at": "2026-01-01T00:00:00Z", "start_time": "2026-01-01T00:00:00Z", "end_time": "2026-01-01T00:30:00Z", "segments": []]))
    }

    func testApplyWithoutReplacingSegmentsKeepsRowsAndUpdatesScalars() throws {
        let meeting = sampleMeeting()
        let before = Set(meeting.segments.map(\.id))
        var doc = MeetingSyncDocument.encode(meeting, segments: meeting.segments)
        doc["title"] = "Renamed"
        doc["pinned"] = false
        doc["segments"] = []
        let decoded = try XCTUnwrap(MeetingSyncDocument.decode(doc))
        MeetingSyncDocument.apply(decoded, to: meeting, in: context, replaceSegments: false)
        XCTAssertEqual(meeting.title, "Renamed")
        XCTAssertFalse(meeting.isPinned)
        XCTAssertEqual(Set(meeting.segments.map(\.id)), before)
        MeetingSyncDocument.apply(decoded, to: meeting, in: context, replaceSegments: true)
        XCTAssertEqual(meeting.segments.count, 0)
    }

    func testFolderlessUpgradeKeepsThe370Fingerprint() {
        let meeting = Meeting(title: "Baseline", startTime: Date(timeIntervalSince1970: 1000), endTime: Date(timeIntervalSince1970: 1060))
        // Captured from the 3.7.0 fingerprint field sequence, including empty MEDDPICC separators.
        let baseline = "2d94872f07316db0"
        XCTAssertEqual(MeetingSyncDocument.fingerprint(of: meeting), baseline)
        meeting.folderManual = false
        XCTAssertEqual(MeetingSyncDocument.fingerprint(of: meeting), baseline)
        meeting.folderID = UUID(); meeting.folderLocalOnly = true
        XCTAssertEqual(MeetingSyncDocument.fingerprint(of: meeting), baseline)
        meeting.folderLocalOnly = false
        XCTAssertNotEqual(MeetingSyncDocument.fingerprint(of: meeting), baseline)
        meeting.folderID = nil; meeting.folderManual = true
        XCTAssertNotEqual(MeetingSyncDocument.fingerprint(of: meeting), baseline)
    }

    func testFingerprintMovesOnlyWithSyncedFields() {
        let meeting = sampleMeeting()
        let base = MeetingSyncDocument.fingerprint(of: meeting)
        XCTAssertEqual(base, MeetingSyncDocument.fingerprint(of: meeting))
        meeting.lastExportedMarkdownFilename = "x.md"
        meeting.syncedAt = Date()
        meeting.cloudRevision = 4
        XCTAssertEqual(MeetingSyncDocument.fingerprint(of: meeting), base, "bookkeeping and export names never move the fingerprint")
        meeting.isPinned = false
        let pinned = MeetingSyncDocument.fingerprint(of: meeting)
        XCTAssertNotEqual(pinned, base)
        meeting.setSpeakerName(id: "0", name: "Alex")
        XCTAssertNotEqual(MeetingSyncDocument.fingerprint(of: meeting), pinned)
        let afterName = MeetingSyncDocument.fingerprint(of: meeting)
        meeting.markTranscriptEdited()
        XCTAssertNotEqual(MeetingSyncDocument.fingerprint(of: meeting), afterName, "trims bump the revision, which the fingerprint tracks")
    }

    func testFallbackUpdatedAtIsTheLatestOwnTimestamp() {
        let meeting = sampleMeeting()
        meeting.updatedAt = nil
        meeting.insightsUpdatedAt = Date(timeIntervalSince1970: 1_790_009_000)
        XCTAssertEqual(MeetingSyncDocument.fallbackUpdatedAt(meeting), Date(timeIntervalSince1970: 1_790_009_000))
        let doc = MeetingSyncDocument.encode(meeting, segments: [])
        XCTAssertEqual(doc["updated_at"] as? String, "2026-09-21T16:43:20.000Z")
    }
}


// MARK: - Shared wire fixture

extension MeetingSyncDocumentTests {
    static let sharedFixture = ContractFixtures.meeting

    func testSharedFixtureRoundTripsThroughTheModelWithEveryFieldAndTheExtras() throws {
        let data = Data(Self.sharedFixture.utf8)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let decoded = try XCTUnwrap(MeetingSyncDocument.decode(original))
        let meeting = MeetingSyncDocument.makeMeeting(decoded, in: context)
        XCTAssertEqual(meeting.title, "Budget review")
        XCTAssertEqual(meeting.language, "fr")
        XCTAssertTrue(meeting.isPinned)
        XCTAssertEqual(meeting.transcriptRevision, 2)
        XCTAssertEqual(meeting.segments.count, 2)
        XCTAssertEqual(meeting.selfSpeakerIDs, [1000])
        XCTAssertEqual(meeting.templateSections["budget"], "20k")
        XCTAssertEqual(meeting.insightTemplateID, "bant")
        XCTAssertEqual(meeting.externalID, "csv-1")
        XCTAssertEqual(meeting.managedSessionId, "sess_1")
        XCTAssertEqual(meeting.inferredEnvironmentRaw, "online")
        XCTAssertEqual(meeting.recordingDevice, .mac)
        XCTAssertEqual(meeting.speakerEmails["0"], "sasha@example.com")
        XCTAssertEqual(meeting.attendees.first?.displayName, "Sasha Petrov")
        XCTAssertEqual(meeting.suggestedQuestions.first?.priority, "high")
        let back = MeetingSyncDocument.encode(meeting, segments: meeting.segments)
        let normalised = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: back)) as? [String: Any])
        for key in original.keys {
            let a = original[key] as? NSObject
            let b = normalised[key] as? NSObject
            XCTAssertEqual(a, b, "field \(key) survives the round trip")
        }
    }
}
