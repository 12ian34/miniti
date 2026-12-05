import Foundation
import SwiftData

/// The wire form of a meeting for cloud sync (schema_version 1), shared with the backend and
/// the Linux client (`../miniti-api/docs/agents/08-cloud.md`). Pure functions over `Meeting`
/// and its segments: encode to JSON, apply a document to a model, and a cheap fingerprint the
/// engine uses to notice local edits without hashing the transcript.
///
/// JSON-string columns on `Meeting` (questions, doc topics, attendees, template) travel as
/// their decoded JSON so no field is re-modelled here; fields another client sends that this
/// build does not know are kept in `syncExtraJSON` and echoed back.
enum MeetingSyncDocument {
    static let schemaVersion = 1

    /// Keys this build owns. Anything else in an incoming document is kept as "extra" and
    /// echoed back, `created_at` among them (Linux sets it; this build fills it from the start
    /// time only when absent).
    static let knownKeys: Set<String> = [
        "folder_id", "folder_manual", "schema_version", "id", "title", "calendar_event_title", "start_time", "end_time", "updated_at",
        "language", "transcription_mode", "pinned", "transcript_revision", "transcript_edited_at", "segments", "speaker_names", "speaker_name_evidence", "speaker_overrides",
        "self_speaker_ids", "summary", "action_items", "key_decisions", "topics", "discussion_flow", "notes", "insights_updated_at",
        "meddpicc", "questions", "doc_topics", "template", "external_source", "external_id", "external_url", "imported_at",
        "managed_session_id", "calendar_event_id", "attendees", "inferred_environment", "recorded_on", "speaker_emails",
    ]

    // MARK: Dates

    // ISO8601DateFormatter is thread-safe; the compiler cannot see that.
    nonisolated(unsafe) static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plainFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func string(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        return formatter.string(from: date)
    }

    static func orNull(_ value: String?) -> Any {
        value ?? NSNull()
    }

