import Foundation
import AVFoundation
import SwiftUI
import SwiftData
import Combine
import os
@preconcurrency import UserNotifications
#if os(iOS)
import ActivityKit
import StoreKit
import UIKit
#endif
#if os(macOS)
import AppKit
import SystemConfiguration
#endif

/// Low-frequency setup presentation and permission evidence. Kept separate from
/// AppState so hiding a task cannot invalidate the meeting history during animation.
enum HomeMainContent: String { case setup, stats, calendar, none }

@MainActor
final class HomeSetupState: ObservableObject {
    @AppStorage("homeSetup.hidden.v1") var hidden = false
    @AppStorage("home.calendarHidden.v1") var calendarHidden = false
    @AppStorage("homeSetup.dismissed.v1") var dismissed = false
    @AppStorage("homeSetup.skipped.v1") var skippedSteps = ""
    @AppStorage("homeSetup.audioReviewed.v1") var audioReviewed = false
    @AppStorage("homeSetup.foldersReviewed.v1") var foldersReviewed = false
    /// Mac Home stats panel, hidden from Home and restored in Settings, General.
    @AppStorage("home.statsHidden.v1") var statsHidden = false
    @AppStorage("home.mainContent.v1") var mainContentRaw = ""
    var mainContent: HomeMainContent {
        get {
            if let selected = HomeMainContent(rawValue: mainContentRaw) { return selected }
            if !hidden && !dismissed { return .setup }
            #if os(iOS)
            return calendarHidden ? (statsHidden ? .none : .stats) : .calendar
            #else
            return statsHidden ? .none : .stats
            #endif
        }
        set { mainContentRaw = newValue.rawValue }
    }
    func migrateMainContent() {
        if HomeMainContent(rawValue: mainContentRaw) == nil { mainContent = mainContent }
    }
    @Published var revision = 0
    /// Bumped when the guide collapses into the Home setup button, so the button can
    /// draw attention once and people can find the guide again.
    @Published var reopenHighlight = 0
    @Published var microphonePermission: AVAuthorizationStatus?
    @Published private(set) var permissionCheckUnavailable = false
    private(set) var refreshTask: Task<Void, Never>?
    private var requestedRead: (@Sendable () -> AVAuthorizationStatus)?
    private var permissionGeneration = 0
    var readTimeout: Duration = .seconds(3)

    func refresh(read: @escaping @Sendable () -> AVAuthorizationStatus) {
        requestedRead = read
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            while let read = requestedRead {
                requestedRead = nil
                let generation = permissionGeneration
                let watchdog = Task { [weak self, readTimeout] in
                    do { try await Task.sleep(for: readTimeout) } catch { return }
                    guard let self, generation == permissionGeneration else { return }
                    permissionCheckUnavailable = true
                }
                let result = await Task.detached(priority: .userInitiated) { read() }.value
                watchdog.cancel()
                // A newer request or the explicit grant callback supersedes this result.
                if generation == permissionGeneration, requestedRead == nil {
                    microphonePermission = result
                    permissionCheckUnavailable = false
                }
            }
            refreshTask = nil
        }
    }

    func receivedPermissionRequest(granted: Bool) {
        permissionGeneration += 1
        requestedRead = nil
        microphonePermission = granted ? .authorized : .denied
        permissionCheckUnavailable = false
    }
}

@MainActor
final class AudioLevelsState: ObservableObject {
    struct Snapshot: Equatable {
        let combinedLevel: Float
        let microphoneLevel: Float
        let systemAudioLevel: Float

        static let zero = Snapshot(combinedLevel: 0, microphoneLevel: 0, systemAudioLevel: 0)
    }

    @Published private(set) var snapshot = Snapshot.zero

    var combinedLevel: Float { snapshot.combinedLevel }
    var microphoneLevel: Float { snapshot.microphoneLevel }
    var systemAudioLevel: Float { snapshot.systemAudioLevel }

    /// Publish all meters together so a mic/system sample pair invalidates waveform views once.
    func update(microphoneLevel: Float, systemAudioLevel: Float) {
        let next = Snapshot(
            combinedLevel: max(microphoneLevel, systemAudioLevel),
            microphoneLevel: microphoneLevel,
            systemAudioLevel: systemAudioLevel
        )
        guard next != snapshot else { return }
        snapshot = next
    }

    func reset() {
        guard snapshot != .zero else { return }
        snapshot = .zero
    }
}

@MainActor
final class TranscriptRuntimeState: ObservableObject {
    struct Snapshot: Equatable {
        let interimText: String
        let currentSpeaker: Int
        let interimSpeaker: Int?
        let revision: UInt64

        static let zero = Snapshot(
            interimText: "",
            currentSpeaker: 0,
            interimSpeaker: nil,
            revision: 0
        )
    }

    @Published private(set) var snapshot = Snapshot.zero

    var interimText: String {
        get { snapshot.interimText }
        set {
            update(
                interimText: newValue,
                currentSpeaker: snapshot.currentSpeaker,
                interimSpeaker: snapshot.interimSpeaker
            )
        }
    }

    var currentSpeaker: Int {
        get { snapshot.currentSpeaker }
        set {
            update(
                interimText: snapshot.interimText,
                currentSpeaker: newValue,
                interimSpeaker: snapshot.interimSpeaker
            )
        }
    }

    var interimSpeaker: Int? {
        get { snapshot.interimSpeaker }
        set {
            update(
                interimText: snapshot.interimText,
                currentSpeaker: snapshot.currentSpeaker,
                interimSpeaker: newValue
            )
        }
    }

    func update(interimText: String, currentSpeaker: Int, interimSpeaker: Int?) {
        snapshot = Snapshot(
            interimText: interimText,
            currentSpeaker: currentSpeaker,
            interimSpeaker: interimSpeaker,
            revision: snapshot.revision &+ 1
        )
    }

    /// An older delayed final must not erase a newer provisional phrase.
    func clearInterim(through revision: UInt64?) {
        guard let revision, snapshot.revision <= revision, !snapshot.interimText.isEmpty else { return }
        update(interimText: "", currentSpeaker: snapshot.currentSpeaker, interimSpeaker: nil)
    }

    func clear() {
        update(interimText: "", currentSpeaker: 0, interimSpeaker: nil)
    }
}

private let appStatePerformanceLog = OSLog(
    subsystem: "com.miniti.app",
    category: .pointsOfInterest
)

// MARK: - App Mode

/// Two parallel modes that coexist without conflict.
/// BYOK: user's own API keys, unlimited, no backend.
/// Managed: 500 free min/month, proxied through backend, hard-blocked at limit.
enum AppMode: String {
    case byok      // User's own keys — no limits, no tracking
    case managed   // Miniti's backend — 500 min/month free
}

/// The sidebar groups: the four things a person comes to Settings for.
enum SettingsGroup: String, CaseIterable, Identifiable {
    case setup
    case meetings
    case connections
    case privacy
    case support

    var id: String { rawValue }

    var title: String {
        switch self {
        case .setup: return "Setup"
        case .meetings: return "Meetings"
        case .connections: return "Connections"
        case .privacy: return "Privacy"
        case .support: return "Support"
        }
    }

    var destinations: [SettingsDestination] {
        SettingsDestination.allCases.filter { $0.group == self }
    }
}

/// One tab per question, single-word titles. Recording is hardware, Transcription is speech to
/// text, AI is everything after the transcript, Privacy is the off switch, About is support.
enum SettingsDestination: String, CaseIterable, Identifiable {
    case general
    case account
    case cloud
    case models
    case recording
    case transcription
    case ai
    case templates
    case notifications
    case calendar
    case crm
    case webhooks
    case api
    case playbook
    case data
    case privacy
    case help
    case about

    var id: String { rawValue }

    var group: SettingsGroup {
        switch self {
        case .general, .account, .cloud, .models: return .setup
        case .recording, .transcription, .ai, .templates, .notifications: return .meetings
        case .calendar, .crm, .webhooks, .api, .playbook, .data: return .connections
        case .privacy: return .privacy
        case .help, .about: return .support
        }
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .account: return "Account"
        case .recording: return "Recording"
        case .transcription: return "Transcription"
        case .ai: return "AI"
        case .templates: return "Templates"
        case .notifications: return "Notifications"
        case .calendar: return "Calendar"
        case .crm: return "CRM"
        case .webhooks: return "Webhooks"
        case .api: return "API"
        case .playbook: return "Playbook"
        case .data: return "Data"
        case .privacy: return "Privacy"
        case .cloud: return "Cloud"
        case .models: return "Models"
        case .help: return "Help"
        case .about: return "About"
        }
    }

    var subtitle: String {
        switch self {
        case .general: return "Startup, appearance and shortcuts"
        case .account: return "Plan, usage, your own keys and this device"
        case .recording: return "Microphone, system audio, permissions and auto-stop"
        case .transcription: return "Language, models, dictionary and fillers"
        case .ai: return "Summaries, speaker names and investigations"
        case .templates: return "Built-in and your own templates"
        case .notifications: return "Nudges, reminders and meeting decisions"
        case .calendar: return "Google Calendar, filters and auto start"
        case .crm: return "Attio and Twenty"
        case .webhooks: return "Endpoint and delivery queue"
        case .api: return "Claude, ChatGPT, Cursor and scripts read your meetings"
        case .playbook: return "Your docs server for grounded answers"
        case .data: return "Granola import and markdown export"
        case .privacy: return "What leaves this device, permissions and diagnostics"
        case .cloud: return "Your meetings on every device"
        case .models: return "Local speech, speaker and voice models"
        case .help: return "Report a problem and copy support details"
        case .about: return "Version, updates and licences"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .account: return "person.crop.circle"
        case .recording: return "waveform"
        case .transcription: return "text.quote"
        case .ai: return "sparkles"
        case .templates: return "list.bullet.rectangle"
        case .notifications: return "bell"
        case .calendar: return "calendar"
        case .crm: return "person.2"
        case .webhooks: return "arrow.triangle.branch"
        case .api: return "terminal"
        case .playbook: return "books.vertical"
        case .data: return "tray.and.arrow.down"
        case .privacy: return "lock"
        case .cloud: return "cloud"
        case .models: return "cpu"
        case .help: return "questionmark.circle"
        case .about: return "info.circle"
        }
    }

    /// Every id a deep link, a persisted selection, or an older build may use.
    static func fromLegacyID(_ id: String) -> SettingsDestination {
        if let exact = SettingsDestination(rawValue: id) { return exact }
        switch id {
        case "apikeys": return .account
        case "audio": return .recording
        case "language": return .transcription
        case "integrations": return .calendar
        case "webhook": return .webhooks
        case "mcp", "docsMCP", "docs": return .playbook
        case "tokens", "connectors", "connected": return .api
        case "dataExport", "export": return .data
        case "privacySupport": return .privacy
        case "sending", "dataFlow", "whatLeaves": return .privacy
        case "support": return .help
        default: return .general
        }
    }
}

enum SettingsPlatform: Hashable {
    case macOS
    case iOS
}

extension SettingsDestination {
    static func available(on platform: SettingsPlatform) -> [SettingsDestination] {
        allCases.filter { destination in
            destination != .crm || platform == .macOS
        }
    }
}

struct SettingsSearchItem: Identifiable, Hashable {
    let id: String
    let title: String
    let section: String
    let destination: SettingsDestination
    let keywords: [String]
    let platforms: Set<SettingsPlatform>
    let requiresBYOK: Bool
    /// Rows the BYOK Settings screen does not render (Cloud needs an account).
    let requiresManaged: Bool

    init(
        _ id: String,
        _ title: String,
        section: String,
        destination: SettingsDestination,
        keywords: [String] = [],
        platforms: Set<SettingsPlatform> = [.macOS, .iOS],
        requiresBYOK: Bool = false,
        requiresManaged: Bool = false
    ) {
        self.id = id
        self.title = title
        self.section = section
        self.destination = destination
        self.keywords = keywords
        self.platforms = platforms
        self.requiresBYOK = requiresBYOK
        self.requiresManaged = requiresManaged
    }

    var breadcrumb: String { "\(destination.title) › \(section)" }

    func isAvailable(on platform: SettingsPlatform, appMode: AppMode) -> Bool {
        platforms.contains(platform) && (!requiresBYOK || appMode == .byok) && (!requiresManaged || appMode == .managed)
    }

    func matches(_ query: String) -> Bool {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return true }
        let haystack = ([title, section, destination.title, destination.subtitle] + keywords)
            .joined(separator: " ")
        return terms.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
    }
}

enum SettingsSearchCatalog {
    static let items: [SettingsSearchItem] = [
        .init("general.launchAtLogin", "Launch at Login", section: "Startup", destination: .general, keywords: ["open automatically", "startup"], platforms: [.macOS]),
        .init("general.showInMenuBar", "Show in Menu Bar", section: "Appearance", destination: .general, keywords: ["status item", "menu icon"], platforms: [.macOS]),
        .init("general.recordingIndicator", "Show Recording Indicator", section: "Appearance", destination: .general, keywords: ["floating", "panel", "overlay", "REC"], platforms: [.macOS]),
        .init("general.setup", "Setup guide", section: "Home", destination: .general, keywords: ["checklist", "restore", "hidden", "tasks", "set up miniti"]),
        .init("general.homeStats", "Stats on Home", section: "Home", destination: .general, keywords: ["meetings", "minutes", "filler", "questions", "restore", "hidden"]),
        .init("general.interfaceScale", "Interface Scale", section: "Appearance", destination: .general, keywords: ["compact", "standard", "large", "text size"]),

        .init("account.subscription", "Subscription", section: "Plan", destination: .account, keywords: ["free", "pro", "upgrade", "manage", "restore"]),
        .init("account.usage", "Usage", section: "Plan", destination: .account, keywords: ["minutes", "limit", "remaining"]),
        .init("account.apiMode", "API Mode", section: "Mode", destination: .account, keywords: ["managed", "BYOK", "bring your own keys"]),
        .init("account.deepgramKey", "Deepgram API Key", section: "API Keys", destination: .account, keywords: ["transcription key"], requiresBYOK: true),
        .init("account.openAIKey", "OpenAI API Key", section: "API Keys", destination: .account, keywords: ["insights key"], requiresBYOK: true),
        .init("account.deviceID", "Device ID", section: "Support details", destination: .help, keywords: ["identifier", "UUID", "support"]),

        .init("recording.microphone", "Capture Microphone", section: "Audio Sources", destination: .recording, keywords: ["mic", "audio input"], platforms: [.macOS]),
        .init("recording.systemAudio", "Capture System Audio", section: "Audio Sources", destination: .recording, keywords: ["screen audio", "video calls"], platforms: [.macOS]),
        .init("recording.microphoneDevice", "Microphone", section: "Audio Sources", destination: .recording, keywords: ["input device", "airpods", "usb mic", "which mic", "default input"], platforms: [.macOS]),
        .init("recording.permissions", "Audio Permissions", section: "Permissions", destination: .recording, keywords: ["microphone access", "system settings"]),
        .init("recording.autoStop", "Auto-stop After Silence", section: "Recording", destination: .recording, keywords: ["quiet", "inactivity", "3 minutes", "5 minutes", "fallback"]),
        .init("ai.speakerNames", "Speaker Names", section: "Speaker names", destination: .ai, keywords: ["jev", "typesafe", "gpt", "auto-name", "diarization", "speaker names"]),
        .init("transcription.voices", "Voices", section: "Voices", destination: .transcription, keywords: ["your voice", "remember voices", "forget", "fingerprint", "CAM++"]),
        .init("transcription.speakers", "Speakers", section: "Models", destination: .transcription, keywords: ["diarization", "nemotron", "privacy", "speakers", "local"]),
        .init("transcription.model", "Transcription", section: "Models", destination: .transcription, keywords: ["deepgram", "this mac", "on-device", "local", "nemotron", "private"]),
        .init("transcription.fallback", "Use Deepgram if the model is not ready", section: "Models", destination: .transcription, keywords: ["fallback", "on-device", "local"]),
        .init("cloud.exclusions", "Keep matching meetings off the cloud", section: "On this device", destination: .cloud, keywords: ["therapy", "title", "rules", "privacy", "exclude"]),
        .init("cloud.sync", "Keep a copy of your meetings on miniti's servers", section: "Cloud", destination: .cloud, keywords: ["sync", "cloud", "devices", "backup", "iPhone", "Mac", "copy"]),
        .init("cloud.status", "Cloud status", section: "Cloud", destination: .cloud, keywords: ["last synced", "size", "sync now", "skipped"], requiresManaged: true),
        .init("cloud.signin", "Web sign-in", section: "Web sign-in", destination: .cloud, keywords: ["email", "magic link", "sign in", "login", "web"], requiresManaged: true),
        .init("api.connected", "Connected apps", section: "Connected apps", destination: .api, keywords: ["Claude", "ChatGPT", "OAuth", "disconnect", "connector"], requiresManaged: true),
        .init("api.tokens", "Tokens", section: "Tokens", destination: .api, keywords: ["token", "API", "REST", "key", "scripts", "curl"], requiresManaged: true),
        .init("api.setup", "Connect an app", section: "Connect", destination: .api, keywords: ["MCP", "Claude", "ChatGPT", "Claude Code", "Cursor", "VS Code", "Windsurf", "Codex", "Gemini"], requiresManaged: true),
        .init("cloud.delete", "Delete cloud copy", section: "Cloud", destination: .cloud, keywords: ["remove", "wipe", "server", "delete"], requiresManaged: true),

        .init("privacy.thirdPartyAI", "Sending meetings", section: "Deepgram and OpenAI", destination: .privacy, keywords: ["permission", "consent", "deepgram", "openai", "allow", "withdraw", "third party"]),
        .init("sending.overview", "What Leaves This Device", section: "What leaves this device", destination: .privacy, keywords: ["sending", "sent", "where", "data", "deepgram", "openai", "typesafe", "jev", "webhook", "cloud", "calendar", "crm", "what goes where", "privacy"]),
        .init("privacy.privateMode", "Private Mode", section: "Privacy", destination: .privacy, keywords: ["local", "on this mac", "nothing leaves", "offline"], platforms: [.macOS]),
        .init("privacy.models", "Models on This Device", section: "On this device", destination: .models, keywords: ["download", "remove", "nemotron", "disk", "speech", "speakers", "voice", "CAM++"]),
        .init("recording.liveActivityTranscript", "Show Transcript on Lock Screen", section: "Live Activity", destination: .recording, keywords: ["Dynamic Island", "privacy"], platforms: [.iOS]),

        .init("templates.list", "Templates", section: "Templates", destination: .templates, keywords: ["BANT", "SPIN", "interview", "stand-up", "1:1", "check-in", "specialist view", "sections"]),
        .init("templates.custom", "Your Templates", section: "Templates", destination: .templates, keywords: ["custom", "new template", "edit", "import", "export", "duplicate", "preview"]),

        .init("transcription.default", "Default Language", section: "Language", destination: .transcription, keywords: ["transcription language"]),
        .init("transcription.dictionary", "Personal Dictionary", section: "Dictionary", destination: .transcription, keywords: ["vocabulary", "names", "acronyms", "correction", "replace"]),
        .init("transcription.corrections", "Corrections", section: "Dictionary", destination: .transcription, keywords: ["heard", "replace", "misheard", "fix"]),
        .init("transcription.fillers", "Filler Detection", section: "Fillers", destination: .transcription, keywords: ["um", "uh", "coaching"]),
        .init("ai.models", "AI Models", section: "Models", destination: .ai, keywords: ["Nova-3", "GPT", "Deepgram", "OpenAI", "BYOK", "managed"]),
        .init("ai.investigations", "OpenAI Investigations", section: "Meeting Investigations", destination: .ai, keywords: ["research", "web", "codebase", "folder", "investigate"]),

        .init("notifications.questions", "Incisive Question Notifications", section: "Meeting Nudges", destination: .notifications, keywords: ["questions", "alert"]),
        .init("notifications.monologue", "Monologue Nudges", section: "Meeting Nudges", destination: .notifications, keywords: ["talking too long", "coaching"]),
        .init("notifications.fillers", "Filler Word Nudges", section: "Meeting Nudges", destination: .notifications, keywords: ["um", "uh", "coaching"]),
        .init("notifications.salesDetection", "Sales Conversation Suggestions", section: "Meeting Nudges", destination: .notifications, keywords: ["MEDDPICC", "sales", "detect", "suggest"]),
        .init("notifications.upcomingMeeting", "Upcoming Meeting Reminders", section: "Calendar Reminders", destination: .notifications, keywords: ["1 minute", "calendar", "alert"]),

        .init("integrations.smartMeetings", "Smart Meetings", section: "Meeting Automation", destination: .calendar, keywords: ["meeting ended", "handoff", "transition", "call detection", "zoom", "call ended"]),
        .init("integrations.googleCalendar", "Google Calendar", section: "Google Calendar", destination: .calendar, keywords: ["connect", "disconnect", "events"]),
        .init("integrations.autoStart", "Auto-start Recording", section: "Meeting Automation", destination: .calendar, keywords: ["countdown", "calendar"]),
        .init("integrations.meetingFilters", "Meeting Filters", section: "Meeting Filters", destination: .calendar, keywords: ["out of office", "ooo", "focus time", "all-day", "declined", "skip", "preview", "filter", "pto", "holiday"]),
        .init("integrations.calendarAutoStop", "Auto-stop After Meeting Ends", section: "Meeting Automation", destination: .calendar, keywords: ["calendar", "quiet"]),
        .init("integrations.attio", "Attio CRM", section: "CRM Connections", destination: .crm, keywords: ["sync", "companies"], platforms: [.macOS]),
        .init("integrations.twenty", "Twenty CRM", section: "CRM Connections", destination: .crm, keywords: ["sync", "companies"], platforms: [.macOS]),
        .init("integrations.webhook", "Webhook URL", section: "Webhooks", destination: .webhooks, keywords: ["Zapier", "Make", "n8n", "POST"]),
        .init("playbook.server", "Docs Server", section: "Playbook", destination: .playbook, keywords: ["playbook", "documentation", "server"]),

        .init("data.granola", "Import from Granola", section: "Import", destination: .data, keywords: ["CSV", "meetings"]),
        .init("data.markdownFolder", "Markdown Export Folder", section: "Markdown Export", destination: .data, keywords: ["Obsidian", "files"], platforms: [.macOS]),
        .init("data.autoExport", "Auto-export Meetings as Markdown", section: "Markdown Export", destination: .data, keywords: ["Obsidian", "AGENTS.md"], platforms: [.macOS]),
        .init("data.exportAll", "Export All Meetings", section: "Markdown Export", destination: .data, keywords: ["backup", "markdown"], platforms: [.macOS]),

        .init("account.email", "Email", section: "Your account", destination: .account, keywords: ["email", "address", "verified", "sign in", "web", "recover", "protect"]),
        .init("account.recoveryKey", "Recovery key", section: "Ways to sign in", destination: .account, keywords: ["account", "restore", "backup", "another device", "sign in", "show", "replace"]),
        .init("account.devices", "Devices on This Account", section: "Account", destination: .account, keywords: ["remove device", "sign out", "linked"]),
        .init("account.delete", "Delete Account", section: "Account", destination: .account, keywords: ["erase", "remove account", "privacy"]),

        .init("privacy.diagnostics", "Share Diagnostics", section: "Diagnostics", destination: .privacy, keywords: ["reliability", "errors", "telemetry"]),
        .init("help.report", "Report a problem", section: "Report a problem", destination: .help, keywords: ["bug", "support", "email", "debug", "log"]),
        .init("help.details", "Support details", section: "Support details", destination: .help, keywords: ["copy", "version", "build", "account id", "device id", "debug"]),
        .init("about.version", "Version", section: "About", destination: .about, keywords: ["build", "update"]),
        .init("about.acknowledgements", "Acknowledgements", section: "About", destination: .about, keywords: ["licenses", "licences", "open source", "nemotron", "fluidaudio", "sparkle", "credits"]),
        .init("about.docs", "miniti Docs", section: "Help", destination: .about, keywords: ["documentation", "learn"]),
        .init("about.support", "Support website", section: "Help", destination: .help, keywords: ["help", "contact"]),
        .init("about.legal", "Privacy and terms", section: "About", destination: .about, keywords: ["policy", "legal"])
    ]

    static func availableItems(on platform: SettingsPlatform, appMode: AppMode) -> [SettingsSearchItem] {
        items.filter { $0.isAvailable(on: platform, appMode: appMode) }
    }
}

@MainActor
final class AppState: ObservableObject {
    struct CalendarPrepNote: Codable, Equatable {
        let eventID: String
        var text: String
        var eventStart: Date?
        var updatedAt: Date
    }

    struct InvestigationSuggestion: Identifiable, Equatable {
        let id: UUID
        let focus: String
    }

    struct CodebaseSnapshot: Sendable, Equatable {
        let context: String
        let files: [String]
    }

    struct SmartMeetingPrompt: Identifiable, Equatable {
        enum Kind: Equatable {
            case quiet
            case calendar
            /// A recognized call app held the mic while no recording existed: offer notes.
            case callStart
            /// The associated call ended but the session is too short/empty for automatic
            /// ending (or no countdown surface is visible): ask instead.
            case callEnd
            /// A different recognized call app became active during the recording.
            case callTransition
            /// Auto-start waited for the event's call and nobody joined within the window:
            /// ask once whether to record anyway (macOS, 2.11.0).
            case calendarNoShow
            case association
        }

        let id: String
        let kind: Kind
        let title: String
        let message: String
        let eventID: String?
        var countdown: Int?
    }

    struct RecordingNudge: Identifiable, Equatable {
        enum Kind: Equatable {
            case question
            case monologue
            case fillerRate
            case salesDetected
        }

        let id: String
        let kind: Kind
        let title: String
        let message: String
    }

    struct LiveInsightCadencePolicy: Equatable {
        let minimumInterval: TimeInterval
        let minimumSegmentDelta: Int
        let maximumInterval: TimeInterval
    }

    enum AudioRecoveryState: String {
        case healthy
        case recovering
        case awaitingTranscript
        case degraded
        
        var label: String {
            switch self {
            case .healthy: return "audio healthy"
            case .recovering: return "recovering audio..."
            case .awaitingTranscript: return "waiting for transcript"
            case .degraded: return "audio degraded"
            }
        }
    }

    /// Presentation only. Recovery policy still uses AudioRecoveryState.
    enum AudioRecoveryActivity {
        case startingAudio, connectingTranscription, reconnectingTranscription, restartingAudio

        var label: String {
            switch self {
            case .startingAudio: return "starting audio…"
            case .connectingTranscription: return "connecting transcription…"
            case .reconnectingTranscription: return "reconnecting transcription…"
            case .restartingAudio: return "restarting audio…"
            }
        }

        var isStartup: Bool {
            self == .startingAudio || self == .connectingTranscription
        }
    }

    var audioStatusLabel: String {
        audioRecoveryState == .recovering ? audioRecoveryActivity.label : audioRecoveryState.label
    }

    var isAudioStartupStatus: Bool {
        audioRecoveryState == .recovering && audioRecoveryActivity.isStartup
    }

    /// Why a recording stopped itself. Kept distinct from the banner flag so the stopped-state
    /// copy can be honest: a stalled transcript pipeline is not the same as a quiet room.
    enum AutoStopReason: String {
        case silence
        case stalledPipeline
        case callEnded

        var label: String {
            switch self {
            case .silence: return "auto-stopped, no speech detected"
            case .stalledPipeline: return "auto-stopped, live transcription stopped responding"
            case .callEnded: return "ended automatically, call ended"
            }
        }

        var icon: String {
            switch self {
            case .silence: return "moon.zzz.fill"
            case .stalledPipeline: return "wifi.exclamationmark"
            case .callEnded: return "phone.down.fill"
            }
        }
    }
    
    private typealias PendingSessionEndReport = ManagedSessionReport

    private struct ManagedInsightsRequestPlan {
        let transcriptForRequest: String
        let incrementalPayload: MinitiAPIService.IncrementalInsightsPayload?
        let usesIncrementalPayload: Bool
    }

    private struct LiveInsightsFetchResult {
        let insights: InsightsService.LiveInsights
        let usedIncrementalPayload: Bool
        let meta: ManagedInsightsMeta?
    }

    struct GoogleOAuthCallbackPayload: Equatable {
        let status: String?
        let message: String?
    }

    struct LiveSegmentSaveSnapshot: Sendable {
        let id: UUID
        let text: String
        let speaker: Int
        let timestamp: TimeInterval
        var sourceRaw: String? = nil
        var languageCodeRaw: String? = nil
        var languageEvidenceRaw: String? = nil
    }

    struct PersistedSegmentSnapshot: Sendable {
        let id: UUID
        let text: String
        let speaker: Int
        let timestamp: TimeInterval
        var sourceRaw: String? = nil
        var languageCodeRaw: String? = nil
        var languageEvidenceRaw: String? = nil
    }

    struct SegmentSyncPlan: Sendable {
        let deleteIDs: [UUID]
        let upserts: [LiveSegmentSaveSnapshot]
    }

    struct EchoComparisonSegment: Equatable {
        let text: String
        let startTime: Double
        let endTime: Double
    }

    private struct PendingMicSegment {
        let interimRevision: UInt64?
        let segment: DeepgramService.SpeakerSegment
        let deadline: Date
    }

    private struct BufferedSystemSegment {
        let segment: DeepgramService.SpeakerSegment
        let receivedAt: Date
    }

    private struct PendingOrderedFinalSegment {
        let interimRevision: UInt64?
        let segment: DeepgramService.SpeakerSegment
        let timelineOffset: TimeInterval
        let arrivalSequence: UInt64
        let deadline: Date
    }

    private struct MeetingSavePayload {
        let meeting: Meeting
        let meetingID: UUID
        let stateFingerprint: Int
        let periodicFingerprint: Int?
        let finalSegments: [LiveSegmentSaveSnapshot]
        let summary: String
        let actionItems: [String]
        let topics: [String]
        let discussionFlow: [String]
        let notes: String
        let meddpiccMetrics: String?
        let meddpiccEconomicBuyer: String?
        let meddpiccDecisionCriteria: String?
        let meddpiccDecisionProcess: String?
        let meddpiccPaperProcess: String?
        let meddpiccIdentifiedPain: String?
        let meddpiccChampion: String?
        let meddpiccCompetition: String?
        let suggestedQuestions: [SuggestedQuestion]
        let docTopics: [DocTopic]
        let insightTemplateID: String?
        let templateSections: [String: String]
        let speakerNames: [String: String]
        let speakerOverrides: Set<String>
        let selfSpeakerIDs: Set<Int>
    }

    private struct PendingMeetingSave {
        var payload: MeetingSavePayload
        var revision: UInt64
    }

    private struct MeetingSaveFence {
        let meetingID: UUID
        let revision: UInt64
    }
    
    // MARK: - Recording State
    @Published var isRecording = false
    @Published var isStartingMeeting = false
    @Published var isResumingRecording = false
    @Published var currentMeeting: Meeting?
    @Published var pendingOpenSavedMeetingID: UUID?
    let meetingFolders = MeetingFolderStore(url: AppState.isRunningUnderXCTest ? nil : URL.applicationSupportDirectory.appendingPathComponent("Miniti/Folders/catalog-v1.json"))
    @AppStorage("automaticFolderFiling") var automaticFolderFiling = true
    @AppStorage("automaticFolderCreation") var automaticFolderCreation = true
    /// "Use AI to file new meetings" (3.10.0 FO2.4), off by default (Ian, 2026-11-15). It
    /// covers only the automatic request for a newly completed meeting. In Preview a
    /// request is sent only when the person presses the button there, whatever this says.
    /// Private mode, a missing AI permission and a missing provider each block both.
    @AppStorage("folderAISuggestions") var folderAISuggestions = false
    /// Meetings already sent for an automatic folder suggestion since launch: one request each.
    var folderSuggestionAsked: Set<UUID> = []
    private var folderObservation: AnyCancellable?
    @Published var folderUndo: [FolderMove] = []
    @Published var folderFilterID: UUID?
    @Published var showUnfiledMeetings = false
    @Published var recordingDuration: TimeInterval = 0
    @Published private(set) var recordingErrorMessage: String?
    @Published private(set) var isFinalizingMeeting = false
    @Published private(set) var finalizationStatusText = ""
    @Published private(set) var finalizingInsightMeetingIDs: Set<UUID> = []
    @Published private(set) var lastInsightsUpdatedAt: [InsightsMode: Date] = [:]
    private var shouldOpenMeetingAfterFinalization = false

    private enum PendingMeetingCompletion {
        case none
        case returnHome
        case startUnscheduled
        case startCalendar(MinitiAPIService.CalendarEvent, openJoinLink: Bool)
    }

    private var pendingMeetingCompletion: PendingMeetingCompletion = .none

    var isCurrentMeetingGeneratingFinalInsights: Bool {
        guard let meetingID = currentMeeting?.id else { return false }
        return finalizingInsightMeetingIDs.contains(meetingID)
    }
    
    // MARK: - Session Management
    var modelContext: ModelContext? {
        didSet {
            if modelContext != nil {
                #if MINITI_TEST_HOST
                if let modelContext { AccountUITestHarness.seedFolderHistory(in: modelContext) }
                #endif
                if folderObservation == nil {
                    folderObservation = meetingFolders.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
                    meetingFolders.selectOwner(appMode == .managed ? clientAuthStatus.accountID : nil)
                }
                if let modelContext {
                    let descriptor = MeetingSyncDocument.legacyFolderMigrationDescriptor
                    if let meetings = try? modelContext.fetch(descriptor), !meetings.isEmpty {
                        _ = commit(.folder, in: modelContext, mutate: {
                            for meeting in meetings {
                                MeetingSyncDocument.promoteLegacyFolderFields(meeting)
                                MeetingSyncDocument.seedSyncBaselineIfClean(meeting)
                            }
                        })
                    }
                }
                configureMeetingOwnership()
                configureCloudSyncIfNeeded()
                if !Self.isRunningUnderXCTest {
                    reconcileWebhookCompletions()
                    Task { @MainActor [weak self] in
                        await Task.yield()
                        self?.reconcileAutomaticCompletions()
                    }
                }
            }
        }
    }
    @Published var hasUnsavedSession = false
    let audioLevels = AudioLevelsState()
    let transcriptRuntime = TranscriptRuntimeState()
    
    // MARK: - Live Transcript
    /// Finalized, non-empty transcript segments only. Interim text lives in `transcriptRuntime`.
    @Published var liveSegments: [LiveSegment] = [] {
        didSet { updateLiveTranscriptCaches(previous: oldValue, current: liveSegments) }
    }
    @Published var detectedSpeakers: Set<Int> = []  // Track unique speakers
    /// Distinct app speaker IDs confirmed on the microphone source this session.
    /// Drives the implicit-"You" rule: once a second mic speaker exists, nobody
    /// is assumed to be the user.
    @Published var liveMicSpeakerIDs: Set<Int> = []
    /// Internal, diagnostic-only inferred meeting environment. Never a user-facing
    /// choice or badge; never changes capture routing, meeting boundaries,
    /// persistence rules, usage reporting, or transcript content.
    private(set) var inferredMeetingEnvironment: InferredMeetingEnvironment = .unknown
    private var environmentEvidence = MeetingEnvironmentEvidence()
    private var liveTranscriptRevision: UInt64 = 0
    private var cachedFullTranscript = ""
    private var cachedSpeakerIDTranscript = ""
    private var cachedSaveSegments: [LiveSegmentSaveSnapshot] = []
    private var lastPeriodicSaveRequestedFingerprint: Int?
    private var trainingMetricsTask: Task<Void, Never>?
    
    // MARK: - UI State
    @Published var showSettings = false
    @Published var selectedTab: Tab = .transcript
    @Published var isGeneratingInsights = false
    @Published var isLiveInsightsCollapsed = UserDefaults.standard.bool(forKey: "mainWindow.insightsCollapsed") {
        didSet {
            UserDefaults.standard.set(isLiveInsightsCollapsed, forKey: "mainWindow.insightsCollapsed")
        }
    }
    @Published var isMonitoring = false  // Audio monitoring active (home screen)
    @Published var audioRecoveryState: AudioRecoveryState = .healthy
    @Published private(set) var audioRecoveryActivity: AudioRecoveryActivity = .startingAudio
    private var hasObservedRecordingCapture = false
    @Published private(set) var microphoneCaptureIssue: String?

    var interimText: String {
        get { transcriptRuntime.interimText }
        set { transcriptRuntime.interimText = newValue }
    }

    var currentSpeaker: Int {
        get { transcriptRuntime.currentSpeaker }
        set { transcriptRuntime.currentSpeaker = newValue }
    }

    var interimSpeaker: Int? {
        get { transcriptRuntime.interimSpeaker }
        set { transcriptRuntime.interimSpeaker = newValue }
    }

    var audioLevel: Float {
        audioLevels.combinedLevel
    }

    var microphoneLevel: Float {
        audioLevels.microphoneLevel
    }

    var systemAudioLevel: Float {
        audioLevels.systemAudioLevel
    }
    
    // MARK: - Insights Mode
    @Published var insightsMode: InsightsMode = .standard {
        didSet { if insightsMode.isSpecialist { rememberedSpecialistMode = insightsMode } }
    }
    /// The specialist view (Sales, a template, Playbook) chosen for this meeting. The "More"
    /// tab shows and reopens it with one click after a switch to Summary, Questions, or
    /// Coaching; picking another specialist replaces it. Cleared with the meeting.
    @Published private(set) var rememberedSpecialistMode: InsightsMode?
    @Published var trainingMetrics: TrainingMetrics?
    
    // MARK: - Live Notes
    @Published var liveNotes: String = ""

    // MARK: - Meeting Prep + Investigations
    @Published private(set) var calendarPrepNotes: [String: CalendarPrepNote] = [:]
    @Published private(set) var investigationSuggestion: InvestigationSuggestion?
    @Published private(set) var investigationResult: InvestigationResult?
    @Published private(set) var investigationError: String?
    @Published private(set) var isGeneratingInvestigation = false
    @Published var isInvestigationPresented = false
    @Published private(set) var activeInvestigationScope: InvestigationScope = .web
    @Published private(set) var activeInvestigationFocus = ""
    #if os(macOS)
    @AppStorage("investigationCodebaseBookmark") private var investigationCodebaseBookmark: Data = Data()
    #endif
    private static let calendarPrepNotesDefaultsKey = "calendarPrepNotes.v1"
    private var lastInvestigationEvaluatedFinalSegmentID: UUID?
    private var dismissedInvestigationSuggestionIDs: Set<UUID> = []
    private var activeInvestigationTask: Task<Void, Never>?
    private var investigationRequestID: UUID?
    
    // MARK: - Live Insights
    @Published var liveSummary: String = ""
    @Published var liveActionItems: [String] = []
    @Published var liveTopics: [String] = []
    @Published var liveDiscussionFlow: [String] = []
    // MEDDPICC fields
    @Published var liveMetrics: String? = nil
    @Published var liveEconomicBuyer: String? = nil
    @Published var liveDecisionCriteria: String? = nil
    @Published var liveDecisionProcess: String? = nil
    @Published var livePaperProcess: String? = nil
    @Published var liveIdentifiedPain: String? = nil
    @Published var liveChampion: String? = nil
    @Published var liveCompetition: String? = nil
    // Questions
    @Published var liveQuestions: [SuggestedQuestion] = []
    // Templates specialist view: the template in use for this meeting and its filled
    // sections (section key -> text). `liveTemplateID` is nil until the view is enabled.
    @Published var liveTemplateID: String? = nil
    @Published var liveTemplateSections: [String: String] = [:]
    /// The person's own templates (roadmap P2.1), loaded once and persisted on every change.
    @Published private(set) var customInsightTemplates: [InsightTemplate] = CustomInsightTemplates.load()
    // Docs topics: an updating list of lookup-worthy subjects extracted from the
    // transcript. Each topic is looked up independently (auto for Pro/BYOK,
    // manual for managed-free), rather than one bulk fetch of the transcript.
    @Published var liveDocTopics: [DocTopic] = []
    // True while the docs-topic extraction pass is running.
    @Published var isExtractingDocsTopics = false
    // User-facing message when topic extraction or a lookup failed (nil = no error).
    @Published var docsLookupError: String? = nil
    // Inferred speaker names: [speakerID as string: name]
    @Published var liveSpeakerNames: [String: String] = [:]
    // Speaker IDs the user has manually named. Inference will not overwrite these.
    @Published var liveSpeakerOverrides: Set<String> = []
    // Speaker IDs the user has marked as themselves. Empty = platform default (mic on macOS).
    // Supports multiple IDs so split diarization (one person across two IDs) can be unified.
    @Published var liveSelfSpeakerIDs: Set<Int> = []

    // MARK: - Zoned Out catch-up (user-triggered, one-shot)
    @Published var zonedOutCatchUp: CatchUpResult?
    @Published var isGeneratingCatchUp: Bool = false
    @Published var zonedOutCatchUpError: String?
    @Published var isZonedOutPresented: Bool = false
    @Published var zonedOutCatchUpGeneratedAt: Date?
    private var activeCatchUpTask: Task<Void, Never>?
    private let catchUpRecentWindowSeconds: TimeInterval = 180
    /// Minimum finalized segments before the "i zoned out" button becomes usable.
    private let catchUpTriggerMinSegments: Int = 2
    /// Fallback floor for the window passed to the LLM in quiet meetings — we always
    /// include at least this many trailing segments even if they fall outside the window.
    private let catchUpFallbackWindowSegments: Int = 8

    private var lastInsightSegmentCount = 0
    private let firstInsightThreshold = 3 // First insight after 3 sentences
    private let insightUpdateThreshold = 8 // Subsequent updates every 8 sentences
    
    // MARK: - MEDDPICC Tracking
    private var lastMEDDPICCSegmentCount = 0
    private var lastMEDDPICCRequestAt: Date? = nil
    private let firstMEDDPICCInsightThreshold = 6
    private let meddpiccInsightUpdateThreshold = 12
    private let meddpiccMinUpdateInterval: TimeInterval = 60
    
    // MARK: - Questions Tracking
    private var lastQuestionsSegmentCount = 0
    private var lastQuestionsRequestAt: Date? = nil
    private let firstQuestionsInsightThreshold = 6
    private let questionsInsightUpdateThreshold = 12
    private let questionsMinUpdateInterval: TimeInterval = 60

    // MARK: - Template Tracking
    private var lastTemplateSegmentCount = 0
    private var lastTemplateRequestAt: Date? = nil
    private let firstTemplateInsightThreshold = 6
    private let templateInsightUpdateThreshold = 12
    private let templateMinUpdateInterval: TimeInterval = 60
    private var isGeneratingTemplateInsights = false

    // MARK: - Speaker Names Tracking
    private var lastSpeakerNamesSegmentCount = 0
    private var lastSpeakerNamesRequestAt: Date? = nil
    /// First inference fires once enough of the meeting has happened for names to show up.
    private let firstSpeakerNamesThreshold = 8
    /// Subsequent inferences are rare — names don't change often.
    private let speakerNamesUpdateThreshold = 40
    private let speakerNamesMinUpdateInterval: TimeInterval = 120
    private var isGeneratingSpeakerNames = false
    
    // MARK: - Title Updates
    private var lastTitleUpdateCount = 0
    private let titleUpdateThreshold = 15 // Update title less often (every 15 segments)
    private var currentTitleSuffix: String = ""
    private var lastStandardSummaryContext: String = ""
    private var lastMeddpiccSummaryContext: String = ""
    private let managedIncrementalRecentWindowChars = 10_000
    // The managed backend supports the same delta + rolling-state transport for
    // Questions as standard and MEDDPICC, including degraded-response preservation.
    private let managedQuestionsIncrementalEnabled = true
    private var managedStandardAckedSegmentCount = 0
    private var managedMeddpiccAckedSegmentCount = 0
    private var managedQuestionsAckedSegmentCount = 0
    private var standardRequestSeq = 0
    private var meddpiccRequestSeq = 0
    private var questionsRequestSeq = 0
    private var lastAppliedStandardSeq = -1
    private var lastAppliedMeddpiccSeq = -1
    private var lastAppliedQuestionsSeq = -1
    private var templateRequestSeq = 0
    private var lastAppliedTemplateSeq = -1
    private var standardSuccessCount = 0
    private var meddpiccSuccessCount = 0
    private var questionsSuccessCount = 0
    private var templateSuccessCount = 0
    private var docsSuccessCount = 0
    private var docsRequestSeq = 0
    // Docs-topic extraction throttle (cadence-driven while docs tab is active).
    private var lastDocsTopicsRequestAt: Date?
    private var docsTopicsLastFiredSegmentCount = 0
    private let docsTopicsMinInterval: TimeInterval = 20
    // Skip topic extraction below this transcript length: too little to extract
    // anything useful, and the managed backend rejects tiny transcripts with 400.
    // Matches the BYOK `InsightsService.extractDocsTopics` guard.
    private let docsMinTranscriptChars = 40
    // Topic ids with an in-flight lookup, to bound auto-lookup concurrency.
    private var docsLookupInFlight: Set<String> = []
    private let maxConcurrentDocsLookups = 2
    private var standardCadenceAnchor: Date?
    private var meddpiccCadenceAnchor: Date?
    private var questionsCadenceAnchor: Date?
    private var templateCadenceAnchor: Date?
    private var standardLastAttemptAt: Date?
    private var meddpiccLastAttemptAt: Date?
    private var questionsLastAttemptAt: Date?
    private var templateLastAttemptAt: Date?
    private var lastWarmupInsightsAttemptAt: Date?
    private var standardLastFiredSegmentCount = 0
    private var meddpiccLastFiredSegmentCount = 0
    private var questionsLastFiredSegmentCount = 0
    private var templateLastFiredSegmentCount = 0
    private var insightsCadenceTask: Task<Void, Never>?
    private let standardCadencePolicy = LiveInsightCadencePolicy(
        minimumInterval: 60,
        minimumSegmentDelta: 4,
        maximumInterval: 120
    )
    private let meddpiccCadencePolicy = LiveInsightCadencePolicy(
        minimumInterval: 90,
        minimumSegmentDelta: 8,
        maximumInterval: 180
    )
    private let questionsCadencePolicy = LiveInsightCadencePolicy(
        minimumInterval: 60,
        minimumSegmentDelta: 6,
        maximumInterval: 120
    )
    private let templateCadencePolicy = LiveInsightCadencePolicy(
        minimumInterval: 90,
        minimumSegmentDelta: 8,
        maximumInterval: 180
    )
    private let warmupInsightsRetryInterval: TimeInterval = 30
    /// Server or network failures back live insights off instead of retrying on the next
    /// 5 s tick: one phone sent 784 failing requests during the 2026-10-03 OpenAI outage.
    private var liveInsightsFailureStreak = 0
    private var liveInsightsBackoffUntil: Date?

    /// 15 s after the first failure, doubling to a 5 min cap.
    nonisolated static func liveInsightsBackoff(afterFailures streak: Int) -> TimeInterval {
        guard streak > 0 else { return 0 }
        return min(300, 15 * pow(2, Double(streak - 1)))
    }

    private var isLiveInsightsBackedOff: Bool {
        guard let until = liveInsightsBackoffUntil else { return false }
        return Date() < until
    }

    private func registerLiveInsightsFailure() {
        liveInsightsFailureStreak += 1
        let delay = Self.liveInsightsBackoff(afterFailures: liveInsightsFailureStreak)
        liveInsightsBackoffUntil = Date().addingTimeInterval(delay)
        DebugLogger.shared.log(.app, "Live insights backoff: \(Int(delay))s after \(liveInsightsFailureStreak) failure(s)")
    }

    private func registerLiveInsightsSuccess() {
        liveInsightsFailureStreak = 0
        liveInsightsBackoffUntil = nil
    }
    private let meddpiccCadenceStagger: TimeInterval = 15
    private let questionsCadenceStagger: TimeInterval = 22
    private let templateCadenceStagger: TimeInterval = 30
    
    // MARK: - App Mode (persisted)
    /// Raw storage — use `appMode` computed property for type-safe access.
    @AppStorage("appMode") var appModeRaw: String = AppMode.managed.rawValue {
        didSet {
            if appModeRaw != AppMode.managed.rawValue { diagnosticsQueue.clear() }
            meetingFolders.selectOwner(appModeRaw == AppMode.managed.rawValue ? clientAuthStatus.accountID : nil)
            folderUndo = []; folderFilterID = nil; showUnfiledMeetings = false
        }
    }
    @AppStorage("hasCompletedOnboarding") var hasCompletedOnboarding: Bool = false
    @AppStorage("hasAcceptedTerms") private var legacyHasAcceptedTerms: Bool = false
    @AppStorage("acceptedTermsVersion") private var acceptedTermsVersion: Int = 0
    /// The disclosure version the person answered "not now" to. The first screen steps aside
    /// once the current version has been answered either way; a record attempt asks again.
    @AppStorage("declinedTermsVersion") private var declinedTermsVersion: Int = 0
    /// 2 (3.3.0): the first screen now names Deepgram and OpenAI, says what each receives, and
    /// asks for permission before anything is sent. Everyone sees it once.
    /// Exposed so a test can pin it: bumping it re-asks everyone, which is deliberate or wrong.
    nonisolated static let currentTermsVersion = 2
    /// Set when a recording is attempted without permission; the main view presents the
    /// disclosure as a sheet so the person can allow it at that moment.
    @Published var showThirdPartyAIConsent = false

    /// Permission to send meeting audio and text to Deepgram and OpenAI (App Review 5.1.2(i)).
    /// Gates every recording start and every network insight.
    var hasAcceptedTerms: Bool {
        get { acceptedTermsVersion >= Self.currentTermsVersion }
        set {
            if newValue {
                acceptedTermsVersion = Self.currentTermsVersion
                legacyHasAcceptedTerms = true
                declinedTermsVersion = 0
            } else {
                acceptedTermsVersion = 0
                legacyHasAcceptedTerms = false
            }
        }
    }

    /// True once the current disclosure has been answered either way, so the first screen
    /// steps aside. Only `hasAcceptedTerms` lets anything be sent.
    var hasAnsweredThirdPartyAIConsent: Bool {
        Self.thirdPartyAIConsentAnswered(
            acceptedVersion: acceptedTermsVersion,
            declinedVersion: declinedTermsVersion,
            currentVersion: Self.currentTermsVersion
        )
    }

    nonisolated static func thirdPartyAIConsentAnswered(acceptedVersion: Int, declinedVersion: Int, currentVersion: Int) -> Bool {
        acceptedVersion >= currentVersion || declinedVersion >= currentVersion
    }

    /// Allow or withdraw permission for Deepgram and OpenAI. Withdrawing records the current
    /// version as declined so the first screen does not come back at the next launch; the
    /// person is asked again when they try to record, and can change it in Settings, Privacy.
    func setThirdPartyAIConsent(_ allowed: Bool) {
        hasAcceptedTerms = allowed
        if !allowed {
            declinedTermsVersion = Self.currentTermsVersion
        }
        #if os(iOS)
        // A watch recording that waited for this answer resumes once, through the worker.
        if allowed { WatchImportService.shared.kick() }
        #endif
        DebugLogger.shared.log(.app, allowed ? "Deepgram and OpenAI: allowed" : "Deepgram and OpenAI: not allowed, nothing is sent")
    }
    
    /// Type-safe app mode. Changing this is a pure routing toggle — doesn't reset anything.
    var appMode: AppMode {
        get { AppMode(rawValue: appModeRaw) ?? .managed }
        set { appModeRaw = newValue.rawValue; refreshCloudSyncState() }
    }
    
    // MARK: - Markdown Auto-Export (macOS only)
    #if os(macOS)
    @AppStorage("autoExportMarkdown") var autoExportMarkdown: Bool = false
    @AppStorage("markdownExportFolderPath") var markdownExportFolderPath: String = ""
    @AppStorage("markdownExportBookmark") var markdownExportBookmarkData: Data = Data()
    @AppStorage("generateAgentsMd") var generateAgentsMd: Bool = false
    /// Last markdown filename written per meeting, so a re-export after an AI title change
    /// removes the stale file instead of leaving two exports for one meeting. In-memory only.
    var lastExportedMarkdownFilenames: [UUID: String] = [:]
    /// Why the last markdown export failed, or nil after a success. Drives the Settings
    /// status line and the Home card. Field report 2026-10-05: a chosen folder that no
    /// longer existed lost every meeting silently.
    @Published private(set) var markdownExportIssue: String?
    @Published private(set) var lastMarkdownExport: (filename: String, at: Date)?
    @Published var isMarkdownExportIssueCardDismissed = false
    #endif

    // MARK: - Update Check
    @Published var availableUpdate: MinitiAPIService.VersionInfo?
    @Published var requiresForceUpdate = false
    
    // MARK: - Managed Mode State
    let meetingOwnership = MeetingOwnershipController()
    var meetingAccountCopies: MeetingAccountCopies?
    var meetingOwnershipRefreshTask: Task<Void, Never>?
    var meetingOwnershipRefreshIdentity: MeetingOwnershipRequestIdentity?
    /// Injected only by isolated AppState tests; the real test host never calls the network.
    var meetingOwnershipManifestForTesting: (() async throws -> CloudManifest)?
    @Published var accountConnectionStates: [AccountIntegrationProvider: AccountConnectionState] = [:]
    var integrationEpochs: [AccountIntegrationProvider: UUID] = [:]
    var integrationAccountID: String? = UserDefaults.standard.string(forKey: "integrations.cacheAccountID")
    var integrationCredentialGeneration: Int?
    var integrationCompletionWaiting = false
    @Published var usageInfo: MinitiAPIService.UsageInfo? {
        didSet {
            refreshMeetingOwnership()
            reconcileIntegrationIdentity()
            if accountConnectionsEnabled, !Self.isRunningUnderXCTest, !ScreenshotMode.isActive {
                Task { for provider in AccountIntegrationProvider.allCases { await refreshAccountConnections(provider, refreshCalendar: false, refreshCalendarIfChanged: true) } }
            }
            refreshCloudSyncState()
            #if os(iOS)
            if (usageInfo?.minutesRemaining ?? 0) > (oldValue?.minutesRemaining ?? 0), !Self.isRunningUnderXCTest {
                WatchImportService.shared.kick()
            }
            #endif
        }
    }
    // Device-bound authorization (managed mode). The account is an anonymous recovery key;
    // see Miniti/Services/ClientAuth.swift. Screenshot mode fakes an enrolled state.
    @Published var clientAuthStatus: ClientAuthStatus = ClientAuthManager.shared.status
    /// The manager behind every account action below. Tests inject one wired to a stub so
    /// the real actions (attach, restore, join, sign out) are exercised end to end.
    var clientAuthManager: ClientAuthManager = ClientAuthManager.shared {
        didSet { enrollmentCoordinator = makeEnrollmentCoordinator() }
    }
    @Published var isEnrollingManagedDevice = false
    @Published var managedEnrollmentError: String?
    /// Show the "save your recovery key" nudge: enrolled, key never acknowledged, not snoozed this launch.
    /// The Home "Keep access to your account" card (B6a). Decided by `accessCardVisible`.
    @Published private(set) var showAccessCard = false
    let homeSetupState = HomeSetupState()
    var homeSetupHidden: Bool {
        get { homeSetupState.hidden }
        set {
            let wasSetup = homeSetupState.mainContent == .setup
            homeSetupState.hidden = newValue
            if !newValue { homeSetupState.mainContent = .setup }
            else if wasSetup {
                #if os(iOS)
                homeSetupState.mainContent = isGoogleCalendarConnected ? .calendar : (homeSetupState.statsHidden ? .none : .stats)
                #else
                homeSetupState.mainContent = homeSetupState.statsHidden ? .none : .stats
                #endif
            }
        }
    }
    var homeSetupDismissed: Bool {
        get { homeSetupState.dismissed }
        set { homeSetupState.dismissed = newValue }
    }
    var homeSetupSkippedSteps: String {
        get { homeSetupState.skippedSteps }
        set { homeSetupState.skippedSteps = newValue }
    }
    var homeSetupAudioReviewed: Bool {
        get { homeSetupState.audioReviewed }
        set { homeSetupState.audioReviewed = newValue }
    }
    var homeSetupMicrophonePermission: AVAuthorizationStatus? {
        get { homeSetupState.microphonePermission }
        set { homeSetupState.microphonePermission = newValue }
    }
    var homeSetupMicrophonePermissionTask: Task<Void, Never>? { homeSetupState.refreshTask }
    /// The account's email as last loaded (B6a). `.loading` until the first answer; a failed
    /// load is `.unavailable`, never "no email".
    @Published var accountEmailState: AccountEmailState = .loading {
        didSet { refreshAccessCard() }
    }
    /// Bumped whenever the enrolled account changes (sign in, switch, sign out, revoke); a
    /// response captured under an older generation is dropped.
    private(set) var accountGeneration = 0
    /// Bumped by every email read and mutation; only the latest read may apply.
    var accountEmailSequence = 0
    /// The end date `scheduleCompEndRefresh` is waiting for, and its timer.
    var compEndRefreshDate: Date?
    var compEndRefreshTask: Task<Void, Never>?
    /// Sends account cloud switch writes one at a time, in order (`pushCloudAccountFlag`).
    let cloudFlagWriter = AccountCloudSwitchWriter()
    var accountEmailLastLoaded: Date?
    var accountEmailInFlight = false
    /// One coalesced refresh waiting for the in-flight read or mutation to finish (F2).
    var accountEmailPending: AccountEmailRefreshRequest?
    /// Mutations are serialized from this client; reads wait while one runs (F1).
    var accountEmailMutationInFlight = false
    var accountEmailMutationTask: Task<Void, Never>?
    /// One consumable navigation request for the iOS Settings (F4): destination and target.
    @Published var settingsNavigationRequest: SettingsNavigationRequest?
    /// The account id the generation currently belongs to.
    private var accountEmailAnchorID: String?
    /// The manager's credential generation last seen by `refreshClientAuthStatus` (R3).
    private var lastSeenCredentialGeneration = -1
    @Published private(set) var managedDevices: [ClientAuthDevice] = []
    @Published private(set) var managedDevicesError: String?
    /// Set when the on-disk meeting store could not be opened at launch (roadmap P0.2).
    /// Settings uses it to disable export/import; the recovery screen owns the rest.
    @Published private(set) var persistentStoreFailure: PersistentStoreOpenFailure?
    /// The most recent save or load that did not persist (roadmap P0.3). Rendered once at the
    /// app root by `PersistenceIssueBanner`; cleared by dismiss, a successful retry, or the
    /// next successful commit of the same operation. See `AppState+Persistence.swift`.
    @Published private(set) var persistenceIssue: PersistenceIssue?
    /// Re-runs the failed commit. Nil when the operation is not safely repeatable.
    var persistenceRetryAction: (() -> Void)?
    /// Seams so tests can inject failures. Production keeps the plain SwiftData calls.
    var persistenceSaveHandler: (ModelContext) throws -> Void = { try $0.save() }
    var persistenceFetchHandler: (ModelContext, FetchDescriptor<Meeting>) throws -> [Meeting] = { try $0.fetch($1) }
    /// Sees every diagnostics event before the share/mode guards; tests assert through it.
    var diagnosticEventObserver: ((String, [String: String]) -> Void)?
    /// The enrollment policy lives in `ManagedEnrollmentCoordinator` (ClientAuth.swift); this
    /// object keeps the guards that need the host and the published mirrors it updates.
    private lazy var enrollmentCoordinator = makeEnrollmentCoordinator()
    private func makeEnrollmentCoordinator() -> ManagedEnrollmentCoordinator {
        ManagedEnrollmentCoordinator(
        manager: clientAuthManager,
        hooks: .init(
            deviceIDIsSessionOnly: { DeviceIdentifier.isUsingSessionOnlyID },
            deviceLabel: { Self.managedDeviceLabel },
            statusIsEnrolled: { [weak self] in self?.clientAuthStatus.isEnrolled ?? false },
            setEnrolling: { [weak self] in self?.isEnrollingManagedDevice = $0 },
            setError: { [weak self] in self?.managedEnrollmentError = $0 },
            refreshStatus: { [weak self] in self?.refreshClientAuthStatus() },
            event: { [weak self] name, level, details in self?.enqueueDiagnosticEvent(name, category: .app, level: level, details: details) },
            log: { DebugLogger.shared.log(.app, $0) },
            policyRefusal: { [weak self] in self?.consumeAccountPolicyRefusal($0) }
        )
    )
    }
    @Published var isLoadingUsage = false
    @Published var managedSessionError: String?
    @Published var isDeviceDisabled = false
    #if os(iOS)
    /// StoreKit reports an active App Store subscription on this Apple ID. It grants nothing
    /// (3.11.0): Pro, the limit and the plan come from the server alone. Its one job is knowing
    /// there is a subscription the server may not have credited to this account yet, so it is
    /// sent again after an account change (`noteAppleSignIn`).
    @Published var hasActiveAppStoreSubscription = false
    /// Where the App Store subscription stands with the server for this sign-in. Never Pro by
    /// itself: see `AppleEntitlementSync`.
    @Published private(set) var appleEntitlementSync = AppleEntitlementSync()
    private var appleVerifyTasks: [AppleEntitlementSync.Work: Task<AppleEntitlementSync.State?, Never>] = [:]
    private var appleSignInSeen: AppleEntitlementSync.SignIn?
    /// The wait between verify attempts. Tests replace it so three attempts take no time.
    var appleVerifyPause: @MainActor (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
    #endif
    private var currentSessionId: String?
    private var managedDeepgramAccessToken: String?
    private var managedDeepgramTokenExpiresAt: Date?
    private var managedDeepgramTokenType: String = "Bearer"
    private var managedSessionStartRecordedDuration: TimeInterval?
    
    /// Refresh managed JWTs this far before `expires_at` so reconnects don't race expiry.
    nonisolated static let managedDeepgramTokenRefreshSkew: TimeInterval = 60
    
    /// Whether a stored managed Deepgram JWT is still usable for a new WebSocket handshake.
    nonisolated static func isManagedDeepgramCredentialFresh(
        token: String?,
        expiresAt: Date?,
        now: Date = Date(),
        skew: TimeInterval = managedDeepgramTokenRefreshSkew
    ) -> Bool {
        guard let token, !token.isEmpty, let expiresAt else { return false }
        return now < expiresAt.addingTimeInterval(-skew)
    }
    
    private var hasFreshManagedDeepgramCredential: Bool {
        Self.isManagedDeepgramCredentialFresh(
            token: managedDeepgramAccessToken,
            expiresAt: managedDeepgramTokenExpiresAt
        )
    }
    
    /// Whether managed mode is at its limit. The server's answer only (3.11.0): a local App
    /// Store subscription does not lift it.
    var isLimitReached: Bool {
        guard appMode == .managed else { return false }
        return usageInfo?.isLimitReached ?? false
    }
    
    /// Whether the server says this device is Pro, on every platform (3.11.0).
    var isPro: Bool {
        usageInfo?.isPro ?? false
    }

    #if DEBUG
    /// Screenshot mode: the seeded live meeting already "received" every kind of insight,
    /// so the first-response warm-up placeholders must not render above the content.
    func markAllInsightsReceivedForScreenshots() {
        standardSuccessCount = 2
        meddpiccSuccessCount = 2
        questionsSuccessCount = 2
        templateSuccessCount = 2
    }
    #endif

    /// True after first non-degraded standard insights response (for warmup placeholder).
    var hasReceivedStandardInsights: Bool { standardSuccessCount > 0 }
    /// True after first non-degraded MEDDPICC insights response (for warmup placeholder).
    var hasReceivedMeddpiccInsights: Bool { meddpiccSuccessCount > 0 }
    var hasReceivedQuestionsInsights: Bool { questionsSuccessCount > 0 }
    var hasReceivedDocsInsights: Bool { docsSuccessCount > 0 }
    var hasReceivedTemplateInsights: Bool { templateSuccessCount > 0 }

    /// The template the Templates view uses for new meetings (and the live one when set).
    var selectedInsightTemplate: InsightTemplate {
        insightTemplate(id: insightTemplateID)
            ?? InsightTemplate.builtIn(id: InsightTemplate.defaultID)
            ?? InsightTemplate.builtIn[0]
    }

    /// The template attached to the live meeting, falling back to the selected default.
    var liveTemplate: InsightTemplate {
        insightTemplate(id: liveTemplateID) ?? selectedInsightTemplate
    }

    /// Built-in first, then the person's own (roadmap P2.1).
    func insightTemplate(id: String?) -> InsightTemplate? {
        guard let id else { return nil }
        return InsightTemplate.builtIn(id: id) ?? customInsightTemplates.first { $0.id == id }
    }

    /// What the Templates submenu lists.
    var availableInsightTemplates: [InsightTemplate] {
        InsightTemplate.builtIn + customInsightTemplates
    }

    // MARK: Custom templates

    /// Add or replace one of the person's templates and persist the list.
    func saveCustomInsightTemplate(_ template: InsightTemplate) {
        guard template.isCustom else { return }
        if let index = customInsightTemplates.firstIndex(where: { $0.id == template.id }) {
            customInsightTemplates[index] = template
        } else {
            customInsightTemplates.append(template)
        }
        CustomInsightTemplates.save(customInsightTemplates)
        DebugLogger.shared.log(.app, "Custom template saved: sections=\(template.sections.count)")
        if liveTemplateID == template.id { liveTemplateSections = liveTemplateSections.filter { section in template.sections.contains { $0.key == section.key } } }
    }

    /// Delete one of the person's templates. Meetings that used it keep their own copy.
    func deleteCustomInsightTemplate(id: String) {
        customInsightTemplates.removeAll { $0.id == id }
        CustomInsightTemplates.save(customInsightTemplates)
        if insightTemplateID == id { insightTemplateID = InsightTemplate.defaultID }
        if liveTemplateID == id { liveTemplateID = nil }
        DebugLogger.shared.log(.app, "Custom template deleted")
    }

    @discardableResult
    func duplicateInsightTemplate(_ template: InsightTemplate) -> InsightTemplate {
        let copy = CustomInsightTemplates.duplicate(template)
        saveCustomInsightTemplate(copy)
        return copy
    }

    /// Re-read the stored list; screenshot mode installs its seeded template after init.
    func reloadCustomInsightTemplates() {
        customInsightTemplates = CustomInsightTemplates.load()
    }

    var canAddCustomInsightTemplate: Bool {
        customInsightTemplates.count < InsightTemplate.maxCustomTemplates
    }

    /// Fill `template` from a saved meeting's transcript without touching the meeting. Used by
    /// the editor's preview so people see what a template produces before using it live.
    func previewInsightTemplate(_ template: InsightTemplate, using meeting: Meeting) async throws -> [String: String] {
        let transcript = meeting.fullTranscript
        let language = meeting.language
        guard !transcript.isEmpty else { return [:] }
        let model = OpenAIModel.gpt54Mini
        if appMode == .managed, minitiAPIService != nil {
            let response = try await generateManagedInsightsWithRetry(
                deviceId: DeviceIdentifier.getOrCreateDeviceId(), transcript: transcript,
                existingSummary: nil, existingTitle: nil,
                mode: InsightsMode.template.rawValue, model: model.rawValue,
                language: language, template: template
            )
            return response.toLiveInsights(template: template).templateSections
        }
        guard let insightsService, !openaiApiKey.isEmpty else {
            throw MinitiAPIService.ServiceError.serverError("add an OpenAI key in Settings → Account to preview templates")
        }
        return try await insightsService.generateLiveInsights(
            transcript: transcript, existingSummary: nil, existingTitle: nil,
            mode: .template, model: model, apiKey: openaiApiKey, language: language, template: template
        ).templateSections
    }

    /// Draft a template from a description: managed through `/api/insights`, BYOK straight to
    /// OpenAI. The editor shows the result for editing; nothing is saved here.
    func draftInsightTemplate(from description: String) async throws -> InsightTemplateDraft {
        let model = OpenAIModel.gpt6Luna
        let revision = languageRequestRevision
        let language = meetingLanguage
        let result: InsightTemplateDraft
        if appMode == .managed, let minitiAPIService {
            result = try await minitiAPIService.draftInsightTemplate(
                deviceId: DeviceIdentifier.getOrCreateDeviceId(), description: description,
                model: model.rawValue, language: language
            )
        } else {
            guard let insightsService, !openaiApiKey.isEmpty else {
                throw MinitiAPIService.ServiceError.serverError("add an OpenAI key in Settings → Account to draft templates")
            }
            result = try await insightsService.draftInsightTemplate(
                description: description, model: model, apiKey: openaiApiKey, language: language
            )
        }
        guard revision == languageRequestRevision, !Task.isCancelled else { throw CancellationError() }
        return result
    }

    var hasLiveTemplateContent: Bool {
        !liveTemplate.orderedSections(from: liveTemplateSections).isEmpty
    }

    /// Core views are always available. Specialist views become active only after a person
    /// explicitly chooses them; configuring a Docs MCP also opts Playbook in automatically.
    var enabledInsightModes: [InsightsMode] {
        InsightsMode.coreModes + InsightsMode.specialistModes.filter(isInsightModeEnabled)
    }

    func isInsightModeEnabled(_ mode: InsightsMode) -> Bool {
        switch mode {
        case .standard, .training, .questions:
            return true
        case .meddpicc:
            return salesInsightsEnabled
        case .docs:
            return playbookInsightsEnabled
        case .template:
            return templateInsightsEnabled
        }
    }

    func setInsightModeEnabled(_ mode: InsightsMode, enabled: Bool) {
        switch mode {
        case .standard, .training, .questions:
            return
        case .meddpicc:
            salesInsightsEnabled = enabled
        case .docs:
            playbookInsightsEnabled = enabled
        case .template:
            templateInsightsEnabled = enabled
            if enabled, liveTemplateID == nil, currentMeeting != nil {
                liveTemplateID = selectedInsightTemplate.id
            }
        }

        if !enabled, insightsMode == mode {
            insightsMode = .standard
        }
        if !enabled, rememberedSpecialistMode == mode {
            rememberedSpecialistMode = nil
        }
    }

    /// Docs topics can be looked up from live segments or the persisted transcript,
    /// so a stopped meeting with no live segments can still be looked up.
    var canLookupDocs: Bool {
        guard let meeting = currentMeeting else { return false }
        return !liveSegments.isEmpty || !meeting.fullTranscript.isEmpty
    }

    /// Whether topics should be auto-looked-up as they appear. BYOK pays its own
    /// MCP + LLM (and never hits our backend), so it gets auto alongside Pro;
    /// managed-free looks topics up manually against a metered monthly quota.
    var canAutoLookupDocs: Bool {
        validatedDocsMCPURL != nil && (isPro || appMode == .byok)
    }

    /// Remaining metered docs lookups this period for managed-free users, or nil
    /// when unmetered (Pro, BYOK, or backend hasn't reported a cap yet).
    var docsLookupsRemaining: Int? {
        guard appMode == .managed, !isPro else { return nil }
        return usageInfo?.docsLookupsRemaining
    }

    /// True when a managed-free user has exhausted their monthly docs lookups.
    var docsLookupQuotaReached: Bool {
        (docsLookupsRemaining ?? Int.max) <= 0
    }

    /// Trimmed docs MCP URL when valid https; otherwise nil (feature off).
    var validatedDocsMCPURL: String? {
        let trimmed = docsMCPURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (try? DocsMCPService.validateMCPURL(trimmed))?.absoluteString
    }

    /// Whether managed subscription state is still being resolved.
    var shouldShowManagedSubscriptionPlaceholder: Bool {
        appMode == .managed && usageInfo == nil && isLoadingUsage
    }
    
    /// Managed mode minutes limit displayed in UI.
    var displayMinutesLimit: Double {
        guard appMode == .managed else { return 0 }
        if let serverLimit = usageInfo?.minutesLimit {
            return serverLimit
        }
        return isPro ? 5000 : 500
    }
    
    /// Managed mode minutes used displayed in UI.
    var displayMinutesUsed: Double {
        usageInfo?.minutesUsed ?? 0
    }
    
    /// Managed mode minutes remaining displayed in UI.
    var displayMinutesRemaining: Double {
        max(0, displayMinutesLimit - displayMinutesUsed)
    }
    
    /// Managed mode usage bar value displayed in UI.
    var displayUsagePercentage: Double {
        guard displayMinutesLimit > 0 else { return 0 }
        return min(1.0, displayMinutesUsed / displayMinutesLimit)
    }
    
    /// Managed mode compact remaining-time string used in UI.
    var formattedDisplayRemaining: String {
        let rounded = Int(displayMinutesRemaining.rounded())
        if rounded >= 60 {
            let hours = rounded / 60
            let mins = rounded % 60
            return "\(hours)h \(mins)m"
        }
        return "\(rounded)m"
    }
    
    var recordingUnavailableReason: String? {
        #if os(macOS)
        if audioCaptureService?.requiresRestart == true { return AudioHardwareExecutor.Failure.unresponsive.localizedDescription }
        #endif
        return nil
    }

    @discardableResult
    private func checkCaptureAvailable() -> Bool {
        guard let message = recordingUnavailableReason else { return true }
        recordingErrorMessage = message
        if !isRecording {
            isStartingMeeting = false; isResumingRecording = false
            closeUnusedManagedSession()
        }
        return false
    }

    /// Whether the app can start recording right now.
    var canStartRecording: Bool {
        guard recordingUnavailableReason == nil, !accountTransitionInFlight, !managedStartInFlight, !isFinalizingMeeting else { return false }
        switch appMode {
        case .byok:
            return !deepgramApiKey.isEmpty || willTranscribeOnDevice
        case .managed:
            // A private meeting uses no minutes and asks the backend for nothing.
            return !isDeviceDisabled && (!isLimitReached || privateModeEnabled)
        }
    }
    
    // MARK: - Services
    var audioCaptureService: AudioCaptureService?
    var deepgramService: DeepgramService?
    var insightsService: InsightsService?
    var minitiAPIService: MinitiAPIService?
    #if os(iOS)
    var storeKitService: AppStoreSubscriptionService?
    #endif
    
    // MARK: - Settings (persisted via @AppStorage)
    @AppStorage("deepgramApiKey") var deepgramApiKey: String = "" {
        didSet { updateLogRedaction() }
    }
    @AppStorage("openaiApiKey") var openaiApiKey: String = "" {
        didSet { updateLogRedaction() }
    }
    @AppStorage("captureSystemAudio") var captureSystemAudio: Bool = true
    @AppStorage("captureMicrophone") var captureMicrophone: Bool = true
    @AppStorage("defaultLanguage") var defaultLanguage: String = TranscriptionLanguage.english.rawValue {
        didSet {
            if currentMeeting == nil, transcriptionModeRaw == nil { meetingLanguage = defaultLanguage }
        }
    }
    @Published var meetingLanguage: String = TranscriptionLanguage.english.rawValue
    @Published var transcriptionModeRaw: String?
    var automaticTranscription: Bool {
        transcriptionModeRaw == "automatic" || (transcriptionModeRaw == nil && canUseAutomaticTranscription)
    }

    /// Resolve the new-call default once, before granting or sending audio. Existing
    /// calls and explicit choices never change when capability/settings refresh.
    private func resolveDefaultTranscriptionMode() {
        guard transcriptionModeRaw == nil else { return }
        transcriptionModeRaw = canUseAutomaticTranscription ? "automatic" : "fixed"
        currentMeeting?.transcriptionModeRaw = transcriptionModeRaw
    }
    var transcriptionLanguageSelection: String { automaticTranscription ? "multi" : meetingLanguage }
    var canUseAutomaticTranscription: Bool {
        !onDeviceTranscriptionEnabled && !sessionTranscribesOnDevice
            && (appMode == .byok || usageInfo?.transcriptionLanguagePolicy == 1)
    }
    @Published private(set) var pendingTranscriptionLanguage: String?
    @Published private(set) var languageChangeStatus: String?
    private var transcriptionHandoffActive = false
    private var audioMeetingClockOrigin: TimeInterval = 0
    @Published private(set) var languageTroubleSuggested = false
    private var languageTrouble = LanguageTroubleEvidence()
    func dismissLanguageTrouble() {
        languageTrouble.dismissed = true
        languageTroubleSuggested = false
    }
    private var languageRequestRevision: UInt64 = 0
    private var localLanguageResumeRequired = false

    var canCancelLanguageChange: Bool { pendingTranscriptionLanguage != nil && !transcriptionHandoffActive }
    var canChangeTranscriptionLanguage: Bool { !isStartingMeeting && !isResumingRecording && !managedStartInFlight && !isFinalizingMeeting && deepgramReconnectTask == nil }

    func requestTranscriptionLanguage(_ language: String) {
        guard language == "multi" || TranscriptionLanguage(rawValue: language) != nil,
              canChangeTranscriptionLanguage, language != transcriptionLanguageSelection || transcriptionModeRaw == nil else { return }
        if language == "multi", !canUseAutomaticTranscription {
            recordingErrorMessage = "Automatic needs supported cloud transcription. Choose a language to continue."
            return
        }
        let retainsLocalRoute = sessionTranscribesOnDevice || (currentMeeting != nil && recordingSpeakerTranscribesOnDevice)
        if retainsLocalRoute, OnDeviceTranscriptionSupport.tier(forCode: language) == .cloudOnly {
            recordingErrorMessage = "That language is not available on this device. The current language is still active."
            return
        }
        if !isRecording {
            localLanguageResumeRequired = retainsLocalRoute
            applyTranscriptionLanguage(language)
            saveCurrentMeetingIfNeeded()
            return
        }
        pendingTranscriptionLanguage = language
        languageChangeStatus = "Preparing language…"
        scheduleDeepgramReconnect(reason: "language change", finishPendingFirst: true, requestedLanguage: language)
    }

    private func applyTranscriptionLanguage(_ language: String) {
        guard language != transcriptionLanguageSelection || transcriptionModeRaw == nil else { return }
        languageRequestRevision &+= 1
        languageTrouble.resetEvidence()
        languageTroubleSuggested = false
        activeInvestigationTask?.cancel()
        investigationRequestID = nil
        isGeneratingInvestigation = false
        transcriptionModeRaw = language == "multi" ? "automatic" : "fixed"
        if language != "multi" { meetingLanguage = language }
        currentMeeting?.language = meetingLanguage
        currentMeeting?.transcriptionModeRaw = transcriptionModeRaw
    }

    func cancelLanguagePreparation() {
        guard pendingTranscriptionLanguage != nil, !transcriptionHandoffActive else { return }
        deepgramReconnectTask?.cancel(); deepgramReconnectTask = nil
        deepgramReconnectGeneration += 1
        pendingTranscriptionLanguage = nil; languageChangeStatus = nil
        if sessionTranscribesOnDevice { onDeviceTranscription.retainPreparedFamily(languageCode: meetingLanguage) }
        updateAudioRecoveryState()
    }

    /// On by default in managed mode (2.8.0). Structured reliability events only; the
    /// backend stores a bounded window and nothing here carries transcript or audio.
    /// A person who switched it off keeps it off: the default applies only to an unset key.
    @AppStorage("shareDiagnostics") var shareDiagnostics: Bool = true {
        didSet {
            if !shareDiagnostics {
                diagnosticsQueue.clear()
                hardwareSnapshotAdmission = HardwareSnapshotAdmission()
            } else {
                Task { await flushClientEvents(trigger: "setting enabled") }
            }
        }
    }
    @AppStorage("webhookURL") var webhookURL: String = "" {
        didSet { updateLogRedaction() }
    }
    @AppStorage("salesInsightsEnabled") var salesInsightsEnabled: Bool = false
    @AppStorage("playbookInsightsEnabled") var playbookInsightsEnabled: Bool = false
    @AppStorage("templateInsightsEnabled") var templateInsightsEnabled: Bool = false
    /// Built-in template id used for new meetings once the Templates view is enabled.
    @AppStorage("insightTemplateID") var insightTemplateID: String = InsightTemplate.defaultID
    @AppStorage("docsMCPURL") var docsMCPURL: String = "" {
        didSet {
            if validatedDocsMCPURL != nil {
                playbookInsightsEnabled = true
            } else {
                setInsightModeEnabled(.docs, enabled: false)
            }
        }
    }
    @AppStorage("autoStopMinutes") var autoStopMinutes: Int = 5 {
        didSet { restartMeetingAutomationMonitoring() }
    }
    @AppStorage("smartMeetingsEnabled") var smartMeetingsEnabled: Bool = true {
        didSet {
            if !smartMeetingsEnabled {
                clearSmartMeetingPrompt()
                #if os(macOS)
                // A pending automatic-end countdown belongs to the feature being turned
                // off: cancel it and resume the recording rather than letting it finish.
                cancelEndingGrace(reason: .smartMeetingsDisabled)
                #endif
            }
            restartMeetingAutomationMonitoring()
            #if os(macOS)
            updateCallActivityMonitoringState()
            #endif
        }
    }
    @AppStorage("googleCalendarEnabled") var googleCalendarEnabled: Bool = false {
        didSet {
            guard googleCalendarEnabled != oldValue else { return }
            if googleCalendarEnabled {
                startCalendarRefreshTimer()
                startAutoStartMonitoring()
                if !Self.isRunningUnderXCTest || AccountUITestHarness.isActive {
                    Task { await refreshGoogleCalendarStatus() }
                }
            } else {
                stopCalendarRefreshTimer()
                stopAutoStartMonitoring()
            }
        }
    }
    @AppStorage("autoAttioSync") var autoAttioSync: Bool = false
    @AppStorage("autoTwentySync") var autoTwentySync: Bool = false
    @AppStorage("autoStartFromCalendar") var autoStartFromCalendar: Bool = false {
        didSet { restartMeetingAutomationMonitoring() }
    }
    @AppStorage("autoStopFromCalendar") var autoStopFromCalendar: Bool = false {
        didSet { restartMeetingAutomationMonitoring() }
    }
    #if os(macOS)
    /// Floating recording indicator visibility. Independent of Smart meetings and the menu
    /// bar item: hiding the strip must not disable lifecycle automation or vice versa.
    @AppStorage("showRecordingIndicator") var showRecordingIndicator: Bool = true
    #endif
    @AppStorage("notifyOnIncisiveQuestions") var notifyOnIncisiveQuestions: Bool = false
    @AppStorage("notifyOnMonologue") var notifyOnMonologue: Bool = false
    @AppStorage("notifyOnHighFillerRate") var notifyOnHighFillerRate: Bool = false
    /// Suggest enabling Sales (MEDDPICC) analysis when a live meeting sounds like a
    /// sales conversation. Default-on because it fires at most once per meeting and
    /// only while Sales analysis is off.
    @AppStorage("notifyOnSalesDetection") var notifyOnSalesDetection: Bool = true
    @AppStorage("notifyOnUpcomingMeeting") var notifyOnUpcomingMeeting: Bool = false
    @AppStorage("autoInferSpeakerNames") var autoInferSpeakerNames: Bool = true
    /// Separate speakers with the on-device Nemotron model instead of Deepgram's diarizer.
    /// Default off. When the model is loaded, new sessions open the Deepgram socket
    /// without the diarization add-on and take speaker numbers from the on-device timeline.
    @AppStorage("onDeviceSpeakerSeparation") var onDeviceSpeakerSeparationEnabled: Bool = false
    /// On-device diarization (Nemotron-3 via FluidAudio). Always constructed; does nothing
    /// until `onDeviceSpeakerSeparationEnabled` prepares its models.
    let onDeviceDiarization: OnDeviceDiarizationService
    enum SessionSpeakerState: String { case inactive, deepgram, onDevice = "on_device", unavailable }
    @Published private(set) var sessionSpeakerState: SessionSpeakerState = .inactive
    @Published private(set) var speakerRestoration = SpeakerRestoration()
    private var speakerRestorationDeadlineTask: Task<Void, Never>?
    private var recordingSpeakerTimeline: OnDeviceSpeakerTimeline?
    private var recordingSpeakerSessionID: UUID?
    private var recordingSpeakerTranscribesOnDevice = false
    private var recordingSpeakerSeparationRequested = false
    static let unavailableSpeakerName = "Unknown speaker"
    var speakerSeparationIssue: String? {
        guard recordingSpeakerSeparationRequested, sessionSpeakerState == .unavailable, isRecording || isFinalizingMeeting else { return nil }
        if speakerRestoration.phase == .pending { return "Restoring speaker separation. Recording continues." }
        if speakerRestoration.phase == .unconfirmed { return "Waiting for speech to confirm speaker separation. Recording continues." }
        return "Speaker separation is unavailable for this recording. Recording continues."
    }

    // Voice prints (3.2.0): see AppState+VoicePrints.swift and docs/archive/voice-prints-plan.md.
    @AppStorage("voicePrintSelfEnabled") var voicePrintSelfEnabled: Bool = false
    @AppStorage("voicePrintOthersEnabled") var voicePrintOthersEnabled: Bool = false
    let voicePrints = VoicePrintStore()
    let voicePrintEmbedder = VoicePrintEmbedderService()
    /// Live speaker ids named by a confident print this session; naming must not overwrite them.
    @Published var livePrintMatchedIDs: Set<String> = []
    @Published var liveSpeakerNameSuggestions: [String: String] = [:]
    /// Live speaker ids with a close-but-uncertain print, offered in the rename sheet.
    @Published var livePrintSuggestions: [String: VoicePrintSuggestion] = [:]
    var lastVoicePrintMatchAt: Date?
    /// Transcribe with the on-device Nemotron 3.5 recogniser instead of Deepgram. Default off
    /// (beta, 2.12.0). When the model for the meeting language is loaded, new sessions feed
    /// audio to it and open no Deepgram socket; managed mode then reports no minutes.
    @AppStorage("onDeviceTranscription") var onDeviceTranscriptionEnabled: Bool = false
    /// With the setting on but the model missing or still downloading when a recording
    /// starts: off (default) refuses the start with a message, on uses Deepgram for that
    /// meeting. Never consulted mid-meeting, so a local session can never silently upload.
    @AppStorage("onDeviceTranscriptionCloudFallback") var onDeviceTranscriptionCloudFallback: Bool = false
    /// On-device transcription (Nemotron 3.5 via FluidAudio). Always constructed; does nothing
    /// until `onDeviceTranscriptionEnabled` prepares a model family.
    let onDeviceTranscription = OnDeviceTranscriptionService()
    /// True while the current recording session transcribes on this device. Decided once per
    /// start; watchdog restarts within the meeting keep the same engine.
    @Published private(set) var sessionTranscribesOnDevice = false
    /// Private mode (2.12.0, macOS): transcription and speakers on this Mac, every cloud AI
    /// feature off (summaries, questions, Sales, templates, catch-up, speaker names, Jev,
    /// Playbook, investigations). One switch; `setPrivateMode` flips the underlying settings and
    /// restores them when it is turned off. Nothing about a meeting leaves the Mac while it is on.
    @AppStorage("privateMode") var privateModeEnabled: Bool = false

    /// The settings private mode overrides, kept so turning it off puts them back.
    struct PrivateModeRestore: Codable, Equatable {
        var onDeviceTranscription: Bool
        var onDeviceSpeakerSeparation: Bool
        var onDeviceTranscriptionCloudFallback: Bool
        var salesInsights: Bool
        var templateInsights: Bool
        var playbookInsights: Bool
        var autoInferSpeakerNames: Bool
        var notifyOnSalesDetection: Bool
        var jevClassifier: Bool
        /// Added in 3.0.0; nil in snapshots written by 2.12.x.
        var cloudSync: Bool?
    }
    static let privateModeRestoreKey = "privateMode.restore"

    /// Private mode needs the on-device engines, so it is macOS on Apple silicon for now.
    var privateModeAvailable: Bool {
        #if os(macOS)
        return OnDeviceTranscriptionService.isHardwareSupported
        #else
        return false
        #endif
    }

    /// Turn private mode on (snapshot the current choices, force the local ones, switch every
    /// cloud AI feature off) or off (restore the snapshot). Idempotent.
    /// Private mode cannot change while a recording is running, starting, resuming or being
    /// finalised (R1): the engine of a running session is chosen once at start and a switch
    /// would make Settings describe a route the session is not on. The person stops first.
    var privateModeLocked: Bool {
        isRecording || isStartingMeeting || isResumingRecording || isFinalizingMeeting
    }

    /// Returns false when the change was refused (unavailable, locked, or a no-op).
    @discardableResult
    func setPrivateMode(_ on: Bool, defaults: UserDefaults = .standard) -> Bool {
        if privateModeLocked, on != privateModeEnabled {
            DebugLogger.shared.log(.app, "Private mode change refused: a recording is \(isRecording ? "running" : isFinalizingMeeting ? "finalising" : "starting")")
            return false
        }
        if on {
            guard privateModeAvailable else { return false }
            if !privateModeEnabled {
                let snapshot = PrivateModeRestore(
                    onDeviceTranscription: onDeviceTranscriptionEnabled,
                    onDeviceSpeakerSeparation: onDeviceSpeakerSeparationEnabled,
                    onDeviceTranscriptionCloudFallback: onDeviceTranscriptionCloudFallback,
                    salesInsights: salesInsightsEnabled,
                    templateInsights: templateInsightsEnabled,
                    playbookInsights: playbookInsightsEnabled,
                    autoInferSpeakerNames: autoInferSpeakerNames,
                    notifyOnSalesDetection: notifyOnSalesDetection,
                    jevClassifier: jevClassifierEnabled,
                    cloudSync: cloudSyncEnabled
                )
                if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: Self.privateModeRestoreKey) }
            }
            privateModeEnabled = true
            onDeviceTranscriptionEnabled = true
            onDeviceSpeakerSeparationEnabled = true
            onDeviceTranscriptionCloudFallback = false
            salesInsightsEnabled = false
            templateInsightsEnabled = false
            playbookInsightsEnabled = false
            autoInferSpeakerNames = false
            notifyOnSalesDetection = false
            jevClassifierEnabled = false
            cloudSyncEnabled = false
            if insightsMode.isSpecialist { insightsMode = .standard }
            rememberedSpecialistMode = nil
            investigationSuggestion = nil
            DebugLogger.shared.log(.app, "Private mode on")
        } else {
            guard privateModeEnabled else { return false }
            privateModeEnabled = false
            if let data = defaults.data(forKey: Self.privateModeRestoreKey),
               let snapshot = try? JSONDecoder().decode(PrivateModeRestore.self, from: data) {
                onDeviceTranscriptionEnabled = snapshot.onDeviceTranscription
                onDeviceSpeakerSeparationEnabled = snapshot.onDeviceSpeakerSeparation
                onDeviceTranscriptionCloudFallback = snapshot.onDeviceTranscriptionCloudFallback
                salesInsightsEnabled = snapshot.salesInsights
                templateInsightsEnabled = snapshot.templateInsights
                playbookInsightsEnabled = snapshot.playbookInsights
                autoInferSpeakerNames = snapshot.autoInferSpeakerNames
                notifyOnSalesDetection = snapshot.notifyOnSalesDetection
                jevClassifierEnabled = snapshot.jevClassifier
                if let cloud = snapshot.cloudSync { cloudSyncEnabled = cloud }
                defaults.removeObject(forKey: Self.privateModeRestoreKey)
            }
            DebugLogger.shared.log(.app, "Private mode off")
        }
        refreshOnDeviceTranscriptionAvailability()
        refreshOnDeviceDiarizationAvailability()
        refreshCloudSyncState()
        return true
    }
    /// Webhooks and automatic CRM sends go through here: persisted, retried with backoff,
    /// visible in Settings (roadmap P1.2, 2.11.0).
    var deliveryOutbox = DeliveryOutbox(storeURL: AppState.isRunningUnderXCTest ? URL.temporaryDirectory.appendingPathComponent("miniti-test-outbox-\(UUID().uuidString).json") : DeliveryOutbox.defaultStoreURL())
    var savedAIRequests: [String: UUID] = [:]
    var stoppedFinalizationTasks: Set<UUID> = []
    var historyInsightActivity: UUID?
    var historyTopicsActivity: UUID?
    @Published var webhookResendError: String?
    /// Cloud sync (3.0.0): default off, Pro only, managed accounts only. The engine is always
    /// constructed; `AppState+CloudSync.swift` decides when it runs and wires it to the store.
    @AppStorage("cloudSyncEnabled") var cloudSyncEnabled: Bool = false
    let cloudSync = CloudSyncEngine()
    #if os(macOS)
    /// UID of the microphone to record from; empty means the system default. Set from the
    /// home mic menu or Settings → Recording. See `AudioCaptureService.preferredInputDeviceUID`.
    @AppStorage("preferredInputDeviceUID") var preferredInputDeviceUID: String = "" {
        didSet { audioCaptureService?.preferredInputDeviceUID = preferredInputDeviceUID }
    }
    /// Mirrors the capture service's device list and active device for the views.
    @Published private(set) var availableInputDevices: [AudioCaptureService.InputDevice] = []
    @Published private(set) var activeInputDeviceName: String?
    @Published private(set) var isUsingFallbackInputDevice = false
    #endif
    /// Managed-mode TypeSafe Jev classifier for attendee speaker naming and the sales
    /// nudge (docs/archive/jev-system-one-plan.md, slice 1). Default off: it sends bounded transcript
    /// windows to a third processor, so it is opt-in with copy that names the vendor.
    @AppStorage("jevClassifierEnabled") var jevClassifierEnabled: Bool = false
    /// Timestamp (TimeInterval since 1970) after which the calendar nudge card on the
    /// home screen should stop being hidden. 0 = never dismissed. `.infinity` (or any
    /// value > 10 years from now) = permanently dismissed via the `×` button.
    @AppStorage("calendarNudgeDismissedUntil") var calendarNudgeDismissedUntil: Double = 0

    private var notifiedQuestionIDs: Set<String> = []
    private var lastQuestionNotificationAt: Date?
    private static let questionNotificationMinInterval: TimeInterval = 120 // 2 minutes
    /// Cached local dictionary corrector. Rebuilt when corrections are saved.
    /// Nil when the store is empty so existing users pay nothing.
    private var transcriptCorrector: TranscriptCorrector? = TranscriptCorrector(
        corrections: PersonalDictionaryPreferences.currentCorrections()
    )
    #if os(macOS)
    /// Transient live guidance shown by the floating recording surface while Miniti is
    /// frontmost. When the app is behind another app (or the surface is disabled), the
    /// same guidance is delivered through Notification Center instead.
    @Published private(set) var recordingNudge: RecordingNudge?
    private(set) var recordingNudgeDismissTask: Task<Void, Never>?
    var recordingNudgeSleep: (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    nonisolated static let recordingNudgeDuration: TimeInterval = 10
    #endif

    // Real-time nudges (local, no LLM)
    private var lastMonologueNudgeAt: Date?
    private var lastFillerNudgeAt: Date?
    private var monologueNudgedForRun: Bool = false
    private var lastEvaluatedFinalSegmentID: UUID?
    /// Cached pre-tokenized filler phrases for the current meeting language.
    /// Rebuilt lazily when `meetingLanguage` changes or the meeting resets.
    private var cachedFillerTokensLanguage: String?
    private var cachedFillerTokens: [[String]] = []
    nonisolated private static let monologueNudgeMinInterval: TimeInterval = 180   // 3 minutes between monologue nudges
    nonisolated private static let fillerNudgeMinInterval: TimeInterval = 180       // 3 minutes between filler nudges
    nonisolated private static let monologueMinSeconds: TimeInterval = 60           // sustained for at least 60s of "You"
    nonisolated private static let monologueMinWords: Int = 180                     // and at least ~180 words
    nonisolated private static let fillerWindowSeconds: TimeInterval = 60           // rolling filler-rate window
    nonisolated private static let fillerNudgeMinFillersPerMinute: Double = 8       // threshold (you-only)
    nonisolated private static let fillerWindowMinYouWords: Int = 20                // don't nudge on a few words

    // Sales-conversation detection (local keyword heuristic, no LLM). Distinct signal
    // phrases accumulate across finalized segments; one suggestion per meeting at most.
    private var salesDetectionSignalsSeen: Set<String> = []
    private var salesDetectionNudgeFired = false
    nonisolated static let salesDetectionMinDistinctSignals = 3

    // Jev sales judgment (managed, opt-in). Constants are the eval's operating point;
    // rerun scripts/jev-eval in miniti-api before changing any of them or the question
    // version behind /api/classify.
    /// Ask every this many new final segments.
    nonisolated static let jevSalesTickSegments = 8
    /// State window: the most recent finals sent with each ask.
    nonisolated static let jevSalesWindowSegments = 40
    /// Raw Noul threshold per tick (v1-2026-09-21 question).
    nonisolated static let jevSalesThreshold = 0.7
    /// Consecutive ticks at or above the threshold before the nudge fires.
    nonisolated static let jevSalesConsecutiveTicks = 2
    /// Never ask more often than this, whatever the segment count does.
    nonisolated static let jevSalesMinInterval: TimeInterval = 20
    private var jevSalesScores: [Double] = []
    private var jevSalesLastTickSegmentCount = 0
    private var jevSalesLastRequestAt: Date?
    private var jevSalesRequestInFlight = false
    /// False after a classifier failure this meeting: the phrase heuristic takes over.
    private var jevSalesHealthy = true
    /// Deliberately commercial-only vocabulary: generic meeting words ("decision",
    /// "timeline") are excluded so ordinary planning meetings don't trigger this.
    nonisolated static let salesSignalPhrases: [String] = [
        "pricing", "price point", "budget", "contract", "procurement", "renewal",
        "discount", "quote", "proposal", "decision maker", "purchase order",
        "licensing", "per seat", "annual plan", "sales cycle", "close the deal"
    ]

    /// Which sales-signal phrases occur in `text` (case-insensitive, word-boundary
    /// tokens so "contract" doesn't match "contractor").
    nonisolated static func salesSignalMatches(in text: String) -> Set<String> {
        let tokens = TrainingMetrics.tokenize(text)
        guard !tokens.isEmpty else { return [] }
        var matches: Set<String> = []
        for phrase in salesSignalPhrases {
            let phraseTokens = TrainingMetrics.tokenize(phrase)
            guard !phraseTokens.isEmpty else { continue }
            if TrainingMetrics.countPhraseOccurrences(of: phraseTokens, in: tokens) > 0 {
                matches.insert(phrase)
            }
        }
        return matches
    }
    
    @Published var isGoogleCalendarConnected: Bool = false
    @Published var hasResolvedCalendarConnection = false
    @Published var googleCalendarEmail: String?
    @Published var upcomingEvents: [MinitiAPIService.CalendarEvent] = []
    /// Every non-cancelled event from the last calendar fetch, before the meeting
    /// filters. `upcomingEvents` is this list minus what the filters skip, so a
    /// filter change re-applies without another network call.
    private var fetchedCalendarEvents: [MinitiAPIService.CalendarEvent] = []
    /// Which calendar events count as meetings (Settings → Calendar → Meeting filters).
    @Published var calendarMeetingFilters = MinitiAPIService.CalendarMeetingFilterPreferences.load() {
        didSet {
            guard calendarMeetingFilters != oldValue else { return }
            calendarMeetingFilters.save()
            applyCalendarMeetingFilters()
        }
    }

    /// One row of the "next 7 days" preview in Settings.
    struct CalendarFilterPreviewRow: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date?
        let isAllDay: Bool
        let skipReason: MinitiAPIService.CalendarMeetingSkipReason?
    }
    private var associatingCalendarMetadata = false
    @Published var selectedCalendarEvent: MinitiAPIService.CalendarEvent? {
        didSet { if !associatingCalendarMetadata { applyLateCalendarCloudExclusion() } }
    }

    /// Storage rules are local to this installation and independent of calendar visibility.
    @Published var cloudExclusionRules: [String] = UserDefaults.standard.stringArray(forKey: "cloud.exclusionTitleRules") ?? [] {
        didSet { UserDefaults.standard.set(cloudExclusionRules, forKey: "cloud.exclusionTitleRules") }
    }
    @Published var meetingCloudFeedback: MeetingCloudFeedback?
    var activeMeetingCloudOverride: Bool?

    var upcomingMeetingEvents: [MinitiAPIService.CalendarEvent] {
        let now = Date()
        return upcomingEvents
            .filter { event in
                guard !event.isAllDay,
                      event.status.lowercased() != "cancelled",
                      let end = event.endDate else { return false }
                return end > now
            }
            .sorted {
                ($0.startDate ?? .distantFuture) < ($1.startDate ?? .distantFuture)
            }
    }

    var todayEvents: [MinitiAPIService.CalendarEvent] {
        let calendar = Calendar.current
        return upcomingMeetingEvents.filter { event in
            guard let start = event.startDate else { return false }
            return calendar.isDateInToday(start)
        }
    }

    var nextEvent: MinitiAPIService.CalendarEvent? {
        todayEvents.first
    }
    @Published var pendingAutoStartEvent: MinitiAPIService.CalendarEvent?
    @Published var autoStartCountdown: Int = 0
    /// True while auto-start holds `pendingAutoStartEvent` for its call to connect instead
    /// of counting down to the scheduled minute (macOS, events with a conference link).
    @Published var autoStartIsWaitingForCall = false
    /// Events whose "hasn't started, record anyway?" ask was already shown.
    private var autoStartNoShowPromptedEventIDs: Set<String> = []
    @Published var calendarEventEndedWhileRecording: Bool = false
    @Published private(set) var smartMeetingPrompt: SmartMeetingPrompt?
    private(set) var smartMeetingPromptToken = UUID().uuidString
    private var smartMeetingPromptRecordingID: UUID?
    private var pendingAssociationApp: ActiveCallApplication?
    private var pendingAssociationEvent: MinitiAPIService.CalendarEvent?
    private(set) var calendarRefreshTimer: Timer?
    private(set) var autoStartCheckTimer: Timer?
    /// Bounded retry for a launch-time (or wake-time) calendar status check that could not
    /// reach the backend. A thrown check is "unknown", never "disconnected": after a reboot
    /// the app often starts before the network does, and treating that as signed-out left
    /// people reconnecting Google Calendar by hand every morning (2026-09-25).
    private var calendarStatusRetryTask: Task<Void, Never>?
    private var calendarStatusRetryAttempt = 0
    private var lastCalendarStatusRecheckAt: Date?
    /// Set once the launch-time status check has returned, so an activation recheck
    /// cannot run a second check (and a second events fetch) during a normal cold start.
    private var calendarLaunchCheckCompleted = false
    private var autoStartCountdownTimer: Timer?
    private var dismissedAutoStartEventIDs: Set<String> = []
    /// One browser/tab open per calendar event for a given meeting start. Cleared with
    /// other per-meeting state so a later explicit rejoin (live header) can reopen.
    private var openedJoinLinkEventIDs: Set<String> = []
    /// Reminder tapped before the first calendar refresh of this launch; consumed once.
    private var pendingReminderJoinEventID: String?
    /// Test seam: when set, `openMeetingLink` uses this instead of the system browser.
    var testOpenURLHandler: ((URL) -> Bool)?
    /// Test seam for reminder "not now" routing.
    var testingDismissedAutoStartEventIDs: Set<String> { dismissedAutoStartEventIDs }
    private var smartMeetingSnoozedUntilByEventID: [String: Date] = [:]
    private var smartMeetingSuppressedUntil: Date?
    private var smartQuietEpisodePrompted = false

    // MARK: - Call lifecycle (macOS)
    #if os(macOS)
    private var callActivityMonitor: CallActivityMonitor?
    private(set) var callLifecycleEngine = CallLifecycleEngine()
    private(set) var latestCallSnapshot: CallActivitySnapshot?
    /// Reversible pre-finalization countdown after a strong call end. A deferred stop:
    /// while non-nil, sending is suspended, the Deepgram socket stays open on KeepAlive,
    /// and none of the finalization path has run. See the call-lifecycle plan §4.
    @Published private(set) var endingGrace: EndingGraceState?
    private var endingGraceTimer: Timer?
    /// Wall-clock moment sending was suspended; restores the Deepgram timeline offset on resume.
    private var endingGraceSuspendedAt: Date?
    /// Set by the start-notes prompt so the next startRecording associates with that app.
    private var pendingCallAssociationApp: ActiveCallApplication?
    /// App backing the visible call-start prompt.
    private var startPromptApp: ActiveCallApplication?
    /// After `Keep recording` during grace or a call-end ask, hold off automatic ending for a
    /// while. Deliberately not cleared by speech: an in-person continuation should not re-arm
    /// the countdown the person just cancelled.
    private var suppressAutoCallEndUntil: Date?
    private var sleepWakeObserversInstalled = false
    /// The grace deadline lapsed while the Mac was asleep (or sleep interrupted it):
    /// finalize on wake, when async save/report work can actually run.
    private var finalizeGraceOnWake = false
    static let endingGraceDuration: TimeInterval = 10
    #endif
    
    @Published var wasAutoStopped = false
    @Published var autoStopReason: AutoStopReason?
    @Published var selectedSettingsTab: String = UserDefaults.standard.string(forKey: "selectedSettingsDestination") ?? "general" {
        didSet {
            UserDefaults.standard.set(SettingsDestination.fromLegacyID(selectedSettingsTab).rawValue, forKey: "selectedSettingsDestination")
        }
    }
    @Published var pendingSettingsSearchTarget: String?
    
    private var recordingTimer: Timer?
    private var periodicSaveTimer: Timer?
    private var transcriptHealthTimer: Timer?
    private var autoStopTimer: Timer?
    private var lastTranscriptReceivedAt: CFAbsoluteTime = 0
    private var lastTranscriptStarvationRecoveryAt: CFAbsoluteTime = 0
    /// Reconnects since the last time words actually came back. Drives the recovery backoff.
    private var consecutiveTranscriptRecoveries = 0
    /// What was seen during the current stretch without words, and this recording's totals (TG1.2).
    private(set) var transcriptGapEvidence = TranscriptGapEvidence()
    private var lastTranscriptHealthDebugLogAt: CFAbsoluteTime = 0
    /// Last time audio was loud enough to plausibly be speech. Tracked continuously from the
    /// level stream rather than sampled inside the 30s auto-stop tick, which would be just as
    /// likely to land in a pause between words as on someone actually talking.
    private var lastAudioActivityAt: CFAbsoluteTime = 0
    /// Last `SpeechStarted` from Deepgram's VAD this recording (0 = none yet). Feeds the
    /// quiet-prompt audio gap while transcription is healthy, so room noise cannot keep
    /// the "has this meeting ended?" question from ever appearing (2026-09-25).
    private var lastSpeechDetectedAt: CFAbsoluteTime = 0
    nonisolated static let speechMicLevelThreshold: Float = 0.008
    static let speechSystemLevelThreshold: Float = 0.006
    private var deepgramReconnectTask: Task<Void, Never>?
    /// The connection whose final drain Stop has taken on. A reconnect that was asking that socket
    /// to finish leaves it open only for this owner; cancelled for any other reason it closes it.
    private var stopOwnsDrainOfConnection: UInt64?
    private var deepgramReconnectGeneration = 0
    private var lastDeepgramReconnectScheduledAt: CFAbsoluteTime = 0
    private var exhaustedReconnectConnection: UInt64?
    private var pendingMicSegments: [PendingMicSegment] = []
    private var recentSystemSegments: [BufferedSystemSegment] = []
    private var pendingMicFlushTask: Task<Void, Never>?
    private var pendingOrderedFinalSegments: [PendingOrderedFinalSegment] = []
    private var pendingOrderedFinalFlushTask: Task<Void, Never>?
    private var nextOrderedFinalArrivalSequence: UInt64 = 0
    /// Deepgram word times restart at zero for every WebSocket. Add this offset to place the
    /// current socket's precise word clock on the meeting's accumulated recording timeline.
    private var deepgramTimelineOffset: TimeInterval = 0
    private let micEchoReconciliationDelay: TimeInterval = 4
    private let echoSystemHistoryWindow: TimeInterval = 8
    private let dualChannelOrderingDelay: TimeInterval = 0.35
    private var pendingAudioRecoveryTransitionTask: Task<Void, Never>?
    private var desiredAudioRecoveryState: AudioRecoveryState = .healthy
    private var systemAudioInactiveSince: CFAbsoluteTime = 0
    private let pendingSessionReportsDefaultsKey = "pendingSessionEndReports"
    lazy var managedSessionJournal = ManagedSessionJournal(
        fileURL: Self.isRunningUnderXCTest ? nil : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Miniti/Usage/managed-v2.json"),
        legacyData: UserDefaults.standard.data(forKey: pendingSessionReportsDefaultsKey))
    private var managedGrantTask: Task<Bool, Never>?
    private var managedGrantTaskID: UUID?
    @Published private var managedStartInFlight = false
    var managedRecordingID: UUID?
    private var managedStartMayHaveV2Root = false
    private var managedGrantEpoch = UUID()
    private let pendingClientEventsDefaultsKey = "pendingClientEvents"
    private let recordingUsageQueue = RecordingUsageQueue(fileURL: AppState.isRunningUnderXCTest ? nil : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Miniti/Usage/recording-v1.json"))
    private var recordingUsageRetryTask: Task<Void, Never>?
    private var recordingUsageOwner: RecordingUsageQueue.Owner? {
        guard appMode == .managed, clientAuthManager.status.isEnrolled,
              let account = clientAuthManager.status.accountID else { return nil }
        return .init(deviceID: DeviceIdentifier.getOrCreateDeviceId().lowercased(), accountID: account)
    }
    private func flushRecordingUsage() async {
        guard !Self.isRunningUnderXCTest, let minitiAPIService else { return }
        let generation = clientAuthManager.credentialGeneration
        await recordingUsageQueue.flush(currentOwner: { [weak self] in
            guard let self, self.clientAuthManager.credentialGeneration == generation else { return nil }
            return self.recordingUsageOwner
        }, send: { report in try await minitiAPIService.sendRecordingUsage(report, credentialGeneration: generation) })
        if recordingUsageRetryTask == nil, let owner = recordingUsageOwner,
           recordingUsageQueue.pending.contains(where: { $0.owner == owner }) {
            recordingUsageRetryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.recordingUsageRetryTask = nil
                await self?.flushRecordingUsage()
            }
        }
    }

    private let diagnosticsQueue = DiagnosticsQueue(defaults: AppState.isRunningUnderXCTest ? UserDefaults(suiteName: "miniti.test.diagnostics.\(UUID().uuidString)")! : .standard)
    var pendingClientEvents: [MinitiAPIService.ClientEventPayload] { diagnosticsQueue.events }
    private var clientEventsFlushTask: Task<Void, Never>?
    private var hardwareSnapshotAdmission = HardwareSnapshotAdmission()
    private var recordingRecoveryEvidence = RecordingRecoveryEvidence()
    private var recordingDiagnosticAttempt: RecordingDiagnosticAttempt?
    private let diagnosticsSessionId = UUID().uuidString
    private var recordingStartDate: Date?
    /// The published duration advances on a UI timer. Ordering reconnect epochs from the wall
    /// clock avoids up to one second of overlap between the old and new Deepgram timelines.
    private var preciseCurrentRecordingDuration: TimeInterval {
        guard let recordingStartDate else { return recordingDuration }
        return max(recordingDuration, Date().timeIntervalSince(recordingStartDate))
    }
    private var accumulatedRecordedDuration: TimeInterval = 0
    private var activeMeetingSaveTask: Task<Void, Never>?
    private var pendingMeetingSaves: [UUID: PendingMeetingSave] = [:]
    private var pendingMeetingSaveOrder: [UUID] = []
    private var nextMeetingSaveRevision: UInt64 = 0
    private var latestMeetingSaveRevision: [UUID: UInt64] = [:]
    private var successfulMeetingSaveRevision: [UUID: UInt64] = [:]
    /// One active checkpoint's immutable persisted text. A context save, edit,
    /// relationship change or model/context replacement invalidates the baseline.
    private var checkpointSnapshot: (model: ObjectIdentifier, revision: Int, updatedAt: Date?, values: [PersistedSegmentSnapshot])?
    private weak var checkpointObservedContext: ModelContext?
    private var checkpointSaveObserver: AnyCancellable?
    private var checkpointSaveGeneration: UInt64 = 0
    /// Deterministic held-diff boundary for persistence regression tests.
    var checkpointPlanTestHook: (() async -> Void)?

    /// Meetings the user discarded or deleted from history. Async work that was already in flight
    /// must never write one back.
    private var deletedMeetingIDs: Set<UUID> = []
    private var cancellables = Set<AnyCancellable>()
    let purchaseReturn = PurchaseReturnController()
    
    #if os(iOS)
    private var currentActivity: Activity<RecordingActivityAttributes>?
    private var lastLiveActivityUpdate: Date = .distantPast
    private let liveActivityUpdateInterval: TimeInterval = 3 // Throttle: max 1 update per 3s
    #endif
    
    enum Tab: String, CaseIterable {
        case transcript = "Transcript"
        case insights = "Insights"
    }
    
    struct LiveSegment: Identifiable, Equatable {
        let id: UUID
        var text: String
        let speaker: Int
        let timestamp: TimeInterval
        var isFinal: Bool
        /// Explicit capture source. Nil for legacy segments recorded before
        /// source tracking; those fall back to the reserved mic ID range.
        var source: TranscriptSource? = nil
        var finalResultID: UUID? = nil
        var languageCodeRaw: String? = nil
        var languageEvidenceRaw: String? = nil

        /// Whether this segment came from the local microphone (vs system/remote audio).
        /// Reads the explicit source; the ID-range check only covers legacy data.
        var isLocalMic: Bool {
            if let source { return source == .microphone }
            return DeepgramService.isMicAppSpeakerID(speaker)
        }

        /// Stable per-segment label used for LLM-facing transcripts. Not for UI —
        /// views resolve names/self marks via `resolvedSpeakerLabel`.
        var speakerLabel: String {
            if isLocalMic {
                return speaker == DeepgramService.micSpeakerID
                    ? "You"
                    : "Speaker \(speaker - DeepgramService.micSpeakerID + 1) (mic)"
            }
            return "Speaker \(speaker + 1)"
        }
    }

    enum FinalSegmentMergeResult: Equatable {
        case appended
        case replacedSuperset
        case skippedExactDuplicate
        case skippedContainedDuplicate
    }

    nonisolated static func mergeFinalSegment(
        _ newSegment: LiveSegment,
        into segments: inout [LiveSegment],
        duplicateSearchSuffix: Int = 3
    ) -> FinalSegmentMergeResult {
        let suffixStart = max(0, segments.count - duplicateSearchSuffix)
        // A mic segment can be held briefly for echo reconciliation. Include the nearby timeline
        // window as well as the legacy suffix so a late chronological insertion still merges a
        // cumulative Deepgram final instead of duplicating it.
        let delayedFinalSearchWindow: TimeInterval = 8
        let timelineStart = chronologicalInsertionIndex(
            for: newSegment.timestamp - delayedFinalSearchWindow,
            in: segments
        )
        let searchStart = min(suffixStart, timelineStart)
        var containedMatchIndex: Int?

        for index in searchStart..<segments.count {
            let existing = segments[index]
            let isInSuffix = index >= suffixStart
            if !isInSuffix,
               existing.timestamp > newSegment.timestamp + delayedFinalSearchWindow { continue }
            guard existing.isFinal else { continue }
            let sameSpeaker = existing.speaker == newSegment.speaker
            // Mic diarization can flip a cumulative Deepgram final to a
            // different mic speaker between passes. Allow cross-speaker dedup
            // only for mic-source segments that are near-simultaneous and
            // substantial enough that a coincidental short repeat ("Yeah.",
            // "Thank you.") from another person in the room cannot be
            // swallowed — a genuinely flipped cumulative final spans at least
            // a full speaker-change run (4+ words).
            let crossSpeakerMicMatch = !sameSpeaker
                && existing.isLocalMic && newSegment.isLocalMic
                && abs(existing.timestamp - newSegment.timestamp) <= 1.5
                && newSegment.text.split(separator: " ").count >= 4
            guard sameSpeaker || crossSpeakerMicMatch else { continue }
            if existing.text == newSegment.text {
                return .skippedExactDuplicate
            }
            if existing.text.contains(newSegment.text) {
                return .skippedContainedDuplicate
            }
            if newSegment.text.contains(existing.text) {
                containedMatchIndex = index
            }
        }

        if let containedMatchIndex {
            let existing = segments[containedMatchIndex]
            segments[containedMatchIndex] = LiveSegment(
                id: existing.id,
                text: newSegment.text,
                speaker: existing.speaker,
                timestamp: existing.timestamp,
                isFinal: true,
                source: existing.source ?? newSegment.source,
                finalResultID: newSegment.finalResultID,
                languageCodeRaw: newSegment.languageCodeRaw,
                languageEvidenceRaw: newSegment.languageEvidenceRaw
            )
            return .replacedSuperset
        }

        let insertionIndex = chronologicalInsertionIndex(for: newSegment.timestamp, in: segments)
        segments.insert(newSegment, at: insertionIndex)
        return .appended
    }

    nonisolated static func transcriptTimelineTimestamp(
        streamStart: TimeInterval,
        timelineOffset: TimeInterval
    ) -> TimeInterval {
        max(0, timelineOffset + streamStart)
    }

    /// Persist a total ordering without adding a SwiftData migration. Deepgram can emit two
    /// channel segments with the same sample timestamp; a microsecond tie-break remains invisible
    /// to users while surviving save/reload where relationship iteration order is unspecified.
    nonisolated static func collisionFreeTranscriptTimestamp(
        proposed: TimeInterval,
        in segments: [LiveSegment]
    ) -> TimeInterval {
        let step: TimeInterval = 0.000_001
        var candidate = max(0, proposed)
        while true {
            let index = chronologicalInsertionIndex(for: candidate, in: segments)
            let collidesWithPrevious = index > 0
                && abs(segments[index - 1].timestamp - candidate) < step / 2
            let collidesWithNext = index < segments.count
                && abs(segments[index].timestamp - candidate) < step / 2
            guard collidesWithPrevious || collidesWithNext else { return candidate }
            candidate += step
        }
    }

    nonisolated static func chronologicalInsertionIndex(
        for timestamp: TimeInterval,
        in segments: [LiveSegment]
    ) -> Int {
        guard let last = segments.last, last.timestamp > timestamp else { return segments.count }
        var lower = 0
        var upper = segments.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if segments[middle].timestamp <= timestamp {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    /// Preserve transcript text that was visible as an interim when a recording stopped but the
    /// streaming socket could not deliver a final result. The normal final-segment merge keeps
    /// this fallback from duplicating a final that arrived during graceful shutdown.
    @discardableResult
    nonisolated static func mergeStoppedInterimTranscript(
        _ text: String,
        speaker: Int,
        timestamp: TimeInterval,
        source: TranscriptSource? = nil,
        language: SegmentLanguage = .init(code: nil, evidence: nil),
        into segments: inout [LiveSegment]
    ) -> FinalSegmentMergeResult? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        return mergeFinalSegment(
            LiveSegment(
                id: UUID(),
                text: trimmed,
                speaker: speaker,
                timestamp: timestamp,
                isFinal: true,
                source: source,
                languageCodeRaw: language.code, languageEvidenceRaw: language.evidence
            ),
            into: &segments
        )
    }

    /// Returns true when a mic transcript is best explained by acoustic playback
    /// leaking from the system channel into the microphone. Text/time agreement is
    /// the primary signal; source energy only relaxes the threshold for short or
    /// imperfect matches so genuine overlapping local speech is preserved.
    nonisolated static func isLikelyMicEcho(
        mic: EchoComparisonSegment,
        systemSegments: [EchoComparisonSegment],
        systemDominant: Bool,
        timePadding: TimeInterval = 0.8
    ) -> Bool {
        let overlapping = systemSegments.filter {
            $0.endTime >= mic.startTime - timePadding &&
            $0.startTime <= mic.endTime + timePadding
        }.sorted { $0.startTime < $1.startTime }
        guard !overlapping.isEmpty else { return false }

        let micTokens = echoTokens(mic.text)
        guard !micTokens.isEmpty else { return false }
        let systemTokens = echoTokens(overlapping.map(\.text).joined(separator: " "))
        guard !systemTokens.isEmpty else { return false }

        let matched = longestCommonSubsequenceLength(micTokens, systemTokens)
        let longestContiguousMatch = longestCommonContiguousTokenRun(micTokens, systemTokens)
        let micCoverage = Double(matched) / Double(micTokens.count)

        if micTokens.count <= 2 {
            // Short interjections are easy to match by accident. Only suppress an
            // exact ordered match while the clean system source is dominant.
            return systemDominant && matched == micTokens.count
        }

        // Near-verbatim duplicates are safe to suppress even when speaker volume
        // makes the mic energy look strong. For fuzzier ASR variants, require the
        // clean system source to be dominant as corroborating evidence. A three-word
        // contiguous run catches leakage where one channel invents a different tail
        // (for example "nobody alive today, though" vs "nobody alive today will...")
        // without matching scattered conversational stop words.
        if matched >= 3 && micCoverage >= 0.84 { return true }
        return systemDominant && matched >= 3 && (
            micCoverage >= 0.66 ||
            (longestContiguousMatch >= 3 && micCoverage >= 0.60)
        )
    }

    nonisolated private static func echoTokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    nonisolated private static func longestCommonSubsequenceLength(
        _ lhs: [String],
        _ rhs: [String]
    ) -> Int {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: rhs.count + 1)
        var current = previous

        for left in lhs {
            current[0] = 0
            for index in rhs.indices {
                if left == rhs[index] {
                    current[index + 1] = previous[index] + 1
                } else {
                    current[index + 1] = max(previous[index + 1], current[index])
                }
            }
            swap(&previous, &current)
        }
        return previous[rhs.count]
    }

    nonisolated private static func longestCommonContiguousTokenRun(
        _ lhs: [String],
        _ rhs: [String]
    ) -> Int {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: rhs.count + 1)
        var longest = 0

        for left in lhs {
            var current = [Int](repeating: 0, count: rhs.count + 1)
            for index in rhs.indices where left == rhs[index] {
                current[index + 1] = previous[index] + 1
                longest = max(longest, current[index + 1])
            }
            previous = current
        }
        return longest
    }
    
    init(diarizationService: OnDeviceDiarizationService? = nil) {
        self.onDeviceDiarization = diarizationService ?? OnDeviceDiarizationService()
        meetingLanguage = defaultLanguage
        // One-time migration from legacy boolean acceptance storage.
        if acceptedTermsVersion == 0, legacyHasAcceptedTerms {
            acceptedTermsVersion = 1
        }

        calendarPrepNotes = Self.decodeCalendarPrepNotes(
            UserDefaults.standard.data(forKey: Self.calendarPrepNotesDefaultsKey)
        )
        pruneExpiredCalendarPrepNotes()

        // Existing Docs users have already expressed intent by configuring an MCP URL. Preserve
        // that intent on the first launch with specialist-view preferences.
        if UserDefaults.standard.object(forKey: "playbookInsightsEnabled") == nil,
           validatedDocsMCPURL != nil {
            playbookInsightsEnabled = true
        }

        // Seed default keys from Secrets.swift only in BYOK mode.
        // In managed mode, API calls go through the backend — user should
        // never see or need the app's own API keys.
        if appMode == .byok, !Self.isRunningUnderXCTest {
            if deepgramApiKey.isEmpty {
                deepgramApiKey = Secrets.deepgramApiKey
            }
            if openaiApiKey.isEmpty {
                openaiApiKey = Secrets.openaiApiKey
            }
        } else {
            // Managed mode: strip out Secrets defaults if they were previously
            // seeded (e.g., user started in BYOK, switched to managed).
            // User-entered keys (different from Secrets) are left untouched.
            if deepgramApiKey == Secrets.deepgramApiKey {
                deepgramApiKey = ""
            }
            if openaiApiKey == Secrets.openaiApiKey {
                openaiApiKey = ""
            }
        }
        onDeviceDiarization.onSessionFailure = { [weak self] id, reason in
            self?.handleLocalSpeakerFailure(id: id, reason: reason)
        }
        setupServices()
        updateLogRedaction()
        Task {
            if await managedSessionJournal.persist() {
                UserDefaults.standard.removeObject(forKey: pendingSessionReportsDefaultsKey)
            }
        }
        if !shareDiagnostics || appMode != .managed { diagnosticsQueue.clear() }
        // The auth manager read the credential before this object existed; whatever it could
        // not read is waiting in its buffer and arrives now (enrollment-identity-plan A1).
        ClientAuthManager.shared.attachEventSink { [weak self] event in
            Task { @MainActor [weak self] in
                self?.enqueueDiagnosticEvent(event.name, category: .app, level: event.level, details: event.details)
            }
        }

        // Screenshot mode renders from seeded state and must stay offline: skip the
        // launch-time network work and fill the published state the scene needs.
        if ScreenshotMode.isActive {
            ScreenshotMode.apply(to: self)
            return
        }

        // The unit-test host constructs AppState hundreds of times; none of those launches may
        // refresh usage, check for updates, poll the calendar, or flush queued events against
        // production. Tests that need a network path inject a stubbed service explicitly.
        if Self.isRunningUnderXCTest {
            AccountUITestHarness.configure(self)
            return
        }
        
        // Load usage info for managed mode. Enrollment (silent migration for existing
        // installs, otherwise a fresh anonymous account) runs first because every managed
        // request is device-bound.
        if appMode == .managed {
            isLoadingUsage = true
            Task {
                await refreshUsage()
                // The calendar status call needs the device-auth enrollment that
                // refreshUsage establishes; running it in parallel could throw
                // notEnrolled on a fresh install and look like a disconnect.
                await refreshGoogleCalendarStatus()
                startCalendarRefreshTimer()
                startAutoStartMonitoring()
                await flushPendingSessionEndReports(trigger: "launch")
                await flushClientEvents(trigger: "launch")
                await flushRecordingUsage()
            }
        } else {
            // Check Google Calendar connection and fetch events
            Task {
                await refreshGoogleCalendarStatus()
                startCalendarRefreshTimer()
                startAutoStartMonitoring()
            }
        }
        
        // Check for app updates (all modes)
        Task { await checkForUpdates() }
        
        #if os(iOS)
        // Clean up orphaned Live Activities (app was killed while recording, state lost)
        Task { await cleanupOrphanedLiveActivities() }
        #endif
    }
    
    private func updateLogRedaction() {
        // The webhook URL is a secret too: hook URLs embed their token in the path.
        // WebhookService never logs it, but URLError text can, so redact it everywhere.
        DebugLogger.shared.setRedactPatterns([deepgramApiKey, openaiApiKey, webhookURL])
    }
    
    private func setupServices() {
        audioCaptureService = AudioCaptureService()
        deepgramService = DeepgramService()
        registerDeliverySenders()
        #if os(macOS)
        audioCaptureService?.onHardwareFailure = { [weak self] in self?.handleCaptureHardwareFailure() }
        audioCaptureService?.preferredInputDeviceUID = preferredInputDeviceUID
        audioCaptureService?.$inputDevices.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.availableInputDevices = $0 }.store(in: &cancellables)
        audioCaptureService?.$activeInputDeviceName.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.activeInputDeviceName = $0 }.store(in: &cancellables)
        audioCaptureService?.$isUsingFallbackInputDevice.receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.isUsingFallbackInputDevice = $0 }.store(in: &cancellables)
        #endif
        onDeviceDiarization.$status
            .map { status -> String in
                switch status {
                case .idle: return "off"
                case .unsupported: return "unknown"
                case .preparing: return "preparing"
                case .ready: return "ready"
                case .failed: return "failed"
                }
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reportHardwareCapabilities() }
            .store(in: &cancellables)
        refreshOnDeviceDiarizationAvailability()
        refreshOnDeviceTranscriptionAvailability()
        $meetingLanguage
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshOnDeviceTranscriptionAvailability() }
            .store(in: &cancellables)
        insightsService = InsightsService()
        minitiAPIService = MinitiAPIService()
        installAccountEmailObservers()
        #if os(iOS)
        let storeKitService = AppStoreSubscriptionService()
        self.storeKitService = storeKitService
        storeKitService.$hasActiveSubscription
            .receive(on: DispatchQueue.main)
            .sink { [weak self] hasActive in
                guard let self else { return }
                let changed = self.hasActiveAppStoreSubscription != hasActive
                self.hasActiveAppStoreSubscription = hasActive
                if changed && self.appMode == .managed {
                    Task { await self.refreshUsage() }
                }
            }
            .store(in: &cancellables)
        // A renewal, a revocation or the entitlement read at launch reaches the server too,
        // not only the local flag (3.11.0).
        storeKitService.onSignedTransaction = { [weak self] signedTransaction in
            Task { @MainActor [weak self] in
                await self?.syncAppleEntitlementToBackend(signedTransaction: signedTransaction)
            }
        }
        #endif
        
        // Subscribe to transcript updates (handles both interim and final)
        deepgramService?.$transcriptUpdate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] update in
                guard let update else { return }
                self?.handleTranscriptUpdate(update)
            }
            .store(in: &cancellables)

        // Deepgram's own speech detection: the quiet prompt's "speech-like audio" signal
        // while the pipeline is healthy. It stamps a timestamp only; prompts are cleared
        // by transcript, not by a VAD blip.
        deepgramService?.$lastSpeechStartedAt
            .receive(on: DispatchQueue.main)
            .sink { [weak self] at in
                guard at > 0 else { return }
                self?.lastSpeechDetectedAt = at
            }
            .store(in: &cancellables)
        
        // Subscribe to speaker-segmented results for better speaker tracking
        deepgramService?.$speakerSegments
            .receive(on: DispatchQueue.main)
            .sink { [weak self] segments in
                self?.handleSpeakerSegments(segments)
            }
            .store(in: &cancellables)
        
        deepgramService?.$connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.handleDeepgramConnectionState(state)
            }
            .store(in: &cancellables)
        
        deepgramService?.$audioLossDetected
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] lost in
                guard let self, lost, self.deepgramService?.audioLossDetected == true,
                      self.isRecording || self.isFinalizingMeeting else { return }
                self.recordingErrorMessage = "Some audio could not be sent. There may be a gap in the transcript."
                self.recordingDiagnosticAttempt?.degraded = true
            }
            .store(in: &cancellables)

        // Coalesce the independently sampled mic/system meters into one UI update.
        // The services already cap each source at ~20 Hz; this keeps the combined
        // stream at that same display cadence instead of publishing 3–4 times per pair.
        if let audioService = audioCaptureService {
            audioService.$microphoneLevel
                .combineLatest(audioService.$systemAudioLevel)
                .throttle(for: .milliseconds(50), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak self] micLevel, sysLevel in
                    guard let self else { return }
                    self.audioLevels.update(
                        microphoneLevel: micLevel,
                        systemAudioLevel: sysLevel
                    )
                    if micLevel > Self.speechMicLevelThreshold
                        || (self.captureSystemAudio && sysLevel > Self.speechSystemLevelThreshold) {
                        self.lastAudioActivityAt = CFAbsoluteTimeGetCurrent()
                        self.noteSmartMeetingActivity(source: .audioLevel)
                    }
                }
                .store(in: &cancellables)
            
            #if os(macOS)
            audioService.$microphoneCaptureIssue
                .receive(on: DispatchQueue.main)
                .sink { [weak self] issue in
                    guard let self else { return }
                    self.microphoneCaptureIssue = issue
                    if issue != nil, self.isRecording {
                        self.enqueueDiagnosticEvent("microphone_capture_failed", category: .audio, level: .error)
                    }
                    self.updateAudioRecoveryState()
                }
                .store(in: &cancellables)
            audioService.$isSystemAudioActive
                .receive(on: DispatchQueue.main)
                .sink { [weak self] isActive in
                    guard let self else { return }
                    guard self.captureSystemAudio else {
                        self.systemAudioInactiveSince = 0
                        self.updateAudioRecoveryState()
                        return
                    }
                    if isActive {
                        self.systemAudioInactiveSince = 0
                    } else if self.isRecording {
                        if self.systemAudioInactiveSince == 0 {
                            self.systemAudioInactiveSince = CFAbsoluteTimeGetCurrent()
                        }
                    } else {
                        self.systemAudioInactiveSince = 0
                    }
                    self.updateAudioRecoveryState()
                }
                .store(in: &cancellables)
            #endif
        }

        #if os(macOS)
        setupCallLifecycleMonitoring()
        #endif
    }

    private var liveInterimLanguage = SegmentLanguage(code: nil, evidence: "unknown")
    private var liveInterimSource: TranscriptSource?

    private func interimRevision(for segments: [DeepgramService.SpeakerSegment]) -> UInt64? {
        guard !interimText.isEmpty, segments.contains(where: { liveInterimSource == nil || $0.source == liveInterimSource }) else { return nil }
        return transcriptRuntime.snapshot.revision
    }

    private func handleTranscriptUpdate(_ update: DeepgramService.TranscriptUpdate) {
        if update.speakerSeparationUnavailable, update.speakerTimelineID == recordingSpeakerTimeline?.id {
            for id in Set(update.words.map(\.speaker)) where !liveSpeakerOverrides.contains(String(id)) {
                liveSpeakerNames[String(id)] = Self.unavailableSpeakerName
            }
            currentMeeting?.speakerNames = liveSpeakerNames
        }
        // Skip empty updates
        guard !update.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if isRecording, update.isFinal {
            let suggested = languageTrouble.observe(text: update.text, confidence: update.confidence,
                time: recordingDuration, generation: deepgramService?.diagnosticConnectionGeneration ?? 0,
                source: update.source.rawValue, automatic: automaticTranscription)
            if languageTroubleSuggested != suggested { languageTroubleSuggested = suggested }
        }
        recordingDiagnosticAttempt?.transcript = true
        lastTranscriptReceivedAt = CFAbsoluteTimeGetCurrent()
        noteTranscriptWordsForGapEvidence()
        noteSmartMeetingActivity(source: .transcript)
        
        if update.isFinal {
            // Speaker reconciliation owns the handoff. In dual-source capture it can
            // take 350 ms (longer for ambiguous mic echo); keep the visible words
            // until that owner commits or explicitly suppresses their final.
            return
        } else {
            #if os(macOS)
            if captureMicrophone,
               captureSystemAudio,
               update.channelIndex == DeepgramService.micChannelIndex,
               let firstWord = update.words.first,
               let lastWord = update.words.last {
                switch audioCaptureService?.dominantSource(from: firstWord.start, to: lastWord.end) {
                case .system:
                    // Do not flash playback echo as a green "You" interim. A genuine
                    // overlapping mic turn is retained once its final text has been
                    // reconciled against the system-channel transcript.
                    return
                case .mic, .unknown, .none:
                    break
                }
            }
            #endif

            // Interim result - show live typing. Publish text + speaker atomically so a
            // throttled presentation can never pair a new fragment with stale identity.
            let candidateSpeaker = update.speaker
            let lastFinalSpeaker = liveSegments.last(where: \.isFinal)?.speaker
            // Interim gating: avoid jumping to never-confirmed speakers too early.
            let canUseCandidateSpeaker =
                detectedSpeakers.isEmpty ||
                detectedSpeakers.contains(candidateSpeaker) ||
                candidateSpeaker == lastFinalSpeaker ||
                candidateSpeaker == currentSpeaker
            
            let presentedCurrentSpeaker = canUseCandidateSpeaker ? candidateSpeaker : currentSpeaker
            let presentedInterimSpeaker = canUseCandidateSpeaker ? candidateSpeaker : currentSpeaker
            let interim = transcriptCorrector?.apply(to: update.text) ?? update.text
            liveInterimSource = update.source
            liveInterimLanguage = .init(code: update.languageCodeRaw, evidence: update.languageEvidenceRaw)
            transcriptRuntime.update(
                interimText: interim,
                currentSpeaker: presentedCurrentSpeaker,
                interimSpeaker: presentedInterimSpeaker
            )
            
            // Push to Live Activity (throttled)
            #if os(iOS)
            updateLiveActivityTranscript()
            #endif
        }
    }
    
    func handleDeepgramConnectionState(_ state: DeepgramService.ConnectionState) {
        // Combine delivery is asynchronous. A queued old state must not replace
        // the current connection owner's work or manufacture a second failure.
        guard state == deepgramService?.connectionState else { return }
        guard isRecording else {
            updateAudioRecoveryState()
            return
        }
        
        switch state {
        case .connected:
            // The retry owner handles replacement success. A queued connected event
            // can still describe the healthy old socket during credential/model preparation.
            guard deepgramReconnectTask == nil else { return }
            if let service = deepgramService, service.usesProviderDiarization {
                speakerRestoration.connected(service.diagnosticConnectionGeneration, now: ProcessInfo.processInfo.systemUptime)
                if speakerRestoration.phase != .pending { speakerRestorationDeadlineTask?.cancel() }
                if service.lastProviderSpeakerEvidenceGeneration == service.diagnosticConnectionGeneration {
                    service.onProviderSpeakerEvidence?(service.diagnosticConnectionGeneration)
                }
            }
            deepgramReconnectTask?.cancel()
            deepgramReconnectTask = nil
            deepgramReconnectGeneration += 1
            lastDeepgramReconnectScheduledAt = 0
            exhaustedReconnectConnection = nil
            if DeepgramInitialFailure.allMessages.contains(recordingErrorMessage ?? "") { recordingErrorMessage = nil }
            enqueueDiagnosticEvent("deepgram_connected", category: .deepgram)
            updateAudioRecoveryState()
        case .connecting:
            updateAudioRecoveryState()
        case .error:
            if deepgramService?.audioLossDetected == true {
                recordingErrorMessage = "Transcription fell behind. Some audio could not be sent."
                recordingDiagnosticAttempt?.degraded = true
            }
            if let failure = deepgramService?.initialConnectionFailure {
                recordingErrorMessage = failure.errorDescription
                enqueueDiagnosticEvent("deepgram_initial_failed", category: .deepgram, level: .error, details: ["code": failure.rawValue])
            }
            enqueueDiagnosticEvent("deepgram_connection_error", category: .deepgram, level: .error)
            scheduleDeepgramReconnect(reason: "connection error")
        case .disconnected:
            guard deepgramReconnectTask == nil,
                  exhaustedReconnectConnection != deepgramService?.diagnosticConnectionGeneration else { return }
            // A terminal close waits for the health monitor's backoff or an explicit retry.
            // An unplanned close still has the existing bounded retry owner.
            enqueueDiagnosticEvent("deepgram_unexpected_disconnect", category: .deepgram, level: .warning)
            scheduleDeepgramReconnect(reason: "unexpected disconnect")
        }
    }
    
    /// One owner for recovery and explicit language changes. Capture continues into a bounded
    /// queue after the cut; only the new connection's first retained frame defines its clock.
    func scheduleDeepgramReconnect(reason: String, finishPendingFirst: Bool = false, requestedLanguage: String? = nil) {
        guard isRecording, deepgramReconnectTask == nil, let service = deepgramService else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if requestedLanguage == nil, reason != "speaker restoration", now - lastDeepgramReconnectScheduledAt < 1 { return }
        lastDeepgramReconnectScheduledAt = now
        let originalLanguage = transcriptionLanguageSelection
        let meetingID = currentMeeting?.id
        let credentialGeneration = clientAuthManager.credentialGeneration
        deepgramReconnectGeneration += 1
        let generation = deepgramReconnectGeneration
        exhaustedReconnectConnection = nil
        let reasonCode: String
        switch reason {
        case "language change": reasonCode = "language_change"
        case "manual retry": reasonCode = "manual"
        case "unexpected disconnect": reasonCode = "unexpected_close"
        case "transcript starvation": reasonCode = "transcript_stall"
        case "transcript still dead after reconnect gave up": reasonCode = "retry_exhausted"
        case "connection error": reasonCode = "connection_error"
        default: reasonCode = "unknown"
        }
        enqueueDiagnosticEvent("deepgram_reconnect_scheduled", category: .deepgram, level: .warning,
                               details: ["recovery_reason": reasonCode])
        updateAudioRecoveryState()
        deepgramReconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && self.isRecording && self.currentMeeting?.id == meetingID
                    && self.deepgramReconnectGeneration == generation
                    && self.clientAuthManager.credentialGeneration == credentialGeneration
            }
            defer {
                if self.deepgramReconnectGeneration == generation {
                    self.deepgramReconnectTask = nil
                    self.pendingTranscriptionLanguage = nil
                    self.languageChangeStatus = nil
                    self.transcriptionHandoffActive = false
                    service.cancelAudioHandoff()
                    self.updateAudioRecoveryState()
                }
            }
            #if os(macOS)
            let multichannel = self.captureMicrophone && self.captureSystemAudio
            let monoSource: TranscriptSource = self.captureMicrophone ? .microphone : .system
            #else
            let multichannel = false
            let monoSource: TranscriptSource = .microphone
            #endif
            if let requestedLanguage, self.sessionTranscribesOnDevice {
                guard OnDeviceTranscriptionSupport.tier(forCode: requestedLanguage) != .cloudOnly else {
                    self.recordingErrorMessage = "That language is not available on this device. The current language is still active."
                    return
                }
                self.onDeviceTranscription.prepare(languageCode: requestedLanguage)
                let ready = await self.onDeviceTranscription.waitUntilReady(forLanguageCode: requestedLanguage, timeout: 120)
                guard isCurrent() else { return }
                guard ready else {
                    self.recordingErrorMessage = "The language model is not ready. The current language is still active. Check the download in Settings."
                    return
                }
            }
            // Named changes try the destination once, then restore the previous configuration once.
            let delays: [UInt64] = requestedLanguage == nil ? [1, 2, 5] : [0, 0]
            var cutEstablished = false
            for (attempt, delay) in delays.enumerated() {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                guard isCurrent() else { return }
                self.reportRecordingRecovery("recording_restart_planned", extra: ["recovery_reason": reasonCode,
                    "attempt": String(attempt + 1), "max_attempts": String(delays.count)])
                if self.speakerRestoration.phase == .pending,
                   !self.speakerRestoration.attempt(now: ProcessInfo.processInfo.systemUptime) { self.speakerRestoration.cancel() }
                let targetLanguage = attempt == 0 ? (requestedLanguage ?? originalLanguage) : originalLanguage
                if !self.sessionTranscribesOnDevice {
                    if requestedLanguage != nil, self.appMode == .byok, self.deepgramApiKey.isEmpty {
                        self.recordingErrorMessage = "Add your Deepgram key in Settings before changing language. The current language is still active."
                        return
                    }
                    let configured = await self.configureDeepgramCredentialForConnect(language: targetLanguage, languageChange: requestedLanguage != nil)
                    guard isCurrent() else { return }
                    if !configured {
                        if requestedLanguage != nil, !cutEstablished {
                            self.recordingErrorMessage = "Could not prepare the language change. The current language is still active."
                            return
                        }
                        continue
                    }
                }
                if !cutEstablished {
                    self.recordingRecoveryEvidence.begin(at: ProcessInfo.processInfo.systemUptime,
                        connection: service.diagnosticConnectionGeneration, replacement: true)
                    self.recordingDiagnosticAttempt?.degraded = true
                    self.transcriptionHandoffActive = true
                    service.beginAudioHandoff(bytesPerSecond: multichannel ? 64000 : 32000)
                    cutEstablished = true
                    self.languageChangeStatus = requestedLanguage == nil ? nil : "Changing language…"
                    if finishPendingFirst && (!self.sessionTranscribesOnDevice || requestedLanguage != nil) {
                        let draining = service.diagnosticConnectionGeneration
                        await service.gracefulDisconnect(leaveOpenIfCancelled: true)
                        guard isCurrent() else {
                            if service.diagnosticConnectionGeneration == draining, self.stopOwnsDrainOfConnection != draining { service.disconnect() }
                            return
                        }
                        if !service.lastFinalizationComplete {
                            self.recordingErrorMessage = "The previous transcription did not finish. Some words may be missing."
                        }
                    }
                }
                #if os(macOS)
                self.resetEchoReconciliation(flushPending: true)
                #endif
                self.resetSpeakerIdentityForDeepgramReconnect()
                service.disconnect()
                if self.sessionTranscribesOnDevice { self.onDeviceTranscription.noteSessionEnded() }
                await self.connectTranscription(multichannel: multichannel, monoSource: monoSource,
                    preserveSpeakerIdentities: true,
                    onDeviceSpeakerTimeline: self.speakerRestoration.phase == .idle ? self.recordingSpeakerTimeline : nil,
                    language: targetLanguage)
                guard isCurrent() else { return }
                let connected = await service.waitForConnectionAttempt()
                guard isCurrent() else { return }
                if connected {
                    if DeepgramInitialFailure.allMessages.contains(self.recordingErrorMessage ?? "") { self.recordingErrorMessage = nil }
                    self.enqueueDiagnosticEvent("deepgram_connected", category: .deepgram)
                    // A connected engine can be quiet during ending grace or a capture stall.
                    // Keep this cancellable owner until capture supplies the clock anchor;
                    // lack of a frame is not a failed connection attempt.
                    while service.firstHandoffFrame == nil, service.connectionState == .connected, isCurrent() {
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                    guard isCurrent() else { return }
                    if service.finishAudioHandoff(prepare: { first in
                        self.deepgramTimelineOffset = first.meetingTime
                        #if os(macOS)
                        self.audioCaptureService?.rebaseSourceTracking(to: first.captureTime)
                        #endif
                    }) {
                        self.applyTranscriptionLanguage(targetLanguage)
                        if self.sessionTranscribesOnDevice { self.onDeviceTranscription.retainPreparedFamily(languageCode: targetLanguage) }
                        if requestedLanguage != nil, attempt > 0 {
                            self.recordingErrorMessage = "The language change failed. The previous language is restored; some words may be missing."
                        } else if service.audioLossDetected {
                            self.recordingErrorMessage = "Transcription resumed. Some audio could not be sent during the change."
                        }
                        self.speakerRestoration.connected(service.diagnosticConnectionGeneration, now: ProcessInfo.processInfo.systemUptime)
                        if self.speakerRestoration.phase == .pending { self.speakerRestoration.cancel() }
                        self.lastDeepgramReconnectScheduledAt = 0
                        self.enqueueDiagnosticEvent("deepgram_reconnect_succeeded", category: .deepgram)
                        return
                    }
                }
                self.enqueueDiagnosticEvent("deepgram_reconnect_attempt", category: .deepgram,
                    details: ["attempt": String(attempt + 1), "max_attempts": String(delays.count)])
            }
            guard isCurrent() else { return }
            // Credential preparation can fail while the old engine is still healthy.
            // Only close a connection once this owner has established the cut.
            if cutEstablished { service.disconnect() }
            self.exhaustedReconnectConnection = cutEstablished ? service.diagnosticConnectionGeneration : nil
            self.enqueueDiagnosticEvent("deepgram_reconnect_exhausted", category: .deepgram, level: .error,
                details: ["recovery_reason": reasonCode])
            if !cutEstablished, service.connectionState == .connected {
                self.recordingErrorMessage = "Could not prepare a new connection. The current transcription is still active."
            } else {
                self.recordingErrorMessage = "Transcription could not restart. Recording continues; retry the connection or stop."
                self.applyAudioRecoveryState(.degraded)
            }
        }
    }

    private func startTranscriptHealthMonitoring() {
        transcriptHealthTimer?.invalidate()
        transcriptHealthTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkTranscriptHealth()
            }
        }
    }
    
    private func stopTranscriptHealthMonitoring() {
        transcriptHealthTimer?.invalidate()
        transcriptHealthTimer = nil
    }
    
    private func startAutoStopMonitoring() {
        autoStopTimer?.invalidate()
        let hasCalendarAutoStop = autoStopFromCalendar && selectedCalendarEvent != nil
        guard autoStopMinutes > 0 || hasCalendarAutoStop || smartMeetingsEnabled else { return }
        autoStopTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkMeetingSilencePolicies()
            }
        }
    }
    
    private func stopAutoStopMonitoring() {
        autoStopTimer?.invalidate()
        autoStopTimer = nil
    }

    private func restartMeetingAutomationMonitoring() {
        if isRecording {
            startAutoStopMonitoring()
        }
        if googleCalendarEnabled, isGoogleCalendarConnected {
            startAutoStartMonitoring()
        }
    }

    private func checkMeetingSilencePolicies() {
        #if os(macOS)
        // The deferred-stop grace owns the ending decision; silence policies stand down.
        guard endingGrace == nil else { return }
        #endif
        checkSmartQuietMeetingPrompt()
        checkAutoStop()
    }

    private func checkSmartQuietMeetingPrompt() {
        // The quiet fallback applies to calendar-linked and non-calendar meetings alike
        // (call-lifecycle plan, weak fallback signals). It only stands down while another
        // prompt or countdown — calendar transition, call end, call start — is on screen.
        guard smartMeetingsEnabled,
              isRecording,
              smartMeetingPrompt == nil,
              lastTranscriptReceivedAt > 0 else { return }

        let nowAbsolute = CFAbsoluteTimeGetCurrent()
        let now = Date()
        let transcriptGap = nowAbsolute - lastTranscriptReceivedAt
        // Speech-like audio: Deepgram's VAD while the pipeline is healthy (room noise is
        // not speech), the raw capture level otherwise. Hard stops keep the raw level.
        let audioGap = Self.smartMeetingSpeechGap(
            pipelineHealthy: audioRecoveryState == .healthy,
            speechGap: lastSpeechDetectedAt > 0 ? nowAbsolute - lastSpeechDetectedAt : nil,
            levelGap: audioActivityGap(at: nowAbsolute)
        )
        let jointQuietGap = min(transcriptGap, audioGap)
        let crossedBoundary = Self.quietPeriodCrossedCommonMeetingBoundary(
            quietStartedAt: now.addingTimeInterval(-jointQuietGap),
            now: now,
            recordingDuration: recordingDuration
        )
        let isSuppressed = smartMeetingSuppressedUntil.map { $0 > now } ?? false
        let hasMeaningfulTranscript = liveSegments.contains {
            $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // Supporting signal, independent of the calendar auto-stop setting: past the
        // event's end the question comes sooner. It is an ask, never a stop.
        let calendarEventEnded = selectedCalendarEvent?.endDate.map { $0 < now } ?? false

        guard Self.shouldOfferSmartQuietPrompt(
            hasMeaningfulTranscript: hasMeaningfulTranscript,
            transcriptGap: transcriptGap,
            audioGap: audioGap,
            autoStopMinutes: autoStopMinutes,
            crossedCommonBoundary: crossedBoundary,
            calendarEventEnded: calendarEventEnded,
            alreadyPromptedThisQuietEpisode: smartQuietEpisodePrompted,
            isSuppressed: isSuppressed
        ) else { return }

        smartQuietEpisodePrompted = true
        let quietMinutes = max(1, Int(transcriptGap / 60))
        presentSmartMeetingPrompt(
            SmartMeetingPrompt(
                id: "quiet-\(currentMeeting?.id.uuidString ?? UUID().uuidString)",
                kind: .quiet,
                title: "Has this meeting ended?",
                message: "No speech for \(quietMinutes) minute\(quietMinutes == 1 ? "" : "s").",
                eventID: nil,
                countdown: nil
            )
        )
    }

    enum SmartMeetingActivitySource {
        /// Interim or final words arrived: someone is talking.
        case transcript
        /// The capture level crossed the speech threshold: could be talking, could be a fan.
        case audioLevel
    }

    /// While transcription is healthy, words are the evidence of speech and the raw level
    /// is not: a noise burst must not dismiss the "has this meeting ended?" question or
    /// forget a "Keep recording" answer. With the pipeline down, the level is all there is.
    nonisolated static func audioLevelActivityResetsQuietEpisode(pipelineHealthy: Bool) -> Bool {
        !pipelineHealthy
    }

    private func noteSmartMeetingActivity(source: SmartMeetingActivitySource) {
        if source == .audioLevel,
           !Self.audioLevelActivityResetsQuietEpisode(pipelineHealthy: audioRecoveryState == .healthy) {
            // Conservative exception: speech-like audio still cancels an automatic
            // calendar handoff countdown, which is a silent split.
            if let prompt = smartMeetingPrompt, prompt.kind == .calendar, prompt.countdown != nil {
                cancelSmartMeetingCountdown(keepPrompt: true)
            }
            return
        }
        smartMeetingSuppressedUntil = nil
        smartQuietEpisodePrompted = false
        guard let prompt = smartMeetingPrompt else { return }
        switch prompt.kind {
        case .quiet:
            clearSmartMeetingPrompt()
        case .calendar:
            if prompt.countdown != nil {
                cancelSmartMeetingCountdown(keepPrompt: true)
            }
        case .callEnd:
            // Speech resumed after the call ended: treat like the quiet ask. If quiet
            // returns, the fallback prompt machinery re-raises the question later.
            clearSmartMeetingPrompt()
        case .callStart, .callTransition, .calendarNoShow, .association:
            // Driven by another app's lifecycle, not by our audio activity.
            break
        }
    }

    private func presentSmartMeetingPrompt(_ prompt: SmartMeetingPrompt) {
        guard smartMeetingPrompt != prompt else { return }
        #if os(macOS)
        clearRecordingNudge()
        #endif
        clearSmartMeetingNotification()
        smartMeetingPromptToken = UUID().uuidString
        smartMeetingPromptRecordingID = currentMeeting?.id
        smartMeetingPrompt = prompt
        sendSmartMeetingNotificationIfNeeded(prompt)
    }

    func clearSmartMeetingPrompt() {
        clearSmartMeetingNotification()
        smartMeetingPrompt = nil
        smartMeetingPromptToken = UUID().uuidString
        smartMeetingPromptRecordingID = nil
        pendingAssociationApp = nil
        pendingAssociationEvent = nil
    }

    func keepRecordingFromSmartMeetingPrompt() {
        guard let prompt = smartMeetingPrompt else { return }
        if let eventID = prompt.eventID {
            dismissedAutoStartEventIDs.insert(eventID)
        } else {
            smartMeetingSuppressedUntil = Date().addingTimeInterval(5 * 60)
        }
        #if os(macOS)
        if prompt.kind == .callEnd || prompt.kind == .callTransition {
            // Keeping after a call-end ask also holds off the automatic call-end path,
            // and deliberately survives resumed speech.
            suppressAutoCallEndUntil = Date().addingTimeInterval(5 * 60)
        }
        #endif
        clearSmartMeetingPrompt()
    }

    func remindSmartMeetingPromptInTwoMinutes() {
        guard let eventID = smartMeetingPrompt?.eventID else { return }
        smartMeetingSnoozedUntilByEventID[eventID] = Date().addingTimeInterval(2 * 60)
        clearSmartMeetingPrompt()
    }

    func endMeetingFromSmartPrompt() {
        guard smartMeetingPrompt != nil, smartMeetingPromptRecordingID == currentMeeting?.id else { return }
        clearSmartMeetingPrompt()
        finishCurrentMeeting(then: .returnHome)
    }

    // MARK: - Call lifecycle detection (macOS)
    #if os(macOS)

    private func setupCallLifecycleMonitoring() {
        if callActivityMonitor == nil {
            let monitor = CallActivityMonitor()
            monitor.onSnapshot = { [weak self] snapshot in
                self?.handleCallActivitySnapshot(snapshot)
            }
            callActivityMonitor = monitor
        }
        installSleepWakeObserversIfNeeded()
        updateCallActivityMonitoringState()
    }

    private func updateCallActivityMonitoringState() {
        guard let monitor = callActivityMonitor else { return }
        if smartMeetingsEnabled {
            monitor.start()
        } else {
            monitor.stop()
        }
    }

    private func installSleepWakeObserversIfNeeded() {
        guard !sleepWakeObserversInstalled else { return }
        sleepWakeObserversInstalled = true
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWillSleep() }
        }
        center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemDidWake() }
        }
    }

    private func handleSystemWillSleep() {
        // Sleep ends the deliberation, but macOS may suspend async save/report work started
        // now — so record the decision and run the actual finalization on wake, when the
        // durable transaction can complete. The monitor pauses so a sleeping Mac takes no
        // HAL wakeups.
        if endingGrace != nil {
            endingGraceTimer?.invalidate()
            endingGraceTimer = nil
            finalizeGraceOnWake = true
            DebugLogger.shared.log(.app, "ending_grace_deferred_to_wake")
        }
        callActivityMonitor?.stop()
    }

    private func handleSystemDidWake() {
        updateCallActivityMonitoringState()
        recheckGoogleCalendarStatusIfNeeded(trigger: "wake")
        if finalizeGraceOnWake {
            finalizeGraceOnWake = false
            finalizeEndingGrace(trigger: "wake_after_sleep", markAutoStopped: true)
        }
    }

    /// Internal (not private) so handoff tests can feed synthetic call snapshots.
    func handleCallActivitySnapshot(_ snapshot: CallActivitySnapshot) {
        let previous = latestCallSnapshot
        latestCallSnapshot = snapshot
        if previous == nil || !snapshot.hasSameCalls(as: previous!) {
            // Known-app display names only — bounded by the directory, never raw bundle IDs.
            let names = snapshot.activeCalls.map(\.displayName).joined(separator: ", ")
            DebugLogger.shared.log(.app, "call_activity_changed [\(names)] health=\(snapshot.health.rawValue)")
        }
        guard smartMeetingsEnabled else { return }
        guard snapshot.isFresh(at: Date()) else { return }

        let nowAbsolute = CFAbsoluteTimeGetCurrent()
        let transcriptGap = lastTranscriptReceivedAt > 0
            ? nowAbsolute - lastTranscriptReceivedAt
            : .infinity
        let context = CallLifecycleContext(
            isRecording: isRecording || isStartingMeeting || isResumingRecording || currentMeeting != nil,
            smartMeetingsEnabled: smartMeetingsEnabled,
            hasMeaningfulContent: !liveSegments.isEmpty,
            recordingDuration: recordingDuration,
            transcriptGap: transcriptGap,
            audioGap: audioActivityGap(at: nowAbsolute),
            isInEndingGrace: endingGrace != nil
        )
        let events = callLifecycleEngine.ingest(snapshot: snapshot, context: context)
        for event in events {
            handleCallLifecycleEvent(event)
        }
        if autoStartIsWaitingForCall, pendingAutoStartEvent != nil {
            checkAutoStart()
        }
    }

    private func handleCallLifecycleEvent(_ event: CallLifecycleEvent) {
        switch event {
        case .offerStartPrompt(let app):
            guard recordingUnavailableReason == nil else { return }
            guard currentMeeting == nil, !isRecording, !isStartingMeeting, !isResumingRecording, !requiresForceUpdate, hasAcceptedTerms,
                  pendingAutoStartEvent == nil else {
                // Not showable right now (stopped session open, terms gate, calendar start
                // pending…). Un-mark it so the same call is offered once the gate clears.
                callLifecycleEngine.noteStartPromptNotShown(bundleID: app.bundleID)
                return
            }
            startPromptApp = app
            DebugLogger.shared.log(.app, "supported_call_started (\(app.displayName))")
            presentSmartMeetingPrompt(
                SmartMeetingPrompt(
                    id: "call-start-\(app.bundleID)",
                    kind: .callStart,
                    title: "Meeting detected",
                    message: "Take notes with Miniti",
                    eventID: nil,
                    countdown: nil
                )
            )

        case .clearStartPrompt:
            if smartMeetingPrompt?.kind == .callStart {
                clearSmartMeetingPrompt()
            }
            startPromptApp = nil
            DebugLogger.shared.log(.app, "start_prompt_cleared")

        case .beginEndingGrace(let app, let askOnly):
            guard isRecording, endingGrace == nil, !isFinalizingMeeting else { return }
            if let until = suppressAutoCallEndUntil, until > Date() { return }
            DebugLogger.shared.log(.app, "associated_call_missing (\(app.displayName), askOnly=\(askOnly))")
            if askOnly {
                presentCallEndAskPrompt(app: app)
            } else {
                requestEndingGrace(app: app)
            }

        case .cancelEndCandidate:
            DebugLogger.shared.log(.app, "end_candidate_cancelled_reactivated")

        case .reactivateDuringGrace:
            cancelEndingGrace(reason: .reactivated)

        case .adoptExpectedCall(let app):
            // Join / calendar-link start, or a plain start followed by a call within the
            // inferred window: the call that appeared is this recording's own call.
            // Nothing to show; end detection now tracks it (inferred: ask-only).
            let inferred = callLifecycleEngine.associationSource == .adoptedInferred
            DebugLogger.shared.log(.app, inferred ? "inferred_call_adopted (\(app.displayName))" : "expected_call_adopted (\(app.displayName))")
            refreshEnvironmentContextEvidence()

        case .offerAssociation(let app):
            guard isRecording, smartMeetingPrompt == nil else { return }
            presentSmartMeetingPrompt(.init(id: "associate-call-" + UUID().uuidString, kind: .association,
                title: "Use this call for the current meeting?",
                message: "Call activity appeared in \(app.displayName). Your recording is continuing.", eventID: nil, countdown: nil))
            pendingAssociationApp = app

        case .offerTransition(let app):
            guard isRecording, endingGrace == nil, smartMeetingPrompt == nil else { return }
            DebugLogger.shared.log(.app, "transition_candidate (\(app.displayName))")
            presentSmartMeetingPrompt(
                SmartMeetingPrompt(
                    id: "call-transition-\(app.bundleID)",
                    kind: .callTransition,
                    title: "New meeting detected",
                    message: "End the current meeting and start a new one?",
                    eventID: nil,
                    countdown: nil
                )
            )
        }
    }

    /// `Take notes` from the call-start prompt: applies an unambiguous nearby calendar
    /// event's context before transcription connects and associates the recording with
    /// the detected application.
    func startMeetingFromDetectedCall() {
        guard let app = startPromptApp else {
            clearSmartMeetingPrompt()
            return
        }
        clearSmartMeetingPrompt()
        startPromptApp = nil
        pendingCallAssociationApp = app
        let event = unambiguousCurrentCalendarEvent()
        DebugLogger.shared.log(.app, "start_prompt_accepted (\(app.displayName), calendar=\(event != nil))")
        if let event {
            _ = startNewMeeting(calendarEvent: event)
        } else {
            _ = startNewMeeting()
        }
    }

    /// `Not now` from the call-start prompt: suppress until this uninterrupted call ends.
    func dismissDetectedCallStartPrompt() {
        if let app = startPromptApp {
            callLifecycleEngine.noteStartPromptDismissed(bundleID: app.bundleID)
        }
        startPromptApp = nil
        DebugLogger.shared.log(.app, "start_prompt_dismissed")
        clearSmartMeetingPrompt()
    }

    /// Exactly one calendar event whose window (5 minutes early through its end) contains
    /// now; anything ambiguous returns nil and the meeting starts without calendar context.
    private func unambiguousCurrentCalendarEvent(now: Date = Date()) -> MinitiAPIService.CalendarEvent? {
        let candidates = todayEvents.filter { event in
            guard let start = event.startDate, let end = event.endDate else { return false }
            return start.addingTimeInterval(-5 * 60) <= now && now < end
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private func presentCallEndAskPrompt(app: ActiveCallApplication) {
        guard smartMeetingPrompt?.kind != .callEnd else { return }
        presentSmartMeetingPrompt(
            SmartMeetingPrompt(
                id: "call-end-\(app.bundleID)",
                kind: .callEnd,
                title: app.confidence == .browser
                    ? "Browser call activity changed"
                    : "\(app.displayName) call ended",
                message: "Has this meeting finished?",
                eventID: nil,
                countdown: nil
            )
        )
    }

    // MARK: - Ending grace (deferred stop)

    /// Visibility rule: the countdown must be visible somewhere, or the automatic end
    /// degrades to an ask-first prompt. `NSApp.isActive` is not proof — only Settings may
    /// be open — so the main-window check looks for the identified main window itself.
    /// Menu bar and floating indicator preferences are stored by their owning surfaces;
    /// absent keys mean their default-on state.
    private func graceCountdownHasVisibleSurface() -> Bool {
        let mainWindowVisible = NSApp.windows.contains {
            $0.identifier == AppDelegate.mainWindowIdentifier && $0.isVisible && !$0.isMiniaturized
        }
        if mainWindowVisible { return true }
        let defaults = UserDefaults.standard
        let menuBarVisible = defaults.object(forKey: "showInMenuBar") == nil
            ? true : defaults.bool(forKey: "showInMenuBar")
        let indicatorVisible = defaults.object(forKey: "showRecordingIndicator") == nil
            ? true : defaults.bool(forKey: "showRecordingIndicator")
        return menuBarVisible || indicatorVisible
    }

    private func requestEndingGrace(app: ActiveCallApplication) {
        if graceCountdownHasVisibleSurface() {
            startEndingGrace(app: app)
            return
        }
        // No countdown surface. A notification can carry the countdown, but only when the
        // app is inactive — foreground notifications are suppressed by default, so a
        // technically-active app with no visible countdown must ask instead of auto-ending.
        guard !isAppInForeground() else {
            DebugLogger.shared.log(.app, "ending_grace_degraded_to_ask (no visible surface)")
            presentCallEndAskPrompt(app: app)
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let authorized = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            Task { @MainActor in
                guard let self else { return }
                if authorized {
                    self.startEndingGrace(app: app)
                } else {
                    DebugLogger.shared.log(.app, "ending_grace_degraded_to_ask (no visible surface)")
                    self.presentCallEndAskPrompt(app: app)
                }
            }
        }
    }

    private func startEndingGrace(app: ActiveCallApplication) {
        guard isRecording, endingGrace == nil, !isFinalizingMeeting else { return }
        if let until = suppressAutoCallEndUntil, until > Date() { return }
        clearRecordingNudge()
        audioCaptureService?.suspendSending()
        endingGraceSuspendedAt = Date()
        let deadline = Date().addingTimeInterval(Self.endingGraceDuration)
        endingGrace = EndingGraceState(
            appBundleID: app.bundleID,
            appDisplayName: app.displayName,
            deadline: deadline,
            remainingSeconds: Int(Self.endingGraceDuration)
        )
        // Grace supersedes any pending quiet/transition prompt.
        clearSmartMeetingPrompt()
        endingGraceTimer?.invalidate()
        endingGraceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickEndingGrace()
            }
        }
        DebugLogger.shared.log(.app, "ending_grace_started (\(app.displayName))")
        sendEndingGraceNotificationIfNeeded(app: app)
    }

    private func tickEndingGrace() {
        guard var grace = endingGrace else { return }
        let remaining = grace.deadline.timeIntervalSinceNow
        if remaining <= 0 {
            finalizeEndingGrace(trigger: "timeout", markAutoStopped: true)
        } else {
            grace.remainingSeconds = Int(remaining.rounded(.up))
            endingGrace = grace
        }
    }

    /// `Keep recording` during grace: resume on the same socket and hold off automatic
    /// ending for a while so the countdown the person just cancelled does not re-arm.
    func keepRecordingFromEndingGrace() {
        cancelEndingGrace(reason: .kept)
    }

    /// `End now` during grace: run the normal finish immediately, without the auto-stop banner.
    func endEndingGraceNow() {
        finalizeEndingGrace(trigger: "end_now", markAutoStopped: false)
    }

    enum EndingGraceCancelReason {
        case kept
        case reactivated
        case smartMeetingsDisabled
    }

    func cancelEndingGrace(reason: EndingGraceCancelReason) {
        guard endingGrace != nil else { return }
        endingGraceTimer?.invalidate()
        endingGraceTimer = nil
        endingGrace = nil
        finalizeGraceOnWake = false
        clearEndingGraceNotification()
        // Deepgram's clock is driven by received samples and paused with them; keep the
        // socket-to-meeting timeline offset honest about the wall-clock gap.
        if let suspendedAt = endingGraceSuspendedAt {
            let gap = Date().timeIntervalSince(suspendedAt)
            deepgramTimelineOffset += gap
            audioCaptureService?.skipSourceCapturePause(gap)
            deepgramService?.skipCapturePause()
        }
        endingGraceSuspendedAt = nil
        audioCaptureService?.resumeSending()
        switch reason {
        case .kept:
            suppressAutoCallEndUntil = Date().addingTimeInterval(5 * 60)
            DebugLogger.shared.log(.app, "ending_grace_kept")
        case .reactivated:
            DebugLogger.shared.log(.app, "end_candidate_cancelled_reactivated")
        case .smartMeetingsDisabled:
            DebugLogger.shared.log(.app, "ending_grace_cancelled_smart_meetings_off")
        }
    }

    private func finalizeEndingGrace(trigger: String, markAutoStopped: Bool) {
        guard endingGrace != nil else { return }
        endingGraceTimer?.invalidate()
        endingGraceTimer = nil
        endingGrace = nil
        endingGraceSuspendedAt = nil
        finalizeGraceOnWake = false
        clearEndingGraceNotification()
        callLifecycleEngine.noteRecordingEnded()
        if markAutoStopped {
            wasAutoStopped = true
            autoStopReason = .callEnded
        }
        DebugLogger.shared.log(.app, "ending_grace_completed (trigger=\(trigger))")
        // stopCapture inside stopRecording resets the send suspension; the existing durable
        // finish/save/finalization transaction runs exactly once from here.
        stopRecording()
    }

    private static let endingGraceNotificationIdentifier = "miniti.smart-meeting.call-grace"
    private var currentGraceNotificationIdentifier: String?

    private func sendEndingGraceNotificationIfNeeded(app: ActiveCallApplication) {
        guard MacNotificationRoutingPolicy.shouldMirrorToSystem(
            isAppActive: isAppInForeground(),
            recordingIndicatorEnabled: showRecordingIndicator
        ) else { return }
        let title = app.confidence == .browser
            ? "Browser call ended"
            : "\(app.displayName) call ended"
        let body = "Finishing in \(Int(Self.endingGraceDuration))s. Keep recording to continue."
        // Hoisted out of the @Sendable closure: these are main-actor-isolated statics.
        let category = Self.smartMeetingNotificationCategory + ".call-grace"
        guard let grace = endingGrace, let recordingID = currentMeeting?.id.uuidString else { return }
        let token = String(grace.deadline.timeIntervalSince1970)
        let identifier = Self.endingGraceNotificationIdentifier + "." + recordingID + "." + token
        currentGraceNotificationIdentifier = identifier
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard let self, self.currentMeeting?.id.uuidString == recordingID, self.endingGrace?.deadline == grace.deadline,
                  settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title; content.body = body; content.sound = .default
            content.categoryIdentifier = category
            content.userInfo = ["promptToken": token, "recordingID": recordingID]
            do { try await center.add(.init(identifier: identifier, content: content, trigger: nil)) }
            catch { DebugLogger.shared.log(.app, "Ending grace notification could not be delivered") }
            if self.currentMeeting?.id.uuidString != recordingID || self.endingGrace?.deadline != grace.deadline {
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        }
    }

    private func clearEndingGraceNotification() {
        let center = UNUserNotificationCenter.current()
        guard let identifier = currentGraceNotificationIdentifier else { return }
        currentGraceNotificationIdentifier = nil
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    #endif


    enum AutoStopDecision: Equatable {
        case keepRecording
        /// Silence for the configured auto-stop window.
        case silence
        /// Silence for the shorter window that applies once the calendar event has ended.
        case calendarSilence
        /// Audio kept flowing but no transcript came back for far longer than the silence
        /// window — the pipeline is dead rather than the room being quiet.
        case stalledPipeline
    }

    /// How recently audio must have been loud enough to count as "still an active meeting".
    /// Two auto-stop ticks, so a single quiet sample can't flip the decision.
    nonisolated static let autoStopAudioActivityWindow: TimeInterval = 60
    /// Multiple of the silence window we tolerate before giving up on a stalled pipeline.
    nonisolated static let autoStopStalledPipelineMultiplier: Double = 3

    /// Pure auto-stop decision. `audioGap` is seconds since audio was last loud enough to be
    /// speech (`.infinity` if never), `transcriptGap` is seconds since the last transcript.
    nonisolated static func evaluateAutoStop(
        transcriptGap: TimeInterval,
        audioGap: TimeInterval,
        autoStopMinutes: Int,
        calendarEventEnded: Bool
    ) -> AutoStopDecision {
        let configuredWindow = autoStopMinutes > 0 ? Double(autoStopMinutes) * 60.0 : 0
        let silenceWindow: TimeInterval
        if calendarEventEnded {
            silenceWindow = configuredWindow > 0 ? min(configuredWindow, 120) : 120
        } else {
            guard configuredWindow > 0 else { return .keepRecording }
            silenceWindow = configuredWindow
        }

        // Audio still arriving means the transcript pipeline stalled (Deepgram dropped, system
        // audio not captured) rather than the meeting going quiet. Stopping here would kill a
        // live meeting under a misleading "no speech detected" label, so hold off and let
        // checkTranscriptHealth() reconnect — but still give up eventually so a permanently
        // dead pipeline can't record forever.
        if audioGap < autoStopAudioActivityWindow {
            return transcriptGap >= silenceWindow * autoStopStalledPipelineMultiplier
                ? .stalledPipeline
                : .keepRecording
        }

        guard transcriptGap >= silenceWindow else { return .keepRecording }
        return calendarEventEnded ? .calendarSilence : .silence
    }

    /// Smart meetings prompts before the existing silence auto-stop point, while keeping enough
    /// quiet time to avoid interrupting ordinary pauses in conversation.
    nonisolated static func smartMeetingQuietThreshold(autoStopMinutes: Int) -> TimeInterval {
        switch autoStopMinutes {
        case 3: return 2 * 60
        case 5: return 3 * 60
        case 10, 15: return 5 * 60
        default: return 5 * 60
        }
    }

    /// A common half-hour boundary can bring the prompt forward, but only for an established
    /// meeting and a quiet period that began before the boundary.
    nonisolated static func quietPeriodCrossedCommonMeetingBoundary(
        quietStartedAt: Date,
        now: Date,
        recordingDuration: TimeInterval,
        calendar: Calendar = .current
    ) -> Bool {
        guard recordingDuration >= 15 * 60,
              now.timeIntervalSince(quietStartedAt) >= 2 * 60 else { return false }

        var boundary = calendar.dateInterval(of: .hour, for: quietStartedAt)?.start ?? quietStartedAt
        if boundary <= quietStartedAt {
            boundary = calendar.date(byAdding: .minute, value: 30, to: boundary) ?? boundary
        }
        while boundary <= now {
            let minute = calendar.component(.minute, from: boundary)
            if (minute == 0 || minute == 30), boundary > quietStartedAt {
                return true
            }
            boundary = calendar.date(byAdding: .minute, value: 30, to: boundary) ?? now.addingTimeInterval(1)
        }
        return false
    }

    /// Which "speech-like audio" gap the quiet prompt should trust. Deepgram's VAD is
    /// speech-specific; the capture level counts fans, keyboards and traffic as activity
    /// and kept the prompt from ever maturing in a normal room. The VAD only exists while
    /// the socket is alive and delivering, so a degraded pipeline falls back to the level.
    nonisolated static func smartMeetingSpeechGap(
        pipelineHealthy: Bool,
        speechGap: TimeInterval?,
        levelGap: TimeInterval
    ) -> TimeInterval {
        guard pipelineHealthy, let speechGap else { return levelGap }
        return speechGap
    }

    /// Quiet threshold once the meeting's calendar event has ended: the same two minutes
    /// the calendar-aware auto-stop uses, applied to the ask.
    nonisolated static let smartMeetingCalendarEndedQuietThreshold: TimeInterval = 2 * 60

    nonisolated static func shouldOfferSmartQuietPrompt(
        hasMeaningfulTranscript: Bool,
        transcriptGap: TimeInterval,
        audioGap: TimeInterval,
        autoStopMinutes: Int,
        crossedCommonBoundary: Bool,
        calendarEventEnded: Bool = false,
        alreadyPromptedThisQuietEpisode: Bool,
        isSuppressed: Bool
    ) -> Bool {
        guard hasMeaningfulTranscript,
              !alreadyPromptedThisQuietEpisode,
              !isSuppressed else { return false }
        var threshold = crossedCommonBoundary
            ? 2 * 60
            : smartMeetingQuietThreshold(autoStopMinutes: autoStopMinutes)
        if calendarEventEnded {
            threshold = min(threshold, smartMeetingCalendarEndedQuietThreshold)
        }
        return transcriptGap >= threshold && audioGap >= threshold
    }

    enum TranscriptHealthAction: Equatable {
        case none
        /// The socket claims to be connected but no words are coming back.
        case reconnectStarvation
        /// Reconnect attempts already gave up and the socket is still down while audio flows.
        case reconnectAfterExhaustion
    }

    /// Why a transcript gap is being acted on (3.10.0 TG1). The raw values are the `gap_reason` the
    /// backend reads; provider speech detection alone does not prove intelligible speech was lost.
    enum TranscriptGapReason: String, Equatable {
        /// Deepgram sent nothing at all while audio was being captured.
        case deadSocket = "dead_socket"
        /// Deepgram reported speech after the last words, and no words followed.
        case speechWithoutWords = "speech_without_words"
        /// Loud audio, a live socket, no speech reported and no words: the slow fallback.
        case neither
    }

    struct SocketTranscriptHealth: Equatable {
        var action: TranscriptHealthAction
        var reason: TranscriptGapReason?
        static let none = SocketTranscriptHealth(action: .none, reason: nil)
    }

    /// A socket that is being sent audio answers at least every 1.2 seconds, with empty results
    /// for non-speech (measured 2026-11-14, `scripts/stall-probe`). Ten seconds of nothing is dead.
    nonisolated static let deadSocketSilence: TimeInterval = 10
    /// Minimum gap for suspected speech-without-words diagnostics, not a fast reset trigger.
    nonisolated static let speechWithoutWordsGap: TimeInterval = 20
    /// Two provider speech events classify suspected gaps for diagnostics, not proof of an outage.
    nonisolated static let speechEventsForStall = 2
    /// The slow fallback: loud audio and a live socket with nothing else to go on.
    nonisolated static let transcriptFallbackGap: TimeInterval = 120

    /// Transcript health on the Deepgram socket (3.11.0 FX1). Two recovery paths:
    ///
    /// 1. *Dead socket*: no message of any kind for 10 seconds while audio capture is flowing. Timed
    ///    from connect, so a socket that never answers is caught. This is direct and sooner than the
    ///    old rule, and it never fires on silence or noise, because a live socket keeps answering.
    /// 2. *Slow fallback*: recent loud audio and no words on a responding socket, once words have
    ///    been seen in this recording: no sooner than 120 seconds. SpeechStarted can also fire on
    ///    noise (reproduced with mono and stereo on 2026-11-16), so it cannot justify a faster reset.
    ///    Before the first words, a responsive socket is allowed to keep waiting. A real recognition
    ///    stall on a live socket therefore recovers more slowly than a dead connection.
    ///
    /// The backoff between reconnects that bring no words, and the retry after the reconnect ladder
    /// gave up, are as before. On-device transcription has no socket and keeps
    /// `evaluateTranscriptHealth`.
    nonisolated static func evaluateSocketTranscriptHealth(
        socketSilence: TimeInterval,
        captureFlowing: Bool,
        speechEventsSinceWords: Int,
        sinceFirstSpeechAfterWords: TimeInterval,
        wordsSeen: Bool,
        transcriptGap: TimeInterval,
        audioGap: TimeInterval,
        sinceLastRecoveryAttempt: TimeInterval,
        consecutiveRecoveries: Int = 0,
        isConnected: Bool,
        isConnecting: Bool,
        hasPendingReconnect: Bool
    ) -> SocketTranscriptHealth {
        guard !hasPendingReconnect, !isConnecting else { return .none }
        guard isConnected else {
            // The reconnect ladder gave up and nothing is retrying: unchanged.
            let action = evaluateTranscriptHealth(
                transcriptGap: transcriptGap, audioGap: audioGap, sinceLastRecoveryAttempt: sinceLastRecoveryAttempt,
                consecutiveRecoveries: consecutiveRecoveries, isConnected: false, isConnecting: false, hasPendingReconnect: false)
            return action == .none ? .none : .init(action: action, reason: captureFlowing ? .deadSocket : .neither)
        }
        func due(base: TimeInterval) -> Bool {
            sinceLastRecoveryAttempt > transcriptRecoveryCooldown(base: base, consecutiveRecoveries: consecutiveRecoveries)
        }
        if captureFlowing, socketSilence >= deadSocketSilence {
            return due(base: transcriptStarvationCooldown) ? .init(action: .reconnectStarvation, reason: .deadSocket) : .none
        }
        guard wordsSeen,
              audioGap < transcriptHealthAudioActivityWindow,
              transcriptGap > transcriptFallbackGap,
              audioGap + transcriptFinalizeLatencyMargin < transcriptGap,
              due(base: transcriptFallbackGap) else { return .none }
        let reason: TranscriptGapReason = speechEventsSinceWords >= speechEventsForStall
            && sinceFirstSpeechAfterWords >= speechWithoutWordsGap ? .speechWithoutWords : .neither
        return .init(action: .reconnectStarvation, reason: reason)
    }

    /// What the app saw during one stretch without words, and the recording's running totals
    /// (3.10.0 TG1.2). Counted across the forced reconnects inside one gap: the service's counters
    /// never reset, and this keeps their values at the last words. Numbers only, no text and no levels.
    struct TranscriptGapEvidence: Equatable {
        private(set) var gapStartedAt: CFAbsoluteTime = 0
        private(set) var recordingStartedAt: CFAbsoluteTime = 0
        private(set) var wordsSeen = false
        private(set) var firstSpeechAfterWordsAt: CFAbsoluteTime?
        private(set) var forcedReconnects = 0
        /// Seconds in this recording with a dead socket while audio was captured.
        private(set) var deadSocketSeconds: Double = 0
        /// Seconds in this recording where Deepgram had reported speech and no words came.
        private(set) var speechWithoutWordsSeconds: Double = 0
        /// The full length of the last gap that needed a forced reconnect, once words returned.
        private(set) var lastClosedGapSeconds: Double?
        private var speechBase = 0, emptyBase = 0
        private var audioBase: Double = 0
        private var lastSampleAt: CFAbsoluteTime?
        /// Since when capture has been continuously seen flowing; nil while it is not.
        private var captureFlowingSince: CFAbsoluteTime?
        private var lastSampleHadCapture = false
        private var lastSampleWasConnected = false
        private var lastSampleConnection: UInt64 = 0
        private var lastSilenceTickAt: CFAbsoluteTime?
        // Each total is made of observed intervals between two consecutive ticks, both with capture
        // flowing and no more than `longestObservedTick` apart. An interval waits in one of these
        // until its state is proved (the socket is dead, or the stall is real) and is then credited
        // to that total only, so no second is counted twice or in both totals.
        private var pendingSilentSeconds: Double = 0
        private var pendingSpeechSeconds: Double = 0
        /// The part of `pendingSilentSeconds` that came after speech was reported. If the socket
        /// answers before it is proved dead, that part was speech without words, not a dead socket.
        private var pendingSilentSpeechSeconds: Double = 0
        /// Ticks come every 4 seconds. A longer pause than this means the app was not watching.
        static let longestObservedTick: TimeInterval = 15

        mutating func begin(at now: CFAbsoluteTime, speech: Int, empty: Int, audio: Double) {
            self = TranscriptGapEvidence()
            gapStartedAt = now; recordingStartedAt = now
            speechBase = speech; emptyBase = empty; audioBase = audio
        }

        /// Words arrived: the gap, if any, is over.
        mutating func words(at now: CFAbsoluteTime, speech: Int, empty: Int, audio: Double) {
            if forcedReconnects > 0 { lastClosedGapSeconds = max(0, now - gapStartedAt) }
            wordsSeen = true
            gapStartedAt = now
            firstSpeechAfterWordsAt = nil
            forcedReconnects = 0
            pendingSpeechSeconds = 0
            pendingSilentSeconds = 0
            pendingSilentSpeechSeconds = 0
            speechBase = speech; emptyBase = empty; audioBase = audio
        }

        mutating func forcedReconnect() { forcedReconnects += 1 }
        mutating func takeClosedGap() -> Double? { defer { lastClosedGapSeconds = nil }; return lastClosedGapSeconds }

        func speechEvents(_ current: Int) -> Int { max(0, current - speechBase) }
        func emptyResults(_ current: Int) -> Int { max(0, current - emptyBase) }
        func audioSeconds(_ current: Double) -> Double { max(0, current - audioBase) }
        func sinceFirstSpeech(at now: CFAbsoluteTime) -> TimeInterval {
            firstSpeechAfterWordsAt.map { max(0, now - $0) } ?? 0
        }

        /// How long the socket has sent nothing while there was audio to send, in seconds. Zero when
        /// the socket is not up or capture is not flowing. Call once per health tick, before `sample`.
        /// The clock restarts whenever capture was not flowing, and after a pause the app did not
        /// observe (a suspension), so neither is ever counted against the socket.
        mutating func socketSilence(at now: CFAbsoluteTime, lastMessageAt: CFAbsoluteTime, isConnected: Bool, captureFlowing: Bool) -> TimeInterval {
            let unobserved = lastSilenceTickAt.map { now - $0 > Self.longestObservedTick || now < $0 } ?? false
            lastSilenceTickAt = now
            guard captureFlowing else { captureFlowingSince = nil; return 0 }
            if unobserved || captureFlowingSince == nil { captureFlowingSince = now }
            guard isConnected, lastMessageAt > 0, let flowingSince = captureFlowingSince else { return 0 }
            return max(0, now - max(lastMessageAt, flowingSince))
        }

        /// One health tick. Adds to the recording's totals and notes when speech was first reported
        /// after the last words. The totals are sampled at the ticks and meant to under-count: only
        /// intervals with capture flowing at both ticks, and with the same connection state at both,
        /// are counted, each at most once and in one total. Capture is checked at the ticks only, so
        /// an interruption that begins and ends between two ticks is not seen and can be counted. `connection` is the service's
        /// `connectivityRevision`, which changes whenever the socket goes up or down and not for a
        /// connection attempt that never opened.
        mutating func sample(at now: CFAbsoluteTime, speech: Int, socketSilence: TimeInterval, isConnected: Bool,
                             captureFlowing: Bool, connection: UInt64 = 0) {
            let events = speechEvents(speech)
            let hadSpeech = firstSpeechAfterWordsAt != nil
            if events > 0, !hadSpeech { firstSpeechAfterWordsAt = now }
            let sinceLast = lastSampleAt.map { now - $0 }
            let hadCapture = lastSampleHadCapture
            // The socket was in one state for the whole interval only if both ends agree and it did
            // not go up or down between them. Otherwise when it changed is unknown.
            let steady = isConnected == lastSampleWasConnected && connection == lastSampleConnection
            lastSampleAt = now
            lastSampleHadCapture = captureFlowing
            lastSampleWasConnected = isConnected
            lastSampleConnection = connection
            // The socket answered, or the interval cannot be judged: what was waiting as possible
            // dead socket time was not that. The part after speech was reported is still time
            // without words.
            func releaseSilent() {
                pendingSpeechSeconds += pendingSilentSpeechSeconds
                pendingSilentSeconds = 0
                pendingSilentSpeechSeconds = 0
            }
            if let interval = sinceLast, interval >= 0, interval <= Self.longestObservedTick, captureFlowing, hadCapture, steady {
                if !isConnected || socketSilence >= interval {
                    // No socket, or no message in the whole interval: it may turn out to be dead.
                    pendingSilentSeconds += interval
                    if hadSpeech { pendingSilentSpeechSeconds += interval }
                } else {
                    releaseSilent()
                    if hadSpeech { pendingSpeechSeconds += interval }
                }
            } else {
                releaseSilent()
            }
            let dead = captureFlowing && (!isConnected || socketSilence >= AppState.deadSocketSilence)
            let speechGap = captureFlowing && !dead && events >= AppState.speechEventsForStall
                && sinceFirstSpeech(at: now) >= AppState.speechWithoutWordsGap
            if dead {
                // Proved dead: that time is dead socket time and no longer a candidate for the other total.
                deadSocketSeconds += pendingSilentSeconds
                pendingSilentSeconds = 0
                pendingSilentSpeechSeconds = 0
            }
            if speechGap { speechWithoutWordsSeconds += pendingSpeechSeconds; pendingSpeechSeconds = 0 }
        }

        /// There is no audio to send on this tick (capture is down, or sending is suspended).
        mutating func noAudioToSend(at now: CFAbsoluteTime, speech: Int) {
            _ = socketSilence(at: now, lastMessageAt: 0, isConnected: false, captureFlowing: false)
            sample(at: now, speech: speech, socketSilence: 0, isConnected: false, captureFlowing: false)
        }

        /// Fields for `transcript_starvation_detected` and `transcript_reconnect_reattempt`.
        func details(at now: CFAbsoluteTime, reason: TranscriptGapReason, socketSilence: TimeInterval,
                     speech: Int, empty: Int, audio: Double) -> [String: String] {
            func bounded(_ value: Double, _ limit: Int) -> String { String(min(limit, max(0, Int(value.isFinite ? value : Double(limit))))) }
            return [
                "schema_version": "1",
                "gap_reason": reason.rawValue,
                "transcription_engine": "deepgram",
                "socket_silent_seconds": bounded(socketSilence, 86_400),
                "gap_speech_events": String(min(99_999_999, speechEvents(speech))),
                "gap_empty_results": String(min(99_999_999, emptyResults(empty))),
                "gap_audio_seconds": bounded(audioSeconds(audio), 86_400),
                "since_record_seconds": bounded(now - recordingStartedAt, 86_400),
            ]
        }

        /// Totals for `recording_final`.
        var finalDetails: [String: String] {
            ["dead_socket_seconds": String(min(86_400, Int(deadSocketSeconds))),
             "speech_without_words_seconds": String(min(86_400, Int(speechWithoutWordsSeconds)))]
        }
    }

    /// Outer bound on how stale audio activity can be before a transcript gap is just a quiet room.
    nonisolated static let transcriptHealthAudioActivityWindow: TimeInterval = 60
    /// Slack for the delay between someone speaking and Deepgram finalizing those words, so normal
    /// end-of-turn latency never reads as a stall.
    nonisolated static let transcriptFinalizeLatencyMargin: TimeInterval = 5
    /// Transcript gap that counts as starvation while audio is still arriving.
    nonisolated static let transcriptStarvationGap: TimeInterval = 20
    nonisolated static let transcriptStarvationCooldown: TimeInterval = 30
    /// Longer cooldown for retrying after the backoff ladder gave up, so a genuinely dead network
    /// isn't hammered every health tick.
    nonisolated static let transcriptExhaustedRetryCooldown: TimeInterval = 60
    nonisolated static let transcriptRecoveryMaxCooldown: TimeInterval = 600

    /// Cooldown after `consecutiveRecoveries` reconnects that produced no transcript. Reconnecting
    /// isn't free (it drops the socket and resets macOS multichannel speaker identity), so when it
    /// keeps not helping — a room whose ambient noise clears the speech threshold, say — back off
    /// instead of churning every 30s for the rest of the meeting.
    nonisolated static func transcriptRecoveryCooldown(
        base: TimeInterval,
        consecutiveRecoveries: Int
    ) -> TimeInterval {
        let factor = pow(2.0, Double(min(max(consecutiveRecoveries, 0), 5)))
        return min(base * factor, transcriptRecoveryMaxCooldown)
    }

    /// Pure transcript-health decision. Gaps are in seconds, `.infinity` when the corresponding
    /// event has never happened.
    nonisolated static func evaluateTranscriptHealth(
        transcriptGap: TimeInterval,
        audioGap: TimeInterval,
        sinceLastRecoveryAttempt: TimeInterval,
        consecutiveRecoveries: Int = 0,
        isConnected: Bool,
        isConnecting: Bool,
        hasPendingReconnect: Bool
    ) -> TranscriptHealthAction {
        // Judge audio from the level stream's timestamp, never from an instantaneous sample, which
        // is as likely to land in a pause between words as on speech. The signal for a stall is
        // relative rather than absolute: someone spoke *after* the last words came back. Comparing
        // against a fixed recency window instead would reconnect during any ordinary pause that
        // outlasts the starvation gap.
        guard audioGap < transcriptHealthAudioActivityWindow else { return .none }
        guard transcriptGap > transcriptStarvationGap else { return .none }
        guard audioGap + transcriptFinalizeLatencyMargin < transcriptGap else { return .none }
        guard !hasPendingReconnect, !isConnecting else { return .none }

        let base = isConnected ? transcriptStarvationCooldown : transcriptExhaustedRetryCooldown
        let cooldown = transcriptRecoveryCooldown(base: base, consecutiveRecoveries: consecutiveRecoveries)
        guard sinceLastRecoveryAttempt > cooldown else { return .none }

        // Connected but starving means a zombie socket. Not connected with nothing retrying means
        // the backoff ladder has already been exhausted — reconnects are otherwise only triggered
        // by a connection-state *transition*, so without this the transcript stays dead for the
        // rest of the meeting.
        return isConnected ? .reconnectStarvation : .reconnectAfterExhaustion
    }

    /// Words arrived: the current gap, if there was one, is over.
    private func noteTranscriptWordsForGapEvidence() {
        transcriptGapEvidence.words(at: CFAbsoluteTimeGetCurrent(), speech: deepgramService?.speechStartedEventCount ?? 0,
            empty: deepgramService?.emptyResultCount ?? 0, audio: deepgramService?.socketAudioSecondsSent ?? 0)
    }

    /// Seconds since audio was last loud enough to plausibly be speech (`.infinity` if never).
    private func audioActivityGap(at now: CFAbsoluteTime) -> TimeInterval {
        lastAudioActivityAt > 0 ? now - lastAudioActivityAt : .infinity
    }

    private func checkAutoStop() {
        guard isRecording, lastTranscriptReceivedAt > 0 else { return }
        if let smartMeetingSuppressedUntil, smartMeetingSuppressedUntil > Date() {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let transcriptGap = now - lastTranscriptReceivedAt
        let audioGap = audioActivityGap(at: now)

        var calendarEventEnded = false
        if autoStopFromCalendar,
           let event = selectedCalendarEvent,
           let endDate = event.endDate,
           Date() > endDate {
            calendarEventEnded = true
            if !calendarEventEndedWhileRecording {
                calendarEventEndedWhileRecording = true
                DebugLogger.shared.log(.app, "Calendar event ended — using 2-min silence threshold")
            }
        }

        let decision = Self.evaluateAutoStop(
            transcriptGap: transcriptGap,
            audioGap: audioGap,
            autoStopMinutes: autoStopMinutes,
            calendarEventEnded: calendarEventEnded
        )

        switch decision {
        case .keepRecording:
            return
        case .silence:
            DebugLogger.shared.log(.app, "Auto-stop: no transcript activity for \(autoStopMinutes) min")
            autoStopReason = .silence
        case .calendarSilence:
            DebugLogger.shared.log(.app, "Auto-stop: calendar event ended + 2 min silence")
            autoStopReason = .silence
        case .stalledPipeline:
            DebugLogger.shared.log(.app, "Auto-stop: transcript pipeline stalled for \(Int(transcriptGap / 60)) min despite active audio")
            autoStopReason = .stalledPipeline
        }

        wasAutoStopped = true
        stopRecording()
    }
    
    func checkTranscriptHealth(at now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        guard isRecording else { return }
        guard let deepgramService else { return }
        #if os(macOS)
        // Sending is deliberately suspended during ending grace; a transcript gap is expected
        // and must not trigger a starvation reconnect. Nor is the socket's silence its fault.
        guard endingGrace == nil else {
            transcriptGapEvidence.noAudioToSend(at: now, speech: deepgramService.speechStartedEventCount)
            return
        }
        #endif

        let transcriptGap = now - lastTranscriptReceivedAt
        let audioGap = audioActivityGap(at: now)
        if now - lastTranscriptHealthDebugLogAt > 20.0 {
            lastTranscriptHealthDebugLogAt = now
            DebugLogger.shared.log(
                .app,
                "Transcript health: gap=\(String(format: "%.1f", transcriptGap))s, audioGap=\(String(format: "%.1f", audioGap))s, dg=\(deepgramService.connectionState), packets=\(deepgramService.packetsSentCount), micLevel=\(String(format: "%.4f", microphoneLevel)), sysLevel=\(String(format: "%.4f", systemAudioLevel)), micActive=\(audioCaptureService?.isMicActive ?? false), sysActive=\(audioCaptureService?.isSystemAudioActive ?? false), recovery=\(audioRecoveryState)"
            )
        }

        // Words are flowing again — whatever we last did worked, so start the backoff over.
        if transcriptGap < Self.transcriptStarvationGap {
            consecutiveTranscriptRecoveries = 0
        }

        #if os(macOS)
        let micFlowing = captureMicrophone && audioCaptureService?.hasRecentCaptureBuffers(microphone: true, systemAudio: false, at: now) == true
        let systemFlowing = captureSystemAudio && audioCaptureService?.hasRecentCaptureBuffers(microphone: false, systemAudio: true, at: now) == true
        if !micFlowing && !systemFlowing {
            // No audio is being captured, so none is sent and Deepgram answers nothing. That time
            // must not count as socket silence when capture comes back.
            transcriptGapEvidence.noAudioToSend(at: now, speech: deepgramService.speechStartedEventCount)
            updateAudioRecoveryState()
            return
        }
        #endif

        let sinceLastRecoveryAttempt: TimeInterval = lastTranscriptStarvationRecoveryAt > 0
            ? now - lastTranscriptStarvationRecoveryAt
            : .infinity
        let isConnected = deepgramService.connectionState == .connected
        let isConnecting = deepgramService.connectionState == .connecting
        let action: TranscriptHealthAction
        var gapReason: TranscriptGapReason?
        var evidence: [String: String] = [:]
        if sessionTranscribesOnDevice {
            // No socket and no provider speech events: today's rule, with the engine named.
            action = Self.evaluateTranscriptHealth(
                transcriptGap: transcriptGap, audioGap: audioGap, sinceLastRecoveryAttempt: sinceLastRecoveryAttempt,
                consecutiveRecoveries: consecutiveTranscriptRecoveries, isConnected: isConnected,
                isConnecting: isConnecting, hasPendingReconnect: deepgramReconnectTask != nil)
            evidence = ["schema_version": "1", "transcription_engine": "on_device"]
        } else {
            let speech = deepgramService.speechStartedEventCount
            let empty = deepgramService.emptyResultCount
            let audio = deepgramService.socketAudioSecondsSent
            // Any requested source delivering audio means there is audio to transcribe: with one of
            // two Mac sources unavailable the other is still sent, and a socket that stops answering
            // it is just as dead. ("All requested sources healthy" is a different question, for
            // capture recovery.)
            let captureFlowing = (captureMicrophone && audioCaptureService?.hasRecentCaptureBuffers(microphone: true, systemAudio: false, at: now) == true)
                || (captureSystemAudio && audioCaptureService?.hasRecentCaptureBuffers(microphone: false, systemAudio: true, at: now) == true)
            // Silence only means something while a socket is up and there has been audio to send.
            // It is timed from the later of the last message (or connect) and the moment capture
            // was last seen to start flowing, so a pause in capture is never counted against the socket.
            let socketSilence = transcriptGapEvidence.socketSilence(at: now, lastMessageAt: deepgramService.lastSocketMessageAt,
                isConnected: isConnected, captureFlowing: captureFlowing)
            transcriptGapEvidence.sample(at: now, speech: speech, socketSilence: socketSilence, isConnected: isConnected,
                captureFlowing: captureFlowing, connection: deepgramService.connectivityRevision)
            let health = Self.evaluateSocketTranscriptHealth(
                socketSilence: socketSilence,
                captureFlowing: captureFlowing,
                speechEventsSinceWords: transcriptGapEvidence.speechEvents(speech),
                sinceFirstSpeechAfterWords: transcriptGapEvidence.sinceFirstSpeech(at: now),
                wordsSeen: transcriptGapEvidence.wordsSeen,
                transcriptGap: transcriptGap,
                audioGap: audioGap,
                sinceLastRecoveryAttempt: sinceLastRecoveryAttempt,
                consecutiveRecoveries: consecutiveTranscriptRecoveries,
                isConnected: isConnected,
                isConnecting: isConnecting,
                hasPendingReconnect: deepgramReconnectTask != nil)
            action = health.action
            gapReason = health.reason
            if let reason = health.reason {
                evidence = transcriptGapEvidence.details(at: now, reason: reason, socketSilence: socketSilence,
                    speech: speech, empty: empty, audio: audio)
            }
        }

        if action != .none {
            lastTranscriptStarvationRecoveryAt = now
            consecutiveTranscriptRecoveries += 1
            transcriptGapEvidence.forcedReconnect()
            let reason = action == .reconnectStarvation
                ? "transcript starvation"
                : "transcript still dead after reconnect gave up"
            DebugLogger.shared.log(
                .app,
                "Transcript stall detected (\(String(format: "%.1f", transcriptGap))s gap, class=\(gapReason?.rawValue ?? "on_device"), dg=\(deepgramService.connectionState)), reconnecting Deepgram: \(reason)"
            )
            var details = [
                "gap_seconds": String(Self.boundedDiagnosticGap(transcriptGap)),
                "audio_gap_seconds": String(Self.boundedDiagnosticGap(audioGap))
            ]
            details.merge(evidence) { _, new in new }
            enqueueDiagnosticEvent(
                action == .reconnectStarvation
                    ? "transcript_starvation_detected"
                    : "transcript_reconnect_reattempt",
                category: .deepgram,
                level: .warning,
                details: details
            )
            // A socket that is alive may be holding a sentence it has not finished. Ask it to finish
            // before dropping it. A dead socket has nothing to give.
            scheduleDeepgramReconnect(reason: reason,
                finishPendingFirst: isConnected && gapReason != nil && gapReason != .deadSocket)
        }
        
        updateAudioRecoveryState()
    }
    
    func updateAudioRecoveryState() {
        if isRecording { sampleRecordingDiagnostics() }
        if ScreenshotMode.isActive {
            audioRecoveryState = .healthy
            return
        }
        guard isRecording else {
            pendingAudioRecoveryTransitionTask?.cancel()
            pendingAudioRecoveryTransitionTask = nil
            desiredAudioRecoveryState = .healthy
            audioRecoveryState = .healthy
            return
        }
        
        #if os(macOS)
        let requestedSystem = recordingDiagnosticAttempt?.system ?? captureSystemAudio
        #else
        let requestedSystem = false
        #endif
        let requestedMic = recordingDiagnosticAttempt?.microphone ?? captureMicrophone
        let recentCapture = audioCaptureService?.hasRecentCaptureBuffers(microphone: requestedMic, systemAudio: requestedSystem) == true
        if recentCapture { hasObservedRecordingCapture = true }

        if deepgramReconnectTask != nil || deepgramService?.connectionState == .connecting {
            applyAudioRecoveryState(.recovering, activity: deepgramReconnectTask != nil || recordingRecoveryEvidence.generation > 0
                ? .reconnectingTranscription : .connectingTranscription)
            return
        }
        
        if deepgramService?.connectionState == .error {
            applyAudioRecoveryState(.degraded)
            return
        }
        
        #if os(macOS)
        if endingGrace != nil { return }
        #endif
        if let service = deepgramService {
            let observed = recordingRecoveryEvidence.observe(connection: service.diagnosticConnectionGeneration,
                connected: service.connectionState == .connected, transcriptAt: service.transcriptEvidenceUptime,
                recentCapture: recentCapture)
            if observed.connectionRestored { reportRecordingRecovery("recording_connection_restored") }
            if observed.transcriptionResumed { reportRecordingRecovery("recording_transcription_resumed") }
        }
        // Connected transport does not establish capture, on either platform.
        if microphoneCaptureIssue != nil, requestedMic {
            applyAudioRecoveryState(.degraded)
            return
        }
        if !recentCapture {
            let now = CFAbsoluteTimeGetCurrent()
            if systemAudioInactiveSince == 0 { systemAudioInactiveSince = now }
            let restarting = hasObservedRecordingCapture || recordingRecoveryEvidence.generation > 0 || audioRecoveryActivity == .restartingAudio
            applyAudioRecoveryState(now - systemAudioInactiveSince > 12 ? .degraded : .recovering,
                                    activity: restarting ? .restartingAudio : .startingAudio)
            return
        }
        systemAudioInactiveSince = 0
        
        applyAudioRecoveryState(recordingRecoveryEvidence.awaitingTranscript ? .awaitingTranscript : .healthy)
    }

    nonisolated static func boundedDiagnosticGap(_ value: TimeInterval) -> Int {
        value.isFinite ? Int(max(0, min(86400, value))) : 86400
    }

    private func reportRecordingRecovery(_ name: String, extra: [String: String] = [:]) {
        guard appMode == .managed, shareDiagnostics, !privateModeEnabled,
              let attempt = recordingDiagnosticAttempt, let service = deepgramService else { return }
        let progress = service.transportEvidence.snapshot
        var fields = extra
        fields.merge(["schema_version": "1", "attempt_id": attempt.id.uuidString,
            "transcription_engine": attempt.route == "local" ? "on_device" : "deepgram",
            "connection_generation": String(min(99_999_999, service.diagnosticConnectionGeneration)),
            "recovery_generation": String(recordingRecoveryEvidence.generation),
            "send_attempts": String(progress.attempts), "send_completions": String(progress.completions),
            "local_ingest_attempts": String(progress.localIngests), "dropped_packets": String(progress.dropped)
        ]) { _, new in new }
        enqueueDiagnosticEvent(name, category: .audio, details: fields)
    }
    
    nonisolated static func recoverySeverity(_ state: AudioRecoveryState) -> Int {
        switch state {
        case .healthy: return 0
        case .recovering, .awaitingTranscript: return 1
        case .degraded: return 2
        }
    }
    
    private func applyAudioRecoveryState(_ nextState: AudioRecoveryState, activity: AudioRecoveryActivity? = nil) {
        if nextState == .recovering, let activity, audioRecoveryActivity != activity {
            audioRecoveryActivity = activity
        }
        desiredAudioRecoveryState = nextState
        guard nextState != audioRecoveryState else { return }

        if nextState == .degraded {
            if !recordingRecoveryEvidence.awaitingTranscript {
                recordingRecoveryEvidence.begin(at: ProcessInfo.processInfo.systemUptime,
                    connection: deepgramService?.diagnosticConnectionGeneration ?? 0, replacement: false)
            }
            enqueueDiagnosticEvent("audio_recovery_degraded", category: .audio, level: .warning)
            if var attempt = recordingDiagnosticAttempt, !attempt.degraded {
                attempt.degraded = true; recordingDiagnosticAttempt = attempt
                enqueueDiagnosticEvent("recording_degraded", category: .audio, level: .warning, details: attempt.details)
            }
        } else if nextState == .recovering {
            enqueueDiagnosticEvent("audio_recovery_recovering", category: .audio)
        }
        
        pendingAudioRecoveryTransitionTask?.cancel()
        pendingAudioRecoveryTransitionTask = nil
        
        let currentSeverity = Self.recoverySeverity(audioRecoveryState)
        let nextSeverity = Self.recoverySeverity(nextState)
        if nextSeverity > currentSeverity {
            audioRecoveryState = nextState
            return
        }
        
        // Hold healthier transitions briefly so status doesn't flicker.
        let delayNanoseconds: UInt64 = nextState == .healthy ? 1_400_000_000 : 700_000_000
        pendingAudioRecoveryTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self else { return }
            guard self.isRecording else { return }
            guard self.desiredAudioRecoveryState == nextState else { return }
            if nextState == .healthy, self.audioRecoveryState != .healthy {
                self.enqueueDiagnosticEvent("audio_recovery_healthy", category: .audio)
                self.sampleRecordingDiagnostics()
                if var attempt = self.recordingDiagnosticAttempt, attempt.degraded,
                   self.audioCaptureService?.hasRecentCaptureBuffers(microphone: attempt.microphone, systemAudio: attempt.system) == true,
                   attempt.sentPCM, !self.recordingRecoveryEvidence.awaitingTranscript {
                    attempt.degraded = false; self.recordingDiagnosticAttempt = attempt
                    var recovered = attempt.details
                    // The whole gap, measured from the last words to the words that ended it.
                    if let gap = self.transcriptGapEvidence.takeClosedGap() { recovered["gap_seconds"] = String(Self.boundedDiagnosticGap(gap)) }
                    self.enqueueDiagnosticEvent("recording_recovered", category: .audio, details: recovered)
                }
            }
            self.audioRecoveryState = nextState
            self.pendingAudioRecoveryTransitionTask = nil
        }
    }
    
    private func handleSpeakerSegments(_ segments: [DeepgramService.SpeakerSegment]) {
        let finalSegments = segments.filter { $0.isFinal }
        guard !finalSegments.isEmpty else { return }

        #if os(macOS)
        if captureMicrophone && captureSystemAudio {
            handleDualSourceFinalSegments(finalSegments)
            return
        }
        #endif

        commitFinalSpeakerSegments(finalSegments, timelineOffset: deepgramTimelineOffset, clearingInterimThrough: interimRevision(for: finalSegments))
    }

    #if os(macOS)
    private func handleDualSourceFinalSegments(_ segments: [DeepgramService.SpeakerSegment]) {
        let systemSegments = segments.filter {
            $0.channelIndex == DeepgramService.systemChannelIndex
        }
        let micSegments = segments.filter {
            $0.channelIndex == DeepgramService.micChannelIndex
        }
        let unclassified = segments.filter {
            $0.channelIndex != DeepgramService.micChannelIndex &&
            $0.channelIndex != DeepgramService.systemChannelIndex
        }

        if !systemSegments.isEmpty {
            let now = Date()
            recentSystemSegments.append(contentsOf: systemSegments.map {
                BufferedSystemSegment(segment: $0, receivedAt: now)
            })
            pruneSystemEchoHistory(now: now)
            suppressPendingMicEchoes()
            releasePendingMicSegmentsCoveredBySystem()
            enqueueOrderedFinalSegments(systemSegments, interimRevision: interimRevision(for: systemSegments))
        }

        var immediateMic: [DeepgramService.SpeakerSegment] = []
        for segment in micSegments {
            if isLikelyEcho(segment) {
                transcriptRuntime.clearInterim(through: interimRevision(for: [segment]))
                DebugLogger.shared.log(
                    .deepgram,
                    "Suppressed mic playback echo: words=\(Self.echoTokens(segment.text).count), start=\(String(format: "%.2f", segment.startTime))"
                )
                continue
            }

            switch audioCaptureService?.dominantSource(from: segment.startTime, to: segment.endTime) {
            case .mic:
                // Clear local speech stays fully live with no reconciliation delay.
                immediateMic.append(segment)
            case .system, .unknown, .none:
                pendingMicSegments.append(
                    PendingMicSegment(
                        interimRevision: interimRevision(for: [segment]),
                        segment: segment,
                        deadline: Date().addingTimeInterval(micEchoReconciliationDelay)
                    )
                )
            }
        }

        if !immediateMic.isEmpty {
            enqueueOrderedFinalSegments(immediateMic, interimRevision: interimRevision(for: immediateMic))
        }
        if !unclassified.isEmpty {
            // Defensive fallback for malformed multichannel results. Never drop
            // transcript content merely because Deepgram omitted channel_index.
            enqueueOrderedFinalSegments(unclassified, interimRevision: interimRevision(for: unclassified))
        }
        schedulePendingMicFlush()
    }

    private func isLikelyEcho(_ micSegment: DeepgramService.SpeakerSegment) -> Bool {
        let sourceIsSystemDominant: Bool
        switch audioCaptureService?.dominantSource(from: micSegment.startTime, to: micSegment.endTime) {
        case .system:
            sourceIsSystemDominant = true
        case .mic, .unknown, .none:
            sourceIsSystemDominant = false
        }

        return Self.isLikelyMicEcho(
            mic: EchoComparisonSegment(
                text: micSegment.text,
                startTime: micSegment.startTime,
                endTime: micSegment.endTime
            ),
            systemSegments: recentSystemSegments.map {
                EchoComparisonSegment(
                    text: $0.segment.text,
                    startTime: $0.segment.startTime,
                    endTime: $0.segment.endTime
                )
            },
            systemDominant: sourceIsSystemDominant
        )
    }

    private func suppressPendingMicEchoes() {
        guard !pendingMicSegments.isEmpty else { return }
        var survivors: [PendingMicSegment] = []
        survivors.reserveCapacity(pendingMicSegments.count)

        for pending in pendingMicSegments {
            if isLikelyEcho(pending.segment) {
                transcriptRuntime.clearInterim(through: pending.interimRevision)
                DebugLogger.shared.log(
                    .deepgram,
                    "Suppressed delayed mic playback echo: words=\(Self.echoTokens(pending.segment.text).count), start=\(String(format: "%.2f", pending.segment.startTime))"
                )
            } else {
                survivors.append(pending)
            }
        }
        pendingMicSegments = survivors
    }

    private func pruneSystemEchoHistory(now: Date = Date()) {
        recentSystemSegments.removeAll {
            now.timeIntervalSince($0.receivedAt) > echoSystemHistoryWindow
        }
    }

    /// Once the clean system channel has finalized beyond an ambiguous mic segment,
    /// a surviving non-match is genuine local speech and does not need to wait for
    /// the fallback deadline. Word timestamps share the same multichannel clock.
    private func releasePendingMicSegmentsCoveredBySystem() {
        guard let systemWatermark = recentSystemSegments.map(\.segment.endTime).max() else { return }
        let covered = pendingMicSegments.filter {
            $0.segment.endTime + 0.8 <= systemWatermark
        }
        guard !covered.isEmpty else { return }

        let coveredIDs = Set(covered.map(\.segment.id))
        pendingMicSegments.removeAll { coveredIDs.contains($0.segment.id) }
        for pending in covered {
            enqueueOrderedFinalSegments([pending.segment], interimRevision: pending.interimRevision)
        }
    }

    /// Keep the common dual-channel case append-only by allowing nearby mic/system final callbacks
    /// to rendezvous briefly on Deepgram's precise stream clock. Interim text remains immediate.
    private func enqueueOrderedFinalSegments(
        _ segments: [DeepgramService.SpeakerSegment],
        interimRevision: UInt64?,
        now: Date = Date()
    ) {
        guard !segments.isEmpty else { return }
        for segment in segments {
            nextOrderedFinalArrivalSequence &+= 1
            pendingOrderedFinalSegments.append(
                PendingOrderedFinalSegment(
                    interimRevision: interimRevision,
                    segment: segment,
                    timelineOffset: deepgramTimelineOffset,
                    arrivalSequence: nextOrderedFinalArrivalSequence,
                    deadline: now.addingTimeInterval(dualChannelOrderingDelay)
                )
            )
        }
        scheduleOrderedFinalFlush()
    }

    private func scheduleOrderedFinalFlush() {
        pendingOrderedFinalFlushTask?.cancel()
        pendingOrderedFinalFlushTask = nil
        guard let deadline = pendingOrderedFinalSegments.map(\.deadline).min() else { return }

        let delay = max(0, deadline.timeIntervalSinceNow)
        pendingOrderedFinalFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.flushDueOrderedFinalSegments()
        }
    }

    private func flushDueOrderedFinalSegments(now: Date = Date()) {
        let due = pendingOrderedFinalSegments.filter { $0.deadline <= now }
        pendingOrderedFinalSegments.removeAll { $0.deadline <= now }
        commitOrderedFinalSegments(due)
        scheduleOrderedFinalFlush()
    }

    private func flushAllPendingOrderedFinalSegments() {
        pendingOrderedFinalFlushTask?.cancel()
        pendingOrderedFinalFlushTask = nil
        let remaining = pendingOrderedFinalSegments
        pendingOrderedFinalSegments.removeAll()
        commitOrderedFinalSegments(remaining)
    }

    private func commitOrderedFinalSegments(_ pending: [PendingOrderedFinalSegment]) {
        guard !pending.isEmpty else { return }
        let ordered = pending.sorted { lhs, rhs in
            let lhsTime = Self.transcriptTimelineTimestamp(
                streamStart: lhs.segment.startTime,
                timelineOffset: lhs.timelineOffset
            )
            let rhsTime = Self.transcriptTimelineTimestamp(
                streamStart: rhs.segment.startTime,
                timelineOffset: rhs.timelineOffset
            )
            if lhsTime != rhsTime { return lhsTime < rhsTime }
            return lhs.arrivalSequence < rhs.arrivalSequence
        }

        // A reconnect flushes the old socket before installing the new offset, so all entries in
        // a normal batch share one timeline offset. Keep a defensive grouping path to avoid ever
        // applying a new socket's offset to an older segment.
        var batch: [DeepgramService.SpeakerSegment] = []
        var batchOffset: TimeInterval?
        var batchInterimRevision: UInt64?
        for item in ordered {
            if let batchOffset, batchOffset != item.timelineOffset {
                commitFinalSpeakerSegments(batch, timelineOffset: batchOffset, clearingInterimThrough: batchInterimRevision)
                batch.removeAll(keepingCapacity: true)
                batchInterimRevision = nil
            }
            if let revision = item.interimRevision { batchInterimRevision = max(batchInterimRevision ?? revision, revision) }
            batchOffset = item.timelineOffset
            batch.append(item.segment)
        }
        if let batchOffset, !batch.isEmpty {
            commitFinalSpeakerSegments(batch, timelineOffset: batchOffset, clearingInterimThrough: batchInterimRevision)
        }
    }

    private func schedulePendingMicFlush() {
        pendingMicFlushTask?.cancel()
        pendingMicFlushTask = nil
        guard let deadline = pendingMicSegments.map(\.deadline).min() else { return }

        let delay = max(0, deadline.timeIntervalSinceNow)
        let nanoseconds = UInt64(delay * 1_000_000_000)
        pendingMicFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.flushExpiredPendingMicSegments()
        }
    }

    private func flushExpiredPendingMicSegments(now: Date = Date()) {
        suppressPendingMicEchoes()
        let due = pendingMicSegments.filter { $0.deadline <= now }
        pendingMicSegments.removeAll { $0.deadline <= now }
        for pending in due {
            enqueueOrderedFinalSegments([pending.segment], interimRevision: pending.interimRevision, now: now)
        }
        pruneSystemEchoHistory(now: now)
        schedulePendingMicFlush()
    }

    private func flushAllPendingMicSegments() {
        pendingMicFlushTask?.cancel()
        pendingMicFlushTask = nil
        suppressPendingMicEchoes()
        let remaining = pendingMicSegments
        pendingMicSegments.removeAll()
        for pending in remaining {
            enqueueOrderedFinalSegments([pending.segment], interimRevision: pending.interimRevision)
        }
    }

    private func resetEchoReconciliation(flushPending: Bool = false) {
        if flushPending {
            flushAllPendingMicSegments()
            flushAllPendingOrderedFinalSegments()
        } else {
            pendingMicFlushTask?.cancel()
            pendingMicFlushTask = nil
            pendingMicSegments.removeAll()
            pendingOrderedFinalFlushTask?.cancel()
            pendingOrderedFinalFlushTask = nil
            pendingOrderedFinalSegments.removeAll()
            nextOrderedFinalArrivalSequence = 0
            deepgramTimelineOffset = 0
        }
        recentSystemSegments.removeAll()
    }
    #endif

    private func commitFinalSpeakerSegments(
        _ finalSegments: [DeepgramService.SpeakerSegment],
        timelineOffset: TimeInterval? = nil,
        clearingInterimThrough interimRevision: UInt64?
    ) {
        guard !finalSegments.isEmpty else { return }
        
        // Build new array state atomically to avoid multiple @Published mutations.
        // Previously, removeAll + append fired per iteration, causing SwiftUI's
        // AttributeGraph to see intermediate states and corrupt weak references
        // during ForEach diffing (EXC_BAD_ACCESS in AGGraphGetWeakValue).
        // `liveSegments` contains finalized, non-empty segments by contract, so copying it
        // avoids an O(n) filter allocation on every final transcript callback.
        var updated = liveSegments
        var receivedTranscriptContent = false
        
        for segment in finalSegments {
            // Skip empty segments
            let rawText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }
            let text = transcriptCorrector?.apply(to: rawText) ?? rawText
            receivedTranscriptContent = true
            recordingDiagnosticAttempt?.transcript = true

            // Track this speaker
            detectedSpeakers.insert(segment.speaker)

            // Create live segment
            let proposedTimestamp = timelineOffset.map {
                Self.transcriptTimelineTimestamp(
                    streamStart: segment.startTime,
                    timelineOffset: $0
                )
            } ?? recordingDuration
            let timestamp = Self.collisionFreeTranscriptTimestamp(
                proposed: proposedTimestamp,
                in: updated
            )
            let liveSegment = LiveSegment(
                id: segment.id,
                text: text,
                speaker: segment.speaker,
                timestamp: timestamp,
                isFinal: true,
                source: segment.source,
                finalResultID: segment.finalResultID,
                languageCodeRaw: segment.languageCodeRaw,
                languageEvidenceRaw: segment.languageEvidenceRaw
            )

            let mergeResult = Self.mergeFinalSegment(liveSegment, into: &updated)
            // Duplicate/cumulative re-emissions must not accumulate evidence twice:
            // mic-speaker confirmation, environment durations, and sales-vocabulary
            // hits only count for genuinely new transcript content.
            if mergeResult == .appended {
                if segment.source == .microphone {
                    liveMicSpeakerIDs.insert(segment.speaker)
                }
                recordEnvironmentEvidence(for: segment)
                evaluateSalesDetection(for: text)
                evaluateJevSalesDetection(finalCount: updated.count)
            }
            switch mergeResult {
            case .appended:
                break
            case .replacedSuperset:
                DebugLogger.shared.log(
                    .deepgram,
                    "Merged cumulative final transcript instead of dropping suffix: speaker=\(segment.speaker)"
                )
            case .skippedExactDuplicate, .skippedContainedDuplicate:
                DebugLogger.shared.log(
                    .deepgram,
                    "Skipped duplicate final transcript: reason=\(mergeResult), speaker=\(segment.speaker)"
                )
            }
        }
        
        // Words landing here mean the pipeline is alive, even when the sibling transcript update
        // carried no text of its own and so never stamped the timestamp.
        if receivedTranscriptContent {
            lastTranscriptReceivedAt = CFAbsoluteTimeGetCurrent()
            noteTranscriptWordsForGapEvidence()
            noteSmartMeetingActivity(source: .transcript)
        }
        
        // Single atomic mutation — one @Published change instead of N
        liveSegments = updated
        transcriptRuntime.clearInterim(through: interimRevision)
        
        // Push final segment to Live Activity (throttled)
        #if os(iOS)
        updateLiveActivityTranscript()
        #endif
        
        // Update training metrics if in training mode
        if insightsMode == .training {
            scheduleTrainingMetricsRecompute()
        }
        
        // Warmup: fire first request when we have 4 segments (standard) or 6 (MEDDPICC).
        // Steady-state: cadence task handles 30s intervals.
        let finalCount = updated.count
        let standardWarmup = standardSuccessCount < 2 && finalCount >= 4
        let meddpiccWarmup = salesInsightsEnabled && meddpiccSuccessCount < 2 && finalCount >= 6
        let questionsWarmup = questionsSuccessCount < 2 && finalCount >= 6
        let templateWarmup = templateInsightsEnabled && templateSuccessCount < 2 && finalCount >= 6
        let now = Date()
        let warmupRetryReady = lastWarmupInsightsAttemptAt.map {
            now.timeIntervalSince($0) >= warmupInsightsRetryInterval
        } ?? true
        let shouldTrigger = (standardWarmup || meddpiccWarmup || questionsWarmup || templateWarmup)
            && finalCount > lastInsightSegmentCount
            && warmupRetryReady
            && !isLiveInsightsBackedOff
        if shouldTrigger {
            lastInsightSegmentCount = finalCount
            lastWarmupInsightsAttemptAt = now
            Task { await updateLiveInsights() }
        }

        evaluateRealtimeNudges()
        evaluateInvestigationSuggestion()
    }

    private var isGeneratingMeddpiccInsights = false
    private var isGeneratingQuestionsInsights = false

    nonisolated static func shouldFireLiveInsightCadence(
        now: Date,
        lastSuccessAt: Date?,
        lastAttemptAt: Date?,
        lastSuccessfulSegmentCount: Int,
        currentSegmentCount: Int,
        policy: LiveInsightCadencePolicy
    ) -> Bool {
        guard currentSegmentCount > lastSuccessfulSegmentCount else { return false }

        if let lastAttemptAt,
           now.timeIntervalSince(lastAttemptAt) < policy.minimumInterval {
            return false
        }

        let elapsedSinceSuccess = lastSuccessAt.map { now.timeIntervalSince($0) } ?? .infinity
        let segmentDelta = currentSegmentCount - lastSuccessfulSegmentCount
        return elapsedSinceSuccess >= policy.maximumInterval
            || (elapsedSinceSuccess >= policy.minimumInterval
                && segmentDelta >= policy.minimumSegmentDelta)
    }

    private func startInsightsCadenceTask() {
        insightsCadenceTask?.cancel()
        insightsCadenceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, isRecording {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, isRecording else { break }
                if isLiveInsightsBackedOff || privateModeEnabled { continue }
                let liveSegmentsSnapshot = liveSegments
                let finalCount = liveSegmentsSnapshot.count
                var finalizedSegmentsCache: [LiveSegment]?
                func finalizedSegments() -> [LiveSegment] {
                    if let finalizedSegmentsCache {
                        return finalizedSegmentsCache
                    }
                    let snapshot = liveSegmentsSnapshot
                    finalizedSegmentsCache = snapshot
                    return snapshot
                }
                let now = Date()
                if standardSuccessCount >= 2,
                   Self.shouldFireLiveInsightCadence(
                       now: now,
                       lastSuccessAt: standardCadenceAnchor,
                       lastAttemptAt: standardLastAttemptAt,
                       lastSuccessfulSegmentCount: standardLastFiredSegmentCount,
                       currentSegmentCount: finalCount,
                       policy: standardCadencePolicy
                   ) {
                    standardLastAttemptAt = now
                    await updateLiveInsights(standardOnly: true)
                }
                if salesInsightsEnabled, meddpiccSuccessCount >= 2 {
                    let anchor = meddpiccCadenceAnchor
                        ?? standardCadenceAnchor?.addingTimeInterval(meddpiccCadenceStagger)
                        ?? recordingStartDate
                    if Self.shouldFireLiveInsightCadence(
                        now: now,
                        lastSuccessAt: anchor,
                        lastAttemptAt: meddpiccLastAttemptAt,
                        lastSuccessfulSegmentCount: meddpiccLastFiredSegmentCount,
                        currentSegmentCount: finalCount,
                        policy: meddpiccCadencePolicy
                    ) {
                        meddpiccLastAttemptAt = now
                        let finalSegments = finalizedSegments()
                        let transcript = transcriptText(from: finalSegments)
                        if let meetingID = currentMeeting?.id, !transcript.isEmpty {
                            await updateMeddpiccInBackground(
                                transcript: transcript,
                                finalSegments: finalSegments,
                                segmentCount: finalCount,
                                existingTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix,
                                meetingID: meetingID
                            )
                        }
                    }
                }
                if questionsSuccessCount >= 2 {
                    let anchor = questionsCadenceAnchor
                        ?? standardCadenceAnchor?.addingTimeInterval(questionsCadenceStagger)
                        ?? recordingStartDate
                    if Self.shouldFireLiveInsightCadence(
                        now: now,
                        lastSuccessAt: anchor,
                        lastAttemptAt: questionsLastAttemptAt,
                        lastSuccessfulSegmentCount: questionsLastFiredSegmentCount,
                        currentSegmentCount: finalCount,
                        policy: questionsCadencePolicy
                    ) {
                        questionsLastAttemptAt = now
                        let finalSegments = finalizedSegments()
                        let transcript = transcriptText(from: finalSegments)
                        if let meetingID = currentMeeting?.id, !transcript.isEmpty {
                            await updateQuestionsInBackground(
                                transcript: transcript,
                                finalSegments: finalSegments,
                                segmentCount: finalCount,
                                meetingID: meetingID
                            )
                        }
                    }
                }
                if templateInsightsEnabled, templateSuccessCount >= 2 {
                    let anchor = templateCadenceAnchor
                        ?? standardCadenceAnchor?.addingTimeInterval(templateCadenceStagger)
                        ?? recordingStartDate
                    if Self.shouldFireLiveInsightCadence(
                        now: now,
                        lastSuccessAt: anchor,
                        lastAttemptAt: templateLastAttemptAt,
                        lastSuccessfulSegmentCount: templateLastFiredSegmentCount,
                        currentSegmentCount: finalCount,
                        policy: templateCadencePolicy
                    ) {
                        templateLastAttemptAt = now
                        let finalSegments = finalizedSegments()
                        let transcript = transcriptText(from: finalSegments)
                        if let meetingID = currentMeeting?.id, !transcript.isEmpty {
                            await updateTemplateInBackground(
                                transcript: transcript,
                                finalSegments: finalSegments,
                                segmentCount: finalCount,
                                meetingID: meetingID
                            )
                        }
                    }
                }
                // Docs topics: only while the docs tab is active and an MCP URL is
                // configured. Low cadence, own throttle. Extraction merges new
                // topics and (for Pro/BYOK) auto-looks-them-up.
                if insightsMode == .docs, validatedDocsMCPURL != nil, !isExtractingDocsTopics {
                    let meetsTime = lastDocsTopicsRequestAt.map {
                        now.timeIntervalSince($0) >= self.docsTopicsMinInterval
                    } ?? true
                    if meetsTime, finalCount > docsTopicsLastFiredSegmentCount {
                        lastDocsTopicsRequestAt = now
                        docsTopicsLastFiredSegmentCount = finalCount
                        await refreshDocsTopics()
                    }
                }
                voicePrintMatchTick(now: now)
                // Speaker names: low-cadence, best-effort. Rely on its own throttle.
                if autoInferSpeakerNames, !isGeneratingSpeakerNames {
                    let meetsSegmentThreshold = finalCount >= lastSpeakerNamesSegmentCount + (
                        lastSpeakerNamesSegmentCount == 0 ? firstSpeakerNamesThreshold : speakerNamesUpdateThreshold
                    )
                    let meetsTimeThreshold = lastSpeakerNamesRequestAt.map {
                        now.timeIntervalSince($0) >= self.speakerNamesMinUpdateInterval
                    } ?? true
                    if meetsSegmentThreshold && meetsTimeThreshold {
                        let finalSegments = finalizedSegments()
                        if let meetingID = currentMeeting?.id, !finalSegments.isEmpty {
                            await updateSpeakerNamesInBackground(
                                finalSegments: finalSegments,
                                segmentCount: finalCount,
                                meetingID: meetingID
                            )
                        }
                    }
                }
            }
        }
    }

    private func resetCadenceAnchors() {
        standardCadenceAnchor = Date()
        meddpiccCadenceAnchor = Date()
        questionsCadenceAnchor = Date()
        templateCadenceAnchor = Date()
    }

    private func updateLiveInsights(standardOnly: Bool = false) async {
        guard !isGeneratingInsights else {
            DebugLogger.shared.log(.app, "Live insights skipped: request already in flight")
            return
        }
        
        let finalSegments = liveSegments
        
        let transcript = transcriptText(from: finalSegments)
        
        guard !transcript.isEmpty else { return }
        guard let meetingIDAtRequest = currentMeeting?.id else { return }
        standardLastAttemptAt = Date()
        
        let segmentCount = finalSegments.count
        let keepsCalendarTitle = !Self.shouldAcceptSuggestedTitle(calendarEventId: currentMeeting?.calendarEventId)
        let shouldUpdateTitle = !keepsCalendarTitle && segmentCount >= lastTitleUpdateCount + titleUpdateThreshold
        let existingTitle = shouldUpdateTitle ? nil : currentTitleSuffix
        let titleForRequest = existingTitle.flatMap { $0.isEmpty ? nil : $0 }
        
        DebugLogger.shared.log(
            .app,
            "Live insights start: segments=\(segmentCount), transcriptChars=\(transcript.count), updateTitle=\(shouldUpdateTitle)"
        )
        
        // Standard insights — inline, applies immediately
        isGeneratingInsights = true
        let standardSummary = lastStandardSummaryContext.isEmpty ? nil : lastStandardSummaryContext
        if let standardResult = await fetchLiveInsights(
            mode: .standard,
            transcript: transcript,
            finalSegments: finalSegments,
            existingSummary: standardSummary,
            existingTitle: titleForRequest
        ) {
            guard currentMeeting?.id == meetingIDAtRequest else {
                DebugLogger.shared.log(.app, "Dropping stale standard insights response (meeting changed)")
                isGeneratingInsights = false
                return
            }
            let isDegraded = standardResult.meta?.degraded ?? false
            if !isDegraded {
                if let seq = standardResult.meta?.requestSeq {
                    lastAppliedStandardSeq = seq
                }
                standardCadenceAnchor = Date()
                standardLastFiredSegmentCount = segmentCount
                lastStandardSummaryContext = standardResult.insights.summary
                applyInsights(standardResult.insights, segmentCount: segmentCount, mode: .standard)
                markManagedInsightsSuccess(
                    mode: .standard,
                    segmentCount: segmentCount,
                    usedIncrementalPayload: standardResult.usedIncrementalPayload
                )
                standardSuccessCount += 1
                registerLiveInsightsSuccess()
            } else {
                DebugLogger.shared.log(.app, "Standard insights degraded — not advancing cursor")
            }
        }
        isGeneratingInsights = false
        
        // MEDDPICC — independent background task, never blocks standard (skip when standardOnly)
        guard !standardOnly else { return }
        let shouldRunMeddpicc: Bool = {
            guard salesInsightsEnabled else { return false }
            guard !isGeneratingMeddpiccInsights else { return false }
            let meetsSegmentThreshold = segmentCount >= lastMEDDPICCSegmentCount + (
                lastMEDDPICCSegmentCount == 0 ? firstMEDDPICCInsightThreshold : meddpiccInsightUpdateThreshold
            )
            let meetsTimeThreshold = lastMEDDPICCRequestAt.map {
                Date().timeIntervalSince($0) >= meddpiccMinUpdateInterval
            } ?? true
            return meetsSegmentThreshold && meetsTimeThreshold
        }()
        
        if shouldRunMeddpicc {
            let capturedTranscript = transcript
            let capturedSegmentCount = segmentCount
            let capturedTitle = titleForRequest
            let capturedFinalSegments = finalSegments
            Task {
                await self.updateMeddpiccInBackground(
                    transcript: capturedTranscript,
                    finalSegments: capturedFinalSegments,
                    segmentCount: capturedSegmentCount,
                    existingTitle: capturedTitle,
                    meetingID: meetingIDAtRequest
                )
            }
        }
        
        let shouldRunQuestions: Bool = {
            guard !isGeneratingQuestionsInsights else { return false }
            let meetsSegmentThreshold = segmentCount >= lastQuestionsSegmentCount + (
                lastQuestionsSegmentCount == 0 ? firstQuestionsInsightThreshold : questionsInsightUpdateThreshold
            )
            let meetsTimeThreshold = lastQuestionsRequestAt.map {
                Date().timeIntervalSince($0) >= questionsMinUpdateInterval
            } ?? true
            return meetsSegmentThreshold && meetsTimeThreshold
        }()
        
        if shouldRunQuestions {
            Task {
                await self.updateQuestionsInBackground(
                    transcript: transcript,
                    finalSegments: finalSegments,
                    segmentCount: segmentCount,
                    meetingID: meetingIDAtRequest
                )
            }
        }

        let shouldRunTemplate: Bool = {
            guard templateInsightsEnabled else { return false }
            guard !isGeneratingTemplateInsights else { return false }
            let meetsSegmentThreshold = segmentCount >= lastTemplateSegmentCount + (
                lastTemplateSegmentCount == 0 ? firstTemplateInsightThreshold : templateInsightUpdateThreshold
            )
            let meetsTimeThreshold = lastTemplateRequestAt.map {
                Date().timeIntervalSince($0) >= templateMinUpdateInterval
            } ?? true
            return meetsSegmentThreshold && meetsTimeThreshold
        }()

        if shouldRunTemplate {
            Task {
                await self.updateTemplateInBackground(
                    transcript: transcript,
                    finalSegments: finalSegments,
                    segmentCount: segmentCount,
                    meetingID: meetingIDAtRequest
                )
            }
        }

    }

    /// Template sections run as their own background request, like Sales: they never block
    /// standard insights, and a template chosen mid-meeting can fill straight away.
    private func updateTemplateInBackground(
        transcript: String,
        finalSegments: [LiveSegment],
        segmentCount: Int,
        meetingID: UUID
    ) async {
        guard templateInsightsEnabled else { return }
        guard !isGeneratingTemplateInsights else { return }
        guard currentMeeting?.id == meetingID else { return }
        templateLastAttemptAt = Date()
        isGeneratingTemplateInsights = true
        defer { isGeneratingTemplateInsights = false }

        let template = liveTemplate
        if liveTemplateID == nil { liveTemplateID = template.id }

        if let templateResult = await fetchLiveInsights(
            mode: .template,
            transcript: transcript,
            finalSegments: finalSegments,
            existingSummary: nil,
            existingTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix
        ) {
            guard currentMeeting?.id == meetingID, liveTemplateID == template.id else {
                DebugLogger.shared.log(.app, "Dropping stale template insights response (meeting or template changed)")
                return
            }
            let isDegraded = templateResult.meta?.degraded ?? false
            if !isDegraded {
                if let seq = templateResult.meta?.requestSeq {
                    lastAppliedTemplateSeq = seq
                }
                templateCadenceAnchor = Date()
                templateLastFiredSegmentCount = segmentCount
                lastTemplateRequestAt = Date()
                applyInsights(templateResult.insights, segmentCount: segmentCount, mode: .template)
                lastTemplateSegmentCount = segmentCount
                templateSuccessCount += 1
                registerLiveInsightsSuccess()
                DebugLogger.shared.log(.app, "Live template applied: template=\(template.id), sections=\(liveTemplateSections.count), segmentCount=\(segmentCount)")
            } else {
                DebugLogger.shared.log(.app, "Template insights degraded — not advancing cursor")
            }
        }
    }
    
    private func updateMeddpiccInBackground(
        transcript: String,
        finalSegments: [LiveSegment],
        segmentCount: Int,
        existingTitle: String?,
        meetingID: UUID
    ) async {
        guard salesInsightsEnabled else { return }
        guard !isGeneratingMeddpiccInsights else { return }
        guard currentMeeting?.id == meetingID else { return }
        meddpiccLastAttemptAt = Date()
        isGeneratingMeddpiccInsights = true
        defer { isGeneratingMeddpiccInsights = false }
        
        let meddpiccSummary = lastMeddpiccSummaryContext.isEmpty ? nil : lastMeddpiccSummaryContext
        
        if let meddpiccResult = await fetchLiveInsights(
            mode: .meddpicc,
            transcript: transcript,
            finalSegments: finalSegments,
            existingSummary: meddpiccSummary,
            existingTitle: existingTitle
        ) {
            guard currentMeeting?.id == meetingID else {
                DebugLogger.shared.log(.app, "Dropping stale MEDDPICC insights response (meeting changed)")
                return
            }
            let isDegraded = meddpiccResult.meta?.degraded ?? false
            if !isDegraded {
                if let seq = meddpiccResult.meta?.requestSeq {
                    lastAppliedMeddpiccSeq = seq
                }
                meddpiccCadenceAnchor = Date()
                meddpiccLastFiredSegmentCount = segmentCount
                lastMeddpiccSummaryContext = meddpiccResult.insights.summary
                lastMEDDPICCRequestAt = Date()
                applyInsights(meddpiccResult.insights, segmentCount: segmentCount, mode: .meddpicc)
                lastMEDDPICCSegmentCount = segmentCount
                markManagedInsightsSuccess(
                    mode: .meddpicc,
                    segmentCount: segmentCount,
                    usedIncrementalPayload: meddpiccResult.usedIncrementalPayload
                )
                meddpiccSuccessCount += 1
                registerLiveInsightsSuccess()
                let meddpiccFieldCount = [
                    liveMetrics, liveEconomicBuyer, liveDecisionCriteria, liveDecisionProcess,
                    livePaperProcess, liveIdentifiedPain, liveChampion, liveCompetition
                ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.lowercased() != "null" }
                .count
                DebugLogger.shared.log(.app, "Live MEDDPICC applied: fields=\(meddpiccFieldCount), segmentCount=\(segmentCount)")
            } else {
                DebugLogger.shared.log(.app, "MEDDPICC insights degraded — not advancing cursor")
            }
        }
    }
    
    private func updateQuestionsInBackground(
        transcript: String,
        finalSegments: [LiveSegment],
        segmentCount: Int,
        meetingID: UUID
    ) async {
        guard !isGeneratingQuestionsInsights else { return }
        guard currentMeeting?.id == meetingID else { return }
        questionsLastAttemptAt = Date()
        isGeneratingQuestionsInsights = true
        defer { isGeneratingQuestionsInsights = false }
        
        if let questionsResult = await fetchLiveInsights(
            mode: .questions,
            transcript: transcript,
            finalSegments: finalSegments,
            existingSummary: nil,
            existingTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix
        ) {
            guard currentMeeting?.id == meetingID else {
                DebugLogger.shared.log(.app, "Dropping stale questions insights response (meeting changed)")
                return
            }
            let isDegraded = questionsResult.meta?.degraded ?? false
            if !isDegraded {
                if let seq = questionsResult.meta?.requestSeq {
                    lastAppliedQuestionsSeq = seq
                }
                questionsCadenceAnchor = Date()
                questionsLastFiredSegmentCount = segmentCount
                lastQuestionsRequestAt = Date()
                applyInsights(questionsResult.insights, segmentCount: segmentCount, mode: .questions)
                lastQuestionsSegmentCount = segmentCount
                markManagedInsightsSuccess(
                    mode: .questions,
                    segmentCount: segmentCount,
                    usedIncrementalPayload: questionsResult.usedIncrementalPayload
                )
                questionsSuccessCount += 1
                registerLiveInsightsSuccess()
                DebugLogger.shared.log(.app, "Live questions applied: count=\(liveQuestions.count), segmentCount=\(segmentCount)")
            } else {
                DebugLogger.shared.log(.app, "Questions insights degraded — not advancing cursor")
            }
        }
    }

    // MARK: - Docs Topics

    /// Outcome of grounding a single docs topic against the MCP docs.
    private enum DocCardOutcome {
        case answered(DocPlaybookCard)
        case noMatch
        case transient(String)  // docs service busy / timed out — clearly retryable
        case failure(String)
        case quotaReached
    }

    private let docsQuotaReachedMessage =
        "You've used all your docs lookups this month. Upgrade to Pro for unlimited lookups."

    /// Best transcript available for the current meeting (live segments, or the
    /// persisted transcript for a stopped meeting).
    private func currentDocsTranscript() -> String? {
        guard let meeting = currentMeeting else { return nil }
        let liveTranscript = cachedFullTranscript
        let persisted = meeting.fullTranscript
        let transcript = liveTranscript.count > persisted.count ? liveTranscript : persisted
        return transcript.isEmpty ? nil : transcript
    }

    /// Merge freshly extracted topic labels into an existing list, preserving each
    /// existing topic's resolved state and appending new ones as `.pending`.
    static func mergeDocTopics(existing: [DocTopic], newLabels: [String]) -> [DocTopic] {
        var result = existing
        let existingSlugs = Set(existing.map { $0.id })
        for label in newLabels {
            let slug = DocTopic.slug(label)
            guard !slug.isEmpty, !existingSlugs.contains(slug) else { continue }
            result.append(DocTopic(label: label))
        }
        return result
    }

    /// Refresh the docs-topic list for the current live/stopped meeting.
    func refreshDocsTopics() async {
        guard !privateModeEnabled else { return }
        guard validatedDocsMCPURL != nil else {
            docsLookupError = "Add a docs server in Settings → Playbook."
            return
        }
        guard let transcript = currentDocsTranscript(), transcript.count >= docsMinTranscriptChars else { return }
        guard !isExtractingDocsTopics else { return }
        isExtractingDocsTopics = true
        defer { isExtractingDocsTopics = false }

        let languageRevision = languageRequestRevision
        let meetingID = currentMeeting?.id
        guard let labels = await extractDocsTopicLabels(transcript: transcript, language: meetingLanguage,
            mayApply: { self.languageRequestRevision == languageRevision && self.currentMeeting?.id == meetingID }) else {
            return // failure already surfaced via docsLookupError
        }
        let merged = Self.mergeDocTopics(existing: liveDocTopics, newLabels: labels)
        liveDocTopics = merged
        currentMeeting?.docTopics = merged
        if !merged.isEmpty { docsSuccessCount += 1 }
        saveCurrentMeetingIfNeeded()
        autoLookupPendingDocTopicsIfEligible()
    }

    /// Refresh the docs-topic list for a saved history meeting.
    func refreshDocsTopics(for meeting: Meeting) async {
        guard !privateModeEnabled else { return }
        guard validatedDocsMCPURL != nil else {
            docsLookupError = "Add a docs server in Settings → Playbook."
            return
        }
        let meetingID = meeting.id
        let transcript = meeting.fullTranscript
        let language = meeting.language
        guard transcript.count >= docsMinTranscriptChars, !isExtractingDocsTopics else { return }
        let request = beginSavedAIRequest(meeting, scope: "topics")
        historyTopicsActivity = request.id
        isExtractingDocsTopics = true
        defer {
            finishSavedAIRequest(request)
            if historyTopicsActivity == request.id {
                historyTopicsActivity = nil
                isExtractingDocsTopics = false
            }
        }

        guard let labels = await extractDocsTopicLabels(transcript: transcript, language: language, mayApply: { self.savedAIRequestIsCurrent(request, meeting: meeting) }) else {
            return
        }
        // The meeting can be deleted from history while extraction is in flight.
        guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
        let merged = Self.mergeDocTopics(existing: meeting.docTopics, newLabels: labels)
        let oldTopics = meeting.docTopicsJSON
        meeting.docTopics = merged
        guard commit(.docsTopics, revert: { meeting.docTopicsJSON = oldTopics }) else { return }
        if currentMeeting?.id == meetingID { liveDocTopics = merged }
        if !merged.isEmpty { docsSuccessCount += 1 }

        if canAutoLookupDocs {
            for topic in merged where topic.lookupState == .pending {
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                await lookupDocTopic(id: topic.id, for: meeting)
            }
        }
    }

    /// Extract topic labels via the managed backend or BYOK. Returns nil on
    /// failure (message surfaced through `docsLookupError`).
    private func extractDocsTopicLabels(transcript: String, language: String, mayApply: () -> Bool = { true }) async -> [String]? {
        guard let mcpURL = validatedDocsMCPURL else { return nil }
        do {
            if appMode == .managed, let minitiAPIService {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let response = try await minitiAPIService.extractDocsTopics(
                    deviceId: deviceId,
                    transcript: transcript,
                    docsMcpURL: mcpURL,
                    model: OpenAIModel.gpt6Luna.rawValue,
                    language: language
                )
                guard mayApply() else { return nil }
                docsLookupError = nil
                return response.topics
            }
            guard let insightsService, !openaiApiKey.isEmpty else {
                docsLookupError = "Add your OpenAI API key in Settings to look up docs."
                return nil
            }
            let topics = try await insightsService.extractDocsTopics(
                transcript: transcript,
                apiKey: openaiApiKey,
                language: language
            )
            guard mayApply() else { return nil }
            docsLookupError = nil
            return topics
        } catch {
            guard mayApply() else { return nil }
            DebugLogger.shared.log(.app, "Docs topic extraction FAILED: \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: "docs_topics", stage: "helper")
            docsLookupError = (error as? InsightsError)?.errorDescription ?? (error as? DocsMCPService.MCPError)?.errorDescription
                ?? "Couldn't refresh docs topics. Check the MCP URL and your connection."
            return nil
        }
    }

    /// Ground a single topic against the docs (managed or BYOK). Shared by the
    /// live and history lookup paths.
    private func resolveDocCard(topic: String, transcript: String, language: String) async -> DocCardOutcome {
        await withAIObservation(stage: "helper") {
            await observedResolveDocCard(topic: topic, transcript: transcript, language: language)
        }
    }

    private func observedResolveDocCard(topic: String, transcript: String, language: String) async -> DocCardOutcome {
        guard let mcpURL = validatedDocsMCPURL else {
            return .failure("Add a docs server in Settings → Playbook.")
        }
        do {
            if appMode == .managed, let minitiAPIService {
                if docsLookupQuotaReached { return .quotaReached }
                docsRequestSeq += 1
                let seq = docsRequestSeq
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let response = try await minitiAPIService.generateDocsPlaybook(
                    deviceId: deviceId,
                    transcript: transcript,
                    docsMcpURL: mcpURL,
                    model: OpenAIModel.gpt54Mini.rawValue,
                    topic: topic,
                    requestSeq: seq,
                    language: language
                )
                if response.meta?.degraded == true {
                    return .transient("Docs service is busy. Tap to try again.")
                }
                if let card = response.docs.first(where: { !$0.citations.isEmpty }) {
                    return .answered(card)
                }
                return .noMatch
            }

            guard let insightsService, !openaiApiKey.isEmpty else {
                return .failure("Add your OpenAI API key in Settings to look up docs.")
            }
            let retrieved = try await DocsMCPService.retrieveChunks(mcpURL: mcpURL, query: topic)
            if let card = try await insightsService.generateDocsCard(
                topic: topic,
                chunks: retrieved.chunks,
                transcript: transcript,
                apiKey: openaiApiKey,
                language: language
            ) {
                return .answered(card)
            }
            return .noMatch
        } catch {
            // A 402 (docs quota exhausted) surfaces as ServiceError.limitReached —
            // route it to the upgrade prompt, not a generic lookup failure. This is
            // the backstop for when the client's cached usage is stale.
            if let serviceError = error as? MinitiAPIService.ServiceError,
               case .limitReached = serviceError {
                return .quotaReached
            }
            // Timeouts (MCP or backend) are transient — present them as retryable
            // "busy", not a hard error.
            if let mcpError = error as? DocsMCPService.MCPError, case .timeout = mcpError {
                return .transient("Docs lookup timed out. Tap to try again.")
            }
            if let serviceError = error as? MinitiAPIService.ServiceError, case .rateLimited = serviceError {
                return .transient("Docs service is busy. Tap to try again.")
            }
            DebugLogger.shared.log(.app, "Docs topic lookup FAILED: \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: "docs", stage: "helper")
            let message = (error as? DocsMCPService.MCPError)?.errorDescription
                ?? "Docs lookup failed. Check the MCP URL and your connection."
            return .failure(message)
        }
    }

    /// Auto-look-up pending topics (Pro/BYOK only), bounded by a small concurrency
    /// cap. Slots are reserved synchronously so a burst can't exceed the cap.
    private func autoLookupPendingDocTopicsIfEligible() {
        guard canAutoLookupDocs else { return }
        for topic in liveDocTopics where topic.lookupState == .pending {
            guard docsLookupInFlight.count < maxConcurrentDocsLookups else { break }
            guard !docsLookupInFlight.contains(topic.id) else { continue }
            docsLookupInFlight.insert(topic.id)
            setLiveDocTopicState(id: topic.id, state: .lookingUp)
            let topicID = topic.id
            Task { @MainActor in await self.runLiveDocTopicLookup(id: topicID) }
        }
    }

    /// Manually look up a single topic for the current meeting.
    func lookupDocTopic(id: String) async {
        guard !docsLookupInFlight.contains(id) else { return }
        if !canAutoLookupDocs, docsLookupQuotaReached {
            docsLookupError = docsQuotaReachedMessage
            return
        }
        docsLookupInFlight.insert(id)
        setLiveDocTopicState(id: id, state: .lookingUp)
        await runLiveDocTopicLookup(id: id)
    }

    /// Runs one live-meeting topic lookup assuming its slot is reserved and its
    /// state is already `.lookingUp`.
    private func runLiveDocTopicLookup(id: String) async {
        defer { docsLookupInFlight.remove(id) }
        guard let topic = liveDocTopics.first(where: { $0.id == id }) else { return }
        guard let transcript = currentDocsTranscript() else {
            setLiveDocTopicState(id: id, state: .failed, errorMessage: "No transcript to look up yet.")
            return
        }
        let languageRevision = languageRequestRevision
        let meetingID = currentMeeting?.id
        let outcome = await resolveDocCard(topic: topic.label, transcript: transcript, language: meetingLanguage)
        guard currentMeeting?.id == meetingID else { return }
        guard languageRequestRevision == languageRevision else {
            setLiveDocTopicState(id: id, state: .pending)
            return
        }
        applyLiveDocOutcome(outcome, toTopicID: id)
        saveCurrentMeetingIfNeeded()
        autoLookupPendingDocTopicsIfEligible()
    }

    private func setLiveDocTopicState(id: String, state: DocTopic.LookupState, errorMessage: String? = nil) {
        guard let idx = liveDocTopics.firstIndex(where: { $0.id == id }) else { return }
        liveDocTopics[idx].lookupState = state
        liveDocTopics[idx].errorMessage = errorMessage
        currentMeeting?.docTopics = liveDocTopics
    }

    private func applyLiveDocOutcome(_ outcome: DocCardOutcome, toTopicID id: String) {
        guard let idx = liveDocTopics.firstIndex(where: { $0.id == id }) else { return }
        var topic = liveDocTopics[idx]
        switch outcome {
        case .answered(let card):
            topic.card = card
            topic.lookupState = .answered
            topic.errorMessage = nil
            docsSuccessCount += 1
            docsLookupError = nil
        case .noMatch:
            topic.card = nil
            topic.lookupState = .noMatch
            topic.errorMessage = nil
        case .transient(let message):
            // Keep any prior card; a busy blip shouldn't wipe an earlier answer.
            topic.lookupState = .busy
            topic.errorMessage = message
            docsLookupError = message
        case .failure(let message):
            topic.lookupState = .failed
            topic.errorMessage = message
            docsLookupError = message
        case .quotaReached:
            topic.lookupState = .pending
            docsLookupError = docsQuotaReachedMessage
        }
        liveDocTopics[idx] = topic
        currentMeeting?.docTopics = liveDocTopics
    }

    /// Manually look up a single topic for a saved history meeting.
    func lookupDocTopic(id: String, for meeting: Meeting) async {
        guard let topic = meeting.docTopics.first(where: { $0.id == id }) else { return }
        if !canAutoLookupDocs, docsLookupQuotaReached {
            docsLookupError = docsQuotaReachedMessage
            return
        }
        let request = beginSavedAIRequest(meeting, scope: "doc:" + id)
        defer {
            if savedAIRequests[request.key] == request.id, !isMeetingDeleted(meeting.id),
               meeting.docTopics.first(where: { $0.id == id })?.lookupState == .lookingUp {
                updateHistoryDocTopic(id: id, in: meeting) { $0.lookupState = .pending }
            }
            finishSavedAIRequest(request)
        }
        let oldTopics = meeting.docTopicsJSON
        let transcript = meeting.fullTranscript
        let language = meeting.language
        updateHistoryDocTopic(id: id, in: meeting) { t in
            t.lookupState = .lookingUp
            t.errorMessage = nil
        }
        let outcome = await resolveDocCard(topic: topic.label, transcript: transcript, language: language)
        // The meeting can be deleted from history while the lookup is in flight.
        guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
        updateHistoryDocTopic(id: id, in: meeting) { t in
            switch outcome {
            case .answered(let card):
                t.card = card
                t.lookupState = .answered
                t.errorMessage = nil
            case .noMatch:
                t.card = nil
                t.lookupState = .noMatch
                t.errorMessage = nil
            case .transient(let message):
                t.lookupState = .busy
                t.errorMessage = message
                self.docsLookupError = message
            case .failure(let message):
                t.lookupState = .failed
                t.errorMessage = message
                self.docsLookupError = message
            case .quotaReached:
                t.lookupState = .pending
                self.docsLookupError = self.docsQuotaReachedMessage
            }
        }
        guard commit(.docsLookup, revert: {
            meeting.docTopicsJSON = oldTopics
            if self.currentMeeting?.id == meeting.id { self.liveDocTopics = meeting.docTopics }
        }) else { return }

        if case .answered = outcome {
            docsSuccessCount += 1
            docsLookupError = nil
            #if os(macOS)
            if autoExportMarkdown {
                let markdown = meeting.fullMeetingAsMarkdown()
                exportMeetingAsMarkdownFile(markdown: markdown, meeting: meeting)
            }
            #endif
            if !webhookURL.isEmpty {
                enqueueWebhook(WebhookService.payloadFromMeeting(meeting))
            }
        }
    }

    private func updateHistoryDocTopic(id: String, in meeting: Meeting, _ mutate: (inout DocTopic) -> Void) {
        var topics = meeting.docTopics
        guard let idx = topics.firstIndex(where: { $0.id == id }) else { return }
        mutate(&topics[idx])
        meeting.docTopics = topics
        if currentMeeting?.id == meeting.id { liveDocTopics = topics }
    }

    // MARK: - Speaker Names Inference

    /// Ephemeral Deepgram keyterms from the active meeting/calendar context
    /// (attendee names, company domains, short meeting title).
    private func deepgramSessionKeyterms() -> [String] {
        if let meeting = currentMeeting {
            return PersonalDictionaryPreferences.sessionKeyterms(
                meetingTitle: meeting.displayTitle,
                attendees: meeting.attendees.map {
                    (displayName: $0.displayName, domain: $0.domain, isSelf: $0.isSelf)
                }
            )
        }
        if let event = selectedCalendarEvent {
            return PersonalDictionaryPreferences.sessionKeyterms(
                meetingTitle: event.title,
                attendees: event.attendees.map {
                    (displayName: $0.displayName, domain: $0.domain, isSelf: $0.isSelf)
                }
            )
        }
        return []
    }

    /// Build the list of candidate real names to bias the LLM toward.
    /// Currently drawn from calendar attendees (excluding the local user).
    private func speakerNameCandidates() -> [String] {
        Self.calendarSpeakerAttendees(currentMeeting?.attendees ?? []).map(SpeakerAttendeeMatcher.displayName)
    }

    nonisolated static func calendarSpeakerAttendees(_ attendees: [MeetingAttendee]) -> [MeetingAttendee] {
        var seen = Set<String>()
        return attendees.filter { attendee in
            guard !attendee.isSelf, attendee.responseStatus.lowercased() != "declined" else { return false }
            let identity = attendee.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return identity.isEmpty || seen.insert(identity).inserted
        }
    }

    /// Managed Jev speaker naming (opt-in). Returns nil, meaning "use GPT as today", when
    /// the setting is off, there are no calendar candidates, no speaker still needs a name,
    /// or the classifier fails. Answers still pass `transcriptSupportedSpeakerNames` after
    /// this, exactly like GPT answers.
    private func inferSpeakerNamesWithJevIfEnabled(
        finalSegments: [LiveSegment],
        candidates: [String],
        meetingID: UUID
    ) async -> [String: String]? {
        guard appMode == .managed, jevClassifierEnabled, let minitiAPIService else { return nil }
        guard !candidates.isEmpty else { return nil }
        let unresolved = Self.unresolvedSpeakerIDs(in: finalSegments, named: liveSpeakerNames, overrides: liveSpeakerOverrides, selfIDs: liveSelfSpeakerIDs)
        guard !unresolved.isEmpty else { return nil }
        let kept = Self.jevSpeakerNamingSegments(finalSegments, candidateNames: candidates)
        let transcript = transcriptTextWithSpeakerIDs(from: kept)
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let attendees = (currentMeeting?.attendees ?? []).filter { $0.responseStatus.lowercased() != "declined" }.compactMap { attendee -> MinitiAPIService.ClassifyAttendee? in
            let name = attendee.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return nil }
            return MinitiAPIService.ClassifyAttendee(name: name, role: nil, isSelf: attendee.isSelf)
        }
        guard attendees.contains(where: { !$0.isSelf }) else { return nil }
        do {
            let deviceId = DeviceIdentifier.getOrCreateDeviceId()
            let result = try await minitiAPIService.classifySpeakerNames(
                deviceId: deviceId,
                transcript: transcript,
                attendees: attendees,
                speakerIDs: unresolved.map(String.init)
            )
            guard currentMeeting?.id == meetingID else { return nil }
            DebugLogger.shared.log(.app, "Speaker-names via Jev: ids=\(unresolved), kept=\(kept.count)/\(finalSegments.count) turns, named=\(result.namedSpeakers.count)")
            return result.namedSpeakers
        } catch {
            DebugLogger.shared.log(.app, "Speaker-names via Jev failed, using GPT: \(error.localizedDescription)")
            return nil
        }
    }

    /// Speaker IDs with speech that have neither an inferred name nor a user override,
    /// excluding the person recording.
    nonisolated static func unresolvedSpeakerIDs(in segments: [LiveSegment], named: [String: String], overrides: Set<String>, selfIDs: Set<Int>) -> [Int] {
        var seen: [Int] = []
        for segment in segments where segment.isFinal {
            let id = segment.speaker
            guard !selfIDs.contains(id), !seen.contains(id) else { continue }
            guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let key = String(id)
            if overrides.contains(key) { continue }
            if !(named[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            seen.append(id)
        }
        return seen.sorted()
    }

    /// Turns worth sending for attendee naming: the first 6 finals, any final that contains
    /// an attendee first name or an introduction pattern, and one neighbour either side.
    /// Bounds the state Jev sees (it degrades with irrelevant context) and keeps the words
    /// that carry naming evidence.
    nonisolated static func jevSpeakerNamingSegments(_ segments: [LiveSegment], candidateNames: [String]) -> [LiveSegment] {
        let finals = segments.filter { $0.isFinal }
        guard !finals.isEmpty else { return [] }
        let names = candidateNames.flatMap { [$0, String($0.split(separator: " ").first ?? "")] }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { $0.count > 2 }
        let intro = try? NSRegularExpression(pattern: "\\b(i'm|i am|this is|my name is|it's me|speaking|here)\\b", options: [.caseInsensitive])
        var keep = Set<Int>()
        for (index, segment) in finals.enumerated() {
            let lower = segment.text.lowercased()
            let mentionsName = names.contains { name in
                lower.range(of: "\\b\(NSRegularExpression.escapedPattern(for: name))\\b", options: .regularExpression) != nil
            }
            let hasIntro = intro.map { $0.firstMatch(in: segment.text, range: NSRange(segment.text.startIndex..., in: segment.text)) != nil } ?? false
            if index < 6 || mentionsName || hasIntro {
                keep.insert(index)
                if index > 0 { keep.insert(index - 1) }
                if index + 1 < finals.count { keep.insert(index + 1) }
            }
        }
        return finals.enumerated().filter { keep.contains($0.offset) }.map(\.element)
    }

    /// When the calendar has exactly one non-self named attendee and the
    /// transcript has exactly one confirmed system-channel speaker with enough
    /// speech, name that speaker after the attendee without an API request.
    /// Returns true when a name was applied.
    /// Current-epoch provider finals, with transient fragment IDs below threshold ignored.
    func stableCalendarSpeaker(finalSegments: [LiveSegment], includeEarlierEpochs: Bool = false) -> (Int, MeetingAttendee)? {
        let attendees = Self.calendarSpeakerAttendees(currentMeeting?.attendees ?? [])
        guard attendees.count == 1, let attendee = attendees.first else { return nil }
        // On-device identities survive socket/language changes. Earlier competing
        // identities remain evidence against enrolling a calendar guest.
        let wholeSession = includeEarlierEpochs || !(deepgramService?.onDeviceSpeakerMap[.system] ?? [:]).isEmpty
        var results: [Int: Set<UUID>] = [:]
        for segment in finalSegments.reversed() {
            if !wholeSession && segment.timestamp < deepgramTimelineOffset { break }
            guard segment.isFinal, segment.source == .system,
                  !effectiveLiveSelfSpeakerIDs.contains(segment.speaker),
                  !DeepgramService.isMicAppSpeakerID(segment.speaker),
                  liveSpeakerNames[String(segment.speaker)] != Self.unavailableSpeakerName,
                  !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            results[segment.speaker, default: []].insert(segment.finalResultID ?? segment.id)
        }
        let stable = results.filter { $0.value.count >= 5 }
        guard stable.count == 1, let id = stable.first?.key else { return nil }
        return (id, attendee)
    }

    @discardableResult
    func applyOneToOneCalendarSpeakerName(finalSegments: [LiveSegment]) -> Bool {
        guard let (speakerID, attendee) = stableCalendarSpeaker(finalSegments: finalSegments) else { return false }
        let key = String(speakerID)
        let name = SpeakerAttendeeMatcher.displayName(for: attendee)
        guard !liveSpeakerOverrides.contains(key), !livePrintMatchedIDs.contains(key) else { return false }
        if currentMeeting?.speakerNameEvidence[key] == SpeakerNameEvidence.introduction.rawValue,
           liveSpeakerNames[key] != name { return false }
        // A changed calendar cannot silently replace an established identity.
        if let old = liveSpeakerNames[key], old != name,
           currentMeeting?.speakerNameEvidence[key] == SpeakerNameEvidence.calendar.rawValue { return false }
        let changed = liveSpeakerNames[key] != name
        if changed { liveSpeakerNames[key] = name }
        if let meeting = currentMeeting {
            meeting.speakerNames = liveSpeakerNames
            var evidence = meeting.speakerNameEvidence; evidence[key] = SpeakerNameEvidence.calendar.rawValue
            meeting.speakerNameEvidence = evidence
            saveCurrentMeetingIfNeeded()
        }
        return changed
    }

    /// True when some non-self speaker with at least three words of speech has no
    /// inferred or user-given name yet. Shared by the cadence, 1:1 shortcut, and
    /// end-of-meeting paths so they agree on "nothing left to name".
    private func hasUnnamedNonSelfSpeaker(in finalSegments: [LiveSegment]) -> Bool {
        let selfIDs = effectiveLiveSelfSpeakerIDs
        var meaningfulSpeakers: Set<Int> = []
        for segment in finalSegments where !selfIDs.contains(segment.speaker) {
            if segment.text.split(separator: " ").count >= 3 {
                meaningfulSpeakers.insert(segment.speaker)
            }
        }
        return meaningfulSpeakers.contains { id in
            (liveSpeakerNames[String(id)] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Kick off a background speaker-name inference. No-op if disabled, already running,
    /// or the transcript is too short. Results are merged into `liveSpeakerNames`.
    private func updateSpeakerNamesInBackground(
        finalSegments: [LiveSegment],
        segmentCount: Int,
        meetingID: UUID
    ) async {
        guard autoInferSpeakerNames, !privateModeEnabled else { return }
        guard !isGeneratingSpeakerNames else { return }
        guard currentMeeting?.id == meetingID else { return }
        let transcript = transcriptTextWithSpeakerIDs(from: finalSegments)
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isGeneratingSpeakerNames = true
        defer { isGeneratingSpeakerNames = false }

        // Local free 1:1 shortcut: one non-self calendar attendee + one system
        // speaker with enough speech. Never applies to mic IDs. User overrides win.
        if applyOneToOneCalendarSpeakerName(finalSegments: finalSegments) {
            lastSpeakerNamesRequestAt = Date()
            lastSpeakerNamesSegmentCount = segmentCount
            if !hasUnnamedNonSelfSpeaker(in: finalSegments) {
                DebugLogger.shared.log(.app, "Speaker-names: 1:1 calendar shortcut named every speaker, skipping request")
                return
            }
        }

        let identityEpoch = deepgramService?.diagnosticConnectionGeneration
        let credentialGeneration = clientAuthManager.credentialGeneration
        let account = clientAuthManager.status.accountID
        let candidates = speakerNameCandidates()
        let model = OpenAIModel.gpt6Luna
        DebugLogger.shared.log(
            .app,
            "Speaker-names request: mode=\(appMode.rawValue), segments=\(segmentCount), speakers=\(Set(finalSegments.map(\.speaker)).sorted()), candidates=\(candidates.count), transcriptChars=\(trimmed.count)"
        )

        do {
            let inferred: [String: String]
            let jevNames = await inferSpeakerNamesWithJevIfEnabled(finalSegments: finalSegments, candidates: candidates, meetingID: meetingID)
            guard currentMeeting?.id == meetingID, autoInferSpeakerNames, !privateModeEnabled,
                  deepgramService?.diagnosticConnectionGeneration == identityEpoch,
                  clientAuthManager.credentialGeneration == credentialGeneration,
                  clientAuthManager.status.accountID == account else { return }
            if let jevNames {
                inferred = jevNames
            } else if appMode == .managed, let minitiAPIService {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                inferred = try await minitiAPIService.inferSpeakerNames(
                    deviceId: deviceId,
                    transcript: transcript,
                    candidates: candidates,
                    model: model.rawValue,
                    language: meetingLanguage
                )
            } else if let insightsService, !openaiApiKey.isEmpty {
                inferred = try await insightsService.inferSpeakerNames(
                    transcript: transcript,
                    candidates: candidates,
                    model: model,
                    apiKey: openaiApiKey,
                    language: meetingLanguage
                )
            } else {
                DebugLogger.shared.log(.app, "Speaker-names skipped: no inference service/key available")
                return
            }

            guard currentMeeting?.id == meetingID, autoInferSpeakerNames, !privateModeEnabled,
                  deepgramService?.diagnosticConnectionGeneration == identityEpoch,
                  clientAuthManager.credentialGeneration == credentialGeneration,
                  clientAuthManager.status.accountID == account else {
                DebugLogger.shared.log(.app, "Dropping stale speaker-names response (meeting changed)")
                return
            }

            lastSpeakerNamesRequestAt = Date()
            lastSpeakerNamesSegmentCount = segmentCount

            guard !inferred.isEmpty else {
                DebugLogger.shared.log(.app, "Speaker-names: no names inferred this cycle")
                return
            }

            let supported = Self.transcriptSupportedSpeakerNames(
                inferred,
                finalSegments: finalSegments,
                calendarAttendeeNames: candidates
            )
            let sanitized = SpeakerNamesResponse.sanitize(inferred)
            let rejected = inferred.count - supported.count
            let rejectedIDs = Set(sanitized.keys).subtracting(supported.keys).sorted()
            guard !supported.isEmpty else {
                DebugLogger.shared.log(
                    .app,
                    "Speaker-names: rejected \(inferred.count) unsupported inference(s), ids=\(rejectedIDs), inferred=\(Self.speakerNameDebugSummary(sanitized))"
                )
                return
            }

            for (key, value) in supported where currentMeeting?.speakerNameEvidence[key] == SpeakerNameEvidence.calendar.rawValue && liveSpeakerNames[key] != value {
                liveSpeakerNameSuggestions[key] = value
            }
            // Confirmed and calendar identities survive weaker or contradictory suggestions.
            var merged = liveSpeakerNames
            var applied = 0
            var skippedOverrides: [String] = []
            for (key, value) in supported where !liveSpeakerOverrides.contains(key) && !livePrintMatchedIDs.contains(key) && liveSpeakerNames[key] != Self.unavailableSpeakerName && currentMeeting?.speakerNameEvidence[key] != SpeakerNameEvidence.calendar.rawValue {
                merged[key] = value
                if let meeting = currentMeeting {
                    var evidence = meeting.speakerNameEvidence; evidence[key] = SpeakerNameEvidence.introduction.rawValue
                    meeting.speakerNameEvidence = evidence
                }
                applied += 1
            }
            for key in supported.keys where liveSpeakerOverrides.contains(key) {
                skippedOverrides.append(key)
            }
            liveSpeakerNames = merged
            currentMeeting?.speakerNames = merged
            DebugLogger.shared.log(
                .app,
                "Speaker-names applied: total=\(merged.count), added/updated=\(applied), supported=\(Self.speakerNameDebugSummary(supported)), skipped_override_ids=\(skippedOverrides.sorted()), rejected_unsupported=\(rejected), rejected_ids=\(rejectedIDs), inferred=\(Self.speakerNameDebugSummary(sanitized))"
            )
        } catch {
            DebugLogger.shared.log(.app, "Speaker-names inference failed: \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: "speaker_names", stage: "helper")
        }
    }

    /// Set or clear a user-controlled speaker name for the current live meeting.
    /// Pass a non-empty name to set + mark as overridden (inference won't overwrite).
    /// Pass `nil` or whitespace to clear the override so inference can refill.
    /// Names a live speaker after a calendar attendee and keeps the email with the meeting.
    func setLiveSpeakerAttendee(id: Int, attendee: MeetingAttendee) {
        setLiveSpeakerName(id: id, name: SpeakerAttendeeMatcher.displayName(for: attendee))
        if let meeting = currentMeeting {
            meeting.setSpeakerAttendee(id: String(id), attendee: attendee)
            saveCurrentMeetingIfNeeded()
        }
    }

    func setLiveSpeakerName(id: Int, name: String?) {
        let key = String(id)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        liveSpeakerNameSuggestions.removeValue(forKey: key)
        livePrintSuggestions.removeValue(forKey: key)
        var names = liveSpeakerNames
        var overrides = liveSpeakerOverrides
        if trimmed.isEmpty {
            names.removeValue(forKey: key)
            overrides.remove(key)
        } else {
            names[key] = trimmed
            overrides.insert(key)
        }
        liveSpeakerNames = names
        liveSpeakerOverrides = overrides

        // Mirror to the persisted meeting (if any) so the change survives across
        // resume-interrupted, app restarts, history, exports, and webhooks.
        if let meeting = currentMeeting {
            if let attendee = SpeakerAttendeeMatcher.match(name: trimmed, attendees: Self.calendarSpeakerAttendees(meeting.attendees)) {
                meeting.setSpeakerAttendee(id: key, attendee: attendee)
            } else {
                meeting.setSpeakerName(id: key, name: trimmed.isEmpty ? nil : trimmed)
            }
            liveSpeakerNames = meeting.speakerNames
            saveCurrentMeetingIfNeeded()
        }
        DebugLogger.shared.log(.app, "Speaker-name override: id=\(key), name=\(trimmed.isEmpty ? "<cleared>" : trimmed)")
    }

    /// Toggle whether a speaker is marked as the user ("You"). Supports multiple speakers
    /// being marked as self — useful when diarization splits one person across IDs. Marking
    /// clears any inferred/custom name for that ID so the resolver returns "You".
    func setLiveSelfSpeaker(id: Int, isSelf: Bool) {
        var set = liveSelfSpeakerIDs
        if isSelf {
            if set.isEmpty { set = effectiveLiveSelfSpeakerIDs }
            set.insert(id)
        } else {
            set.remove(id)
        }
        liveSelfSpeakerIDs = set

        if isSelf {
            let key = String(id)
            var names = liveSpeakerNames
            var overrides = liveSpeakerOverrides
            if names.removeValue(forKey: key) != nil { liveSpeakerNames = names }
            if overrides.remove(key) != nil { liveSpeakerOverrides = overrides }
        }
        if let meeting = currentMeeting {
            meeting.setSelfSpeaker(id: id, isSelf: isSelf)
            saveCurrentMeetingIfNeeded()
        }
        DebugLogger.shared.log(.app, "Self speaker toggle: id=\(id), isSelf=\(isSelf), total=\(liveSelfSpeakerIDs.count)")
    }

    /// Mark every confirmed mic speaker as self in one action. Display grouping
    /// already collapses self IDs, so no segment rewrite is needed.
    func markAllLiveMicSpeakersAsSelf() {
        let micIDs = liveMicSpeakerIDs
        guard micIDs.count > 1 else { return }
        for id in micIDs.sorted() {
            setLiveSelfSpeaker(id: id, isSelf: true)
        }
    }

    /// Whether the implicit "the primary mic speaker is You" default applies.
    /// Dual-source only. Withdrawn when several mic speakers exist unless the
    /// meeting is remote-likely (diarizer clones on a solo headset call).
    private var liveImplicitSelfAllowed: Bool {
        #if os(macOS)
        let dualSource = captureMicrophone && captureSystemAudio
        #else
        let dualSource = false
        #endif
        return ImplicitSelfPolicy.allowed(
            micSpeakerCount: liveMicSpeakerIDs.count,
            hasDualSourceOrLegacy: dualSource,
            environment: inferredMeetingEnvironment
        )
    }

    /// The effective self-speaker set during the live session, for membership checks —
    /// explicit markings win; otherwise the primary mic speaker (1000) is implicitly
    /// "You" only in a dual-source session with at most one detected microphone
    /// speaker. Once several people share the microphone, or in mic-only capture,
    /// no one is assumed to be the user (rename / `mark as you` correct it).
    var effectiveLiveSelfSpeakerIDs: Set<Int> {
        if !liveSelfSpeakerIDs.isEmpty { return liveSelfSpeakerIDs }
        return liveImplicitSelfAllowed ? [DeepgramService.micSpeakerID] : []
    }

    /// Live-session self context for label/metrics resolution. Nil = no marks and the
    /// implicit mic default applies (resolver applies it *after* inferred names);
    /// empty = no implicit "You" at all.
    var liveSpeakerLabelSelfIDs: Set<Int>? {
        if !liveSelfSpeakerIDs.isEmpty { return liveSelfSpeakerIDs }
        return liveImplicitSelfAllowed ? nil : []
    }

    // MARK: - Automatic environment inference (internal, diagnostic only)

    /// Update the evidence snapshot from one meaningful finalized segment, then
    /// re-evaluate the inferred environment. Reads call-lifecycle and calendar
    /// context lazily so this stays decoupled from monitor callbacks. Must never
    /// perform any action beyond logging, diagnostics, and optional metadata.
    private func recordEnvironmentEvidence(for segment: DeepgramService.SpeakerSegment) {
        let wordCount = segment.text.split(separator: " ").count
        guard wordCount >= MeetingEnvironmentInferenceEngine.meaningfulFinalMinimumWordCount else { return }

        refreshEnvironmentContextEvidence()

        switch segment.source {
        case .microphone:
            environmentEvidence.hasMeaningfulMicFinal = true
            let seconds = max(0, segment.endTime - segment.startTime)
            environmentEvidence.meaningfulMicSpeechSeconds += seconds
            if segment.speaker != DeepgramService.micSpeakerID {
                environmentEvidence.additionalMicSpeakerSpeechSeconds += seconds
            }
            environmentEvidence.confirmedMicSpeakerCount = liveMicSpeakerIDs.count
        case .system:
            environmentEvidence.hasMeaningfulSystemFinal = true
            if environmentEvidence.hasAssociatedCallApp
                || environmentEvidence.recognizedCallAppActive
                || environmentEvidence.calendarEventHasConferenceURL == true {
                environmentEvidence.systemFinalWithCallContext = true
            }
        case .unknown:
            break
        }
        evaluateEnvironmentInference()
    }

    /// Call-app and calendar context are known before any transcript arrives.
    /// Refreshing them at meeting start lets a calendar-linked call with an
    /// active call app be classified remote-likely (and the mic promotion policy
    /// set to strict) before the first response, instead of after the first
    /// system final.
    private func refreshEnvironmentContextEvidence() {
        #if os(macOS)
        // Monitor unreliability is "no information", never in-room evidence.
        let snapshot = latestCallSnapshot
        let monitorReliable = snapshot?.isReliable ?? false
        environmentEvidence.hasAssociatedCallApp = callLifecycleEngine.associatedAppForEnvironmentEvidence != nil
        environmentEvidence.recognizedCallAppActive =
            monitorReliable && !(snapshot?.activeCalls.isEmpty ?? true)
        #endif
        if let event = selectedCalendarEvent {
            environmentEvidence.calendarEventHasConferenceURL = event.joinURL != nil
        }
    }

    /// Reconstruct the minimal evidence consistent with a persisted conclusion so a
    /// resumed meeting keeps its environment (and promotion policy, and implicit
    /// "You") instead of dropping to `unknown` until the next final.
    private func restoreEnvironmentInference(from meeting: Meeting) {
        resetEnvironmentInference()
        guard let raw = meeting.inferredEnvironmentRaw,
              let restored = InferredMeetingEnvironment(rawValue: raw),
              restored != .unknown else { return }
        refreshEnvironmentContextEvidence()
        environmentEvidence.confirmedMicSpeakerCount = liveMicSpeakerIDs.count
        switch restored {
        case .remoteLikely:
            environmentEvidence.systemFinalWithCallContext = true
        case .inRoomLikely:
            environmentEvidence.hasMeaningfulMicFinal = true
            environmentEvidence.meaningfulMicSpeechSeconds =
                MeetingEnvironmentInferenceEngine.inRoomObservationWindowSeconds
        case .hybridLikely:
            environmentEvidence.systemFinalWithCallContext = true
            environmentEvidence.hasMeaningfulMicFinal = true
            environmentEvidence.meaningfulMicSpeechSeconds =
                MeetingEnvironmentInferenceEngine.inRoomObservationWindowSeconds
            environmentEvidence.additionalMicSpeakerSpeechSeconds =
                MeetingEnvironmentInferenceEngine.hybridSecondaryMicSpeechSeconds
        case .unknown:
            break
        }
        evaluateEnvironmentInference()
    }

    private func evaluateEnvironmentInference() {
        let next = MeetingEnvironmentInferenceEngine.infer(environmentEvidence)
        guard next != inferredMeetingEnvironment else { return }
        let previous = inferredMeetingEnvironment
        inferredMeetingEnvironment = next
        DebugLogger.shared.log(
            .app,
            "Environment inference: \(previous.rawValue) -> \(next.rawValue) (micSpeakers=\(environmentEvidence.confirmedMicSpeakerCount), systemFinal=\(environmentEvidence.hasMeaningfulSystemFinal), callApp=\(environmentEvidence.hasAssociatedCallApp), micSpeech=\(Int(environmentEvidence.meaningfulMicSpeechSeconds))s)"
        )
        // Privacy-safe counter: state names only — no transcript, titles,
        // attendee names, URLs, or bundle IDs.
        enqueueDiagnosticEvent(
            "environment_inference_transition",
            category: .app,
            details: ["from": previous.rawValue, "to": next.rawValue]
        )
        // Optional metadata for recovery/diagnostics. Old meetings stay nil and
        // decode as unknown; no migration required.
        currentMeeting?.inferredEnvironmentRaw = next == .unknown ? nil : next.rawValue

        // B2: tighten additional-mic promotion only while remote-likely so a
        // solo headset call does not mint clones. Shared-mic rooms stay standard.
        let nextPolicy: DeepgramService.MicSpeakerPromotionPolicy =
            next == .remoteLikely ? .strict : .standard
        if deepgramService?.micSpeakerPromotionPolicy != nextPolicy {
            deepgramService?.micSpeakerPromotionPolicy = nextPolicy
            DebugLogger.shared.log(
                .deepgram,
                "Mic speaker promotion policy: \(nextPolicy.rawValue) (environment=\(next.rawValue))"
            )
        }
    }

    private func resetEnvironmentInference() {
        environmentEvidence = MeetingEnvironmentEvidence()
        inferredMeetingEnvironment = .unknown
        deepgramService?.micSpeakerPromotionPolicy = .standard
    }

    /// App speaker IDs allocated to earlier sockets stay valid after a reconnect —
    /// the identity allocator hands the new socket fresh, collision-free IDs (with
    /// single-mic continuity for the primary `1000` identity), so names, overrides,
    /// and self marks attached to existing segments must be preserved. Only the
    /// naming-request pacing resets so inference re-runs for the new identities.
    /// Capture sources this platform diarizes on device.
    private var onDeviceDiarizationSources: Set<TranscriptSource> {
        #if os(macOS)
        return [.microphone, .system]
        #else
        return [.microphone]
        #endif
    }

    /// Load or drop the on-device diarization models to match the setting. Called at
    /// launch and whenever the setting changes. Never touches an active session.
    func refreshOnDeviceDiarizationAvailability() {
        guard !ScreenshotMode.isActive else { return }
        if onDeviceSpeakerSeparationEnabled {
            onDeviceDiarization.prepare(sources: onDeviceDiarizationSources)
        } else {
            onDeviceDiarization.unload()
        }
        refreshVoicePrintAvailability()
    }

    /// Load or drop the on-device transcription model family for the meeting language to match
    /// the setting. Called at launch, when the setting changes, and when the language changes.
    /// Never touches an active session.
    func refreshOnDeviceTranscriptionAvailability() {
        guard !AccountUITestHarness.isActive, !ScreenshotMode.isActive else { return }
        if onDeviceTranscriptionEnabled, OnDeviceTranscriptionSupport.tier(forCode: meetingLanguage) != .cloudOnly {
            onDeviceTranscription.prepare(languageCode: meetingLanguage)
        } else if !onDeviceTranscriptionEnabled {
            onDeviceTranscription.unload()
        }
    }

    /// Whether a recording started now would transcribe on this device: setting on, Apple
    /// silicon, the meeting language is not cloud-only, and its model family is loaded or
    /// already on disk and loading (a few seconds after launch; the start waits for it).
    var willTranscribeOnDevice: Bool {
        guard onDeviceTranscriptionEnabled,
              OnDeviceTranscriptionService.isHardwareSupported,
              OnDeviceTranscriptionSupport.tier(forCode: meetingLanguage) != .cloudOnly else { return false }
        if onDeviceTranscription.isReady(forLanguageCode: meetingLanguage) { return true }
        return onDeviceTranscription.isPreparing(forLanguageCode: meetingLanguage)
            && OnDeviceTranscriptionService.isDownloaded(languageCode: meetingLanguage)
    }

    /// The setting is on for a language it handles, the model is not ready, and the user has
    /// not allowed Deepgram for that case: starting must be refused, visibly.
    var onDeviceTranscriptionBlocksStart: Bool {
        if privateModeEnabled, OnDeviceTranscriptionSupport.tier(forCode: meetingLanguage) == .cloudOnly {
            return true  // private mode never opens a Deepgram socket, so this language cannot record
        }
        return onDeviceTranscriptionEnabled
            && OnDeviceTranscriptionService.isHardwareSupported
            && OnDeviceTranscriptionSupport.tier(forCode: meetingLanguage) != .cloudOnly
            && !willTranscribeOnDevice
            && !onDeviceTranscriptionCloudFallback
    }

    /// The message a refused start shows, which depends on why.
    var onDeviceTranscriptionRefusalMessage: String {
        if privateModeEnabled, OnDeviceTranscriptionSupport.tier(forCode: meetingLanguage) == .cloudOnly,
           let language = TranscriptionLanguage(rawValue: meetingLanguage) {
            return "Private mode cannot transcribe \(language.englishName) on this Mac yet. Pick another language or turn private mode off."
        }
        return Self.onDeviceTranscriptionNotReadyMessage
    }

    /// How long a start waits for a model that is on disk and still loading.
    static let onDeviceTranscriptionLoadTimeout: TimeInterval = 30

    static let onDeviceTranscriptionNotReadyMessage = "The on-device transcription model is not ready. Wait for the download in Settings, Transcription, or allow Deepgram for this meeting there."

    /// Capture sources this platform transcribes on device.
    private var onDeviceTranscriptionSources: Set<TranscriptSource> {
        #if os(macOS)
        return [.microphone, .system]
        #else
        return [.microphone]
        #endif
    }

    /// Open the transcription engine for a session: the on-device recogniser when this
    /// session was started that way (and it can still start), otherwise the Deepgram socket.
    /// Both paths share every downstream contract (`TranscriptUpdate`, segments, identities).
    private func connectTranscription(
        multichannel: Bool,
        monoSource: TranscriptSource,
        preserveSpeakerIdentities: Bool,
        onDeviceSpeakerTimeline: OnDeviceSpeakerTimeline?,
        language: String? = nil
    ) async {
        guard let deepgramService else { return }
        let appliedLanguage = language ?? transcriptionLanguageSelection
        let meetingID = currentMeeting?.id
        let operation = deepgramReconnectGeneration
        let credentials = clientAuthManager.credentialGeneration
        @MainActor func stillCurrent() -> Bool {
            !Task.isCancelled && isRecording && currentMeeting?.id == meetingID
                && deepgramReconnectGeneration == operation && clientAuthManager.credentialGeneration == credentials
        }
        if sessionTranscribesOnDevice {
            if !onDeviceTranscription.isReady(forLanguageCode: appliedLanguage) {
                let ready = await onDeviceTranscription.waitUntilReady(
                    forLanguageCode: appliedLanguage, timeout: Self.onDeviceTranscriptionLoadTimeout
                )
                DebugLogger.shared.log(.app, "On-device transcription model load awaited: ready=\(ready)")
            }
            guard stillCurrent() else { return }
            let sources: Set<TranscriptSource> = multichannel ? [.microphone, .system] : [monoSource]
            let vocabulary = PersonalDictionaryPreferences.deepgramKeyterms(
                personalTerms: PersonalDictionaryPreferences.currentTerms(),
                sessionTerms: deepgramSessionKeyterms()
            )
            if let session = await onDeviceTranscription.beginSession(
                sources: sources.intersection(onDeviceTranscriptionSources),
                languageCode: appliedLanguage,
                vocabulary: vocabulary
            ) {
                guard stillCurrent() else {
                    session.abandon()
                    onDeviceTranscription.noteSessionEnded(expectedID: session.id)
                    return
                }
                deepgramService.connectLocal(
                    session: session,
                    language: appliedLanguage,
                    multichannel: multichannel,
                    monoSource: monoSource,
                    preserveSpeakerIdentities: preserveSpeakerIdentities,
                    onDeviceSpeakerTimeline: onDeviceSpeakerTimeline
                )
                return
            }
            // The local engine could not (re)start. Never fall back to the cloud inside a
            // session the user started as local: surface it and leave transcription stopped.
            DebugLogger.shared.log(.app, "On-device transcription session could not start; transcription stopped for this meeting")
            recordingErrorMessage = "On-device transcription stopped. The recording continues without a transcript."
            enqueueDiagnosticEvent("on_device_transcription_unavailable", category: .deepgram, level: .error)
            return
        }
        deepgramService.connect(
            language: appliedLanguage,
            personalDictionaryTerms: PersonalDictionaryPreferences.currentTerms(),
            sessionKeyterms: deepgramSessionKeyterms(),
            multichannel: multichannel,
            monoSource: monoSource,
            preserveSpeakerIdentities: preserveSpeakerIdentities,
            onDeviceSpeakerTimeline: onDeviceSpeakerTimeline
        )
    }

    /// Start an on-device diarization session for the sources this recording captures, or
    /// nil (Deepgram diarizes) when the setting is off or the models are not ready.
    func beginOnDeviceDiarizationSession(multichannel: Bool, monoSource: TranscriptSource, transcribesOnDevice: Bool) -> OnDeviceSpeakerTimeline? {
        let sources: Set<TranscriptSource> = multichannel ? [.microphone, .system] : [monoSource]
        speakerRestorationDeadlineTask?.cancel()
        speakerRestoration = SpeakerRestoration()
        deepgramService?.requiresProviderSpeakerLabels = false
        recordingSpeakerTranscribesOnDevice = transcribesOnDevice
        recordingSpeakerSeparationRequested = onDeviceSpeakerSeparationEnabled
        var timeline: OnDeviceSpeakerTimeline?
        recordingSpeakerSessionID = nil
        if onDeviceSpeakerSeparationEnabled {
            timeline = onDeviceDiarization.beginSession(sources: sources, collector: makeVoicePrintCollector())
            if timeline != nil { recordingSpeakerSessionID = onDeviceDiarization.activeSessionID }
        }
        if timeline != nil { sessionSpeakerState = .onDevice }
        else if transcribesOnDevice {
            // Local-only capture has no provider diarizer to fall back to.
            if recordingSpeakerSeparationRequested {
                timeline = OnDeviceSpeakerTimeline(sources: sources)
                timeline?.invalidate()
            }
            sessionSpeakerState = .unavailable
        } else { sessionSpeakerState = .deepgram }
        recordingSpeakerTimeline = timeline
        reportSpeakerState(failure: timeline?.isReliable == false || (onDeviceSpeakerSeparationEnabled && timeline == nil) ? "not_ready" : nil)
        return timeline
    }

    func handleLocalSpeakerFailure(id: UUID, reason: OnDeviceDiarizationService.Failure) {
        guard recordingSpeakerSessionID == id, onDeviceDiarization.activeSessionID == id, isRecording || isFinalizingMeeting else { return }
        sessionSpeakerState = .unavailable
        livePrintSuggestions = [:]
        reportSpeakerState(failure: reason.rawValue)
        #if os(macOS)
        guard isRecording, !recordingSpeakerTranscribesOnDevice,
              speakerRestoration.begin(now: ProcessInfo.processInfo.systemUptime) else { return }
        deepgramService?.requiresProviderSpeakerLabels = true
        deepgramService?.onProviderSpeakerEvidence = { [weak self] generation in
            guard let self, self.isRecording,
                  self.speakerRestoration.observe(generation) else { return }
            self.sessionSpeakerState = .deepgram
            self.reportSpeakerState(failure: nil)
        }
        speakerRestorationDeadlineTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard let self, self.recordingSpeakerSessionID == id, self.isRecording,
                  self.speakerRestoration.phase == .pending else { return }
            // The sleep deadline has elapsed even if systemUptime paused during Mac sleep.
            self.speakerRestoration.cancel()
            // Speaker recovery has a deadline; transport recovery retains its owner
            // and continues normally if the connection is still down.
        }
        if deepgramReconnectTask == nil { scheduleDeepgramReconnect(reason: "speaker restoration") }
        #endif
    }

    private func reportSpeakerState(failure: String?) {
        guard shareDiagnostics, appMode == .managed, !privateModeEnabled else { return }
        var fields = ["schema_version": "1", "speaker_engine": sessionSpeakerState.rawValue,
                      "transcription_engine": recordingSpeakerTranscribesOnDevice ? "on_device" : "deepgram"]
        if let failure { fields["speaker_failure"] = failure }
        enqueueDiagnosticEvent(failure == nil ? "speaker_separation_state" : "speaker_separation_failed",
                               category: .audio, level: failure == nil ? .info : .warning, details: fields)
    }

    /// Audio callback that feeds the on-device diarizer (when a session is active) and then
    /// Deepgram. Order matters: the diarizer clock advances before the socket sees the packet.
    private func makeAudioBufferHandler(multichannel: Bool, monoSource: TranscriptSource) -> @Sendable (Data, TimeInterval) -> Void {
        let diarization = onDeviceDiarization
        let speakerSessionID = recordingSpeakerSessionID
        let origin = audioMeetingClockOrigin
        deepgramService?.audioWillSubmit = { data in
            if let speakerSessionID {
                diarization.ingest(data, multichannel: multichannel, monoSource: monoSource, expectedID: speakerSessionID)
            }
        }
        return { [weak deepgramService] data, captureTime in
            deepgramService?.sendCapturedAudio(CapturedPCMFrame(data: data, captureTime: captureTime,
                meetingTime: max(0, captureTime - origin)))
        }
    }

    func resetSpeakerIdentityForDeepgramReconnect() {
        lastSpeakerNamesSegmentCount = 0
        lastSpeakerNamesRequestAt = nil
        DebugLogger.shared.log(
            .app,
            "Deepgram reconnect: speaker identities preserved (names=\(liveSpeakerNames.count), overrides=\(liveSpeakerOverrides.count), self=\(liveSelfSpeakerIDs.count)); naming pacing reset"
        )
    }

    // MARK: - Zoned Out catch-up

    var canRequestZonedOutCatchUp: Bool {
        guard isRecording, currentMeeting != nil else { return false }
        let finalCount = liveSegments.count
        return finalCount >= catchUpTriggerMinSegments && !isGeneratingCatchUp
    }

    /// Present the Zoned Out catch-up UI and kick off a fresh fetch.
    func triggerZonedOutCatchUp() {
        guard isRecording, currentMeeting != nil else { return }
        DebugLogger.shared.log(.app, "Zoned out catch-up requested")
        isZonedOutPresented = true
        activeCatchUpTask?.cancel()
        activeCatchUpTask = Task { @MainActor [weak self] in
            await self?.fetchZonedOutCatchUp(userInitiated: true)
        }
    }

    /// Re-fetch the catch-up while the sheet is already open.
    func refreshZonedOutCatchUp() {
        guard isRecording, currentMeeting != nil, !privateModeEnabled else { return }
        activeCatchUpTask?.cancel()
        activeCatchUpTask = Task { @MainActor [weak self] in
            await self?.fetchZonedOutCatchUp(userInitiated: true)
        }
    }

    func dismissZonedOutCatchUp() {
        // Idempotent — safe to call repeatedly (e.g. when the sheet swipes down
        // AND the user taps "done"). Cancels any in-flight fetch; the in-flight
        // task self-exits via `Task.isCancelled` check before applying state.
        activeCatchUpTask?.cancel()
        activeCatchUpTask = nil
        isGeneratingCatchUp = false
        if isZonedOutPresented {
            isZonedOutPresented = false
        }
    }

    private func resetZonedOutState() {
        activeCatchUpTask?.cancel()
        activeCatchUpTask = nil
        zonedOutCatchUp = nil
        zonedOutCatchUpError = nil
        isGeneratingCatchUp = false
        isZonedOutPresented = false
        zonedOutCatchUpGeneratedAt = nil
    }

    @MainActor
    private func fetchZonedOutCatchUp(userInitiated: Bool) async {
        await withAIObservation(stage: "helper") {
            await observedFetchZonedOutCatchUp(userInitiated: userInitiated)
        }
    }

    private func observedFetchZonedOutCatchUp(userInitiated: Bool) async {
        if isGeneratingCatchUp {
            DebugLogger.shared.log(.app, "Zoned out catch-up skipped: already in flight")
            return
        }

        let finalSegments = liveSegments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.timestamp < $1.timestamp }

        guard !finalSegments.isEmpty else {
            zonedOutCatchUpError = "not enough speech captured yet. try again in a few seconds"
            return
        }

        let meetingIDAtRequest = currentMeeting?.id
        let languageRevision = languageRequestRevision
        let recentSegments = recentCatchUpSegments(from: finalSegments)
        let recentTranscript = transcriptText(from: recentSegments)
        let fullTranscript = transcriptText(from: finalSegments)

        guard !recentTranscript.isEmpty else {
            zonedOutCatchUpError = "not enough speech captured yet. try again in a few seconds"
            return
        }

        isGeneratingCatchUp = true
        zonedOutCatchUpError = nil

        DebugLogger.shared.log(
            .app,
            "Zoned out catch-up start: recentSegments=\(recentSegments.count), recentChars=\(recentTranscript.count), fullChars=\(fullTranscript.count)"
        )

        do {
            let result: CatchUpResult
            if appMode == .managed, let minitiAPIService {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                result = try await minitiAPIService.generateCatchUp(
                    deviceId: deviceId,
                    recentTranscript: recentTranscript,
                    fullTranscript: fullTranscript,
                    model: OpenAIModel.gpt6Luna.rawValue,
                    language: meetingLanguage
                )
            } else {
                guard let insightsService, !openaiApiKey.isEmpty else {
                    zonedOutCatchUpError = "openai api key required in settings"
                    isGeneratingCatchUp = false
                    return
                }
                result = try await insightsService.generateCatchUp(
                    recentTranscript: recentTranscript,
                    fullTranscript: fullTranscript,
                    model: .gpt6Luna,
                    apiKey: openaiApiKey,
                    language: meetingLanguage
                )
            }

            if Task.isCancelled {
                DebugLogger.shared.log(.app, "Dropping cancelled catch-up response")
                isGeneratingCatchUp = false
                return
            }

            guard currentMeeting?.id == meetingIDAtRequest, languageRevision == languageRequestRevision else {
                DebugLogger.shared.log(.app, "Dropping stale catch-up response (meeting changed)")
                isGeneratingCatchUp = false
                return
            }

            if result.isEmpty {
                zonedOutCatchUp = nil
                zonedOutCatchUpError = "catch-up not available yet. keep recording for a bit and try again"
            } else {
                zonedOutCatchUp = result
                zonedOutCatchUpError = nil
                zonedOutCatchUpGeneratedAt = Date()
            }
            isGeneratingCatchUp = false
            _ = userInitiated
        } catch {
            // Cancellation is not a failure — the user (or a new request) cancelled us.
            if Task.isCancelled || AIRequestDiagnostics.category(error) == "cancelled" {
                DebugLogger.shared.log(.app, "Zoned out catch-up cancelled")
                reportAIRequestFailure(error, mode: "catchup", stage: "helper")
                isGeneratingCatchUp = false
                return
            }
            DebugLogger.shared.log(.app, "Zoned out catch-up FAILED: \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: "catchup", stage: "helper")
            if zonedOutCatchUp == nil {
                zonedOutCatchUpError = "couldn't generate catch-up: \(error.localizedDescription.lowercased())"
            } else {
                zonedOutCatchUpError = "couldn't refresh catch-up. showing the last one"
            }
            isGeneratingCatchUp = false
        }
    }

    /// Tail segments inside the catch-up window (default 3 minutes of wall-clock transcript time).
    /// Always keeps at least `catchUpFallbackWindowSegments` so we can still catch up in quiet meetings.
    private func recentCatchUpSegments(from finalSegments: [LiveSegment]) -> [LiveSegment] {
        guard !finalSegments.isEmpty else { return [] }
        guard let last = finalSegments.last else { return finalSegments }
        let cutoff = last.timestamp - catchUpRecentWindowSeconds
        let windowed = finalSegments.filter { $0.timestamp >= cutoff }
        if windowed.count >= catchUpFallbackWindowSegments { return windowed }
        let minCount = min(finalSegments.count, catchUpFallbackWindowSegments)
        return Array(finalSegments.suffix(minCount))
    }

    private func fetchLiveInsights(
        mode: InsightsMode,
        transcript: String,
        finalSegments: [LiveSegment],
        existingSummary: String?,
        existingTitle: String?
    ) async -> LiveInsightsFetchResult? {
        await withAIObservation(stage: "live") {
            await observedFetchLiveInsights(mode: mode, transcript: transcript, finalSegments: finalSegments, existingSummary: existingSummary, existingTitle: existingTitle)
        }
    }

    private func observedFetchLiveInsights(
        mode: InsightsMode,
        transcript: String,
        finalSegments: [LiveSegment],
        existingSummary: String?,
        existingTitle: String?
    ) async -> LiveInsightsFetchResult? {
        let languageRevision = languageRequestRevision
        let model = OpenAIModel.forInsights(mode)
        // Template requests carry their definition and, after the first fill, the current
        // sections as a stability baseline (the backend's lightweight incremental mode).
        let requestTemplate: InsightTemplate? = mode == .template ? liveTemplate : nil
        let requestPreviousTemplateSections: [String: String]? =
            mode == .template && templateSuccessCount > 0 && !liveTemplateSections.isEmpty ? liveTemplateSections : nil
        
        do {
            let insights: InsightsService.LiveInsights
            let requestPlan = makeManagedInsightsRequestPlan(
                mode: mode,
                finalSegments: finalSegments,
                fullTranscript: transcript
            )
            let usedIncrementalPayload = requestPlan.usesIncrementalPayload
            
            if appMode == .managed, let minitiAPIService {
                let seq: Int
                let lastApplied: Int
                switch mode {
                case .standard:
                    standardRequestSeq += 1
                    seq = standardRequestSeq
                    lastApplied = lastAppliedStandardSeq
                case .meddpicc:
                    meddpiccRequestSeq += 1
                    seq = meddpiccRequestSeq
                    lastApplied = lastAppliedMeddpiccSeq
                case .questions:
                    questionsRequestSeq += 1
                    seq = questionsRequestSeq
                    lastApplied = lastAppliedQuestionsSeq
                case .template:
                    templateRequestSeq += 1
                    seq = templateRequestSeq
                    lastApplied = lastAppliedTemplateSeq
                case .training, .docs:
                    seq = 0
                    lastApplied = -1
                }
                DebugLogger.shared.log(
                    .app,
                    "Live insights request: mode=\(mode.rawValue), model=\(model.rawValue), fullTranscriptChars=\(transcript.count), requestTranscriptChars=\(requestPlan.transcriptForRequest.count), incremental=\(usedIncrementalPayload), requestSeq=\(seq)"
                )
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let response: ManagedInsightsResponse
                if mode == .meddpicc {
                    response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId, transcript: requestPlan.transcriptForRequest,
                        existingSummary: existingSummary, existingTitle: existingTitle,
                        mode: mode.rawValue, model: model.rawValue,
                        incrementalPayload: requestPlan.incrementalPayload,
                        requestSeq: seq,
                        language: meetingLanguage
                    )
                } else {
                    let meetingAttendees = currentMeeting?.attendees ?? []
                    let attendeesPayload: [[String: String]]? = meetingAttendees.isEmpty ? nil : meetingAttendees.compactMap { a in
                        var entry: [String: String] = ["domain": a.domain]
                        if let name = a.displayName { entry["name"] = name }
                        if a.isOrganizer { entry["role"] = "organizer" }
                        else if a.isSelf { entry["role"] = "self" }
                        return entry
                    }
                    response = try await minitiAPIService.generateInsights(
                        deviceId: deviceId, transcript: requestPlan.transcriptForRequest,
                        existingSummary: existingSummary, existingTitle: existingTitle,
                        mode: mode.rawValue, model: model.rawValue,
                        incrementalPayload: requestPlan.incrementalPayload,
                        requestSeq: seq,
                        language: meetingLanguage,
                        attendees: attendeesPayload,
                        template: requestTemplate,
                        previousTemplateSections: requestPreviousTemplateSections
                    )
                }
                if let responseSeq = response.meta?.requestSeq, responseSeq < lastApplied {
                    DebugLogger.shared.log(.app, "Dropping stale insights response: mode=\(mode.rawValue), responseSeq=\(responseSeq) < lastApplied=\(lastApplied)")
                    reportAIRequestFailure(CancellationError(), mode: mode.rawValue, stage: "live", category: "superseded")
                    return nil
                }
                insights = response.toLiveInsights(template: requestTemplate)
                guard languageRevision == languageRequestRevision else { return nil }
                return LiveInsightsFetchResult(
                    insights: insights,
                    usedIncrementalPayload: usedIncrementalPayload,
                    meta: response.meta
                )
            } else {
                DebugLogger.shared.log(
                    .app,
                    "Live insights request: mode=\(mode.rawValue), model=\(model.rawValue), fullTranscriptChars=\(transcript.count), requestTranscriptChars=\(requestPlan.transcriptForRequest.count), incremental=\(usedIncrementalPayload)"
                )
                guard let insightsService, !openaiApiKey.isEmpty else { return nil }
                insights = try await insightsService.generateLiveInsights(
                    transcript: requestPlan.transcriptForRequest, existingSummary: existingSummary,
                    existingTitle: existingTitle, mode: mode,
                    model: model, apiKey: openaiApiKey, language: meetingLanguage,
                    incrementalPayload: requestPlan.incrementalPayload,
                    template: requestTemplate,
                    previousTemplateSections: requestPreviousTemplateSections
                )
                guard languageRevision == languageRequestRevision else { return nil }
                return LiveInsightsFetchResult(
                    insights: insights,
                    usedIncrementalPayload: usedIncrementalPayload,
                    meta: nil
                )
            }
        } catch {
            if AIRequestDiagnostics.category(error) == "cancelled" {
                reportAIRequestFailure(error, mode: mode.rawValue, stage: "live")
                return nil
            }
            registerLiveInsightsFailure()
            DebugLogger.shared.log(.app, "Live insights FAILED (\(mode.rawValue)): \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: mode.rawValue, stage: "live")
            return nil
        }
    }

    private let managedDeltaFullRequestChars = 35_000

    private func makeManagedInsightsRequestPlan(
        mode: InsightsMode,
        finalSegments: [LiveSegment],
        fullTranscript: String
    ) -> ManagedInsightsRequestPlan {
        if appMode == .managed, mode == .questions, !managedQuestionsIncrementalEnabled {
            return ManagedInsightsRequestPlan(
                transcriptForRequest: fullTranscript,
                incrementalPayload: nil,
                usesIncrementalPayload: false
            )
        }

        let successCount: Int = {
            switch mode {
            case .standard: return standardSuccessCount
            case .meddpicc: return meddpiccSuccessCount
            case .questions: return questionsSuccessCount
            case .training, .docs, .template: return 0
            }
        }()
        if successCount < 2 {
            return ManagedInsightsRequestPlan(
                transcriptForRequest: fullTranscript,
                incrementalPayload: nil,
                usesIncrementalPayload: false
            )
        }

        let ackedSegmentCount: Int = {
            switch mode {
            case .standard: return min(managedStandardAckedSegmentCount, finalSegments.count)
            case .meddpicc: return min(managedMeddpiccAckedSegmentCount, finalSegments.count)
            case .questions: return min(managedQuestionsAckedSegmentCount, finalSegments.count)
            case .training, .docs, .template: return 0
            }
        }()
        let deltaSegments = Array(finalSegments.dropFirst(ackedSegmentCount))
        let deltaTranscript = transcriptText(from: deltaSegments)
        if deltaTranscript.count > managedDeltaFullRequestChars {
            return ManagedInsightsRequestPlan(
                transcriptForRequest: fullTranscript,
                incrementalPayload: nil,
                usesIncrementalPayload: false
            )
        }

        let hasRollingContext: Bool = {
            switch mode {
            case .standard:
                return !lastStandardSummaryContext.isEmpty || !liveSummary.isEmpty
            case .meddpicc:
                let hasMeddpiccFields = [
                    liveMetrics, liveEconomicBuyer, liveDecisionCriteria, liveDecisionProcess,
                    livePaperProcess, liveIdentifiedPain, liveChampion, liveCompetition
                ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .contains { !$0.isEmpty && $0.lowercased() != "null" }
                return !lastMeddpiccSummaryContext.isEmpty || hasMeddpiccFields
            case .questions:
                return !liveQuestions.isEmpty
            case .training, .docs, .template:
                return false
            }
        }()

        guard hasRollingContext else {
            return ManagedInsightsRequestPlan(
                transcriptForRequest: fullTranscript,
                incrementalPayload: nil,
                usesIncrementalPayload: false
            )
        }

        guard !deltaTranscript.isEmpty else {
            return ManagedInsightsRequestPlan(
                transcriptForRequest: fullTranscript,
                incrementalPayload: nil,
                usesIncrementalPayload: false
            )
        }

        let recentSegments = tailTranscriptSegments(
            from: finalSegments,
            maxChars: managedIncrementalRecentWindowChars
        )
        let recentTranscript = transcriptText(from: recentSegments)
        let transcriptForRequest = recentTranscript.isEmpty ? fullTranscript : recentTranscript

        let rollingState: MinitiAPIService.IncrementalInsightsRollingState
        switch mode {
        case .standard:
            rollingState = MinitiAPIService.IncrementalInsightsRollingState(
                summary: liveSummary.isEmpty ? nil : liveSummary,
                discussionFlow: liveDiscussionFlow,
                actionItems: liveActionItems,
                topics: liveTopics,
                suggestedTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix,
                meddpicc: nil,
                questions: nil
            )
        case .meddpicc:
            var meddpicc: [String: String] = [:]
            func put(_ key: String, _ value: String?) {
                guard let value else { return }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                guard trimmed.lowercased() != "null" else { return }
                meddpicc[key] = trimmed
            }
            put("metrics", liveMetrics)
            put("economic_buyer", liveEconomicBuyer)
            put("decision_criteria", liveDecisionCriteria)
            put("decision_process", liveDecisionProcess)
            put("paper_process", livePaperProcess)
            put("identified_pain", liveIdentifiedPain)
            put("champion", liveChampion)
            put("competition", liveCompetition)

            rollingState = MinitiAPIService.IncrementalInsightsRollingState(
                summary: nil,
                discussionFlow: [],
                actionItems: [],
                topics: [],
                suggestedTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix,
                meddpicc: meddpicc,
                questions: nil
            )
        case .questions:
            rollingState = MinitiAPIService.IncrementalInsightsRollingState(
                summary: nil,
                discussionFlow: [],
                actionItems: [],
                topics: [],
                suggestedTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix,
                meddpicc: nil,
                questions: liveQuestions.map {
                    .init(
                        question: $0.question,
                        type: $0.type,
                        context: $0.context,
                        priority: $0.priority
                    )
                }
            )
        case .training, .docs, .template:
            return ManagedInsightsRequestPlan(
                transcriptForRequest: fullTranscript,
                incrementalPayload: nil,
                usesIncrementalPayload: false
            )
        }

        let payload = MinitiAPIService.IncrementalInsightsPayload(
            strategy: "delta_recent_window_v1",
            fullSegmentCount: finalSegments.count,
            ackedSegmentCount: ackedSegmentCount,
            deltaSegmentCount: deltaSegments.count,
            recentSegmentCount: recentSegments.count,
            transcriptDelta: deltaTranscript,
            recentTranscript: recentTranscript,
            rollingState: rollingState
        )

        return ManagedInsightsRequestPlan(
            transcriptForRequest: transcriptForRequest,
            incrementalPayload: payload,
            usesIncrementalPayload: true
        )
    }

    nonisolated static func transcriptText(from segments: [LiveSegment]) -> String {
        segments
            .map { "[\($0.speakerLabel)] \($0.text)" }
            .joined(separator: "\n")
    }

    private func transcriptText(from segments: [LiveSegment]) -> String {
        if segmentsRepresentCurrentLiveTranscript(segments) {
            return cachedFullTranscript
        }
        return Self.transcriptText(from: segments)
    }

    private func transcriptTextWithSpeakerIDs(from segments: [LiveSegment]) -> String {
        if segmentsRepresentCurrentLiveTranscript(segments) {
            return cachedSpeakerIDTranscript
        }
        return Self.transcriptTextWithSpeakerIDs(from: segments)
    }

    private func segmentsRepresentCurrentLiveTranscript(_ segments: [LiveSegment]) -> Bool {
        guard segments.count == liveSegments.count else { return false }
        guard let first = segments.first, let last = segments.last,
              first.id == liveSegments.first?.id, last.id == liveSegments.last?.id else {
            return segments.isEmpty && liveSegments.isEmpty
        }
        return true
    }

    private func updateLiveTranscriptCaches(previous: [LiveSegment], current: [LiveSegment]) {
        // Array equality exits in O(1) when counts differ (the common append path),
        // but still catches a non-tail replacement accurately when counts match.
        if previous == current { return }

        let unchangedSuffixCount = min(3, min(previous.count, current.count))
        let prefixStillMatches = previous.first?.id == current.first?.id
            && (0..<unchangedSuffixCount).allSatisfy { offset in
                previous[previous.count - 1 - offset] == current[previous.count - 1 - offset]
            }

        liveTranscriptRevision &+= 1
        let canAppend = current.count > previous.count
            && (previous.isEmpty || prefixStillMatches)

        if canAppend {
            for segment in current.dropFirst(previous.count) where Self.isFinalNonEmptyLiveSegment(segment) {
                appendCachedTranscriptSegment(segment)
            }
            return
        }

        let rebuildSignpostID = OSSignpostID(log: appStatePerformanceLog)
        os_signpost(
            .begin,
            log: appStatePerformanceLog,
            name: "TranscriptCacheFullRebuild",
            signpostID: rebuildSignpostID,
            "segments=%{public}d",
            current.count
        )
        let finalized = Self.finalizedLiveSegments(from: current)
        cachedFullTranscript = Self.transcriptText(from: finalized)
        cachedSpeakerIDTranscript = Self.transcriptTextWithSpeakerIDs(from: finalized)
        cachedSaveSegments = finalized.map(Self.saveSnapshot(from:))
        os_signpost(
            .end,
            log: appStatePerformanceLog,
            name: "TranscriptCacheFullRebuild",
            signpostID: rebuildSignpostID,
            "finalized=%{public}d",
            finalized.count
        )
    }

    private func appendCachedTranscriptSegment(_ segment: LiveSegment) {
        let displayLine = "[\(segment.speakerLabel)] \(segment.text)"
        let speakerIDLine = "[SpeakerID:\(segment.speaker)] \(segment.text)"
        if !cachedFullTranscript.isEmpty { cachedFullTranscript.append("\n") }
        if !cachedSpeakerIDTranscript.isEmpty { cachedSpeakerIDTranscript.append("\n") }
        cachedFullTranscript.append(displayLine)
        cachedSpeakerIDTranscript.append(speakerIDLine)
        cachedSaveSegments.append(Self.saveSnapshot(from: segment))
    }

    nonisolated private static func saveSnapshot(from segment: LiveSegment) -> LiveSegmentSaveSnapshot {
        LiveSegmentSaveSnapshot(
            id: segment.id,
            text: segment.text.trimmingCharacters(in: .whitespacesAndNewlines),
            speaker: segment.speaker,
            timestamp: segment.timestamp,
            sourceRaw: segment.source?.rawValue,
            languageCodeRaw: segment.languageCodeRaw,
            languageEvidenceRaw: segment.languageEvidenceRaw
        )
    }

    /// Build a transcript with raw speaker IDs embedded (e.g. `[SpeakerID:1000] ...`).
    /// Used for speaker-name inference so the model returns a map keyed by the stable internal IDs.
    nonisolated static func transcriptTextWithSpeakerIDs(from segments: [LiveSegment]) -> String {
        segments
            .map { "[SpeakerID:\($0.speaker)] \($0.text)" }
            .joined(separator: "\n")
    }

    nonisolated static func transcriptSupportedSpeakerNames(
        _ inferred: [String: String], finalSegments: [LiveSegment], calendarAttendeeNames: [String] = []
    ) -> [String: String] {
        var supported: [String: String] = [:]
        let finals = finalSegments.filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        for (key, proposed) in SpeakerNamesResponse.sanitize(inferred) {
            guard let speaker = Int(key) else { continue }
            let name = speakerNameTokens(proposed)
            guard let first = name.first else { continue }
            let candidates = calendarAttendeeNames.filter { speakerNameTokens($0).first == first }
            let uniqueCalendar = candidates.count == 1 ? candidates.first : nil
            var exactIntroduction = false
            var firstIntroduction = false
            var contradictsCalendarSurname = false
            for segment in finals where segment.speaker == speaker {
                let words = normalizedWordTokens(segment.text)
                for prefix in [["i", "am"], ["i", "m"], ["my", "name", "is"]] {
                    for start in 0...min(2, words.count) {
                        let greeting = Array(words.prefix(start))
                        guard [[], ["hi"], ["hello"], ["hey"], ["hi", "everyone"], ["hello", "everyone"]].contains(greeting),
                              words.count >= start + prefix.count + 1,
                              Array(words[start..<(start + prefix.count)]) == prefix else { continue }
                        let suffix = Array(words.dropFirst(start + prefix.count))
                        guard suffix.first == first, suffix.dropFirst().first != "s" else { continue }
                        firstIntroduction = true
                        if let uniqueCalendar,
                           let intro = segment.text.range(of: #"^\s*(?:(?:hi(?: everyone)?|hello(?: everyone)?|hey)[,\s]+)?(?:i['’]m|i am|my name is)\s+"#, options: [.regularExpression, .caseInsensitive]) {
                            // Punctuation ends the introduced name: "Sarah, I lead..." is
                            // not an assertion that the surname is "I" or "the".
                            let clause = segment.text[intro.upperBound...].prefix { !",.!?;:".contains($0) }
                            let rawWords = clause.split(whereSeparator: { $0.isWhitespace })
                            let nameTail = rawWords.dropFirst().prefix { word in
                                word != "I" && word.first?.isUppercase == true
                            }
                            let introduced = speakerNameTokens(([rawWords.first.map(String.init) ?? ""] + nameTail.map(String.init)).joined(separator: " "))
                            if introduced.count > 1 && introduced != speakerNameTokens(uniqueCalendar) {
                                contradictsCalendarSurname = true
                            }
                        }
                        if Array(suffix.prefix(name.count)) == name { exactIntroduction = true }
                    }
                }
            }
            // A direct addressed reply needs its adjacent participant, not a bare nearby mention.
            var addressed = false
            for index in finals.indices where finals[index].speaker != speaker {
                let words = normalizedWordTokens(finals[index].text)
                if words.starts(with: ["thanks", first]), index > 0, finals[index - 1].speaker == speaker { addressed = true }
                let raw = finals[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
                let vocative = raw.range(of: "^" + NSRegularExpression.escapedPattern(for: first) + #"\s*,"#, options: [.regularExpression, .caseInsensitive]) != nil
                let question = raw.hasSuffix("?") && words.dropFirst(2).first == "you"
                if words.first == first, words.count > 2, (vocative || question),
                   !["t", "not"].contains(words[2]),
                   ["can", "could", "would", "what", "how", "do", "did", "will"].contains(words[1]),
                   index + 1 < finals.count, finals[index + 1].speaker == speaker,
                   let reply = normalizedWordTokens(finals[index + 1].text).first,
                   ["yes", "no", "sure", "i", "we"].contains(reply) { addressed = true }
            }
            guard firstIntroduction || addressed else { continue }
            if name.count > 1 {
                guard exactIntroduction || (!contradictsCalendarSurname && (uniqueCalendar.map { speakerNameTokens($0) == name } ?? false)) else { continue }
            } else if candidates.count > 1 { continue }
            supported[key] = name.count > 1 || contradictsCalendarSurname ? proposed : (uniqueCalendar ?? proposed)
        }
        return supported
    }

    private nonisolated static func speakerNameDebugSummary(_ names: [String: String]) -> String {
        guard !names.isEmpty else { return "[]" }
        let pairs = names
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .prefix(8)
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")
        let suffix = names.count > 8 ? ", +\(names.count - 8) more" : ""
        return "[\(pairs)\(suffix)]"
    }

    private nonisolated static func speakerNameTokens(_ name: String) -> [String] {
        normalizedWordTokens(name).filter { $0.count >= 2 }
    }

    private nonisolated static func normalizedWordTokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        var tokens: [String] = []
        var current = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    nonisolated static func tailTranscriptSegments(
        from segments: [LiveSegment],
        maxChars: Int
    ) -> [LiveSegment] {
        guard maxChars > 0 else { return [] }
        var selected: [LiveSegment] = []
        var totalChars = 0

        for segment in segments.reversed() {
            let line = "[\(segment.speakerLabel)] \(segment.text)"
            let lineCost = line.count + (selected.isEmpty ? 0 : 1)
            if !selected.isEmpty && totalChars + lineCost > maxChars {
                break
            }
            selected.append(segment)
            totalChars += lineCost
        }

        return selected.reversed()
    }

    private func tailTranscriptSegments(
        from segments: [LiveSegment],
        maxChars: Int
    ) -> [LiveSegment] {
        Self.tailTranscriptSegments(from: segments, maxChars: maxChars)
    }

    private func markManagedInsightsSuccess(
        mode: InsightsMode,
        segmentCount: Int,
        usedIncrementalPayload: Bool
    ) {
        switch mode {
        case .standard:
            managedStandardAckedSegmentCount = max(managedStandardAckedSegmentCount, segmentCount)
        case .meddpicc:
            managedMeddpiccAckedSegmentCount = max(managedMeddpiccAckedSegmentCount, segmentCount)
        case .questions:
            managedQuestionsAckedSegmentCount = max(managedQuestionsAckedSegmentCount, segmentCount)
        case .training, .docs, .template:
            return
        }

        if usedIncrementalPayload {
            DebugLogger.shared.log(.app, "Live insights incremental cursor advanced: mode=\(mode.rawValue), ackedSegments=\(segmentCount)")
        }
    }

    private func resetManagedIncrementalTracking() {
        managedStandardAckedSegmentCount = 0
        managedMeddpiccAckedSegmentCount = 0
        managedQuestionsAckedSegmentCount = 0
        standardRequestSeq = 0
        meddpiccRequestSeq = 0
        questionsRequestSeq = 0
        docsRequestSeq = 0
        lastAppliedStandardSeq = -1
        lastAppliedMeddpiccSeq = -1
        lastAppliedQuestionsSeq = -1
        standardSuccessCount = 0
        registerLiveInsightsSuccess()
        meddpiccSuccessCount = 0
        questionsSuccessCount = 0
        templateSuccessCount = 0
        docsSuccessCount = 0
        templateRequestSeq = 0
        lastAppliedTemplateSeq = -1
        standardCadenceAnchor = nil
        meddpiccCadenceAnchor = nil
        questionsCadenceAnchor = nil
        templateCadenceAnchor = nil
        standardLastAttemptAt = nil
        meddpiccLastAttemptAt = nil
        questionsLastAttemptAt = nil
        templateLastAttemptAt = nil
        lastWarmupInsightsAttemptAt = nil
        standardLastFiredSegmentCount = 0
        meddpiccLastFiredSegmentCount = 0
        questionsLastFiredSegmentCount = 0
        templateLastFiredSegmentCount = 0
    }

    private func restoreManagedIncrementalTracking(finalCount: Int) {
        managedStandardAckedSegmentCount = finalCount
        managedMeddpiccAckedSegmentCount = finalCount
        managedQuestionsAckedSegmentCount = finalCount
    }
    
    /// Apply insights from either BYOK or managed mode to the live state.
    private func applyInsights(
        _ insights: InsightsService.LiveInsights,
        segmentCount: Int,
        mode: InsightsMode
    ) {
        if mode == .meddpicc {
            if let v = insights.metrics, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveMetrics = v }
            if let v = insights.economicBuyer, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveEconomicBuyer = v }
            if let v = insights.decisionCriteria, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveDecisionCriteria = v }
            if let v = insights.decisionProcess, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveDecisionProcess = v }
            if let v = insights.paperProcess, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { livePaperProcess = v }
            if let v = insights.identifiedPain, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveIdentifiedPain = v }
            if let v = insights.champion, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveChampion = v }
            if let v = insights.competition, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { liveCompetition = v }
        } else if mode == .questions {
            if !insights.questions.isEmpty {
                liveQuestions = insights.questions
                notifyNewHighPriorityQuestions(insights.questions)
            }
        } else if mode == .template {
            if let templateID = insights.templateID, templateID == liveTemplateID {
                // A fresh fill replaces the previous sections: the model already received them
                // as the baseline, so anything dropped was contradicted or resolved.
                if !insights.templateSections.isEmpty {
                    liveTemplateSections = insights.templateSections
                }
            }
        } else {
            if !insights.summary.isEmpty { liveSummary = insights.summary }
            if !insights.actionItems.isEmpty { liveActionItems = insights.actionItems }
            if !insights.topics.isEmpty { liveTopics = insights.topics }
            if !insights.discussionFlow.isEmpty { liveDiscussionFlow = insights.discussionFlow }
        }
        
        // Only standard insights can update title to avoid MEDDPICC-only phrasing leaking into generic context.
        if let suggestedTitle = insights.suggestedTitle,
           !suggestedTitle.isEmpty,
           let meeting = currentMeeting,
           mode == .standard,
           Self.shouldAcceptSuggestedTitle(calendarEventId: meeting.calendarEventId) {
            let newSuffix = suggestedTitle.trimmingCharacters(in: .whitespaces)
            if newSuffix != currentTitleSuffix {
                currentTitleSuffix = newSuffix
                meeting.title = newSuffix
                lastTitleUpdateCount = segmentCount
                DebugLogger.shared.log(.app, "Live title updated: \(meeting.title)")
                #if os(iOS)
                updateLiveActivityState(isRecording: isRecording)
                #endif
            }
        }

        markInsightsUpdated(mode)
    }

    func publishSavedInsightsToCurrentMeeting(_ meeting: Meeting) {
        guard currentMeeting?.id == meeting.id, !isRecording else { return }
        liveSummary = meeting.summaryText ?? ""
        liveActionItems = meeting.actionItems
        liveTopics = meeting.topics
        liveDiscussionFlow = meeting.discussionFlow
        liveMetrics = meeting.meddpiccMetrics
        liveEconomicBuyer = meeting.meddpiccEconomicBuyer
        liveDecisionCriteria = meeting.meddpiccDecisionCriteria
        liveDecisionProcess = meeting.meddpiccDecisionProcess
        livePaperProcess = meeting.meddpiccPaperProcess
        liveIdentifiedPain = meeting.meddpiccIdentifiedPain
        liveChampion = meeting.meddpiccChampion
        liveCompetition = meeting.meddpiccCompetition
        liveQuestions = meeting.suggestedQuestions
        liveTemplateSections = meeting.templateSections
    }

    func liveInsightRevert(for meetingID: UUID) -> () -> Void {
        let liveSummary = self.liveSummary
        let liveActionItems = self.liveActionItems
        let liveTopics = self.liveTopics
        let liveDiscussionFlow = self.liveDiscussionFlow
        let currentTitleSuffix = self.currentTitleSuffix
        let liveMetrics = self.liveMetrics
        let liveEconomicBuyer = self.liveEconomicBuyer
        let liveDecisionCriteria = self.liveDecisionCriteria
        let liveDecisionProcess = self.liveDecisionProcess
        let livePaperProcess = self.livePaperProcess
        let liveIdentifiedPain = self.liveIdentifiedPain
        let liveChampion = self.liveChampion
        let liveCompetition = self.liveCompetition
        let liveQuestions = self.liveQuestions
        let liveTemplateSections = self.liveTemplateSections
        return { [weak self] in
            guard let self, self.currentMeeting?.id == meetingID else { return }
            self.liveSummary = liveSummary
            self.liveActionItems = liveActionItems
            self.liveTopics = liveTopics
            self.liveDiscussionFlow = liveDiscussionFlow
            self.currentTitleSuffix = currentTitleSuffix
            self.liveMetrics = liveMetrics
            self.liveEconomicBuyer = liveEconomicBuyer
            self.liveDecisionCriteria = liveDecisionCriteria
            self.liveDecisionProcess = liveDecisionProcess
            self.livePaperProcess = livePaperProcess
            self.liveIdentifiedPain = liveIdentifiedPain
            self.liveChampion = liveChampion
            self.liveCompetition = liveCompetition
            self.liveQuestions = liveQuestions
            self.liveTemplateSections = liveTemplateSections
        }
    }

    func restoreInsightFreshness(_ value: [InsightsMode: Date]) { lastInsightsUpdatedAt = value }

    private func markInsightsUpdated(_ mode: InsightsMode, meeting: Meeting? = nil) {
        let now = Date()
        let target = meeting ?? currentMeeting
        if target?.id == currentMeeting?.id { lastInsightsUpdatedAt[mode] = now }
        target?.insightsUpdatedAt = now
    }
    
    @discardableResult
    func startNewMeeting() -> Bool {
        startNewMeeting(calendarEvent: nil)
    }

    @discardableResult
    private func startNewMeeting(calendarEvent: MinitiAPIService.CalendarEvent?) -> Bool {
        DebugLogger.shared.log(.app, "startNewMeeting (mode=\(appMode.rawValue))")
        updateLogRedaction()
        guard checkCaptureAvailable() else { return false }

        guard !accountTransitionInFlight, !managedStartInFlight, !isFinalizingMeeting, !isRecording, !isStartingMeeting, !isResumingRecording else { return false }
        recordingErrorMessage = nil
        finalizationStatusText = ""
        shouldOpenMeetingAfterFinalization = false

        guard hasAcceptedTerms else {
            DebugLogger.shared.log(.app, "startNewMeeting blocked: Deepgram and OpenAI not allowed, asking")
            showThirdPartyAIConsent = true
            return false
        }
        
        switch appMode {
        case .byok:
            guard !deepgramApiKey.isEmpty || willTranscribeOnDevice else {
                showSettings = true
                return false
            }
        case .managed:
            guard !isLimitReached else { return false }
            if !privateModeEnabled && !willTranscribeOnDevice,
               clientAuthManager.accessChoiceRequired || clientAuthManager.unreadableCredentialMessage != nil {
                refreshClientAuthStatus()
                jumpToSetting("account")
                showSettings = true
                return false
            }
        }
        
        clearSmartMeetingPrompt()
        cancelAutoStartCountdown()
        pendingReminderJoinEventID = nil
        #if os(macOS)
        startPromptApp = nil
        #endif
        isStartingMeeting = true
        rescheduleMeetingReminders()
        wasAutoStopped = false
        autoStopReason = nil
        calendarEventEndedWhileRecording = false
        
        // Save previous meeting if exists and has content
        saveCurrentMeetingIfNeeded()
        lastPeriodicSaveRequestedFingerprint = nil
        trainingMetricsTask?.cancel()
        trainingMetricsTask = nil
        
        let preparedNotes = calendarEvent.map { prepNotes(for: $0) } ?? ""
        let meeting = Meeting(
            title: calendarEvent?.title ?? "untitled",
            notes: preparedNotes
        )
        meeting.language = meetingLanguage
        meeting.transcriptionModeRaw = transcriptionModeRaw
        meeting.recordedOnRaw = RecordingDevice.current.rawValue
        // A meeting recorded under private mode never goes to the cloud, even after private
        // mode is turned off; the per-meeting action in History can change that later.
        meeting.syncExcluded = cloudExclusionForNextMeeting(event: calendarEvent)
        if meeting.syncExcluded { DiagnosticTimeline.shared.record(.cloudChoice, fields: ["excluded": "true", "reason": privateModeEnabled ? "private_mode" : "rule"]) }
        activeMeetingCloudOverride = nil
        meetingCloudFeedback = nil
        if let calendarEvent {
            meeting.calendarEventId = calendarEvent.id
            meeting.calendarEventTitle = calendarEvent.title
            meeting.attendees = calendarEvent.attendees.map { $0.toMeetingAttendee() }
        }
        languageTrouble = LanguageTroubleEvidence()
        languageTroubleSuggested = false
        liveInterimLanguage = .init(code: nil, evidence: "unknown")
        currentMeeting = meeting
        selectedCalendarEvent = calendarEvent
        currentTitleSuffix = calendarEvent?.title ?? ""
        lastTitleUpdateCount = 0
        #if os(macOS)
        resetEchoReconciliation()
        #endif
        liveSegments = []
        interimText = ""
        currentSpeaker = 0
        interimSpeaker = nil
        detectedSpeakers = []
        liveMicSpeakerIDs = []
        salesDetectionSignalsSeen = []
        salesDetectionNudgeFired = false
        jevSalesScores = []
        jevSalesLastTickSegmentCount = 0
        jevSalesLastRequestAt = nil
        jevSalesHealthy = true
        resetEnvironmentInference()
        refreshEnvironmentContextEvidence()
        evaluateEnvironmentInference()
        recordingDuration = 0
        recordingStartDate = nil
        accumulatedRecordedDuration = 0
        hasUnsavedSession = true
        managedSessionError = nil
        
        // Reset live notes and insights
        liveNotes = preparedNotes
        liveSummary = ""
        liveActionItems = []
        liveTopics = []
        liveDiscussionFlow = []
        lastStandardSummaryContext = ""
        lastMeddpiccSummaryContext = ""
        trainingMetrics = nil
        liveMetrics = nil
        liveEconomicBuyer = nil
        liveDecisionCriteria = nil
        liveDecisionProcess = nil
        livePaperProcess = nil
        liveIdentifiedPain = nil
        liveChampion = nil
        liveCompetition = nil
        liveQuestions = []
        liveTemplateSections = [:]
        liveTemplateID = templateInsightsEnabled ? selectedInsightTemplate.id : nil
        liveDocTopics = []
        resetLiveVoicePrintState()
        liveSpeakerNames = [:]
        liveSpeakerNameSuggestions = [:]
        liveSpeakerOverrides = []
        liveSelfSpeakerIDs = []
        notifiedQuestionIDs = []
        lastQuestionNotificationAt = nil
        resetZonedOutState()
        resetNudgeState()
        resetInvestigationState()
        lastInsightSegmentCount = 0
        lastMEDDPICCSegmentCount = 0
        lastMEDDPICCRequestAt = nil
        lastQuestionsSegmentCount = 0
        lastQuestionsRequestAt = nil
        lastTemplateSegmentCount = 0
        lastTemplateRequestAt = nil
        lastSpeakerNamesSegmentCount = 0
        lastSpeakerNamesRequestAt = nil
        resetManagedIncrementalTracking()
        lastInsightsUpdatedAt = [:]
        
        if appMode == .managed {
            Task { await startManagedRecording() }
        } else {
            startRecording()
        }
        return true
    }
    
    func createNewSession() {
        if currentMeeting == nil {
            _ = startNewMeeting()
        } else {
            finishCurrentMeeting(then: .startUnscheduled)
        }
    }

    func endAndStartNewMeeting() {
        finishCurrentMeeting(then: .startUnscheduled)
    }

    func endAndStartCalendarMeeting(eventID: String) {
        guard let event = upcomingEvents.first(where: { $0.id == eventID }) else {
            recordingErrorMessage = "That calendar event is no longer available. Refresh your calendar and try again."
            return
        }
        finishCurrentMeeting(then: .startCalendar(event, openJoinLink: false))
    }

    /// End the current meeting and start the next calendar event, opening its join link
    /// after notes start. Explicit user action only — never used by timer paths.
    func joinAndEndAndStartCalendarMeeting(eventID: String) {
        guard let event = upcomingEvents.first(where: { $0.id == eventID }) else {
            recordingErrorMessage = "That calendar event is no longer available. Refresh your calendar and try again."
            return
        }
        finishCurrentMeeting(then: .startCalendar(event, openJoinLink: true))
    }

    /// Start taking notes for a calendar event, then open its Meet/Zoom/Teams link once.
    /// Starting is synchronous state setup; the browser takes focus afterward.
    func joinAndStartMeeting(from event: MinitiAPIService.CalendarEvent) {
        if let meeting = currentMeeting, isRecording || isStartingMeeting || isResumingRecording {
            guard meeting.calendarEventId == nil || meeting.calendarEventId == event.id else { return }
            if meeting.calendarEventId == nil {
                presentSmartMeetingPrompt(.init(id: "associate-calendar-" + UUID().uuidString, kind: .association,
                    title: "Is this the meeting you are recording?", message: event.title,
                    eventID: event.id, countdown: nil))
                pendingAssociationEvent = event
            } else { clearSmartMeetingPrompt() }
            _ = openMeetingLink(for: event)
            return
        }
        guard startMeetingFromEvent(event) else {
            // Terms, key, limit, or finalization refused the start. Opening the call
            // anyway would leave the user in a meeting miniti is not recording, and
            // would burn the one-shot guard for a start that never happened.
            DebugLogger.shared.log(.app, "Join skipped: meeting start was refused for \(event.title)")
            return
        }
        _ = openMeetingLink(for: event)
    }

    /// Open the event's conference URL. Returns false when there is no https link, the
    /// one-shot guard blocks a duplicate open for this meeting start, or the system
    /// opener fails. Never throws — join failures must not fail meeting start.
    /// - Parameter allowingRepeat: live-header rejoin after a drop; skips the one-shot set.
    @discardableResult
    func openMeetingLink(for event: MinitiAPIService.CalendarEvent, allowingRepeat: Bool = false) -> Bool {
        guard let url = event.joinURL else { return false }
        if !allowingRepeat, openedJoinLinkEventIDs.contains(event.id) {
            DebugLogger.shared.log(.app, "Join link already opened for event \(event.id); skipping duplicate")
            return false
        }
        let opened: Bool
        if let handler = testOpenURLHandler {
            opened = handler(url)
        } else {
            #if os(macOS)
            opened = NSWorkspace.shared.open(url)
            #elseif os(iOS)
            UIApplication.shared.open(url)
            opened = true
            #else
            opened = false
            #endif
        }
        if opened {
            // Record only successful opens, so a failed launch can be retried from
            // any join surface without waiting for the next meeting.
            openedJoinLinkEventIDs.insert(event.id)
            DebugLogger.shared.log(.app, "Opened join link for \(event.title)")
            #if os(macOS)
            // The browser or app that picks this link up is this meeting's call, not a
            // new meeting. Expect it, so the lifecycle engine adopts it instead of
            // prompting "End the current meeting and start a new one?".
            callLifecycleEngine.noteJoinLinkOpened()
            #endif
        } else {
            DebugLogger.shared.log(.app, "Join link open failed for \(event.title)")
        }
        return opened
    }

    private func finishCurrentMeeting(then completion: PendingMeetingCompletion) {
        guard canBeginFreshMeeting(for: completion) else { return }
        pendingMeetingCompletion = completion
        clearSmartMeetingPrompt()

        if isRecording {
            stopRecording()
        } else if isFinalizingMeeting {
            finalizationStatusText = "Saving before the next meeting…"
        } else {
            completeMeetingFinalization()
        }
    }

    private func canBeginFreshMeeting(for completion: PendingMeetingCompletion) -> Bool {
        if case .returnHome = completion { return true }
        guard hasAcceptedTerms else { return false }
        switch appMode {
        case .byok:
            guard !deepgramApiKey.isEmpty || willTranscribeOnDevice else {
                showSettings = true
                return false
            }
        case .managed:
            guard !isLimitReached, !isDeviceDisabled else { return false }
        }
        return true
    }
    
    /// Go back to home screen (clears current session after saving)
    func goHome() {
        guard !isFinalizingMeeting else { return }
        wasAutoStopped = false
        autoStopReason = nil
        calendarEventEndedWhileRecording = false
        
        // End Live Activity
        #if os(iOS)
        endLiveActivity()
        #endif
        
        // Finalize endTime (stopRecording already sets it; this covers edge cases)
        currentMeeting?.endTime = currentMeeting?.endTime ?? Date()
        
        // Save current meeting if there's content
        saveCurrentMeetingIfNeeded()

        // Completion owns configured exports. Navigation never sends a second copy.

        // Clear session and return to home
        clearCurrentSession()
        
        // Reset insights mode to standard for fresh start
        insightsMode = .standard
        rememberedSpecialistMode = nil
        selectedCalendarEvent = nil
    }

    /// Called after final processing settles, including provider failures and private mode.
    /// The saved result stays in place so review, selection and Resume are uninterrupted.
    var automaticCompletionOwner: String {
        appMode == .byok ? "byok" : "managed:" + (clientAuthManager.status.accountID ?? "unenrolled")
    }

    func reconcileAutomaticCompletions() {
        guard let modelContext else { return }
        let query = FetchDescriptor<Meeting>(predicate: #Predicate { $0.automaticCompletionID != nil })
        guard let meetings = try? modelContext.fetch(query) else { return }
        for meeting in meetings where !finalizingInsightMeetingIDs.contains(meeting.id) {
            completeSavedMeetingExports(meeting)
        }
    }

    #if os(macOS)
    var automaticMarkdownRenderer: (Meeting) -> String = { $0.fullMeetingAsMarkdown() }
    #endif

    func completeSavedMeetingExports(_ meeting: Meeting) {
        guard meeting.automaticCompletionSuspended != true,
              let end = meeting.endTime, let completionID = meeting.automaticCompletionID,
              meeting.automaticCompletionOwner == automaticCompletionOwner,
              !isMeetingDeleted(meeting.id), meeting.modelContext != nil,
              !(currentMeeting?.id == meeting.id && (isRecording || isResumingRecording || isStartingMeeting)) else { return }
        let attioID = FolderMatcher.automaticID(title: "attio", owner: completionID.uuidString)
        let twentyID = FolderMatcher.automaticID(title: "twenty", owner: completionID.uuidString)
        #if os(macOS)
        if autoExportMarkdown, meeting.automaticCompletionMarkdownRequested == true {
            let markdownFingerprint = MeetingSyncDocument.markdownFingerprint(of: meeting)
            if meeting.automaticCompletionMarkdownExportedAt != end || meeting.automaticCompletionMarkdownFingerprint != markdownFingerprint,
               exportMeetingAsMarkdownFile(markdown: automaticMarkdownRenderer(meeting), meeting: meeting) {
                let previous = (meeting.automaticCompletionMarkdownExportedAt, meeting.automaticCompletionMarkdownFingerprint)
                _ = commit(.webhookCompletion, mutate: {
                    meeting.automaticCompletionMarkdownExportedAt = end
                    meeting.automaticCompletionMarkdownFingerprint = markdownFingerprint
                }, revert: {
                    meeting.automaticCompletionMarkdownExportedAt = previous.0
                    meeting.automaticCompletionMarkdownFingerprint = previous.1
                })
            }
        }
        #endif
        if meeting.automaticCompletionExportedAt != nil {
            // Recovery after acknowledgement but before release. Missing rows were delivered.
            _ = deliveryOutbox.releaseCRM(id: attioID); _ = deliveryOutbox.releaseCRM(id: twentyID)
            return
        }
        var saved = true
        if !Self.externalAttendeeDomains(of: meeting).isEmpty {
            if accountConnectionsEnabled, appMode == .managed {
                for (provider, enabled) in [(AccountIntegrationProvider.attio, autoAttioSync), (.twenty, autoTwentySync)]
                where enabled && integrationDestination(provider) == nil && accountConnectionStates[provider]?.list == nil {
                    integrationCompletionWaiting = true
                    return // The managed owner marker keeps this pending work bound to its account.
                }
            }
            if autoAttioSync { saved = deliveryOutbox.stageCRM(.attio, meetingID: meeting.id, id: attioID, integration: accountConnectionsEnabled ? integrationDestination(.attio) : nil) && saved }
            if autoTwentySync { saved = deliveryOutbox.stageCRM(.twenty, meetingID: meeting.id, id: twentyID, integration: accountConnectionsEnabled ? integrationDestination(.twenty) : nil) && saved }
        }
        guard saved else { return }
        let previous = meeting.automaticCompletionExportedAt
        guard commit(.webhookCompletion, mutate: { meeting.automaticCompletionExportedAt = end },
                     revert: { meeting.automaticCompletionExportedAt = previous }) else {
            persistenceRetryAction = { [weak self, weak meeting] in
                guard let self, let meeting else { return }
                self.completeSavedMeetingExports(meeting)
            }
            return
        }
        _ = deliveryOutbox.releaseCRM(id: attioID); _ = deliveryOutbox.releaseCRM(id: twentyID)
    }

    /// Save the current meeting (stopping first if needed) and request the UI open it from history.
    func saveAndOpenCurrentMeeting() {
        pendingOpenSavedMeetingID = currentMeeting?.id
        if isRecording {
            shouldOpenMeetingAfterFinalization = true
            stopRecording()
            return
        }
        if isFinalizingMeeting {
            shouldOpenMeetingAfterFinalization = true
            return
        }
        goHome()
    }

    /// User-triggered repair for a degraded recording. Restarts capture in place and
    /// reconnects transcription without ending or creating a meeting.
    func retryRecordingHealth() {
        guard isRecording, let audioCaptureService else { return }
        recordingErrorMessage = nil
        applyAudioRecoveryState(.recovering, activity: .restartingAudio)

        Task { @MainActor in
            audioCaptureService.stopCapture()
            do {
                #if os(macOS)
                let repairMultichannel = captureMicrophone && captureSystemAudio
                let repairMonoSource: TranscriptSource = captureMicrophone ? .microphone : .system
                #else
                let repairMultichannel = false
                let repairMonoSource: TranscriptSource = .microphone
                #endif
                audioCaptureService.onTimedAudioBuffer = makeAudioBufferHandler(multichannel: repairMultichannel, monoSource: repairMonoSource)
                try await audioCaptureService.startCapture(
                    microphone: captureMicrophone,
                    systemAudio: captureSystemAudio
                )

                replaceSocketAfterManualRepair()
            } catch {
                guard isRecording else { return }
                recordingErrorMessage = "Audio could not restart. Check microphone permissions and your selected audio devices, then try again."
                applyAudioRecoveryState(.degraded)
                DebugLogger.shared.log(.app, "Manual recording repair FAILED: \(error.localizedDescription)")
            }
        }
    }

    #if os(macOS)
    func handleCaptureHardwareFailure() {
        let wasRecording = isRecording
        cancelAutoStartCountdown()
        clearSmartMeetingPrompt()
        startPromptApp = nil
        recordingDiagnosticAttempt?.failed = true
        enqueueDiagnosticEvent("microphone_capture_failed", category: .audio, level: .error,
                               details: ["error_domain": "capture_hardware_timeout"])
        if wasRecording { stopRecording() }
        else { isStartingMeeting = false; isResumingRecording = false }
        recordingErrorMessage = (wasRecording ? "Recording stopped. " : "") + AudioHardwareExecutor.Failure.unresponsive.localizedDescription
    }
    #endif

    func dismissRecordingError() {
        recordingErrorMessage = nil
    }
    
    /// Discard current meeting without saving — deletes from SwiftData and clears session
    /// Manual repair restarted capture. A socket that is not connected, or that a reconnect had
    /// already told to finish (it has stopped sending and nobody else will replace it once that
    /// reconnect is cancelled), is replaced now.
    func replaceSocketAfterManualRepair() {
        deepgramReconnectTask?.cancel()
        deepgramReconnectTask = nil
        // The cancelled reconnect must not mistake a replacement scheduled here for itself.
        deepgramReconnectGeneration += 1
        pendingTranscriptionLanguage = nil; languageChangeStatus = nil
        transcriptionHandoffActive = false
        self.deepgramService?.cancelAudioHandoff()
        lastDeepgramReconnectScheduledAt = 0
        exhaustedReconnectConnection = nil
        if deepgramService?.connectionState != .connected || deepgramService?.isDraining == true {
            deepgramService?.disconnect()
            scheduleDeepgramReconnect(reason: "manual retry")
        } else {
            updateAudioRecoveryState()
        }
    }

    func discardCurrentMeeting() {
        managedGrantEpoch = UUID()
        managedGrantTask?.cancel()
        if isRecording { stopRecording() }
        // An explicitly discarded attempt is not a retry of the next meeting.
        managedRecordingID = nil
        managedStartMayHaveV2Root = false
        isStartingMeeting = false
        isResumingRecording = false
        if let eventId = selectedCalendarEvent?.id {
            dismissedAutoStartEventIDs.insert(eventId)
        }

        #if os(iOS)
        endLiveActivity()
        #endif

        if let meeting = currentMeeting, let modelContext {
            // No revert: the delete stays pending in the context (never rolled back, see
            // AppState+Persistence.swift) and the retry or the next successful save commits it.
            commit(.discard, in: modelContext, mutate: { [self] in
                noteMeetingDeleted(meeting)
                modelContext.delete(meeting)
            })
        }
        
        clearCurrentSession()
        insightsMode = .standard
        rememberedSpecialistMode = nil
    }

    /// Record that a saved meeting is about to be deleted from history. Insight, docs, and save
    /// work already in flight holds a strong reference to the model and writes into it after its
    /// awaits resolve, which would resurrect the row the user just deleted. Call this *before*
    /// `modelContext.delete(_:)`.
    func noteMeetingDeleted(_ meeting: Meeting) {
        noteMeetingDeleted(meeting, createTombstone: true)
    }

    /// `createTombstone` false when the cloud already deleted the meeting (the sync engine
    /// removing a local copy); true for every user delete, so the cloud copy follows.
    func noteMeetingDeleted(_ meeting: Meeting, createTombstone: Bool) {
        deletedMeetingIDs.insert(meeting.id)
        deliveryOutbox.removeAll(forMeeting: meeting.id)
        finalizingInsightMeetingIDs.remove(meeting.id)
        pendingMeetingSaves.removeValue(forKey: meeting.id)
        pendingMeetingSaveOrder.removeAll { $0 == meeting.id }
        // While cloud is on, every delete leaves a tombstone, even for a meeting whose first
        // upload is still in flight (a delete of an id the cloud never saw is a cheap no-op).
        if createTombstone, meeting.cloudRevision > 0 || cloudSyncEnabled, let modelContext {
            modelContext.insert(MeetingTombstone(id: meeting.id, cloudRevision: meeting.cloudRevision, cloudAccountID: meeting.cloudAccountID ?? cloudAccountID))
        }
    }

    /// Set by `persistenceIssue` writers in the persistence extension; stored here because
    /// extensions cannot declare stored properties.
    func setPersistenceIssue(_ issue: PersistenceIssue?) {
        persistenceIssue = issue
        if issue != nil, let context = AIRequestDiagnostics.current, let mode = context.currentMode {
            reportAIRequestFailure(CancellationError(), mode: mode, stage: context.stage, category: "persistence")
        }
    }

    /// Whether a meeting was discarded or deleted during this app run. Async work that resumes
    /// after a suspension point must check this before touching the model again.
    func isMeetingDeleted(_ id: UUID) -> Bool {
        deletedMeetingIDs.contains(id)
    }
    
    /// Permission for Deepgram and OpenAI, checked at the moment an external AI-content request
    /// is about to leave (narrowed R2, 2026-10-27). A request already dispatched may finish;
    /// the next one needs the answer again, so callers re-check after their preparatory awaits.
    var aiContentPermitted: Bool { hasAcceptedTerms }

    /// Generate only the currently selected insight view for a saved meeting. History's Update
    /// action: with permission unanswered, declined or withdrawn it sends nothing and shows the
    /// permission sheet instead.
    func generateInsightsForMeeting(_ meeting: Meeting) async {
        await withAIObservation(stage: "saved") {
            await observedGenerateInsightsForMeeting(meeting)
        }
    }

    func observedGenerateInsightsForMeeting(_ meeting: Meeting) async {
        guard !finalizingInsightMeetingIDs.contains(meeting.id) else { return }
        if insightsMode == .training || privateModeEnabled {
            return
        }
        guard aiContentPermitted else {
            DebugLogger.shared.log(.app, "History insights refused: Deepgram and OpenAI not allowed")
            showThirdPartyAIConsent = true
            return
        }
        if insightsMode == .docs {
            await refreshDocsTopics(for: meeting)
            return
        }

        let canGenerate: Bool
        if appMode == .managed {
            canGenerate = minitiAPIService != nil
        } else {
            canGenerate = insightsService != nil && !openaiApiKey.isEmpty
        }
        guard canGenerate else { return }

        // Snapshot everything read across the awaits below: the user can delete this meeting from
        // history mid-generation, after which touching the model is unsafe and writing to it
        // resurrects the row.
        let transcript = meeting.fullTranscript
        let language = meeting.language
        let requestedMode = insightsMode
        guard isInsightModeEnabled(requestedMode) else { return }
        let summaryForContext = meeting.summaryText
        guard !transcript.isEmpty else { return }
        
        let selectedTemplate = meeting.insightTemplate ?? selectedInsightTemplate
        var request = beginSavedAIRequest(meeting, scope: "insights", template: requestedMode == .template ? selectedTemplate : nil)
        historyInsightActivity = request.id
        isGeneratingInsights = true
        defer {
            finishSavedAIRequest(request)
            if historyInsightActivity == request.id {
                historyInsightActivity = nil
                isGeneratingInsights = false
            }
        }
        var applied = false
        var revertInsights: (() -> Void)?
        let model = OpenAIModel.forInsights(requestedMode)
        
        if requestedMode == .standard {
            guard aiContentPermitted else { return }
            do {
                if appMode == .managed, let minitiAPIService {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await minitiAPIService.generateInsights(
                        deviceId: deviceId, transcript: transcript,
                        existingSummary: nil, existingTitle: nil,
                        mode: InsightsMode.standard.rawValue, model: model.rawValue,
                        language: language
                    )
                    guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                    revertInsights = savedInsightRevert(meeting)
                    let insights = response.toLiveInsights()
                    meeting.summaryText = insights.summary
                    meeting.actionItems = insights.actionItems
                    meeting.topics = insights.topics
                    meeting.discussionFlow = insights.discussionFlow
                } else {
                    let insights = try await insightsService!.generateInsights(
                        transcript: transcript,
                        model: model, apiKey: openaiApiKey, language: language
                    )
                    guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                    revertInsights = savedInsightRevert(meeting)
                    meeting.summaryText = insights.summary
                    meeting.actionItems = insights.actionItems
                    meeting.keyDecisions = insights.decisions
                    meeting.topics = insights.topics
                }
                applied = true
                markInsightsUpdated(.standard, meeting: meeting)
            } catch {
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                DebugLogger.shared.log(.app, "History insights FAILED (standard): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "standard", stage: "saved")
            }
        }
        
        if requestedMode == .meddpicc {
            guard aiContentPermitted else { return }
            do {
                let meddpiccInsights: InsightsService.LiveInsights
                if appMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId, transcript: transcript,
                        existingSummary: summaryForContext, existingTitle: nil,
                        mode: InsightsMode.meddpicc.rawValue, model: model.rawValue,
                        language: language,
                        requiresPermission: true,
                        mayContinue: { self.savedAIRequestIsCurrent(request, meeting: meeting) }
                    )
                    meddpiccInsights = response.toLiveInsights()
                } else {
                    meddpiccInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcript, existingSummary: summaryForContext,
                        existingTitle: nil, mode: .meddpicc,
                        model: model, apiKey: openaiApiKey, language: language
                    )
                }
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                revertInsights = savedInsightRevert(meeting)
                meeting.meddpiccMetrics = meddpiccInsights.metrics
                meeting.meddpiccEconomicBuyer = meddpiccInsights.economicBuyer
                meeting.meddpiccDecisionCriteria = meddpiccInsights.decisionCriteria
                meeting.meddpiccDecisionProcess = meddpiccInsights.decisionProcess
                meeting.meddpiccPaperProcess = meddpiccInsights.paperProcess
                meeting.meddpiccIdentifiedPain = meddpiccInsights.identifiedPain
                meeting.meddpiccChampion = meddpiccInsights.champion
                meeting.meddpiccCompetition = meddpiccInsights.competition
                applied = true
                markInsightsUpdated(.meddpicc, meeting: meeting)
            } catch {
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                DebugLogger.shared.log(.app, "History insights FAILED (meddpicc): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "meddpicc", stage: "saved")
            }
        }
        
        if requestedMode == .questions {
            guard aiContentPermitted else { return }
            do {
                let questionsInsights: InsightsService.LiveInsights
                if appMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId, transcript: transcript,
                        existingSummary: nil, existingTitle: nil,
                        mode: InsightsMode.questions.rawValue, model: model.rawValue,
                        language: language,
                        requiresPermission: true,
                        mayContinue: { self.savedAIRequestIsCurrent(request, meeting: meeting) }
                    )
                    questionsInsights = response.toLiveInsights()
                } else {
                    questionsInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcript, existingSummary: nil,
                        existingTitle: nil, mode: .questions,
                        model: model, apiKey: openaiApiKey, language: language
                    )
                }
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                revertInsights = savedInsightRevert(meeting)
                meeting.suggestedQuestions = questionsInsights.questions
                applied = true
                markInsightsUpdated(.questions, meeting: meeting)
            } catch {
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                DebugLogger.shared.log(.app, "History insights FAILED (questions): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "questions", stage: "saved")
            }
        }

        if requestedMode == .template {
            guard aiContentPermitted else { return }
            let template = selectedTemplate
            let baseline = meeting.insightTemplateID == template.id ? meeting.templateSections : [:]
            do {
                let templateInsights: InsightsService.LiveInsights
                if appMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId, transcript: transcript,
                        existingSummary: nil, existingTitle: nil,
                        mode: InsightsMode.template.rawValue, model: model.rawValue,
                        language: language,
                        template: template,
                        previousTemplateSections: baseline.isEmpty ? nil : baseline,
                        requiresPermission: true,
                        mayContinue: { self.savedAIRequestIsCurrent(request, meeting: meeting) }
                    )
                    templateInsights = response.toLiveInsights(template: template)
                } else {
                    templateInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcript, existingSummary: nil,
                        existingTitle: nil, mode: .template,
                        model: model, apiKey: openaiApiKey, language: language,
                        template: template,
                        previousTemplateSections: baseline.isEmpty ? nil : baseline
                    )
                }
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                revertInsights = savedInsightRevert(meeting)
                meeting.applyInsightTemplate(template)
                meeting.templateSections = templateInsights.templateSections
                applied = true
                markInsightsUpdated(.template, meeting: meeting)
                request.input = savedAIInput(meeting, template: request.template)
            } catch {
                guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
                DebugLogger.shared.log(.app, "History insights FAILED (template): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "template", stage: "saved")
            }
        }

        guard savedAIRequestIsCurrent(request, meeting: meeting) else { return }
        guard applied, commit(.insightsRegeneration, revert: revertInsights) else { return }

        publishSavedInsightsToCurrentMeeting(meeting)
        noteSavedProcessingSuccess(meeting, mode: requestedMode.rawValue)

        // Re-export markdown with updated insights
        #if os(macOS)
        if autoExportMarkdown {
            let markdown = meeting.fullMeetingAsMarkdown()
            exportMeetingAsMarkdownFile(markdown: markdown, meeting: meeting)
        }
        #endif

        // Fire webhook with updated meeting data
        if !webhookURL.isEmpty {
            let payload = WebhookService.payloadFromMeeting(meeting, processing: meeting.webhookCompletion?.processing)
            enqueueWebhook(payload)
        }
    }

    /// Rebuild the cached corrector from UserDefaults. Call after Settings or
    /// live-transcript saves change the correction store.
    func reloadTranscriptCorrector() {
        transcriptCorrector = TranscriptCorrector(
            corrections: PersonalDictionaryPreferences.currentCorrections()
        )
    }

    /// What happened when a correction was saved from a transcript surface. Views
    /// show this instead of closing silently: a rejected pair, a full dictionary,
    /// or a save that matched no earlier text all looked identical to "nothing
    /// happened" in the field (Sasha, 2026-09-11).
    enum DictionaryCorrectionOutcome: Equatable {
        /// Pair stored. `rewroteEarlierMentions` is true when at least one existing
        /// segment changed; false when the fix applies to new text only.
        case saved(rewroteEarlierMentions: Bool)
        /// Empty side, or the replacement is exactly the heard text.
        case invalid
        /// The dictionary already holds the maximum number of corrections.
        case full
        /// Applied in memory, but the store did not accept the save (roadmap P0.3).
        case saveFailed

        var isSaved: Bool {
            if case .saved = self { return true }
            return false
        }

        /// One-line message for the editor. Nil when there is nothing to say.
        func message(heard: String, fixEarlierMentions: Bool) -> String? {
            switch self {
            case .invalid:
                return "that is the same word. type the spelling you want, capitals included"
            case .full:
                return "your dictionary already has \(PersonalDictionaryPreferences.maxCorrections) corrections. remove one in Settings → Transcription"
            case .saveFailed:
                return "correction didn't save. try again"
            case .saved(let rewrote):
                guard fixEarlierMentions, !rewrote else { return nil }
                return "saved for new mentions. no earlier “\(heard)” matched in this transcript"
            }
        }
    }

    /// Save a correction pair and optionally rewrite earlier mentions in the
    /// current live meeting. Never combined with a finals append in the same turn.
    /// After the meeting has stopped, a rewrite is also persisted straight away so
    /// the saved meeting, the minutes file, and any webhook resend carry it even if
    /// the app quits before Home.
    @discardableResult
    func saveDictionaryCorrection(
        heard: String,
        correct: String,
        fixEarlierMentions: Bool = true
    ) -> DictionaryCorrectionOutcome {
        let result = PersonalDictionaryPreferences.upsertCorrection(heard: heard, correct: correct)
        switch result {
        case .invalid:
            DebugLogger.shared.log(.app, "Dictionary correction not saved (invalid)")
            return .invalid
        case .full:
            DebugLogger.shared.log(.app, "Dictionary correction not saved (full)")
            return .full
        case .saved:
            break
        }
        reloadTranscriptCorrector()
        var rewrote = false
        if fixEarlierMentions {
            rewrote = applyRetroactiveCorrectionsToLiveTranscript()
            if rewrote, !isRecording, currentMeeting != nil {
                saveCurrentMeetingIfNeeded()
            }
        }
        DebugLogger.shared.log(
            .app,
            "Dictionary correction saved: '\(heard)' -> '\(correct)' (earlier mentions rewritten: \(rewrote), recording: \(isRecording))"
        )
        return .saved(rewroteEarlierMentions: rewrote)
    }

    /// One pass over liveSegments changing only matching text. Skips the assignment
    /// when nothing matched. Must not run inside handleSpeakerSegments.
    @discardableResult
    func applyRetroactiveCorrectionsToLiveTranscript() -> Bool {
        guard let corrector = transcriptCorrector else { return false }
        var changed = false
        let updated: [LiveSegment] = liveSegments.map { segment in
            let corrected = corrector.apply(to: segment.text)
            guard corrected != segment.text else { return segment }
            changed = true
            var copy = segment
            copy.text = corrected
            return copy
        }
        guard changed else { return false }
        liveSegments = updated
        return true
    }

    /// Apply corrections to a saved meeting's transcript without clearing insights.
    @discardableResult
    func applyDictionaryCorrection(
        heard: String,
        correct: String,
        to meeting: Meeting,
        fixEarlierMentions: Bool = true
    ) -> DictionaryCorrectionOutcome {
        let result = PersonalDictionaryPreferences.upsertCorrection(heard: heard, correct: correct)
        switch result {
        case .invalid:
            DebugLogger.shared.log(.app, "Dictionary correction not saved (invalid)")
            return .invalid
        case .full:
            DebugLogger.shared.log(.app, "Dictionary correction not saved (full)")
            return .full
        case .saved:
            break
        }
        reloadTranscriptCorrector()

        guard fixEarlierMentions, let corrector = transcriptCorrector else {
            return .saved(rewroteEarlierMentions: false)
        }
        var changed = false
        for segment in meeting.segments {
            let corrected = corrector.apply(to: segment.text)
            guard corrected != segment.text else { continue }
            segment.text = corrected
            changed = true
        }
        guard changed else { return .saved(rewroteEarlierMentions: false) }
        meeting.markTranscriptCorrected()
        guard commit(.correction) else { return .saveFailed }
        #if os(macOS)
        if autoExportMarkdown {
            let markdown = meeting.fullMeetingAsMarkdown()
            exportMeetingAsMarkdownFile(markdown: markdown, meeting: meeting)
        }
        #endif
        if !webhookURL.isEmpty {
            let payload = WebhookService.payloadFromMeeting(meeting)
            enqueueWebhook(payload)
        }
        return .saved(rewroteEarlierMentions: true)
    }

    @discardableResult
    func applyTranscriptTrim(_ operation: TranscriptTrimOperation, to meeting: Meeting) -> Bool {
        guard !operation.isEmpty else { return false }
        guard let modelContext else {
            DebugLogger.shared.log(.app, "Transcript trim skipped: no model context")
            return false
        }

        var didChange = false
        let deleteIDs = operation.segmentIDsToDelete
        if !deleteIDs.isEmpty {
            for segment in meeting.segments where deleteIDs.contains(segment.id) {
                modelContext.delete(segment)
            }
            let oldCount = meeting.segments.count
            meeting.segments.removeAll { deleteIDs.contains($0.id) }
            didChange = didChange || oldCount != meeting.segments.count
        }

        let selectionsBySegment = Dictionary(
            grouping: operation.textSelections.filter { selection in
                !selection.isEmpty && !deleteIDs.contains(selection.segmentID)
            },
            by: \.segmentID
        )

        for (segmentID, selections) in selectionsBySegment {
            guard let segment = meeting.segments.first(where: { $0.id == segmentID }) else { continue }
            let trimmed = Self.transcriptTextAfterDeletingSelections(selections, from: segment.text)
            guard trimmed != segment.text else { continue }
            if trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                modelContext.delete(segment)
                meeting.segments.removeAll { $0.id == segmentID }
            } else {
                segment.text = trimmed
                segment.isFinal = true
            }
            didChange = true
        }

        guard didChange else { return false }
        meeting.markTranscriptEdited()

        guard commit(.transcriptTrim, in: modelContext) else { return false }

        #if os(macOS)
        if autoExportMarkdown {
            exportMeetingAsMarkdownFile(markdown: meeting.fullMeetingAsMarkdown(), meeting: meeting)
        }
        #endif

        if !webhookURL.isEmpty {
            enqueueWebhook(WebhookService.payloadFromMeeting(meeting))
        }

        DebugLogger.shared.log(.app, "Transcript trim applied: meeting=\(meeting.id), revision=\(meeting.transcriptRevision)")
        return true
    }

    @discardableResult
    func restoreTranscriptSnapshots(_ snapshots: [TranscriptSegmentSnapshot], to meeting: Meeting) -> Bool {
        guard !snapshots.isEmpty else { return false }
        guard let modelContext else {
            DebugLogger.shared.log(.app, "Transcript restore skipped: no model context")
            return false
        }

        for segment in meeting.segments {
            modelContext.delete(segment)
        }
        meeting.segments = snapshots
            .sorted { $0.timestamp < $1.timestamp }
            .map {
                TranscriptSegment(
                    id: $0.id,
                    text: $0.text,
                    speaker: $0.speaker,
                    timestamp: $0.timestamp,
                    isFinal: $0.isFinal,
                    confidence: $0.confidence,
                    sourceRaw: $0.sourceRaw,
                    languageCodeRaw: $0.languageCodeRaw,
                    languageEvidenceRaw: $0.languageEvidenceRaw
                )
            }
        meeting.markTranscriptEdited()

        guard commit(.transcriptRestore, in: modelContext) else { return false }

        #if os(macOS)
        if autoExportMarkdown {
            exportMeetingAsMarkdownFile(markdown: meeting.fullMeetingAsMarkdown(), meeting: meeting)
        }
        #endif

        if !webhookURL.isEmpty {
            enqueueWebhook(WebhookService.payloadFromMeeting(meeting))
        }

        DebugLogger.shared.log(.app, "Transcript trim undone: meeting=\(meeting.id), revision=\(meeting.transcriptRevision)")
        return true
    }

    nonisolated static func transcriptTextAfterDeletingSelections(
        _ selections: [TranscriptTextSelection],
        from originalText: String
    ) -> String {
        guard !selections.isEmpty, !originalText.isEmpty else { return originalText }
        var text = originalText
        let orderedSelections = selections
            .filter { !$0.isEmpty }
            .sorted { lhs, rhs in
                lhs.lowerUTF16Offset > rhs.lowerUTF16Offset
            }

        for selection in orderedSelections {
            let lower = max(0, min(selection.lowerUTF16Offset, text.utf16.count))
            let upper = max(lower, min(selection.upperUTF16Offset, text.utf16.count))
            guard lower < upper else { continue }
            let utf16Lower = text.utf16.index(text.utf16.startIndex, offsetBy: lower)
            let utf16Upper = text.utf16.index(text.utf16.startIndex, offsetBy: upper)
            guard let lowerIndex = String.Index(utf16Lower, within: text),
                  let upperIndex = String.Index(utf16Upper, within: text) else {
                continue
            }
            text.removeSubrange(lowerIndex..<upperIndex)
        }

        return normalizeTranscriptTrimWhitespace(text)
    }

    nonisolated private static func normalizeTranscriptTrimWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Restore an interrupted meeting (endTime == nil) from SwiftData on launch.
    /// Sets currentMeeting and rebuilds in-memory state so the UI shows the stopped-session view.
    func resumeInterruptedMeeting() {
        guard !ScreenshotMode.isActive else { return }
        guard let modelContext else { return }
        guard currentMeeting == nil, !isRecording else { return }
        
        guard let meetings = fetchMeetings(.interruptedMeetingCheck, in: modelContext) else { return }
        let now = Date()
        let interruptedMeetings = meetings
            .filter { $0.endTime == nil && !$0.segments.isEmpty }

        let staleInterruptedMeetings = interruptedMeetings
            .filter { Self.isInterruptedMeetingTooOldToAutoResume($0, now: now) }
        finalizeStaleInterruptedMeetings(staleInterruptedMeetings, now: now)

        guard let interrupted = interruptedMeetings
            .filter({ !Self.isInterruptedMeetingTooOldToAutoResume($0, now: now) })
            .max(by: { $0.startTime < $1.startTime })
        else { return }
        
        DebugLogger.shared.log(.app, "Resuming interrupted meeting: \(interrupted.title), segments=\(interrupted.segments.count)")
        
        currentMeeting = interrupted
        meetingLanguage = interrupted.language
        transcriptionModeRaw = interrupted.transcriptionModeRaw ?? "fixed"
        
        // Reconstruct liveSegments from persisted TranscriptSegments
        liveSegments = interrupted.segments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.timestamp < $1.timestamp }
            .map { seg in
                LiveSegment(
                    id: seg.id,
                    text: seg.text,
                    speaker: seg.speaker,
                    timestamp: seg.timestamp,
                    isFinal: seg.isFinal,
                    source: seg.source,
                    languageCodeRaw: seg.languageCodeRaw,
                    languageEvidenceRaw: seg.languageEvidenceRaw
                )
            }
        
        // Restore insights
        liveSummary = interrupted.summaryText ?? ""
        liveActionItems = interrupted.actionItems
        liveTopics = interrupted.topics
        liveDiscussionFlow = interrupted.discussionFlow
        liveNotes = interrupted.notes
        
        // Restore MEDDPICC
        liveMetrics = interrupted.meddpiccMetrics
        liveEconomicBuyer = interrupted.meddpiccEconomicBuyer
        liveDecisionCriteria = interrupted.meddpiccDecisionCriteria
        liveDecisionProcess = interrupted.meddpiccDecisionProcess
        livePaperProcess = interrupted.meddpiccPaperProcess
        liveIdentifiedPain = interrupted.meddpiccIdentifiedPain
        liveChampion = interrupted.meddpiccChampion
        liveCompetition = interrupted.meddpiccCompetition
        liveQuestions = interrupted.suggestedQuestions
        liveTemplateID = interrupted.insightTemplateID ?? (templateInsightsEnabled ? selectedInsightTemplate.id : nil)
        liveTemplateSections = interrupted.templateSections
        liveDocTopics = interrupted.docTopics
        liveSpeakerNames = interrupted.speakerNames
        liveSpeakerOverrides = interrupted.speakerOverrides
        liveSelfSpeakerIDs = interrupted.selfSpeakerIDs

        if salesInsightsEnabled, interrupted.hasMEDDPICC {
            insightsMode = .meddpicc
        } else if templateInsightsEnabled, interrupted.hasTemplateInsights {
            insightsMode = .template
        }
        
        // Restore duration from last segment timestamp (actual recorded duration, not wall clock)
        if let lastSegment = liveSegments.last {
            recordingDuration = lastSegment.timestamp
            accumulatedRecordedDuration = recordingDuration
        }
        
        // Restore detected speakers. Legacy segments without a source fall back to
        // the reserved mic ID range for the mic-speaker set.
        detectedSpeakers = Set(liveSegments.map(\.speaker))
        liveMicSpeakerIDs = Set(liveSegments.filter(\.isLocalMic).map(\.speaker))
        restoreEnvironmentInference(from: interrupted)
        
        // Restore title tracking (handles both old timestamp-prefixed and new clean titles)
        if let (_, suffix) = Self.parseMeetingTitle(interrupted.title) {
            currentTitleSuffix = suffix
        } else {
            currentTitleSuffix = interrupted.title
        }
        
        // Track segment counts so insight generation doesn't re-trigger unnecessarily
        let finalCount = liveSegments.count
        lastInsightSegmentCount = finalCount
        lastMEDDPICCSegmentCount = finalCount
        lastMEDDPICCRequestAt = Date()
        lastTitleUpdateCount = finalCount
        restoreManagedIncrementalTracking(finalCount: finalCount)
        
        hasUnsavedSession = true
        
        #if os(iOS)
        restorePausedLiveActivity()
        #endif
        
        // Report orphaned managed session usage to backend
        if appMode == .managed, let sessionId = interrupted.managedSessionId, !sessionId.isEmpty, !ManagedSessionReport.isV2SessionID(sessionId) {
            let deviceId = DeviceIdentifier.getOrCreateDeviceId()
            let durationMinutes = recordingDuration / 60.0
            Task {
                let report = PendingSessionEndReport(
                    deviceId: deviceId,
                    sessionId: sessionId,
                    durationMinutes: durationMinutes,
                    meetingId: interrupted.id
                )
                await reportManagedSessionEnd(report, trigger: "orphaned resume")
            }
        }
        
        interrupted.endTime = Self.estimatedLastActivity(interrupted, now: now)
        interrupted.automaticCompletionSuspended = true
        // Recover the draft locally. Resume/Discard has not completed a recording.
        // Existing completion markers are reconciled separately; do not create one here.
        if commit(.staleMeetingFinalize) { automaticallyFileMeeting(interrupted) }
        DebugLogger.shared.log(.app, "Interrupted session restored: segments=\(liveSegments.count), duration=\(formattedDuration)")
    }

    static let interruptedMeetingAutoResumeMaxAge: TimeInterval = 12 * 60 * 60

    /// Best estimate of the last moment the meeting was actively recording — the latest segment
    /// timestamp offset from `startTime`, clamped into the range `[startTime, now]`. Used as the
    /// reference for both the staleness check and the auto-finalised `endTime`, so a long-running
    /// but recently-active draft isn't misclassified as stale just because `startTime` is old.
    static func estimatedLastActivity(_ meeting: Meeting, now: Date = Date()) -> Date {
        let latestSegmentOffset = meeting.segments.map(\.timestamp).max() ?? 0
        let candidate = meeting.startTime.addingTimeInterval(max(0, latestSegmentOffset))
        return min(max(candidate, meeting.startTime), now)
    }

    static func isInterruptedMeetingTooOldToAutoResume(_ meeting: Meeting, now: Date = Date()) -> Bool {
        let lastActivity = estimatedLastActivity(meeting, now: now)
        return now.timeIntervalSince(lastActivity) > interruptedMeetingAutoResumeMaxAge
    }

    private func finalizeStaleInterruptedMeetings(_ meetings: [Meeting], now: Date) {
        guard !meetings.isEmpty else { return }

        var pendingReports: [PendingSessionEndReport] = []
        for meeting in meetings {
            let endTime = Self.estimatedLastActivity(meeting, now: now)
            meeting.endTime = endTime
            meeting.automaticCompletionSuspended = true

            if appMode == .managed, let sessionId = meeting.managedSessionId, !sessionId.isEmpty, !ManagedSessionReport.isV2SessionID(sessionId) {
                pendingReports.append(
                    PendingSessionEndReport(
                        deviceId: DeviceIdentifier.getOrCreateDeviceId(),
                        sessionId: sessionId,
                        durationMinutes: max(0, endTime.timeIntervalSince(meeting.startTime)) / 60.0,
                        meetingId: meeting.id
                    )
                )
            }
        }

        guard commit(.staleMeetingFinalize) else {
            // Nothing is reported to the backend for a finalization that did not persist;
            // the next launch finds the same drafts and tries again.
            DebugLogger.shared.log(.app, "Stale interrupted meetings NOT finalized: count=\(meetings.count)", level: .warning)
            return
        }
        for meeting in meetings { automaticallyFileMeeting(meeting) }
        DebugLogger.shared.log(.app, "Finalized stale interrupted meetings: count=\(meetings.count)")

        for report in pendingReports {
            Task {
                await reportManagedSessionEnd(report, trigger: "stale interrupted resume")
            }
        }
    }
    
    func switchInsightsMode(to mode: InsightsMode) {
        if mode.isSpecialist {
            setInsightModeEnabled(mode, enabled: true)
        }
        insightsMode = mode

        if mode == .training {
            scheduleTrainingMetricsRecompute()
        }
        if mode == .template {
            requestTemplateFillIfNeeded()
        }
        // Populate the docs-topic list on first visit to the tab so it's ready
        // without waiting for the next cadence tick. Auto-lookup (Pro/BYOK) then
        // follows from the merge inside refreshDocsTopics.
        if mode == .docs, validatedDocsMCPURL != nil, liveDocTopics.isEmpty, currentDocsTranscript() != nil {
            Task { @MainActor in await refreshDocsTopics() }
        }
    }
    
    /// Choose the template for the live meeting (and as the default for new meetings), enable
    /// the Templates view, and show it. Changing the template mid-meeting discards the previous
    /// template's sections and fills the new one from the transcript so far.
    func selectInsightTemplate(_ id: String) {
        guard let template = insightTemplate(id: id) else { return }
        insightTemplateID = template.id
        let changed = liveTemplateID != template.id
        if changed {
            liveTemplateID = template.id
            liveTemplateSections = [:]
            lastTemplateSegmentCount = 0
            lastTemplateRequestAt = nil
            templateSuccessCount = 0
            templateCadenceAnchor = nil
            templateLastFiredSegmentCount = 0
        }
        if changed, !isRecording, !isFinalizingMeeting, let meeting = currentMeeting {
            meeting.applyInsightTemplate(template)
            meeting.templateSections = [:]
            commit(.templateChange)
        }
        switchInsightsMode(to: .template)
    }

    /// Choose the template for a saved meeting and fill it straight away. Picking a template is
    /// an explicit request for its notes, so this does not wait for a second tap on "update".
    func selectInsightTemplate(_ id: String, for meeting: Meeting) async {
        guard let template = insightTemplate(id: id) else { return }
        insightTemplateID = template.id
        setInsightModeEnabled(.template, enabled: true)
        insightsMode = .template
        if meeting.insightTemplateID != template.id {
            meeting.applyInsightTemplate(template)
            meeting.templateSections = [:]
            commit(.templateChange)
        }
        if currentMeeting?.id == meeting.id {
            liveTemplateID = template.id
            liveTemplateSections = meeting.templateSections
        }
        guard !meeting.hasTemplateInsights, !meeting.segments.isEmpty else { return }
        await generateInsightsForMeeting(meeting)
    }

    /// Fill the live template as soon as it is chosen, rather than waiting for the next
    /// cadence tick, when there is enough transcript to fill from.
    private func requestTemplateFillIfNeeded() {
        guard isRecording, templateInsightsEnabled, !isGeneratingTemplateInsights, !privateModeEnabled else { return }
        guard !hasLiveTemplateContent else { return }
        let finalSegments = liveSegments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.timestamp < $1.timestamp }
        guard finalSegments.count >= firstTemplateInsightThreshold else { return }
        let transcript = transcriptText(from: finalSegments)
        guard !transcript.isEmpty, let meetingID = currentMeeting?.id else { return }
        if liveTemplateID == nil { liveTemplateID = selectedInsightTemplate.id }
        Task { @MainActor in
            await updateTemplateInBackground(
                transcript: transcript,
                finalSegments: finalSegments,
                segmentCount: finalSegments.count,
                meetingID: meetingID
            )
        }
    }

    /// Recompute training metrics from current live segments
    func recomputeTrainingMetrics() {
        trainingMetricsTask?.cancel()
        let segments = liveSegments.map {
            TrainingMetrics.Segment(
                text: $0.text,
                speaker: $0.speaker,
                isFinal: $0.isFinal,
                timestamp: $0.timestamp,
                languageCodeRaw: $0.languageCodeRaw,
                languageEvidenceRaw: $0.languageEvidenceRaw
            )
        }
        trainingMetrics = TrainingMetrics.compute(from: segments, duration: recordingDuration, language: meetingLanguage, transcriptionMode: transcriptionModeRaw, names: liveSpeakerNames, selfIDs: liveSpeakerLabelSelfIDs)
    }

    private func scheduleTrainingMetricsRecompute() {
        trainingMetricsTask?.cancel()
        let revision = liveTranscriptRevision
        let segments = liveSegments.map {
            TrainingMetrics.Segment(
                text: $0.text,
                speaker: $0.speaker,
                isFinal: $0.isFinal,
                timestamp: $0.timestamp,
                languageCodeRaw: $0.languageCodeRaw,
                languageEvidenceRaw: $0.languageEvidenceRaw
            )
        }
        let duration = recordingDuration
        let language = meetingLanguage
        let mode = transcriptionModeRaw
        let names = liveSpeakerNames
        let selfIDs = liveSpeakerLabelSelfIDs

        trainingMetricsTask = Task { [weak self] in
            let metrics = await Task.detached(priority: .utility) {
                TrainingMetrics.compute(
                    from: segments,
                    duration: duration,
                    language: language,
                    transcriptionMode: mode,
                    names: names,
                    selfIDs: selfIDs
                )
            }.value
            guard !Task.isCancelled, let self,
                  self.liveTranscriptRevision == revision,
                  self.insightsMode == .training else { return }
            self.trainingMetrics = metrics
        }
    }

    /// Bounded finalized-text durability. The existing per-meeting queue coalesces
    /// revisions and retries failures; unchanged ticks do no disk work.
    static let transcriptCheckpointInterval: TimeInterval = 5

    func startTranscriptCheckpoints() {
        periodicSaveTimer?.invalidate()
        let timer = Timer(timeInterval: Self.transcriptCheckpointInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.saveCurrentMeetingIfNeeded(onlyIfChanged: true)
            }
        }
        periodicSaveTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Save current meeting to SwiftData if it has transcript content.
    /// Called periodically during recording, on background transition, and on goHome/stopRecording.
    /// Does NOT set endTime — callers (stopRecording, goHome) set it explicitly so that
    /// meetings with endTime == nil can be identified as interrupted and resumed on next launch.
    func saveCurrentMeetingIfNeeded(onlyIfChanged: Bool = false) {
        let fingerprint = periodicSaveFingerprint()
        if onlyIfChanged, lastPeriodicSaveRequestedFingerprint == fingerprint {
            return
        }
        guard let payload = makeMeetingSavePayload(
            stateFingerprint: fingerprint,
            periodicFingerprint: onlyIfChanged ? fingerprint : nil
        ) else { return }
        if onlyIfChanged {
            lastPeriodicSaveRequestedFingerprint = fingerprint
        }
        _ = enqueueMeetingSave(payload)
    }

    /// Snapshots the current finalized transcript and waits until that exact revision (or a newer
    /// coalesced revision for the same meeting) reaches SwiftData. Lifecycle callers use this as a
    /// durability fence; it never blocks the main actor while the off-main diff is running.
    func saveCurrentMeetingAndWait() async -> Bool {
        let fingerprint = periodicSaveFingerprint()
        guard let payload = makeMeetingSavePayload(
            stateFingerprint: fingerprint,
            periodicFingerprint: nil
        ) else {
            return true
        }
        let fence = enqueueMeetingSave(payload)
        guard let task = activeMeetingSaveTask else {
            return isMeetingSaveFenceDurable(fence)
        }
        await task.value
        return isMeetingSaveFenceDurable(fence)
    }

    private func periodicSaveFingerprint() -> Int {
        var hasher = Hasher()
        hasher.combine(currentMeeting?.id)
        hasher.combine(currentMeeting?.title)
        hasher.combine(currentMeeting?.startTime)
        hasher.combine(currentMeeting?.endTime)
        hasher.combine(currentMeeting?.language)
        hasher.combine(currentMeeting?.calendarEventId)
        hasher.combine(currentMeeting?.attendeesJSON)
        hasher.combine(currentMeeting?.managedSessionId)
        hasher.combine(liveTranscriptRevision)
        hasher.combine(liveSummary)
        hasher.combine(liveActionItems)
        hasher.combine(liveTopics)
        hasher.combine(liveDiscussionFlow)
        hasher.combine(liveNotes)
        hasher.combine(liveMetrics)
        hasher.combine(liveEconomicBuyer)
        hasher.combine(liveDecisionCriteria)
        hasher.combine(liveDecisionProcess)
        hasher.combine(livePaperProcess)
        hasher.combine(liveIdentifiedPain)
        hasher.combine(liveChampion)
        hasher.combine(liveCompetition)
        for question in liveQuestions {
            hasher.combine(question.question)
            hasher.combine(question.type)
            hasher.combine(question.context)
            hasher.combine(question.priority)
        }
        hasher.combine(liveTemplateID)
        hasher.combine(liveTemplateSections)
        if let topicsData = try? JSONEncoder().encode(liveDocTopics) {
            hasher.combine(topicsData)
        }
        for pair in liveSpeakerNames.sorted(by: { $0.key < $1.key }) {
            hasher.combine(pair.key)
            hasher.combine(pair.value)
        }
        for value in liveSpeakerOverrides.sorted() { hasher.combine(value) }
        for value in liveSelfSpeakerIDs.sorted() { hasher.combine(value) }
        return hasher.finalize()
    }

    private func makeMeetingSavePayload(
        stateFingerprint: Int,
        periodicFingerprint: Int?
    ) -> MeetingSavePayload? {
        guard let meeting = currentMeeting else { return nil }

        let finalSegments = cachedSaveSegments

        guard !finalSegments.isEmpty else { return nil }

        return MeetingSavePayload(
            meeting: meeting,
            meetingID: meeting.id,
            stateFingerprint: stateFingerprint,
            periodicFingerprint: periodicFingerprint,
            finalSegments: finalSegments,
            summary: liveSummary,
            actionItems: liveActionItems,
            topics: liveTopics,
            discussionFlow: liveDiscussionFlow,
            notes: liveNotes,
            meddpiccMetrics: liveMetrics,
            meddpiccEconomicBuyer: liveEconomicBuyer,
            meddpiccDecisionCriteria: liveDecisionCriteria,
            meddpiccDecisionProcess: liveDecisionProcess,
            meddpiccPaperProcess: livePaperProcess,
            meddpiccIdentifiedPain: liveIdentifiedPain,
            meddpiccChampion: liveChampion,
            meddpiccCompetition: liveCompetition,
            suggestedQuestions: liveQuestions,
            docTopics: liveDocTopics,
            insightTemplateID: liveTemplateID,
            templateSections: liveTemplateSections,
            speakerNames: liveSpeakerNames,
            speakerOverrides: liveSpeakerOverrides,
            selfSpeakerIDs: liveSelfSpeakerIDs
        )
    }

    @discardableResult
    private func enqueueMeetingSave(_ payload: MeetingSavePayload) -> MeetingSaveFence {
        nextMeetingSaveRevision &+= 1
        let revision = nextMeetingSaveRevision
        latestMeetingSaveRevision[payload.meetingID] = revision
        let fence = MeetingSaveFence(meetingID: payload.meetingID, revision: revision)

        if activeMeetingSaveTask != nil {
            if pendingMeetingSaves[payload.meetingID] == nil {
                pendingMeetingSaveOrder.append(payload.meetingID)
            }
            pendingMeetingSaves[payload.meetingID] = PendingMeetingSave(
                payload: payload,
                revision: revision
            )
            return fence
        }

        activeMeetingSaveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var nextSave: PendingMeetingSave? = PendingMeetingSave(
                payload: payload,
                revision: revision
            )
            while let save = nextSave {
                let succeeded = await self.persistMeetingSavePayload(save.payload)
                if succeeded {
                    let priorRevision = self.successfulMeetingSaveRevision[save.payload.meetingID] ?? 0
                    self.successfulMeetingSaveRevision[save.payload.meetingID] = max(
                        priorRevision,
                        save.revision
                    )
                    if !self.isMeetingDeleted(save.payload.meetingID),
                       self.currentMeeting?.id == save.payload.meetingID,
                       self.latestMeetingSaveRevision[save.payload.meetingID] == save.revision,
                       self.periodicSaveFingerprint() == save.payload.stateFingerprint {
                        self.hasUnsavedSession = false
                    }
                }

                nextSave = self.dequeuePendingMeetingSave()
            }
            self.activeMeetingSaveTask = nil
        }
        return fence
    }

    private func dequeuePendingMeetingSave() -> PendingMeetingSave? {
        while !pendingMeetingSaveOrder.isEmpty {
            let meetingID = pendingMeetingSaveOrder.removeFirst()
            if let save = pendingMeetingSaves.removeValue(forKey: meetingID) {
                return save
            }
        }
        return nil
    }

    private func isMeetingSaveFenceDurable(_ fence: MeetingSaveFence) -> Bool {
        isMeetingDeleted(fence.meetingID)
            || (successfulMeetingSaveRevision[fence.meetingID] ?? 0) >= fence.revision
    }

    private func persistMeetingSavePayload(_ payload: MeetingSavePayload) async -> Bool {
        guard let modelContext else {
            DebugLogger.shared.log(.app, "Save skipped: no model context")
            clearPeriodicSaveFingerprintIfCurrent(payload.periodicFingerprint)
            return false
        }

        // The ID was snapshotted when the payload was built. Check it before any model access
        // because this payload may have waited behind another meeting, then check it again after
        // the detached diff below; reading a deleted SwiftData model traps.
        let meetingID = payload.meetingID
        guard !isMeetingDeleted(meetingID) else { return true }
        if checkpointObservedContext !== modelContext {
            checkpointSnapshot = nil
            checkpointObservedContext = modelContext
            checkpointSaveObserver = NotificationCenter.default.publisher(for: ModelContext.didSave, object: modelContext)
                .sink { [weak self] _ in
                    // This is the UI-owned context; save notifications arrive synchronously
                    // on its main actor, including saves made outside this queue.
                    MainActor.assumeIsolated {
                        self?.checkpointSnapshot = nil
                        self?.checkpointSaveGeneration &+= 1
                    }
                }
        }
        let hasUnsavedChanges = modelContext.hasChanges
        let existingSnapshots: [PersistedSegmentSnapshot]
        let usedCheckpointSnapshot: Bool
        if let cached = checkpointSnapshot, !hasUnsavedChanges,
           cached.model == ObjectIdentifier(payload.meeting),
           cached.revision == payload.meeting.transcriptRevision,
           cached.updatedAt == payload.meeting.updatedAt,
           cached.values.count == payload.meeting.segments.count {
            existingSnapshots = cached.values
            usedCheckpointSnapshot = true
        } else {
            usedCheckpointSnapshot = false
            existingSnapshots = payload.meeting.segments.map {
                PersistedSegmentSnapshot(id: $0.id, text: $0.text, speaker: $0.speaker,
                    timestamp: $0.timestamp, sourceRaw: $0.sourceRaw,
                    languageCodeRaw: $0.languageCodeRaw, languageEvidenceRaw: $0.languageEvidenceRaw)
            }
        }
        // Until the commit succeeds, pending context mutations are not a durable baseline.
        checkpointSnapshot = nil
        let finalSegmentSnapshots = payload.finalSegments
        let saveGenerationBeforePlan = checkpointSaveGeneration
        let revisionBeforePlan = payload.meeting.transcriptRevision
        let updatedAtBeforePlan = payload.meeting.updatedAt

        let planSignpostID = OSSignpostID(log: appStatePerformanceLog)
        os_signpost(
            .begin,
            log: appStatePerformanceLog,
            name: "MeetingSavePlan",
            signpostID: planSignpostID,
            "desired=%{public}d existing=%{public}d cache_hit=%{public}d",
            finalSegmentSnapshots.count,
            existingSnapshots.count,
            usedCheckpointSnapshot ? 1 : 0
        )
        await checkpointPlanTestHook?()
        let syncPlan = await Task.detached(priority: .utility) {
            Self.buildSegmentSyncPlan(
                finalSegments: finalSegmentSnapshots,
                existingSegments: existingSnapshots
            )
        }.value
        os_signpost(
            .end,
            log: appStatePerformanceLog,
            name: "MeetingSavePlan",
            signpostID: planSignpostID,
            "upserts=%{public}d deletes=%{public}d",
            syncPlan.upserts.count,
            syncPlan.deleteIDs.count
        )

        // The off-main diff above is a suspension point, so the meeting can be discarded while we
        // are suspended. Re-check before writing: the insert below would otherwise resurrect a
        // meeting the user already deleted.
        guard !Task.isCancelled, !isMeetingDeleted(meetingID) else {
            clearPeriodicSaveFingerprintIfCurrent(payload.periodicFingerprint)
            return isMeetingDeleted(meetingID)
        }

        // An intervening write can make the inherited plan stale. Do not make
        // that race sticky by claiming its desired values are the committed store.
        let canCacheCommit = !hasUnsavedChanges && !modelContext.hasChanges
            && checkpointSaveGeneration == saveGenerationBeforePlan
            && self.modelContext === modelContext
            && payload.meeting.transcriptRevision == revisionBeforePlan
            && payload.meeting.updatedAt == updatedAtBeforePlan
        let applySignpostID = OSSignpostID(log: appStatePerformanceLog)
        os_signpost(
            .begin,
            log: appStatePerformanceLog,
            name: "MeetingSaveApply",
            signpostID: applySignpostID,
            "upserts=%{public}d deletes=%{public}d",
            syncPlan.upserts.count,
            syncPlan.deleteIDs.count
        )
        applySegmentSyncPlan(syncPlan, to: payload.meeting, modelContext: modelContext,
                             existingIDs: Set(existingSnapshots.map(\.id)))

        if !payload.summary.isEmpty {
            payload.meeting.summaryText = payload.summary
            payload.meeting.actionItems = payload.actionItems
            payload.meeting.topics = payload.topics
            payload.meeting.discussionFlow = payload.discussionFlow
        }

        payload.meeting.notes = payload.notes
        payload.meeting.meddpiccMetrics = payload.meddpiccMetrics
        payload.meeting.meddpiccEconomicBuyer = payload.meddpiccEconomicBuyer
        payload.meeting.meddpiccDecisionCriteria = payload.meddpiccDecisionCriteria
        payload.meeting.meddpiccDecisionProcess = payload.meddpiccDecisionProcess
        payload.meeting.meddpiccPaperProcess = payload.meddpiccPaperProcess
        payload.meeting.meddpiccIdentifiedPain = payload.meddpiccIdentifiedPain
        payload.meeting.meddpiccChampion = payload.meddpiccChampion
        payload.meeting.meddpiccCompetition = payload.meddpiccCompetition
        payload.meeting.suggestedQuestions = payload.suggestedQuestions
        payload.meeting.docTopics = payload.docTopics
        if let templateID = payload.insightTemplateID {
            if let template = insightTemplate(id: templateID) {
                payload.meeting.applyInsightTemplate(template)
            } else {
                payload.meeting.insightTemplateID = templateID
            }
        }
        payload.meeting.templateSections = payload.templateSections
        payload.meeting.speakerNames = payload.speakerNames
        payload.meeting.speakerOverrides = payload.speakerOverrides
        payload.meeting.selfSpeakerIDs = payload.selfSpeakerIDs

        if payload.meeting.modelContext == nil {
            modelContext.insert(payload.meeting)
        }
        os_signpost(
            .end,
            log: appStatePerformanceLog,
            name: "MeetingSaveApply",
            signpostID: applySignpostID
        )

        let commitSignpostID = OSSignpostID(log: appStatePerformanceLog)
        os_signpost(
            .begin,
            log: appStatePerformanceLog,
            name: "MeetingStoreCommit",
            signpostID: commitSignpostID
        )
        let didSave: Bool
        do {
            try persistenceSaveHandler(modelContext)
            if canCacheCommit {
                checkpointSnapshot = (ObjectIdentifier(payload.meeting), payload.meeting.transcriptRevision, payload.meeting.updatedAt,
                    finalSegmentSnapshots.map { PersistedSegmentSnapshot(id: $0.id, text: $0.text, speaker: $0.speaker,
                        timestamp: $0.timestamp, sourceRaw: $0.sourceRaw,
                        languageCodeRaw: $0.languageCodeRaw, languageEvidenceRaw: $0.languageEvidenceRaw) })
            }
            didSave = true
            clearPersistenceIssue(for: .liveTranscript)
            // F6: the first finished meeting on this installation makes the Home card eligible.
            if payload.meeting.endTime != nil, !showAccessCard { refreshAccessCard() }
        } catch {
            clearPeriodicSaveFingerprintIfCurrent(payload.periodicFingerprint)
            DebugLogger.shared.log(.app, "Save FAILED: \(error.localizedDescription)")
            // One banner per outage, not one per checkpoint; the queue keeps retrying.
            if persistenceIssue?.operation != .liveTranscript {
                reportPersistenceFailure(.liveTranscript, kind: .save, error: error, retry: nil)
            }
            didSave = false
        }
        os_signpost(
            .end,
            log: appStatePerformanceLog,
            name: "MeetingStoreCommit",
            signpostID: commitSignpostID,
            "success=%{public}d",
            didSave ? 1 : 0
        )
        return didSave
    }

    private func clearPeriodicSaveFingerprintIfCurrent(_ fingerprint: Int?) {
        guard let fingerprint, lastPeriodicSaveRequestedFingerprint == fingerprint else { return }
        lastPeriodicSaveRequestedFingerprint = nil
    }

    nonisolated static func buildSegmentSyncPlan(
        finalSegments: [LiveSegmentSaveSnapshot],
        existingSegments: [PersistedSegmentSnapshot]
    ) -> SegmentSyncPlan {
        let desiredIDs = Set(finalSegments.map(\.id))
        let deleteIDs = existingSegments
            .map(\.id)
            .filter { !desiredIDs.contains($0) }

        let existingByID = existingSegments.reduce(into: [UUID: PersistedSegmentSnapshot]()) { partial, segment in
            partial[segment.id] = segment
        }
        let upserts = finalSegments.filter { segment in
            guard let existing = existingByID[segment.id] else { return true }
            return existing.text != segment.text ||
                existing.speaker != segment.speaker ||
                existing.sourceRaw != segment.sourceRaw ||
                existing.languageCodeRaw != segment.languageCodeRaw ||
                existing.languageEvidenceRaw != segment.languageEvidenceRaw ||
                abs(existing.timestamp - segment.timestamp) > 0.001
        }

        return SegmentSyncPlan(deleteIDs: deleteIDs, upserts: upserts)
    }

    private func applySegmentSyncPlan(
        _ plan: SegmentSyncPlan,
        to meeting: Meeting,
        modelContext: ModelContext,
        existingIDs: Set<UUID>
    ) {
        if !plan.deleteIDs.isEmpty {
            let deleteSet = Set(plan.deleteIDs)
            for segment in meeting.segments where deleteSet.contains(segment.id) {
                modelContext.delete(segment)
            }
            meeting.segments.removeAll { deleteSet.contains($0.id) }
        }

        // Reading even each old segment's ID faults its stored attributes after a
        // commit. Ordinary append checkpoints need no old models; edits/deletions
        // retain the full lookup and the same authoritative diff semantics.
        let appendsOnly = plan.deleteIDs.isEmpty && plan.upserts.allSatisfy { !existingIDs.contains($0.id) }
        var existingByID: [UUID: TranscriptSegment] = appendsOnly ? [:] : meeting.segments.reduce(into: [:]) { partial, segment in
            partial[segment.id] = segment
        }
        var insertedSegments: [TranscriptSegment] = []
        insertedSegments.reserveCapacity(plan.upserts.count)
        for upsert in plan.upserts {
            if let existing = existingByID[upsert.id] {
                existing.text = upsert.text
                existing.speaker = upsert.speaker
                existing.timestamp = upsert.timestamp
                existing.isFinal = true
                existing.sourceRaw = upsert.sourceRaw
                existing.languageCodeRaw = upsert.languageCodeRaw
                existing.languageEvidenceRaw = upsert.languageEvidenceRaw
            } else {
                let newSegment = TranscriptSegment(
                    id: upsert.id,
                    text: upsert.text,
                    speaker: upsert.speaker,
                    timestamp: upsert.timestamp,
                    isFinal: true,
                    sourceRaw: upsert.sourceRaw,
                    languageCodeRaw: upsert.languageCodeRaw,
                    languageEvidenceRaw: upsert.languageEvidenceRaw
                )
                insertedSegments.append(newSegment)
                existingByID[upsert.id] = newSegment
            }
        }
        // Publish one relationship mutation after a long meeting save. Appending each
        // segment individually can invalidate the historical transcript hundreds of
        // times while the detail view is already visible.
        if !insertedSegments.isEmpty {
            meeting.segments.append(contentsOf: insertedSegments)
        }
    }
    
    // MARK: - Audio Monitoring (home screen pre-flight check)
    
    func startAudioMonitoring() {
        guard !ScreenshotMode.isActive else { return }
        guard let audioCaptureService else { return }
        guard !isRecording else { return }
        
        isMonitoring = true
        
        // Monitor only - don't send data to Deepgram
        audioCaptureService.onAudioBuffer = nil
        audioCaptureService.onTimedAudioBuffer = nil
        
        Task {
            do {
                try await audioCaptureService.startCapture(
                    microphone: captureMicrophone,
                    systemAudio: captureSystemAudio
                )
            } catch {
                DebugLogger.shared.log(.app, "Audio monitoring FAILED: \(error.localizedDescription)")
                // Nothing is capturing, so the test button must offer to try again rather
                // than show "Stop microphone test" over a meter that will never move.
                guard isMonitoring, !isRecording else { return }
                isMonitoring = false
                audioLevels.reset()
            }
        }
    }
    
    func stopAudioMonitoring() {
        guard isMonitoring else { return }
        audioCaptureService?.stopCapture()
        isMonitoring = false
        audioLevels.reset()
        lastAudioActivityAt = 0
        lastSpeechDetectedAt = 0
    }
    
    /// Restart monitoring after toggling an audio source
    func restartAudioMonitoring() {
        guard isMonitoring else { return }
        stopAudioMonitoring()
        startAudioMonitoring()
    }
    
    func startRecording() {
        guard checkCaptureAvailable() else { return }
        guard !accountTransitionInFlight, currentMeeting != nil, !isRecording else { return }
        guard !managedStartInFlight || hasFreshManagedDeepgramCredential || willTranscribeOnDevice else { return }
        guard let audioCaptureService, let deepgramService else { return }

        guard !isFinalizingMeeting else {
            DebugLogger.shared.log(.app, "startRecording blocked: meeting finalization in progress")
            return
        }

        guard !isCurrentMeetingGeneratingFinalInsights else {
            DebugLogger.shared.log(.app, "startRecording blocked: final insights are still being applied to this meeting")
            return
        }

        guard hasAcceptedTerms else {
            DebugLogger.shared.log(.app, "startRecording blocked: terms not accepted")
            return
        }
        
        beginRecordingDiagnostics()
        DebugLogger.shared.log(.app, "startRecording (mode=\(appMode.rawValue), mic=\(captureMicrophone), sys=\(captureSystemAudio), onDevice=\(willTranscribeOnDevice))")
        recordingErrorMessage = nil
        finalizationStatusText = ""
        isStartingMeeting = false
        isResumingRecording = false
        currentMeeting?.endTime = nil

        // The engine is chosen once per session. A local session never switches to the cloud
        // mid-meeting, and a start the user asked to keep local is refused rather than uploaded.
        if onDeviceTranscriptionBlocksStart {
            DebugLogger.shared.log(.app, "startRecording refused: on-device transcription model not ready and cloud fallback off")
            recordingErrorMessage = onDeviceTranscriptionRefusalMessage
            finishRecordingDiagnostics(failed: true)
            return
        }
        resolveDefaultTranscriptionMode()
        if automaticTranscription, !canUseAutomaticTranscription {
            recordingErrorMessage = "Automatic transcription is not available with the current service or on-device engine. Choose a language to continue."
            finishRecordingDiagnostics(failed: true)
            return
        }
        if localLanguageResumeRequired, !willTranscribeOnDevice {
            recordingErrorMessage = Self.onDeviceTranscriptionNotReadyMessage
            finishRecordingDiagnostics(failed: true)
            return
        }
        sessionTranscribesOnDevice = willTranscribeOnDevice
        if sessionTranscribesOnDevice { closeUnusedManagedSession() }
        recordingDiagnosticAttempt?.route = sessionTranscribesOnDevice ? "local" : appMode.rawValue
        
        // In managed mode, if the JWT is missing/expired (e.g. resuming after stop),
        // request a fresh /api/session before connecting to Deepgram. A local session needs
        // no Deepgram credential and must not open a metered session.
        if appMode == .managed && !hasFreshManagedDeepgramCredential && !sessionTranscribesOnDevice {
            isResumingRecording = true
            Task { await startManagedRecording() }
            return
        }
        
        // Stop monitoring if active (clean transition)
        if isMonitoring {
            stopAudioMonitoring()
        }
        
        isRecording = true
        pendingAudioRecoveryTransitionTask?.cancel()
        pendingAudioRecoveryTransitionTask = nil
        trainingMetricsTask?.cancel()
        trainingMetricsTask = nil
        lastPeriodicSaveRequestedFingerprint = nil
        audioRecoveryState = .healthy
        desiredAudioRecoveryState = .healthy
        systemAudioInactiveSince = 0
        deepgramReconnectTask?.cancel()
        deepgramReconnectTask = nil
        deepgramReconnectGeneration += 1
        pendingTranscriptionLanguage = nil; languageChangeStatus = nil
        transcriptionHandoffActive = false
        self.deepgramService?.cancelAudioHandoff()
        lastDeepgramReconnectScheduledAt = 0
        exhaustedReconnectConnection = nil
        lastTranscriptReceivedAt = CFAbsoluteTimeGetCurrent()
        lastTranscriptStarvationRecoveryAt = 0
        consecutiveTranscriptRecoveries = 0
        transcriptGapEvidence.begin(at: lastTranscriptReceivedAt, speech: deepgramService.speechStartedEventCount,
            empty: deepgramService.emptyResultCount, audio: deepgramService.socketAudioSecondsSent)
        lastTranscriptHealthDebugLogAt = 0
        lastAudioActivityAt = 0
        lastSpeechDetectedAt = 0
        #if os(macOS)
        // Association forms here: from the start prompt's app, or from exactly one
        // recognized call being active right now. Mid-recording calls never associate,
        // except the call a join-style start is waiting for (calendar event with a
        // conference link, or a join link the user opened): that one is adopted within
        // the engine's bounded window instead of being offered as a "new meeting".
        callLifecycleEngine.noteRecordingStarted(
            activeCalls: latestCallSnapshot?.activeCalls ?? [],
            startedFrom: pendingCallAssociationApp,
            expectsCall: selectedCalendarEvent?.joinURL != nil
        )
        pendingCallAssociationApp = nil
        suppressAutoCallEndUntil = nil
        #endif
        startTranscriptHealthMonitoring()
        
        configureDeepgramServiceCredential()
        
        #if os(macOS)
        let useMultichannel = captureMicrophone && captureSystemAudio
        // Mono capture attributes every response to the active source explicitly;
        // multichannel attributes by channel (0 mic, 1 system).
        let monoSource: TranscriptSource = captureMicrophone ? .microphone : .system
        if useMultichannel {
            resetEchoReconciliation(flushPending: true)
            audioCaptureService.resetSourceTracking()
        }
        #else
        let useMultichannel = false
        let monoSource: TranscriptSource = .microphone
        #endif

        // Initial and resumed sockets use the duration already accumulated before this active
        // recording interval. Deepgram's word clock begins at zero for the new connection.
        // Resumed sockets within one meeting keep the speaker identity allocation so app
        // speaker IDs never collide across sockets; a fresh meeting resets it.
        deepgramTimelineOffset = accumulatedRecordedDuration
        let isResumedSession = accumulatedRecordedDuration > 0
        if isResumedSession {
            // After an app relaunch the allocator is empty but restored segments
            // still hold their speaker IDs — seed so new allocations can't collide.
            deepgramService.seedRestoredSpeakerIdentities(Set(liveSegments.map(\.speaker)))
        }
        let onDeviceTimeline = beginOnDeviceDiarizationSession(multichannel: useMultichannel, monoSource: monoSource, transcribesOnDevice: sessionTranscribesOnDevice)

        // The Deepgram socket opens synchronously here, exactly as before; only a local session
        // needs to await its model handles, and that happens just ahead of capture start.
        if !sessionTranscribesOnDevice {
            deepgramService.connect(
                language: transcriptionLanguageSelection,
                personalDictionaryTerms: PersonalDictionaryPreferences.currentTerms(),
                sessionKeyterms: deepgramSessionKeyterms(),
                multichannel: useMultichannel,
                monoSource: monoSource,
                preserveSpeakerIdentities: isResumedSession,
                onDeviceSpeakerTimeline: onDeviceTimeline
            )
        }

        // Capture timestamps use the same pause-excluded origin as the recording timer.
        audioMeetingClockOrigin = ProcessInfo.processInfo.systemUptime - accumulatedRecordedDuration
        deepgramService.resetAudioLoss()
        // Configure audio capture
        audioCaptureService.onTimedAudioBuffer = makeAudioBufferHandler(multichannel: useMultichannel, monoSource: monoSource)
        #if os(macOS)
        audioCaptureService.onHardwareFailure = { [weak self] in
            self?.handleCaptureHardwareFailure()
        }
        #endif
        
        // Start capturing
        let startingMeetingID = currentMeeting?.id
        Task {
            if sessionTranscribesOnDevice {
                await connectTranscription(
                    multichannel: useMultichannel,
                    monoSource: monoSource,
                    preserveSpeakerIdentities: isResumedSession,
                    onDeviceSpeakerTimeline: onDeviceTimeline
                )
            }
            guard currentMeeting?.id == startingMeetingID, isRecording else { return }
            do {
                try await audioCaptureService.startCapture(
                    microphone: captureMicrophone,
                    systemAudio: captureSystemAudio
                )
                if currentMeeting?.id == startingMeetingID, isRecording, audioCaptureService.isCapturing {
                    recordingDiagnosticAttempt?.started = true
                    managedSessionJournal.captureBegan()
                }
                if currentMeeting?.id == startingMeetingID, isRecording,
                   sessionTranscribesOnDevice, let owner = recordingUsageOwner, !Self.isRunningUnderXCTest {
                    recordingUsageQueue.begin(owner: owner)
                }
            } catch {
                guard currentMeeting?.id == startingMeetingID, isRecording else { return }
                let captureError = error as NSError
                enqueueDiagnosticEvent("microphone_capture_failed", category: .audio, level: .error,
                    details: ["error_domain": captureError.domain, "error_code": String(captureError.code)])
                DebugLogger.shared.log(.app, "Audio capture FAILED in startRecording: \(error.localizedDescription)")
                recordingDiagnosticAttempt?.failed = true
                recordingErrorMessage = "Recording could not start. Check microphone and system-audio permissions, then try again."
                #if os(macOS)
                if error is AudioHardwareExecutor.Failure {
                    recordingErrorMessage = AudioHardwareExecutor.Failure.unresponsive.localizedDescription
                }
                #endif
                stopRecording()
            }
        }
        
        // Exclude paused time by anchoring to the already-recorded active duration.
        recordingStartDate = Date().addingTimeInterval(-accumulatedRecordedDuration)
        let startDate = recordingStartDate!
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.recordingDuration = Date().timeIntervalSince(startDate)
                self.managedSessionJournal.observe()
                self.recordingUsageQueue.observe(owner: self.recordingUsageOwner)
                if Int(self.recordingDuration) % 15 == 0,
                   self.sessionTranscribesOnDevice || !self.recordingUsageQueue.pending.isEmpty {
                    await self.flushRecordingUsage()
                }
            }
        }
        
        startTranscriptCheckpoints()

        // Insights cadence: 30s per mode (steady-state only, after warmup)
        startInsightsCadenceTask()
        
        // Auto-stop if no transcript activity for configured duration
        startAutoStopMonitoring()
        
        // Start Live Activity
        #if os(iOS)
        startLiveActivity()
        #endif
    }
    
    /// Managed mode: request a Deepgram JWT from backend, then start recording.
    func startManagedRecording() async {
        guard checkCaptureAvailable() else { return }
        guard !accountTransitionInFlight, !managedStartInFlight, let meetingID = currentMeeting?.id else { return }
        let startEpoch = managedGrantEpoch
        let stillCurrent = { self.currentMeeting?.id == meetingID && self.managedGrantEpoch == startEpoch && !Task.isCancelled }
        managedStartInFlight = true
        defer {
            managedStartInFlight = false
            if !isRecording || sessionTranscribesOnDevice { closeUnusedManagedSession() }
        }
        if !isRecording { closeUnusedManagedSession() }
        guard hasAcceptedTerms else {
            isStartingMeeting = false
            isResumingRecording = false
            return
        }
        beginRecordingDiagnostics()


        if onDeviceTranscriptionBlocksStart {
            DebugLogger.shared.log(.app, "startManagedRecording refused: on-device transcription model not ready and cloud fallback off")
            recordingErrorMessage = onDeviceTranscriptionRefusalMessage
            isStartingMeeting = false
            isResumingRecording = false
            finishRecordingDiagnostics(failed: true)
            return
        }
        if willTranscribeOnDevice {
            // No Deepgram JWT and no metered session: the audio stays on this device and the
            // backend only sees insight requests. Pending end reports from earlier cloud
            // sessions still flush.
            recordingErrorMessage = nil
            managedSessionStartRecordedDuration = nil
            await flushPendingSessionEndReports(trigger: "session started")
            guard stillCurrent() else { return }
            startRecording()
            return
        }

        let enrolled = await ensureManagedEnrollment(trigger: "start")
        guard stillCurrent() else { return }
        guard enrolled else {
            finishRecordingDiagnostics(failed: true)
            recordingErrorMessage = managedEnrollmentError
                ?? (needsManagedAccessChoice ? "Choose how to sign in from Settings, Account before recording." : "miniti could not set up this device. Try again from Settings, Account.")
            isStartingMeeting = false
            isResumingRecording = false
            return
        }

        // A cold launch may start before its first usage response. Ask once before
        // resolving the default; older/unavailable capabilities keep fixed language.
        if transcriptionModeRaw == nil, usageInfo == nil {
            await refreshUsage()
            guard stillCurrent() else { return }
        }
        guard stillCurrent(), checkCaptureAvailable() else { return }
        resolveDefaultTranscriptionMode()
        if managedRecordingID == nil { managedRecordingID = UUID() }
        let obtained = await refreshManagedDeepgramCredential(trigger: "start")
        guard stillCurrent() else { return }
        guard obtained else {
            isStartingMeeting = false
            isResumingRecording = false
            finishRecordingDiagnostics(failed: true)
            return
        }

        recordingErrorMessage = nil
        
        managedSessionStartRecordedDuration = accumulatedRecordedDuration
        await flushPendingSessionEndReports(trigger: "session started")
        
        // A discarded or replaced meeting must never capture under the late grant.
        guard stillCurrent() else { return }
        startRecording()
    }
    
    func closeUnusedManagedSession() {
        let confirmedSession = managedSessionJournal.active != nil
        _ = managedSessionJournal.finish(meetingID: nil, includeUnobservedTime: false)
        clearManagedDeepgramCredential()
        currentSessionId = nil
        // A lost start response may have created a server root. Retry that same ID.
        if confirmedSession || !managedStartMayHaveV2Root { managedRecordingID = nil }
        if confirmedSession { managedStartMayHaveV2Root = false }
    }

    /// Stores managed session fields from `/api/session`.
    private func applyManagedSession(_ session: MinitiAPIService.SessionResponse) {
        currentSessionId = session.sessionId
        managedDeepgramAccessToken = session.accessToken
        managedDeepgramTokenExpiresAt = session.expiresAt
        managedDeepgramTokenType = session.tokenType.isEmpty ? "Bearer" : session.tokenType
        currentMeeting?.managedSessionId = session.sessionId
    }
    
    private func clearManagedDeepgramCredential() {
        managedDeepgramAccessToken = nil
        managedDeepgramTokenExpiresAt = nil
        managedDeepgramTokenType = "Bearer"
    }
    
    /// Configures Deepgram from the current mode's credential (no network).
    private func configureDeepgramServiceCredential() {
        guard let deepgramService else { return }
        if appMode == .managed, let token = managedDeepgramAccessToken, !token.isEmpty {
            // Managed grant tokens must use Bearer — Deepgram rejects JWT + Token.
            deepgramService.configure(credential: token, authorizationScheme: .bearer)
        } else {
            deepgramService.configure(credential: deepgramApiKey, authorizationScheme: .token)
        }
    }
    
    /// Ensures managed JWT is fresh (refreshing via `/api/session` if needed), then configures Deepgram.
    /// - Returns: `false` when managed mode cannot obtain a usable credential.
    @discardableResult
    private func configureDeepgramCredentialForConnect(language: String? = nil, languageChange: Bool = false) async -> Bool {
        if appMode == .managed {
            let ok = languageChange
                ? await refreshManagedDeepgramCredential(trigger: "language change", language: language)
                : await refreshManagedDeepgramCredentialIfNeeded(trigger: "reconnect")
            guard ok else { return false }
        }
        configureDeepgramServiceCredential()
        return true
    }
    
    /// Refreshes `/api/session` only when the managed JWT is missing or near expiry.
    @discardableResult
    private func refreshManagedDeepgramCredentialIfNeeded(trigger: String) async -> Bool {
        if hasFreshManagedDeepgramCredential { return true }
        return await refreshManagedDeepgramCredential(trigger: trigger)
    }
    
    /// Always requests a new managed session JWT from the backend.
    @discardableResult
    func refreshManagedDeepgramCredential(trigger: String, language: String? = nil) async -> Bool {
        let requestEpoch = managedGrantEpoch
        if trigger == "start", managedRecordingID == nil { managedRecordingID = UUID() }
        if let managedGrantTask {
            let succeeded = await managedGrantTask.value
            guard requestEpoch == managedGrantEpoch else { return false }
            if language == nil || !succeeded { return succeeded }
            // A switch needs its own metadata renewal after an already pending refresh.
        }
        let epoch = managedGrantEpoch
        let taskID = UUID()
        let task = Task { await performManagedDeepgramCredentialRefresh(trigger: trigger, epoch: epoch, language: language ?? transcriptionLanguageSelection) }
        managedGrantTask = task
        managedGrantTaskID = taskID
        let result = await task.value
        if managedGrantTaskID == taskID {
            managedGrantTask = nil
            managedGrantTaskID = nil
        }
        return result
    }

    private func performManagedDeepgramCredentialRefresh(trigger: String, epoch: UUID, language: String) async -> Bool {
        // Screenshot scenes are seeded and offline; never surface a session error there.
        guard !ScreenshotMode.isActive else { return true }
        guard appMode == .managed else { return true }
        guard let minitiAPIService else {
            managedSessionError = "Service not available"
            recordingErrorMessage = "Miniti could not reach the transcription service. Check your connection and try again."
            isStartingMeeting = false
            isResumingRecording = false
            return false
        }
        
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        
        let requestGeneration = clientAuthManager.credentialGeneration
        let hadAmbiguousStart = managedStartMayHaveV2Root
        do {
            guard let account = clientAuthManager.status.accountID else { return false }
            let generation = clientAuthManager.credentialGeneration
            if managedSessionJournal.active?.accountID != nil,
               managedSessionJournal.active?.accountID != account { closeUnusedManagedSession() }
            let existing = managedSessionJournal.active
            guard trigger == "start" || existing != nil else { return false }
            let requestedRecording = existing?.accountingVersion == 1 ? nil : (existing?.recordingID ?? managedRecordingID)
            if existing == nil { managedStartMayHaveV2Root = true }
            let session = try await minitiAPIService.requestSession(deviceId: deviceId, model: "nova-3", language: language,
                recordingID: requestedRecording,
                renewalSessionID: existing?.accountingVersion == 2 ? existing?.sessionId : nil,
                expectedOwner: (account, generation))
            guard epoch == managedGrantEpoch, !Task.isCancelled,
                  clientAuthManager.status.accountID == account,
                  clientAuthManager.credentialGeneration == generation else { return false }
            let version = session.accountingVersion ?? 1
            guard version == 1 || version == 2,
                  (version == 2) == ManagedSessionReport.isV2SessionID(session.sessionId),
                  version != 2 || session.sessionStartedAt != nil else {
                throw ManagedSessionJournal.DeliveryError.incompatibleSession
            }
            if existing != nil {
                try managedSessionJournal.renew(sessionID: session.sessionId, version: version)
            } else {
                try await managedSessionJournal.begin(.init(deviceId: deviceId, sessionId: session.sessionId,
                    durationMinutes: 0, accountID: account, recordingID: version == 2 ? requestedRecording : nil,
                    accountingVersion: version, durationMS: 0))
                guard epoch == managedGrantEpoch, !Task.isCancelled,
                      clientAuthManager.credentialGeneration == generation else {
                    if managedSessionJournal.active?.sessionId == session.sessionId {
                        _ = managedSessionJournal.finish(meetingID: nil)
                        _ = await managedSessionJournal.persist()
                    }
                    return false
                }
            }
            managedStartMayHaveV2Root = false
            if existing == nil, shareDiagnostics, !privateModeEnabled {
                enqueueDiagnosticEvent("managed_accounting_selected", category: .app, details: ["accounting_version": String(version)])
            }
            applyManagedSession(session)
            DebugLogger.shared.log(
                .app,
                "Managed Deepgram credential refreshed (\(trigger)): sessionId=\(session.sessionId), expiresAt=\(session.expiresAt)"
            )
            return true
        } catch let error as MinitiAPIService.ServiceError {
            guard epoch == managedGrantEpoch, !Task.isCancelled,
                  clientAuthManager.credentialGeneration == requestGeneration else { return false }
            if trigger == "start" {
                managedSessionStartRecordedDuration = nil
                isStartingMeeting = false
                isResumingRecording = false
            }
            // A rejected request did not allocate a root. Preserve ambiguity from an
            // earlier lost response, but do not invent it for quota or auth failures.
            if !hadAmbiguousStart {
                switch error {
                case .limitReached, .deviceDisabled, .rateLimited, .notEnrolled, .authRevoked:
                    managedStartMayHaveV2Root = false
                default: break
                }
            }
            switch error {
            case .limitReached(_, _):
                await refreshUsage()
                managedSessionError = error.localizedDescription
            case .deviceDisabled:
                isDeviceDisabled = true
                managedSessionError = error.localizedDescription
            default:
                managedSessionError = error.localizedDescription
            }
            DebugLogger.shared.log(.app, "Managed session FAILED (\(trigger)): \(error.localizedDescription)")
            recordingErrorMessage = managedSessionError
            return false
        } catch {
            guard epoch == managedGrantEpoch, !Task.isCancelled,
                  clientAuthManager.credentialGeneration == requestGeneration else { return false }
            if trigger == "start" {
                managedSessionStartRecordedDuration = nil
                isStartingMeeting = false
                isResumingRecording = false
            }
            if !hadAmbiguousStart, let urlError = error as? URLError,
               [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost].contains(urlError.code) {
                managedStartMayHaveV2Root = false
            }
            managedSessionError = "Failed to connect: \(error.localizedDescription)"
            recordingErrorMessage = "Miniti could not start transcription. Check your connection and try again."
            DebugLogger.shared.log(.app, "Managed session FAILED (\(trigger)): \(error.localizedDescription)")
            return false
        }
    }
    
    func stopRecording() {
        guard !isFinalizingMeeting else {
            DebugLogger.shared.log(.app, "stopRecording ignored: finalization already in progress")
            return
        }
        // The no-content stop branch never sets isFinalizingMeeting, so without this gate a
        // second stop (for example a late capture-failure cleanup racing a user stop) re-runs
        // the whole body — including a second managed session-end report.
        guard isRecording else {
            DebugLogger.shared.log(.app, "stopRecording ignored: not recording")
            return
        }
        #if os(macOS)
        // A direct user Stop during ending grace commits the end: clear the countdown
        // without resuming sending (capture is torn down just below either way).
        if endingGrace != nil {
            endingGraceTimer?.invalidate()
            endingGraceTimer = nil
            endingGrace = nil
            endingGraceSuspendedAt = nil
            finalizeGraceOnWake = false
            clearEndingGraceNotification()
        }
        callLifecycleEngine.noteRecordingEnded()
        #endif
        recordingUsageQueue.observe(owner: recordingUsageOwner)
        recordingUsageQueue.finish(observeTail: false)
        Task { await flushRecordingUsage() }
        DebugLogger.shared.log(.app, "stopRecording (duration=\(formattedDuration))")
        if let startDate = recordingStartDate {
            recordingDuration = Date().timeIntervalSince(startDate)
            accumulatedRecordedDuration = recordingDuration
        }

        // Snapshot text the user can currently see. On short meetings (or after a socket failure)
        // Deepgram may not have promoted this interim to a final segment before Stop is pressed.
        let stoppedInterimText = interimText
        let stoppedInterimSpeaker = interimSpeaker ?? currentSpeaker
        let stoppedInterimTimestamp = recordingDuration
        let stoppedInterimLanguage = liveInterimLanguage
        
        sampleRecordingDiagnostics()
        isRecording = false
        pendingAudioRecoveryTransitionTask?.cancel()
        pendingAudioRecoveryTransitionTask = nil
        audioRecoveryState = .healthy
        desiredAudioRecoveryState = .healthy
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartDate = nil
        periodicSaveTimer?.invalidate()
        periodicSaveTimer = nil
        insightsCadenceTask?.cancel()
        insightsCadenceTask = nil
        stopTranscriptHealthMonitoring()
        stopAutoStopMonitoring()
        // Stop drains the socket itself below (or closes it). A reconnect that was mid-drain leaves it.
        stopOwnsDrainOfConnection = deepgramService?.diagnosticConnectionGeneration
        deepgramReconnectTask?.cancel()
        deepgramReconnectTask = nil
        deepgramReconnectGeneration += 1
        pendingTranscriptionLanguage = nil; languageChangeStatus = nil
        transcriptionHandoffActive = false
        self.deepgramService?.cancelAudioHandoff()
        lastDeepgramReconnectScheduledAt = 0
        exhaustedReconnectConnection = nil
        lastTranscriptHealthDebugLogAt = 0
        systemAudioInactiveSince = 0
        
        // Update Live Activity to show paused state (keep it alive for resume)
        #if os(iOS)
        updateLiveActivityState(isRecording: false)
        #endif
        
        let stoppedOnDevice = sessionTranscribesOnDevice
        sessionTranscribesOnDevice = false
        if stoppedOnDevice {
            DebugLogger.shared.log(.app, "stopRecording: session transcribed on device, no managed minutes to report")
        }
        Task { await flushClientEvents(trigger: "stop recording") }

        // Report usage to backend in managed mode. A local session opened no managed session;
        // a session id still pending from an earlier cloud meeting must not be re-reported
        // with this meeting's duration.
        managedRecordingID = nil
        managedStartMayHaveV2Root = false
        speakerRestorationDeadlineTask?.cancel()
        speakerRestoration.cancel()
        deepgramService?.onProviderSpeakerEvidence = nil
        managedGrantEpoch = UUID()
        managedGrantTask?.cancel()
        managedGrantTask = nil
        if let report = managedSessionJournal.finish(meetingID: stoppedOnDevice ? nil : currentMeeting?.id) {
            Task { await reportManagedSessionEnd(report, trigger: "stop recording") }
        }
        // Capture is logically stopped immediately; Mac hardware teardown is queued off-main.
        // Freeze the accounting checkpoint before touching any platform cleanup.
        audioCaptureService?.stopCapture()
        clearManagedDeepgramCredential()
        managedSessionStartRecordedDuration = nil

        // Gracefully close Deepgram (wait for final transcripts) then generate insights
        if let meeting = currentMeeting {
            let meetingIDAtStop = meeting.id
            meeting.endTime = Date()
            meeting.automaticCompletionSuspended = false
            #if os(macOS)
            meeting.automaticCompletionMarkdownRequested = autoExportMarkdown
            #endif
            if meeting.automaticCompletionID == nil {
                meeting.automaticCompletionID = UUID()
                meeting.automaticCompletionOwner = automaticCompletionOwner
            }

            var hasContent = !liveSegments.isEmpty ||
                !stoppedInterimText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            #if os(macOS)
            hasContent = hasContent ||
                !pendingMicSegments.isEmpty ||
                !pendingOrderedFinalSegments.isEmpty
            #endif

            if hasContent || meeting.modelContext != nil {
                _ = beginMeetingCompletion(meeting, persist: false)
                saveCurrentMeetingIfNeeded()
            }
            isGeneratingInsights = hasContent
            isFinalizingMeeting = true
            finalizationStatusText = "Finishing transcript…"
            let speakerSessionIDAtStop = recordingSpeakerSessionID
            let stopService = deepgramService
            let stopConnection = stopService?.diagnosticConnectionGeneration
            Task {
                if let speakerSessionIDAtStop { await onDeviceDiarization.flushActiveSession(expectedID: speakerSessionIDAtStop) }
                guard currentMeeting?.id == meetingIDAtStop, !isMeetingDeleted(meetingIDAtStop), !isRecording else {
                    // Discarded (or replaced) before the drain: nothing to keep, but the socket this
                    // Stop took on must still be closed. A newer connection is not touched.
                    if let stopService, stopService.diagnosticConnectionGeneration == stopConnection { stopService.disconnect() }
                    if stopOwnsDrainOfConnection == stopConnection { stopOwnsDrainOfConnection = nil }
                    return
                }
                await deepgramService?.gracefulDisconnect()
                if stopOwnsDrainOfConnection == stopConnection { stopOwnsDrainOfConnection = nil }
                guard currentMeeting?.id == meetingIDAtStop,
                      !isMeetingDeleted(meetingIDAtStop), !isRecording else { return }
                if stopService?.lastFinalizationComplete == false || stopService?.audioLossDetected == true {
                    recordingErrorMessage = "Recording stopped. Final transcription did not finish; some words may be missing."
                    recordingDiagnosticAttempt?.degraded = true
                }
                onDeviceTranscription.noteSessionEnded()
                preserveStoppedInterimTranscript(
                    stoppedInterimText,
                    speaker: stoppedInterimSpeaker,
                    timestamp: stoppedInterimTimestamp,
                    language: stoppedInterimLanguage
                )
                #if os(macOS)
                flushAllPendingMicSegments()
                flushAllPendingOrderedFinalSegments()
                #endif
                finishRecordingDiagnostics(failed: recordingDiagnosticAttempt?.failed == true)
                Task { await flushClientEvents(trigger: "recording drained") }
                if autoInferSpeakerNames, !privateModeEnabled { applyOneToOneCalendarSpeakerName(finalSegments: liveSegments) }
                if let speakerSessionIDAtStop, onDeviceDiarization.activeSessionID == speakerSessionIDAtStop {
                    learnVoicePrintsAtMeetingEnd()
                    onDeviceDiarization.endSession(expectedID: speakerSessionIDAtStop)
                }
                if !liveSegments.isEmpty || meeting.modelContext != nil {
                    _ = beginMeetingCompletion(meeting, persist: false)
                    await finishStoppedMeeting(meeting, meetingIDAtStop: meetingIDAtStop)
                } else {
                    isGeneratingInsights = false
                    completeMeetingFinalization()
                }
            }
        } else {
            finishRecordingDiagnostics(failed: recordingDiagnosticAttempt?.failed == true)
            deepgramService?.disconnect()
            stopOwnsDrainOfConnection = nil
            onDeviceTranscription.noteSessionEnded()
            if let recordingSpeakerSessionID { onDeviceDiarization.endSession(expectedID: recordingSpeakerSessionID) }
            completeMeetingFinalization()
        }
    }

    private func finishStoppedMeeting(_ meeting: Meeting, meetingIDAtStop: UUID) async {
        guard currentMeeting?.id == meetingIDAtStop, !isMeetingDeleted(meetingIDAtStop), !isRecording else { return }
        guard stoppedFinalizationTasks.insert(meetingIDAtStop).inserted else { return }
        defer { stoppedFinalizationTasks.remove(meetingIDAtStop) }
        // Make the transcript durable before slower, failure-prone AI requests.
        guard await saveCurrentMeetingAndWait() else {
            finalizationStatusText = "Transcript could not be saved. Try again."
            persistenceRetryAction = { [weak self, weak meeting] in
                guard let self, let meeting else { return }
                Task { await self.finishStoppedMeeting(meeting, meetingIDAtStop: meetingIDAtStop) }
            }
            return
        }
        guard currentMeeting?.id == meetingIDAtStop, !isMeetingDeleted(meetingIDAtStop) else { return }
        let finalSegments = liveSegments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.timestamp < $1.timestamp }
        let finalTranscript = transcriptText(from: finalSegments)
        let finalLanguage = meetingLanguage
        let finalTitleContext = currentTitleSuffix
        let shouldGenerateSales = salesInsightsEnabled
        let finalTemplate: InsightTemplate? = templateInsightsEnabled ? liveTemplate : nil

        // End-of-meeting naming pass: one request with the full transcript
        // when automatic naming is on and any non-self speaker still lacks a name.
        // The pass is fenced by meeting ID inside updateSpeakerNamesInBackground and
        // runs concurrently with final insights: naming must never delay the
        // summary or the "finishing" state (plan B5 contract).
        if autoInferSpeakerNames, hasUnnamedNonSelfSpeaker(in: finalSegments) {
            let passSegments = finalSegments
            // The enclosing stop task already holds self strongly; a weak inner
            // capture changes nothing and trips Xcode 27's capture diagnostic.
            Task { @MainActor in
                await updateSpeakerNamesInBackground(
                    finalSegments: passSegments,
                    segmentCount: passSegments.count,
                    meetingID: meetingIDAtStop
                )
                saveCurrentMeetingIfNeeded()
            }
        }

        // From here on, insight generation is scoped to the saved Meeting rather than
        // the live session. This lets the user return home and record another meeting
        // without an older response writing into the new meeting's state.
        _ = beginMeetingCompletion(meeting)
        finalizingInsightMeetingIDs.insert(meetingIDAtStop)
        isGeneratingInsights = false
        completeMeetingFinalization()
        await generateFinalInsightsAndSave(
            for: meeting,
            transcript: finalTranscript,
            language: finalLanguage,
            existingTitle: finalTitleContext,
            includeSales: shouldGenerateSales,
            template: finalTemplate
        )
        finalizingInsightMeetingIDs.remove(meetingIDAtStop)
        cloudSync.noteLifecycleChange()
        if currentMeeting?.id == meetingIDAtStop, !isRecording {
            finalizationStatusText = "Saved automatically"
        }
    }

    private func preserveStoppedInterimTranscript(
        _ text: String,
        speaker: Int,
        timestamp: TimeInterval,
        language: SegmentLanguage
    ) {
        var updated = liveSegments
        guard let result = Self.mergeStoppedInterimTranscript(
            text,
            speaker: speaker,
            timestamp: timestamp,
            language: language,
            into: &updated
        ) else { return }

        switch result {
        case .appended, .replacedSuperset:
            liveSegments = updated
            detectedSpeakers.insert(speaker)
            DebugLogger.shared.log(.app, "Preserved visible interim transcript during stop")
        case .skippedExactDuplicate, .skippedContainedDuplicate:
            break
        }
        interimText = ""
        interimSpeaker = nil
    }
    
    /// Clears current session state (moves meeting to history)
    private func clearCurrentSession() {
        checkpointSnapshot = nil
        languageTrouble = LanguageTroubleEvidence()
        languageTroubleSuggested = false
        localLanguageResumeRequired = false
        languageRequestRevision &+= 1
        if let recordingSpeakerSessionID { onDeviceDiarization.discardSession(expectedID: recordingSpeakerSessionID) }
        recordingSpeakerSessionID = nil
        recordingSpeakerTimeline = nil
        sessionSpeakerState = .inactive
        recordingUsageQueue.finish(observeTail: false)
        // A discard/account transition can abandon an in-flight final drain. End its
        // diagnostic attempt before a replacement recording creates another one.
        finishRecordingDiagnostics(failed: recordingDiagnosticAttempt?.failed == true)
        periodicSaveTimer?.invalidate()
        periodicSaveTimer = nil
        insightsCadenceTask?.cancel()
        insightsCadenceTask = nil
        stopTranscriptHealthMonitoring()
        stopAutoStopMonitoring()
        deepgramReconnectTask?.cancel()
        deepgramReconnectTask = nil
        deepgramReconnectGeneration += 1
        pendingTranscriptionLanguage = nil; languageChangeStatus = nil
        transcriptionHandoffActive = false
        self.deepgramService?.cancelAudioHandoff()
        lastDeepgramReconnectScheduledAt = 0
        exhaustedReconnectConnection = nil
        lastTranscriptHealthDebugLogAt = 0
        pendingAudioRecoveryTransitionTask?.cancel()
        pendingAudioRecoveryTransitionTask = nil
        #if os(macOS)
        resetEchoReconciliation()
        #endif
        isGeneratingInsights = false
        isFinalizingMeeting = false
        finalizationStatusText = ""
        shouldOpenMeetingAfterFinalization = false
        clearSmartMeetingPrompt()
        smartMeetingSuppressedUntil = nil
        smartQuietEpisodePrompted = false
        #if os(macOS)
        endingGraceTimer?.invalidate()
        endingGraceTimer = nil
        endingGrace = nil
        endingGraceSuspendedAt = nil
        finalizeGraceOnWake = false
        suppressAutoCallEndUntil = nil
        startPromptApp = nil
        pendingCallAssociationApp = nil
        clearEndingGraceNotification()
        callLifecycleEngine.noteRecordingEnded()
        #endif
        recordingErrorMessage = nil
        currentMeeting = nil
        cloudSync.noteLifecycleChange()
        isStartingMeeting = false
        isResumingRecording = false
        liveSegments = []
        interimText = ""
        currentSpeaker = 0
        interimSpeaker = nil
        detectedSpeakers = []
        liveMicSpeakerIDs = []
        salesDetectionSignalsSeen = []
        salesDetectionNudgeFired = false
        jevSalesScores = []
        jevSalesLastTickSegmentCount = 0
        jevSalesLastRequestAt = nil
        jevSalesHealthy = true
        resetEnvironmentInference()
        recordingDuration = 0
        recordingStartDate = nil
        accumulatedRecordedDuration = 0
        audioRecoveryState = .healthy
        desiredAudioRecoveryState = .healthy
        systemAudioInactiveSince = 0
        hasUnsavedSession = false
        
        // Reset live notes and insights
        liveNotes = ""
        liveSummary = ""
        liveActionItems = []
        liveTopics = []
        liveDiscussionFlow = []
        lastStandardSummaryContext = ""
        lastMeddpiccSummaryContext = ""
        lastInsightSegmentCount = 0
        lastMEDDPICCSegmentCount = 0
        lastMEDDPICCRequestAt = nil
        resetManagedIncrementalTracking()
        
        // Reset training metrics
        trainingMetrics = nil
        
        // Reset MEDDPICC fields
        liveMetrics = nil
        liveEconomicBuyer = nil
        liveDecisionCriteria = nil
        liveDecisionProcess = nil
        livePaperProcess = nil
        liveIdentifiedPain = nil
        liveChampion = nil
        liveCompetition = nil
        
        // Reset questions
        liveQuestions = []
        notifiedQuestionIDs = []
        lastQuestionNotificationAt = nil
        resetZonedOutState()
        resetNudgeState()
        resetInvestigationState()
        lastQuestionsSegmentCount = 0
        lastQuestionsRequestAt = nil
        questionsSuccessCount = 0
        questionsCadenceAnchor = nil
        questionsLastFiredSegmentCount = 0

        // Reset docs topics
        liveDocTopics = []
        docsSuccessCount = 0
        docsRequestSeq = 0
        docsLookupError = nil
        isExtractingDocsTopics = false
        docsLookupInFlight = []
        lastDocsTopicsRequestAt = nil
        docsTopicsLastFiredSegmentCount = 0

        // Reset speaker names
        liveSpeakerNames = [:]
        liveSpeakerNameSuggestions = [:]
        liveSpeakerOverrides = []
        liveSelfSpeakerIDs = []
        lastSpeakerNamesSegmentCount = 0
        lastSpeakerNamesRequestAt = nil
        isGeneratingSpeakerNames = false
        
        // Reset title tracking
        currentTitleSuffix = ""
        lastTitleUpdateCount = 0
        
        // Reset language to default for next meeting
        meetingLanguage = defaultLanguage
        transcriptionModeRaw = nil
        
        // Reset managed session state
        currentSessionId = nil
        clearManagedDeepgramCredential()
        managedSessionStartRecordedDuration = nil
        managedSessionError = nil
        openedJoinLinkEventIDs.removeAll()
    }

    private func completeMeetingFinalization() {
        isFinalizingMeeting = false
        reportHardwareCapabilities()
        cloudSync.noteLifecycleChange()
        finalizationStatusText = "Saved automatically"
        guard !isRecording else {
            // Defensive only: startRecording() rejects this transition while finalizing, but never
            // let completion from an older stop clear a recording if another entry point regresses.
            shouldOpenMeetingAfterFinalization = false
            DebugLogger.shared.log(.app, "Finalization completed while recording; preserving active session")
            return
        }

        let completion = pendingMeetingCompletion
        pendingMeetingCompletion = .none
        switch completion {
        case .none:
            break
        case .returnHome:
            shouldOpenMeetingAfterFinalization = false
            goHome()
            return
        case .startUnscheduled:
            shouldOpenMeetingAfterFinalization = false
            goHome()
            _ = startNewMeeting()
            return
        case .startCalendar(let event, let openJoinLink):
            shouldOpenMeetingAfterFinalization = false
            goHome()
            if openJoinLink {
                joinAndStartMeeting(from: event)
            } else {
                _ = startNewMeeting(calendarEvent: event)
            }
            return
        }
        guard shouldOpenMeetingAfterFinalization else { return }
        shouldOpenMeetingAfterFinalization = false
        goHome()
    }

    func generateFinalInsightsAndSave(
        for meeting: Meeting,
        transcript: String,
        language: String,
        existingTitle: String,
        includeSales: Bool,
        template: InsightTemplate? = nil
    ) async {
        await withAIObservation(stage: "final") {
            await observedGenerateFinalInsightsAndSave(for: meeting, transcript: transcript, language: language, existingTitle: existingTitle, includeSales: includeSales, template: template)
        }
    }

    func observedGenerateFinalInsightsAndSave(
        for meeting: Meeting,
        transcript: String,
        language: String,
        existingTitle: String,
        includeSales: Bool,
        template: InsightTemplate? = nil
    ) async {
        let ownsFinalizingFlag = finalizingInsightMeetingIDs.insert(meeting.id).inserted
        defer {
            if ownsFinalizingFlag {
                finalizingInsightMeetingIDs.remove(meeting.id)
                cloudSync.noteLifecycleChange()
            }
        }
        let completionID = beginMeetingCompletion(meeting)
        var request = beginSavedAIRequest(meeting, scope: "insights", resolvedNames: false)
        let templateRequest = template.map { beginSavedAIRequest(meeting, scope: "final-template", resolvedNames: false, template: $0) }
        defer { if let templateRequest { finishSavedAIRequest(templateRequest) } }
        let meetingIDAtRequest = meeting.id
        let requestAppMode = appMode
        let requestAPIKey = openaiApiKey
        let titleAtRequest = meeting.title
        var outcomes: [String: WebhookService.Processing.Outcome] = [:]
        let requestedModes = ["standard", "questions"] + (includeSales ? ["meddpicc"] : []) + (template == nil ? [] : ["template"])
        if var marker = meeting.webhookCompletion, marker.id == completionID {
            marker.requestedModes = requestedModes
            _ = persistWebhookCompletion(marker, on: meeting)
        }
        defer {
            let valid = savedAIRequestIsCurrent(request, meeting: meeting)
            finishSavedAIRequest(request)
            settleMeetingCompletion(meeting, id: completionID, outcomes: outcomes, interrupted: !valid)
            // Edited speaker names can invalidate AI without invalidating a saved
            // recording's completion. Delivery uses current saved data and its owner.
            if meeting.automaticCompletionOwner == automaticCompletionOwner,
               !isMeetingDeleted(meeting.id), meeting.modelContext != nil {
                // The one place a folder suggestion may be asked for: this meeting has just
                // completed and its summary has settled.
                automaticallyFileMeeting(meeting, suggesting: valid)
                completeSavedMeetingExports(meeting)
            }
        }
        guard !privateModeEnabled, aiContentPermitted else {
            outcomes = Dictionary(uniqueKeysWithValues: requestedModes.map { ($0, .skipped) })
            return
        }

        // Check if we can generate insights (mode-aware)
        let canGenerate: Bool
        if requestAppMode == .managed {
            canGenerate = minitiAPIService != nil
        } else {
            canGenerate = insightsService != nil && !requestAPIKey.isEmpty
        }
        
        guard canGenerate else {
            outcomes = Dictionary(uniqueKeysWithValues: requestedModes.map { ($0, .skipped) })
            return
        }

        guard !transcript.isEmpty else {
            outcomes = Dictionary(uniqueKeysWithValues: requestedModes.map { ($0, .skipped) })
            return
        }

        func isFinalInsightsRequestStillCurrent() -> Bool {
            savedAIRequestIsCurrent(request, meeting: meeting)
        }
        
        outcomes = Dictionary(uniqueKeysWithValues: requestedModes.map { ($0, .failed) })
        DebugLogger.shared.log(.app, "Generating final insights before save")
        
        let model = OpenAIModel.gpt6Luna
        
        // Generate standard insights first
        do {
            DebugLogger.shared.log(.app, "Generating final standard insights")
            let insights: InsightsService.LiveInsights
            
            if requestAppMode == .managed, let minitiAPIService {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let response = try await minitiAPIService.generateInsights(
                    deviceId: deviceId, transcript: transcript,
                    existingSummary: nil, existingTitle: nil,
                    mode: InsightsMode.standard.rawValue, model: model.rawValue,
                    language: language
                )
                insights = response.toLiveInsights()
            } else {
                insights = try await insightsService!.generateLiveInsights(
                    transcript: transcript, existingSummary: nil, existingTitle: nil,
                    mode: .standard, model: model, apiKey: requestAPIKey, language: language
                )
            }
            
            guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else {
                DebugLogger.shared.log(
                    .app,
                    "Dropping stale final standard insights response (meeting changed/resumed/segments advanced)"
                )
                reportAIRequestFailure(CancellationError(), mode: "standard", stage: "final", category: "superseded")
                return
            }

            let revertInsights = savedInsightRevert(meeting)
            meeting.summaryText = insights.summary
            meeting.actionItems = insights.actionItems
            meeting.topics = insights.topics
            meeting.discussionFlow = insights.discussionFlow
            markInsightsUpdated(.standard, meeting: meeting)

            if currentMeeting?.id == meetingIDAtRequest {
                liveSummary = insights.summary
                liveActionItems = insights.actionItems
                liveTopics = insights.topics
                liveDiscussionFlow = insights.discussionFlow
            }
            
            if meeting.title == titleAtRequest,
               let suggestedTitle = insights.suggestedTitle,
               !suggestedTitle.isEmpty,
               Self.shouldAcceptSuggestedTitle(calendarEventId: meeting.calendarEventId) {
                meeting.title = suggestedTitle
                if currentMeeting?.id == meetingIDAtRequest {
                    currentTitleSuffix = suggestedTitle
                }
                DebugLogger.shared.log(.app, "Final title updated: \(meeting.title)")
                #if os(iOS)
                if currentMeeting?.id == meetingIDAtRequest {
                    updateLiveActivityState(isRecording: isRecording)
                }
                #endif
            }
            guard commit(.finalInsights, revert: revertInsights) else { return }
            outcomes["standard"] = .complete
            request.input = savedAIInput(meeting, resolvedNames: false)
        } catch {
            guard isFinalInsightsRequestStillCurrent() else { return }
            DebugLogger.shared.log(.app, "Final insights FAILED (standard): \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: "standard", stage: "final")
        }
        
        // Sales qualification is specialist functionality: don't spend a request on it unless
        // the person has explicitly enabled the Sales view.
        if includeSales {
            do {
                guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else {
                    DebugLogger.shared.log(
                        .app,
                        "Skipping final meddpicc insights request (meeting changed/resumed/segments advanced)"
                    )
                    return
                }

                DebugLogger.shared.log(.app, "Generating final meddpicc insights")
                let meddpiccInsights: InsightsService.LiveInsights

                if requestAppMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId, transcript: transcript,
                        existingSummary: meeting.summaryText, existingTitle: existingTitle,
                        mode: InsightsMode.meddpicc.rawValue, model: OpenAIModel.gpt54Mini.rawValue,
                        language: language,
                        requiresPermission: true,
                        mayContinue: { self.savedAIRequestIsCurrent(request, meeting: meeting) }
                    )
                    meddpiccInsights = response.toLiveInsights()
                } else {
                    meddpiccInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcript, existingSummary: meeting.summaryText,
                        existingTitle: existingTitle, mode: .meddpicc,
                        model: .gpt54Mini, apiKey: requestAPIKey, language: language
                    )
                }

                guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else {
                    DebugLogger.shared.log(
                        .app,
                        "Dropping stale final meddpicc insights response (meeting changed/resumed/segments advanced)"
                    )
                    reportAIRequestFailure(CancellationError(), mode: "meddpicc", stage: "final", category: "superseded")
                    return
                }

                let revertInsights = savedInsightRevert(meeting)
                meeting.meddpiccMetrics = meddpiccInsights.metrics
                meeting.meddpiccEconomicBuyer = meddpiccInsights.economicBuyer
                meeting.meddpiccDecisionCriteria = meddpiccInsights.decisionCriteria
                meeting.meddpiccDecisionProcess = meddpiccInsights.decisionProcess
                meeting.meddpiccPaperProcess = meddpiccInsights.paperProcess
                meeting.meddpiccIdentifiedPain = meddpiccInsights.identifiedPain
                meeting.meddpiccChampion = meddpiccInsights.champion
                meeting.meddpiccCompetition = meddpiccInsights.competition
                markInsightsUpdated(.meddpicc, meeting: meeting)
                if currentMeeting?.id == meetingIDAtRequest {
                    liveMetrics = meddpiccInsights.metrics
                    liveEconomicBuyer = meddpiccInsights.economicBuyer
                    liveDecisionCriteria = meddpiccInsights.decisionCriteria
                    liveDecisionProcess = meddpiccInsights.decisionProcess
                    livePaperProcess = meddpiccInsights.paperProcess
                    liveIdentifiedPain = meddpiccInsights.identifiedPain
                    liveChampion = meddpiccInsights.champion
                    liveCompetition = meddpiccInsights.competition
                }
                guard commit(.finalInsights, revert: revertInsights) else { return }
            outcomes["meddpicc"] = .complete
            request.input = savedAIInput(meeting, resolvedNames: false)
                DebugLogger.shared.log(.app, "Final insights complete (meddpicc)")
            } catch {
                guard isFinalInsightsRequestStillCurrent() else { return }
                DebugLogger.shared.log(.app, "Final insights FAILED (meddpicc): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "meddpicc", stage: "final")
            }
        }
        
        // Template sections are specialist functionality too: only when the person enabled
        // the Templates view for this meeting.
        if let template, let templateRequest {
            if !savedAIRequestIsCurrent(templateRequest, meeting: meeting) {
                outcomes["template"] = .stale
            } else {
            do {
                guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else {
                    DebugLogger.shared.log(.app, "Skipping final template insights request (meeting changed/resumed/segments advanced)")
                    return
                }

                DebugLogger.shared.log(.app, "Generating final template insights: \(template.id)")
                let templateInsights: InsightsService.LiveInsights
                let baseline = meeting.insightTemplateID == template.id ? meeting.templateSections : [:]

                if requestAppMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId, transcript: transcript,
                        existingSummary: nil, existingTitle: existingTitle,
                        mode: InsightsMode.template.rawValue, model: OpenAIModel.gpt54Mini.rawValue,
                        language: language,
                        template: template,
                        previousTemplateSections: baseline.isEmpty ? nil : baseline,
                        requiresPermission: true,
                        mayContinue: { self.savedAIRequestIsCurrent(request, meeting: meeting) && self.savedAIRequestIsCurrent(templateRequest, meeting: meeting) }
                    )
                    templateInsights = response.toLiveInsights(template: template)
                } else {
                    templateInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcript, existingSummary: nil,
                        existingTitle: existingTitle, mode: .template,
                        model: .gpt54Mini, apiKey: requestAPIKey, language: language,
                        template: template,
                        previousTemplateSections: baseline.isEmpty ? nil : baseline
                    )
                }

                guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else {
                    DebugLogger.shared.log(.app, "Dropping stale final template insights response")
                    reportAIRequestFailure(CancellationError(), mode: "template", stage: "final", category: "superseded")
                    return
                }

                guard savedAIRequestIsCurrent(templateRequest, meeting: meeting) else { throw CancellationError() }
                let revertInsights = savedInsightRevert(meeting)
                meeting.applyInsightTemplate(template)
                if !templateInsights.templateSections.isEmpty {
                    meeting.templateSections = templateInsights.templateSections
                }
                markInsightsUpdated(.template, meeting: meeting)
                if currentMeeting?.id == meetingIDAtRequest, liveTemplateID == template.id,
                   !templateInsights.templateSections.isEmpty {
                    liveTemplateSections = templateInsights.templateSections
                }
                guard commit(.finalInsights, revert: revertInsights) else { return }
            outcomes["template"] = .complete
            request.input = savedAIInput(meeting, resolvedNames: false)
                DebugLogger.shared.log(.app, "Final insights complete (template): sections=\(templateInsights.templateSections.count)")
            } catch {
                guard isFinalInsightsRequestStillCurrent() else { return }
                if !savedAIRequestIsCurrent(templateRequest, meeting: meeting) {
                    outcomes["template"] = .stale
                } else {
                DebugLogger.shared.log(.app, "Final insights FAILED (template): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "template", stage: "final")
                }
            }
            }
        }

        guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else { return }
        // Questions complete as part of the meeting-scoped background work.
        do {
            let questionsInsights: InsightsService.LiveInsights
            
            if requestAppMode == .managed, minitiAPIService != nil {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let response = try await generateManagedInsightsWithRetry(
                    deviceId: deviceId, transcript: transcript,
                    existingSummary: nil, existingTitle: existingTitle,
                    mode: InsightsMode.questions.rawValue, model: OpenAIModel.gpt54Mini.rawValue,
                    language: language,
                        requiresPermission: true,
                        mayContinue: { self.savedAIRequestIsCurrent(request, meeting: meeting) }
                )
                questionsInsights = response.toLiveInsights()
            } else {
                questionsInsights = try await insightsService!.generateLiveInsights(
                    transcript: transcript, existingSummary: nil,
                    existingTitle: existingTitle, mode: .questions,
                    model: .gpt54Mini, apiKey: requestAPIKey, language: language
                )
            }
            
            guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else {
                DebugLogger.shared.log(.app, "Dropping stale final questions insights response")
                reportAIRequestFailure(CancellationError(), mode: "questions", stage: "final", category: "superseded")
                return
            }
            
            let revertInsights = savedInsightRevert(meeting)
            meeting.suggestedQuestions = questionsInsights.questions
            markInsightsUpdated(.questions, meeting: meeting)
            if currentMeeting?.id == meetingIDAtRequest {
                liveQuestions = questionsInsights.questions
            }
            guard commit(.finalInsights, revert: revertInsights) else { return }
            outcomes["questions"] = .complete
            request.input = savedAIInput(meeting, resolvedNames: false)
            DebugLogger.shared.log(.app, "Final insights complete (questions): count=\(questionsInsights.questions.count)")
        } catch {
            guard isFinalInsightsRequestStillCurrent() else { return }
            DebugLogger.shared.log(.app, "Final insights FAILED (questions): \(error.localizedDescription)")
                reportAIRequestFailure(error, mode: "questions", stage: "final")
        }

        guard isFinalInsightsRequestStillCurrent(), aiContentPermitted else { return }
        guard commit(.finalInsights) else { return }




    }
    
    var currentMeetingFinalAIInProgress: Bool {
        currentMeeting.map { finalizingInsightMeetingIDs.contains($0.id) } ?? false
    }

    func generateInsights() async {
        await withAIObservation(stage: "live") {
            await observedGenerateInsights()
        }
    }

    func observedGenerateInsights() async {
        guard let meeting = currentMeeting else { return }
        if insightsMode == .training {
            recomputeTrainingMetrics()
            return
        }
        guard !privateModeEnabled, !currentMeetingFinalAIInProgress else { return }
        if !isRecording {
            guard !isFinalizingMeeting, await saveCurrentMeetingAndWait() else { return }
            await generateInsightsForMeeting(meeting)
            return
        }

        if insightsMode == .docs {
            await refreshDocsTopics()
            return
        }

        if isRecording, appMode == .managed {
            let requestedMode = insightsMode
            if requestedMode == .standard {
                resetCadenceAnchors()
                await updateLiveInsights(standardOnly: true)
                return
            }

            let finalSegments = liveSegments
                .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .sorted { $0.timestamp < $1.timestamp }
            let transcript = transcriptText(from: finalSegments)
            guard !transcript.isEmpty, let meetingID = currentMeeting?.id else { return }

            if requestedMode == .meddpicc, salesInsightsEnabled {
                await updateMeddpiccInBackground(
                    transcript: transcript,
                    finalSegments: finalSegments,
                    segmentCount: finalSegments.count,
                    existingTitle: currentTitleSuffix.isEmpty ? nil : currentTitleSuffix,
                    meetingID: meetingID
                )
            } else if requestedMode == .questions {
                await updateQuestionsInBackground(
                    transcript: transcript,
                    finalSegments: finalSegments,
                    segmentCount: finalSegments.count,
                    meetingID: meetingID
                )
            } else if requestedMode == .template, templateInsightsEnabled {
                await updateTemplateInBackground(
                    transcript: transcript,
                    finalSegments: finalSegments,
                    segmentCount: finalSegments.count,
                    meetingID: meetingID
                )
            }
            return
        }

        let liveFinalSegments = liveSegments
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.timestamp < $1.timestamp }
        let liveTranscript = transcriptText(from: liveFinalSegments)
        let persistedTranscript = meeting.fullTranscript
        let transcriptForRequest = liveTranscript.count > persistedTranscript.count ? liveTranscript : persistedTranscript
        guard !transcriptForRequest.isEmpty else { return }
        let usingLiveTranscript = liveTranscript.count > persistedTranscript.count
        let existingSummaryContext: String? = {
            if usingLiveTranscript {
                let live = liveSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !live.isEmpty { return live }
            }
            let persisted = meeting.summaryText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return persisted.isEmpty ? nil : persisted
        }()
        
        // Mode-aware capability check
        let canGenerate: Bool
        if appMode == .managed {
            canGenerate = minitiAPIService != nil
        } else {
            canGenerate = insightsService != nil && !openaiApiKey.isEmpty
        }
        guard canGenerate else { return }
        
        isGeneratingInsights = true
        
        do {
            let requestedMode: InsightsMode = (insightsMode == .training) ? .standard : insightsMode
            guard isInsightModeEnabled(requestedMode) else {
                isGeneratingInsights = false
                return
            }
            let model = OpenAIModel.forInsights(requestedMode)

            if requestedMode == .questions {
                let questionsInsights: InsightsService.LiveInsights
                
                if appMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId,
                        transcript: transcriptForRequest,
                        existingSummary: nil,
                        existingTitle: nil,
                        mode: InsightsMode.questions.rawValue,
                        model: model.rawValue,
                        language: meetingLanguage
                    )
                    questionsInsights = response.toLiveInsights()
                } else {
                    questionsInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcriptForRequest,
                        existingSummary: nil,
                        existingTitle: nil,
                        mode: .questions,
                        model: model,
                        apiKey: openaiApiKey,
                        language: meetingLanguage
                    )
                }
                
                liveQuestions = questionsInsights.questions
                meeting.suggestedQuestions = questionsInsights.questions
                markInsightsUpdated(.questions, meeting: meeting)
            } else if requestedMode == .meddpicc {
                let meddpiccInsights: InsightsService.LiveInsights
                
                if appMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId,
                        transcript: transcriptForRequest,
                        existingSummary: existingSummaryContext,
                        existingTitle: nil,
                        mode: InsightsMode.meddpicc.rawValue,
                        model: model.rawValue,
                        language: meetingLanguage
                    )
                    meddpiccInsights = response.toLiveInsights()
                } else {
                    meddpiccInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcriptForRequest,
                        existingSummary: existingSummaryContext,
                        existingTitle: nil,
                        mode: .meddpicc,
                        model: model,
                        apiKey: openaiApiKey,
                        language: meetingLanguage
                    )
                }
                
                meeting.meddpiccMetrics = meddpiccInsights.metrics
                meeting.meddpiccEconomicBuyer = meddpiccInsights.economicBuyer
                meeting.meddpiccDecisionCriteria = meddpiccInsights.decisionCriteria
                meeting.meddpiccDecisionProcess = meddpiccInsights.decisionProcess
                meeting.meddpiccPaperProcess = meddpiccInsights.paperProcess
                meeting.meddpiccIdentifiedPain = meddpiccInsights.identifiedPain
                meeting.meddpiccChampion = meddpiccInsights.champion
                meeting.meddpiccCompetition = meddpiccInsights.competition
                liveMetrics = meddpiccInsights.metrics
                liveEconomicBuyer = meddpiccInsights.economicBuyer
                liveDecisionCriteria = meddpiccInsights.decisionCriteria
                liveDecisionProcess = meddpiccInsights.decisionProcess
                livePaperProcess = meddpiccInsights.paperProcess
                liveIdentifiedPain = meddpiccInsights.identifiedPain
                liveChampion = meddpiccInsights.champion
                liveCompetition = meddpiccInsights.competition
                lastMeddpiccSummaryContext = meddpiccInsights.summary
                markInsightsUpdated(.meddpicc, meeting: meeting)
            } else if requestedMode == .template {
                let template = liveTemplate
                if liveTemplateID == nil { liveTemplateID = template.id }
                let baseline = liveTemplateSections.isEmpty ? nil : liveTemplateSections
                let templateInsights: InsightsService.LiveInsights

                if appMode == .managed, minitiAPIService != nil {
                    let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                    let response = try await generateManagedInsightsWithRetry(
                        deviceId: deviceId,
                        transcript: transcriptForRequest,
                        existingSummary: nil,
                        existingTitle: nil,
                        mode: InsightsMode.template.rawValue,
                        model: model.rawValue,
                        language: meetingLanguage,
                        template: template,
                        previousTemplateSections: baseline
                    )
                    templateInsights = response.toLiveInsights(template: template)
                } else {
                    templateInsights = try await insightsService!.generateLiveInsights(
                        transcript: transcriptForRequest,
                        existingSummary: nil,
                        existingTitle: nil,
                        mode: .template,
                        model: model,
                        apiKey: openaiApiKey,
                        language: meetingLanguage,
                        template: template,
                        previousTemplateSections: baseline
                    )
                }

                if !templateInsights.templateSections.isEmpty {
                    liveTemplateSections = templateInsights.templateSections
                }
                meeting.applyInsightTemplate(template)
                meeting.templateSections = liveTemplateSections
                markInsightsUpdated(.template, meeting: meeting)
            } else if appMode == .managed, let minitiAPIService {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let response = try await minitiAPIService.generateInsights(
                    deviceId: deviceId, transcript: transcriptForRequest,
                    existingSummary: nil, existingTitle: nil,
                    mode: InsightsMode.standard.rawValue, model: model.rawValue,
                    language: meetingLanguage
                )
                let insights = response.toLiveInsights()
                meeting.summaryText = insights.summary
                meeting.actionItems = insights.actionItems
                meeting.topics = insights.topics
                meeting.discussionFlow = insights.discussionFlow
                liveSummary = insights.summary
                liveActionItems = insights.actionItems
                liveTopics = insights.topics
                liveDiscussionFlow = insights.discussionFlow
                lastStandardSummaryContext = insights.summary
                markInsightsUpdated(.standard, meeting: meeting)
            } else {
                let insights = try await insightsService!.generateInsights(
                    transcript: transcriptForRequest,
                    model: model,
                    apiKey: openaiApiKey
                )
                meeting.summaryText = insights.summary
                meeting.actionItems = insights.actionItems
                meeting.keyDecisions = insights.decisions
                meeting.topics = insights.topics
                liveSummary = insights.summary
                liveActionItems = insights.actionItems
                liveTopics = insights.topics
                markInsightsUpdated(.standard, meeting: meeting)
            }
            
            commit(.insights)
        } catch {
            DebugLogger.shared.log(.app, "Generate insights FAILED: \(error.localizedDescription)")
            reportAIRequestFailure(error, mode: AIRequestDiagnostics.current?.currentMode ?? "standard", stage: "live")
        }
        
        isGeneratingInsights = false
    }

    /// A meeting started from a calendar event keeps the event's title. The AI may still
    /// suggest one, but it is ignored: people look for "1:1 with Sam" in History, not for
    /// whatever the conversation drifted to (field request, 2026-10-02). Untitled and
    /// ad-hoc meetings are still named from the conversation.
    nonisolated static func shouldAcceptSuggestedTitle(calendarEventId: String?) -> Bool {
        guard let calendarEventId else { return true }
        return calendarEventId.trimmingCharacters(in: .whitespaces).isEmpty
    }

    nonisolated static func parseMeetingTitle(_ title: String) -> (String, String)? {
        for separator in [" - ", " — "] {
            guard let range = title.range(of: separator) else { continue }
            let timestamp = String(title[..<range.lowerBound])
            let suffix = String(title[range.upperBound...])
            return (timestamp, suffix)
        }
        return nil
    }

    private func withAIObservation<T>(stage: String, operation: () async -> T) async -> T {
        let context = appMode == .managed && shareDiagnostics && !privateModeEnabled
            ? AIRequestObservation(accountID: clientAuthManager.status.accountID,
                credentialGeneration: clientAuthManager.credentialGeneration, stage: stage) : nil
        return await AIRequestDiagnostics.$current.withValue(context) { await operation() }
    }

    @Published var showBYOKModelAccessError = false

    func reportAIRequestFailure(_ error: Error, mode: String, stage: String, category: String? = nil) {
        if appMode == .byok, case InsightsError.lunaAccessRequired = error {
            showBYOKModelAccessError = true
        }
        guard appMode == .managed, shareDiagnostics, !privateModeEnabled,
              RecordingReportingContract.valid("task_mode", mode),
              RecordingReportingContract.valid("ai_stage", stage) else { return }
        let context = AIRequestDiagnostics.current
        if let context {
            guard context.accountID == clientAuthManager.status.accountID,
                  context.credentialGeneration == clientAuthManager.credentialGeneration else { return }
        }
        let fields = context?.fields(mode: mode, error: error, category: category)
            ?? ["schema_version": "1", "task_mode": mode, "ai_stage": stage,
                "failure_category": category ?? AIRequestDiagnostics.category(error)]
        let expected = ["cancelled", "superseded"].contains(fields["failure_category"] ?? "")
        enqueueDiagnosticEvent("insights_request_failed", category: .insights,
            level: expected ? .info : .warning, details: fields)
    }

    private func generateManagedInsightsWithRetry(
        deviceId: String,
        transcript: String,
        existingSummary: String?,
        existingTitle: String?,
        mode: String,
        model: String,
        incrementalPayload: MinitiAPIService.IncrementalInsightsPayload? = nil,
        requestSeq: Int? = nil,
        maxAttempts: Int = 2,
        language: String = "en",
        attendees: [[String: String]]? = nil,
        template: InsightTemplate? = nil,
        previousTemplateSections: [String: String]? = nil,
        requiresPermission: Bool = false,
        mayContinue: () -> Bool = { true }
    ) async throws -> ManagedInsightsResponse {
        guard let minitiAPIService else {
            throw MinitiAPIService.ServiceError.invalidResponse
        }
        DebugLogger.shared.log(
            .app,
            "Managed insights request with retry: mode=\(mode), model=\(model), transcriptChars=\(transcript.count), maxAttempts=\(maxAttempts), language=\(language)"
        )

        var attempt = 1
        var lastError: Error?
        while true {
            try Task.checkCancellation()
            guard mayContinue() else { throw CancellationError() }
            // Narrowed R2: a retry is a new request and needs the permission at the moment it
            // leaves, after the delay, not when the first attempt failed.
            if attempt > 1, requiresPermission, !aiContentPermitted, let lastError {
                DebugLogger.shared.log(.app, "Insights retry skipped: Deepgram and OpenAI no longer allowed")
                throw lastError
            }
            do {
                return try await minitiAPIService.generateInsights(
                    deviceId: deviceId,
                    transcript: transcript,
                    existingSummary: existingSummary,
                    existingTitle: existingTitle,
                    mode: mode,
                    model: model,
                    incrementalPayload: incrementalPayload,
                    requestSeq: requestSeq,
                    language: language,
                    attendees: attendees,
                    template: template,
                    previousTemplateSections: previousTemplateSections
                )
            } catch {
                let shouldRetry = attempt < maxAttempts && Self.isTransientInsightsError(error)
                if !shouldRetry {
                    throw error
                }
                lastError = error

                DebugLogger.shared.log(.app, "Insights transient error (attempt \(attempt)/\(maxAttempts)); retrying: \(error.localizedDescription)")
                attempt += 1
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
        }
    }

    nonisolated static func isTransientInsightsError(_ error: Error) -> Bool {
        if let serviceError = error as? MinitiAPIService.ServiceError {
            switch serviceError {
            case .serverError(let message):
                let normalized = message.lowercased()
                if normalized.contains("504") || normalized.contains("gateway timeout") {
                    return true
                }
            case .networkError(let wrappedError):
                return isTransientInsightsError(wrappedError)
            default:
                break
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost:
                return true
            default:
                break
            }
        }

        return false
    }
    
    // MARK: - Persistent store outcome

    /// Record how the launch-time store open went. Emits one diagnostics event per distinct
    /// failure (no meeting content, only category/domain/code) and clears on a successful retry.
    func notePersistentStore(_ state: PersistentStoreState) {
        switch state {
        case .ready:
            if persistentStoreFailure != nil {
                DebugLogger.shared.log(.app, "Persistent store opened after recovery retry", level: .recovery)
            }
            persistentStoreFailure = nil
        case .failed(let failure, let readOnly):
            guard persistentStoreFailure != failure else { return }
            persistentStoreFailure = failure
            enqueueDiagnosticEvent(
                "persistent_store_open_failed",
                category: .app,
                level: .error,
                details: [
                    "category": failure.category.rawValue,
                    "domain": failure.domain,
                    "code": String(failure.code),
                    "read_only_open": readOnly == nil ? "failed" : "ok",
                ]
            )
        }
    }

    func beginRecordingDiagnostics() {
        guard recordingDiagnosticAttempt == nil else { return }
        recordingRecoveryEvidence = RecordingRecoveryEvidence()
        hasObservedRecordingCapture = false
        audioRecoveryActivity = .startingAudio
        #if os(macOS)
        let system = captureSystemAudio
        #else
        let system = false
        #endif
        var attempt = RecordingDiagnosticAttempt(route: willTranscribeOnDevice ? "local" : appMode.rawValue,
            microphone: captureMicrophone, system: system)
        attempt.initialDuration = accumulatedRecordedDuration
        recordingDiagnosticAttempt = attempt
        enqueueDiagnosticEvent("recording_attempt", category: .audio, details: attempt.details)
    }

    private func sampleRecordingDiagnostics() {
        guard isRecording else { return } // A rejected grant must not sample the previous session.
        guard var attempt = recordingDiagnosticAttempt else { return }
        let hadAudio = attempt.micPCM || attempt.systemPCM
        let hadTranscript = attempt.transcript
        attempt.micPCM = attempt.micPCM || (attempt.microphone && audioCaptureService?.hasRecentCaptureBuffers(microphone: true, systemAudio: false) == true)
        attempt.systemPCM = attempt.systemPCM || (attempt.system && audioCaptureService?.hasRecentCaptureBuffers(microphone: false, systemAudio: true) == true)
        attempt.sentPCM = attempt.sentPCM || (deepgramService?.packetsSentCount ?? 0) > 0
        attempt.speech = attempt.speech || (deepgramService?.lastSpeechStartedAt ?? 0) >= attempt.startedAt
        attempt.transcript = attempt.transcript || (deepgramService?.lastTranscriptTimestamp ?? 0) >= attempt.startedAt
        if !hadAudio && (attempt.micPCM || attempt.systemPCM) { DiagnosticTimeline.shared.record(.audioReceived, fields: attempt.details) }
        if !hadTranscript && attempt.transcript { DiagnosticTimeline.shared.record(.transcriptReceived, fields: attempt.details) }
        let ready = (!attempt.microphone || attempt.micPCM) && (!attempt.system || attempt.systemPCM)
            && (attempt.route == "local" || attempt.sentPCM)
        if ready && !attempt.ready {
            attempt.ready = true
            enqueueDiagnosticEvent("recording_ready", category: .audio, details: attempt.details)
        }
        recordingDiagnosticAttempt = attempt
    }

    private func finishRecordingDiagnostics(failed: Bool) {
        sampleRecordingDiagnostics()
        guard let attempt = recordingDiagnosticAttempt else { return }
        // Receipt callbacks also mark late words during the bounded final drain. Earlier
        // saved/resumed words cannot make this recording attempt look transcribed.
        var details = attempt.finalDetails(failed: failed, duration: recordingDuration)
        // Totals for the recording (TG1.2). Only the Deepgram socket has these; on-device has no socket.
        if attempt.route != "local" {
            details.merge(transcriptGapEvidence.finalDetails) { old, _ in old }
            details["transcription_engine"] = details["transcription_engine"] ?? "deepgram"
        }
        enqueueDiagnosticEvent(failed ? "recording_failed" : "recording_final", category: .audio,
            level: failed ? .error : .info, details: details)
        if appMode == .managed, shareDiagnostics, !privateModeEnabled {
            // An observation for investigation, not a new automatic incident or email.
            enqueueDiagnosticEvent("recording_transcription_outcome", category: .audio, details: [
                "schema_version": "1", "attempt_id": attempt.id.uuidString,
                "transcription_engine": attempt.route == "local" ? "on_device" : "deepgram",
                "lifecycle_outcome": details["lifecycle_outcome"]!,
                "transcription_outcome": attempt.transcriptionOutcome,
                "duration_seconds": details["duration_seconds"]!
            ])
        }
        recordingDiagnosticAttempt = nil
    }

    // MARK: - Diagnostics Events

    func enqueueDiagnosticEvent(
        _ name: String,
        category: MinitiAPIService.ClientEventPayload.EventCategory,
        level: MinitiAPIService.ClientEventPayload.EventLevel = .info,
        details: [String: String] = [:]
    ) {
        if !name.hasPrefix("client_auth_"), let code = DiagnosticTimeline.Code(rawValue: name) { DiagnosticTimeline.shared.record(code, fields: details) }
        diagnosticEventObserver?(name, details)
        // Even the isolated test host must never queue synthetic events that could
        // later flush to production as if a real recording produced them.
        guard !Self.isRunningUnderXCTest else { return }
        guard shareDiagnostics else { return }
        guard appMode == .managed else { return }
        var metadata = details
        metadata["producer_version"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
        metadata["build"] = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        metadata["os_version"] = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        let cappedDetails = metadata.reduce(into: [String: String]()) { partial, pair in
            guard partial.count < 20 else { return }
            let key = String(pair.key.prefix(40))
            let value = String(pair.value.prefix(240))
            partial[key] = value
        }

        let event = MinitiAPIService.ClientEventPayload(
            name: String(name.prefix(60)),
            category: category,
            level: level,
            occurredAt: Date(),
            diagnosticsSessionId: name == "device_capabilities" ? "" : diagnosticsSessionId,
            appMode: appMode.rawValue,
            meetingId: nil,
            details: cappedDetails.isEmpty ? nil : cappedDetails
        )
        let lostBefore = diagnosticsQueue.dropped + diagnosticsQueue.expired
        diagnosticsQueue.append(event)
        if diagnosticsQueue.dropped + diagnosticsQueue.expired != lostBefore {
            DebugLogger.shared.log(.app, "Diagnostics retention: dropped=\(diagnosticsQueue.dropped), expired=\(diagnosticsQueue.expired)")
        }
        scheduleClientEventsFlush()
    }

    private func scheduleClientEventsFlush() {
        guard shareDiagnostics, appMode == .managed else { return }
        guard !pendingClientEvents.isEmpty else { return }
        guard clientEventsFlushTask == nil else { return }

        clientEventsFlushTask = Task { @MainActor [weak self] in
            let delay = max(8, self?.diagnosticsQueue.retryDelay ?? 8)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flushClientEvents(trigger: "debounced")
            self?.clientEventsFlushTask = nil
            self?.scheduleClientEventsFlush()
        }
    }

    private func reportHardwareCapabilities() {
        #if os(macOS)
        guard !Self.isRunningUnderXCTest, !ScreenshotMode.isActive,
              HardwareCapabilities.eligible(isMac: true, managed: appMode == .managed, sharing: shareDiagnostics,
                  enrolled: clientAuthManager.status.isEnrolled, recording: isRecording || isStartingMeeting || isResumingRecording, finalizing: isFinalizingMeeting) else { return }
        let fields = HardwareCapabilities.current(preparation: onDeviceDiarization.preparationState,
                                                  preparationMS: onDeviceDiarization.preparationDurationMS)
        guard hardwareSnapshotAdmission.shouldEmit(fields) else { return }
        diagnosticsQueue.setOwner(clientAuthManager.status.accountID)
        enqueueDiagnosticEvent("device_capabilities", category: .app, details: fields)
        #endif
    }

    private func flushClientEvents(trigger: String) async {
        guard !Self.isRunningUnderXCTest, shareDiagnostics, appMode == .managed,
              let minitiAPIService else { return }
        let account = clientAuthManager.status.accountID
        let generation = clientAuthManager.credentialGeneration
        diagnosticsQueue.setOwner(account)
        reportHardwareCapabilities()
        await diagnosticsQueue.flush(allowed: { [weak self] in
            guard let self else { return false }
            return self.shareDiagnostics && self.appMode == .managed && self.clientAuthManager.status.accountID == account && self.clientAuthManager.credentialGeneration == generation
        }, send: { events in
            try await minitiAPIService.sendClientEvents(deviceId: DeviceIdentifier.getOrCreateDeviceId(), events: events)
        })
    }

    // MARK: - Managed Session End Durability
    
    @discardableResult
    private func reportManagedSessionEnd(_ report: PendingSessionEndReport, trigger: String) async -> Bool {
        // Persist before clearing the meeting reference. Replays use the captured owner,
        // never whichever account happens to be signed in when the network returns.
        guard await managedSessionJournal.enqueue(report) else { return false }
        clearManagedSessionReference(sessionId: report.sessionId, meetingId: report.meetingId)
        await flushPendingSessionEndReports(trigger: trigger)
        return true
    }

    private var managedReportRetryTask: Task<Void, Never>?

    private func flushPendingSessionEndReports(trigger: String, ignoringBackoff: Bool = false) async {
        // These are already-recorded managed minutes, even if the person has since chosen BYOK.
        guard let minitiAPIService else { return }
        var hadSuccess = false
        await managedSessionJournal.flush(ignoringBackoff: ignoringBackoff, currentAccount: { [weak self] in
            guard let self else { return nil }
            return self.clientAuthManager.status.accountID
        }, send: { report in
            guard let account = report.accountID,
                  self.clientAuthManager.status.accountID == account else {
                throw ManagedSessionJournal.DeliveryError.terminal
            }
            let generation = self.clientAuthManager.credentialGeneration
            _ = try await minitiAPIService.endSession(deviceId: report.deviceId, sessionId: report.sessionId,
                durationMinutes: report.durationMinutes, recordingID: report.accountingVersion == 2 ? report.recordingID : nil,
                durationMS: report.durationMS, expectedOwner: (account, generation))
            hadSuccess = true
            self.clearManagedSessionReference(sessionId: report.sessionId, meetingId: report.meetingId)
        })
        if hadSuccess { await refreshUsage() }
        managedReportRetryTask?.cancel()
        managedReportRetryTask = nil
        if !Self.isRunningUnderXCTest, clientAuthManager.status.accountID != nil,
           let next = managedSessionJournal.pending.filter({ $0.accountID == clientAuthManager.status.accountID }).compactMap(\.nextAttemptAt).min() {
            managedReportRetryTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(max(5, next.timeIntervalSinceNow))) } catch { return }
                await self?.flushPendingSessionEndReports(trigger: "scheduled retry")
            }
        }
    }

    private func clearManagedSessionReference(sessionId: String, meetingId: UUID?) {
        if currentSessionId == sessionId {
            currentSessionId = nil
        }
        
        if currentMeeting?.managedSessionId == sessionId {
            currentMeeting?.managedSessionId = nil
        }
        
        guard let modelContext else { return }
        guard let meetings = fetchMeetings(.sessionReference, in: modelContext) else { return }
        if let targetID = meetingId,
           let target = meetings.first(where: { $0.id == targetID && $0.managedSessionId == sessionId }) {
            commit(.sessionReference, in: modelContext, mutate: { target.managedSessionId = nil })
            return
        }
        
        if let fallback = meetings.first(where: { $0.managedSessionId == sessionId }) {
            commit(.sessionReference, in: modelContext, mutate: { fallback.managedSessionId = nil })
        }
    }
    
    // MARK: - Update Check
    
    /// Check if a newer version is available. Runs on launch for all modes.
    /// Also sends device ID and current mode so the backend can track BYOK devices.
    func checkForUpdates() async {
        guard !ScreenshotMode.isActive else { return }
        guard let minitiAPIService else { return }
        
        do {
            let deviceId = DeviceIdentifier.getOrCreateDeviceId()
            let versionInfo = try await minitiAPIService.checkVersion(deviceId: deviceId, appMode: appMode.rawValue)
            let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            
            if let minVersion = versionInfo.minVersion, Self.isNewer(remote: minVersion, than: currentVersion) {
                requiresForceUpdate = true
                availableUpdate = versionInfo
                DebugLogger.shared.log(.app, "Force update required: min=\(minVersion), current=\(currentVersion)")
            } else {
                requiresForceUpdate = false
                availableUpdate = nil
                DebugLogger.shared.log(.app, "Version supported: current=\(currentVersion)")
            }
        } catch {
            // Silent failure — update check is non-critical
            DebugLogger.shared.log(.app, "Version check FAILED: \(error.localizedDescription)")
        }
    }
    
    /// Simple semver comparison: returns true if `remote` is newer than `local`.
    nonisolated static func isNewer(remote: String, than local: String) -> Bool {
        let remoteParts = remote.split(separator: ".").compactMap { Int($0) }
        let localParts = local.split(separator: ".").compactMap { Int($0) }
        
        for i in 0..<max(remoteParts.count, localParts.count) {
            let r = i < remoteParts.count ? remoteParts[i] : 0
            let l = i < localParts.count ? localParts[i] : 0
            if r > l { return true }
            if r < l { return false }
        }
        return false
    }
    
    // MARK: - Google Calendar

    func prepNotes(for event: MinitiAPIService.CalendarEvent) -> String {
        calendarPrepNotes[event.id]?.text ?? ""
    }

    func updatePrepNotes(_ notes: String, for event: MinitiAPIService.CalendarEvent) {
        if notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            calendarPrepNotes[event.id] = nil
        } else {
            calendarPrepNotes[event.id] = CalendarPrepNote(
                eventID: event.id,
                text: notes,
                eventStart: event.startDate,
                updatedAt: Date()
            )
        }
        persistCalendarPrepNotes()
    }

    nonisolated static func decodeCalendarPrepNotes(_ data: Data?) -> [String: CalendarPrepNote] {
        guard let data else { return [:] }
        return (try? JSONDecoder().decode([String: CalendarPrepNote].self, from: data)) ?? [:]
    }

    nonisolated static func encodeCalendarPrepNotes(_ notes: [String: CalendarPrepNote]) -> Data? {
        try? JSONEncoder().encode(notes)
    }

    private func persistCalendarPrepNotes() {
        guard let data = Self.encodeCalendarPrepNotes(calendarPrepNotes) else { return }
        UserDefaults.standard.set(data, forKey: Self.calendarPrepNotesDefaultsKey)
    }

    private func pruneExpiredCalendarPrepNotes(now: Date = Date()) {
        let retained = calendarPrepNotes.filter { _, note in
            if let eventStart = note.eventStart {
                return eventStart.addingTimeInterval(30 * 24 * 60 * 60) > now
            }
            return note.updatedAt.addingTimeInterval(180 * 24 * 60 * 60) > now
        }
        guard retained.count != calendarPrepNotes.count else { return }
        calendarPrepNotes = retained
        persistCalendarPrepNotes()
    }
    
    func refreshGoogleCalendarStatus(checkConnections: Bool = true) async {
        guard !ScreenshotMode.isActive else { return }
        guard googleCalendarEnabled, let minitiAPIService else {
            applyGoogleCalendarDisconnectedState()
            return
        }
        defer { calendarLaunchCheckCompleted = true }
        if DeviceIdentifier.isUsingSessionOnlyID {
            // The backend keys the Google connection by device ID; asking with a temporary
            // ID would answer "not connected" for a device that is. Unknown, retry later.
            DebugLogger.shared.log(.app, "Google Calendar status check deferred: session-only device ID")
            scheduleCalendarStatusRetry()
            return
        }
        if accountConnectionsEnabled, checkConnections { await refreshAccountConnections(.google, refreshCalendar: false) }
        let scope: IntegrationRequestScope
        do { scope = try integrationScope(.google) }
        catch {
            if case MinitiAPIService.ServiceError.apiError(let code, _, _) = error, code == "connection_required" {
                applyGoogleCalendarDisconnectedState()
            } else if case MinitiAPIService.ServiceError.notEnrolled = error, appMode != .managed {
                return
            } else { scheduleCalendarStatusRetry() }
            return
        }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        let result: Result<MinitiAPIService.GoogleStatusResponse, any Error>
        do {
            result = .success(try await IntegrationRequestScope.$current.withValue(scope) { try await minitiAPIService.googleStatus(deviceId: deviceId) })
        } catch {
            result = .failure(error)
        }
        guard scope.isCurrent() else { return }
        switch Self.calendarStatusOutcome(from: result.map(\.connected)) {
        case .connected:
            cancelCalendarStatusRetry()
            let status = try? result.get()
            hasResolvedCalendarConnection = true
            isGoogleCalendarConnected = true
            googleCalendarEmail = status?.email
            if calendarRefreshTimer == nil { startCalendarRefreshTimer() }
            if autoStartCheckTimer == nil { startAutoStartMonitoring() }
            await fetchUpcomingEvents()
        case .disconnected:
            // The backend answered: this device really has no Google connection.
            cancelCalendarStatusRetry()
            applyGoogleCalendarDisconnectedState()
        case .unknown:
            // No answer (network not up yet, DNS, token refresh failed on the wire):
            // keep whatever state we had and try again shortly. Never treat silence
            // as a sign-out.
            if case .failure(let error) = result {
                DebugLogger.shared.log(.app, "Google Calendar status check failed: \(error.localizedDescription)")
                if case MinitiAPIService.ServiceError.notEnrolled = error, appMode != .managed {
                    // Nothing will enrol this install outside managed mode, so a retry
                    // ladder would only spin. Same end state as before: unconfirmed.
                    return
                }
            }
            scheduleCalendarStatusRetry()
        }
    }

    enum CalendarStatusOutcome: Equatable {
        case connected
        case disconnected
        case unknown
    }

    /// A thrown status check is no information about the connection.
    nonisolated static func calendarStatusOutcome(from result: Result<Bool, any Error>) -> CalendarStatusOutcome {
        switch result {
        case .success(true): return .connected
        case .success(false): return .disconnected
        case .failure: return .unknown
        }
    }

    /// Retry ladder for an unanswered status check: quick at first (the network usually
    /// arrives within a minute of login), then every five minutes for as long as the
    /// calendar is enabled and still unconfirmed.
    nonisolated static func calendarStatusRetryDelay(attempt: Int) -> TimeInterval {
        let ladder: [TimeInterval] = [5, 15, 45, 120]
        guard attempt >= 1 else { return ladder[0] }
        return attempt <= ladder.count ? ladder[attempt - 1] : 300
    }

    func scheduleCalendarStatusRetry() {
        guard googleCalendarEnabled, !ScreenshotMode.isActive else { return }
        calendarStatusRetryTask?.cancel()
        calendarStatusRetryAttempt += 1
        let delay = Self.calendarStatusRetryDelay(attempt: calendarStatusRetryAttempt)
        DebugLogger.shared.log(.app, "calendar_status_retry_scheduled attempt=\(calendarStatusRetryAttempt) in=\(Int(delay))s")
        calendarStatusRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.googleCalendarEnabled, !self.isGoogleCalendarConnected else { return }
            await self.refreshGoogleCalendarStatus()
            if self.isGoogleCalendarConnected {
                DebugLogger.shared.log(.app, "calendar_status_retry_recovered attempt=\(self.calendarStatusRetryAttempt)")
                self.startCalendarRefreshTimer()
                self.startAutoStartMonitoring()
            }
        }
    }

    private func cancelCalendarStatusRetry() {
        calendarStatusRetryTask?.cancel()
        calendarStatusRetryTask = nil
        calendarStatusRetryAttempt = 0
    }

    /// The app became active or the Mac woke while the calendar is enabled but unconfirmed:
    /// ask again, at most once a minute. A deliberately disconnected person gets one
    /// cheap `connected: false` per activation and nothing changes for them.
    func recheckGoogleCalendarStatusIfNeeded(trigger: String) {
        guard !ScreenshotMode.isActive, googleCalendarEnabled, !isGoogleCalendarConnected else { return }
        // The launch Task owns the first check; an activation during a cold start must
        // not race it (managed enrollment may still be in flight).
        guard calendarLaunchCheckCompleted else { return }
        let now = Date()
        if let last = lastCalendarStatusRecheckAt, now.timeIntervalSince(last) < 60 { return }
        lastCalendarStatusRecheckAt = now
        DebugLogger.shared.log(.app, "calendar_status_recheck trigger=\(trigger)")
        Task { [weak self] in
            guard let self else { return }
            await self.refreshGoogleCalendarStatus()
            if self.isGoogleCalendarConnected {
                self.startCalendarRefreshTimer()
                self.startAutoStartMonitoring()
            }
        }
    }
    
    func fetchUpcomingEvents() async {
        guard googleCalendarEnabled, isGoogleCalendarConnected, let minitiAPIService else {
            DebugLogger.shared.log(.app, "Google Calendar events fetch skipped: enabled=\(googleCalendarEnabled) connected=\(isGoogleCalendarConnected) service=\(minitiAPIService != nil)")
            return
        }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        guard let scope = try? integrationScope(.google) else { return }
        do {
            let events = try await IntegrationRequestScope.$current.withValue(scope) {
                try await minitiAPIService.googleEvents(deviceId: deviceId, maxResults: 40, includeFiltered: true)
            }
            guard scope.isCurrent() else { return }
            let withLink = events.reduce(into: 0) { $0 += $1.joinURL != nil ? 1 : 0 }
            let withRawLinkFields = events.reduce(into: 0) {
                $0 += ($1.meetLink != nil || $1.conferenceUrl != nil) ? 1 : 0
            }
            // Out of office, focus time, and similar blocks are not meetings: they must
            // never raise a reminder, an auto-start countdown, or "end and start next".
            // The fetch asks for the skipped events too so the person's own filter
            // settings decide, and a settings change re-applies without a refetch.
            fetchedCalendarEvents = events
            let meetings = Self.filterCalendarMeetings(events, preferences: calendarMeetingFilters)
            // Routine: this runs every minute and the word "skipped" would otherwise auto-classify
            // it as a warning and swamp the debug log's important view.
            DebugLogger.shared.log(
                .app,
                "Google Calendar fetched \(events.count) events, \(withLink) with a join link (\(withRawLinkFields) carried raw link fields), \(events.count - meetings.count) skipped as non-meetings",
                level: .routine
            )
            upcomingEvents = meetings
            rescheduleMeetingReminders()
            if let pendingID = pendingReminderJoinEventID {
                pendingReminderJoinEventID = nil
                if let event = events.first(where: { $0.id == pendingID }) {
                    joinAndStartMeeting(from: event)
                } else {
                    DebugLogger.shared.log(.app, "Deferred meeting reminder \(pendingID) no longer matches an upcoming event")
                }
            }
        } catch {
            guard scope.isCurrent() else { return }
            DebugLogger.shared.log(.app, "Google Calendar events fetch failed: \(error)")
            if case MinitiAPIService.ServiceError.apiError(let code, _, _) = error,
               ["connection_changed", "connection_required", "connection_reconnect", "google_not_connected"].contains(code) {
                if accountConnectionsEnabled { clearAccountCalendarCache() }
                else { applyGoogleCalendarDisconnectedState() }
            }
        }
    }
    
    nonisolated static func filterCalendarMeetings(
        _ events: [MinitiAPIService.CalendarEvent],
        preferences: MinitiAPIService.CalendarMeetingFilterPreferences
    ) -> [MinitiAPIService.CalendarEvent] {
        events.filter { $0.skipReason(under: preferences) == nil }
    }

    /// Re-derive `upcomingEvents` from the last fetch after the filters changed.
    private func applyCalendarMeetingFilters() {
        guard !ScreenshotMode.isActive, !fetchedCalendarEvents.isEmpty else { return }
        let meetings = Self.filterCalendarMeetings(fetchedCalendarEvents, preferences: calendarMeetingFilters)
        guard meetings.map(\.id) != upcomingEvents.map(\.id) else { return }
        upcomingEvents = meetings
        rescheduleMeetingReminders()
    }

    /// Settings → Calendar → Meeting filters → "Preview next 7 days": every event
    /// in the coming week with the reason it would be skipped, or nil for a meeting.
    func previewCalendarMeetingFilters(days: Int = 7) async throws -> [CalendarFilterPreviewRow] {
        guard let minitiAPIService else { return [] }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        let formatter = ISO8601DateFormatter()
        let timeMax = formatter.string(from: Date().addingTimeInterval(TimeInterval(days) * 86_400))
        let scope = try integrationScope(.google)
        let events = try await IntegrationRequestScope.$current.withValue(scope) { try await minitiAPIService.googleEvents(
            deviceId: deviceId,
            timeMax: timeMax,
            maxResults: 50,
            includeFiltered: true
        ) }
        let preferences = calendarMeetingFilters
        return events.map { event in
            CalendarFilterPreviewRow(
                id: event.id,
                title: event.title,
                start: event.startDate,
                isAllDay: event.isAllDay,
                skipReason: event.skipReason(under: preferences)
            )
        }
    }

    func startCalendarRefreshTimer() {
        guard !ScreenshotMode.isActive else { return }
        calendarRefreshTimer?.invalidate()
        guard googleCalendarEnabled, isGoogleCalendarConnected else { return }
        calendarRefreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.fetchUpcomingEvents()
            }
        }
    }
    
    func stopCalendarRefreshTimer() {
        calendarRefreshTimer?.invalidate()
        calendarRefreshTimer = nil
    }
    
    @discardableResult
    func startMeetingFromEvent(_ event: MinitiAPIService.CalendarEvent) -> Bool {
        cancelAutoStartCountdown()
        clearSmartMeetingPrompt()
        return startNewMeeting(calendarEvent: event)
    }
    
    // MARK: - Auto-start from Calendar
    
    func startAutoStartMonitoring() {
        guard !ScreenshotMode.isActive else { return }
        autoStartCheckTimer?.invalidate()
        guard (autoStartFromCalendar || smartMeetingsEnabled),
              googleCalendarEnabled,
              isGoogleCalendarConnected else { return }
        autoStartCheckTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkAutoStart()
            }
        }
    }
    
    func stopAutoStartMonitoring() {
        autoStartCheckTimer?.invalidate()
        autoStartCheckTimer = nil
        cancelAutoStartCountdown()
    }
    
    /// What auto-start should do for one eligible event right now. Pure so the window
    /// edges are unit-tested. Field report 2026-10-05: recording began at the scheduled
    /// minute while the call had not started; with call detection the call itself is
    /// the trigger, and a no-show asks instead of recording an empty room.
    enum AutoStartDecision: Equatable {
        case none
        /// Classic 15-second countdown to the scheduled minute.
        case countdown(seconds: Int)
        /// Hold the event and start the moment its call connects.
        case waitForCall
        case startNow
        /// The wait ran out with no call: ask once, record only on a yes.
        case noShowPrompt
    }

    /// How early a call may connect and still count as this event (back-to-back calls,
    /// early joiners), and how long after the scheduled minute to keep waiting.
    nonisolated static let autoStartCallEarlyWindow: TimeInterval = 5 * 60
    nonisolated static let autoStartCallLateWindow: TimeInterval = 10 * 60
    nonisolated static let autoStartCountdownLead: TimeInterval = 16
    nonisolated static let autoStartLateStartGrace: TimeInterval = 120

    nonisolated static func autoStartDecision(
        eventStart: Date,
        hasConferenceLink: Bool,
        callDetectionAvailable: Bool,
        callActive: Bool,
        noShowAlreadyPrompted: Bool,
        now: Date,
        eventEnd: Date? = nil,
        requiresCallEvidence: Bool = true
    ) -> AutoStartDecision {
        let secsUntilStart = eventStart.timeIntervalSince(now)
        guard now < (eventEnd ?? eventStart.addingTimeInterval(4 * 3600)) else { return .none }
        if hasConferenceLink && requiresCallEvidence {
            if secsUntilStart > autoStartCallEarlyWindow { return .none }
            if callDetectionAvailable && callActive { return .startNow }
            if !callDetectionAvailable || secsUntilStart < -autoStartCallLateWindow {
                return noShowAlreadyPrompted ? .waitForCall : .noShowPrompt
            }
            return .waitForCall
        }
        if secsUntilStart > 0 && secsUntilStart <= autoStartCountdownLead {
            return .countdown(seconds: max(1, Int(ceil(secsUntilStart))))
        }
        if secsUntilStart <= 0 && secsUntilStart >= -autoStartLateStartGrace {
            return .startNow
        }
        return .none
    }

    /// macOS only: Smart meetings' call monitor is running and its last reading was
    /// reliable. Anything else means "no information", so the clock stays the trigger.
    private var autoStartCallDetectionAvailable: Bool {
        #if os(macOS)
        return smartMeetingsEnabled && ((latestCallSnapshot?.isReliable ?? false) || (latestCallSnapshot?.hasPositiveCallEvidence ?? false)) && (latestCallSnapshot?.isFresh(at: Date()) ?? false)
        #else
        return false
        #endif
    }

    private var autoStartCallActive: Bool {
        #if os(macOS)
        guard let snapshot = latestCallSnapshot, snapshot.isFresh(at: Date()) else { return false }
        return snapshot.hasPositiveCallEvidence
        #else
        return false
        #endif
    }

    private var autoStartRequiresCallEvidence: Bool {
        #if os(macOS)
        smartMeetingsEnabled
        #else
        false
        #endif
    }

    private var canAutomaticallyStartMeeting: Bool {
        recordingUnavailableReason == nil && !isRecording && !isStartingMeeting && !isResumingRecording && !isFinalizingMeeting &&
        persistenceIssue == nil && (currentMeeting == nil || currentMeeting?.endTime != nil)
    }

    func checkAutoStart() {
        guard recordingUnavailableReason == nil else { cancelAutoStartCountdown(); return }
        guard googleCalendarEnabled, isGoogleCalendarConnected else { return }
        if !canAutomaticallyStartMeeting {
            if isRecording && smartMeetingsEnabled {
                checkSmartCalendarTransition()
            }
            return
        }
        let now = Date()
        // Only one currently eligible calendar event can be inferred from app-level audio.
        let eligible = upcomingEvents.filter { event in
            guard event.id != currentMeeting?.calendarEventId,
                  !event.isAllDay, event.status.lowercased() != "cancelled",
                  !dismissedAutoStartEventIDs.contains(event.id), let start = event.startDate,
                  let end = event.endDate else { return false }
            return start.addingTimeInterval(-Self.autoStartCallEarlyWindow) <= now && now < end
        }
        // A no-show ask expires with its event.
        if let prompt = smartMeetingPrompt, prompt.kind == .calendarNoShow,
           let event = upcomingEvents.first(where: { $0.id == prompt.eventID }),
           let end = event.endDate, end <= now {
            clearSmartMeetingPrompt()
        }
        guard autoStartFromCalendar, !isStartingMeeting else { return }

        // While waiting for a call, keep re-evaluating that one event.
        if let waiting = pendingAutoStartEvent, autoStartIsWaitingForCall {
            guard let waiting = eligible.first(where: { $0.id == waiting.id }),
                  let start = waiting.startDate else { cancelAutoStartCountdown(); clearSmartMeetingPrompt(); return }
            switch Self.autoStartDecision(
                eventStart: start,
                hasConferenceLink: waiting.joinURL != nil,
                callDetectionAvailable: autoStartCallDetectionAvailable,
                callActive: autoStartCallActive && eligible.count == 1,
                noShowAlreadyPrompted: autoStartNoShowPromptedEventIDs.contains(waiting.id),
                now: now, eventEnd: waiting.endDate, requiresCallEvidence: autoStartRequiresCallEvidence
            ) {
            case .startNow:
                DebugLogger.shared.log(.app, "Auto-start: call connected for \(waiting.title), starting")
                executeAutoStart()
            case .noShowPrompt:
                presentAutoStartNoShowPrompt(for: waiting)
            case .waitForCall:
                break
            case .countdown, .none:
                // Detection went away (Smart meetings off, monitor unreliable): fall back
                // to the clock path on the next tick.
                cancelAutoStartCountdown()
            }
            return
        }
        guard pendingAutoStartEvent == nil else { return }

        for event in upcomingEvents {
            guard event.id != currentMeeting?.calendarEventId,
                  let start = event.startDate else { continue }
            guard !event.isAllDay, event.status.lowercased() != "cancelled", let end = event.endDate, end > now else { continue }
            guard !dismissedAutoStartEventIDs.contains(event.id) else { continue }

            let decision = Self.autoStartDecision(
                eventStart: start,
                hasConferenceLink: event.joinURL != nil,
                callDetectionAvailable: autoStartCallDetectionAvailable,
                callActive: autoStartCallActive && eligible.count == 1,
                noShowAlreadyPrompted: autoStartNoShowPromptedEventIDs.contains(event.id),
                now: now, eventEnd: event.endDate, requiresCallEvidence: autoStartRequiresCallEvidence
            )
            switch decision {
            case .none:
                continue
            case .countdown(let seconds):
                beginAutoStartCountdown(for: event, seconds: seconds)
                return
            case .waitForCall:
                pendingAutoStartEvent = event
                autoStartIsWaitingForCall = true
                autoStartCountdown = 0
                DebugLogger.shared.log(.app, "Auto-start: waiting for the call for \(event.title)")
                return
            case .startNow:
                DebugLogger.shared.log(.app, "Auto-start: event \(event.title) \(autoStartCallActive ? "call is live" : "already started"), launching immediately")
                dismissedAutoStartEventIDs.insert(event.id)
                startMeetingFromEvent(event)
                return
            case .noShowPrompt:
                presentAutoStartNoShowPrompt(for: event)
                return
            }
        }
    }

    private func presentAutoStartNoShowPrompt(for event: MinitiAPIService.CalendarEvent) {
        autoStartNoShowPromptedEventIDs.insert(event.id)
        pendingAutoStartEvent = event
        autoStartIsWaitingForCall = true
        autoStartCountdown = 0
        DebugLogger.shared.log(.app, "Auto-start: no call for \(event.title) within \(Int(Self.autoStartCallLateWindow / 60)) min, asking")
        presentSmartMeetingPrompt(
            SmartMeetingPrompt(
                id: "calendar-no-show-\(event.id)",
                kind: .calendarNoShow,
                title: "Call not detected",
                message: "miniti could not detect your call. Record anyway?",
                eventID: event.id,
                countdown: nil
            )
        )
    }

    /// Record from the no-show ask.
    func recordFromNoShowPrompt() {
        guard canAutomaticallyStartMeeting,
              smartMeetingPrompt == nil || smartMeetingPrompt?.kind == .calendarNoShow,
              let eventID = smartMeetingPrompt?.eventID ?? pendingAutoStartEvent?.id,
              let event = upcomingEvents.first(where: { $0.id == eventID }),
              event.status.lowercased() != "cancelled", let end = event.endDate, end > Date() else {
            clearSmartMeetingPrompt()
            return
        }
        clearSmartMeetingPrompt()
        dismissedAutoStartEventIDs.insert(event.id)
        startMeetingFromEvent(event)
    }

    /// Skip from the no-show ask: the event never auto-starts.
    func skipNoShowPrompt() {
        if let eventID = smartMeetingPrompt?.eventID ?? pendingAutoStartEvent?.id {
            dismissedAutoStartEventIDs.insert(eventID)
        }
        cancelAutoStartCountdown()
        clearSmartMeetingPrompt()
    }

    private func beginAutoStartCountdown(for event: MinitiAPIService.CalendarEvent, seconds: Int) {
        pendingAutoStartEvent = event
        autoStartIsWaitingForCall = false
        autoStartCountdown = seconds
        DebugLogger.shared.log(.app, "Auto-start countdown: \(event.title) in \(seconds)s")
        
        autoStartCountdownTimer?.invalidate()
        autoStartCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pendingAutoStartEvent != nil else { return }
                self.autoStartCountdown -= 1
                if self.autoStartCountdown <= 0 {
                    self.executeAutoStart()
                }
            }
        }
    }
    
    private func executeAutoStart() {
        guard let pending = pendingAutoStartEvent,
              let event = upcomingEvents.first(where: { $0.id == pending.id }),
              event.status.lowercased() != "cancelled", let end = event.endDate, end > Date(),
              canAutomaticallyStartMeeting else { cancelAutoStartCountdown(); return }
        DebugLogger.shared.log(.app, "Auto-start: starting meeting from calendar event \(event.title)")
        dismissedAutoStartEventIDs.insert(event.id)
        autoStartCountdownTimer?.invalidate()
        autoStartCountdownTimer = nil
        pendingAutoStartEvent = nil
        autoStartIsWaitingForCall = false
        autoStartCountdown = 0
        startMeetingFromEvent(event)
    }
    
    func dismissAutoStart() {
        guard let event = pendingAutoStartEvent else { return }
        dismissedAutoStartEventIDs.insert(event.id)
        DebugLogger.shared.log(.app, "Auto-start dismissed: \(event.title)")
        cancelAutoStartCountdown()
    }
    
    func cancelAutoStartCountdown() {
        autoStartCountdownTimer?.invalidate()
        autoStartCountdownTimer = nil
        pendingAutoStartEvent = nil
        autoStartIsWaitingForCall = false
        autoStartCountdown = 0
    }

    func checkSmartCalendarTransition() {
        guard smartMeetingsEnabled,
              isRecording,
              let currentMeeting else { return }

        let now = Date()
        guard let event = upcomingEvents.first(where: { candidate in
            guard candidate.id != currentMeeting.calendarEventId,
                  !candidate.isAllDay,
                  !dismissedAutoStartEventIDs.contains(candidate.id),
                  let start = candidate.startDate else { return false }
            guard candidate.status.lowercased() != "cancelled", let end = candidate.endDate, end > now else { return false }
            let snoozedUntil = smartMeetingSnoozedUntilByEventID[candidate.id]
            return (snoozedUntil == nil || snoozedUntil! <= now)
                && start.timeIntervalSince(now) <= 60
                && start.timeIntervalSince(now) >= -120
        }) else { return }

        if currentMeeting.calendarEventId == nil {
            if smartMeetingPrompt?.eventID != event.id {
                presentSmartMeetingPrompt(.init(id: "associate-calendar-" + UUID().uuidString, kind: .association,
                    title: "Is this the meeting you are recording?", message: event.title,
                    eventID: event.id, countdown: nil))
                pendingAssociationEvent = event
            }
            return
        }

        if smartMeetingPrompt?.eventID != event.id {
            let time = event.startDate?.formatted(date: .omitted, time: .shortened) ?? "soon"
            presentSmartMeetingPrompt(
                SmartMeetingPrompt(
                    id: "calendar-\(event.id)",
                    kind: .calendar,
                    title: "Next: \(event.title)",
                    message: "Starts at \(time). Is the current meeting over?",
                    eventID: event.id,
                    countdown: nil
                )
            )
        }

        // A calendar boundary and quiet audio do not prove the call ended.
        // Keep this recording until the user chooses the next meeting or call-end
        // detection completes it through the normal lifecycle.
    }

    func associateCurrentMeetingFromPrompt() {
        guard let meeting = currentMeeting, meeting.id == smartMeetingPromptRecordingID,
              let prompt = smartMeetingPrompt, prompt.kind == .association else { return }
        if let eventID = prompt.eventID {
            // The event can end or leave the upcoming feed while this prompt is open.
            // An explicit association still applies to the event the person was shown.
            guard let event = upcomingEvents.first(where: { $0.id == eventID }) ?? pendingAssociationEvent,
                  event.id == eventID, event.status.lowercased() != "cancelled" else {
                clearSmartMeetingPrompt()
                return
            }
            linkCalendarMetadata(event, to: meeting)
        }
        #if os(macOS)
        if let app = pendingAssociationApp,
           latestCallSnapshot?.activeCalls.contains(where: { $0.bundleID == app.bundleID }) == true {
            callLifecycleEngine.associateByUserChoice(app)
        }
        #endif
        clearSmartMeetingPrompt()
    }

    private func linkCalendarMetadata(_ event: MinitiAPIService.CalendarEvent, to meeting: Meeting) {
        guard meeting.id == currentMeeting?.id, meeting.calendarEventId == nil else { return }
        meeting.calendarEventId = event.id
        meeting.calendarEventTitle = event.title
        // Keep manual edits, adding calendar attendees only where no attendee metadata exists.
        if meeting.attendees.isEmpty { meeting.attendees = event.attendees.map { $0.toMeetingAttendee() } }
        // Manual title, notes, Cloud/Local and recording identity remain authoritative.
        associatingCalendarMetadata = true
        selectedCalendarEvent = event
        associatingCalendarMetadata = false
        applyLateCalendarCloudExclusion()
        if autoInferSpeakerNames, !privateModeEnabled { applyOneToOneCalendarSpeakerName(finalSegments: liveSegments) }
        dismissedAutoStartEventIDs.insert(event.id)
        cancelAutoStartCountdown()
        rescheduleMeetingReminders()
        if let context = modelContext { commit(.sessionReference, in: context) }
    }

    private func cancelSmartMeetingCountdown(keepPrompt: Bool) {
        guard keepPrompt, var prompt = smartMeetingPrompt else {
            smartMeetingPrompt = nil
            return
        }
        prompt.countdown = nil
        smartMeetingPrompt = prompt
    }

    /// True when the home-screen calendar nudge card should be visible.
    /// Conditions: calendar not connected, user hasn't permanently dismissed,
    /// and any snooze window has elapsed.
    var shouldShowCalendarNudge: Bool {
        if isGoogleCalendarConnected { return false }
        if calendarNudgeDismissedUntil > Date().timeIntervalSince1970 { return false }
        return true
    }

    /// Snooze the calendar nudge for ~30 days.
    func snoozeCalendarNudge() {
        calendarNudgeDismissedUntil = Date().addingTimeInterval(30 * 24 * 3600).timeIntervalSince1970
    }

    /// Permanently dismiss the calendar nudge (10 years).
    func dismissCalendarNudgeForever() {
        calendarNudgeDismissedUntil = Date().addingTimeInterval(10 * 365 * 24 * 3600).timeIntervalSince1970
    }

    /// Enable the integration and kick off OAuth. Used by the nudge card.
    func startCalendarConnectFromNudge() {
        googleCalendarEnabled = true
        Task { await googleConnect() }
    }

    func googleConnect() async {
        if accountConnectionsEnabled { await connectAccountIntegration(.google); return }
        guard let minitiAPIService else { return }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        do {
            let response = try await minitiAPIService.googleConnectStart(deviceId: deviceId)
            guard response.callbackScheme.lowercased() == "miniti-google" else {
                DebugLogger.shared.log(.app, "Google Calendar connect start unexpected callback scheme: \(response.callbackScheme)")
                return
            }
            guard let url = URL(string: response.authURL) else {
                DebugLogger.shared.log(.app, "Google Calendar connect start invalid auth URL")
                return
            }
            #if os(macOS)
            guard NSWorkspace.shared.open(url) else {
                DebugLogger.shared.log(.app, "Google Calendar connect browser open failed")
                return
            }
            #elseif os(iOS)
            let opened = await UIApplication.shared.open(url)
            guard opened else {
                DebugLogger.shared.log(.app, "Google Calendar connect browser open failed")
                return
            }
            #endif
        } catch {
            DebugLogger.shared.log(.app, "Google Calendar connect start failed: \(error.localizedDescription)")
        }
    }
    
    func googleDisconnect() async {
        if accountConnectionsEnabled { await changeAccountConnection(.google, id: nil); return }
        if let minitiAPIService {
            let deviceId = DeviceIdentifier.getOrCreateDeviceId()
            do {
                _ = try await minitiAPIService.googleDisconnect(deviceId: deviceId)
            } catch {
                DebugLogger.shared.log(.app, "Google Calendar disconnect failed: \(error.localizedDescription)")
            }
        }
        applyGoogleCalendarDisconnectedState()
    }

    func clearAccountCalendarCache(clearPreparation: Bool = false) {
        applyGoogleCalendarDisconnectedState()
        fetchedCalendarEvents = []
        associatingCalendarMetadata = true
        selectedCalendarEvent = nil
        associatingCalendarMetadata = false
        if clearPreparation {
            calendarPrepNotes = [:]
            UserDefaults.standard.removeObject(forKey: Self.calendarPrepNotesDefaultsKey)
        }
        pendingReminderJoinEventID = nil
        cancelAutoStartCountdown()
    }

    func applyGoogleCalendarDisconnectedState() {
        hasResolvedCalendarConnection = true
        cancelCalendarStatusRetry()
        isGoogleCalendarConnected = false
        googleCalendarEmail = nil
        upcomingEvents = []
        stopCalendarRefreshTimer()
        stopAutoStartMonitoring()
        rescheduleMeetingReminders()
    }
    
    /// Automatic CRM sends are queued, not fired: the outbox retries them after a network
    /// failure and Settings shows what is waiting or failed.
    func autoSyncToAttio(meeting: Meeting) {
        guard autoAttioSync, googleCalendarEnabled, isGoogleCalendarConnected else { return }
        guard !Self.externalAttendeeDomains(of: meeting).isEmpty else { return }
        deliveryOutbox.enqueueCRM(.attio, meetingID: meeting.id, integration: accountConnectionsEnabled ? integrationDestination(.attio) : nil)
    }

    func autoSyncToTwenty(meeting: Meeting) {
        guard autoTwentySync, googleCalendarEnabled, isGoogleCalendarConnected else { return }
        guard !Self.externalAttendeeDomains(of: meeting).isEmpty else { return }
        deliveryOutbox.enqueueCRM(.twenty, meetingID: meeting.id, integration: accountConnectionsEnabled ? integrationDestination(.twenty) : nil)
    }

    nonisolated static func externalAttendeeDomains(of meeting: Meeting) -> Set<String> {
        Set(meeting.attendees.filter { !$0.isSelf }.map(\.domain).filter { !$0.isEmpty })
    }

    /// Queue a webhook body for the outbox. Encoding failures are logged, never thrown at
    /// the save path.
    func enqueueWebhook(_ payload: WebhookService.MeetingPayload) {
        guard !webhookURL.isEmpty else { return }
        guard let meetingID = UUID(uuidString: payload.meeting.id) else { return }
        if let meeting = savedMeeting(id: meetingID), let marker = meeting.webhookCompletion {
            if marker.phase == .processing { return }
            if marker.phase == .ready {
                // Coalesce only a successful handoff. A destination decision must not
                // swallow updates or let another initial saved payload bypass its fence.
                if handOffWebhookCompletion(meeting) { return }
                guard payload.event == "meeting.updated" else { return }
            }
        }
        do {
            let body = try WebhookService.encode(payload)
            deliveryOutbox.enqueueWebhook(meetingID: meetingID, event: payload.event, body: body, destination: webhookURL)
        } catch {
            DebugLogger.shared.log(.app, "Webhook encode FAILED: \(type(of: error))", level: .warning)
        }
    }

    private func savedMeeting(id: UUID) -> Meeting? {
        // A predicate here trips Swift 6's KeyPath sendability check; the store is small.
        return fetchMeetings(.exportAll)?.first { $0.id == id }
    }

    /// Map an API error to an outbox outcome: transport and server trouble retry, anything
    /// the backend refuses for good does not.
    nonisolated static func deliveryOutcome(for error: Error, providerWriteStarted: Bool = false) -> DeliveryOutbox.Outcome {
        if let service = error as? MinitiAPIService.ServiceError {
            if providerWriteStarted, case .apiError(let code, _, _) = service, code.hasPrefix("connection_") {
                return .reject(reason: "send outcome unknown; check the CRM before sending again")
            }
            switch service {
            case .apiError(_, _, let status) where status >= 500 || status == 429:
                return .retry(reason: "connection service temporarily unavailable")
            case .apiError("connection_required", _, _):
                return .reject(reason: "choose the original connection or send manually")
            case .apiError(let code, _, _) where code.hasPrefix("connection_"):
                return .reject(reason: "connection changed; check the CRM before sending again")
            case .networkError, .rateLimited, .serverError, .invalidResponse:
                return .retry(reason: String(describing: service).split(separator: "(").first.map(String.init) ?? "service error")
            default:
                return .reject(reason: String(describing: service).split(separator: "(").first.map(String.init) ?? "service error")
            }
        }
        return DeliveryOutbox.outcome(status: nil, error: error)
    }

    private func registerDeliverySenders() {
        deliveryOutbox.register(.webhook) { [weak self] item in
            guard let self else { return .reject(reason: "app gone") }
            guard let body = item.body, item.destination != nil else { return .reject(reason: "missing body") }
            // The destination may have changed since the item was queued; a cleared URL
            // means the person no longer wants webhooks.
            let current = self.webhookURL
            if current.isEmpty { return .reject(reason: "webhook removed") }
            if self.isMeetingDeleted(item.meetingID) { return .reject(reason: "meeting deleted") }
            return await WebhookService.deliver(body: body, to: current, deliveryID: item.id, attempt: item.attempts + 1, event: item.event)
        }
        deliveryOutbox.register(.attio) { [weak self] item in
            guard let self else { return .reject(reason: "app gone") }
            return await self.sendCRM(.attio, item: item)
        }
        deliveryOutbox.register(.twenty) { [weak self] item in
            guard let self else { return .reject(reason: "app gone") }
            return await self.sendCRM(.twenty, item: item)
        }
    }

    private func sendCRM(_ kind: DeliveryOutbox.Kind, item: DeliveryOutbox.Item) async -> DeliveryOutbox.Outcome {
        let meetingID = item.meetingID
        let provider: AccountIntegrationProvider = kind == .attio ? .attio : .twenty
        if clientAuthManager.status.accountID == nil, case .unreadable = clientAuthManager.credentialState {
            return .retry(reason: "account credentials temporarily unavailable")
        }
        if accountConnectionsEnabled && item.integration == nil { return .reject(reason: "connection needs review; send manually") }
        if let destination = item.integration, destination.accountID != clientAuthManager.status.accountID {
            return .reject(reason: "account changed; send manually")
        }
        if accountConnectionsEnabled || item.integration != nil,
           accountConnectionStates[provider]?.list == nil || accountConnectionStates[provider]?.loading == true {
            await refreshAccountConnections(provider, requireAccountOwned: true)
        }
        let scope: IntegrationRequestScope
        do { scope = try integrationScope(provider, destination: item.integration) }
        catch { return Self.deliveryOutcome(for: error) }
        return await IntegrationRequestScope.$current.withValue(scope) { await sendCRMToCapturedConnection(kind, meetingID: meetingID) }
    }

    private func sendCRMToCapturedConnection(_ kind: DeliveryOutbox.Kind, meetingID: UUID) async -> DeliveryOutbox.Outcome {
        guard let service = minitiAPIService else { return .retry(reason: "service unavailable") }
        guard let meeting = savedMeeting(id: meetingID) else { return .reject(reason: "meeting not found") }
        if accountConnectionsEnabled, let owner = meeting.cloudAccountID, owner != clientAuthManager.status.accountID {
            return .reject(reason: "meeting belongs to another account; send manually")
        }
        let domains = Self.externalAttendeeDomains(of: meeting)
        guard !domains.isEmpty else { return .skip(reason: "no external attendees") }
        let payload = AttioMeetingPayload.from(meeting: meeting)
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        var providerWriteStarted = false
        do {
            var matches: [MinitiAPIService.AttioSearchRecord] = []
            for domain in domains {
                let results = kind == .attio
                    ? try await service.attioSearch(deviceId: deviceId, query: domain, objects: ["companies", "people"])
                    : try await service.twentySearch(deviceId: deviceId, query: domain, objects: ["companies"])
                matches.append(contentsOf: results)
            }
            let unique = Dictionary(grouping: matches, by: { "\($0.objectSlug):\($0.idPayload.recordID)" }).compactMap(\.value.first)
            guard unique.count == 1, let match = unique.first else {
                DebugLogger.shared.log(.app, "Auto \(kind.label) sync: \(unique.count) matches for domains \(domains) — skipping (need exactly 1)")
                return .skip(reason: "\(unique.count) matches, need exactly 1")
            }
            guard savedMeeting(id: meetingID) != nil, !isMeetingDeleted(meetingID) else { return .skip(reason: "meeting changed") }
            providerWriteStarted = true
            if kind == .attio {
                _ = try await service.attioSendMeeting(
                    deviceId: deviceId, meetingPayload: payload, targetObject: match.objectSlug,
                    targetRecordID: match.idPayload.recordID, createTasksFromActionItems: false
                )
            } else {
                _ = try await service.twentySendMeeting(
                    deviceId: deviceId, meetingPayload: payload, targetObject: match.objectSlug,
                    targetRecordID: match.idPayload.recordID, createTasksFromActionItems: false
                )
            }
            DebugLogger.shared.log(.app, "Auto \(kind.label) sync: sent to \(match.objectSlug) \(match.recordText)")
            return .delivered
        } catch {
            DebugLogger.shared.log(.app, "Auto \(kind.label) sync failed: \(error.localizedDescription)")
            return Self.deliveryOutcome(for: error, providerWriteStarted: providerWriteStarted)
        }
    }
    
    func handleGoogleOAuthCallback(_ url: URL) async {
        guard let payload = Self.parseGoogleOAuthCallback(url) else {
            DebugLogger.shared.log(.app, "Ignoring invalid Google Calendar OAuth callback: \(url.absoluteString)")
            return
        }
        
        if payload.status == "success" {
            if accountConnectionsEnabled { await refreshAccountConnections(.google) }
            DebugLogger.shared.log(.app, "Google Calendar OAuth success")
            try? await Task.sleep(nanoseconds: 500_000_000)
            await refreshGoogleCalendarStatus()
            if !isGoogleCalendarConnected {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await refreshGoogleCalendarStatus()
            }
            startCalendarRefreshTimer()
            startAutoStartMonitoring()
        } else {
            DebugLogger.shared.log(.app, "Google Calendar OAuth failed: \(payload.message ?? "unknown")")
        }
    }

    nonisolated static func parseGoogleOAuthCallback(_ url: URL) -> GoogleOAuthCallbackPayload? {
        guard url.scheme?.lowercased() == "miniti-google" else { return nil }
        guard url.host?.lowercased() == "oauth-callback" else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let status = components.queryItems?.first(where: { $0.name == "status" })?.value
        let message = components.queryItems?.first(where: { $0.name == "message" })?.value
        return GoogleOAuthCallbackPayload(status: status, message: message)
    }
    
    // MARK: - Managed Mode Usage
    
    /// Fetch latest usage info from backend. Call on launch, mode switch, and after sessions.
    func refreshUsage() async {
        guard !ScreenshotMode.isActive else { return }
        if appMode == .managed {
            guard await ensureManagedEnrollment(trigger: "usage") else {
                isLoadingUsage = false
                return
            }
        }
        guard appMode == .managed, let minitiAPIService else { return }
        
        isLoadingUsage = true
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        
        // The answer describes the account that asked. If the device changed account or
        // credential while it was in flight, its cloud switch must not be applied to the new one.
        let askedAccount = cloudAccountID
        let askedGeneration = clientAuthManager.credentialGeneration
        // Nothing from the answer is published before this check: a previous account's plan
        // must not open or close this account's sync, and its "disabled" must not stick here.
        let stillAsked = { [self] in
            cloudAccountID == askedAccount && clientAuthManager.credentialGeneration == askedGeneration
        }
        do {
            let answer = try await minitiAPIService.checkUsage(deviceId: deviceId)
            if stillAsked() {
                usageInfo = answer
                isDeviceDisabled = false
                scheduleCompEndRefresh()
                applyAccountCloudFlag()
            } else {
                DebugLogger.shared.log(.app, "Usage answer for a previous account ignored")
            }
        } catch MinitiAPIService.ServiceError.deviceDisabled {
            if stillAsked() {
                isDeviceDisabled = true
                DebugLogger.shared.log(.app, "Device disabled in managed mode")
            }
        } catch {
            DebugLogger.shared.log(.app, "Usage check FAILED: \(error.localizedDescription)")
        }
        
        isLoadingUsage = false
    }
    
    /// Retry any managed session-end reports that were queued due transient failures.
    func retryPendingSessionEndReports() async {
        await flushPendingSessionEndReports(trigger: "manual retry")
    }

    /// Meters a prerecorded (Apple Watch) transcription against the managed account. Uses the
    /// same report-or-queue path as a live session, so a failed report is retried on activate.
    @discardableResult
    func reportPrerecordedSessionEnd(sessionId: String, durationMinutes: Double, accountID: String?) async -> Bool {
        let report = PendingSessionEndReport(
            deviceId: DeviceIdentifier.getOrCreateDeviceId(),
            sessionId: sessionId,
            durationMinutes: max(0, durationMinutes), accountID: accountID, accountingVersion: 1
        )
        return await reportManagedSessionEnd(report, trigger: "watch import")
    }
    
    // MARK: - Subscription
    
    /// Start upgrade flow: StoreKit purchase on iOS, Polar checkout on macOS.
    func openSubscribePage() async {
        #if os(iOS)
        _ = await purchaseProSubscription()
        #else
        guard let minitiAPIService else { return }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        do {
            let url = try await minitiAPIService.getSubscribeURL(deviceId: deviceId)
            NSWorkspace.shared.open(url)
        } catch {
            DebugLogger.shared.log(.app, "Subscribe URL FAILED: \(error.localizedDescription)")
        }
        #endif
    }
    
    /// Open subscription management: Apple subscriptions on iOS, Polar portal on macOS.
    func openManageSubscriptionPage() async {
        #if os(iOS)
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            await UIApplication.shared.open(url)
        }
        #else
        guard let minitiAPIService else { return }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        do {
            let url = try await minitiAPIService.getPortalURL(deviceId: deviceId)
            NSWorkspace.shared.open(url)
        } catch {
            DebugLogger.shared.log(.app, "Portal URL FAILED: \(error.localizedDescription)")
        }
        #endif
    }
    
    #if os(iOS)
    /// Purchase the App Store Pro monthly subscription. True only when the usage answer that
    /// follows the server's processing says Pro.
    func purchaseProSubscription() async -> Bool {
        guard let storeKitService else { return false }
        let purchased = await storeKitService.purchaseProMonthly()
        guard purchased else { return false }
        return await syncAppleEntitlementToBackend()
    }
    
    /// Restore App Store purchases on this device.
    func restoreAppStorePurchases() async -> Bool {
        guard let storeKitService else { return false }
        let restored = await storeKitService.restorePurchases()
        guard restored else { return false }
        return await syncAppleEntitlementToBackend()
    }
    
    /// A purchase or restore the person asked for: send the current App Store entitlement and
    /// say whether this account is Pro afterwards.
    private func syncAppleEntitlementToBackend() async -> Bool {
        guard let storeKitService, minitiAPIService != nil else { return false }
        let signedJWS: String?
        if let cachedJWS = storeKitService.lastVerifiedTransactionJWS {
            signedJWS = cachedJWS
        } else {
            signedJWS = await storeKitService.activeProTransactionJWS()
        }
        
        guard let signedJWS else {
            storeKitService.purchaseErrorMessage = "No active App Store subscription found."
            return false
        }
        
        switch await syncAppleEntitlementToBackend(signedTransaction: signedJWS) {
        case .processed where isPro:
            return true
        case .ownedElsewhere:
            // `SubscriptionElsewhereCard` says what happened and what to do.
            storeKitService.purchaseErrorMessage = nil
            return false
        default:
            // Refused, unreachable, not signed in, or processed without Pro in the usage
            // answer: never reported as an active subscription.
            storeKitService.purchaseErrorMessage = AppleEntitlementSync.failedText
            return false
        }
    }

    /// The App Store reported this signed transaction (a purchase, a renewal, a revocation or
    /// the entitlement read at launch): send it to `/api/apple/verify` for the account signed
    /// in now. Three attempts at growing intervals. The same signed text for the same sign-in
    /// is not sent twice at once; the second caller waits for the first. Nil when nothing was
    /// sent (not signed in) or the answer belonged to a sign-in that has since changed.
    ///
    /// `processed` means only that the server processed it. Pro is what the usage answer says.
    @discardableResult
    func syncAppleEntitlementToBackend(signedTransaction: String) async -> AppleEntitlementSync.State? {
        guard !ScreenshotMode.isActive, let minitiAPIService, clientAuthManager.isEnrolled,
              let accountID = clientAuthManager.status.accountID else { return nil }
        let work = AppleEntitlementSync.Work(
            signedTransaction: signedTransaction,
            accountID: accountID,
            signInGeneration: clientAuthManager.credentialGeneration
        )
        if let running = appleVerifyTasks[work] { return await running.value }
        guard appleEntitlementSync.begin(work) else { return nil }
        let task = Task { @MainActor [weak self] () -> AppleEntitlementSync.State? in
            guard let self else { return nil }
            return await self.runAppleVerify(work, api: minitiAPIService)
        }
        appleVerifyTasks[work] = task
        return await task.value
    }

    private func appleWorkIsCurrent(_ work: AppleEntitlementSync.Work) -> Bool {
        clientAuthManager.status.accountID == work.accountID
            && clientAuthManager.credentialGeneration == work.signInGeneration
    }

    private func runAppleVerify(_ work: AppleEntitlementSync.Work, api: MinitiAPIService) async -> AppleEntitlementSync.State? {
        // Confirming lasts 30 seconds at most, however slow signing in or the network is.
        let limit = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AppleEntitlementSync.confirmingLimit * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.appleEntitlementSync.expire(work)
        }
        defer { limit.cancel() }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        var result = await AppleEntitlementSync.run(
            attempt: { _ in
                do {
                    try await api.verifyAppleSubscription(
                        deviceId: deviceId,
                        signedTransactionJWS: work.signedTransaction,
                        expectedOwner: (account: work.accountID, generation: work.signInGeneration),
                        timeoutInterval: AppleEntitlementSync.attemptTimeout
                    )
                    return .success
                } catch MinitiAPIService.ServiceError.apiError(let code, _, let status) {
                    return .refused(status: status, code: code)
                } catch {
                    DebugLogger.shared.log(.app, "Apple verify FAILED: \(error.localizedDescription)")
                    return .unreachable
                }
            },
            pause: appleVerifyPause,
            isCurrent: { [weak self] in self?.appleWorkIsCurrent(work) ?? false },
            hasExpired: { [weak self] in self?.appleEntitlementSync.expired.contains(work) ?? true }
        )
        // The plan is read before the state leaves confirming, so "processed" never shows an
        // older usage answer.
        if result == .processed, appleWorkIsCurrent(work) {
            await refreshUsage()
        }
        if !appleWorkIsCurrent(work) { result = nil }
        appleVerifyTasks[work] = nil
        let applied = appleEntitlementSync.finish(
            work, with: result,
            currentAccountID: clientAuthManager.status.accountID,
            currentSignInGeneration: clientAuthManager.credentialGeneration
        )
        guard applied, let result else {
            DebugLogger.shared.log(.app, "Apple verify answer for a previous account ignored")
            return nil
        }
        DebugLogger.shared.log(.app, "Apple verify finished: \(result)")
        return result
    }

    /// The account or its credential changed: what was known about the App Store subscription
    /// described the previous sign-in. Forget it, and if StoreKit holds a subscription, read
    /// it again so it is sent for the account signed in now.
    private func noteAppleSignIn() {
        let signIn = AppleEntitlementSync.SignIn(
            accountID: clientAuthManager.status.accountID,
            generation: clientAuthManager.credentialGeneration
        )
        guard signIn != appleSignInSeen else { return }
        appleSignInSeen = signIn
        for (work, task) in appleVerifyTasks where work.accountID != signIn.accountID || work.signInGeneration != signIn.generation {
            task.cancel()
            appleVerifyTasks[work] = nil
        }
        appleEntitlementSync.signInChanged(accountID: signIn.accountID, signInGeneration: signIn.generation)
        guard hasActiveAppStoreSubscription, signIn.accountID != nil, clientAuthManager.isEnrolled,
              let storeKitService else { return }
        Task { await storeKitService.refreshEntitlementStatus() }
    }

    /// What Settings and first setup show about an App Store subscription the server has not
    /// credited to this account. Nothing once the server says Pro.
    var appleEntitlementNotice: AppleEntitlementSync.Notice {
        AppleEntitlementSync.notice(state: appleEntitlementSync.state, serverSaysPro: isPro)
    }

    /// The line under a purchase button after a purchase or restore that did not end in Pro.
    /// Where the plan section's notice is on screen (`noticeIsVisible`), nil when that notice
    /// already says it: the card, or the same failure text.
    func appStorePurchaseFailureMessage(fallback: String, noticeIsVisible: Bool = true) -> String? {
        let message = storeKitService?.purchaseErrorMessage
        let notice = noticeIsVisible ? appleEntitlementNotice : .none
        switch appleEntitlementSync.state {
        case .ownedElsewhere:
            // The card is on screen unless the server already says Pro; then its title is
            // the answer to the purchase or restore just tried.
            return notice == .ownedElsewhere ? nil : SubscriptionElsewhereCard.title
        case .failed where notice == .failed && message == AppleEntitlementSync.failedText:
            return nil
        default:
            return message ?? fallback
        }
    }
    #endif
    
    /// Restore a subscription using a Polar license key.
    // MARK: - Device-bound authorization (managed account)

    @Published var accountDataPolicyRefusal: AccountDataPolicy?
    @Published var accountPolicyReviewRequired = false
    @Published var needsManagedAccessChoice = false
    @Published var managedAccessIssue: String?
    @Published var enrollmentRetryAt: Date?

    @discardableResult
    func continueWithoutSigningIn(resetUnreadable: Bool = false, meetingChoice: AccountMeetingChoice? = nil) async -> Bool {
        let acknowledgement: AccountChangeAcknowledgement?
        do {
            guard meetingChoice?.selectedIDs.isEmpty != false else { throw CloudSyncError.unavailable }
            acknowledgement = try await prepareAccountMeetingChange(meetingChoice, targetHash: "create")
        } catch {
            consumeAccountPolicyRefusal(error)
            managedEnrollmentError = Self.accountChangeFailure(error)
            return false
        }
        if resetUnreadable {
            guard meetingOwnership.checkpointDeparture() else {
                managedEnrollmentError = "Your local account state could not be saved. Try again before changing accounts."
                return false
            }
            guard clientAuthManager.canResetUnreadableCredentialByChoice else { return false }
            clientAuthManager.resetUnreadableCredentialByChoice()
        } else { clientAuthManager.chooseAnonymousAccess() }
        appMode = .managed
        refreshClientAuthStatus()
        return await ensureManagedEnrollment(trigger: "explicit choice", acknowledgement: acknowledgement)
    }

    var canContinueSetupOffline: Bool {
        !clientAuthManager.isEnrolled && !isEnrollingManagedDevice && managedEnrollmentError != nil &&
        managedAccessIssue == nil && ["continue", "continueAfterReset"].contains(clientAuthManager.accessChoiceReason ?? "")
    }

    func retryManagedAccess() async {
        if clientAuthManager.accessChoiceReason == "deviceAlreadyEnrolled" {
            // Retry the same ID, never rotate it implicitly.
            clientAuthManager.chooseAnonymousAccess()
        }
        if await ensureManagedEnrollment(trigger: "settings") {
            refreshClientAuthStatus()
            await refreshUsage()
        }
    }

    func renameManagedDevice(_ device: ClientAuthDevice, label: String?) async -> Bool {
        let generation = clientAuthManager.credentialGeneration
        do {
            try await clientAuthManager.renameDevice(installationID: device.installationID, label: label)
            guard clientAuthManager.credentialGeneration == generation else { return false }
            await loadManagedDevices()
            return true
        } catch {
            if clientAuthManager.credentialGeneration == generation { managedDevicesError = error.localizedDescription }
            return false
        }
    }

    func refreshClientAuthStatus() {
        clientAuthManager.rereadUnreadableCredential()
        needsManagedAccessChoice = clientAuthManager.accessChoiceRequired
        managedAccessIssue = (clientAuthManager.credentialState == .keyUnusable ? ClientAuthError.keyUnusable.errorDescription : nil)
            ?? clientAuthManager.unreadableCredentialMessage
            ?? (clientAuthManager.accessChoiceReason == "deviceAlreadyEnrolled" ? "This device already belongs to an account. Sign in to restore it, or set up this device again." : nil)
        enrollmentRetryAt = enrollmentCoordinator.deferredUntil
        let status = clientAuthManager.status
        clientAuthStatus = status
        reconcileIntegrationIdentity()
        _ = meetingOwnership.observe(account: status.accountID)
        refreshMeetingOwnership()
        let previousFolderOwner = meetingFolders.owner
        meetingFolders.selectOwner(appMode == .managed ? status.accountID : nil)
        if meetingFolders.owner != previousFolderOwner {
            folderFilterID = nil; showUnfiledMeetings = false; folderUndo = []
        }
        noteAccountIdentity(status.accountID)
        // A replaced or cleared credential, even for the same account, takes the authority of
        // any cloud pass in flight (R3).
        let credentialGeneration = clientAuthManager.credentialGeneration
        if credentialGeneration != lastSeenCredentialGeneration {
            purchaseReturn.cancelForIdentityChange()
            lastSeenCredentialGeneration = credentialGeneration
            cloudSync.invalidatePasses(reason: "credential changed")
        }
        #if os(iOS)
        noteAppleSignIn()
        #endif
        refreshAccessCard()
    }

    /// Screenshot mode: derive the card from the faked status rather than the Keychain.
    func refreshClientAuthStatusForScreenshots() {
        accountEmailState = .loaded(AccountEmail())
        showAccessCard = clientAuthStatus.isEnrolled && !clientAuthStatus.recoveryKeyAcknowledged
    }

    /// The enrolled account changed (or went away): the email state belongs to the old one.
    private func noteAccountIdentity(_ accountID: String?) {
        guard accountID != accountEmailAnchorID else { return }
        DiagnosticTimeline.shared.record(.accountChanged)
        purchaseReturn.cancelForIdentityChange()
        diagnosticsQueue.setOwner(accountID)
        accountEmailAnchorID = accountID
        meetingCloudFeedback = nil
        accountGeneration += 1
        accountEmailSequence += 1
        cloudSync.invalidatePasses(reason: "account changed")
        accountEmailLastLoaded = nil
        accountEmailState = .loading
        if accountID != nil, appMode == .managed {
            Task { @MainActor [weak self] in await self?.refreshAccountEmail(reason: "account changed", force: true) }
        }
    }

    /// Recompute the Home card from the current status, email state and saved meetings. The
    /// cheap conditions go first; the one-row fetch runs only when everything else says yes.
    /// Called on auth and email changes, on dismissal, and after a successful commit (F6).
    func refreshAccessCard() {
        let status = clientAuthStatus
        guard let accountID = status.accountID, status.isEnrolled, !status.recoveryKeyAcknowledged,
              case .loaded(let email) = accountEmailState, !email.isProtected,
              !UserDefaults.standard.bool(forKey: Self.accessCardDismissedKey(accountID: accountID)) else {
            if showAccessCard { showAccessCard = false }
            return
        }
        let visible = Self.accessCardVisible(
            enrolled: true,
            emailState: accountEmailState,
            hasSavedMeeting: hasSavedMeetingOnThisInstallation,
            recoveryKeyAcknowledged: false,
            dismissed: false
        )
        if showAccessCard != visible { showAccessCard = visible }
    }

    /// Try again after a temporary key failure: a local signing probe with the existing
    /// credential, then the status refresh (F3). Never enrols, replaces, rotates or re-binds.
    @discardableResult
    func retrySigning() -> Bool {
        let ok = clientAuthManager.retrySigningProbe()
        refreshClientAuthStatus()
        return ok
    }

    static func accessCardDismissedKey(accountID: String) -> String { "accessCard.dismissed.\(accountID)" }

    /// One finished meeting on this installation is enough; the first launch stays quiet.
    private var hasSavedMeetingOnThisInstallation: Bool {
        var descriptor = FetchDescriptor<Meeting>(predicate: #Predicate { $0.endTime != nil })
        descriptor.fetchLimit = 1
        return !(cloudFetchMeetings(descriptor) ?? []).isEmpty
    }

    /// Make sure this installation holds device-bound credentials before a managed request.
    /// Existing installations migrate silently (their device record predates the backend
    /// cutoff); anything else gets a fresh anonymous account. Failures are retried on the
    /// next managed action rather than surfaced as a gate, since managed features need the
    /// network anyway. Concurrent callers share one attempt.
    /// Unit tests construct `AppState` inside the app host; they must never enroll a real
    /// device or create accounts on the production backend.
    #if MINITI_TEST_HOST
    nonisolated static let isRunningUnderXCTest = true
    #else
    nonisolated static let isRunningUnderXCTest: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestSessionIdentifier"] != nil
        || NSClassFromString("XCTestCase") != nil
    #endif

    #if MINITI_TEST_HOST
    var managedEnrollmentTestResult: Bool?
    #endif

    @discardableResult
    func ensureManagedEnrollment(trigger: String, acknowledgement: AccountChangeAcknowledgement? = nil) async -> Bool {
        #if MINITI_TEST_HOST
        if let managedEnrollmentTestResult { return managedEnrollmentTestResult }
        #endif
        guard !ScreenshotMode.isActive else { return true }
        guard !Self.isRunningUnderXCTest || AccountUITestHarness.isActive else { return false }
        guard appMode == .managed else { return false }
        return await enrollmentCoordinator.ensure(trigger: trigger, acknowledgement: acknowledgement)
    }

    /// Display metadata; a Mac computer name may identify its owner. Never log it.
    nonisolated static var managedDeviceLabel: String {
        #if os(iOS)
        return "iPhone or iPad"
        #else
        // Read the configured local name without NSHost name resolution. This runs
        // on existing token exchanges as well as enrollment; no name is cached.
        if let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return "Mac"
        #endif
    }

    @Published var accountTransitionInFlight = false

    /// Keep metering on its original account until Stop has been acknowledged. This also
    /// excludes a new recording while an asynchronous account move is awaiting the server.
    func beginManagedAccountTransition(allowCredentialRepair: Bool = false, allowTemporaryCredentialRepair: Bool = true) async -> Bool {
        guard !accountTransitionInFlight else { return false }
        guard !isRecording, !isStartingMeeting, !isResumingRecording, !managedStartInFlight, !isFinalizingMeeting else {
            managedEnrollmentError = "Stop the recording and wait for it to finish before changing accounts."
            return false
        }
        #if os(iOS)
        let watchImports = WatchImportService.shared
        guard !watchImports.isRunning else {
            managedEnrollmentError = "Wait for the current Watch import to finish before changing accounts. Its audio is saved on this phone."
            return false
        }
        #endif
        accountTransitionInFlight = true
        await flushPendingSessionEndReports(trigger: "account change", ignoringBackoff: true)
        let owner = clientAuthManager.status.accountID
        // Restoring a failed credential must remain reachable: delivery needs that repair.
        // Reports keep their original owner and cannot be charged to the new account.
        let status = clientAuthManager.status
        let repairingCredential = allowCredentialRepair && (status.keyUnusable || status.keyPermanentlyUnavailable ||
            (allowTemporaryCredentialRepair && clientAuthManager.keyNeedsReauthentication))
        guard managedSessionJournal.active == nil,
              repairingCredential || !managedSessionJournal.pending.contains(where: { $0.accountID == owner }) else {
            accountTransitionInFlight = false
            #if os(macOS)
            let unlockInstruction = "Unlock your keychain"
            #else
            let unlockInstruction = "Unlock your device"
            #endif
            managedEnrollmentError = clientAuthManager.keyNeedsReauthentication || status.keyUnusable || status.keyPermanentlyUnavailable
                ? "miniti needs access to your saved account to send recording usage. \(unlockInstruction) or use Sign in again. Stay on this account until usage is saved."
                : "miniti is saving your recording usage. Stay on this account and try again when you are online."
            return false
        }
        return true
    }

    /// Attach this installation to an existing account with its recovery key.
    func restoreManagedAccount(recoveryKey: String, meetingChoice: AccountMeetingChoice? = nil) async -> Bool {
        guard !ScreenshotMode.isActive else { return true }
        guard await beginManagedAccountTransition(allowCredentialRepair: true) else { return false }
        defer { accountTransitionInFlight = false }
        managedEnrollmentError = nil
        isEnrollingManagedDevice = true
        defer { isEnrollingManagedDevice = false }
        let manager = clientAuthManager
        let keyWasUnusable = manager.credentialState == .keyUnusable
        // The account the cloud bookkeeping belongs to right now. A restore that lands on a
        // different account (a revoked installation restored with another account's key)
        // must not carry this account's revisions, fingerprints and pending deletions over:
        // a deletion queued here could remove the other account's copy of a meeting that
        // shares the id (review 2026-10-26). Same-account repair keeps the bookkeeping.
        let accountBefore = cloudAccountID ?? manager.status.accountID
        var acknowledgement: AccountChangeAcknowledgement?
        let sourceAccount = clientAuthManager.status.accountID
        do {
            let sameAccount = ClientAuthCrypto.parseRecoveryKey(recoveryKey) == clientAuthManager.revealRecoveryKey().flatMap(ClientAuthCrypto.parseRecoveryKey)
            if meetingChoice != nil || accountPolicyReviewRequired || (!sameAccount && !clientAuthManager.keyNeedsReauthentication) {
                acknowledgement = try await prepareAccountMeetingChange(meetingChoice, targetHash: Self.accountTransferTarget(ClientAuthCrypto.parseRecoveryKey(recoveryKey) ?? recoveryKey))
            }
            if manager.keyNeedsReauthentication {
                // The stored key failed: a fresh key proves the typed recovery key; the old
                // credential stays until the server accepts it (review 2026-10-26).
                try await manager.reauthenticate(recoveryKeyInput: recoveryKey, label: Self.managedDeviceLabel, acknowledgement: acknowledgement)
            } else if manager.isEnrolled && cloudOwnershipActive {
                _ = try await manager.attachToAccount(recoveryKeyInput: recoveryKey, acknowledgement: acknowledgement)
            } else {
                if manager.isEnrolled { try await manager.signOut() }
                manager.discardDraft()
                try await manager.restoreAccount(recoveryKeyInput: recoveryKey, label: Self.managedDeviceLabel, acknowledgement: acknowledgement)
            }
            if manager.status.accountID != accountBefore || acknowledgement != nil { try finishAccountMeetingChange(acknowledgement) }
            refreshClientAuthStatus()
            if appMode == .managed { await refreshUsage() }
            return true
        } catch ClientAuthError.deviceAlreadyEnrolled where keyWasUnusable {
            managedEnrollmentError = Self.recoveryBelongsElsewhereMessage
            refreshClientAuthStatus()
            return false
        } catch {
            if await recoverAccountMeetingChange(acknowledgement, source: sourceAccount, error: error) { return true }
            consumeAccountPolicyRefusal(error)
            managedEnrollmentError = Self.accountChangeFailure(error)
            refreshClientAuthStatus()
            return false
        }
    }

    /// Move this enrolled device to another account with that account's recovery key.
    /// Unlike restore this never signs the device out: usage, integrations, and the device
    /// id are untouched, and a Pro plan on the destination account applies here at once.
    func attachManagedDevice(recoveryKey: String, meetingChoice: AccountMeetingChoice? = nil) async -> Bool {
        guard !ScreenshotMode.isActive else { return true }
        guard await beginManagedAccountTransition(allowCredentialRepair: true) else { return false }
        defer { accountTransitionInFlight = false }
        managedEnrollmentError = nil
        let keyHadFailed = clientAuthManager.keyNeedsReauthentication
        var acknowledgement: AccountChangeAcknowledgement?
        let sourceAccount = clientAuthManager.status.accountID
        do {
            let sameAccount = ClientAuthCrypto.parseRecoveryKey(recoveryKey) == clientAuthManager.revealRecoveryKey().flatMap(ClientAuthCrypto.parseRecoveryKey)
            if meetingChoice != nil || accountPolicyReviewRequired || (!sameAccount && !clientAuthManager.keyNeedsReauthentication) {
                acknowledgement = try await prepareAccountMeetingChange(meetingChoice, targetHash: Self.accountTransferTarget(ClientAuthCrypto.parseRecoveryKey(recoveryKey) ?? recoveryKey))
            }
            if keyHadFailed {
                // The enrolled Settings screen opens this sheet in move mode; after a key failure
                // attach would sign with the key that just failed. Prove the typed key with a
                // fresh one instead; the server re-binds the same account or refuses another
                // (review 2026-10-26).
                try await clientAuthManager.reauthenticate(recoveryKeyInput: recoveryKey, label: Self.managedDeviceLabel, acknowledgement: acknowledgement)
            } else if !clientAuthManager.isEnrolled {
                try await clientAuthManager.restoreAccount(recoveryKeyInput: recoveryKey, label: Self.managedDeviceLabel, acknowledgement: acknowledgement)
            } else {
                _ = try await clientAuthManager.attachToAccount(recoveryKeyInput: recoveryKey, acknowledgement: acknowledgement)
            }
            try finishAccountMeetingChange(acknowledgement)
            refreshClientAuthStatus()
            await loadManagedDevices()
            if appMode == .managed { await refreshUsage() }
            return true
        } catch ClientAuthError.deviceAlreadyEnrolled where keyHadFailed {
            managedEnrollmentError = Self.recoveryBelongsElsewhereMessage
            refreshClientAuthStatus()
            return false
        } catch {
            if await recoverAccountMeetingChange(acknowledgement, source: sourceAccount, error: error) { return true }
            consumeAccountPolicyRefusal(error)
            managedEnrollmentError = Self.accountChangeFailure(error)
            refreshClientAuthStatus()
            return false
        }
    }

    /// Pro on this device because another device on the account holds the subscription.
    var isProViaAccount: Bool { usageInfo?.isProViaAccount ?? false }

    /// Complimentary Pro (3.10.0): miniti's own grant of Pro, while that grant is what makes
    /// this device Pro and has not reached its end. It follows the server on every platform.
    var compPro: CompProStatus? {
        guard let comp = lastAnsweredCompPro, !comp.hasEnded() else { return nil }
        return comp
    }

    /// A grant whose end has passed while the last usage answer still described it. The
    /// plan shows as free, with the upgrade path, until the next answer arrives.
    var endedCompPro: CompProStatus? {
        guard let comp = lastAnsweredCompPro, comp.hasEnded() else { return nil }
        return comp
    }

    private var lastAnsweredCompPro: CompProStatus? {
        usageInfo?.compPro
    }

    /// What Settings shows as the plan. Pro, except for a complimentary grant whose end has
    /// passed: the server will say free at the next answer, and the reader must not be left
    /// without a way to upgrade while that answer is missing.
    var planShowsPro: Bool { isPro && endedCompPro == nil }

    /// Read the plan again when a complimentary grant reaches its end, so Settings left open
    /// past that moment does not keep showing it. One timer per end date; if the read fails
    /// it is tried again a few times.
    func scheduleCompEndRefresh() {
        let until = usageInfo?.compPro?.until
        guard until != compEndRefreshDate else { return }
        compEndRefreshDate = until
        compEndRefreshTask?.cancel()
        compEndRefreshTask = nil
        guard let until else { return }
        compEndRefreshTask = Task { [weak self] in
            // Sleep in steps of at most a day: one long sleep cannot be relied on.
            while until.timeIntervalSinceNow > 0 {
                let step = min(until.timeIntervalSinceNow, 86_400)
                try? await Task.sleep(nanoseconds: UInt64(max(step, 0.05) * 1_000_000_000))
                if Task.isCancelled { return }
            }
            for delay in Self.compEndRefreshDelays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                // Views that show the grant read the clock when they draw; ask them to draw again.
                self.objectWillChange.send()
                await self.refreshUsage()
                // A new answer either drops the grant or carries a new end date.
                if self.usageInfo?.compPro?.until != until { return }
            }
        }
    }

    /// Seconds before each plan read at a grant's end: at once, then spaced out.
    nonisolated static let compEndRefreshDelays: [TimeInterval] = [1, 30, 120, 600, 3600]

    func revealRecoveryKey() -> String? {
        clientAuthManager.revealRecoveryKey()
    }

    /// The person confirmed the key is saved (or chose to stop being reminded).
    func acknowledgeRecoveryKey() {
        clientAuthManager.markRecoveryKeyAcknowledged()
        refreshClientAuthStatus()
    }

    /// Not now on the Home card: dismissed for this account on this installation, for good.
    func dismissAccessCard() {
        if let accountID = clientAuthStatus.accountID {
            UserDefaults.standard.set(true, forKey: Self.accessCardDismissedKey(accountID: accountID))
        }
        refreshAccessCard()
    }

    func rotateManagedRecoveryKey() async -> String? {
        do {
            let key = try await clientAuthManager.rotateRecoveryKey()
            refreshClientAuthStatus()
            return key
        } catch {
            managedEnrollmentError = Self.accountChangeFailure(error)
            refreshClientAuthStatus()
            return nil
        }
    }

    func loadManagedDevices() async {
        guard clientAuthStatus.isEnrolled, !ScreenshotMode.isActive else { return }
        do {
            let list = try await clientAuthManager.listDevices()
            managedDevices = list.devices
            managedDevicesError = nil
        } catch {
            managedDevicesError = error.localizedDescription
            refreshClientAuthStatus()
        }
    }

    func removeManagedDevice(installationID: String) async -> Bool {
        // The row for this device is the same action as Sign out below: it must work with a
        // key that cannot sign, through the local-clear fallback (review 2026-10-27).
        if clientAuthManager.isCurrentDevice(installationID) {
            return await signOutManagedDevice()
        }
        do {
            try await clientAuthManager.removeDevice(installationID: installationID)
            refreshClientAuthStatus()
            if clientAuthStatus.isEnrolled { await loadManagedDevices() } else { managedDevices = [] }
            return true
        } catch {
            managedDevicesError = error.localizedDescription
            refreshClientAuthStatus()
            return false
        }
    }

    /// Sign this device out. With a usable key the server revoke must succeed; a connection
    /// failure keeps the device signed in and says so, never reporting success while the
    /// credential remains (review 2026-10-27). A key that cannot sign clears locally.
    @discardableResult
    func signOutManagedDevice() async -> Bool {
        guard await beginManagedAccountTransition(allowCredentialRepair: true, allowTemporaryCredentialRepair: false) else {
            managedDevicesError = managedEnrollmentError
            return false
        }
        defer { accountTransitionInFlight = false }
        let cleared: Bool
        do {
            if modelContext != nil, !meetingOwnership.checkpointDeparture() { throw CloudSyncError.unavailable }
            cleared = try await clientAuthManager.signOut()
        } catch {
            managedDevicesError = Self.signOutFailureMessage(for: error)
            refreshClientAuthStatus()
            return false
        }
        guard cleared else {
            // The sign-out completed for a credential this device no longer holds; the one it
            // holds now, and its bookkeeping, are untouched.
            refreshClientAuthStatus()
            return false
        }
        managedDevicesError = nil
        managedDevices = []
        usageInfo = nil
        cloudSync.resetBookkeeping()
        refreshClientAuthStatus()
        return true
    }

    nonisolated static func signOutFailureMessage(for error: Error) -> String {
        let offline: Bool
        switch error {
        case let urlError as URLError: offline = isConnectionFailure(urlError)
        case ClientAuthError.network: offline = true
        default: offline = false
        }
        if offline {
            return "No connection. Signing out tells miniti's servers to forget this device, so it needs the network. Try again when you are online."
        }
        return "Could not sign out: \(accountChangeFailure(error))"
    }

    /// Delete the anonymous account. Revokes every device; subscriptions are untouched.
    func deleteManagedAccount() async -> Bool {
        let deletedAccountID = clientAuthManager.status.accountID
        do {
            if modelContext != nil, !meetingOwnership.checkpointDeparture() { throw CloudSyncError.unavailable }
            let cleared = try await clientAuthManager.deleteAccount()
            guard cleared else {
                refreshClientAuthStatus()
                return false
            }
            if let deletedAccountID, !recordingUsageQueue.remove(accountID: deletedAccountID) {
                DebugLogger.shared.log(.app, "Account deleted; pending local usage cleanup could not be persisted")
            }
            if let deletedAccountID {
                _ = await managedSessionJournal.remove(accountID: deletedAccountID)
                _ = meetingFolders.removeOwner(deletedAccountID)
            }
            managedDevices = []
            usageInfo = nil
            cloudSync.resetBookkeeping()
            refreshClientAuthStatus()
            return true
        } catch {
            managedEnrollmentError = Self.accountChangeFailure(error)
            refreshClientAuthStatus()
            return false
        }
    }

    enum SubscriptionRestoreOutcome: Equatable {
        case restored
        /// `message` is what the person sees; `code` is what the diagnostics queue carries.
        case failed(message: String, code: String)
    }

    /// Restore a Polar subscription with a license key. Every failure says what it was: a
    /// key Polar does not know, a key with no active plan, an activation Polar refused, a
    /// fault on our side, Polar unreachable, too many attempts, or no connection (A2e).
    func restoreSubscription(licenseKey: String) async -> SubscriptionRestoreOutcome {
        guard let minitiAPIService else { return .failed(message: "Managed mode is off.", code: "no_service") }
        let deviceId = DeviceIdentifier.getOrCreateDeviceId()
        do {
            let result = try await minitiAPIService.restoreSubscription(deviceId: deviceId, licenseKey: licenseKey)
            if result.success {
                await refreshUsage()
                return .restored
            }
            return .failed(message: Self.restoreFailureCopy(code: "not_restored", serverMessage: nil), code: "not_restored")
        } catch {
            let (message, code) = Self.restoreFailure(for: error)
            DebugLogger.shared.log(.app, "Restore subscription FAILED: code=\(code) \(error.localizedDescription)")
            enqueueDiagnosticEvent("restore_failed", category: .app, level: .warning, details: ["code": code])
            return .failed(message: message, code: code)
        }
    }

    /// Map a restore error to copy and a bounded code. Pure, so it is tested without a host.
    nonisolated static func restoreFailure(for error: Error) -> (message: String, code: String) {
        switch error {
        case MinitiAPIService.ServiceError.apiError(let code, let serverMessage, _):
            return (restoreFailureCopy(code: code, serverMessage: serverMessage), code)
        case MinitiAPIService.ServiceError.rateLimited:
            return (restoreFailureCopy(code: "rate_limited", serverMessage: nil), "rate_limited")
        case MinitiAPIService.ServiceError.networkError:
            return (restoreFailureCopy(code: "network", serverMessage: nil), "network")
        case let urlError as URLError where Self.isConnectionFailure(urlError):
            // The transport throws URLError straight; the wrapper above is what older callers
            // produced (review 2026-10-27).
            return (restoreFailureCopy(code: "network", serverMessage: nil), "network")
        case MinitiAPIService.ServiceError.notEnrolled:
            return (MinitiAPIService.ServiceError.notEnrolled.localizedDescription, "not_enrolled")
        default:
            return (restoreFailureCopy(code: "unknown", serverMessage: error.localizedDescription), "unknown")
        }
    }

    nonisolated static func isConnectionFailure(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed].contains(error.code)
    }

    nonisolated static func restoreFailureCopy(code: String, serverMessage: String?) -> String {
        switch code {
        case "invalid_key": return "That license key is not valid for miniti. Check it against the key in your Polar email."
        case "no_active_subscription": return "This key has no active subscription behind it."
        case "activation_refused": return "Polar will not activate this key on another device. Check its activations in your Polar account, or contact support."
        case "provider_config": return serverMessage ?? "There is a configuration problem on our side. Try again later."
        case "provider_unavailable": return "miniti's servers could not reach Polar. Try again in a minute."
        case "rate_limited": return "Too many attempts. Wait a minute and try once more."
        case "network": return "Could not reach miniti's servers. Check your connection and try again."
        default: return serverMessage.map { "Restore failed: \($0)" } ?? "Restore failed. Try again."
        }
    }
    
    var formattedDuration: String {
        let minutes = Int(recordingDuration) / 60
        let seconds = Int(recordingDuration) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
    
    // MARK: - Live Activity
    
    #if os(iOS)
    private func startLiveActivity() {
        guard let meeting = currentMeeting else { return }
        let meetingID = meeting.id.uuidString
        let meetingTitle = meeting.displayTitle
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.replaceLiveActivity(
                meetingID: meetingID,
                meetingTitle: meetingTitle,
                isRecording: true,
                transcript: "",
                elapsedSeconds: nil,
                reason: "started"
            )
        }
    }
    
    private func updateLiveActivityState(isRecording: Bool) {
        guard let activity = resolveCurrentActivity() else { return }
        let state = RecordingActivityAttributes.ContentState(
            meetingTitle: currentMeeting?.displayTitle ?? "",
            isRecording: isRecording,
            currentTranscript: LiveActivityPreferences.presentedTranscript(currentTranscriptLine),
            elapsedSeconds: isRecording ? nil : Int(recordingDuration)
        )
        lastLiveActivityUpdate = Date()
        nonisolated(unsafe) let sendableActivity = activity
        Task {
            await sendableActivity.update(.init(state: state, staleDate: nil))
        }
    }
    
    /// Push transcript text to the Live Activity, throttled to avoid exceeding update budget.
    private func updateLiveActivityTranscript() {
        guard resolveCurrentActivity() != nil else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLiveActivityUpdate) >= liveActivityUpdateInterval else { return }
        updateLiveActivityState(isRecording: isRecording)
    }

    /// Applies a Live Activity privacy preference change immediately rather than
    /// waiting for the next throttled transcript update.
    func refreshLiveActivityPrivacySetting() {
        updateLiveActivityState(isRecording: isRecording)
    }
    
    /// The most recent transcript line — interim text if available, otherwise the last finalized segment.
    private var currentTranscriptLine: String {
        if !interimText.isEmpty {
            return interimText
        }
        if let last = liveSegments.last {
            return last.text
        }
        return ""
    }
    
    private func endLiveActivity() {
        let finalState = RecordingActivityAttributes.ContentState(
            meetingTitle: currentMeeting?.displayTitle ?? "",
            isRecording: false,
            currentTranscript: "",
            elapsedSeconds: Int(recordingDuration)
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.endAllLiveActivities(finalState: finalState)
        }
    }
    
    /// On launch, if we have no session but Live Activities exist, the app was killed while recording.
    /// End those orphaned activities and inform the user.
    func cleanupOrphanedLiveActivities() async {
        guard !ScreenshotMode.isActive else { return }
        let activities = Activity<RecordingActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        guard currentMeeting == nil, !isRecording else { return }
        for activity in activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        currentActivity = nil
        DebugLogger.shared.log(.app, "Cleaned up orphaned Live Activities: count=\(activities.count)")
    }
    
    private func restorePausedLiveActivity() {
        guard let meeting = currentMeeting else { return }
        let meetingID = meeting.id.uuidString
        let meetingTitle = meeting.displayTitle
        Task { @MainActor [weak self] in
            guard let self, self.currentMeeting != nil else { return }
            await self.replaceLiveActivity(
                meetingID: meetingID,
                meetingTitle: meetingTitle,
                isRecording: false,
                transcript: LiveActivityPreferences.presentedTranscript(self.currentTranscriptLine),
                elapsedSeconds: Int(self.recordingDuration),
                reason: "restored paused session"
            )
        }
    }
    
    private func resolveCurrentActivity() -> Activity<RecordingActivityAttributes>? {
        if let currentActivity {
            return currentActivity
        }
        guard let meetingID = currentMeeting?.id.uuidString else { return nil }
        let resolved = Activity<RecordingActivityAttributes>.activities.first {
            $0.attributes.meetingID == meetingID
        }
        currentActivity = resolved
        return resolved
    }
    
    /// Takes the meeting's ID and title as plain values rather than reading them off
    /// `currentMeeting`: callers hop through a `Task` to get here, and the meeting can be deleted
    /// (or its context torn down) in the meantime, which makes any SwiftData property access trap.
    private func replaceLiveActivity(
        meetingID: String,
        meetingTitle: String,
        isRecording: Bool,
        transcript: String,
        elapsedSeconds: Int?,
        reason: String
    ) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            currentActivity = nil
            DebugLogger.shared.log(.app, "Live Activities not enabled")
            return
        }
        guard currentMeeting != nil else {
            await endAllLiveActivities(finalState: nil)
            return
        }
        
        let state = RecordingActivityAttributes.ContentState(
            meetingTitle: meetingTitle,
            isRecording: isRecording,
            currentTranscript: LiveActivityPreferences.presentedTranscript(transcript),
            elapsedSeconds: elapsedSeconds
        )
        await endAllLiveActivities(finalState: nil)
        
        let attributes = RecordingActivityAttributes(
            meetingID: meetingID,
            startTime: recordingStartDate ?? Date()
        )
        
        do {
            currentActivity = try Activity.request(
                attributes: attributes,
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
            lastLiveActivityUpdate = Date()
            DebugLogger.shared.log(.app, "Live Activity \(reason)")
        } catch {
            currentActivity = nil
            DebugLogger.shared.log(.app, "Live Activity replace FAILED: \(error.localizedDescription)")
        }
    }
    
    private func endAllLiveActivities(finalState: RecordingActivityAttributes.ContentState?) async {
        let activities = Activity<RecordingActivityAttributes>.activities
        for activity in activities {
            if let finalState {
                await activity.end(.init(state: finalState, staleDate: nil), dismissalPolicy: .immediate)
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        currentActivity = nil
        if !activities.isEmpty {
            DebugLogger.shared.log(.app, "Live Activity ended: count=\(activities.count)")
        }
    }
    #endif
    
    // MARK: - Markdown Export
    
    func transcriptAsMarkdown() -> String {
        var md = "## Transcript\n\n"
        
        let finalSegments = liveSegments.filter { 
            $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty 
        }
        
        var currentKey: String? = nil
        let names = liveSpeakerNames.isEmpty ? nil : liveSpeakerNames
        for segment in finalSegments {
            let key = SelectableAttributed.displayGroupKey(speaker: segment.speaker, names: names, selfIDs: liveSpeakerLabelSelfIDs)
            if key != currentKey {
                currentKey = key
                md += "\n**\(resolvedSpeakerLabel(for: segment.speaker, names: names, selfIDs: liveSpeakerLabelSelfIDs)):**\n"
            }
            md += "\(segment.text) "
        }

        return md.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func insightsAsMarkdown() -> String {
        var md = "## Insights\n\n"
        
        if !liveSummary.isEmpty {
            md += "### Summary\n\n\(liveSummary)\n\n"
        }
        
        if !liveDiscussionFlow.isEmpty {
            md += "### Discussion Flow\n\n"
            for (index, item) in liveDiscussionFlow.enumerated() {
                md += "\(index + 1). \(item)\n"
            }
            md += "\n"
        }
        
        if !liveActionItems.isEmpty {
            md += "### Action Items\n\n"
            for item in liveActionItems {
                md += "- [ ] \(item)\n"
            }
            md += "\n"
        }
        
        if !liveTopics.isEmpty {
            md += "### Topics\n\n"
            for topic in liveTopics {
                md += "- \(topic)\n"
            }
            md += "\n"
        }
        
        // MEDDPICC if available (always include in markdown export, not gated by mode)
        let meddpiccFields: [(String, String?)] = [
            ("Metrics", liveMetrics),
            ("Economic Buyer", liveEconomicBuyer),
            ("Decision Criteria", liveDecisionCriteria),
            ("Decision Process", liveDecisionProcess),
            ("Paper Process", livePaperProcess),
            ("Identified Pain", liveIdentifiedPain),
            ("Champion", liveChampion),
            ("Competition", liveCompetition)
        ]

        let hasAnyMeddpicc = meddpiccFields.contains { $0.1 != nil && !($0.1?.isEmpty ?? true) }
        if hasAnyMeddpicc {
            md += "### MEDDPICC\n\n"
            for (label, value) in meddpiccFields {
                if let value = value, !value.isEmpty {
                    md += "**\(label):** \(value)\n\n"
                }
            }
        }

        // Template sections if available (always included, like MEDDPICC)
        if let template = insightTemplate(id: liveTemplateID) {
            md += InsightTemplateSections.markdown(template: template, sections: liveTemplateSections)
        }

        return md.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func trainingMetricsAsMarkdown() -> String {
        guard let metrics = trainingMetrics, !metrics.speakers.isEmpty else { return "" }

        var md = "## Coaching\n\n"
        md += "**Duration:** \(String(format: "%.1f", metrics.durationMinutes)) min"
        if let you = metrics.speakers.first(where: { $0.isLocalMic }) {
            let totalWords = metrics.speakers.reduce(0) { $0 + $1.wordCount }
            let ratio = totalWords > 0 ? Int(Double(you.wordCount) / Double(totalWords) * 100) : 0
            md += " | **Talk Ratio (You):** \(ratio)%"
        }
        md += "\n\n"

        for speaker in metrics.speakers {
            md += "### \(speaker.speakerLabel)\n"
            md += "- Pace: \(Int(speaker.wordsPerMinute)) wpm\n"
            md += "- Fillers: \(String(format: "%.1f", speaker.fillersPerMinute))/min"
            if !speaker.fillers.isEmpty {
                let top = speaker.fillers.prefix(5).map { "\($0.word): \($0.count)" }.joined(separator: ", ")
                md += " (\(top))"
            }
            md += "\n"
            md += "- Longest monologue: \(speaker.longestMonologueWords) words\n"
            md += "- Questions asked: \(speaker.questionsAsked)\n"
            md += "- Clarity: \(Int(speaker.avgWordsPerTurn)) words/turn\n\n"
        }

        return md.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func fullMeetingAsMarkdown() -> String {
        let startDate = currentMeeting?.startTime ?? Date()
        var md = "# \(currentMeeting?.displayTitle ?? "Meeting")\n\n"
        md += "_\(startDate.formatted(date: .long, time: .shortened))_\n\n"
        md += "---\n\n"
        if !liveNotes.isEmpty {
            md += "## Notes\n\n\(liveNotes)\n\n---\n\n"
        }
        md += insightsAsMarkdown()
        let training = trainingMetricsAsMarkdown()
        if !training.isEmpty {
            md += "\n\n---\n\n"
            md += training
        }
        md += "\n\n---\n\n"
        md += transcriptAsMarkdown()
        return md
    }

    // MARK: - Markdown File Export (macOS)

    #if os(macOS)
    private var resolvedExportFolderPath: String {
        if markdownExportFolderPath.isEmpty {
            return NSString("~/Documents/miniti").expandingTildeInPath
        }
        return markdownExportFolderPath
    }

    /// Save a security-scoped bookmark for the export folder so sandboxed writes work across sessions.
    #if os(macOS)
    /// Folder picker shared by Settings and the Home card.
    func presentExportFolderChooser() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Select"
        panel.message = "Choose a folder for exported meeting markdown files"
        if panel.runModal() == .OK, let url = panel.url {
            saveExportFolderBookmark(for: url)
        }
    }
    #endif

    @discardableResult
    func saveExportFolderBookmark(for url: URL) -> Bool {
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            markdownExportBookmarkData = bookmark
            markdownExportFolderPath = url.path
            markdownExportIssue = nil
            isMarkdownExportIssueCardDismissed = false
            DebugLogger.shared.log(.app, "Export folder bookmark saved: \(url.path)")
            return true
        } catch {
            DebugLogger.shared.log(.app, "Export folder bookmark FAILED: \(error.localizedDescription)")
            recordExportFailure("Could not save access to that folder. Your previous export folder is unchanged. Choose a folder again.",
                                details: ["reason": "bookmark_failed"])
            return false
        }
    }

    enum ExportFolderResolution {
        case ready(URL)
        /// A folder was chosen before but cannot be reached now (deleted, moved to a place
        /// the bookmark no longer covers, or the drive is gone). Never fall back silently.
        case missing(path: String, reason: String)
    }

    /// Where exports go. The default, when nobody ever chose a folder, is the app's own
    /// Documents folder (inside the sandbox container on macOS), created on demand.
    var defaultExportFolderURL: URL {
        URL(fileURLWithPath: NSString("~/Documents/miniti").expandingTildeInPath)
    }

    /// The path the Settings row shows: the chosen folder, or the real default location.
    var displayedExportFolderPath: String {
        markdownExportFolderPath.isEmpty ? defaultExportFolderURL.path : markdownExportFolderPath
    }

    /// Resolve the export folder. For `.ready`, the caller must call
    /// `stopAccessingSecurityScopedResource()` on the URL when done.
    private func resolveExportFolder() -> ExportFolderResolution {
        let fm = FileManager.default
        if !markdownExportBookmarkData.isEmpty || !markdownExportFolderPath.isEmpty {
            var isStale = false
            var resolved: URL?
            if !markdownExportBookmarkData.isEmpty,
               let url = try? URL(resolvingBookmarkData: markdownExportBookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
                if isStale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    markdownExportBookmarkData = fresh
                }
                resolved = url
            }
            guard let url = resolved else {
                return .missing(path: markdownExportFolderPath, reason: "miniti no longer has access to it")
            }
            let accessing = url.startAccessingSecurityScopedResource()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return .ready(url)
            }
            // The folder itself is gone. Recreating it is only possible when the bookmark
            // still covers the path; try once, then report.
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
                DebugLogger.shared.log(.app, "Markdown export: recreated missing folder \(url.path)")
                return .ready(url)
            } catch {
                if accessing { url.stopAccessingSecurityScopedResource() }
                return .missing(path: url.path, reason: "the folder does not exist")
            }
        }
        let fallback = defaultExportFolderURL
        if !fm.fileExists(atPath: fallback.path) {
            do {
                try fm.createDirectory(at: fallback, withIntermediateDirectories: true)
            } catch {
                return .missing(path: fallback.path, reason: error.localizedDescription)
            }
        }
        return .ready(fallback)
    }

    /// Legacy shape used by the AGENTS.md index: nil when the folder is not reachable.
    private func resolveExportFolderURL() -> URL? {
        if case .ready(let url) = resolveExportFolder() { return url }
        return nil
    }

    private func recordExportFailure(_ message: String, details: [String: String]) {
        markdownExportIssue = message
        isMarkdownExportIssueCardDismissed = false
        DebugLogger.shared.log(.app, "Markdown export FAILED — \(message)")
        enqueueDiagnosticEvent("markdown_export_failed", category: .app, level: .warning, details: details)
    }

    /// Files from an earlier export of the same meeting that would otherwise sit beside the
    /// new one. The recorded name (persisted on the meeting, or remembered this session)
    /// is authoritative. For exports made before names were recorded, a file sharing this
    /// meeting's start-minute prefix is a stale copy, unless another meeting also started
    /// that minute, in which case nothing is guessed.
    nonisolated static func staleExportFilenames(
        existing: [String],
        newFilename: String,
        recorded: String?,
        minutePrefix: String,
        anotherMeetingSharesMinute: Bool
    ) -> [String] {
        var stale: [String] = []
        if let recorded, recorded != newFilename, existing.contains(recorded) {
            stale.append(recorded)
        }
        if !anotherMeetingSharesMinute {
            for file in existing where file.hasPrefix(minutePrefix) && file.hasSuffix(".md") && file != newFilename && !stale.contains(file) {
                stale.append(file)
            }
        }
        return stale
    }

    nonisolated static func sanitizeFilename(from title: String) -> String {
        let lowered = title.lowercased()
        // Replace any non-alphanumeric character (except dash) with a dash
        let sanitized = lowered.unicodeScalars.map { char -> String in
            if CharacterSet.alphanumerics.contains(char) || char == "-" {
                return String(char)
            }
            return "-"
        }.joined()
        // Collapse consecutive dashes and strip leading/trailing dashes
        let collapsed = sanitized.replacingOccurrences(of: "-{2,}", with: "-", options: .regularExpression)
        return collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The start-minute prefix every export name of this meeting begins with.
    nonisolated static func exportFilenamePrefix(for meeting: Meeting) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: meeting.startTime) + "-"
    }

    static func exportFilename(for meeting: Meeting) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        let datePrefix = formatter.string(from: meeting.startTime)

        // Strip timestamp prefix from title if present (e.g. "20260310-003102 - My Meeting" → "My Meeting")
        var title = meeting.title
        for separator in [" - ", " — "] {
            if let range = title.range(of: separator) {
                let prefix = String(title[..<range.lowerBound])
                if prefix.allSatisfy({ $0.isNumber || $0 == "-" }) {
                    title = String(title[range.upperBound...])
                    break
                }
            }
        }

        let titleSlug = sanitizeFilename(from: title)
        return titleSlug.isEmpty ? "\(datePrefix).md" : "\(datePrefix)-\(titleSlug).md"
    }

    /// Writes one meeting's markdown. Returns false and records `markdownExportIssue` on
    /// any failure; a success clears it. `updateIndex: false` lets export-all rebuild the
    /// AGENTS.md index once at the end instead of once per file.
    @discardableResult
    func exportMeetingAsMarkdownFile(markdown: String, meeting: Meeting, updateIndex: Bool = true) -> Bool {
        let folderURL: URL
        switch resolveExportFolder() {
        case .ready(let url):
            folderURL = url
        case .missing(let path, let reason):
            recordExportFailure(
                "the export folder \(path) is unavailable: \(reason). Meetings are not being saved there. Choose a folder again.",
                details: ["reason": reason]
            )
            return false
        }
        defer { folderURL.stopAccessingSecurityScopedResource() }

        let fm = FileManager.default
        let filename = Self.exportFilename(for: meeting)
        let fileURL = folderURL.appendingPathComponent(filename)

        // A meeting exports more than once (goHome, then again when final insights land,
        // and on every export-all). If its title changed in between, the filename changes
        // too; remove the earlier copy so one meeting never leaves two exports behind,
        // across relaunches as well (the name is persisted on the meeting).
        let recorded = meeting.lastExportedMarkdownFilename ?? lastExportedMarkdownFilenames[meeting.id]
        let existing = (try? fm.contentsOfDirectory(atPath: folderURL.path)) ?? []
        let minutePrefix = Self.exportFilenamePrefix(for: meeting)
        let minuteStart = Calendar.current.dateInterval(of: .minute, for: meeting.startTime)?.start ?? meeting.startTime
        let minuteEnd = minuteStart.addingTimeInterval(60)
        let meetingID = meeting.id
        var sameMinute = FetchDescriptor<Meeting>(predicate: #Predicate {
            $0.id != meetingID && $0.startTime >= minuteStart && $0.startTime < minuteEnd
        })
        sameMinute.fetchLimit = 1
        let sharesMinute = (try? modelContext?.fetch(sameMinute).isEmpty) == false
        for stale in Self.staleExportFilenames(
            existing: existing, newFilename: filename, recorded: recorded,
            minutePrefix: minutePrefix, anotherMeetingSharesMinute: sharesMinute
        ) {
            try? fm.removeItem(at: folderURL.appendingPathComponent(stale))
            DebugLogger.shared.log(.app, "Markdown export: removed stale export \(stale)")
        }

        do {
            try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
            lastExportedMarkdownFilenames[meeting.id] = filename
            if meeting.lastExportedMarkdownFilename != filename {
                meeting.lastExportedMarkdownFilename = filename
                try? modelContext?.save()
            }
            lastMarkdownExport = (filename, Date())
            if markdownExportIssue != nil {
                markdownExportIssue = nil
                DebugLogger.shared.log(.app, "Markdown export recovered")
            }
            DebugLogger.shared.log(.app, "Markdown exported: \(filename)")
        } catch {
            recordExportFailure(
                "could not write \(filename) to \(folderURL.path): \(error.localizedDescription)",
                details: ["reason": "write_failed"]
            )
            return false
        }

        if updateIndex && generateAgentsMd {
            updateAgentsMdIndex()
        }
        return true
    }

    /// Replace only miniti's section. A folder can already contain human-authored
    /// instructions, so opting into an index never replaces the entire document.
    nonisolated static let legacyAgentsIndexHeader = "# Miniti Meeting Notes\n\nThis folder contains auto-exported meeting notes from [Miniti](https://miniti.app).\n\nEach file contains notes, AI-generated insights (summary, discussion flow, action items, topics, MEDDPICC analysis), coaching metrics (filler words, pace, talk ratio, clarity), and the full transcript.\n\n## Meetings\n\n"

    nonisolated static func removingLegacyAgentsIndex(_ text: String) -> String {
        guard text.hasPrefix(legacyAgentsIndexHeader) else { return text }
        var remainder = String(text.dropFirst(legacyAgentsIndexHeader.count))
        while !remainder.isEmpty {
            let line = String(remainder.prefix { $0 != "\n" })
            let generatedLine = line.range(of: #"^- \[([0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}[^\]]*\.md)\]\(\1\), [0-9]{4}-[0-9]{2}-[0-9]{2}, .*"#, options: .regularExpression) != nil
            guard line.isEmpty || generatedLine else { break }
            remainder.removeFirst(min(remainder.count, line.count + 1))
        }
        return remainder
    }

    nonisolated static func agentsIndexDocument(existing: String?, generatedIndex: String) -> String? {
        let start = "<!-- miniti:meetings:start -->"
        let end = "<!-- miniti:meetings:end -->"
        let block = start + "\n" + generatedIndex + "\n" + end
        guard let supplied = existing, !supplied.isEmpty else { return block + "\n" }
        let existing = removingLegacyAgentsIndex(supplied)
        if existing.isEmpty { return block + "\n" }
        let starts = existing.components(separatedBy: start)
        let ends = existing.components(separatedBy: end)
        if starts.count == 1 && ends.count == 1 {
            return existing + (existing.hasSuffix("\n") ? "\n" : "\n\n") + block + "\n"
        }
        guard starts.count == 2, ends.count == 2,
              let startRange = existing.range(of: start),
              let endRange = existing.range(of: end), endRange.lowerBound >= startRange.upperBound else { return nil }
        return existing.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: block)
    }

    func updateAgentsMdIndex() {
        guard let folderURL = resolveExportFolderURL() else { return }
        defer { folderURL.stopAccessingSecurityScopedResource() }

        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: folderURL.path) else { return }

        let mdFiles = files
            .filter { file in
                guard file.hasSuffix(".md") && file != "AGENTS.md" else { return false }
                let name = String(file.dropLast(3))
                let parts = name.split(separator: "-", maxSplits: 4)
                return parts.count >= 4
                    && parts[0].count == 4
                    && parts[1].count == 2
                    && parts[2].count == 2
                    && parts[3].count == 4
            }
            .sorted()

        var index = "# Miniti Meeting Notes\n\n"
        index += "This folder contains auto-exported meeting notes from [Miniti](https://miniti.app).\n\n"
        index += "Each file contains notes, AI-generated insights (summary, discussion flow, action items, topics, MEDDPICC analysis), "
        index += "coaching metrics (filler words, pace, talk ratio, clarity), and the full transcript.\n\n"
        index += "## Meetings\n\n"

        for file in mdFiles {
            // Parse date from filename: yyyy-MM-dd-HHmm-title.md
            let name = String(file.dropLast(3)) // strip .md
            let parts = name.split(separator: "-", maxSplits: 4)
            if parts.count >= 4 {
                let year = parts[0], month = parts[1], day = parts[2]
                let dateStr = "\(year)-\(month)-\(day)"
                let titlePart = parts.count > 4 ? String(parts[4]).replacingOccurrences(of: "-", with: " ") : name
                index += "- [\(file)](\(file)), \(dateStr), \(titlePart)\n"
            } else {
                index += "- [\(file)](\(file))\n"
            }
        }

        let agentsMdURL = folderURL.appendingPathComponent("AGENTS.md")
        do {
            let existing = fm.fileExists(atPath: agentsMdURL.path) ? try String(contentsOf: agentsMdURL, encoding: .utf8) : nil
            guard let updated = Self.agentsIndexDocument(existing: existing, generatedIndex: index) else {
                recordExportFailure("AGENTS.md has an incomplete or repeated miniti index. Its existing contents were kept.",
                                    details: ["reason": "index_markers_invalid"])
                return
            }
            try updated.write(to: agentsMdURL, atomically: true, encoding: .utf8)
            DebugLogger.shared.log(.app, "AGENTS.md index updated: \(mdFiles.count) meetings")
        } catch {
            recordExportFailure("Could not update AGENTS.md. Your meeting files are still saved in the folder.",
                                details: ["reason": "index_write_failed"])
        }
    }
    #endif

    // MARK: - Incisive Question Notifications

    static let smartMeetingNotificationCategory = "miniti.smart-meeting"
    static let smartMeetingEndAction = "miniti.smart.end"
    static let smartMeetingEndAndStartAction = "miniti.smart.end-and-start"
    static let smartMeetingKeepAction = "miniti.smart.keep"
    static let smartMeetingTakeNotesAction = "miniti.smart.take-notes"
    static let smartMeetingNotNowAction = "miniti.smart.not-now"
    static let smartMeetingEndNowAction = "miniti.smart.end-now"
    static let smartMeetingRecordAction = "miniti.smart.record"
    static let smartMeetingSkipAction = "miniti.smart.skip"

    static let meetingReminderNotificationCategory = "miniti.meeting-reminder"
    static let meetingReminderWithLinkCategory = "miniti.meeting-reminder.with-link"
    static let meetingReminderNotesOnlyCategory = "miniti.meeting-reminder.notes-only"
    static let meetingReminderPrimaryAction = "miniti.meeting-reminder.primary"
    static let meetingReminderNotNowAction = "miniti.meeting-reminder.not-now"

    static func registerSmartMeetingNotificationCategory() {
        let endAndStart = UNNotificationAction(
            identifier: smartMeetingEndAndStartAction,
            title: "End and start next"
        )
        let end = UNNotificationAction(
            identifier: smartMeetingEndAction,
            title: "End meeting"
        )
        let keep = UNNotificationAction(
            identifier: smartMeetingKeepAction,
            title: "Keep recording"
        )
        let takeNotes = UNNotificationAction(
            identifier: smartMeetingTakeNotesAction,
            title: "Take notes"
        )
        let notNow = UNNotificationAction(
            identifier: smartMeetingNotNowAction,
            title: "Not now"
        )
        let endNow = UNNotificationAction(
            identifier: smartMeetingEndNowAction,
            title: "End now"
        )
        let record = UNNotificationAction(
            identifier: smartMeetingRecordAction,
            title: "Record anyway",
            options: [.foreground]
        )
        let skip = UNNotificationAction(
            identifier: smartMeetingSkipAction,
            title: "Skip"
        )
        let calendarCategory = UNNotificationCategory(
            identifier: smartMeetingNotificationCategory + ".calendar",
            actions: [endAndStart, end, keep],
            intentIdentifiers: []
        )
        let quietCategory = UNNotificationCategory(
            identifier: smartMeetingNotificationCategory + ".quiet",
            actions: [end, keep],
            intentIdentifiers: []
        )
        let callStartCategory = UNNotificationCategory(
            identifier: smartMeetingNotificationCategory + ".call-start",
            actions: [takeNotes, notNow],
            intentIdentifiers: []
        )
        let callTransitionCategory = UNNotificationCategory(
            identifier: smartMeetingNotificationCategory + ".call-transition",
            actions: [endAndStart, keep],
            intentIdentifiers: []
        )
        let callGraceCategory = UNNotificationCategory(
            identifier: smartMeetingNotificationCategory + ".call-grace",
            actions: [keep, endNow],
            intentIdentifiers: []
        )
        let calendarNoShowCategory = UNNotificationCategory(
            identifier: smartMeetingNotificationCategory + ".calendar-no-show",
            actions: [record, skip],
            intentIdentifiers: []
        )
        // `.foreground`: these actions start a recording and (with a link) open a
        // URL. On iOS a background-delivered action cannot reliably open a URL or
        // begin capture; on macOS it brings the app forward like the body tap does.
        let reminderJoin = UNNotificationAction(
            identifier: meetingReminderPrimaryAction,
            title: "Join and take notes",
            options: [.foreground]
        )
        let reminderTakeNotes = UNNotificationAction(
            identifier: meetingReminderPrimaryAction,
            title: "Take notes",
            options: [.foreground]
        )
        let reminderNotNow = UNNotificationAction(
            identifier: meetingReminderNotNowAction,
            title: "Not now"
        )
        let reminderWithLinkCategory = UNNotificationCategory(
            identifier: meetingReminderWithLinkCategory,
            actions: [reminderJoin, reminderNotNow],
            intentIdentifiers: []
        )
        let reminderNotesOnlyCategory = UNNotificationCategory(
            identifier: meetingReminderNotesOnlyCategory,
            actions: [reminderTakeNotes, reminderNotNow],
            intentIdentifiers: []
        )
        // One installation call: categories not in this set are clobbered.
        UNUserNotificationCenter.current().setNotificationCategories([
            calendarCategory, quietCategory, callStartCategory, callTransitionCategory, callGraceCategory,
            calendarNoShowCategory, reminderWithLinkCategory, reminderNotesOnlyCategory
        ])
    }

    private func sendSmartMeetingNotificationIfNeeded(_ prompt: SmartMeetingPrompt) {
        guard smartMeetingsEnabled else { return }
        #if os(macOS)
        guard MacNotificationRoutingPolicy.shouldMirrorToSystem(
            isAppActive: isAppInForeground(),
            recordingIndicatorEnabled: showRecordingIndicator
        ) else { return }
        #else
        guard !isAppInForeground() else { return }
        #endif
        let token = smartMeetingPromptToken
        let recordingID = currentMeeting?.id.uuidString ?? "idle"
        let identifier = "miniti.smart-meeting.\(token)"
        let categorySuffix: String
        switch prompt.kind {
        case .calendar: categorySuffix = ".calendar"
        case .quiet, .callEnd: categorySuffix = ".quiet"
        case .callStart: categorySuffix = ".call-start"
        case .callTransition: categorySuffix = ".call-transition"
        case .calendarNoShow: categorySuffix = ".calendar-no-show"
        case .association: categorySuffix = ".association"
        }
        let category = Self.smartMeetingNotificationCategory + categorySuffix
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard let self, self.smartMeetingPromptToken == token,
                  self.smartMeetingPrompt == prompt,
                  settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = prompt.title
            content.body = prompt.message
            content.sound = .default
            content.categoryIdentifier = category
            content.userInfo = ["promptToken": token, "recordingID": recordingID]
            if let eventID = prompt.eventID { content.userInfo["eventID"] = eventID }
            do { try await center.add(.init(identifier: identifier, content: content, trigger: nil)) }
            catch { DebugLogger.shared.log(.app, "Smart meeting notification could not be delivered") }
            if self.smartMeetingPromptToken != token {
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        }
    }

    private func clearSmartMeetingNotification() {
        let identifier = "miniti.smart-meeting.\(smartMeetingPromptToken)"
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func handleSmartMeetingNotificationAction(
        _ actionIdentifier: String,
        eventID: String?
    ) {
        #if os(macOS)
        if endingGrace != nil, actionIdentifier == Self.smartMeetingEndNowAction || actionIdentifier == Self.smartMeetingKeepAction {
            if actionIdentifier == Self.smartMeetingEndNowAction { endEndingGraceNow() }
            else { keepRecordingFromEndingGrace() }
            return
        }
        #endif
        guard smartMeetingPrompt != nil, smartMeetingPromptRecordingID == currentMeeting?.id else { return }
        switch actionIdentifier {
        case Self.smartMeetingEndAndStartAction:
            if let eventID {
                endAndStartCalendarMeeting(eventID: eventID)
            } else {
                endAndStartNewMeeting()
            }
        case Self.smartMeetingEndAction:
            endMeetingFromSmartPrompt()
        case Self.smartMeetingKeepAction:
            #if os(macOS)
            if endingGrace != nil {
                keepRecordingFromEndingGrace()
                return
            }
            #endif
            if let eventID {
                dismissedAutoStartEventIDs.insert(eventID)
                clearSmartMeetingPrompt()
            } else {
                keepRecordingFromSmartMeetingPrompt()
            }
        #if os(macOS)
        case Self.smartMeetingTakeNotesAction:
            startMeetingFromDetectedCall()
        case Self.smartMeetingNotNowAction:
            dismissDetectedCallStartPrompt()
        case Self.smartMeetingEndNowAction:
            endEndingGraceNow()
        case Self.smartMeetingRecordAction:
            recordFromNoShowPrompt()
        case Self.smartMeetingSkipAction:
            skipNoShowPrompt()
        #endif
        default:
            break
        }
    }

    /// Routes notification taps/actions. Reminder body taps act like the primary action;
    /// smart-meeting body taps still only raise the window (handled by the delegate).
    func handleNotificationResponse(
        actionIdentifier: String,
        categoryIdentifier: String,
        eventID: String?,
        promptToken: String? = nil,
        recordingID: String? = nil
    ) {
        if categoryIdentifier == Self.meetingReminderWithLinkCategory
            || categoryIdentifier == Self.meetingReminderNotesOnlyCategory
            || categoryIdentifier.hasPrefix(Self.meetingReminderNotificationCategory) {
            let effective = actionIdentifier == UNNotificationDefaultActionIdentifier
                ? Self.meetingReminderPrimaryAction
                : actionIdentifier
            handleMeetingReminderNotificationAction(effective, eventID: eventID)
            return
        }
        if actionIdentifier == UNNotificationDefaultActionIdentifier {
            return
        }
        #if os(macOS)
        if categoryIdentifier == Self.smartMeetingNotificationCategory + ".call-grace" {
            guard recordingID == currentMeeting?.id.uuidString,
                  let grace = endingGrace, promptToken == String(grace.deadline.timeIntervalSince1970) else { return }
        } else {
            guard promptToken == smartMeetingPromptToken,
                  recordingID == (currentMeeting?.id.uuidString ?? "idle") else { return }
        }
        #else
        guard promptToken == smartMeetingPromptToken,
              recordingID == (currentMeeting?.id.uuidString ?? "idle") else { return }
        #endif
        handleSmartMeetingNotificationAction(actionIdentifier, eventID: eventID)
    }

    func handleMeetingReminderNotificationAction(
        _ actionIdentifier: String,
        eventID: String?
    ) {
        switch actionIdentifier {
        case Self.meetingReminderPrimaryAction:
            guard let eventID else {
                DebugLogger.shared.log(.app, "Meeting reminder primary action missing eventID")
                return
            }
            guard let event = upcomingEvents.first(where: { $0.id == eventID }) else {
                // A reminder tapped on a cold launch arrives before the first calendar
                // refresh has filled `upcomingEvents`. Hold the intent for that one
                // refresh instead of dropping it.
                if upcomingEvents.isEmpty, googleCalendarEnabled, isGoogleCalendarConnected {
                    DebugLogger.shared.log(.app, "Meeting reminder for \(eventID) deferred until the calendar refreshes")
                    pendingReminderJoinEventID = eventID
                    Task { await fetchUpcomingEvents() }
                } else {
                    DebugLogger.shared.log(.app, "Meeting reminder event \(eventID) is no longer available")
                }
                return
            }
            guard event.status.lowercased() != "cancelled", let end = event.endDate, end > Date() else { return }
            joinAndStartMeeting(from: event)
        case Self.meetingReminderNotNowAction:
            guard let eventID else { return }
            dismissedAutoStartEventIDs.insert(eventID)
            if pendingAutoStartEvent?.id == eventID {
                cancelAutoStartCountdown()
            }
            DebugLogger.shared.log(.app, "Meeting reminder dismissed: \(eventID)")
        default:
            break
        }
    }

    func requestQuestionNotificationPermission(completion: (@Sendable (Bool) -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { completion?(granted) }
        }
    }

    private func isAppInForeground() -> Bool {
        #if os(macOS)
        return NSApplication.shared.isActive
        #else
        return UIApplication.shared.applicationState == .active
        #endif
    }

    #if os(macOS)
    func presentRecordingNudge(
        _ nudge: RecordingNudge,
        duration: TimeInterval = AppState.recordingNudgeDuration
    ) {
        // Ending and transition decisions always outrank coaching guidance. The nudge is
        // deliberately ephemeral and never delays or mutates recording state.
        guard isRecording, smartMeetingPrompt == nil, endingGrace == nil else { return }
        recordingNudgeDismissTask?.cancel()
        recordingNudge = nudge
        let nudgeID = nudge.id
        let sleep = recordingNudgeSleep
        recordingNudgeDismissTask = Task { @MainActor [weak self] in
            await sleep(duration)
            guard !Task.isCancelled, self?.recordingNudge?.id == nudgeID else { return }
            self?.clearRecordingNudge()
        }
    }

    func dismissRecordingNudge() {
        clearRecordingNudge()
    }


    private func clearRecordingNudge() {
        recordingNudgeDismissTask?.cancel()
        recordingNudgeDismissTask = nil
        if recordingNudge != nil {
            recordingNudge = nil
        }
    }
    #endif

    /// "Don't remind me about these" from a nudge card: turns off that nudge kind's
    /// setting (the same toggle in Settings → Notifications, where it can be re-enabled)
    /// and dismisses the current card.
    func disableNudges(ofKind kind: RecordingNudge.Kind) {
        switch kind {
        case .question: notifyOnIncisiveQuestions = false
        case .monologue: notifyOnMonologue = false
        case .fillerRate: notifyOnHighFillerRate = false
        case .salesDetected: notifyOnSalesDetection = false
        }
        #if os(macOS)
        clearRecordingNudge()
        #endif
        DebugLogger.shared.log(.app, "Nudge kind disabled from card: \(kind)")
    }

    /// Primary action on the sales-detection nudge: turn on Sales (MEDDPICC) analysis
    /// and switch the insights view to it, exactly as the specialist insights menu does.
    func enableSalesAnalysisFromNudge() {
        setInsightModeEnabled(.meddpicc, enabled: true)
        insightsMode = .meddpicc
        #if os(macOS)
        clearRecordingNudge()
        #endif
        DebugLogger.shared.log(.app, "Sales analysis enabled from detection nudge")
    }

    /// Accumulate sales-vocabulary evidence from one finalized segment and suggest
    /// enabling Sales analysis once per meeting when it looks like a sales call.
    /// Cheap: a bounded phrase scan of the single new segment, no transcript re-reads.
    private func evaluateSalesDetection(for text: String) {
        guard notifyOnSalesDetection, !salesDetectionNudgeFired, !salesInsightsEnabled else { return }
        let matches = Self.salesSignalMatches(in: text)
        if !matches.isEmpty {
            salesDetectionSignalsSeen.formUnion(matches)
        }
        guard salesDetectionSignalsSeen.count >= Self.salesDetectionMinDistinctSignals else { return }
        // While the Jev classifier is answering, the phrase list stays silent: its false
        // positives (standups that say "deals" and "pricing") are what the classifier fixes.
        // Any classifier failure hands the decision straight back here.
        guard !Self.phraseHeuristicSuppressed(classifierActive: isJevSalesClassifierActive, classifierHealthy: jevSalesHealthy) else { return }
        fireSalesDetectionNudge(reason: "signals=\(salesDetectionSignalsSeen.sorted())")
    }

    /// The phrase heuristic yields to the classifier only while the classifier is on and
    /// has not failed this meeting.
    nonisolated static func phraseHeuristicSuppressed(classifierActive: Bool, classifierHealthy: Bool) -> Bool {
        classifierActive && classifierHealthy
    }

    private var isJevSalesClassifierActive: Bool {
        appMode == .managed && jevClassifierEnabled && minitiAPIService != nil
    }

    /// One nudge per meeting, suggest-only. Consume the once-per-meeting shot only when a
    /// surface actually accepted the alert — iOS declines foreground delivery, so the
    /// suggestion stays pending and lands when the app is next in the background.
    private func fireSalesDetectionNudge(reason: String) {
        let delivered = deliverLiveRecordingAlert(
            identifier: "miniti.nudge.sales.\(UUID().uuidString)",
            kind: .salesDetected,
            title: "sales conversation?",
            body: "this sounds like a sales call. enable live Sales (MEDDPICC) analysis for this meeting?"
        )
        guard delivered else { return }
        salesDetectionNudgeFired = true
        DebugLogger.shared.log(.app, "Sales detection nudge fired: \(reason)")
    }

    /// Fire when the last `jevSalesConsecutiveTicks` scores all clear the threshold.
    nonisolated static func shouldFireJevSalesNudge(scores: [Double], threshold: Double = jevSalesThreshold, consecutive: Int = jevSalesConsecutiveTicks) -> Bool {
        guard scores.count >= consecutive else { return false }
        return scores.suffix(consecutive).allSatisfy { $0 >= threshold }
    }

    /// The bounded state window for one sales tick: the last `jevSalesWindowSegments`
    /// non-empty finals as "Speaker N: text" lines, newest last.
    nonisolated static func jevSalesWindow(from segments: [LiveSegment], limit: Int = jevSalesWindowSegments) -> String {
        var lines: [String] = []
        for segment in segments.reversed() where segment.isFinal {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let label = DeepgramService.isMicAppSpeakerID(segment.speaker) ? "Mic\(segment.speaker - DeepgramService.micSpeakerID)" : "Remote\(segment.speaker)"
            lines.append("\(label): \(text)")
            if lines.count >= limit { break }
        }
        return lines.reversed().joined(separator: "\n")
    }

    /// Managed Jev sales judgment on the existing final-segment path: every
    /// `jevSalesTickSegments` new finals (and at least `jevSalesMinInterval` apart) send the
    /// recent window; two consecutive ticks over the threshold fire the same once-per-meeting
    /// nudge the heuristic uses. Failure marks the classifier unhealthy for this meeting.
    private func evaluateJevSalesDetection(finalCount: Int) {
        guard isJevSalesClassifierActive, jevSalesHealthy, isRecording,
              notifyOnSalesDetection, !salesDetectionNudgeFired, !salesInsightsEnabled,
              !jevSalesRequestInFlight else { return }
        guard finalCount >= jevSalesLastTickSegmentCount + Self.jevSalesTickSegments else { return }
        if let last = jevSalesLastRequestAt, Date().timeIntervalSince(last) < Self.jevSalesMinInterval { return }
        guard let minitiAPIService, let meetingID = currentMeeting?.id else { return }
        let window = Self.jevSalesWindow(from: liveSegments)
        guard !window.isEmpty else { return }
        jevSalesLastTickSegmentCount = finalCount
        jevSalesLastRequestAt = Date()
        jevSalesRequestInFlight = true
        let title = currentTitleSuffix
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.jevSalesRequestInFlight = false }
            do {
                let deviceId = DeviceIdentifier.getOrCreateDeviceId()
                let result = try await minitiAPIService.classifySalesConversation(deviceId: deviceId, meetingTitle: title, transcriptWindow: window)
                guard self.currentMeeting?.id == meetingID, self.isRecording else { return }
                self.jevSalesScores.append(result.isSales)
                if Self.shouldFireJevSalesNudge(scores: self.jevSalesScores), !self.salesDetectionNudgeFired, !self.salesInsightsEnabled {
                    self.fireSalesDetectionNudge(reason: "jev scores=\(self.jevSalesScores.suffix(3).map { String(format: "%.2f", $0) })")
                }
            } catch {
                guard self.currentMeeting?.id == meetingID else { return }
                self.jevSalesHealthy = false
                DebugLogger.shared.log(.app, "Jev sales classifier failed, phrase heuristic takes over this meeting: \(error.localizedDescription)")
            }
        }
    }

    /// Routes live questions/coaching without assuming that a frontmost Miniti window
    /// proves the relevant information is visible. On macOS the floating recording
    /// surface is primary while Miniti is active; Notification Center remains the
    /// background and disabled-surface fallback. iOS preserves its background-only rule.
    @discardableResult
    private func deliverLiveRecordingAlert(
        identifier: String,
        kind: RecordingNudge.Kind,
        title: String,
        body: String
    ) -> Bool {
        #if os(macOS)
        if MacNotificationRoutingPolicy.shouldUseFloatingNudge(
            isAppActive: isAppInForeground(),
            recordingIndicatorEnabled: showRecordingIndicator
        ) {
            presentRecordingNudge(
                RecordingNudge(id: identifier, kind: kind, title: title, message: body)
            )
            return true
        }
        #else
        guard !isAppInForeground() else { return false }
        #endif

        sendLocalNudge(identifier: identifier, title: title, body: body)
        return true
    }

    private func notifyNewHighPriorityQuestions(_ questions: [SuggestedQuestion]) {
        guard notifyOnIncisiveQuestions else { return }
        guard isRecording else { return }

        let newHighs = questions.filter { $0.isHighPriority && !notifiedQuestionIDs.contains($0.id) }
        guard let question = newHighs.first else { return }

        if let last = lastQuestionNotificationAt,
           Date().timeIntervalSince(last) < Self.questionNotificationMinInterval {
            // Still mark as seen so we don't surface them later once the cooldown lifts.
            for q in newHighs { notifiedQuestionIDs.insert(q.id) }
            return
        }

        guard deliverLiveRecordingAlert(
            identifier: "miniti.question.\(UUID().uuidString)",
            kind: .question,
            title: "incisive question",
            body: question.question
        ) else { return }

        lastQuestionNotificationAt = Date()
        for q in newHighs { notifiedQuestionIDs.insert(q.id) }
        DebugLogger.shared.log(.app, "Question notification fired: \(question.question.prefix(60))")
    }

    // MARK: - Upcoming Meeting Reminders

    /// Schedules local notifications ~60s before each upcoming calendar event.
    /// Always cancels previously-scheduled reminders first, so cancelled/rescheduled
    /// events don't fire stale notifications. Safe to call whenever `upcomingEvents`
    /// changes or the toggle flips.
    private var reminderGeneration = UUID()

    func rescheduleMeetingReminders() {
        reminderGeneration = UUID()
        let generation = reminderGeneration
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests()
            let delivered = await center.deliveredNotifications()
            guard let self, self.reminderGeneration == generation else { return }
            center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier)
                .filter { $0.hasPrefix("miniti.meeting-reminder.") })
            center.removeDeliveredNotifications(withIdentifiers: delivered.map(\.request.identifier)
                .filter { $0.hasPrefix("miniti.meeting-reminder.") })
            guard self.notifyOnUpcomingMeeting, self.googleCalendarEnabled, self.isGoogleCalendarConnected else { return }
            let now = Date()
            for event in self.upcomingEvents {
                guard self.reminderGeneration == generation else { return }
                guard event.id != self.currentMeeting?.calendarEventId,
                      event.status.lowercased() != "cancelled", !event.isAllDay,
                      let start = event.startDate else { continue }
                if self.currentMeeting != nil || self.isStartingMeeting {
                    guard start > now.addingTimeInterval(5 * 60) else { continue }
                }
                let interval = start.addingTimeInterval(-60).timeIntervalSince(now)
                guard interval > 0 else { continue }
                let content = UNMutableNotificationContent()
                content.title = "meeting in 1 minute"
                content.body = event.title
                content.sound = .default
                content.userInfo = ["eventID": event.id]
                content.categoryIdentifier = event.joinURL != nil
                    ? Self.meetingReminderWithLinkCategory : Self.meetingReminderNotesOnlyCategory
                let identifier = "miniti.meeting-reminder.\(generation.uuidString).\(event.id)"
                do {
                    try await center.add(.init(identifier: identifier, content: content,
                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)))
                } catch { DebugLogger.shared.log(.app, "Meeting reminder could not be scheduled") }
                if self.reminderGeneration != generation {
                    center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    center.removeDeliveredNotifications(withIdentifiers: [identifier])
                    return
                }
            }
        }
    }

    // MARK: - User-triggered investigations

    var canInvestigateCurrentConversation: Bool {
        !liveSegments.isEmpty && !privateModeEnabled
    }

    #if os(macOS)
    var investigationCodebaseFolderName: String? {
        guard !investigationCodebaseBookmark.isEmpty,
              let url = try? Self.resolveCodebaseBookmark(investigationCodebaseBookmark) else { return nil }
        return url.lastPathComponent
    }

    func setInvestigationCodebaseFolder(_ url: URL) throws {
        investigationCodebaseBookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    func clearInvestigationCodebaseFolder() {
        investigationCodebaseBookmark = Data()
    }
    #endif

    func dismissInvestigationSuggestion() {
        guard let suggestion = investigationSuggestion else { return }
        dismissedInvestigationSuggestionIDs.insert(suggestion.id)
        investigationSuggestion = nil
    }

    func triggerInvestigation(
        scope: InvestigationScope,
        focus: String? = nil
    ) {
        guard canInvestigateCurrentConversation else { return }
        activeInvestigationScope = scope
        activeInvestigationFocus = focus
            ?? investigationSuggestion?.focus
            ?? liveSegments.last?.text
            ?? "Investigate the main unresolved question in this conversation."
        investigationResult = nil
        investigationError = nil
        isInvestigationPresented = true
        dismissInvestigationSuggestion()
        startInvestigationTask()
    }

    func refreshInvestigation() {
        guard isInvestigationPresented, !activeInvestigationFocus.isEmpty else { return }
        startInvestigationTask()
    }

    func dismissInvestigation() {
        activeInvestigationTask?.cancel()
        activeInvestigationTask = nil
        investigationRequestID = nil
        isGeneratingInvestigation = false
        isInvestigationPresented = false
    }

    private func resetInvestigationState() {
        activeInvestigationTask?.cancel()
        activeInvestigationTask = nil
        investigationRequestID = nil
        investigationSuggestion = nil
        investigationResult = nil
        investigationError = nil
        isGeneratingInvestigation = false
        isInvestigationPresented = false
        activeInvestigationScope = .web
        activeInvestigationFocus = ""
        lastInvestigationEvaluatedFinalSegmentID = nil
        dismissedInvestigationSuggestionIDs = []
    }

    private func startInvestigationTask() {
        activeInvestigationTask?.cancel()
        let requestID = UUID()
        investigationRequestID = requestID
        isGeneratingInvestigation = false
        activeInvestigationTask = Task { @MainActor [weak self] in
            await self?.fetchInvestigation(requestID: requestID)
        }
    }

    private func fetchInvestigation(requestID: UUID) async {
        await withAIObservation(stage: "helper") {
            await observedFetchInvestigation(requestID: requestID)
        }
    }

    private func observedFetchInvestigation(requestID: UUID) async {
        guard investigationRequestID == requestID else { return }
        let meetingIDAtRequest = currentMeeting?.id
        let languageRevision = languageRequestRevision
        let scope = activeInvestigationScope
        let focus = activeInvestigationFocus
        let meetingContext = Self.investigationMeetingContext(
            meetingTitle: currentMeeting?.displayTitle ?? "Meeting",
            prepNotes: liveNotes,
            segments: liveSegments
        )
        guard !meetingContext.isEmpty else {
            investigationError = "not enough speech captured yet"
            return
        }

        isGeneratingInvestigation = true
        investigationError = nil

        var codebaseContext: String?
        var referencedFiles: [String] = []
        #if os(macOS)
        if scope == .codebase {
            guard !investigationCodebaseBookmark.isEmpty else {
                investigationError = "choose a codebase folder in Settings → AI first"
                isGeneratingInvestigation = false
                return
            }
            let bookmark = investigationCodebaseBookmark
            do {
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    let rootURL = try Self.resolveCodebaseBookmark(bookmark)
                    guard rootURL.startAccessingSecurityScopedResource() else {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    defer { rootURL.stopAccessingSecurityScopedResource() }
                    return try Self.buildCodebaseSnapshot(rootURL: rootURL, focus: focus)
                }.value
                guard languageRequestRevision == languageRevision, investigationRequestID == requestID, !Task.isCancelled else { return }
                codebaseContext = snapshot.context
                referencedFiles = snapshot.files
                guard !snapshot.context.isEmpty else {
                    investigationError = "no relevant readable source files were found in that folder"
                    isGeneratingInvestigation = false
                    return
                }
            } catch {
                guard languageRequestRevision == languageRevision, investigationRequestID == requestID, !Task.isCancelled else { return }
                investigationError = "couldn't read the selected codebase. choose it again in Settings"
                isGeneratingInvestigation = false
                return
            }
        }
        #elseif os(iOS)
        if scope == .codebase {
            investigationError = "codebase investigation is available on macOS"
            isGeneratingInvestigation = false
            return
        }
        #endif

        do {
            let result: InvestigationResult
            if appMode == .managed {
                guard let minitiAPIService else {
                    investigationError = "miniti's OpenAI service isn't available. try again"
                    isGeneratingInvestigation = false
                    return
                }
                result = try await minitiAPIService.generateInvestigation(
                    deviceId: DeviceIdentifier.getOrCreateDeviceId(),
                    focus: focus,
                    meetingContext: meetingContext,
                    scope: scope,
                    codebaseContext: codebaseContext,
                    referencedFiles: referencedFiles,
                    model: OpenAIModel.gpt54Mini.rawValue,
                    language: meetingLanguage
                )
            } else {
                guard let insightsService, !openaiApiKey.isEmpty else {
                    investigationError = "openai api key required in settings"
                    isGeneratingInvestigation = false
                    return
                }
                result = try await insightsService.generateInvestigation(
                    focus: focus,
                    meetingContext: meetingContext,
                    scope: scope,
                    codebaseContext: codebaseContext,
                    referencedFiles: referencedFiles,
                    model: .gpt54Mini,
                    apiKey: openaiApiKey,
                    language: meetingLanguage
                )
            }

            guard languageRequestRevision == languageRevision, investigationRequestID == requestID,
                  !Task.isCancelled,
                  currentMeeting?.id == meetingIDAtRequest, languageRevision == languageRequestRevision else {
                isGeneratingInvestigation = false
                return
            }
            if result.isEmpty {
                investigationError = "OpenAI returned no investigation result. try again"
            } else {
                investigationResult = result
            }
        } catch {
            guard languageRequestRevision == languageRevision, investigationRequestID == requestID,
                  !Task.isCancelled,
                  AIRequestDiagnostics.category(error) != "cancelled" else {
                reportAIRequestFailure(error, mode: "investigation", stage: "helper", category: investigationRequestID == requestID ? "cancelled" : "superseded")
                isGeneratingInvestigation = false
                return
            }
            investigationError = "couldn't investigate: \(error.localizedDescription.lowercased())"
            reportAIRequestFailure(error, mode: "investigation", stage: "helper")
        }
        if investigationRequestID == requestID {
            isGeneratingInvestigation = false
        }
    }

    private func evaluateInvestigationSuggestion() {
        guard isRecording, !privateModeEnabled,
              let lastFinal = liveSegments.last,
              lastFinal.id != lastInvestigationEvaluatedFinalSegmentID else { return }
        lastInvestigationEvaluatedFinalSegmentID = lastFinal.id

        var inspected = 0
        for segment in liveSegments.reversed() {
            guard segment.isFinal else { continue }
            inspected += 1
            if !dismissedInvestigationSuggestionIDs.contains(segment.id),
               let focus = Self.investigationFocus(from: segment.text) {
                investigationSuggestion = InvestigationSuggestion(id: segment.id, focus: focus)
                return
            }
            if inspected >= 6 { break }
        }
    }

    nonisolated static func investigationFocus(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 12 else { return nil }
        let normalized = trimmed.lowercased()

        let explicitPhrases = [
            "investigate", "research", "look into", "find out", "check whether",
            "figure out", "verify whether", "is it possible", "would it be possible",
            "what would it take", "would be cool if"
        ]
        let capabilityPhrases = [
            "can we build", "could we build", "can we implement", "could we implement",
            "can we integrate", "could we integrate", "can we automate", "could we automate",
            "can we support", "could we support", "can we fix", "could we fix",
            "is there a way", "is there some way"
        ]
        let diagnosticTerms = [
            "why does", "why is", "how could", "how can", "what causes",
            "feasible", "feasibility", "possible", "tradeoff", "cost", "impact"
        ]
        let looksExplicit = explicitPhrases.contains { normalized.contains($0) }
            || capabilityPhrases.contains { normalized.contains($0) }
        let looksDiagnostic = (normalized.contains("?") || normalized.hasPrefix("why") || normalized.hasPrefix("how"))
            && diagnosticTerms.contains { normalized.contains($0) }
        guard looksExplicit || looksDiagnostic else { return nil }
        return String(trimmed.prefix(280))
    }

    nonisolated static func investigationMeetingContext(
        meetingTitle: String,
        prepNotes: String,
        segments: [LiveSegment],
        maxCharacters: Int = 11_500
    ) -> String {
        let contextBudget = max(1_000, maxCharacters - 1_000)
        let perTurnLimit = min(2_500, max(500, contextBudget / 2))
        var recentLines: [String] = []
        var recentCharacterCount = 0

        for segment in segments.reversed() {
            guard segment.isFinal else { continue }
            let label = segment.speakerLabel
            let line = String("\(label): \(segment.text)".prefix(perTurnLimit))
            if !recentLines.isEmpty, recentCharacterCount + line.count > contextBudget { break }
            recentLines.append(line)
            recentCharacterCount += line.count + 1
            if recentLines.count >= 14 { break }
        }

        let trimmedPrep = prepNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        var context = "Meeting title\n\(meetingTitle)"
        if !trimmedPrep.isEmpty {
            context += "\n\nMeeting prep notes\n\(String(trimmedPrep.prefix(2_000)))"
        }
        if !recentLines.isEmpty {
            context += "\n\nRecent conversation\n\(recentLines.reversed().joined(separator: "\n"))"
        }
        return String(context.prefix(maxCharacters))
    }

    #if os(macOS)
    nonisolated private static func resolveCodebaseBookmark(_ data: Data) throws -> URL {
        var isStale = false
        return try URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    nonisolated static func buildCodebaseSnapshot(
        rootURL: URL,
        focus: String,
        maxCharacters: Int = 40_000,
        maxFiles: Int = 8
    ) throws -> CodebaseSnapshot {
        let allowedExtensions = Set([
            "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp",
            "ts", "tsx", "js", "jsx", "py", "go", "rs", "java", "kt", "kts",
            "rb", "php", "cs", "sql", "graphql", "json", "yaml", "yml", "toml", "md"
        ])
        let excludedDirectories = Set([
            ".git", ".build", ".swiftpm", "DerivedData", "node_modules", "Pods", "vendor", "dist", "build"
        ])
        let stopWords = Set([
            "could", "would", "should", "there", "their", "about", "which", "this", "that",
            "with", "from", "have", "what", "when", "where", "into", "some", "investigate"
        ])
        let tokens = Set(
            focus.lowercased()
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
                .filter { $0.count >= 3 && !stopWords.contains($0) }
        )

        struct Candidate {
            let relativePath: String
            let content: String
            let score: Int
        }

        // The enumerator does not follow a root that is itself a symlink (it lists nothing), and
        // under a symlinked parent (`/var/...`, every temporary folder on a Mac) it hands back
        // resolved paths (`/private/var/...`). So the walk starts at the resolved folder and the
        // relative path is taken against that same resolved root, never by counting characters.
        let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = resolvedRoot.path
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return CodebaseSnapshot(context: "", files: []) }

        var candidates: [Candidate] = []
        var inspectedFiles = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if excludedDirectories.contains(fileURL.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true,
                  values?.isSymbolicLink != true,
                  allowedExtensions.contains(fileURL.pathExtension.lowercased()),
                  (values?.fileSize ?? 0) <= 300_000 else { continue }
            inspectedFiles += 1
            if inspectedFiles > 1_200 { break }

            guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
                  let content = String(data: data, encoding: .utf8) else { continue }
            let resolvedPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            let relativePath = resolvedPath.hasPrefix(rootPath + "/")
                ? String(resolvedPath.dropFirst(rootPath.count + 1))
                : fileURL.lastPathComponent
            let lowerPath = relativePath.lowercased()
            let lowerContent = content.lowercased()
            var score = 0
            for token in tokens {
                if lowerPath.contains(token) { score += 12 }
                if lowerContent.contains(token) { score += 3 }
            }
            if ["readme.md", "agents.md", "package.json", "project.yml"].contains(lowerPath) {
                score += 1
            }
            guard score > 0 else { continue }
            candidates.append(Candidate(relativePath: relativePath, content: content, score: score))
        }

        candidates.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.relativePath < $1.relativePath
        }

        var blocks: [String] = []
        var files: [String] = []
        var usedCharacters = 0
        for candidate in candidates.prefix(maxFiles) {
            let excerpt = redactLikelySecrets(
                relevantCodeExcerpt(candidate.content, tokens: tokens, maxCharacters: 5_000)
            )
            let block = "FILE: \(candidate.relativePath)\n\(excerpt)"
            if !blocks.isEmpty, usedCharacters + block.count > maxCharacters { break }
            blocks.append(block)
            files.append(candidate.relativePath)
            usedCharacters += block.count + 2
        }
        return CodebaseSnapshot(context: blocks.joined(separator: "\n\n"), files: files)
    }

    nonisolated private static func relevantCodeExcerpt(
        _ content: String,
        tokens: Set<String>,
        maxCharacters: Int
    ) -> String {
        guard content.count > maxCharacters else { return content }
        let lower = content.lowercased()
        let positions = tokens.compactMap { lower.range(of: $0)?.lowerBound }
        guard let first = positions.min() else { return String(content.prefix(maxCharacters)) }
        let offset = lower.distance(from: lower.startIndex, to: first)
        let startOffset = max(0, offset - maxCharacters / 3)
        let start = content.index(content.startIndex, offsetBy: startOffset)
        return String(content[start...].prefix(maxCharacters))
    }

    nonisolated static func redactLikelySecrets(_ content: String) -> String {
        let sensitiveAssignment = try? NSRegularExpression(
            pattern: #"(?im)^(\s*(?:(?:let|var|const|static\s+let|static\s+var)\s+)?[\"']?[A-Za-z0-9_.-]*(?:api[_-]?key|access[_-]?token|auth[_-]?token|client[_-]?secret|password|private[_-]?key|token|secret)[\"']?\s*[:=]\s*)[^\r\n,}]+"#
        )
        let privateKeyBlock = try? NSRegularExpression(
            pattern: #"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----"#
        )

        var redacted = content
        if let sensitiveAssignment {
            let range = NSRange(redacted.startIndex..., in: redacted)
            redacted = sensitiveAssignment.stringByReplacingMatches(
                in: redacted,
                range: range,
                withTemplate: "$1[REDACTED]"
            )
        }
        if let privateKeyBlock {
            let range = NSRange(redacted.startIndex..., in: redacted)
            redacted = privateKeyBlock.stringByReplacingMatches(
                in: redacted,
                range: range,
                withTemplate: "[REDACTED PRIVATE KEY]"
            )
        }
        return redacted
    }
    #endif

    // MARK: - Real-time Nudges (monologue + filler rate)

    /// Permission request shared between question notifications and nudges.
    func requestNudgeNotificationPermission(completion: (@Sendable (Bool) -> Void)? = nil) {
        requestQuestionNotificationPermission(completion: completion)
    }

    func resetNudgeState() {
        lastMonologueNudgeAt = nil
        lastFillerNudgeAt = nil
        monologueNudgedForRun = false
        lastEvaluatedFinalSegmentID = nil
        cachedFillerTokensLanguage = nil
        cachedFillerTokens = []
        #if os(macOS)
        clearRecordingNudge()
        #endif
    }

    /// Returns the tokenized filler phrases for the given language, rebuilding the
    /// cache only when the language changes. Cache is cleared in `resetNudgeState()`
    /// so mid-meeting filler list edits are picked up on the next meeting.
    private func fillerTokens(for language: String) -> [[String]] {
        if cachedFillerTokensLanguage == language {
            return cachedFillerTokens
        }
        let tokens = TrainingFillerPreferences.currentFillers(for: language)
            .map { TrainingMetrics.tokenize($0) }
            .filter { !$0.isEmpty }
        cachedFillerTokensLanguage = language
        cachedFillerTokens = tokens
        return tokens
    }

    /// Called from the transcript finalization hot path after a new batch of final segments lands.
    /// Short-circuits aggressively — most calls return within a couple of property reads.
    func evaluateRealtimeNudges() {
        // Global gates
        guard isRecording else { return }
        guard notifyOnMonologue || notifyOnHighFillerRate else { return }

        // Find the most recent final segment to avoid re-evaluating the same batch twice.
        guard let lastFinal = liveSegments.last(where: { $0.isFinal }) else { return }
        guard lastFinal.id != lastEvaluatedFinalSegmentID else { return }
        lastEvaluatedFinalSegmentID = lastFinal.id

        // iOS keeps its existing background-only notification behavior. macOS routes
        // foreground guidance through the floating recording surface instead.
        #if os(iOS)
        if isAppInForeground() { return }
        #endif

        guard let targetSpeakerIDs = Self.realtimeNudgeTargetSpeakerIDs(
            lastFinalSpeaker: lastFinal.speaker,
            effectiveSelfSpeakerIDs: effectiveLiveSelfSpeakerIDs,
            explicitSelfSpeakerIDs: liveSelfSpeakerIDs,
            detectedSpeakers: detectedSpeakers,
            prefersSingleSpeakerFallback: Self.realtimeNudgesPreferSingleSpeakerFallback
        ) else {
            monologueNudgedForRun = false
            return
        }

        if notifyOnMonologue {
            evaluateMonologueNudge(targetSpeakers: targetSpeakerIDs)
        }
        if notifyOnHighFillerRate {
            evaluateFillerRateNudge(targetSpeakers: targetSpeakerIDs)
        }
    }

    private func evaluateMonologueNudge(targetSpeakers: Set<Int>) {
        if let last = lastMonologueNudgeAt,
           Date().timeIntervalSince(last) < Self.monologueNudgeMinInterval {
            return
        }

        // Walk backwards over liveSegments; accumulate contiguous target-speaker run.
        // Skip interim (non-final) segments; break on the first final from a different speaker.
        // This avoids allocating a filtered copy of `liveSegments` every new segment.
        var runWordCount = 0
        var runStartTimestamp: TimeInterval?
        var runEndTimestamp: TimeInterval?
        for seg in liveSegments.reversed() {
            guard seg.isFinal else { continue }
            if targetSpeakers.contains(seg.speaker) {
                let words = TrainingMetrics.tokenize(seg.text).count
                runWordCount += words
                runStartTimestamp = seg.timestamp
                if runEndTimestamp == nil { runEndTimestamp = seg.timestamp }
            } else {
                break
            }
        }

        guard let start = runStartTimestamp, let end = runEndTimestamp else {
            monologueNudgedForRun = false
            return
        }

        // Use recordingDuration as the right edge so we account for the time that has
        // elapsed since the last You segment finalized (still inside the same run).
        let runSeconds = max(recordingDuration - start, end - start)

        // Drop the latch as soon as the current contiguous run falls back below the
        // nudge threshold. This lets future speaker turns trigger again without
        // requiring platform-specific reset logic.
        if !Self.isEligibleMonologueRun(wordCount: runWordCount, runSeconds: runSeconds) {
            monologueNudgedForRun = false
            return
        }
        guard !monologueNudgedForRun else { return }

        _ = deliverLiveRecordingAlert(
            identifier: "miniti.nudge.monologue.\(UUID().uuidString)",
            kind: .monologue,
            title: "heads up",
            body: "you've been talking for a while. consider pausing to check in."
        )
        lastMonologueNudgeAt = Date()
        monologueNudgedForRun = true
        DebugLogger.shared.log(.app, "Monologue nudge fired: words=\(runWordCount) seconds=\(Int(runSeconds))")
    }

    private func evaluateFillerRateNudge(targetSpeakers: Set<Int>) {
        if let last = lastFillerNudgeAt,
           Date().timeIntervalSince(last) < Self.fillerNudgeMinInterval {
            return
        }

        let windowEnd = recordingDuration
        let windowStart = max(0, windowEnd - Self.fillerWindowSeconds)

        // Walk backwards over liveSegments and break out as soon as we cross the
        // window boundary — avoids filtering the whole segment array.
        var youWordCount = 0
        var fillerCount = 0
        var sawAnyWindowSegment = false
        for seg in liveSegments.reversed() {
            guard seg.isFinal else { continue }
            if seg.timestamp < windowStart { break }
            if seg.timestamp > windowEnd { continue }
            if !targetSpeakers.contains(seg.speaker) { continue }
            guard let language = SegmentLanguage(code: seg.languageCodeRaw, evidence: seg.languageEvidenceRaw)
                .metricLanguage(legacyLanguage: meetingLanguage) else { continue }
            let fillers = fillerTokens(for: language)
            sawAnyWindowSegment = true
            let tokens = TrainingMetrics.tokenize(seg.text)
            youWordCount += tokens.count
            fillerCount += TrainingMetrics.countFillerOccurrences(of: fillers, in: tokens).reduce(0, +)
        }
        guard sawAnyWindowSegment else { return }

        guard youWordCount >= Self.fillerWindowMinYouWords else { return }
        let windowMinutes = max(Self.fillerWindowSeconds / 60.0, 0.01)
        let fillersPerMinute = Double(fillerCount) / windowMinutes
        guard fillersPerMinute >= Self.fillerNudgeMinFillersPerMinute else { return }

        _ = deliverLiveRecordingAlert(
            identifier: "miniti.nudge.filler.\(UUID().uuidString)",
            kind: .fillerRate,
            title: "heads up",
            body: "you've used a lot of filler words recently (\(Int(fillersPerMinute.rounded()))/min)."
        )
        lastFillerNudgeAt = Date()
        DebugLogger.shared.log(.app, "Filler nudge fired: fillers=\(fillerCount) words=\(youWordCount) rate=\(String(format: "%.1f", fillersPerMinute))/min")
    }

    private func sendLocalNudge(identifier: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                DebugLogger.shared.log(.app, "Nudge notification failed: \(error.localizedDescription)")
            }
        }
    }

    #if os(iOS)
    nonisolated static let realtimeNudgesPreferSingleSpeakerFallback = true
    #else
    nonisolated static let realtimeNudgesPreferSingleSpeakerFallback = false
    #endif

    nonisolated static func realtimeNudgeTargetSpeakerIDs(
        lastFinalSpeaker: Int,
        effectiveSelfSpeakerIDs: Set<Int>,
        explicitSelfSpeakerIDs: Set<Int>,
        detectedSpeakers: Set<Int>,
        prefersSingleSpeakerFallback: Bool
    ) -> Set<Int>? {
        if effectiveSelfSpeakerIDs.contains(lastFinalSpeaker) {
            return effectiveSelfSpeakerIDs
        }

        guard prefersSingleSpeakerFallback else { return nil }
        guard explicitSelfSpeakerIDs.isEmpty else { return nil }
        guard detectedSpeakers.count <= 1 else { return nil }
        return [lastFinalSpeaker]
    }

    nonisolated static func isEligibleMonologueRun(wordCount: Int, runSeconds: TimeInterval) -> Bool {
        wordCount >= monologueMinWords && runSeconds >= monologueMinSeconds
    }

    nonisolated static func isFinalNonEmptyLiveSegment(_ segment: LiveSegment) -> Bool {
        segment.isFinal && !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated static func finalizedLiveSegmentCount(in liveSegments: [LiveSegment]) -> Int {
        liveSegments.lazy.filter(Self.isFinalNonEmptyLiveSegment).count
    }

    nonisolated static func finalizedLiveSegments(from liveSegments: [LiveSegment]) -> [LiveSegment] {
        liveSegments
            .lazy
            .filter(Self.isFinalNonEmptyLiveSegment)
            .sorted { $0.timestamp < $1.timestamp }
    }
}

// MARK: - App Store subscription and the server (3.11.0)

/// Where an App Store subscription stands with miniti's server for the account signed in now.
/// A value type with no StoreKit and no network in it, so every rule is tested directly.
///
/// None of these states is Pro. The plan, the limit and the minutes are only what the usage
/// answer says; `processed` means the server took the transaction, nothing more.
struct AppleEntitlementSync: Equatable {
    enum State: Equatable {
        /// Nothing has been sent for this sign-in.
        case idle
        /// Sent, no final answer yet. At most `confirmingLimit` seconds.
        case confirming
        /// The server processed it. What it decided is in the usage answer.
        case processed
        /// `409 subscription_owned_elsewhere`: the purchase belongs to another account.
        case ownedElsewhere
        /// Anything else after three attempts.
        case failed
    }

    /// One transaction for one sign-in. The signed text is compared whole: it changes when a
    /// subscription renews or is revoked, though the original transaction id stays the same.
    struct Work: Hashable {
        let signedTransaction: String
        let accountID: String
        let signInGeneration: Int
    }

    struct SignIn: Equatable {
        let accountID: String?
        let generation: Int
    }

    /// What one request to `/api/apple/verify` came back with.
    enum Answer: Equatable {
        case success
        case refused(status: Int, code: String)
        /// No answer with a code: offline, timed out, signing in failed, unreadable body.
        case unreachable
    }

    /// What the plan section shows beside the server's plan.
    enum Notice: Equatable {
        case none, confirming, ownedElsewhere, failed
    }

    static let maxAttempts = 3
    /// Seconds waited after the first and after the second failed attempt.
    static let retryDelays: [TimeInterval] = [2, 6]
    /// Three attempts of 7 seconds with waits of 2 and 6 fit inside the limit.
    static let attemptTimeout: TimeInterval = 7
    static let confirmingLimit: TimeInterval = 30
    static let ownedElsewhereCode = "subscription_owned_elsewhere"
    static let confirmingText = "Confirming your subscription…"
    static let failedText = "Purchase verified by Apple, but backend sync failed. Please try Restore Purchases."

    private(set) var state: State = .idle
    /// The work `state` describes.
    private(set) var subject: Work?
    private(set) var inProgress: Set<Work> = []
    /// In progress past the confirming limit.
    private(set) var expired: Set<Work> = []

    /// The state one answer leads to, or nil when another attempt is due. Only success and
    /// `409 subscription_owned_elsewhere` end early; `409 subscription_not_eligible` and every
    /// other refusal are tried again and end as `failed`.
    static func state(after answer: Answer, attempt: Int) -> State? {
        switch answer {
        case .success:
            return .processed
        case .refused(409, ownedElsewhereCode):
            return .ownedElsewhere
        case .refused, .unreachable:
            return attempt >= maxAttempts ? .failed : nil
        }
    }

    /// Up to three attempts at growing intervals. Nil when the sign-in changed on the way: the
    /// answer belongs to a previous account and is dropped. Not repeated after `failed`.
    @MainActor
    static func run(
        attempt: @MainActor (Int) async -> Answer,
        pause: @MainActor (TimeInterval) async -> Void,
        isCurrent: @MainActor () -> Bool,
        hasExpired: @MainActor () -> Bool = { false }
    ) async -> State? {
        for number in 1...maxAttempts {
            guard isCurrent() else { return nil }
            let answer = await attempt(number)
            guard isCurrent() else { return nil }
            if let state = state(after: answer, attempt: number) { return state }
            if hasExpired() { return .failed }
            await pause(retryDelays[min(number - 1, retryDelays.count - 1)])
        }
        return .failed
    }

    /// Start `work`. False when the identical work is already in progress, the only case that
    /// is skipped: a renewal or a revocation has a different signed text and is sent.
    mutating func begin(_ work: Work) -> Bool {
        guard inProgress.insert(work).inserted else { return false }
        subject = work
        state = .confirming
        return true
    }

    /// The confirming limit passed without a final answer.
    mutating func expire(_ work: Work) {
        guard inProgress.contains(work) else { return }
        expired.insert(work)
        if subject == work, state == .confirming { state = .failed }
    }

    /// `work` ended with `result` (nil: abandoned). False when the answer is discarded because
    /// the account or its credential is no longer the one that asked.
    mutating func finish(_ work: Work, with result: State?, currentAccountID: String?, currentSignInGeneration: Int) -> Bool {
        inProgress.remove(work)
        expired.remove(work)
        guard let result, work.accountID == currentAccountID, work.signInGeneration == currentSignInGeneration else {
            if subject == work {
                subject = nil
                state = .idle
            }
            return false
        }
        // An older transaction answering while a newer one is in progress does not speak for it.
        if subject == work { state = result }
        return true
    }

    /// The account changed, went away, or signed in again: nothing known about the previous
    /// sign-in carries over.
    mutating func signInChanged(accountID: String?, signInGeneration: Int) {
        let belongs: (Work) -> Bool = { $0.accountID == accountID && $0.signInGeneration == signInGeneration }
        inProgress = inProgress.filter(belongs)
        expired = expired.filter(belongs)
        if let subject, belongs(subject) { return }
        subject = nil
        state = .idle
    }

    /// A pending or refused state never reads as Pro, and once the server says Pro there is
    /// nothing left to say.
    static func notice(state: State, serverSaysPro: Bool) -> Notice {
        guard !serverSaysPro else { return .none }
        switch state {
        case .idle, .processed: return .none
        case .confirming: return .confirming
        case .ownedElsewhere: return .ownedElsewhere
        case .failed: return .failed
        }
    }
}

#if os(iOS)
@MainActor
final class AppStoreSubscriptionService: ObservableObject {
    enum PurchaseState {
        case idle
        case purchasing
        case pending
        case purchased
        case failed
    }
    
    static let proMonthlyProductID = "com.miniti.mobile.pro.monthlysub"
    
    @Published private(set) var proMonthlyProduct: Product?
    @Published private(set) var hasActiveSubscription = false
    @Published private(set) var lastVerifiedTransactionJWS: String?
    @Published private(set) var purchaseState: PurchaseState = .idle
    @Published var purchaseErrorMessage: String?
    /// Called with the whole signed transaction each time the App Store reports one for Pro:
    /// an update (a renewal or a revocation) and the active entitlement. The receiver sends
    /// it to the server; this service only knows StoreKit.
    var onSignedTransaction: (@MainActor (String) -> Void)?
    
    private var updatesTask: Task<Void, Never>?
    
    init() {
        updatesTask = Task { [weak self] in
            await self?.listenForTransactionUpdates()
        }
        
        Task {
            await loadProducts()
            await refreshEntitlementStatus()
        }
    }
    
    func loadProducts() async {
        do {
            let products = try await Product.products(for: [Self.proMonthlyProductID])
            proMonthlyProduct = products.first
            if proMonthlyProduct != nil {
                DebugLogger.shared.log(.app, "StoreKit product loaded: \(Self.proMonthlyProductID)")
            } else {
                DebugLogger.shared.log(.app, "StoreKit product NOT FOUND: \(Self.proMonthlyProductID) (returned \(products.count) products)")
            }
        } catch {
            purchaseErrorMessage = "Failed to load subscriptions."
            purchaseState = .failed
            DebugLogger.shared.log(.app, "StoreKit products load FAILED: \(error.localizedDescription)")
        }
    }
    
    func purchaseProMonthly() async -> Bool {
        purchaseErrorMessage = nil
        purchaseState = .purchasing
        
        if proMonthlyProduct == nil {
            DebugLogger.shared.log(.app, "StoreKit product nil at purchase time, reloading...")
            await loadProducts()
        }
        
        guard let proMonthlyProduct else {
            purchaseState = .failed
            purchaseErrorMessage = "Pro subscription is unavailable right now."
            DebugLogger.shared.log(.app, "StoreKit purchase aborted: product still nil after reload")
            return false
        }
        
        do {
            let result = try await proMonthlyProduct.purchase()
            switch result {
            case .success(let verification):
                guard case .verified(let transaction) = verification else {
                    purchaseState = .failed
                    purchaseErrorMessage = "Purchase verification failed."
                    return false
                }
                lastVerifiedTransactionJWS = verification.jwsRepresentation
                await transaction.finish()
                await refreshEntitlementStatus()
                if hasActiveSubscription {
                    purchaseState = .purchased
                    return true
                } else {
                    purchaseState = .failed
                    purchaseErrorMessage = "Purchase completed, but entitlement is not active yet."
                    return false
                }
            case .pending:
                purchaseState = .pending
                return false
            case .userCancelled:
                purchaseState = .idle
                return false
            @unknown default:
                purchaseState = .failed
                purchaseErrorMessage = "Unknown purchase result."
                return false
            }
        } catch {
            purchaseState = .failed
            purchaseErrorMessage = error.localizedDescription
            DebugLogger.shared.log(.app, "StoreKit purchase FAILED: \(error.localizedDescription)")
            return false
        }
    }
    
    func restorePurchases() async -> Bool {
        purchaseErrorMessage = nil
        do {
            try await AppStore.sync()
            await refreshEntitlementStatus()
            return hasActiveSubscription
        } catch {
            purchaseErrorMessage = "Restore failed. Please try again."
            purchaseState = .failed
            DebugLogger.shared.log(.app, "StoreKit restore FAILED: \(error.localizedDescription)")
            return false
        }
    }
    
    func refreshEntitlementStatus() async {
        let now = Date()
        var active = false
        var activeJWS: String?
        
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            guard transaction.productID == Self.proMonthlyProductID else { continue }
            guard transaction.revocationDate == nil else { continue }
            if let expirationDate = transaction.expirationDate, expirationDate <= now {
                continue
            }
            active = true
            activeJWS = result.jwsRepresentation
            break
        }
        
        hasActiveSubscription = active
        lastVerifiedTransactionJWS = activeJWS
        if let activeJWS { onSignedTransaction?(activeJWS) }
    }
    
    /// Returns the active verified App Store entitlement JWS for Pro, if present.
    func activeProTransactionJWS() async -> String? {
        await refreshEntitlementStatus()
        return lastVerifiedTransactionJWS
    }
    
    private func listenForTransactionUpdates() async {
        for await result in Transaction.updates {
            guard case .verified(let transaction) = result else { continue }
            await transaction.finish()
            // The update itself goes to the server, active or not: a revocation or an expiry
            // is no longer among the current entitlements read below.
            if transaction.productID == Self.proMonthlyProductID {
                onSignedTransaction?(result.jwsRepresentation)
            }
            await refreshEntitlementStatus()
        }
    }
}
#endif


/// Bounded recognition-trouble evidence, never a guessed acoustic language.
nonisolated struct LanguageTroubleEvidence {
    var dismissed = false
    private var generation: UInt64?
    private var samples: [String: [TimeInterval]] = [:]
    private var lastSuggestion: TimeInterval?
    private var suggested = false
    mutating func resetEvidence() { samples.removeAll(); suggested = false }
    mutating func observe(text: String, confidence: Double, time: TimeInterval,
                          generation: UInt64, source: String, automatic: Bool) -> Bool {
        if self.generation != generation { self.generation = generation; resetEvidence() }
        guard !automatic, !dismissed else { resetEvidence(); return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return suggested }
        guard confidence.isFinite, confidence > 0, confidence < 0.65 else {
            samples[source] = []; return suggested
        }
        var recent = (samples[source] ?? []).filter { time - $0 <= 30 }
        if recent.last != time { recent.append(time) }
        samples[source] = Array(recent.suffix(16))
        if recent.count >= 3, time - (recent.first ?? time) >= 10,
           lastSuggestion.map({ time - $0 >= 60 }) ?? true {
            suggested = true; lastSuggestion = time
        }
        return suggested
    }
}
