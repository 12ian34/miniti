import Foundation

enum WebhookService {

    /// Additive, content-free completion metadata. Existing receivers can ignore it.
    struct Processing: Codable, Equatable {
        enum State: String, Codable { case complete, partial, failed, skipped, interrupted }
        enum Outcome: String, Codable { case complete, failed, skipped, interrupted, stale }
        let inputTranscriptRevision: Int
        let state: State
        let outcomes: [String: Outcome]

        enum CodingKeys: String, CodingKey {
            case inputTranscriptRevision = "input_transcript_revision"
            case state, outcomes
        }
    }

    struct MeetingPayload: Encodable {
        let event: String
        let meeting: MeetingData
        var processing: Processing? = nil

        struct MeetingData: Encodable {
            let id: String
            let title: String
            let date: String
            let endTime: String?
            let durationSeconds: Int
            let language: String
            let summary: String?
            let actionItems: [String]
            let keyDecisions: [String]
            let topics: [String]
            let discussionFlow: [String]
            let notes: String
            let meddpicc: MEDDPICCData?
            let training: TrainingData?
            let questions: [QuestionEntry]?
            let docs: [DocEntry]?
            let template: TemplateData?
            let speakerCount: Int
            let speakerNames: [String: String]?
            let speakerEmails: [String: String]?
            var speakerNameEvidence: [String: String]? = nil
            let transcript: [TranscriptEntry]
            let transcriptEditedAt: String?
            let transcriptRevision: Int?
            let insightsStale: Bool?
            let calendarEventId: String?
            let attendees: [AttendeeEntry]?

            enum CodingKeys: String, CodingKey {
                case id, title, date, summary, notes, topics, meddpicc, training, questions, docs, template, transcript, language, attendees
                case endTime = "end_time"
                case durationSeconds = "duration_seconds"
                case actionItems = "action_items"
                case keyDecisions = "key_decisions"
                case discussionFlow = "discussion_flow"
                case speakerCount = "speaker_count"
                case speakerNames = "speaker_names"
                case speakerEmails = "speaker_emails"
                case speakerNameEvidence = "speaker_name_evidence"
                case transcriptEditedAt = "transcript_edited_at"
                case transcriptRevision = "transcript_revision"
                case insightsStale = "insights_stale"
                case calendarEventId = "calendar_event_id"
            }
        }

        struct AttendeeEntry: Encodable {
            let email: String
            let name: String?
            let domain: String
            /// The transcript speaker id this attendee was matched to, when known.
            var speaker: String? = nil
        }

        struct TranscriptEntry: Encodable {
            let speaker: String
            let text: String
            let timestamp: Double

            enum CodingKeys: String, CodingKey {
                case speaker, text, timestamp
            }
        }

        struct QuestionEntry: Encodable {
            let question: String
            let type: String
            let context: String
        }

        struct DocCitationEntry: Encodable {
            let title: String
            let url: String?
            let snippet: String?
        }

        struct DocEntry: Encodable {
            let topic: String
            let answer: String
            let citations: [DocCitationEntry]
            let priority: String?
        }

        struct TemplateSectionEntry: Encodable {
            let key: String
            let title: String
            let value: String
        }

        /// The Templates specialist view: which template and its filled sections, in
        /// template order. Omitted when no section was filled.
        struct TemplateData: Encodable {
            let id: String
            let name: String
            let sections: [TemplateSectionEntry]

            init?(template: InsightTemplate?, sections: [String: String]) {
                guard let template else { return nil }
                let entries = template.orderedSections(from: sections).map {
                    TemplateSectionEntry(key: $0.section.key, title: $0.section.title, value: $0.value)
                }
                guard !entries.isEmpty else { return nil }
                self.id = template.id
                self.name = template.name
                self.sections = entries
            }
        }

        struct MEDDPICCData: Encodable {
            let metrics: String?
            let economicBuyer: String?
            let decisionCriteria: String?
            let decisionProcess: String?
            let paperProcess: String?
            let identifiedPain: String?
            let champion: String?
            let competition: String?

