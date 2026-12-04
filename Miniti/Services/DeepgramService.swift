import Foundation
import Combine

// MARK: - Transcription Language

enum TranscriptionLanguage: String, CaseIterable, Codable {
    case english = "en"
    case spanish = "es"
    case swedish = "sv"
    case greek = "el"
    case french = "fr"
    case german = "de"
    case portuguese = "pt"
    case italian = "it"
    case dutch = "nl"
    case polish = "pl"
    case russian = "ru"
    
    var flag: String {
        switch self {
        case .english: return "🇬🇧"
        case .spanish: return "🇪🇸"
        case .swedish: return "🇸🇪"
        case .greek: return "🇬🇷"
        case .french: return "🇫🇷"
        case .german: return "🇩🇪"
        case .portuguese: return "🇵🇹"
        case .italian: return "🇮🇹"
        case .dutch: return "🇳🇱"
        case .polish: return "🇵🇱"
        case .russian: return "🇷🇺"
        }
    }
    
    var displayName: String {
        switch self {
        case .english: return "\(flag) english"
        case .spanish: return "\(flag) español"
        case .swedish: return "\(flag) svenska"
        case .greek: return "\(flag) ελληνικά"
        case .french: return "\(flag) français"
        case .german: return "\(flag) deutsch"
        case .portuguese: return "\(flag) português"
        case .italian: return "\(flag) italiano"
        case .dutch: return "\(flag) nederlands"
        case .polish: return "\(flag) polski"
        case .russian: return "\(flag) русский"
        }
    }
    
    var englishName: String {
        switch self {
        case .english: return "English"
        case .spanish: return "Spanish"
        case .swedish: return "Swedish"
        case .greek: return "Greek"
        case .french: return "French"
        case .german: return "German"
        case .portuguese: return "Portuguese"
        case .italian: return "Italian"
        case .dutch: return "Dutch"
        case .polish: return "Polish"
        case .russian: return "Russian"
        }
    }
    
    var defaultFillers: [String] {
        switch self {
        case .english:
            // Hesitation entries must match Deepgram's filler vocabulary verbatim
            // (uh, um, mhmm, uh-huh, ...) — it never emits "hmm", "hm" or "er".
            return ["um", "uh", "mhmm", "mhm", "ah", "like", "basically", "literally",
                    "actually", "honestly", "uh huh", "you know", "i mean", "kind of", "sort of"]
        case .spanish:
            return ["eh", "este", "bueno", "o sea", "pues", "es que", "digamos", "entonces", "a ver"]
        case .swedish:
            return ["eh", "öh", "liksom", "typ", "alltså", "asså", "va", "ju", "ba"]
        case .greek:
            return ["ε", "εε", "δηλαδή", "κοίτα", "λοιπόν", "ας πούμε", "τέλος πάντων"]
        case .french:
            return ["euh", "ben", "genre", "en fait", "du coup", "voilà", "quoi", "bah", "bon"]
        case .german:
            return ["äh", "ähm", "halt", "also", "sozusagen", "quasi", "irgendwie", "na ja", "genau"]
        case .portuguese:
            return ["é", "né", "tipo", "assim", "então", "bom", "quer dizer", "enfim"]
        case .italian:
            return ["ehm", "cioè", "tipo", "allora", "praticamente", "insomma", "diciamo", "boh"]
        case .dutch:
            return ["eh", "uhm", "eigenlijk", "zeg maar", "weet je", "dus", "nou", "gewoon"]
        case .polish:
            return ["ee", "no", "w sumie", "jakby", "znaczy", "generalnie", "w zasadzie", "tak naprawdę"]
        case .russian:
            return ["эм", "ну", "вот", "типа", "короче", "как бы", "в общем", "значит", "так сказать"]
        }
    }
}

enum PersonalDictionaryPreferences {
    static let storageKey = "personalDictionaryTerms.v1"
    static let correctionsStorageKey = "personalDictionaryCorrections.v1"
    static let systemKeyterms = ["Miniti", "Lightdash", "Ahuja"]
    static let maxCorrections = 100

    struct CorrectionPair: Codable, Equatable, Hashable, Identifiable, Sendable {
        /// Normalized find text (trimmed, whitespace-collapsed, lowercased).
        var heard: String
        /// Replacement text as the user typed it (trimmed, whitespace-collapsed).
        var correct: String

        var id: String { heard }
    }

    static func currentTerms(defaults: UserDefaults = .standard) -> [String] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }

        return normalizedTerms(decoded)
    }

    static func save(_ terms: [String], defaults: UserDefaults = .standard) {
        let normalized = normalizedTerms(terms)
        guard !normalized.isEmpty else {
            defaults.removeObject(forKey: storageKey)
            return
        }

        guard let data = try? JSONEncoder().encode(normalized) else { return }
        defaults.set(data, forKey: storageKey)
    }

    static func currentCorrections(defaults: UserDefaults = .standard) -> [CorrectionPair] {
        guard let data = defaults.data(forKey: correctionsStorageKey),
              let decoded = try? JSONDecoder().decode([CorrectionPair].self, from: data) else {
            return []
        }
        return normalizedCorrections(decoded)
    }

    /// Persist correction pairs. Also adds each `correct` value to the term list
    /// when missing so the next Deepgram connect learns the preferred spelling.
    static func saveCorrections(_ pairs: [CorrectionPair], defaults: UserDefaults = .standard) {
        let normalized = normalizedCorrections(pairs)
        guard !normalized.isEmpty else {
            defaults.removeObject(forKey: correctionsStorageKey)
            return
        }
        guard let data = try? JSONEncoder().encode(normalized) else { return }
        defaults.set(data, forKey: correctionsStorageKey)

        var terms = currentTerms(defaults: defaults)
        var termKeys = Set(terms.map { $0.lowercased() })
        var termsChanged = false
        for pair in normalized {
            let key = pair.correct.lowercased()
            guard !termKeys.contains(key) else { continue }
            terms.append(pair.correct)
            termKeys.insert(key)
            termsChanged = true
        }
        if termsChanged {
            save(terms, defaults: defaults)
        }
    }

    /// Outcome of adding one correction from any surface (live pill, trim view,
    /// Settings). Callers must not report success on `.invalid` or `.full`.
    enum UpsertResult: Equatable {
        case saved
        /// The pair normalized to nothing (empty side, or heard == correct).
        case invalid
        /// The store already holds `maxCorrections` other pairs.
        case full
    }

    /// Add or replace the correction for `heard`. An existing pair with the same
    /// normalized `heard` is replaced (last write wins) rather than silently
    /// dropped by the first-wins dedupe in `normalizedCorrections`.
    @discardableResult
    static func upsertCorrection(
        heard: String,
        correct: String,
        defaults: UserDefaults = .standard
    ) -> UpsertResult {
        guard let incoming = normalizedCorrections([CorrectionPair(heard: heard, correct: correct)]).first else {
            return .invalid
        }
        var pairs = currentCorrections(defaults: defaults)
        if let existing = pairs.firstIndex(where: { $0.heard == incoming.heard }) {
            pairs[existing] = incoming
        } else {
            guard pairs.count < maxCorrections else { return .full }
            pairs.append(incoming)
        }
        saveCorrections(pairs, defaults: defaults)
        return .saved
    }

    static func normalizedCorrections(_ pairs: [CorrectionPair]) -> [CorrectionPair] {
        var seen = Set<String>()
        var normalized: [CorrectionPair] = []
        for pair in pairs {
            // Colons are stripped: Deepgram's `replace=find:replacement` splits on
            // the colon, so a colon inside either side would corrupt the pair.
            let heardAsTyped = pair.heard
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            let heard = heardAsTyped.lowercased()
            let correct = pair.correct
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            guard !heard.isEmpty, !correct.isEmpty else { continue }
            // Only an exact identity is meaningless. A capitals-only fix ("lightdash"
            // to "Lightdash") is the most common correction for a product or person
            // name: the matcher is case-insensitive and Deepgram `replace` keeps the
            // replacement's case, so it works everywhere the pair is applied.
            guard heardAsTyped != correct else { continue }
            guard !seen.contains(heard) else { continue }
            seen.insert(heard)
            normalized.append(CorrectionPair(heard: heard, correct: correct))
            if normalized.count >= maxCorrections { break }
        }
        return normalized
    }

    static func normalizedTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []

        for term in terms {
            let compacted = term
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            guard !compacted.isEmpty else { continue }

            let key = compacted.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            normalized.append(compacted)
        }

        return normalized
    }

    static func deepgramKeyterms(personalTerms: [String], sessionTerms: [String] = []) -> [String] {
        var seen = Set<String>()
        var keyterms: [String] = []

        // Cap at Nova-3's keyterm budget; keep system + personal terms first.
        let maxKeyterms = 100
        for term in systemKeyterms + normalizedTerms(personalTerms) + normalizedTerms(sessionTerms) {
            guard keyterms.count < maxKeyterms else { break }
            let key = term.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            keyterms.append(term)
        }

        return keyterms
    }

    /// Deepgram `replace=heard:correct` query items. Cap matches the correction store.
    static func deepgramReplaceItems(corrections: [CorrectionPair]) -> [URLQueryItem] {
        normalizedCorrections(corrections).prefix(maxCorrections).map { pair in
            URLQueryItem(name: "replace", value: "\(pair.heard):\(pair.correct)")
        }
    }

    /// Build ephemeral Deepgram keyterms from meeting/calendar context.
    /// Prefer attendee names and company domains; include a short meeting title when useful.
    static func sessionKeyterms(
        meetingTitle: String?,
        attendees: [(displayName: String?, domain: String, isSelf: Bool)]
    ) -> [String] {
        var terms: [String] = []
        let consumerDomains: Set<String> = [
            "gmail", "googlemail", "yahoo", "hotmail", "outlook", "icloud",
            "me", "live", "msn", "aol", "proton", "protonmail", "hey"
        ]

        if let title = meetingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            let lowered = title.lowercased()
            if lowered != "untitled" && lowered != "new" && title.count <= 80 {
                terms.append(title)
            }
        }

        for attendee in attendees where !attendee.isSelf {
            if let name = attendee.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                terms.append(name)
            }
            let domain = attendee.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !domain.isEmpty else { continue }
            let company = domain.split(separator: ".").first.map(String.init) ?? ""
            guard company.count >= 3, !consumerDomains.contains(company) else { continue }
            // Preserve a readable casing for prompting (Acme from acme.com).
            terms.append(company.prefix(1).uppercased() + company.dropFirst())
        }

        return normalizedTerms(terms)
    }
}

/// Selection helpers for dictionary corrections (live + saved transcript).
enum TranscriptCorrectionSelection {
    /// Snap a selection outward to word boundaries for dictionary corrections.
    static func snappedHeardText(
        in storage: NSAttributedString,
        selectedRange: NSRange,
        finalizedLength: Int,
        maxCharacters: Int = 80
    ) -> String? {
        guard selectedRange.length > 0,
              selectedRange.location >= 0,
              NSMaxRange(selectedRange) <= finalizedLength,
              NSMaxRange(selectedRange) <= storage.length else {
            return nil
        }
        let nsString = storage.string as NSString
        var wordStart = selectedRange.location
        var wordEnd = NSMaxRange(selectedRange)
        // Scan only a bounded window around the selection. This runs on every
        // selection change while dragging, and the live document grows without
        // bound; a full-document word enumeration here is a hot-path violation.
        // The window is wider than `maxCharacters`, so anything it cannot reach
        // would be rejected by the length cap anyway.
        let windowStart = max(0, selectedRange.location - maxCharacters)
        let windowEnd = min(nsString.length, NSMaxRange(selectedRange) + maxCharacters)
        nsString.enumerateSubstrings(
            in: NSRange(location: windowStart, length: windowEnd - windowStart),
            options: [.byWords, .substringNotRequired]
        ) { _, substringRange, _, stop in
            if selectedRange.location < NSMaxRange(substringRange)
                && NSMaxRange(selectedRange) > substringRange.location {
                wordStart = min(wordStart, substringRange.location)
                wordEnd = max(wordEnd, NSMaxRange(substringRange))
            }
            if substringRange.location > NSMaxRange(selectedRange) {
                stop.pointee = true
            }
        }
        let snapped = NSRange(location: wordStart, length: max(0, wordEnd - wordStart))
        guard snapped.length > 0, NSMaxRange(snapped) <= finalizedLength else { return nil }
        let raw = nsString.substring(with: snapped)
        // A selection that crosses a paragraph would swallow the next turn's
        // speaker header into the "heard" phrase. Corrections are single-turn.
        guard raw.rangeOfCharacter(from: .newlines) == nil else { return nil }
        let collapsed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard !collapsed.isEmpty, collapsed.count <= maxCharacters else { return nil }
        return collapsed
    }

