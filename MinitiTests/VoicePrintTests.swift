import XCTest
#if os(iOS)
@testable import MinitiMobile
#else
@testable import miniti
#endif

@MainActor
final class VoicePrintTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("voiceprints-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func unit(_ i: Int, dims: Int = 4) -> [Float] {
        var v = [Float](repeating: 0, count: dims); v[i] = 1; return v
    }

    func testHeldVoiceLearningRejectsChangedIdentityAndUnconfirmedNames() async throws {
        for scenario in ["confirmed", "calendar", "calendar fragment", "calendar conflict", "calendar second identity", "calendar earlier identity", "home", "home self", "new meeting", "saved rename", "deleted", "account change", "rename", "disconnect", "opt out", "uncertain", "ai only"] {
            let state = AppState()
            let oldSelf = state.voicePrintSelfEnabled, oldOthers = state.voicePrintOthersEnabled
            let oldSeparation = state.onDeviceSpeakerSeparationEnabled
            state.voicePrintSelfEnabled = false; state.voicePrintOthersEnabled = true; state.onDeviceSpeakerSeparationEnabled = true
            defer { state.voicePrintSelfEnabled = oldSelf; state.voicePrintOthersEnabled = oldOthers; state.onDeviceSpeakerSeparationEnabled = oldSeparation }
            let meeting = Meeting(title: "voice identity fixture")
            let attendee = MeetingAttendee(email: "sarah@example.com", displayName: "Sarah Chen", domain: "example.com", responseStatus: "accepted", isOrganizer: false, isSelf: false)
            meeting.attendees = [attendee]
            meeting.setSpeakerAttendee(id: "0", attendee: attendee)
            if scenario == "ai only" { meeting.speakerNameEvidence = ["0": "introduction"] }
            state.currentMeeting = meeting
            state.liveSpeakerNames = meeting.speakerNames
            if scenario.hasPrefix("calendar") {
                meeting.speakerNameEvidence = ["0": "calendar"]
                state.liveSegments = (0..<5).map { .init(id: UUID(), text: "final utterance", speaker: 0, timestamp: Double($0), isFinal: true, source: .system) }
                if scenario == "calendar fragment" || scenario == "calendar second identity" || scenario == "calendar earlier identity" {
                    for index in 0..<(scenario == "calendar fragment" ? 1 : 5) {
                        state.liveSegments.append(.init(id: UUID(), text: "other utterance", speaker: 1, timestamp: Double(index + 5), isFinal: true, source: .system))
                    }
                }
                if scenario == "calendar earlier identity" {
                    // Positions relative to the current socket's zero anchor: the two
                    // sustained earlier identities precede it, only ID 1 speaks after it.
                    state.liveSegments = state.liveSegments.map { segment in
                        .init(id: segment.id, text: segment.text, speaker: segment.speaker, timestamp: segment.timestamp - 10, isFinal: true, source: .system)
                    }
                    state.liveSegments += (10..<15).map { .init(id: UUID(), text: "later utterance", speaker: 1, timestamp: Double($0), isFinal: true, source: .system) }
                    meeting.speakerNameEvidence = ["1": "calendar"]
                    meeting.speakerNames = ["1": "Sarah Chen"]
                    meeting.speakerEmails = ["1": "sarah@example.com"]
                    state.liveSpeakerNames = meeting.speakerNames
                }
                if scenario == "calendar conflict" { state.liveSpeakerNameSuggestions = ["0": "Different person"] }
            }
            if scenario == "home self" {
                state.voicePrintSelfEnabled = true
                state.liveSelfSpeakerIDs = [0]
                meeting.selfSpeakerIDs = [0]
            }
            let gate = VoiceLearningTestGate()
            let collector = VoicePrintCollector { _ in await gate.vector() }
            collector.noteAudio(source: .system, samples: [Float](repeating: 0.2, count: 16000 * 24))
            collector.noteFrames(source: .system, startFrame: 0, dominant: [UInt8](repeating: 0, count: 2400), exclusive: [Bool](repeating: true, count: 2400))
            let store = VoicePrintStore(root: root.appendingPathComponent(scenario))
            let task = try XCTUnwrap(state.finishVoiceLearning(collector: collector, map: [.system: [0: scenario == "calendar earlier identity" ? 1 : 0]], store: store))
            switch scenario {
            case "home", "home self": state.goHome()
            case "new meeting": state.goHome(); state.currentMeeting = Meeting(title: "replacement")
            case "saved rename": state.goHome(); meeting.setSpeakerName(id: "0", name: "Someone else")
            case "deleted": state.noteMeetingDeleted(meeting, createTombstone: false)
            case "account change": state.clientAuthManager = TestSupport.enrolledAuthManager(session: TestSupport.stubbedSession())
            case "rename": state.setLiveSpeakerName(id: 0, name: "Someone else")
            case "disconnect": state.deepgramService?.disconnect()
            case "opt out": state.voicePrintOthersEnabled = false
            case "uncertain": collector.invalidate()
            default: break
            }
            await gate.release()
            await task.value
            if scenario == "home self" { XCTAssertNotNil(store.selfPrint) }
            XCTAssertEqual(store.others.count, ["confirmed", "calendar", "calendar fragment", "home", "new meeting"].contains(scenario) ? 1 : 0, scenario)
        }
    }

    func testVoiceModelStatusSeparatesEnabledPreferencesFromLoadedState() {
        for choices in [(true, true), (true, false), (false, true)] {
            let waiting = VoiceModelStatusCopy.text(yourVoice: choices.0, rememberVoices: choices.1,
                localSpeakers: false, hardwareSupported: true, status: .idle, isMac: true)
            XCTAssertEqual(waiting, "Enabled, waiting for Speakers to be set to This Mac in Transcription.")
            for status in [VoicePrintEmbedderService.Status.idle, .preparing, .ready, .failed("test error")] {
                let text = VoiceModelStatusCopy.text(yourVoice: choices.0, rememberVoices: choices.1,
                    localSpeakers: true, hardwareSupported: true, status: status, isMac: false)
                XCTAssertTrue(text.hasPrefix("Enabled"))
                XCTAssertFalse(text.contains("Off"))
            }
        }
        XCTAssertTrue(VoiceModelStatusCopy.text(yourVoice: false, rememberVoices: false,
            localSpeakers: true, hardwareSupported: true, status: .ready, isMac: true).hasPrefix("Off."))
        XCTAssertTrue(VoiceModelStatusCopy.text(yourVoice: true, rememberVoices: true,
            localSpeakers: false, hardwareSupported: true, status: .idle, isMac: false).contains("This device"))
        XCTAssertTrue(VoiceModelStatusCopy.text(yourVoice: true, rememberVoices: true,
            localSpeakers: true, hardwareSupported: false, status: .idle, isMac: true).contains("not supported"))
    }

    func testStoreRoundTripMergeCapAndDelete() {
        let store = VoicePrintStore(root: root)
        store.merge(key: VoicePrint.selfKey, displayName: "You", email: nil, vector: unit(0), speechSeconds: 30)
        store.merge(key: "sam@acme.com", displayName: "Sam", email: "sam@acme.com", vector: unit(1), speechSeconds: 40)
        XCTAssertEqual(store.selfPrint?.meetings, 1)
        XCTAssertEqual(store.others.map(\.key), ["sam@acme.com"])

        // Merging moves the print towards the new vector, more so while history is short.
        store.merge(key: "sam@acme.com", displayName: "Sam Jones", email: "sam@acme.com", vector: unit(2), speechSeconds: 20)
        let sam = store.print(for: "sam@acme.com")!
        XCTAssertEqual(sam.meetings, 2)
        XCTAssertEqual(sam.speechSeconds, 60)
        XCTAssertEqual(sam.displayName, "Sam Jones")
        XCTAssertEqual(sam.vector[1], sam.vector[2], accuracy: 0.001)
        XCTAssertEqual(sqrt(sam.vector.reduce(0) { $0 + $1 * $1 }), 1, accuracy: 0.001, "stays unit length")

        let reloaded = VoicePrintStore(root: root)
        XCTAssertEqual(reloaded.prints.count, 2)
        reloaded.removeAll(keepSelf: true)
        XCTAssertEqual(reloaded.prints.map(\.key), [VoicePrint.selfKey])
        XCTAssertEqual(VoicePrintStore(root: root).prints.count, 1)
        reloaded.remove(key: VoicePrint.selfKey)
        XCTAssertTrue(VoicePrintStore(root: root).prints.isEmpty)
    }

    func testMatcherIsOneToOneSelfFirstAndHonoursThresholds() {
        let now = Date()
        func print(_ key: String, _ v: [Float]) -> VoicePrint {
            VoicePrint(key: key, displayName: key, email: key == "self" ? nil : key, vector: v, meetings: 1, speechSeconds: 60, createdAt: now, updatedAt: now)
        }
        let me = print(VoicePrint.selfKey, unit(0))
        let sam = print("sam@acme.com", unit(1))
        let near = VoicePrint.normalised([0.8, 0.6, 0, 0])   // 0.8 to me, 0.6 to sam
        let candidates = [
            VoicePrintMatcher.Candidate(speakerID: 1000, vector: near, speechSeconds: 30),
            VoicePrintMatcher.Candidate(speakerID: 1001, vector: VoicePrint.normalised([0.3, 0.95, 0, 0]), speechSeconds: 30),
            VoicePrintMatcher.Candidate(speakerID: 1002, vector: VoicePrint.normalised([0, 0.5, 0.87, 0]), speechSeconds: 30),
            VoicePrintMatcher.Candidate(speakerID: 1003, vector: unit(0), speechSeconds: 5),
        ]
        let matches = VoicePrintMatcher.assign(candidates: candidates, prints: [sam, me])
        let byID = Dictionary(uniqueKeysWithValues: matches.map { ($0.speakerID, $0) })
        XCTAssertEqual(byID[1000]?.print.key, VoicePrint.selfKey, "self settles first even though 1000 also resembles sam")
        XCTAssertTrue(byID[1000]!.isConfident)
        XCTAssertEqual(byID[1001]?.print.key, "sam@acme.com")
        XCTAssertTrue(byID[1001]!.isConfident)
        XCTAssertNil(byID[1002], "0.5 to sam, but sam is taken and nothing else is above the confirm band")
        XCTAssertNil(byID[1003], "too little speech")

        let weak = VoicePrintMatcher.assign(candidates: [VoicePrintMatcher.Candidate(speakerID: 7, vector: VoicePrint.normalised([0.5, 0.87, 0, 0]), speechSeconds: 30)], prints: [sam])
        XCTAssertEqual(weak.count, 1)
        XCTAssertTrue(weak[0].isConfident, "0.87 to sam is a confident match")
        let suggestion = VoicePrintMatcher.assign(candidates: [VoicePrintMatcher.Candidate(speakerID: 8, vector: VoicePrint.normalised([0.87, 0.5, 0, 0]), speechSeconds: 30)], prints: [sam])
        XCTAssertEqual(suggestion.count, 1)
        XCTAssertFalse(suggestion[0].isConfident)
        XCTAssertEqual(suggestion[0].similarity, 0.5, accuracy: 0.01)
    }

    func testCollectorWindowsOnlyExclusiveSpeechAndAveragesPerSlot() async {
        let rate = Int(OnDeviceSpeakerTimeline.sampleRate)
        let collector = VoicePrintCollector { samples in
            // Fake embedder: the window's mean amplitude goes into dimension 0, the rest zero.
            let mean = samples.reduce(0, +) / Float(samples.count)
            return [mean, 1, 0, 0]
        }
        // 20 s of audio: slot 0 at amplitude 0.5 for the first 10 s, slot 1 at 0.25 after.
        let audio = [Float](repeating: 0.5, count: rate * 10) + [Float](repeating: 0.25, count: rate * 10)
        collector.noteAudio(source: .microphone, samples: audio)
        var dominant = [UInt8](repeating: 0, count: 1000) + [UInt8](repeating: 1, count: 1000)
        var exclusive = [Bool](repeating: true, count: 2000)
        // Two seconds of overlap in the middle must not be used.
        for i in 900..<1100 { exclusive[i] = false }
        dominant[1999] = OnDeviceSpeakerTimeline.silence
        collector.noteFrames(source: .microphone, startFrame: 0, dominant: dominant, exclusive: exclusive)
        await collector.finish()
        let voices = collector.snapshot().sorted { $0.slot < $1.slot }
        XCTAssertEqual(voices.map(\.slot), [0, 1])
        XCTAssertEqual(voices[0].speechSeconds, 9, accuracy: 0.02, "6 s window plus a 3 s tail; the overlap second is out")
        XCTAssertEqual(voices[1].speechSeconds, 6, accuracy: 0.02, "one window; the 2.99 s tail is under the 3 s minimum and dropped")
        XCTAssertEqual(voices[0].vector[0] / voices[0].vector[1], 0.5, accuracy: 0.01)
        XCTAssertEqual(voices[1].vector[0] / voices[1].vector[1], 0.25, accuracy: 0.01)
    }

    func testTimelineReportsExclusivityAndFrameOffsets() {
        let timeline = OnDeviceSpeakerTimeline(sources: [.microphone])
        var seen: [(Int, [UInt8], [Bool])] = []
        timeline.onFrames = { _, start, frames, exclusive in seen.append((start, frames, exclusive)) }
        // 3 frames, 2 slots: only slot 0; both; silence.
        timeline.append(source: .microphone, probabilities: [0.9, 0.1, 0.7, 0.8, 0.2, 0.3], frameCount: 3, numSpeakers: 2)
        timeline.append(source: .microphone, probabilities: [0.1, 0.9], frameCount: 1, numSpeakers: 2)
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0].0, 0)
        XCTAssertEqual(seen[0].1, [0, 1, OnDeviceSpeakerTimeline.silence])
        XCTAssertEqual(seen[0].2, [true, false, false])
        XCTAssertEqual(seen[1].0, 3)
        XCTAssertEqual(seen[1].1, [1])
    }

    func testStableProviderMapOnlyCoversOnDeviceSources() {
        var state = SpeakerIdentityState()
        state.beginConnection(preservingIdentities: false)
        state.setStableProviderSources([.microphone])
        let a = state.appSpeakerID(source: .microphone, providerID: 0)
        let b = state.appSpeakerID(source: .microphone, providerID: 1)
        _ = state.appSpeakerID(source: .system, providerID: 0)
        let map = state.stableProviderMap()
        XCTAssertEqual(map[.microphone]?[0], a)
        XCTAssertEqual(map[.microphone]?[1], b)
        XCTAssertNil(map[.system])
    }

    func testPrintsNeverReachTheCloudDocumentOrExports() throws {
        XCTAssertFalse(MeetingSyncDocument.knownKeys.contains { $0.lowercased().contains("voice") })
        let meeting = Meeting(title: "Budget", startTime: Date(), endTime: Date().addingTimeInterval(60),
                              segments: [TranscriptSegment(text: "Hello", speaker: 0, timestamp: 0, isFinal: true)])
        meeting.speakerNames = ["0": "Sam"]
        let doc = try JSONSerialization.data(withJSONObject: MeetingSyncDocument.encode(meeting, segments: meeting.segments))
        XCTAssertFalse(String(decoding: doc, as: UTF8.self).lowercased().contains("voice"))
        let payload = try JSONEncoder().encode(WebhookService.payloadFromMeeting(meeting))
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).lowercased().contains("voice"))
        XCTAssertFalse(meeting.fullMeetingAsMarkdown().lowercased().contains("voice print"))
    }
}


private actor VoiceLearningTestGate {
    private var released = false
    private var pending: [CheckedContinuation<[Float], Never>] = []
    func vector() async -> [Float] {
        if released { return [1, 0, 0, 0] }
        return await withCheckedContinuation { pending.append($0) }
    }
    func release() {
        released = true
        for continuation in pending { continuation.resume(returning: [1, 0, 0, 0]) }
        pending.removeAll()
    }
}