            var isEmpty: Bool {
                [metrics, economicBuyer, decisionCriteria, decisionProcess,
                 paperProcess, identifiedPain, champion, competition]
                    .allSatisfy { $0 == nil || $0!.isEmpty }
            }

            enum CodingKeys: String, CodingKey {
                case metrics, champion, competition
                case economicBuyer = "economic_buyer"
                case decisionCriteria = "decision_criteria"
                case decisionProcess = "decision_process"
                case paperProcess = "paper_process"
                case identifiedPain = "identified_pain"
            }
        }

        struct TrainingData: Encodable {
            let talkRatioYou: Double
            let durationMinutes: Double
            let speakers: [SpeakerData]

            struct SpeakerData: Encodable {
                let speaker: String
                let isYou: Bool
                let wordCount: Int
                let wordsPerMinute: Double
                let fillersPerMinute: Double
                let totalFillers: Int
                let fillers: [String: Int]
                let longestMonologueWords: Int
                let questionsAsked: Int
                let avgWordsPerTurn: Double
                var languageCoverage: String? = nil

                enum CodingKeys: String, CodingKey {
                    case speaker, fillers
                    case isYou = "is_you"
                    case wordCount = "word_count"
                    case wordsPerMinute = "words_per_minute"
                    case fillersPerMinute = "fillers_per_minute"
                    case totalFillers = "total_fillers"
                    case longestMonologueWords = "longest_monologue_words"
                    case questionsAsked = "questions_asked"
                    case avgWordsPerTurn = "avg_words_per_turn"
                    case languageCoverage = "language_coverage"
                }
            }

            enum CodingKeys: String, CodingKey {
                case speakers
                case talkRatioYou = "talk_ratio_you"
                case durationMinutes = "duration_minutes"
            }
        }
    }

    // MARK: - Training metrics conversion

    static func trainingData(from metrics: TrainingMetrics?) -> MeetingPayload.TrainingData? {
        guard let metrics else { return nil }
        let speakers = metrics.speakers.map { s in
            var fillerMap: [String: Int] = [:]
            for f in s.fillers { fillerMap[f.word] = f.count }
            return MeetingPayload.TrainingData.SpeakerData(
                speaker: s.speakerLabel,
                isYou: s.isLocalMic,
                wordCount: s.wordCount,
                wordsPerMinute: s.wordsPerMinute,
                fillersPerMinute: s.fillersPerMinute,
                totalFillers: s.totalFillers,
                fillers: fillerMap,
                longestMonologueWords: s.longestMonologueWords,
                questionsAsked: s.questionsAsked,
                avgWordsPerTurn: s.avgWordsPerTurn,
                languageCoverage: s.languageCoverageNote
            )
        }
        return MeetingPayload.TrainingData(
            talkRatioYou: metrics.talkRatioYou,
            durationMinutes: metrics.durationMinutes,
            speakers: speakers
        )
    }

    // MARK: - Payload from live AppState (used by goHome)