    /// Distinct words from a transcript turn, in order, for the iOS chip picker.
    static func words(in text: String, maxCount: Int = 40) -> [String] {
        let nsString = text as NSString
        var seen = Set<String>()
        var words: [String] = []
        nsString.enumerateSubstrings(
            in: NSRange(location: 0, length: nsString.length),
            options: .byWords
        ) { substring, _, _, stop in
            guard let substring else { return }
            let trimmed = substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            words.append(trimmed)
            if words.count >= maxCount {
                stop.pointee = true
            }
        }
        return words
    }
}

/// Local find/replace for dictionary corrections. Nil / empty store means callers
/// pay zero work. Longest `heard` phrases win so multi-word entries beat sub-words.
struct TranscriptCorrector: Sendable {
    private let replacements: [(regex: NSRegularExpression, template: String)]

    init?(corrections: [PersonalDictionaryPreferences.CorrectionPair]) {
        let normalized = PersonalDictionaryPreferences.normalizedCorrections(corrections)
        guard !normalized.isEmpty else { return nil }

        let sorted = normalized.sorted { $0.heard.count > $1.heard.count }
        var built: [(NSRegularExpression, String)] = []
        built.reserveCapacity(sorted.count)
        for pair in sorted {
            let pattern = "\\b\(NSRegularExpression.escapedPattern(for: pair.heard))\\b"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            // The replacement is user text: "$1" or "\\" must land literally.
            built.append((regex, NSRegularExpression.escapedTemplate(for: pair.correct)))
        }
        guard !built.isEmpty else { return nil }
        replacements = built
    }

    func apply(to text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for entry in replacements {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            // Skip the allocating replace when nothing matches; on the per-final
            // path most pairs match nothing.
            guard entry.regex.firstMatch(in: result, options: [], range: range) != nil else { continue }
            result = entry.regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: entry.template
            )
        }
        return result
    }
}

enum DeepgramAuthorizationScheme: String, Equatable {
    case bearer = "Bearer"
    case token = "Token"

    func authorizationHeader(credential: String) -> String {
        "\(rawValue) \(credential)"
    }
}

/// Which capture source a transcript word/segment came from. Explicit — never
/// inferred from a speaker ID. `unknown` covers malformed multichannel
/// responses (missing or out-of-range `channel_index`).
enum TranscriptSource: String, Codable, Sendable, Equatable, Hashable {
    case microphone
    case system
    case unknown
}

/// Allocates collision-free app speaker IDs from Deepgram's channel-local,
/// socket-local speaker numbers. Provider identity is `(source, providerID,
/// generation)`; the app ID is the presentation/persistence key.
///
/// Mapping contract:
/// - Microphone speakers occupy `micSpeakerID + n` (1000, 1001, …) by
///   first-seen ordinal, preserving `1000` for the first microphone speaker
///   and legacy meetings.
/// - System speakers on the first socket keep their provider number (0, 1, …)
///   so existing display behaviour is unchanged; later sockets allocate fresh
///   sequential low IDs (provider numbers restart at 0 per socket and must
///   not collide with earlier speakers).
/// - Reconnect continuity: while the meeting has seen at most one microphone
///   speaker (the `1000` primary), the first microphone speaker of the next
///   socket maps back to `1000` — preserving the shipped single-user "You"
///   contract. Once several microphone speakers exist, a reconnect cannot
///   tell who is who, so every mic speaker gets a fresh identity.
struct SpeakerRestoration: Equatable {
    enum Phase: Equatable { case idle, pending, unconfirmed, observed, unavailable }
    private(set) var phase: Phase = .idle
    private(set) var deadline: TimeInterval?
    private(set) var connection: UInt64?
    private(set) var attempts = 0
    mutating func begin(now: TimeInterval) -> Bool {
        guard phase == .idle else { return false }
        phase = .pending; deadline = now + 45
        return true
    }
    mutating func attempt(now: TimeInterval) -> Bool {
        guard phase == .pending, let deadline, now < deadline, attempts < 3 else { return false }
        attempts += 1; return true
    }
    mutating func connected(_ generation: UInt64, now: TimeInterval) {
        switch phase {
        case .pending: guard let deadline, now < deadline else { return }
        case .unconfirmed, .observed: break
        case .idle, .unavailable: return
        }
        phase = .unconfirmed; connection = generation; self.deadline = nil
    }
    mutating func observe(_ generation: UInt64) -> Bool {
        guard phase == .unconfirmed, generation == connection else { return false }
        phase = .observed; return true
    }
    mutating func expire(now: TimeInterval) {
        if phase == .pending, let deadline, now >= deadline { phase = .unavailable; self.deadline = nil }
    }
    mutating func cancel() { phase = .unavailable; deadline = nil; connection = nil }
}

struct SpeakerIdentityState: Sendable, Equatable {
    private var assignments: [String: Int] = [:]
    private var nextSystemAppID: Int = 0
    private var nextMicOffset: Int = 0
    private var allocatedMicAppIDs: Set<Int> = []
    private(set) var generation: UInt64 = 0
    private var micContinuityAvailable: Bool = false
    /// Sources whose provider speaker numbers come from the on-device diarizer, which keeps
    /// one arrival-ordered slot per speaker for the whole meeting. Those sources are keyed
    /// at generation 0 so a socket reconnect keeps every app ID; Deepgram-diarized sources
    /// stay generation-aware because Deepgram restarts numbering per socket.
    private var stableProviderSources: Set<TranscriptSource> = []

    /// Begin a new WebSocket connection. `preservingIdentities` keeps earlier
    /// allocations (reconnect within one meeting); false resets for a fresh
    /// recording session.
    mutating func beginConnection(preservingIdentities: Bool) {
        guard preservingIdentities else {
            self = SpeakerIdentityState()
            return
        }
        generation &+= 1
        micContinuityAvailable = stableProviderSources.isEmpty && (allocatedMicAppIDs.isEmpty
            || allocatedMicAppIDs == [DeepgramService.micSpeakerID])
    }

    /// Register app speaker IDs restored from a persisted meeting (resume after
    /// relaunch), so allocations for the next socket cannot collide with them.
    mutating func seedRestoredAppSpeakerIDs(_ ids: Set<Int>) {
        for id in ids {
            if DeepgramService.isMicAppSpeakerID(id) {
                allocatedMicAppIDs.insert(id)
                nextMicOffset = max(nextMicOffset, id - DeepgramService.micSpeakerID + 1)
            } else {
                nextSystemAppID = max(nextSystemAppID, id + 1)
            }
        }
    }

    /// Mark `sources` as diarized on device (provider numbers stable across reconnects).
    /// Call after `beginConnection` for every socket of the session.
    mutating func setStableProviderSources(_ sources: Set<TranscriptSource>) {
        stableProviderSources = sources
    }

    /// Provider slot to app speaker id for the on-device diarized sources (generation 0 keys).
    func stableProviderMap() -> [TranscriptSource: [Int: Int]] {
        var out: [TranscriptSource: [Int: Int]] = [:]
        for (key, appID) in assignments {
            let parts = key.split(separator: "#")
            guard parts.count == 3, parts[2] == "0", let source = TranscriptSource(rawValue: String(parts[0])),
                  stableProviderSources.contains(source), let provider = Int(parts[1]), provider >= 0 else { continue }
            out[source, default: [:]][provider] = appID
        }
        return out
    }

    mutating func appSpeakerID(source: TranscriptSource, providerID: Int) -> Int {
        guard source != .unknown else { return providerID }
        // -1 is an internal unavailable bucket, never a provider identity. Allocate
        // a fresh ordinary app ID so persisted documents remain compatible.
        if providerID == -1, source == .microphone {
            micContinuityAvailable = false
            nextMicOffset = max(1, nextMicOffset)
        }
        let keyGeneration: UInt64 = stableProviderSources.contains(source) ? 0 : generation
        let key = "\(source.rawValue)#\(providerID)#\(keyGeneration)"
        if let existing = assignments[key] { return existing }

        let appID: Int
        switch source {
        case .microphone:
            if micContinuityAvailable {
                appID = DeepgramService.micSpeakerID
                micContinuityAvailable = false
            } else {
                var candidate = DeepgramService.micSpeakerID + nextMicOffset
                while allocatedMicAppIDs.contains(candidate) {
                    nextMicOffset += 1
                    candidate = DeepgramService.micSpeakerID + nextMicOffset
                }
                appID = candidate
                nextMicOffset += 1
            }
            allocatedMicAppIDs.insert(appID)
        case .system:
            if keyGeneration == 0 && providerID >= 0 {
                appID = providerID
                nextSystemAppID = max(nextSystemAppID, providerID + 1)
            } else {
                appID = nextSystemAppID
                nextSystemAppID += 1
            }
        case .unknown:
            appID = providerID
        }
        assignments[key] = appID
        return appID
    }

    var micAppSpeakerIDs: Set<Int> { allocatedMicAppIDs }
}

/// Counts transport evidence without a main-actor hop for every audio packet.
/// A callback from an old socket cannot update a replacement's evidence.
final class AudioTransportEvidence: @unchecked Sendable {
    struct Snapshot {
        var generation: UInt64 = 0
        var attempts = 0
        var completions = 0
        var localIngests = 0
        var dropped = 0
    }
    private let lock = NSLock()
    private var value = Snapshot()
    func reset(generation: UInt64) { lock.lock(); defer { lock.unlock() }; value = Snapshot(generation: generation) }
    func attempt(connected: Bool, local: Bool) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        if !connected { value.dropped = min(99_999_999, value.dropped + 1) }
        else if local { value.localIngests = min(99_999_999, value.localIngests + 1) }
        else { value.attempts = min(99_999_999, value.attempts + 1) }
        return value.generation
    }
    func completed(generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard value.generation == generation else { return }
        value.completions = min(99_999_999, value.completions + 1)
    }
    var snapshot: Snapshot { lock.lock(); defer { lock.unlock() }; return value }
}

/// Capture time survives buffering and connection replacement. The meeting clock excludes pause.
nonisolated struct CapturedPCMFrame: Sendable {
    let data: Data
    let captureTime: TimeInterval
    let meetingTime: TimeInterval
}

/// Latest five seconds, including silence for a capture discontinuity. Dropped prefixes
/// move the replacement's clock anchor; submitted frames never enter this buffer.
nonisolated struct PCMTransitionBuffer {
    let bytesPerSecond: Int
    var frames: [CapturedPCMFrame] = []
    private(set) var bytes = 0
    private(set) var droppedBytes = 0
    mutating func append(_ frame: CapturedPCMFrame) {
        guard !frame.data.isEmpty, frame.meetingTime.isFinite, frame.captureTime.isFinite else { return }
        let limit = bytesPerSecond * 5
        if let previous = frames.last {
            let end = previous.meetingTime + Double(previous.data.count) / Double(bytesPerSecond)
            let gap = frame.meetingTime - end
            if gap > 1.0 / 16000 {
                let alignment = bytesPerSecond / 16000
                let gapBytes = Int((gap * 16000).rounded()) * alignment
                if gapBytes >= limit {
                    droppedBytes += bytes + gapBytes
                    frames.removeAll(keepingCapacity: true); bytes = 0
                } else {
                    frames.append(CapturedPCMFrame(data: Data(count: gapBytes),
                        captureTime: previous.captureTime + Double(previous.data.count) / Double(bytesPerSecond), meetingTime: end))
                    bytes += gapBytes
                }
            }
        }
        frames.append(frame); bytes += frame.data.count
        while bytes > limit, !frames.isEmpty {
            let first = frames.removeFirst()
            bytes -= first.data.count; droppedBytes += first.data.count
        }
    }
}