    static func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        return formatter.date(from: s) ?? plainFormatter.date(from: s)
    }

    // MARK: Encode

    /// The document for `meeting`. `segments` are passed explicitly so callers decide what
    /// they load; pass `meeting.segments` for the saved meeting.
    static func encode(_ meeting: Meeting, segments: [TranscriptSegment]) -> [String: Any] {
        var doc: [String: Any] = extras(from: meeting)
        doc["schema_version"] = schemaVersion
        doc["id"] = meeting.id.uuidString.lowercased()
        doc["title"] = meeting.title
        doc["calendar_event_title"] = orNull(meeting.calendarEventTitle)
        doc["start_time"] = string(meeting.startTime)
        doc["end_time"] = string(meeting.endTime)
        if doc["created_at"] == nil { doc["created_at"] = string(meeting.startTime) }
        doc["updated_at"] = string(meeting.updatedAt ?? fallbackUpdatedAt(meeting))
        doc["language"] = meeting.language
        doc["transcription_mode"] = meeting.transcriptionModeRaw
        // A never-switched fixed meeting can use the identical legacy calculation,
        // avoiding repeated metadata pushing a long document over the 2 MB cap.
        let compactLanguage = meeting.transcriptionModeRaw != "automatic" && segments.allSatisfy {
            $0.languageEvidenceRaw == "fixed" && $0.languageCodeRaw == meeting.language
        }
        doc["pinned"] = meeting.isPinned
        doc["transcript_revision"] = meeting.transcriptRevision
        doc["transcript_edited_at"] = string(meeting.transcriptEditedAt)
        doc["segments"] = segments
            .sorted { ($0.timestamp, $0.id.uuidString) < ($1.timestamp, $1.id.uuidString) }
            .map { segment -> [String: Any] in
                var s: [String: Any] = [:]
                s["id"] = segment.id.uuidString.lowercased()
                s["speaker"] = segment.speaker
                s["text"] = segment.text
                s["start"] = segment.timestamp
                s["final"] = segment.isFinal
                s["confidence"] = segment.confidence
                s["source"] = orNull(segment.sourceRaw)
                if !compactLanguage {
                    s["language_code"] = segment.languageCodeRaw
                    s["language_evidence"] = segment.languageEvidenceRaw
                }
                return s
            }
        doc["speaker_names"] = meeting.speakerNames
        doc["speaker_name_evidence"] = meeting.speakerNameEvidence
        doc["speaker_overrides"] = Array(meeting.speakerOverrides).sorted()
        doc["speaker_emails"] = meeting.resolvedSpeakerEmails
        doc["self_speaker_ids"] = Array(meeting.selfSpeakerIDs).sorted()
        doc["summary"] = orNull(meeting.summaryText)
        doc["action_items"] = meeting.actionItems
        doc["key_decisions"] = meeting.keyDecisions
        doc["topics"] = meeting.topics
        doc["discussion_flow"] = meeting.discussionFlow
        doc["notes"] = meeting.notes
        doc["insights_updated_at"] = string(meeting.insightsUpdatedAt)
        var meddpicc: [String: Any] = [:]
        meddpicc["metrics"] = orNull(meeting.meddpiccMetrics)
        meddpicc["economic_buyer"] = orNull(meeting.meddpiccEconomicBuyer)
        meddpicc["decision_criteria"] = orNull(meeting.meddpiccDecisionCriteria)
        meddpicc["decision_process"] = orNull(meeting.meddpiccDecisionProcess)
        meddpicc["paper_process"] = orNull(meeting.meddpiccPaperProcess)
        meddpicc["identified_pain"] = orNull(meeting.meddpiccIdentifiedPain)
        meddpicc["champion"] = orNull(meeting.meddpiccChampion)
        meddpicc["competition"] = orNull(meeting.meddpiccCompetition)
        doc["meddpicc"] = meddpicc
        doc["questions"] = jsonValue(meeting.suggestedQuestionsJSON) ?? []
        doc["doc_topics"] = jsonValue(meeting.docTopicsJSON) ?? []
        var template: [String: Any] = [:]
        template["id"] = orNull(meeting.insightTemplateID)
        template["definition"] = jsonValue(meeting.templateDefinitionJSON) ?? NSNull()
        template["sections"] = jsonValue(meeting.templateSectionsJSON) ?? [String: Any]()
        doc["template"] = template
        doc["external_source"] = orNull(meeting.externalSource)
        doc["external_id"] = orNull(meeting.externalID)
        doc["external_url"] = orNull(meeting.externalURL)
        doc["imported_at"] = string(meeting.importedAt)
        doc["recorded_on"] = orNull(meeting.recordedOnRaw)
        // Omission preserves the shared assignment on the server. A device-only
        // overlay must never send an explicit shared-folder removal.
        if meeting.folderLocalOnly != true {
            doc["folder_id"] = orNull(meeting.folderID?.uuidString.lowercased())
            doc["folder_manual"] = meeting.folderManual ?? false
        }
        doc["managed_session_id"] = orNull(meeting.managedSessionId)
        doc["calendar_event_id"] = orNull(meeting.calendarEventId)
        doc["attendees"] = meeting.attendees.map { attendee -> [String: Any] in
            var a: [String: Any] = [:]
            a["email"] = attendee.email
            a["name"] = orNull(attendee.displayName)
            a["domain"] = attendee.domain
            a["response_status"] = attendee.responseStatus
            a["is_organizer"] = attendee.isOrganizer
            a["is_self"] = attendee.isSelf
            return a
        }
        doc["inferred_environment"] = orNull(meeting.inferredEnvironmentRaw)
        return doc
    }

    static func encodeData(_ meeting: Meeting, segments: [TranscriptSegment]) throws -> Data {
        try JSONSerialization.data(withJSONObject: encode(meeting, segments: segments), options: [.sortedKeys])
    }

    /// A meeting that predates the column: the latest of its own timestamps.
    static func fallbackUpdatedAt(_ meeting: Meeting) -> Date {
        [meeting.endTime, meeting.insightsUpdatedAt, meeting.transcriptEditedAt, meeting.importedAt]
            .compactMap { $0 }
            .reduce(meeting.startTime) { max($0, $1) }
    }

    /// 3.7 preserved newer folder fields as extras. Promote them before any local
    /// edit/upload, then remove the extras so an explicit Unfiled choice stays cleared.
    static var legacyFolderMigrationDescriptor: FetchDescriptor<Meeting> {
        FetchDescriptor<Meeting>(predicate: #Predicate<Meeting> {
            $0.syncExtraJSON != nil || ($0.cloudRevision > 0 && $0.syncedFolderFingerprint == nil)
        })
    }

    static func promoteLegacyFolderFields(_ meeting: Meeting) {
        var extra = extras(from: meeting)
        let hasExtras = extra["folder_id"] != nil || extra["folder_manual"] != nil
        let needsLegacyRefresh = meeting.cloudRevision > 0 && meeting.syncedFolderFingerprint == nil
        guard hasExtras || needsLegacyRefresh else { return }
        // Rebase only bookkeeping that matched before this representation change.
        // Dirty edits must remain dirty, and migration must not invent a content date.
        let before = fingerprint(of: meeting)
        let wasSynced = meeting.syncFingerprint == before
        let wasLocallyObserved = meeting.localFingerprint == before
        if meeting.folderID == nil, meeting.folderManual == nil, meeting.folderLocalOnly != true {
            meeting.folderID = (extra["folder_id"] as? String).flatMap(UUID.init(uuidString:))
            meeting.folderManual = extra["folder_manual"] as? Bool ?? false
        }
        extra.removeValue(forKey: "folder_id")
        extra.removeValue(forKey: "folder_manual")
        meeting.syncExtraJSON = extra.isEmpty ? nil : jsonString(extra)
        let after = fingerprint(of: meeting)
        if wasSynced { meeting.syncFingerprint = after }
        if wasLocallyObserved { meeting.localFingerprint = after }
        if meeting.cloudRevision > 0 {
            // Old clients echoed extras without understanding folder edits. The server may
            // have retained a different folder at this exact revision: fetch before upload.
            meeting.syncedContentFingerprint = wasSynced ? contentFingerprint(document: encode(meeting, segments: [])) : "legacy-content-unverified"
            meeting.syncedFolderFingerprint = folderFingerprint(document: encode(meeting, segments: []))
            meeting.syncStateRaw = "pending_folder_refresh"
        }
    }

    private static func extras(from meeting: Meeting) -> [String: Any] {
        guard let json = meeting.syncExtraJSON, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    private static func jsonValue(_ json: String?) -> Any? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    private static func jsonString(_ value: Any?) -> String? {
        guard let value, !(value is NSNull), JSONSerialization.isValidJSONObject(value) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Decode

    struct Decoded {
        let id: UUID
        let updatedAt: Date
        let transcriptRevision: Int
        let endTime: Date?
        let segments: [[String: Any]]
        let document: [String: Any]
    }

    /// Validate the parts the engine needs before touching a model.
    static func decode(_ document: [String: Any]) -> Decoded? {
        guard let idString = document["id"] as? String, let id = UUID(uuidString: idString),
              let updatedAt = date(document["updated_at"]),
              date(document["start_time"]) != nil,
              // Only finished meetings sync; a document without an end would turn a saved
              // meeting into an "interrupted" one that the next launch tries to resume.
              let endTime = date(document["end_time"]),
              let segments = document["segments"] as? [[String: Any]] else { return nil }
        let revision = (document["transcript_revision"] as? NSNumber)?.intValue ?? 0
        return Decoded(id: id, updatedAt: updatedAt, transcriptRevision: revision, endTime: endTime, segments: segments, document: document)
    }

    /// Write every field of `document` onto `meeting`. Segments are replaced only when
    /// `replaceSegments` is true (the transcript revision moved or the meeting is new), so
    /// a rename or an insight update never recreates segment rows a view may hold.
    static func apply(_ decoded: Decoded, to meeting: Meeting, in context: ModelContext, replaceSegments: Bool) {
        let doc = decoded.document
        meeting.title = doc["title"] as? String ?? meeting.title
        meeting.calendarEventTitle = doc["calendar_event_title"] as? String
        if let start = date(doc["start_time"]) { meeting.startTime = start }
        meeting.endTime = decoded.endTime
        meeting.updatedAt = decoded.updatedAt
        meeting.language = doc["language"] as? String ?? meeting.language
        meeting.transcriptionModeRaw = doc["transcription_mode"] as? String
        meeting.isPinned = doc["pinned"] as? Bool ?? false
        meeting.transcriptRevision = decoded.transcriptRevision
        meeting.transcriptEditedAt = date(doc["transcript_edited_at"])
        if let names = doc["speaker_names"] as? [String: String] { meeting.speakerNames = names } else { meeting.speakerNames = [:] }
        meeting.speakerOverrides = Set((doc["speaker_overrides"] as? [String]) ?? [])
        meeting.speakerEmails = (doc["speaker_emails"] as? [String: String]) ?? [:]
        meeting.speakerNameEvidence = (doc["speaker_name_evidence"] as? [String: String]) ?? [:]
        meeting.selfSpeakerIDs = Set(((doc["self_speaker_ids"] as? [NSNumber]) ?? []).map(\.intValue))
        meeting.summaryText = doc["summary"] as? String
        meeting.actionItems = doc["action_items"] as? [String] ?? []
        meeting.keyDecisions = doc["key_decisions"] as? [String] ?? []
        meeting.topics = doc["topics"] as? [String] ?? []
        meeting.discussionFlow = doc["discussion_flow"] as? [String] ?? []
        meeting.notes = doc["notes"] as? String ?? ""
        meeting.insightsUpdatedAt = date(doc["insights_updated_at"])
        let meddpicc = doc["meddpicc"] as? [String: Any] ?? [:]
        meeting.meddpiccMetrics = meddpicc["metrics"] as? String
        meeting.meddpiccEconomicBuyer = meddpicc["economic_buyer"] as? String
        meeting.meddpiccDecisionCriteria = meddpicc["decision_criteria"] as? String
        meeting.meddpiccDecisionProcess = meddpicc["decision_process"] as? String
        meeting.meddpiccPaperProcess = meddpicc["paper_process"] as? String
        meeting.meddpiccIdentifiedPain = meddpicc["identified_pain"] as? String
        meeting.meddpiccChampion = meddpicc["champion"] as? String
        meeting.meddpiccCompetition = meddpicc["competition"] as? String
        meeting.suggestedQuestionsJSON = (doc["questions"] as? [Any]).flatMap { $0.isEmpty ? nil : jsonString($0) }
        meeting.docTopicsJSON = (doc["doc_topics"] as? [Any]).flatMap { $0.isEmpty ? nil : jsonString($0) }
        let template = doc["template"] as? [String: Any] ?? [:]
        meeting.insightTemplateID = template["id"] as? String
        meeting.templateDefinitionJSON = jsonString(template["definition"])
        meeting.templateSectionsJSON = (template["sections"] as? [String: Any]).flatMap { $0.isEmpty ? nil : jsonString($0) }
        meeting.externalSource = doc["external_source"] as? String
        meeting.externalID = doc["external_id"] as? String
        meeting.externalURL = doc["external_url"] as? String
        meeting.importedAt = date(doc["imported_at"])
        meeting.recordedOnRaw = doc["recorded_on"] as? String
        if meeting.folderLocalOnly != true {
            meeting.folderID = (doc["folder_id"] as? String).flatMap(UUID.init(uuidString:))
            meeting.folderManual = doc["folder_manual"] as? Bool
        }
        meeting.managedSessionId = doc["managed_session_id"] as? String
        meeting.calendarEventId = doc["calendar_event_id"] as? String
        meeting.attendees = ((doc["attendees"] as? [[String: Any]]) ?? []).compactMap { a in
            guard let email = a["email"] as? String else { return nil }
            return MeetingAttendee(
                email: email,
                displayName: a["name"] as? String,
                domain: a["domain"] as? String ?? "",
                responseStatus: a["response_status"] as? String ?? "unknown",
                isOrganizer: a["is_organizer"] as? Bool ?? false,
                isSelf: a["is_self"] as? Bool ?? false
            )
        }
        meeting.inferredEnvironmentRaw = doc["inferred_environment"] as? String
        var extra = doc.filter { !knownKeys.contains($0.key) }
        // Our own documents carry created_at equal to the start time; only another client's
        // distinct value is worth echoing.
        if let created = extra["created_at"] as? String, created == formatter.string(from: meeting.startTime) { extra.removeValue(forKey: "created_at") }
        meeting.syncExtraJSON = extra.isEmpty ? nil : jsonString(extra)

        if replaceSegments { applyTranscript(decoded, to: meeting, in: context) }
    }

    /// Replace the transcript by id: rows that still exist are updated in place (a History
    /// view holding them keeps valid objects), rows the document dropped are deleted, new
    /// ones inserted. Also sets the transcript revision and edit time.
    static func applyTranscript(_ decoded: Decoded, to meeting: Meeting, in context: ModelContext) {
        var existing: [UUID: TranscriptSegment] = [:]
        for segment in meeting.segments { existing[segment.id] = segment }
        var kept: Set<UUID> = []
        var result: [TranscriptSegment] = []
        for s in decoded.segments {
            guard let text = s["text"] as? String, let speaker = (s["speaker"] as? NSNumber)?.intValue,
                  let start = (s["start"] as? NSNumber)?.doubleValue else { continue }
            let id = (s["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            let isFinal = s["final"] as? Bool ?? true
            let confidence = (s["confidence"] as? NSNumber)?.doubleValue ?? 1.0
            let source = s["source"] as? String
            let languageCode = s["language_code"] as? String
            let languageEvidence = s["language_evidence"] as? String
            if let current = existing[id], !kept.contains(id) {
                if current.text != text { current.text = text }
                if current.speaker != speaker { current.speaker = speaker }
                if current.timestamp != start { current.timestamp = start }
                if current.isFinal != isFinal { current.isFinal = isFinal }
                if current.confidence != confidence { current.confidence = confidence }
                if current.sourceRaw != source { current.sourceRaw = source }
                current.languageCodeRaw = languageCode
                current.languageEvidenceRaw = languageEvidence
                kept.insert(id)
                result.append(current)
            } else {
                result.append(TranscriptSegment(id: id, text: text, speaker: speaker, timestamp: start, isFinal: isFinal, confidence: confidence, sourceRaw: source, languageCodeRaw: languageCode, languageEvidenceRaw: languageEvidence))
            }
        }
        for (id, segment) in existing where !kept.contains(id) { context.delete(segment) }
        meeting.segments = result
        meeting.transcriptRevision = decoded.transcriptRevision
        meeting.transcriptEditedAt = date(decoded.document["transcript_edited_at"])
    }

    /// A new local meeting from a cloud document.
    static func makeMeeting(_ decoded: Decoded, in context: ModelContext) -> Meeting {
        let meeting = Meeting(id: decoded.id, title: decoded.document["title"] as? String ?? "new", startTime: date(decoded.document["start_time"]) ?? Date())
        meeting.cloudOriginRaw = "downloaded"
        context.insert(meeting)
        apply(decoded, to: meeting, in: context, replaceSegments: true)
        return meeting
    }

    static func prepareFolderEdit(_ meeting: Meeting) {
        // A skipped upload stores the fingerprint of what it tried to send; that is not a
        // synced state, so it cannot witness that only the folder changed.
        if meeting.syncStateRaw == nil, meeting.syncFingerprint == fingerprint(of: meeting) {
            meeting.folderEditContentFingerprint = fingerprint(of: meeting, includingFolder: false)
        }
    }

    static func hasOnlyPendingFolderEdit(_ meeting: Meeting) -> Bool {
        meeting.syncFingerprint != fingerprint(of: meeting) &&
            meeting.folderEditContentFingerprint != nil &&
            meeting.folderEditContentFingerprint == fingerprint(of: meeting, includingFolder: false)
    }

    private static let contentIgnoredKeys: Set<String> = ["folder_id", "folder_manual", "updated_at", "created_at", "segments"]
    /// Marks a content baseline made by `contentFingerprint`. A baseline without it was
    /// written by 3.8.0 or 3.9.0 and is compared with `legacyContentFingerprint`.
    static let contentFormPrefix = "c2:"

    /// The document as the server stores it (`lib/syncDocument.ts`): a null or blank
    /// `external_source` or `external_id` is absent, external ids are trimmed and cut,
    /// the title is cut to 500 and a blank language is "en". A local document and the
    /// copy that comes back from the server reduce to the same thing.
    static func serverForm(_ document: [String: Any]) -> [String: Any] {
        var result = document
        for (key, limit) in [("external_source", 64), ("external_id", 512)] {
            if let value = (result[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                result[key] = javaScriptPrefix(value, limit)
            } else { result.removeValue(forKey: key) }
        }
        if let title = result["title"] as? String { result["title"] = javaScriptPrefix(title, 500) }
        let language = (result["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        result["language"] = language.isEmpty ? "en" : javaScriptPrefix(language, 16)
        return result
    }

    /// JavaScript's `slice(0, n)` counts UTF-16 units, as the server does.
    private static func javaScriptPrefix(_ text: String, _ limit: Int) -> String {
        var units = Array(text.utf16)
        guard units.count > limit else { return text }
        units = Array(units.prefix(limit))
        // A cut through a surrogate pair leaves half a character on the server. What comes
        // back for that half is not pinned down, so it is dropped here; such a title can
        // read as changed, which falls back to the timestamp rule.
        if let last = units.last, UTF16.isLeadSurrogate(last) { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    /// A cloud document as this app would encode it after reading it. Another client, or
    /// the server, may leave out optional keys, store an empty MEDDPICC object or write
    /// dates without fractional seconds; reading and re-encoding gives every such shape
    /// the one this device uses for its own documents. The scratch meeting is never
    /// inserted, and no segments are touched.
    static func appleForm(_ decoded: Decoded, in context: ModelContext) -> [String: Any] {
        let scratch = Meeting(id: decoded.id, title: decoded.document["title"] as? String ?? "new",
                              startTime: date(decoded.document["start_time"]) ?? Date())
        apply(decoded, to: scratch, in: context, replaceSegments: false)
        return encode(scratch, segments: [])
    }

    /// Content identity of one of this device's own documents (3.10.0 SM1). It reduces the
    /// document to the form the server stores, so it equals `contentFingerprint(remote:in:)`
    /// of the copy that comes back.
    static func contentFingerprint(document: [String: Any]) -> String {
        contentFormPrefix + fnv1a(jsonString(serverForm(document).filter { !contentIgnoredKeys.contains($0.key) }) ?? "")
    }

    /// Content identity of a cloud document, in the same terms as a local one.
    static func contentFingerprint(remote: Decoded, in context: ModelContext) -> String {
        contentFingerprint(document: appleForm(remote, in: context))
    }

    /// The 3.8.0 and 3.9.0 identity: it hashed the document as given, so a local document
    /// (explicit null external keys) and its server copy (keys absent) differed.
    static func legacyContentFingerprint(document: [String: Any]) -> String {
        fnv1a(jsonString(document.filter { !contentIgnoredKeys.contains($0.key) }) ?? "")
    }

    private static let externalKeys = ["external_source", "external_id"]
    /// A document with the external keys as explicit nulls (local form) and absent (server form).
    private static func externalKeyForms(_ document: [String: Any]) -> [[String: Any]] {
        var nulls = document, absent = document
        for key in externalKeys {
            if nulls[key] == nil { nulls[key] = NSNull() }
            if absent[key] is NSNull { absent.removeValue(forKey: key) }
        }
        return [document, nulls, absent]
    }

    /// Whether this device's document has the content a stored baseline describes. An
    /// older baseline may have been taken from the local document or from the server's
    /// copy of it, so both forms are tried.
    static func content(of local: [String: Any], matches baseline: String) -> Bool {
        if baseline.hasPrefix(contentFormPrefix) { return contentFingerprint(document: local) == baseline }
        return (externalKeyForms(local) + externalKeyForms(serverForm(local))).contains { legacyContentFingerprint(document: $0) == baseline }
    }

    /// Whether a cloud document has the content a stored baseline describes. For an older
    /// baseline the document is tried as received, as this app would encode it, and with
    /// the values the server normalised (title cut, language default, external ids
    /// trimmed) put back from `local` where they are the same value before normalising.
    /// Without that last step an untouched long title would read as a remote edit.
    static func content(ofRemote remote: Decoded, matches baseline: String, local: [String: Any], in context: ModelContext) -> Bool {
        let apple = appleForm(remote, in: context)
        if baseline.hasPrefix(contentFormPrefix) { return contentFingerprint(document: apple) == baseline }
        var restored = apple
        let normalisedLocal = serverForm(local), normalisedRemote = serverForm(apple)
        for key in ["title", "language"] + externalKeys {
            let mine = normalisedLocal[key] as? String, theirs = normalisedRemote[key] as? String
            if mine == theirs { restored[key] = local[key] ?? NSNull() }
        }
        return (externalKeyForms(remote.document) + externalKeyForms(apple) + externalKeyForms(restored))
            .contains { legacyContentFingerprint(document: $0) == baseline }
    }

    static func folderFingerprint(document: [String: Any]) -> String {
        (document["folder_id"] as? String ?? "").lowercased() + ":" + String(document["folder_manual"] as? Bool ?? false)
    }

    /// The current-form baseline for a meeting whose stored one is from 3.8.0 or 3.9.0 and
    /// still describes its content. Nil when there is nothing to rewrite: no baseline, a
    /// current one, the unverified marker, or content that has moved on since.
    static func currentContentBaseline(replacingLegacy meeting: Meeting) -> String? {
        guard let baseline = meeting.syncedContentFingerprint, !baseline.hasPrefix(contentFormPrefix),
              baseline != "legacy-content-unverified" else { return nil }
        let local = encode(meeting, segments: [])
        return content(of: local, matches: baseline) ? contentFingerprint(document: local) : nil
    }

    /// After a merge: the baseline is the cloud copy, in this device's terms.
    static func recordSyncBaseline(_ meeting: Meeting, remote: Decoded, in context: ModelContext) {
        recordSyncBaseline(meeting, document: appleForm(remote, in: context).merging(
            ["folder_id": remote.document["folder_id"] ?? NSNull(), "folder_manual": remote.document["folder_manual"] ?? NSNull()],
            uniquingKeysWith: { _, new in new }))
    }

    static func recordSyncBaseline(_ meeting: Meeting, document: [String: Any]? = nil) {
        let doc = document ?? encode(meeting, segments: [])
        meeting.syncedContentFingerprint = contentFingerprint(document: doc)
        meeting.syncedFolderFingerprint = folderFingerprint(document: doc)
    }

    static func seedSyncBaselineIfClean(_ meeting: Meeting) {
        guard let synced = meeting.syncFingerprint, meeting.syncedContentFingerprint == nil, synced == fingerprint(of: meeting) else { return }
        recordSyncBaseline(meeting)
    }

    // MARK: Fingerprint

    /// Cheap change detector over everything that syncs except the transcript text, which is
    /// covered by `transcriptRevision` (trims and corrections bump it) and the segment count
    /// is not consulted so the relation is never loaded for an untouched meeting.
    static func fingerprint(of meeting: Meeting, includingFolder: Bool = true, includingPin: Bool = true) -> String {
        var parts: [String] = []
        parts.append(meeting.title)
        parts.append(meeting.calendarEventTitle ?? "")
        parts.append(String(meeting.startTime.timeIntervalSince1970))
        parts.append(meeting.endTime.map { String($0.timeIntervalSince1970) } ?? "")
        parts.append(meeting.language)
        if includingPin { parts.append(meeting.isPinned ? "1" : "0") }
        parts.append(String(meeting.transcriptRevision))
        parts.append(meeting.transcriptEditedAt.map { String($0.timeIntervalSince1970) } ?? "")
        parts.append(canonical(meeting.speakerNamesJSON))
        // The resolved map, not the raw picks: a match derived from a name here becomes a pick
        // on the other device, and both must fingerprint the same.
        parts.append(meeting.resolvedSpeakerEmails.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))
        parts.append(Array(meeting.speakerOverrides).sorted().joined(separator: ","))
        parts.append(Array(meeting.selfSpeakerIDs).sorted().map(String.init).joined(separator: ","))
        parts.append(meeting.summaryText ?? "")
        parts.append(meeting.actionItems.joined(separator: "\u{1F}"))
        parts.append(meeting.keyDecisions.joined(separator: "\u{1F}"))
        parts.append(meeting.topics.joined(separator: "\u{1F}"))
        parts.append(meeting.discussionFlow.joined(separator: "\u{1F}"))
        parts.append(meeting.notes)
        parts.append(meeting.insightsUpdatedAt.map { String($0.timeIntervalSince1970) } ?? "")
        parts.append([meeting.meddpiccMetrics, meeting.meddpiccEconomicBuyer, meeting.meddpiccDecisionCriteria, meeting.meddpiccDecisionProcess,
                      meeting.meddpiccPaperProcess, meeting.meddpiccIdentifiedPain, meeting.meddpiccChampion, meeting.meddpiccCompetition]
            .map { $0 ?? "" }.joined(separator: "\u{1F}"))
        parts.append(canonical(meeting.suggestedQuestionsJSON))
        parts.append(canonical(meeting.docTopicsJSON))
        parts.append(meeting.insightTemplateID ?? "")
        parts.append(canonical(meeting.templateDefinitionJSON))
        parts.append(canonical(meeting.templateSectionsJSON))
        parts.append(meeting.externalSource ?? "")
        parts.append(meeting.externalID ?? "")
        parts.append(meeting.externalURL ?? "")
        parts.append(meeting.recordedOnRaw ?? "")
        // Preserve the pre-folder fingerprint for untouched/local-only assignments.
        // A deliberate shared Unfiled override still needs to sync.
        if includingFolder, meeting.folderLocalOnly != true, meeting.folderID != nil || meeting.folderManual == true {
            parts.append(meeting.folderID?.uuidString.lowercased() ?? "")
            parts.append(String(meeting.folderManual ?? false))
        }
        parts.append(meeting.managedSessionId ?? "")
        parts.append(meeting.calendarEventId ?? "")
        parts.append(canonical(meeting.attendeesJSON))
        parts.append(meeting.inferredEnvironmentRaw ?? "")
        parts.append(canonical(meeting.syncExtraJSON))
        return fnv1a(parts.joined(separator: "\u{1E}"))
    }

    /// Locale-free content identity. Transcript revisions cover text edits without loading
    /// the relationship or running Coaching calculations during launch reconciliation.
    static func markdownFingerprint(of meeting: Meeting) -> String {
        // Only inputs rendered by fullMeetingAsMarkdown. Account/session bookkeeping,
        // calendar identity, folder moves and insight timestamps cannot rewrite user files.
        let parts: [String] = [
            meeting.title, String(meeting.startTime.timeIntervalSince1970),
            meeting.endTime.map { String($0.timeIntervalSince1970) } ?? "",
            meeting.language, String(meeting.transcriptRevision),
            canonical(meeting.speakerNamesJSON),
            canonical(jsonString(meeting.resolvedSpeakerEmails)),
            meeting.selfSpeakerIDs.sorted().map(String.init).joined(separator: ","),
            meeting.inferredEnvironmentRaw ?? "",
            meeting.notes, meeting.summaryText ?? "",
            canonical(jsonString(meeting.discussionFlow)), canonical(jsonString(meeting.actionItems)),
            canonical(jsonString(meeting.topics)), canonical(meeting.suggestedQuestionsJSON),
            canonical(meeting.docTopicsJSON), meeting.insightTemplateID ?? "", canonical(meeting.templateDefinitionJSON),
            canonical(meeting.templateSectionsJSON), meeting.externalSource?.lowercased() ?? "",
            meeting.meddpiccMetrics ?? "", meeting.meddpiccEconomicBuyer ?? "",
            meeting.meddpiccDecisionCriteria ?? "", meeting.meddpiccDecisionProcess ?? "",
            meeting.meddpiccPaperProcess ?? "", meeting.meddpiccIdentifiedPain ?? "",
            meeting.meddpiccChampion ?? "", meeting.meddpiccCompetition ?? ""
        ]
        return fnv1a(jsonString(parts) ?? "")
    }

    /// JSON-string columns are rewritten by their setters with whatever key order the
    /// dictionary had, so the fingerprint hashes a sorted-keys form, never the raw string.
    static func canonical(_ json: String?) -> String {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(object),
              let sorted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: sorted, encoding: .utf8) else { return json ?? "" }
        return text
    }

    static func fnv1a(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