    static func payloadFromLiveState(
        meetingID: UUID,
        title: String,
        startTime: Date,
        endTime: Date?,
        durationSeconds: Int,
        language: String = "en",
        summary: String,
        actionItems: [String],
        keyDecisions: [String],
        topics: [String],
        discussionFlow: [String],
        notes: String,
        metrics: String?,
        economicBuyer: String?,
        decisionCriteria: String?,
        decisionProcess: String?,
        paperProcess: String?,
        identifiedPain: String?,
        champion: String?,
        competition: String?,
        speakerCount: Int,
        speakerNames: [String: String] = [:],
        speakerEmails: [String: String] = [:],
        transcript: [MeetingPayload.TranscriptEntry],
        training: MeetingPayload.TrainingData?,
        questions: [SuggestedQuestion] = [],
        docs: [DocPlaybookCard] = [],
        template: InsightTemplate? = nil,
        templateSections: [String: String] = [:],
        calendarEventId: String? = nil,
        attendees: [MeetingAttendee] = []
    ) -> MeetingPayload {
        let fmt = ISO8601DateFormatter()
        let meddpicc = MeetingPayload.MEDDPICCData(
            metrics: metrics, economicBuyer: economicBuyer,
            decisionCriteria: decisionCriteria, decisionProcess: decisionProcess,
            paperProcess: paperProcess, identifiedPain: identifiedPain,
            champion: champion, competition: competition
        )
        let attendeeEntries = attendees.isEmpty ? nil : attendees.map {
            MeetingPayload.AttendeeEntry(email: $0.email, name: $0.displayName, domain: $0.domain)
        }
        return MeetingPayload(
            event: "meeting.saved",
            meeting: .init(
                id: meetingID.uuidString,
                title: title,
                date: fmt.string(from: startTime),
                endTime: endTime.map { fmt.string(from: $0) },
                durationSeconds: durationSeconds,
                language: language,
                summary: summary.isEmpty ? nil : summary,
                actionItems: actionItems,
                keyDecisions: keyDecisions,
                topics: topics,
                discussionFlow: discussionFlow,
                notes: notes,
                meddpicc: meddpicc.isEmpty ? nil : meddpicc,
                training: training,
                questions: questions.isEmpty ? nil : questions.map {
                    MeetingPayload.QuestionEntry(question: $0.question, type: $0.type, context: $0.context)
                },
                docs: docs.isEmpty ? nil : docs.map {
                    MeetingPayload.DocEntry(
                        topic: $0.topic,
                        answer: $0.answer,
                        citations: $0.citations.map {
                            MeetingPayload.DocCitationEntry(title: $0.title, url: $0.url, snippet: $0.snippet)
                        },
                        priority: $0.priority
                    )
                },
                template: MeetingPayload.TemplateData(template: template, sections: templateSections),
                speakerCount: speakerCount,
                speakerNames: speakerNames.isEmpty ? nil : speakerNames,
                speakerEmails: speakerEmails.isEmpty ? nil : speakerEmails,
                transcript: transcript,
                transcriptEditedAt: nil,
                transcriptRevision: nil,
                insightsStale: nil,
                calendarEventId: calendarEventId,
                attendees: attendeeEntries
            )
        )
    }

    // MARK: - Payload from persisted Meeting (used by generateInsightsForMeeting)