/// One in-flight socket send and a bounded pending FIFO. A generation change abandons
/// uncertain submitted packets; they are never retried on a different connection.
nonisolated final class BoundedPCMSender: @unchecked Sendable {
    typealias Completion = @Sendable () -> Void
    typealias Send = @Sendable (Data, @escaping Completion) -> Void
    struct Snapshot: Sendable {
        var queuedBytes: Int
        var activeBytes: Int
        var droppedBytes: Int
        var oldestAge: TimeInterval
        var isDrained: Bool { queuedBytes == 0 && activeBytes == 0 }
    }
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var limit = 0
    private var accepting = false
    private var pending: [(CapturedPCMFrame, TimeInterval)] = []
    private var pendingBytes = 0
    private var activeBytes = 0
    private var activeSince: TimeInterval?
    private var droppedBytes = 0
    private var send: Send?
    private var overflow: (@Sendable () -> Void)?
    private var reportedOverflow = false

    func begin(limit: Int, send: @escaping Send, overflow: @escaping @Sendable () -> Void) {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1
        self.limit = limit
        self.send = send
        self.overflow = overflow
        accepting = true
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0; activeBytes = 0; droppedBytes = 0
        activeSince = nil; reportedOverflow = false
    }

    @discardableResult func enqueue(_ data: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        enqueue(CapturedPCMFrame(data: data, captureTime: now, meetingTime: now), now: now)
    }

    @discardableResult func enqueue(_ frame: CapturedPCMFrame, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let data = frame.data
        guard !data.isEmpty else { return true }
        lock.lock()
        guard accepting else {
            if reportedOverflow { droppedBytes += data.count }
            lock.unlock(); return false
        }
        guard pendingBytes + activeBytes + data.count <= limit else {
            droppedBytes += data.count
            accepting = false // Do not compress a dropped interval by sending later packets.
            let report = reportedOverflow ? nil : overflow
            reportedOverflow = true
            lock.unlock()
            report?()
            return false
        }
        pending.append((frame, now)); pendingBytes += data.count
        let work = takeNextLocked()
        lock.unlock()
        dispatch(work)
        return true
    }

    /// Reserving the active send owns it for the old generation, even if completion is uncertain.
    func takeUnsubmitted() -> [CapturedPCMFrame] {
        lock.lock(); defer { lock.unlock() }
        accepting = false
        let frames = pending.map { $0.0 }
        pending.removeAll(keepingCapacity: true); pendingBytes = 0
        return frames
    }
    func stopAccepting() { lock.lock(); accepting = false; lock.unlock() }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        generation &+= 1; accepting = false
        pending.removeAll(); pendingBytes = 0; activeBytes = 0; activeSince = nil
        send = nil; overflow = nil
    }
    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        let first = activeSince ?? pending.first?.1
        return Snapshot(queuedBytes: pendingBytes, activeBytes: activeBytes, droppedBytes: droppedBytes,
                        oldestAge: first.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? 0)
    }
    private typealias Work = (Data, UInt64, Send)
    private func takeNextLocked() -> Work? {
        guard activeBytes == 0, !pending.isEmpty, let send else { return nil }
        let (frame, time) = pending.removeFirst()
        let data = frame.data
        pendingBytes -= data.count; activeBytes = data.count; activeSince = time
        return (data, generation, send)
    }
    private func dispatch(_ work: Work?) {
        guard let (data, token, send) = work else { return }
        send(data) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard token == self.generation else { self.lock.unlock(); return }
            self.activeBytes = 0; self.activeSince = nil
            let next = self.takeNextLocked()
            self.lock.unlock()
            self.dispatch(next)
        }
    }
}