    static func payloadFromMeeting(_ meeting: Meeting, event: String = "meeting.updated", processing: Processing? = nil, insightsStale: Bool = false) -> MeetingPayload {
        let fmt = ISO8601DateFormatter()
        let duration = meeting.endTime.map { Int($0.timeIntervalSince(meeting.startTime)) } ?? 0
        let finalSegments = meeting.segments.filter(\.isFinal).sorted { $0.timestamp < $1.timestamp }
        let speakers = Set(finalSegments.map(\.speaker))
        let meddpicc = MeetingPayload.MEDDPICCData(
            metrics: meeting.meddpiccMetrics, economicBuyer: meeting.meddpiccEconomicBuyer,
            decisionCriteria: meeting.meddpiccDecisionCriteria,
            decisionProcess: meeting.meddpiccDecisionProcess,
            paperProcess: meeting.meddpiccPaperProcess,
            identifiedPain: meeting.meddpiccIdentifiedPain,
            champion: meeting.meddpiccChampion, competition: meeting.meddpiccCompetition
        )
        let speakerNames = meeting.speakerNames
        let selfIDs = meeting.speakerLabelSelfIDs
        let transcript = finalSegments.map { seg in
            MeetingPayload.TranscriptEntry(
                speaker: resolvedSpeakerLabel(for: seg.speaker, names: speakerNames, selfIDs: selfIDs),
                text: seg.text,
                timestamp: seg.timestamp
            )
        }
        let trainingSegments = meeting.segments.map {
            TrainingMetrics.Segment(text: $0.text, speaker: $0.speaker, isFinal: $0.isFinal, timestamp: $0.timestamp,
                languageCodeRaw: $0.languageCodeRaw,
                languageEvidenceRaw: $0.languageEvidenceRaw)
        }
        let durationSec = meeting.endTime?.timeIntervalSince(meeting.startTime) ?? 0
        let training = trainingData(from: TrainingMetrics.compute(from: trainingSegments, duration: durationSec, language: meeting.language, transcriptionMode: meeting.transcriptionModeRaw, names: speakerNames, selfIDs: selfIDs))
        let meetingAttendees = meeting.attendees
        let speakerEmails = meeting.resolvedSpeakerEmails
        let attendeeEntries = meetingAttendees.isEmpty ? nil : meetingAttendees.map { attendee in
            MeetingPayload.AttendeeEntry(
                email: attendee.email, name: attendee.displayName, domain: attendee.domain,
                speaker: speakerEmails.first(where: { $0.value == attendee.email.lowercased() })?.key
            )
        }
        return MeetingPayload(
            event: event,
            meeting: .init(
                id: meeting.id.uuidString,
                title: meeting.displayTitle,
                date: fmt.string(from: meeting.startTime),
                endTime: meeting.endTime.map { fmt.string(from: $0) },
                durationSeconds: duration,
                language: meeting.language,
                summary: insightsStale ? nil : meeting.summaryText,
                actionItems: insightsStale ? [] : meeting.actionItems,
                keyDecisions: insightsStale ? [] : meeting.keyDecisions,
                topics: insightsStale ? [] : meeting.topics,
                discussionFlow: insightsStale ? [] : meeting.discussionFlow,
                notes: meeting.notes,
                meddpicc: insightsStale || meddpicc.isEmpty ? nil : meddpicc,
                training: training,
                questions: insightsStale || meeting.suggestedQuestions.isEmpty ? nil : meeting.suggestedQuestions.map {
                    MeetingPayload.QuestionEntry(question: $0.question, type: $0.type, context: $0.context)
                },
                docs: insightsStale || meeting.docsPlaybook.isEmpty ? nil : meeting.docsPlaybook.map {
                    MeetingPayload.DocEntry(
                        topic: $0.topic,
                        answer: $0.answer,
                        citations: $0.citations.map {
                            MeetingPayload.DocCitationEntry(title: $0.title, url: $0.url, snippet: $0.snippet)
                        },
                        priority: $0.priority
                    )
                },
                template: insightsStale ? nil : MeetingPayload.TemplateData(template: meeting.insightTemplate, sections: meeting.templateSections),
                speakerCount: speakers.count,
                speakerNames: speakerNames.isEmpty ? nil : speakerNames,
                speakerEmails: speakerEmails.isEmpty ? nil : speakerEmails,
                speakerNameEvidence: meeting.speakerNameEvidence.isEmpty ? nil : meeting.speakerNameEvidence,
                transcript: transcript,
                transcriptEditedAt: meeting.transcriptEditedAt.map { fmt.string(from: $0) },
                transcriptRevision: meeting.hasTranscriptEdits ? meeting.transcriptRevision : nil,
                insightsStale: insightsStale,
                calendarEventId: meeting.calendarEventId,
                attendees: attendeeEntries
            ),
            processing: processing
        )
    }

    // MARK: - Transport policy

    /// Why a webhook URL is not usable. Webhook payloads carry the full transcript and
    /// attendee list, so plaintext transport is refused except to this machine.
    enum URLValidation: Equatable {
        case valid(URL)
        case empty
        case malformed
        case plaintextTransport
        case unsupportedScheme

        var url: URL? {
            if case .valid(let url) = self { return url }
            return nil
        }

        var isValid: Bool { url != nil }
    }