@MainActor
final class DeepgramService: NSObject, ObservableObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    /// Seams for tests: a `URLProtocol`-backed configuration can refuse or drop the WebSocket
    /// handshake, and the endpoint can point at a local server. Production leaves both alone.
    var sessionConfiguration: URLSessionConfiguration = .default
    var endpointURL = URL(string: "wss://api.deepgram.com/v1/listen")!
    var socketStarter: (URLSessionWebSocketTask) -> Void = { $0.resume() }
    nonisolated(unsafe) var socketSend: @Sendable (URLSessionWebSocketTask, Data, @escaping @Sendable (Error?) -> Void) -> Void = { task, data, completion in
        task.send(.data(data), completionHandler: completion)
    }

    /// Controlled drain seam; production uses the active socket or local recognizer.
    var finalDrainOperation: (@MainActor () async -> Void)?
    var finalDrainDuration: Duration = .seconds(5)
    var localFinalDeliveryDuration: Duration = .milliseconds(800)
    private(set) var lastFinalizationComplete = true
    private var receivedTerminalMetadata = false
    nonisolated let pcmSender = BoundedPCMSender()
    private let audioRouteLock = NSRecursiveLock()
    nonisolated(unsafe) private var handoffBuffer: PCMTransitionBuffer?
    nonisolated(unsafe) private var expectedAudioTime: TimeInterval?
    nonisolated(unsafe) var audioWillSubmit: (@Sendable (Data) -> Void)?
    @Published private(set) var audioLossDetected = false

    func beginAudioHandoff(bytesPerSecond: Int) {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        guard handoffBuffer == nil else { return }
        var buffer = PCMTransitionBuffer(bytesPerSecond: bytesPerSecond)
        for frame in pcmSender.takeUnsubmitted() { buffer.append(frame) }
        handoffBuffer = buffer
    }
    private var handoffHasDroppedAudio: Bool {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        return (handoffBuffer?.droppedBytes ?? 0) > 0
    }
    var firstHandoffFrame: CapturedPCMFrame? {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        return handoffBuffer?.frames.first
    }
    @discardableResult func finishAudioHandoff(prepare: (CapturedPCMFrame) -> Void) -> Bool {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        guard _sendConnected, let buffer = handoffBuffer, let first = buffer.frames.first else { return false }
        prepare(first)
        if buffer.droppedBytes > 0 { audioLossDetected = true }
        handoffBuffer = nil
        expectedAudioTime = nil
        for frame in buffer.frames { sendCapturedAudio(frame) }
        return true
    }
    func cancelAudioHandoff() {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        if let buffer = handoffBuffer, buffer.bytes > 0 || buffer.droppedBytes > 0 { audioLossDetected = true }
        handoffBuffer = nil
    }
    /// Ending-grace has its own explicit timeline adjustment, so do not pad that pause again.
    func skipCapturePause() {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        expectedAudioTime = nil
    }
    func resetAudioLoss() { audioLossDetected = false }

    var localFinishOperation: (@MainActor () async -> Void)?
    // POC: 17.5 min of Nemotron audio decoded in 16 s on M5 Pro, 47 ms p95
    // per 1.12 s live chunk. Allow 30 s for queued decode/tail, then 0.8 s for
    // MainActor delivery. This safety cap is not a guarantee on unmeasured Macs.
    var localFinishTimeout: Duration = .seconds(30)

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var credential: String = ""
    private var authorizationScheme: DeepgramAuthorizationScheme = .token
    private var isConnected = false
    private var socketIsOpen = false
    private var connectionLanguage = "en"
    private var connectionGeneration: UInt64 = 0
    var diagnosticConnectionGeneration: UInt64 { connectionGeneration }
    nonisolated let transportEvidence = AudioTransportEvidence()
    private(set) var transcriptEvidenceUptime: TimeInterval = 0
    private var initialConnectionTimeout: Task<Void, Never>?
    var connectionTimeoutSeconds: TimeInterval = 12
    private(set) var initialConnectionFailure: DeepgramInitialFailure?
    
    // Concurrent-safe references for sendAudio (avoids main actor hop per buffer).
    // Written from @MainActor (connect/disconnect), read from audio thread (sendAudio).
    nonisolated(unsafe) private var _sendTask: URLSessionWebSocketTask?
    nonisolated(unsafe) private var _sendConnected = false
    /// On-device speaker timeline for the current session, or nil when Deepgram diarizes.
    /// Read on the audio thread (`sendAudio`) and captured into the off-main parse.
    nonisolated(unsafe) private var _onDeviceTimeline: OnDeviceSpeakerTimeline?
    /// True until the first audio packet of the current socket, which pins socket time 0
    /// onto the diarizer clock.
    nonisolated(unsafe) private var _socketAudioStartPending = false
    /// On-device recogniser for the current session, or nil when a Deepgram socket transcribes.
    /// Read on the audio thread (`sendAudio`); while set there is no socket task, so audio
    /// cannot reach Deepgram.
    nonisolated(unsafe) private var _localSession: OnDeviceTranscriptionService.Session?
    /// Capture topology for the local session, readable on the audio thread.
    nonisolated(unsafe) private var _localMultichannel = false
    nonisolated(unsafe) private var _localMonoSource: TranscriptSource = .microphone
    /// True while the current session transcribes on this device.
    @Published private(set) var isTranscribingOnDevice = false
    
    var onProviderSpeakerEvidence: ((UInt64) -> Void)?
    private(set) var lastProviderSpeakerEvidenceGeneration: UInt64?
    var requiresProviderSpeakerLabels = false
    var usesProviderDiarization: Bool { _localSession == nil && _onDeviceTimeline == nil }
    @Published var transcriptUpdate: TranscriptUpdate?
    /// Wall-clock time of the last `SpeechStarted` event from Deepgram's own voice
    /// activity detection (`vad_events=true`). Speech-specific, unlike the raw capture
    /// level, so a fan or keyboard does not count as someone talking.
    @Published private(set) var lastSpeechStartedAt: CFAbsoluteTime = 0
    @Published var speakerSegments: [SpeakerSegment] = []  // Multiple segments per response
    @Published var connectionState: ConnectionState = .disconnected {
        didSet { if (oldValue == .connected) != (connectionState == .connected) { connectivityRevision &+= 1 } }
    }
    /// Counts every change between connected and not connected. Unlike the connection generation,
    /// it changes when a socket opens or closes by itself and does not change for a connection
    /// attempt that never opened, so two equal readings mean the socket was up, or down, throughout.
    private(set) var connectivityRevision: UInt64 = 0
    @Published var error: Error?
    
    // Track speakers across the session
    private var speakerHistory: [Int: SpeakerInfo] = [:]
    private var keepAliveTimer: Timer?
    
    /// When true, streaming audio is stereo and results arrive per-channel via
    /// `channel_index`. Channel 0 is always the local mic.
    private var isMultichannel = false

    /// Source attributed to mono (single-channel) responses, decided by the
    /// caller from the active capture topology (mic-only vs system-only).
    private var monoSource: TranscriptSource = .microphone

    /// Collision-free app speaker ID allocation across sources and reconnects.
    /// Survives reconnects within one meeting; reset for a fresh session.
    private var speakerIdentityState = SpeakerIdentityState()

    /// App speaker IDs allocated to microphone-channel speakers this session.
    var micAppSpeakerIDs: Set<Int> { speakerIdentityState.micAppSpeakerIDs }
    /// Diarizer slot to app speaker id, for the voice print matcher.
    var onDeviceSpeakerMap: [TranscriptSource: [Int: Int]] { speakerIdentityState.stableProviderMap() }

    /// Register app speaker IDs restored from a persisted meeting before a
    /// resume connect, so new allocations cannot collide with restored ones.
    func seedRestoredSpeakerIdentities(_ ids: Set<Int>) {
        speakerIdentityState.seedRestoredAppSpeakerIDs(ids)
    }

    /// Reserved app speaker ID for the first microphone speaker ("You" in
    /// single-speaker meetings, and all mic speech in legacy meetings).
    /// Microphone speakers occupy `micSpeakerID + n`.
    nonisolated static let micSpeakerID = 1000

    /// Whether an app speaker ID belongs to the microphone range.
    nonisolated static func isMicAppSpeakerID(_ id: Int) -> Bool {
        id >= micSpeakerID
    }
    /// Deepgram channel index for local mic in multichannel mode.
    nonisolated static let micChannelIndex = 0
    /// Deepgram channel index for system/remote audio in multichannel mode.
    nonisolated static let systemChannelIndex = 1
    
    enum ConnectionState {
        case disconnected
        case connecting
        case connected
        case error
    }
    
    struct TranscriptUpdate: Equatable, Sendable {
        let text: String
        let speaker: Int
        let isFinal: Bool
        let confidence: Double
        let words: [Word]
        /// Deepgram stream channel for multichannel audio (`0` mic, `1` system).
        /// Nil for mono responses that omit `channel_index`.
        let channelIndex: Int?
        /// Explicit capture source for this response.
        let source: TranscriptSource
        var languageCodeRaw: String? = nil
        var languageEvidenceRaw: String? = nil
        var speakerSeparationUnavailable: Bool = false
        var speakerTimelineID: UUID? = nil

        struct Word: Equatable, Sendable {
            let text: String
            let start: Double
            let end: Double
            let confidence: Double
            let speaker: Int
            let speakerConfidence: Double?
            var language: String? = nil
        }
    }

    // Represents a continuous segment from one speaker
    struct SpeakerSegment: Identifiable, Equatable, Sendable {
        let id: UUID
        let speaker: Int
        let text: String
        let startTime: Double
        let endTime: Double
        let isFinal: Bool
        let confidence: Double
        /// Deepgram stream channel for multichannel audio (`0` mic, `1` system).
        /// Nil for mono responses that omit `channel_index`.
        let channelIndex: Int?
        /// Explicit capture source for this segment.
        let source: TranscriptSource
        var finalResultID: UUID? = nil
        var languageCodeRaw: String? = nil
        var languageEvidenceRaw: String? = nil
    }
    
    // Track info about each speaker
    struct SpeakerInfo: Sendable {
        var wordCount: Int = 0
        var totalDuration: Double = 0
        var firstSeen: Date = Date()
    }
    
    struct PendingSpeakerEvidence: Sendable {
        var wordCount: Int = 0
        var duration: Double = 0
        var speakerConfidenceSum: Double = 0
        var speakerConfidenceCount: Int = 0
        
        mutating func add(words: ArraySlice<TranscriptUpdate.Word>) {
            guard !words.isEmpty else { return }
            wordCount += words.count
            if let first = words.first, let last = words.last {
                duration += max(0, last.end - first.start)
            }
            for word in words {
                if let conf = word.speakerConfidence {
                    speakerConfidenceSum += conf
                    speakerConfidenceCount += 1
                }
            }
        }
        
        var averageSpeakerConfidence: Double? {
            guard speakerConfidenceCount > 0 else { return nil }
            return speakerConfidenceSum / Double(speakerConfidenceCount)
        }
    }

    /// How hard an additional mic speaker (1001+) must work to earn promotion.
    /// `strict` is used in remote-likely meetings so headset bleed / diarizer
    /// churn cannot mint clones of the sole local talker.
    enum MicSpeakerPromotionPolicy: String, Sendable, Equatable {
        case standard
        case strict

        var minWordsForNewMicSpeaker: Int {
            switch self {
            case .standard: return 6
            case .strict: return 12
            }
        }

        var minDurationForNewMicSpeaker: Double {
            switch self {
            case .standard: return 1.50
            case .strict: return 4.0
            }
        }

        var minAverageSpeakerConfidenceForNewMicSpeaker: Double {
            switch self {
            case .standard: return 0.65
            case .strict: return 0.85
            }
        }
    }
    
    private var confirmedSpeakerIDs: Set<Int> = []
    private var pendingSpeakerEvidence: [Int: PendingSpeakerEvidence] = [:]
    private var lastCommittedSpeakerBySource: [TranscriptSource: Int] = [:]
    /// Pushed from AppState when environment inference transitions; default
    /// `standard` preserves shared-mic room behaviour.
    var micSpeakerPromotionPolicy: MicSpeakerPromotionPolicy = .standard
    
    /// - Parameters:
    ///   - credential: Managed JWT or BYOK Deepgram API key.
    ///   - authorizationScheme: `.bearer` for managed JWTs, `.token` for BYOK API keys.
    func configure(credential: String, authorizationScheme: DeepgramAuthorizationScheme) {
        self.credential = credential
        self.authorizationScheme = authorizationScheme
    }
    
    nonisolated(unsafe) private var wsMessageCount: Int = 0
    nonisolated(unsafe) private var lastWsHeartbeat: CFAbsoluteTime = 0
    nonisolated(unsafe) private var audioPacketsSent: Int = 0
    nonisolated(unsafe) private var audioBytesSent: Int = 0

    // Gap evidence (3.10.0 TG1). These run for the life of the service and are never reset by a
    // reconnect, so one gap can be measured across the forced reconnects inside it; the reader
    // takes differences. They describe the socket to Deepgram only: on-device transcription has no
    // socket and no provider speech events.
    /// When the live socket last delivered a message of any kind, or was established if it has
    /// delivered none yet. A healthy socket that is being sent audio answers at least every
    /// 1.2 seconds (measured 2026-11-14, `scripts/stall-probe`), with empty results for non-speech.
    var lastSocketMessageAt: CFAbsoluteTime = 0
    /// A final drain is running: sending and keepalive have stopped and the socket is about to close.
    var isDraining: Bool { activeDrains > 0 }
    private var activeDrains = 0
    /// `SpeechStarted` events from Deepgram's own voice detection.
    private(set) var speechStartedEventCount = 0
    /// Results that carried no words.
    private(set) var emptyResultCount = 0
    /// Seconds of audio handed to the live socket.
    nonisolated(unsafe) private(set) var socketAudioSecondsSent: Double = 0
    nonisolated(unsafe) private var socketBytesPerSecond: Double = 32_000
    nonisolated(unsafe) private var audioSendErrors: Int = 0
    nonisolated(unsafe) private var consecutiveSendErrors: Int = 0
    private var transcriptMessageCount: Int = 0
    private var transcriptWordCount: Int = 0
    private var finalTranscriptCount: Int = 0
    private var emptyTranscriptCount: Int = 0
    private var lastTranscriptAt: CFAbsoluteTime = 0
    
    private func resetSessionCounters() {
        wsMessageCount = 0
        lastWsHeartbeat = CFAbsoluteTimeGetCurrent()
        audioPacketsSent = 0
        audioBytesSent = 0
        audioSendErrors = 0
        consecutiveSendErrors = 0
        transcriptMessageCount = 0
        transcriptWordCount = 0
        finalTranscriptCount = 0
        emptyTranscriptCount = 0
        lastTranscriptAt = 0
        transcriptEvidenceUptime = 0
        lastSpeechStartedAt = 0
    }
    
    var lastTranscriptTimestamp: CFAbsoluteTime {
        lastTranscriptAt
    }
    
    var packetsSentCount: Int {
        audioPacketsSent
    }
    
    /// - Parameters:
    ///   - multichannel: stereo mic+system capture (macOS dual-source).
    ///   - monoSource: source attributed to mono responses when `multichannel`
    ///     is false (mic-only vs system-only capture).
    ///   - preserveSpeakerIdentities: true on reconnect within one meeting so
    ///     app speaker IDs stay collision-free across sockets; false for a
    ///     fresh recording session.
    func connect(
        language: String = "en",
        personalDictionaryTerms: [String] = [],
        sessionKeyterms: [String] = [],
        multichannel: Bool = false,
        monoSource: TranscriptSource = .microphone,
        preserveSpeakerIdentities: Bool = false,
        onDeviceSpeakerTimeline: OnDeviceSpeakerTimeline? = nil
    ) {
        connectionLanguage = language
        guard !credential.isEmpty else {
            DebugLogger.shared.log(.deepgram, "No credential — cannot connect")
            error = DeepgramError.noApiKey
            return
        }
        
        if webSocketTask != nil {
            disconnect()
        }
        
        let keyterms = PersonalDictionaryPreferences.deepgramKeyterms(
            personalTerms: personalDictionaryTerms,
            sessionTerms: sessionKeyterms
        )
        let replaceItems = PersonalDictionaryPreferences.deepgramReplaceItems(
            corrections: PersonalDictionaryPreferences.currentCorrections()
        )
        let channelCount = multichannel ? 2 : 1
        // 16 kHz, 16-bit samples, one or two channels.
        socketBytesPerSecond = Double(16_000 * 2 * channelCount)
        DebugLogger.shared.log(
            .deepgram,
            "Connecting with language=\(language), keyterms=\(keyterms.count), replaces=\(replaceItems.count), channels=\(channelCount), multichannel=\(multichannel)"
        )
        connectionState = .connecting
        initialConnectionFailure = nil
        socketIsOpen = false
        speakerHistory = [:]
        confirmedSpeakerIDs = []
        pendingSpeakerEvidence = [:]
        lastCommittedSpeakerBySource = [:]
        isMultichannel = multichannel
        self.monoSource = monoSource
        speakerIdentityState.beginConnection(preservingIdentities: preserveSpeakerIdentities)
        speakerIdentityState.setStableProviderSources(onDeviceSpeakerTimeline?.sources ?? [])
        _onDeviceTimeline = onDeviceSpeakerTimeline
        _socketAudioStartPending = onDeviceSpeakerTimeline != nil
        if let onDeviceSpeakerTimeline {
            DebugLogger.shared.log(.deepgram, "On-device diarization active for \(onDeviceSpeakerTimeline.sources.map(\.rawValue).sorted()); diarize_model omitted")
        }
        resetSessionCounters()
        isConnected = false
        _sendConnected = false
        _sendTask = nil
        error = nil
        
        var components = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)!
        components.queryItems = Self.makeListenQueryItems(
            language: language,
            channelCount: channelCount,
            multichannel: multichannel,
            providerDiarization: onDeviceSpeakerTimeline == nil
        )
            + keyterms.map { URLQueryItem(name: "keyterm", value: $0) }
            + replaceItems
        
        guard let url = components.url else {
            error = DeepgramError.invalidUrl
            return
        }

        DebugLogger.shared.log(.deepgram, "Connecting to Deepgram WebSocket")

        var request = URLRequest(url: url)
        request.setValue(
            authorizationScheme.authorizationHeader(credential: credential),
            forHTTPHeaderField: "Authorization"
        )
        
        urlSession = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: OperationQueue.main)
        webSocketTask = urlSession?.webSocketTask(with: request)
        connectionGeneration &+= 1
        receivedTerminalMetadata = false
        lastFinalizationComplete = false
        transportEvidence.reset(generation: connectionGeneration)
        let generation = connectionGeneration
        initialConnectionTimeout?.cancel()
        initialConnectionTimeout = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(nanoseconds: UInt64(self.connectionTimeoutSeconds * 1_000_000_000)) } catch { return }
            guard generation == self.connectionGeneration, let task = self.webSocketTask else { return }
            self.failInitialConnection(task: task, failure: .timeout)
        }
        if let webSocketTask { socketStarter(webSocketTask) }
        DebugLogger.shared.log(.deepgram, "WebSocket resume requested")
        
        receiveMessages(generation: connectionGeneration)
    }
    
    /// Transcribe on this device: same per-session state as `connect`, but audio goes to
    /// `session` instead of a socket and its words come back through the same processing
    /// path. Nothing here needs a credential.
    func connectLocal(
        session: OnDeviceTranscriptionService.Session,
        language: String,
        multichannel: Bool = false,
        monoSource: TranscriptSource = .microphone,
        preserveSpeakerIdentities: Bool = false,
        onDeviceSpeakerTimeline: OnDeviceSpeakerTimeline? = nil
    ) {
        connectionLanguage = language
        if webSocketTask != nil || _localSession != nil {
            disconnect()
        }
        DebugLogger.shared.log(
            .deepgram,
            "Transcribing on device: language=\(language), sources=\(session.sources.map(\.rawValue).sorted()), multichannel=\(multichannel), speakerTimeline=\(onDeviceSpeakerTimeline != nil)"
        )
        connectionState = .connecting
        speakerHistory = [:]
        confirmedSpeakerIDs = []
        pendingSpeakerEvidence = [:]
        lastCommittedSpeakerBySource = [:]
        isMultichannel = multichannel
        self.monoSource = monoSource
        speakerIdentityState.beginConnection(preservingIdentities: preserveSpeakerIdentities)
        speakerIdentityState.setStableProviderSources(onDeviceSpeakerTimeline?.sources ?? [])
        _onDeviceTimeline = onDeviceSpeakerTimeline
        _socketAudioStartPending = onDeviceSpeakerTimeline != nil
        resetSessionCounters()
        error = nil
        connectionGeneration &+= 1
        receivedTerminalMetadata = false
        lastFinalizationComplete = false
        transportEvidence.reset(generation: connectionGeneration)
        let generation = connectionGeneration
        _localMultichannel = multichannel
        _localMonoSource = monoSource
        _localSession = session
        isTranscribingOnDevice = true
        session.activate { [weak self] event in
            Task { @MainActor in
                self?.handleLocalEvent(event, generation: generation)
            }
        }
        isConnected = true
        _sendConnected = true
        connectionState = .connected
    }

    /// The reconnect owner waits for this attempt's terminal state. A short polling
    /// window must not replace a handshake still inside its connection timeout.
    func waitForConnectionAttempt() async -> Bool {
        let generation = connectionGeneration
        let deadline = ContinuousClock.now.advanced(by: .seconds(connectionTimeoutSeconds + 0.25))
        while !Task.isCancelled, generation == connectionGeneration {
            if connectionState == .connected { return true }
            guard connectionState == .connecting, ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        return false
    }

    /// Stop sends and accept every source's tail within one bounded window. Never await
    /// a potentially stuck CloseStream send, or let an old drain tear down a new session.
    ///
    /// `leaveOpenIfCancelled` is for a drain that someone else may need to finish: a reconnect
    /// that is draining when Stop arrives. Stop cancels the reconnect; if that closed the socket
    /// here, Stop's own drain would find nothing and the tail would be lost. Left open, with
    /// sending already stopped, Stop's drain takes it over. The caller owns what happens next:
    /// when nobody takes the socket over it must call `disconnect()` itself.
    func gracefulDisconnect(leaveOpenIfCancelled: Bool = false) async {
        _sendConnected = false
        pcmSender.stopAccepting()
        stopKeepAlive()
        let generation = connectionGeneration
        let session = _localSession
        let socket = webSocketTask
        let operation = finalDrainOperation
        let localFinish = localFinishOperation
        let isLocal = session != nil || localFinish != nil
        guard isLocal || socket != nil || operation != nil else { return }
        // A socket that never opened or has closed cannot acknowledge CloseStream.
        // Transport openness is separate from health: a retired open socket still drains.
        if !isLocal, operation == nil, !socketIsOpen {
            lastFinalizationComplete = false
            disconnect()
            return
        }
        activeDrains += 1
        defer { activeDrains -= 1 }
        let finishDeadline = ContinuousClock.now.advanced(by: localFinishTimeout)
        let hardDeadline = isLocal ? finishDeadline.advanced(by: localFinalDeliveryDuration) : ContinuousClock.now.advanced(by: finalDrainDuration)
        var finishedAt: ContinuousClock.Instant?
        let flush = Task { @MainActor in
            if let localFinish { await localFinish() }
            else if let session { await session.finish() }
            else if let operation { await operation() }
            else if let socket {
                while !self.pcmSender.snapshot.isDrained, ContinuousClock.now < hardDeadline, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                guard generation == self.connectionGeneration, !Task.isCancelled,
                      self.pcmSender.snapshot.isDrained else { return }
                try? await socket.send(.string(#"{"type":"CloseStream"}"#))
            }
            finishedAt = .now
        }
        defer { flush.cancel() }
        // A first final can belong to just one channel. Keep receiving until the bound
        // instead of dropping the second source as soon as that first final arrives.
        while ContinuousClock.now < hardDeadline {
            if isLocal {
                if let finishedAt, ContinuousClock.now >= finishedAt.advanced(by: localFinalDeliveryDuration) { break }
                if finishedAt == nil, ContinuousClock.now >= finishDeadline { break }
            }
            if !isLocal, receivedTerminalMetadata, pcmSender.snapshot.isDrained { break }
            guard generation == connectionGeneration else { return }
            if Task.isCancelled { if leaveOpenIfCancelled { return }; break }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { if leaveOpenIfCancelled { return }; break }
        }
        guard generation == connectionGeneration else { return }
        // The bound can pass while the main actor is busy, and the caller can be cancelled (Stop
        // taking the socket over) before this resumes. Cancellation wins over the expired bound.
        if leaveOpenIfCancelled, Task.isCancelled { return }
        lastFinalizationComplete = isLocal ? finishedAt != nil : receivedTerminalMetadata && pcmSender.snapshot.isDrained
        if !lastFinalizationComplete { DebugLogger.shared.log(.deepgram, "Final transcription drain incomplete at deadline") }
        disconnect()
    }

    func disconnect() {
        skipCapturePause()
        let backlog = pcmSender.snapshot
        if backlog.queuedBytes > 0 || backlog.droppedBytes > 0 {
            DebugLogger.shared.log(.deepgram, "PCM backlog at close: queuedBytes=\(backlog.queuedBytes), activeBytes=\(backlog.activeBytes), droppedBytes=\(backlog.droppedBytes)")
        }
        pcmSender.cancel()
        initialConnectionTimeout?.cancel(); initialConnectionTimeout = nil
        connectionGeneration &+= 1
        let mbSent = Double(audioBytesSent) / (1024.0 * 1024.0)
        DebugLogger.shared.log(
            .deepgram,
            "Disconnecting: ws=\(wsMessageCount), audio=\(audioPacketsSent) packets / \(String(format: "%.2f", mbSent))MB, transcript(msg=\(transcriptMessageCount), words=\(transcriptWordCount), final=\(finalTranscriptCount), empty=\(emptyTranscriptCount)), sendErrors=\(audioSendErrors)"
        )
        stopKeepAlive()
        _sendConnected = false
        _sendTask = nil
        _socketAudioStartPending = false
        if let session = _localSession {
            _localSession = nil
            session.abandon()
        }
        isTranscribingOnDevice = false
        // Keep `_onDeviceTimeline` until the next connect: in-flight parses for this
        // socket still need it, and a reconnect within the meeting replaces it anyway.
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        socketIsOpen = false
        urlSession?.invalidateAndCancel()
        urlSession = nil
        isConnected = false
        isMultichannel = false
        consecutiveSendErrors = 0
        connectionState = .disconnected
    }

    /// Deepgram closes idle sockets after ~10–12s with no client messages.
    /// KeepAlive is free (no audio billed) and protects mic/system restart gaps.
    private func startKeepAlive() {
        stopKeepAlive()
        keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sendKeepAlive()
            }
        }
    }

    private func stopKeepAlive() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
    }

    private func sendKeepAlive() {
        guard isConnected, let task = webSocketTask else { return }
        task.send(.string(#"{"type":"KeepAlive"}"#)) { error in
            if let error {
                Task { @MainActor in
                    DebugLogger.shared.log(.deepgram, "KeepAlive send error: \(error.localizedDescription)")
                }
            }
        }
    }
    
    /// Fixed part of the `/v1/listen` query. `providerDiarization` adds Deepgram's streaming
    /// diarizer (`diarize_model=latest`, billed per channel-minute); sessions diarized on
    /// device leave it out and take speaker numbers from `OnDeviceSpeakerTimeline`.
    nonisolated static func makeListenQueryItems(
        language: String,
        channelCount: Int,
        multichannel: Bool,
        providerDiarization: Bool
    ) -> [URLQueryItem] {
        var queryItems = [
            URLQueryItem(name: "model", value: "nova-3"),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "filler_words", value: "true"),
        ]
        if providerDiarization {
            // Prefer diarize_model over deprecated diarize=true. Streaming latest = v1 today;
            // auto-upgrades when Deepgram ships a newer streaming diarizer.
            queryItems.append(URLQueryItem(name: "diarize_model", value: "latest"))
        }
        queryItems += [
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "utterance_end_ms", value: "1000"),
            URLQueryItem(name: "vad_events", value: "true"),
            URLQueryItem(name: "endpointing", value: "300"),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: String(channelCount)),
        ]
        if multichannel {
            queryItems.append(URLQueryItem(name: "multichannel", value: "true"))
        }
        return queryItems
    }

    struct ProviderSpeaker: Equatable, Sendable {
        var speaker: Int
        var confidence: Double?
        /// True when the on-device timeline had not diarized the word yet and lent a neighbour.
        var borrowed: Bool
    }

    /// Provider speaker number and confidence for one word. With an on-device timeline that
    /// covers the word's source the timeline decides; otherwise Deepgram's own fields stand.
    nonisolated static func providerSpeaker(
        wordStart: Double,
        wordEnd: Double,
        deepgramSpeaker: Int?,
        deepgramConfidence: Double?,
        source: TranscriptSource,
        timeline: OnDeviceSpeakerTimeline?
    ) -> ProviderSpeaker {
        if let timeline, timeline.covers(source),
           let hit = timeline.lookup(source: source, socketStart: wordStart, socketEnd: wordEnd) {
            return ProviderSpeaker(speaker: hit.providerSpeaker, confidence: hit.confidence, borrowed: hit.confidence == OnDeviceSpeakerTimeline.fallbackConfidence)
        }
        return ProviderSpeaker(speaker: deepgramSpeaker ?? 0, confidence: deepgramConfidence, borrowed: false)
    }

    /// Words the diarizer has not reached yet continue the speaker of the last diarized word in
    /// the same response, not whoever the timeline last heard. Within one utterance that is the
    /// better guess, and it stops the interim line flipping speaker between updates as the
    /// horizon advances. Words before the first diarized word keep their lookup result.
    nonisolated static func continueBorrowedSpeakers(_ providers: [ProviderSpeaker]) -> [ProviderSpeaker] {
        var out = providers
        var lastDiarized: Int? = nil
        for index in out.indices {
            if !out[index].borrowed {
                lastDiarized = out[index].speaker
            } else if let lastDiarized {
                out[index].speaker = lastDiarized
            }
        }
        return out
    }

    nonisolated func sendAudio(_ data: Data) {
        let now = ProcessInfo.processInfo.systemUptime
        sendCapturedAudio(CapturedPCMFrame(data: data, captureTime: now, meetingTime: now))
    }

    nonisolated func sendCapturedAudio(_ frame: CapturedPCMFrame) {
        audioRouteLock.lock(); defer { audioRouteLock.unlock() }
        if handoffBuffer != nil {
            let droppedBefore = handoffBuffer?.droppedBytes ?? 0
            handoffBuffer?.append(frame)
            if droppedBefore == 0, (handoffBuffer?.droppedBytes ?? 0) > 0 {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.handoffHasDroppedAudio { self.audioLossDetected = true }
                }
            }
            return
        }
        let generation = transportEvidence.attempt(connected: _sendConnected, local: _localSession != nil)
        guard _sendConnected, frame.meetingTime.isFinite, frame.captureTime.isFinite else { return }
        let rate = _localSession != nil ? (_localMultichannel ? 64000 : 32000) : Int(socketBytesPerSecond)
        let duration = Double(frame.data.count) / Double(rate)
        let gap = frame.meetingTime - (expectedAudioTime ?? frame.meetingTime)
        if gap > 0, gap + duration >= 5 {
            // A long interruption cannot be compressed into an existing provider clock.
            // Retire it through the same recovery owner, retaining only unsubmitted frames.
            var buffer = PCMTransitionBuffer(bytesPerSecond: rate)
            for pending in pcmSender.takeUnsubmitted() { buffer.append(pending) }
            buffer.append(frame)
            handoffBuffer = buffer
            _sendConnected = false
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation else { return }
                self.isConnected = false
                self.connectionState = .error
            }
            return
        }
        if gap > 1.0 / 16000 {
            let frames = Int((gap * 16000).rounded())
            let padding = CapturedPCMFrame(data: Data(count: frames * (rate / 16000)),
                captureTime: frame.captureTime - gap, meetingTime: expectedAudioTime ?? frame.meetingTime)
            submitCapturedFrame(padding)
            expectedAudioTime = padding.meetingTime + Double(padding.data.count) / Double(rate)
        }
        if gap < -1.0 / 16000 {
            let trim = min(frame.data.count, Int((-gap * 16000).rounded()) * (rate / 16000))
            guard trim < frame.data.count else { return }
            let retained = CapturedPCMFrame(data: Data(frame.data.dropFirst(trim)),
                captureTime: frame.captureTime + Double(trim) / Double(rate),
                meetingTime: frame.meetingTime + Double(trim) / Double(rate))
            submitCapturedFrame(retained)
            expectedAudioTime = (expectedAudioTime ?? retained.meetingTime) + Double(retained.data.count) / Double(rate)
            return
        }
        submitCapturedFrame(frame)
        expectedAudioTime = (expectedAudioTime ?? frame.meetingTime) + duration
    }

    nonisolated private func submitCapturedFrame(_ frame: CapturedPCMFrame) {
        if let session = _localSession {
            prepareAudioSubmission(frame.data)
            audioPacketsSent += 1
            audioBytesSent += frame.data.count
            session.ingest(frame.data, multichannel: _localMultichannel, monoSource: _localMonoSource)
        } else {
            pcmSender.enqueue(frame)
        }
    }

    nonisolated private func prepareAudioSubmission(_ data: Data) {
        audioWillSubmit?(data)
        if _socketAudioStartPending {
            _socketAudioStartPending = false
            _onDeviceTimeline?.markSocketStart()
        }
    }

    private func startPCMSender(for task: URLSessionWebSocketTask) {
        let generation = connectionGeneration
        pcmSender.begin(limit: Int(socketBytesPerSecond * 5), send: { [weak self] data, completion in
            guard let self else { completion(); return }
            self.submitCloudPCM(data, task: task, evidenceGeneration: generation, completion: completion)
        }, overflow: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation else { return }
                self.audioSendErrors += 1
                self.audioLossDetected = true
                self.error = NSError(domain: "miniti.transcription", code: 1,
                                     userInfo: [NSLocalizedDescriptionKey: "Transcription fell behind. Some audio could not be sent."])
                self.isConnected = false
                self._sendConnected = false
                self.connectionState = .error
            }
        })
    }

    nonisolated private func submitCloudPCM(_ data: Data, task: URLSessionWebSocketTask,
                                            evidenceGeneration: UInt64, completion: @escaping @Sendable () -> Void) {
        prepareAudioSubmission(data)
        audioPacketsSent += 1
        audioBytesSent += data.count
        socketAudioSecondsSent += Double(data.count) / socketBytesPerSecond
        socketSend(task, data) { [weak self] error in
            defer { completion() }
            if let error {
                Task { @MainActor in
                    guard let self, self.isConnected, self.webSocketTask === task,
                          self.connectionGeneration == evidenceGeneration else { return }
                    self.audioSendErrors += 1
                    self.consecutiveSendErrors += 1
                    DebugLogger.shared.log(.deepgram, "WS send error: \(error.localizedDescription)")
                    self.error = error
                    if self.consecutiveSendErrors >= 5 {
                        self.isConnected = false
                        self._sendConnected = false
                        self.connectionState = .error
                        DebugLogger.shared.log(.deepgram, "WS marked unhealthy after consecutive send failures")
                    }
                }
            } else {
                self?.transportEvidence.completed(generation: evidenceGeneration)
            }
        }
    }
    
    struct ProcessedTranscript: Sendable {
        let update: TranscriptUpdate
        let segments: [SpeakerSegment]
        let segmentationState: SegmentationState
        let identityState: SpeakerIdentityState
        let deepgramIsFinal: Bool
        let speechFinal: Bool
        let hasTranscriptText: Bool
        let originalWordCount: Int
        let originalSpeakerIDs: [Int]
        let mappedSpeakerIDs: [Int]
        let wasMultichannel: Bool
        /// Content-free summary of the on-device diarizer's view of this response, or nil.
        var onDeviceSummary: String? = nil
    }

    enum BackgroundParseResult: Sendable {
        case transcript(ProcessedTranscript)
        case speechStarted
        case terminalMetadata
        case ignored
        case warning(String)
    }

    /// Deepgram's VAD event. Cheap substring check so the full decode is skipped.
    nonisolated static func isSpeechStartedMessage(_ json: String) -> Bool {
        json.contains("\"type\":\"SpeechStarted\"") || json.contains("\"type\": \"SpeechStarted\"")
    }

    private func receiveMessages(generation: UInt64) {
        guard generation == connectionGeneration, let task = webSocketTask else { return }
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self,
                      generation == self.connectionGeneration,
                      self.webSocketTask === task else { return }
                switch result {
                case .success(let message):
                    self.consecutiveSendErrors = 0
                    self.wsMessageCount += 1
                    self.lastSocketMessageAt = CFAbsoluteTimeGetCurrent()
                    self.logHeartbeatIfNeeded()

                    if let json = Self.jsonString(from: message) {
                        let state = SegmentationState(
                            confirmedSpeakerIDs: self.confirmedSpeakerIDs,
                            pendingSpeakerEvidence: self.pendingSpeakerEvidence,
                            lastCommittedSpeakerBySource: self.lastCommittedSpeakerBySource,
                            micSpeakerPromotionPolicy: self.micSpeakerPromotionPolicy,
                            onDeviceSources: self._onDeviceTimeline?.sources ?? []
                        )
                        let multichannel = self.isMultichannel
                        let mono = self.monoSource
                        let identity = self.speakerIdentityState
                        let timeline = self._onDeviceTimeline
                        let requireLabels = self.requiresProviderSpeakerLabels
                        let language = self.connectionLanguage
                        let parsed = await Task.detached(priority: .userInitiated) {
                            Self.processTranscriptJSON(
                                json,
                                isMultichannel: multichannel,
                                monoSource: mono,
                                segmentationState: state,
                                identityState: identity,
                                speakerTimeline: timeline,
                                requiresProviderSpeakerLabels: requireLabels,
                                connectionLanguage: language
                            )
                        }.value
                        guard generation == self.connectionGeneration,
                              self.webSocketTask === task else { return }
                        self.applyBackgroundParseResult(parsed)
                    }
                    self.receiveMessages(generation: generation)

                case .failure(let error):
                    if self.connectionState == .connecting {
                        self.failInitialConnection(task: task, failure: .classify(status: (task.response as? HTTPURLResponse)?.statusCode, error: error))
                        return
                    }
                    guard self.isConnected else { return }
                    DebugLogger.shared.log(.deepgram, "WS receive error: \(error.localizedDescription)")
                    self.stopKeepAlive()
                    self.error = error
                    self.isConnected = false
                    self._sendConnected = false
                    self.connectionState = .error
                }
            }
        }
    }

    private func failInitialConnection(task: URLSessionWebSocketTask, failure: DeepgramInitialFailure) {
        guard webSocketTask === task, connectionState == .connecting else { return }
        initialConnectionTimeout?.cancel(); initialConnectionTimeout = nil
        DiagnosticTimeline.shared.record(.connectionFailed, fields: ["reason": failure.rawValue])
        initialConnectionFailure = failure
        error = failure
        isConnected = false; _sendConnected = false; _sendTask = nil
        connectionState = .error
        task.cancel(with: .goingAway, reason: nil)
    }

    func handleInitialCompletion(task: URLSessionWebSocketTask, status: Int?, error: Error?) {
        failInitialConnection(task: task, failure: .classify(status: status, error: error))
    }

    nonisolated private static func jsonString(from message: URLSessionWebSocketTask.Message) -> String? {
        switch message {
        case .string(let text): return text
        case .data(let data): return String(data: data, encoding: .utf8)
        @unknown default: return nil
        }
    }

    /// Determine the capture source of one streaming response.
    nonisolated static func responseSource(
        isMultichannel: Bool,
        streamChannel: Int?,
        monoSource: TranscriptSource
    ) -> TranscriptSource {
        guard isMultichannel else { return monoSource }
        switch streamChannel {
        case micChannelIndex: return .microphone
        case systemChannelIndex: return .system
        default: return .unknown
        }
    }

    nonisolated private static func processTranscriptJSON(
        _ json: String,
        isMultichannel: Bool,
        monoSource: TranscriptSource,
        segmentationState: SegmentationState,
        identityState: SpeakerIdentityState,
        speakerTimeline: OnDeviceSpeakerTimeline? = nil,
        requiresProviderSpeakerLabels: Bool = false,
        connectionLanguage: String = "en"
    ) -> BackgroundParseResult {
        guard let data = json.data(using: .utf8) else { return .ignored }
        if isSpeechStartedMessage(json) { return .speechStarted }
        if let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           envelope["type"] as? String == "Metadata" { return .terminalMetadata }
        let response: DeepgramResponse
        do {
            response = try JSONDecoder().decode(DeepgramResponse.self, from: data)
        } catch {
            let ignoredTypes = ["Metadata", "UtteranceEnd", "SpeechStarted", "Filler"]
            if ignoredTypes.contains(where: { json.contains("\"\($0)\"") }) {
                return .ignored
            }
            return .warning(error.localizedDescription)
        }
        return processTranscriptResponse(
            response,
            isMultichannel: isMultichannel,
            monoSource: monoSource,
            segmentationState: segmentationState,
            identityState: identityState,
            speakerTimeline: speakerTimeline,
            requiresProviderSpeakerLabels: requiresProviderSpeakerLabels,
            connectionLanguage: connectionLanguage
        )
    }

    /// Test seam for the JSON entry point (speech-started short circuit, decode failures).
    nonisolated static func processTranscriptJSONForTesting(
        _ json: String,
        segmentationState: SegmentationState,
        connectionLanguage: String = "en"
    ) -> BackgroundParseResult {
        processTranscriptJSON(
            json,
            isMultichannel: false,
            monoSource: .microphone,
            segmentationState: segmentationState,
            identityState: SpeakerIdentityState(),
            speakerTimeline: nil,
            connectionLanguage: connectionLanguage
        )
    }

    /// The shared body behind Deepgram JSON and on-device responses: speaker mapping (from
    /// the on-device timeline when it covers the source), app speaker IDs, and segmentation.
    nonisolated static func processTranscriptResponse(
        _ response: DeepgramResponse,
        isMultichannel: Bool,
        monoSource: TranscriptSource,
        segmentationState: SegmentationState,
        identityState: SpeakerIdentityState,
        speakerTimeline: OnDeviceSpeakerTimeline? = nil,
        requiresProviderSpeakerLabels: Bool = false,
        connectionLanguage: String = "en"
    ) -> BackgroundParseResult {
        guard let alternative = response.channel?.alternatives.first else { return .ignored }
        let deepgramIsFinal = response.isFinal ?? false
        let speechFinal = response.speechFinal ?? false
        let isFinal = deepgramIsFinal || speechFinal
        let hasTranscriptText = !alternative.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let streamChannel = response.channelIndex?.first
        let source = responseSource(
            isMultichannel: isMultichannel,
            streamChannel: streamChannel,
            monoSource: monoSource
        )

        // Preserve Deepgram's per-channel diarization: map channel-local
        // provider speaker numbers to collision-free app speaker IDs. The
        // mic channel is no longer flattened to a single reserved ID.
        var nextIdentityState = identityState
        var onDeviceSlotCounts: [Int: Int] = [:]
        var onDeviceBorrowed = 0
        let onDeviceCovers = speakerTimeline?.covers(source) ?? false
        let separationUnavailable = (onDeviceCovers && speakerTimeline?.isReliable == false)
            || (requiresProviderSpeakerLabels && alternative.words.contains { $0.speaker == nil })
        var providers = alternative.words.map { word in
            providerSpeaker(
                wordStart: word.start,
                wordEnd: word.end,
                deepgramSpeaker: word.speaker,
                deepgramConfidence: word.speakerConfidence,
                source: source,
                timeline: speakerTimeline
            )
        }
        if onDeviceCovers { providers = continueBorrowedSpeakers(providers) }
        let words = zip(alternative.words, providers).map { word, provider in
            if onDeviceCovers {
                onDeviceSlotCounts[provider.speaker, default: 0] += 1
                if provider.borrowed { onDeviceBorrowed += 1 }
            }
            let appSpeaker = nextIdentityState.appSpeakerID(source: source, providerID: separationUnavailable ? -1 : provider.speaker)
            return TranscriptUpdate.Word(
                text: word.punctuatedWord ?? word.word,
                start: word.start,
                end: word.end,
                confidence: word.confidence,
                speaker: appSpeaker,
                speakerConfidence: separationUnavailable ? 0 : provider.confidence,
                language: word.language
            )
        }

        var nextState = segmentationState
        let segments: [SpeakerSegment]
        let language = SegmentLanguage.resolve(connectionLanguage: connectionLanguage, wordLanguages: words.map(\.language))
        if separationUnavailable, let first = words.first, let last = words.last {
            // The usual promotion gate must not keep assigning new words to the
            // last known person once separation is unavailable.
            segments = [SpeakerSegment(id: UUID(), speaker: first.speaker,
                text: words.map(\.text).joined(separator: " "), startTime: first.start, endTime: last.end,
                isFinal: isFinal, confidence: alternative.confidence, channelIndex: streamChannel, source: source,
                languageCodeRaw: language.code, languageEvidenceRaw: language.evidence)]
            if isFinal { nextState.lastCommittedSpeakerBySource[source] = first.speaker }
        } else {
            segments = segmentBySpeaker(
            words: words,
            isFinal: isFinal,
            confidence: alternative.confidence,
            channelIndex: streamChannel,
            source: source,
            state: &nextState,
            connectionLanguage: connectionLanguage
        )
        }
        if isFinal {
            for segment in segments {
                nextState.confirmedSpeakerIDs.insert(segment.speaker)
                nextState.pendingSpeakerEvidence.removeValue(forKey: segment.speaker)
            }
        }

        var speakerCounts: [Int: Int] = [:]
        for word in words { speakerCounts[word.speaker, default: 0] += 1 }
        let dominantSpeaker = speakerCounts.max(by: { $0.value < $1.value })?.key ?? 0
        let update = TranscriptUpdate(
            text: alternative.transcript,
            speaker: dominantSpeaker,
            isFinal: isFinal,
            confidence: alternative.confidence,
            words: words,
            channelIndex: streamChannel,
            source: source,
            languageCodeRaw: language.code,
            languageEvidenceRaw: language.evidence,
            speakerSeparationUnavailable: separationUnavailable,
            speakerTimelineID: speakerTimeline?.id
        )
        let resultID = UUID()
        let taggedSegments = segments.map { segment in
            var segment = segment; segment.finalResultID = resultID; return segment
        }
        return .transcript(ProcessedTranscript(
            update: update,
            segments: taggedSegments,
            segmentationState: nextState,
            identityState: nextIdentityState,
            deepgramIsFinal: deepgramIsFinal,
            speechFinal: speechFinal,
            hasTranscriptText: hasTranscriptText,
            originalWordCount: alternative.words.count,
            originalSpeakerIDs: Array(Set(alternative.words.compactMap(\.speaker))).sorted(),
            mappedSpeakerIDs: Array(Set(words.map(\.speaker))).sorted(),
            wasMultichannel: isMultichannel,
            onDeviceSummary: onDeviceSlotCounts.isEmpty ? nil : "slots=\(onDeviceSlotCounts.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }) borrowed=\(onDeviceBorrowed)/\(words.count) horizon=\(String(format: "%.1f", speakerTimeline?.processedSeconds(source: source) ?? 0))s fed=\(String(format: "%.1f", speakerTimeline?.fedSeconds(source: source) ?? 0))s lastWord=\(String(format: "%.1f", alternative.words.last?.end ?? 0))s mature=\(speakerTimeline?.matureSlots(source: source) ?? [])"
        ))
    }

    /// One utterance (interim or final) from the on-device recogniser, shaped like a Deepgram
    /// response and run through the same off-main processing as a socket message.
    private func handleLocalEvent(_ event: OnDeviceTranscriptionService.Session.Event, generation: UInt64) {
        guard generation == connectionGeneration else { return }
        wsMessageCount += 1
        logHeartbeatIfNeeded()
        if !event.words.isEmpty { lastSpeechStartedAt = CFAbsoluteTimeGetCurrent() }
        let response = Self.makeLocalResponse(event, isMultichannel: isMultichannel)
        let state = SegmentationState(
            confirmedSpeakerIDs: confirmedSpeakerIDs,
            pendingSpeakerEvidence: pendingSpeakerEvidence,
            lastCommittedSpeakerBySource: lastCommittedSpeakerBySource,
            micSpeakerPromotionPolicy: micSpeakerPromotionPolicy,
            onDeviceSources: _onDeviceTimeline?.sources ?? []
        )
        let multichannel = isMultichannel
        let mono = monoSource
        let identity = speakerIdentityState
        let timeline = _onDeviceTimeline
        let language = connectionLanguage
        Task { @MainActor [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) {
                Self.processTranscriptResponse(
                    response,
                    isMultichannel: multichannel,
                    monoSource: mono,
                    segmentationState: state,
                    identityState: identity,
                    speakerTimeline: timeline,
                    connectionLanguage: language
                )
            }.value
            guard let self, generation == self.connectionGeneration else { return }
            self.applyBackgroundParseResult(parsed)
        }
    }

    /// Deepgram-shaped response for a local utterance: no provider speaker (the on-device
    /// timeline supplies one when it covers the source, otherwise speaker 0 per source) and
    /// `channel_index` by source in dual capture.
    nonisolated static func makeLocalResponse(
        _ event: OnDeviceTranscriptionService.Session.Event,
        isMultichannel: Bool
    ) -> DeepgramResponse {
        let words = event.words.map { word in
            DeepgramResponse.Word(
                word: LocalUtteranceAssembler.plainWord(word.text),
                punctuatedWord: word.text,
                start: word.start,
                end: word.end,
                confidence: 1.0,
                speaker: nil,
                speakerConfidence: nil
            )
        }
        let transcript = event.words.map(\.text).joined(separator: " ")
        let channelIndex: [Int]? = isMultichannel
            ? [event.source == .system ? systemChannelIndex : micChannelIndex, 2]
            : nil
        let start = words.first?.start ?? 0
        let end = words.last?.end ?? start
        return DeepgramResponse(
            type: "Results",
            channel: DeepgramResponse.Channel(alternatives: [
                DeepgramResponse.Alternative(transcript: transcript, confidence: 1.0, words: words)
            ]),
            channelIndex: channelIndex,
            isFinal: event.isFinal,
            speechFinal: event.isFinal,
            start: start,
            duration: max(0, end - start),
            fromFinalize: false
        )
    }

    #if MINITI_TEST_HOST
    func receiveSocketJSONForTesting(_ json: String) {
        applyBackgroundParseResult(Self.processTranscriptJSON(json, isMultichannel: isMultichannel,
            monoSource: monoSource, segmentationState: .init(), identityState: speakerIdentityState, connectionLanguage: connectionLanguage))
    }
    #endif

    private func applyBackgroundParseResult(_ result: BackgroundParseResult) {
        switch result {
        case .ignored:
            return
        case .terminalMetadata:
            receivedTerminalMetadata = true
        case .speechStarted:
            lastSpeechStartedAt = CFAbsoluteTimeGetCurrent()
            speechStartedEventCount += 1
        case .warning(let message):
            DebugLogger.shared.log(.deepgram, "Parse warning: \(message)")
        case .transcript(let parsed):
            if usesProviderDiarization, parsed.update.isFinal, !parsed.originalSpeakerIDs.isEmpty {
                lastProviderSpeakerEvidenceGeneration = connectionGeneration
                onProviderSpeakerEvidence?(connectionGeneration)
            }
            transcriptMessageCount += 1
            if parsed.originalWordCount == 0 && !parsed.hasTranscriptText {
                emptyTranscriptCount += 1
                emptyResultCount += 1
            } else {
                transcriptWordCount += parsed.originalWordCount
                lastTranscriptAt = CFAbsoluteTimeGetCurrent()
                transcriptEvidenceUptime = ProcessInfo.processInfo.systemUptime
                if parsed.update.isFinal { finalTranscriptCount += 1 }
            }
            if parsed.speechFinal && !parsed.deepgramIsFinal && parsed.hasTranscriptText {
                DebugLogger.shared.log(.deepgram, "Promoting speech_final transcript to final: words=\(parsed.originalWordCount)")
            }
            if parsed.update.isFinal && parsed.originalWordCount > 0 {
                DebugLogger.shared.log(
                    .deepgram,
                    "Final transcript received: words=\(parsed.originalWordCount), providerSpeakers=\(parsed.originalSpeakerIDs), appSpeakers=\(parsed.mappedSpeakerIDs)"
                )
                if parsed.wasMultichannel {
                    DebugLogger.shared.log(
                        .deepgram,
                        "Speaker mapping: channel=\(parsed.update.channelIndex.map(String.init) ?? "n/a"), source=\(parsed.update.source.rawValue), total=\(parsed.originalWordCount)"
                    )
                }
                if let summary = parsed.onDeviceSummary {
                    DebugLogger.shared.log(.deepgram, "On-device speakers (\(parsed.update.source.rawValue)): \(summary) → app=\(parsed.mappedSpeakerIDs)")
                }
                for word in parsed.update.words {
                    var info = speakerHistory[word.speaker] ?? SpeakerInfo()
                    info.wordCount += 1
                    info.totalDuration += word.end - word.start
                    speakerHistory[word.speaker] = info
                }
            }
            // Promotion evidence persists from finals only. Cumulative interims
            // replay the same words on every message, so accruing from them would
            // let a 4-word run clear the 12-word strict bar after four interims
            // without anyone saying anything new. Interims still segment against
            // a copy of the current state so their display stays consistent.
            if parsed.update.isFinal {
                confirmedSpeakerIDs = parsed.segmentationState.confirmedSpeakerIDs
                pendingSpeakerEvidence = parsed.segmentationState.pendingSpeakerEvidence
                lastCommittedSpeakerBySource = parsed.segmentationState.lastCommittedSpeakerBySource
            }
            speakerIdentityState = parsed.identityState
            speakerSegments = parsed.segments
            transcriptUpdate = parsed.update
        }
    }

    private func logHeartbeatIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastWsHeartbeat > 15.0 else { return }
        lastWsHeartbeat = now
        let kbSent = Double(audioBytesSent) / 1024.0
        let sinceTranscript = lastTranscriptAt > 0
            ? String(format: "%.1fs", now - lastTranscriptAt)
            : "never"
        DebugLogger.shared.log(
            .deepgram,
            "WS heartbeat: msg=\(wsMessageCount), speakers=\(speakerHistory.count), audio=\(audioPacketsSent) packets/\(String(format: "%.0f", kbSent))KB, transcript(msg=\(transcriptMessageCount), words=\(transcriptWordCount), final=\(finalTranscriptCount), empty=\(emptyTranscriptCount), last=\(sinceTranscript))"
        )
        if wsMessageCount > 20 && transcriptWordCount == 0 {
            DebugLogger.shared.log(.deepgram, "WS warning: receiving messages but no transcript words yet")
        }
    }
    
    /// Keys are app speaker IDs, which are already source-scoped by the
    /// identity mapping (mic ≥ 1000, system < 1000), so a speaker confirmed
    /// on the system channel can never make a mic-channel provider ID look
    /// confirmed, and vice versa.
    struct SegmentationState: Sendable {
        var confirmedSpeakerIDs: Set<Int> = []
        var pendingSpeakerEvidence: [Int: PendingSpeakerEvidence] = [:]
        var lastCommittedSpeakerBySource: [TranscriptSource: Int] = [:]
        var micSpeakerPromotionPolicy: MicSpeakerPromotionPolicy = .standard
        /// Sources whose speaker numbers come from the on-device diarizer. Its slots are
        /// stable and voice-based, so an additional mic speaker there never needs the strict
        /// clone guard that exists for Deepgram's per-socket diarizer churn.
        var onDeviceSources: Set<TranscriptSource> = []
    }

    nonisolated static func segmentBySpeaker(
        words: [TranscriptUpdate.Word],
        isFinal: Bool,
        confidence: Double,
        channelIndex: Int? = nil,
        source: TranscriptSource = .unknown,
        state: inout SegmentationState,
        connectionLanguage: String = "en"
    ) -> [SpeakerSegment] {
        guard !words.isEmpty else { return [] }
        
        let minWordsForSpeakerChange = 4
        let minDurationForSpeakerChange = 0.85
        let minAverageSpeakerConfidenceForSwitch = 0.58
        
        // B1: do not accept an unconfirmed first-word speaker on a source that
        // already has a committed speaker. Treat it as a candidate switch away
        // from the last committed ID and require the same evidence mid-response
        // switches need. The very first response on a source stays ungated.
        let firstSpeaker = words[0].speaker
        let otherMicAtStart = state.confirmedSpeakerIDs.contains {
            DeepgramService.isMicAppSpeakerID($0) && $0 != DeepgramService.micSpeakerID
        }
        let firstIsMicPrimaryPrivileged =
            firstSpeaker == DeepgramService.micSpeakerID && !otherMicAtStart
        let firstIsKnown =
            state.confirmedSpeakerIDs.contains(firstSpeaker) || firstIsMicPrimaryPrivileged
        let currentSpeakerSeed: Int
        if let lastCommitted = state.lastCommittedSpeakerBySource[source],
           firstSpeaker != lastCommitted,
           !firstIsKnown {
            currentSpeakerSeed = lastCommitted
        } else {
            currentSpeakerSeed = firstSpeaker
        }

        var segments: [SpeakerSegment] = []
        var currentSpeaker = currentSpeakerSeed
        var currentWords: [TranscriptUpdate.Word] = []
        var startTime = words[0].start
        
        var i = 0
        while i < words.count {
            let word = words[i]
            
            if word.speaker != currentSpeaker {
                var lookAhead = i
                let newSpeaker = word.speaker
                
                while lookAhead < words.count && words[lookAhead].speaker == newSpeaker {
                    lookAhead += 1
                }
                
                let candidateWords = words[i..<lookAhead]
                let candidateWordCount = candidateWords.count
                let candidateDuration: Double
                if let first = candidateWords.first, let last = candidateWords.last {
                    candidateDuration = max(0, last.end - first.start)
                } else {
                    candidateDuration = 0
                }
                let candidateAverageSpeakerConfidence: Double? = {
                    let confidences = candidateWords.compactMap(\.speakerConfidence)
                    guard !confidences.isEmpty else { return nil }
                    return confidences.reduce(0, +) / Double(confidences.count)
                }()
                
                let passesGeneralSwitchChecks =
                    candidateWordCount >= minWordsForSpeakerChange &&
                    candidateDuration >= minDurationForSpeakerChange
                // The primary mic identity (1000) keeps the historical
                // confidence/promotion exemption ONLY while it is the sole mic
                // speaker — that preserves the shipped single-user contract.
                // Once a second mic speaker is confirmed, switches back to 1000
                // must pass the same confidence gate as everyone else; otherwise
                // borderline diarizer words preferentially flip to the primary
                // speaker and shred turn boundaries in shared-mic meetings.
                // Additional mic speakers (1001+) always earn promotion like
                // system speakers so diarizer churn cannot invent room speakers.
                let otherMicSpeakerConfirmed = state.confirmedSpeakerIDs.contains {
                    DeepgramService.isMicAppSpeakerID($0) && $0 != DeepgramService.micSpeakerID
                }
                let micPrimaryPrivileged = newSpeaker == DeepgramService.micSpeakerID && !otherMicSpeakerConfirmed
                let passesSwitchConfidenceCheck = micPrimaryPrivileged ||
                    ((candidateAverageSpeakerConfidence ?? 1.0) >= minAverageSpeakerConfidenceForSwitch)
                let isKnownSpeaker = state.confirmedSpeakerIDs.contains(newSpeaker) || micPrimaryPrivileged
                
                var allowSwitch = passesGeneralSwitchChecks && passesSwitchConfidenceCheck
                if allowSwitch && !isKnownSpeaker {
                    var evidence = state.pendingSpeakerEvidence[newSpeaker] ?? PendingSpeakerEvidence()
                    evidence.add(words: candidateWords)
                    state.pendingSpeakerEvidence[newSpeaker] = evidence

                    // B2: remote-likely meetings raise the bar only for additional
                    // mic speakers (1001+). System speakers and the primary mic
                    // keep standard thresholds.
                    let isAdditionalMicSpeaker =
                        DeepgramService.isMicAppSpeakerID(newSpeaker)
                        && newSpeaker != DeepgramService.micSpeakerID
                    let promotionPolicy = isAdditionalMicSpeaker && !state.onDeviceSources.contains(source)
                        ? state.micSpeakerPromotionPolicy
                        : .standard
                    let minWords = promotionPolicy.minWordsForNewMicSpeaker
                    let minDuration = promotionPolicy.minDurationForNewMicSpeaker
                    let minConfidence = promotionPolicy.minAverageSpeakerConfidenceForNewMicSpeaker
                    
                    let promotedByWords = evidence.wordCount >= minWords
                    let promotedByDuration = evidence.duration >= minDuration
                    let promotedByConfidence = (evidence.averageSpeakerConfidence ?? 1.0) >= minConfidence
                    let isPromoted = promotedByWords && promotedByDuration && promotedByConfidence
                    if isPromoted {
                        state.confirmedSpeakerIDs.insert(newSpeaker)
                        state.pendingSpeakerEvidence.removeValue(forKey: newSpeaker)
                    } else {
                        allowSwitch = false
                    }
                }
                
                if allowSwitch {
                    if !currentWords.isEmpty {
                        let text = currentWords.map { $0.text }.joined(separator: " ")
                        let segment = SpeakerSegment(
                            id: UUID(),
                            speaker: currentSpeaker,
                            text: text,
                            startTime: startTime,
                            endTime: currentWords.last?.end ?? startTime,
                            isFinal: isFinal,
                            confidence: confidence,
                            channelIndex: channelIndex,
                            source: source,
                            languageCodeRaw: SegmentLanguage.resolve(connectionLanguage: connectionLanguage, wordLanguages: currentWords.map(\.language)).code,
                            languageEvidenceRaw: SegmentLanguage.resolve(connectionLanguage: connectionLanguage, wordLanguages: currentWords.map(\.language)).evidence
                        )
                        segments.append(segment)
                    }
                    
                    currentSpeaker = newSpeaker
                    currentWords = Array(candidateWords)
                    startTime = candidateWords.first?.start ?? word.start
                } else {
                    currentWords.append(contentsOf: candidateWords)
                }
                
                i = lookAhead
                continue
            } else {
                currentWords.append(word)
            }
            i += 1
        }
        
        if !currentWords.isEmpty {
            let text = currentWords.map { $0.text }.joined(separator: " ")
            let segment = SpeakerSegment(
                id: UUID(),
                speaker: currentSpeaker,
                text: text,
                startTime: startTime,
                endTime: currentWords.last?.end ?? startTime,
                isFinal: isFinal,
                confidence: confidence,
                channelIndex: channelIndex,
                source: source,
                languageCodeRaw: SegmentLanguage.resolve(connectionLanguage: connectionLanguage, wordLanguages: currentWords.map(\.language)).code,
                languageEvidenceRaw: SegmentLanguage.resolve(connectionLanguage: connectionLanguage, wordLanguages: currentWords.map(\.language)).evidence
            )
            segments.append(segment)
        }

        if let lastSpeaker = segments.last?.speaker {
            state.lastCommittedSpeakerBySource[source] = lastSpeaker
        }

        return segments
    }

    /// Find the speaker who spoke the most words in this segment
    func findDominantSpeaker(words: [TranscriptUpdate.Word]) -> Int {
        var speakerWordCount: [Int: Int] = [:]
        for word in words {
            speakerWordCount[word.speaker, default: 0] += 1
        }
        return speakerWordCount.max(by: { $0.value < $1.value })?.key ?? 0
    }
    
    /// Get the number of unique speakers detected so far
    var detectedSpeakerCount: Int {
        speakerHistory.count
    }
}

extension DeepgramService {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, let socket = task as? URLSessionWebSocketTask else { return }
            self.handleInitialCompletion(task: socket, status: (task.response as? HTTPURLResponse)?.statusCode, error: error)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        Task { @MainActor [weak self] in
            guard let self, webSocketTask == self.webSocketTask, self.connectionState == .connecting else { return }
            self.initialConnectionTimeout?.cancel(); self.initialConnectionTimeout = nil
            self.isConnected = true
            self.socketIsOpen = true
            self.startPCMSender(for: webSocketTask)
            self._sendConnected = true
            self._sendTask = webSocketTask
            self.connectionState = .connected
            // Silence is timed from here, so a socket that connects and never answers is caught too.
            self.lastSocketMessageAt = CFAbsoluteTimeGetCurrent()
            self.error = nil
            self.startKeepAlive()
            DiagnosticTimeline.shared.record(.transcriptionConnected)
            DebugLogger.shared.log(.deepgram, "WebSocket connected")
        }
    }
    
    nonisolated func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        Task { @MainActor [weak self] in
            guard let self, webSocketTask == self.webSocketTask else { return }
            if self.connectionState == .connecting {
                self.failInitialConnection(task: webSocketTask, failure: .classify(status: (webSocketTask.response as? HTTPURLResponse)?.statusCode, error: nil))
                return
            }
            self.stopKeepAlive()
            self.socketIsOpen = false
            self.isConnected = false
            self._sendConnected = false
            if self.connectionState != .error {
                self.connectionState = .disconnected
            }
            let reasonText: String
            if let reason, let decoded = String(data: reason, encoding: .utf8), !decoded.isEmpty {
                reasonText = decoded
            } else {
                reasonText = "none"
            }
            DebugLogger.shared.log(.deepgram, "WebSocket closed: code=\(closeCode.rawValue), reason=\(reasonText)")
        }
    }
}