    /// Loopback hosts are the one narrow exception to the HTTPS rule: a local n8n or a
    /// dev server on this machine. Nothing leaves the computer.
    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    /// HTTPS with a host is required; `http://` is allowed only to loopback hosts.
    static func validate(_ urlString: String) -> URLValidation {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else { return .malformed }
        switch scheme {
        case "https":
            return .valid(url)
        case "http":
            return loopbackHosts.contains(host.lowercased()) ? .valid(url) : .plaintextTransport
        default:
            return .unsupportedScheme
        }
    }

    /// Short reason for Settings when `validate` rejects the URL. Nil when valid or empty.
    static func validationMessage(for urlString: String) -> String? {
        switch validate(urlString) {
        case .valid, .empty: return nil
        case .malformed: return "invalid URL: must start with https:// and include a host"
        case .plaintextTransport: return "must use https://. meeting data is only sent over an encrypted connection (http:// works for localhost only)"
        case .unsupportedScheme: return "unsupported scheme: must start with https://"
        }
    }

    /// What may appear in logs and exported diagnostics: scheme and host only. Hook URLs
    /// from Zapier, Make, and n8n embed their secret in the path or query, and a pasted
    /// URL can carry credentials, so neither is ever written to the log.
    static func redactedEndpoint(_ urlString: String) -> String {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme, let host = url.host else { return "<invalid url>" }
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    // MARK: - Send

    /// Encode a payload for the outbox. Sorted keys keep retries byte-identical.
    static func encode(_ payload: MeetingPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(payload)
    }

    /// One delivery attempt for the outbox. Receivers can dedupe retries on
    /// `X-Miniti-Delivery-Id`; the attempt number is informational.
    static func deliver(body: Data, to webhookURL: String, deliveryID: UUID, attempt: Int, event: String) async -> DeliveryOutbox.Outcome {
        let validation = validate(webhookURL)
        guard let url = validation.url else {
            return .reject(reason: "URL rejected (\(validation))")
        }
        let endpoint = redactedEndpoint(webhookURL)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(deliveryID.uuidString, forHTTPHeaderField: "X-Miniti-Delivery-Id")
        request.setValue(String(attempt), forHTTPHeaderField: "X-Miniti-Attempt")
        request.timeoutInterval = 15
        request.httpBody = body
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            let outcome = DeliveryOutbox.outcome(status: status, error: nil)
            switch outcome {
            case .delivered: DebugLogger.shared.log(.app, "Webhook sent (\(status ?? 0)): \(event)")
            default: DebugLogger.shared.log(.app, "Webhook non-2xx (\(status ?? 0)): \(event) → \(endpoint)")
            }
            return outcome
        } catch {
            let reason = (error as? URLError).map { "URLError \($0.code.rawValue)" } ?? String(describing: type(of: error))
            DebugLogger.shared.log(.app, "Webhook FAILED: \(reason) → \(endpoint)")
            return DeliveryOutbox.outcome(status: nil, error: error)
        }
    }

    /// Legacy fire-and-forget path, kept for callers outside the outbox (none in the apps).
    static func send(payload: MeetingPayload, to webhookURL: String) {
        let validation = validate(webhookURL)
        guard let url = validation.url else {
            if validation != .empty {
                DebugLogger.shared.log(.app, "Webhook skipped: URL rejected (\(validation)) → \(redactedEndpoint(webhookURL))")
            }
            return
        }
        let endpoint = redactedEndpoint(webhookURL)

        Task.detached(priority: .utility) {
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.timeoutInterval = 10

                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                request.httpBody = try encoder.encode(payload)

                let (_, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    DebugLogger.shared.log(.app, "Webhook sent (\(status)): \(payload.event)")
                } else {
                    DebugLogger.shared.log(.app, "Webhook non-2xx (\(status)): \(payload.event) → \(endpoint)")
                }
            } catch {
                // URLError descriptions can embed the request URL; log only the error class.
                let reason = (error as? URLError).map { "URLError \($0.code.rawValue)" } ?? String(describing: type(of: error))
                DebugLogger.shared.log(.app, "Webhook FAILED: \(reason) → \(endpoint)")
            }
        }
    }
}