// MARK: - Deepgram Response Models

struct DeepgramResponse: Codable, Sendable {
    let type: String?
    let channel: Channel?
    /// Streaming multichannel: `[channelIndex, channelCount]` e.g. `[0, 2]` or `[1, 2]`.
    let channelIndex: [Int]?
    let isFinal: Bool?
    let speechFinal: Bool?
    let start: Double?
    let duration: Double?
    let fromFinalize: Bool?
    
    enum CodingKeys: String, CodingKey {
        case type
        case channel
        case channelIndex = "channel_index"
        case isFinal = "is_final"
        case speechFinal = "speech_final"
        case start
        case duration
        case fromFinalize = "from_finalize"
    }

    init(
        type: String?,
        channel: Channel?,
        channelIndex: [Int]?,
        isFinal: Bool?,
        speechFinal: Bool?,
        start: Double?,
        duration: Double?,
        fromFinalize: Bool?
    ) {
        self.type = type
        self.channel = channel
        self.channelIndex = channelIndex
        self.isFinal = isFinal
        self.speechFinal = speechFinal
        self.start = start
        self.duration = duration
        self.fromFinalize = fromFinalize
    }
    
    struct Channel: Codable, Sendable {
        let alternatives: [Alternative]

        init(alternatives: [Alternative]) {
            self.alternatives = alternatives
        }
    }
    
    struct Alternative: Codable, Sendable {
        let transcript: String
        let confidence: Double
        let words: [Word]

        init(transcript: String, confidence: Double, words: [Word]) {
            self.transcript = transcript
            self.confidence = confidence
            self.words = words
        }
        
        // Make words optional with default empty array
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            transcript = try container.decodeIfPresent(String.self, forKey: .transcript) ?? ""
            confidence = try container.decodeIfPresent(Double.self, forKey: .confidence) ?? 0.0
            words = try container.decodeIfPresent([Word].self, forKey: .words) ?? []
        }
        
        enum CodingKeys: String, CodingKey {
            case transcript
            case confidence
            case words
        }
    }
    
    struct Word: Codable, Sendable {
        let word: String
        let punctuatedWord: String?
        let start: Double
        let end: Double
        let confidence: Double
        let speaker: Int?
        let speakerConfidence: Double?
        let language: String?
        
        enum CodingKeys: String, CodingKey {
            case word
            case language
            case punctuatedWord = "punctuated_word"
            case start
            case end
            case confidence
            case speaker
            case speakerConfidence = "speaker_confidence"
        }

        init(
            word: String,
            punctuatedWord: String?,
            start: Double,
            end: Double,
            confidence: Double,
            speaker: Int?,
            speakerConfidence: Double?,
            language: String? = nil
        ) {
            self.word = word
            self.punctuatedWord = punctuatedWord
            self.start = start
            self.end = end
            self.confidence = confidence
            self.speaker = speaker
            self.speakerConfidence = speakerConfidence
            self.language = language
        }
        
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            word = try container.decodeIfPresent(String.self, forKey: .word) ?? ""
            punctuatedWord = try container.decodeIfPresent(String.self, forKey: .punctuatedWord)
            start = try container.decodeIfPresent(Double.self, forKey: .start) ?? 0.0
            end = try container.decodeIfPresent(Double.self, forKey: .end) ?? 0.0
            confidence = try container.decodeIfPresent(Double.self, forKey: .confidence) ?? 0.0
            speaker = try container.decodeIfPresent(Int.self, forKey: .speaker)
            speakerConfidence = try container.decodeIfPresent(Double.self, forKey: .speakerConfidence)
            language = try? container.decodeIfPresent(String.self, forKey: .language)
        }
    }
}

// MARK: - Errors

enum DeepgramInitialFailure: String, LocalizedError, Equatable, CaseIterable {
    static var allMessages: [String] { allCases.compactMap(\.errorDescription) }
    case auth, quota, rateLimited = "rate_limited", server, network, timeout
    static func classify(status: Int?, error: Error?) -> Self {
        switch status ?? 0 {
        case 401, 403: return .auth
        case 402: return .quota
        case 429: return .rateLimited
        case 500...599: return .server
        default: return (error as? URLError)?.code == .timedOut ? .timeout : .network
        }
    }
    var errorDescription: String? {
        switch self {
        case .auth: return "Transcription could not sign in. Check your account or API key, then try again."
        case .quota: return "The transcription provider has no available credit. Try again later or contact support."
        case .rateLimited: return "Transcription is receiving too many requests. Wait a moment, then try again."
        case .server: return "The transcription provider is unavailable. Try again shortly."
        case .network: return "Could not connect to transcription. Check your connection and try again."
        case .timeout: return "Transcription did not connect in time. Check your connection and try again."
        }
    }
}

enum DeepgramError: LocalizedError {
    case noApiKey
    case invalidUrl
    case connectionFailed
    
    var errorDescription: String? {
        switch self {
        case .noApiKey:
            return "Deepgram API key is required."
        case .invalidUrl:
            return "Failed to create WebSocket URL."
        case .connectionFailed:
            return "Failed to connect to Deepgram."
        }
    }
}
