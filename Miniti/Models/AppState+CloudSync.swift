import Foundation
import CryptoKit
import SwiftData

enum CloudExclusionPolicy {
    static func matchingRule(title: String?, rules: [String]) -> String? {
        guard let title else { return nil }
        return rules.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && title.range(of: $0, options: [.caseInsensitive, .literal]) != nil }
    }

    static func excluded(privateMode: Bool, title: String?, rules: [String]) -> Bool {
        if privateMode { return true }
        return matchingRule(title: title, rules: rules) != nil
    }
}

struct MeetingCloudFeedback: Identifiable {
    let id = UUID()
    let meetingID: UUID
    let message: String
}

enum MeetingCloudPrivacyPresentation {
    static func removalStatus(pause: CloudSyncPause?, retrying: Bool) -> String {
        switch pause {
        case nil:
            return retrying
                ? "Cloud copy removal is waiting to retry. miniti will try again automatically."
                : "Removing the cloud copy automatically. This meeting stays on this device."
        case .off: return "Cloud copy removal is pending. Turn on cloud sync in Settings, Cloud to finish. This meeting will stay Local."
        case .notManaged: return "Cloud copy removal is pending. Switch to your managed Pro account to finish."
        case .notPro: return "Cloud copy removal is pending. Cloud sync needs Pro to finish."
        case .notEnrolled, .deviceRemoved: return "Cloud copy removal is pending. Sign in to your account to finish."
        case .privateMode: return "Cloud copy removal is pending. It will resume automatically when private mode is off."
        case .offline: return "Cloud copy removal is pending. miniti will retry automatically when your connection returns."
        case .unavailable, .notAvailableYet: return "Cloud copy removal is pending. miniti will retry automatically when cloud sync is available."
        }
    }

    static func uploadStatus(pause: CloudSyncPause?) -> String {
        switch pause {
        case nil: return "Waiting to put on the cloud"
        case .off: return "Cloud sync is off. This meeting can sync when you enable it."
        case .notManaged: return "This meeting can sync with a managed Pro account."
        case .notPro: return "This meeting can sync when this account has Pro."
        case .notEnrolled, .deviceRemoved: return "Sign in to sync this meeting."
        case .privateMode: return "Cloud sync is paused in private mode."
        case .offline: return "Waiting for a connection to sync this meeting."
        case .unavailable, .notAvailableYet: return "Cloud sync is currently unavailable."
        }
    }

    static func needsRemoval(knownCopy: Bool, uploadInFlight: Bool, canSync: Bool, finished: Bool) -> Bool {
        knownCopy || uploadInFlight || (canSync && finished)
    }
}

enum CloudRuleValidation {
    static func problem(_ input: String, existing: [String]) -> String? {
        let rule = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if rule.isEmpty { return "Enter part of a calendar meeting title." }
        if rule.count > 120 { return "Use 120 characters or fewer." }
        if existing.contains(where: { $0.caseInsensitiveCompare(rule) == .orderedSame }) { return "That rule already exists." }
        if existing.count >= 30 { return "You can keep up to 30 rules. Remove one to add another." }
        return nil
    }
}

extension AppState {
    func cloudExclusionForNextMeeting(event: MinitiAPIService.CalendarEvent? = nil) -> Bool {
        CloudExclusionPolicy.excluded(privateMode: privateModeEnabled, title: event?.title, rules: cloudExclusionRules)
    }

    func applyLateCalendarCloudExclusion() {
        guard isRecording, activeMeetingCloudOverride == nil, let meeting = currentMeeting, !meeting.syncExcluded,
              let event = selectedCalendarEvent,
              CloudExclusionPolicy.excluded(privateMode: privateModeEnabled, title: event.title, rules: cloudExclusionRules) else { return }
        // The row is still live and ineligible for upload. Persist the sticky decision
        // through the same save path used by the History action, before finalisation.
        if modelContext != nil { setMeetingExcludedFromCloud(meeting, excluded: true) }
        else { meeting.syncExcluded = true }
    }
}
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Cloud sync wiring (3.0.0): when the engine may run, what it reads and writes, and the
/// Settings → Cloud actions. Everything here is a no-op while `cloudSyncEnabled` is false.
extension AppState: CloudSyncHost {
    // MARK: Host

    func configureMeetingOwnership() {
        guard let modelContext else { return }
        if meetingAccountCopies?.context !== modelContext {
            let copies = MeetingAccountCopies(context: modelContext) { [weak self] mutate in self?.cloudCommit(mutate) ?? false }
            copies.maySettle = { [weak self] meeting in
                guard let self else { return false }
                return self.maySettleAccountCopy(meeting)
            }
            copies.willReidentify = { [weak self] id in self?.deliveryOutbox.removeAll(forMeeting: id) ?? false }
            copies.didDefer = { [weak self] destination, source in self?.cloudSync.deferAccountCopy(destination: destination, source: source) }
            copies.didReidentify = { [weak self] old, new in
                if self?.pendingOpenSavedMeetingID == old { self?.pendingOpenSavedMeetingID = new }
                NotificationCenter.default.post(name: .minitiMeetingReidentified, object: nil, userInfo: ["old": old, "new": new])
            }
            copies.didChange = { [weak self] in
                self?.objectWillChange.send()
                NotificationCenter.default.post(name: .minitiMeetingsImported, object: nil)
            }
            meetingAccountCopies = copies
        }
        meetingOwnership.configure(context: modelContext) { [weak self] mutate in self?.cloudCommit(mutate) ?? false }
        _ = meetingOwnership.observe(account: clientAuthManager.status.accountID)
        refreshMeetingOwnership()
    }

    func refreshMeetingOwnership() {
        let account = clientAuthManager.status.accountID
        let freshReady = usageInfo?.ownershipStatusUnavailable != true &&
            ((usageInfo?.dataOwnershipPolicy != nil) ||
             (usageInfo?.meetingOwnership?.revision == 1 && usageInfo?.meetingOwnership?.ready == true) ||
             (usageInfo?.integrationOwnership?.revision == 1 && usageInfo?.integrationOwnership?.ready == true))
        guard meetingOwnership.observe(account: account, latch: freshReady) else { return }
        guard meetingOwnership.active, !meetingOwnership.ready(for: account), let account,
              appMode == .managed else {
            meetingOwnershipRefreshTask?.cancel()
            meetingOwnershipRefreshTask = nil
            meetingOwnershipRefreshIdentity = nil
            return
        }
        let identity = MeetingOwnershipRequestIdentity(account: account, credential: clientAuthManager.credentialGeneration)
        if meetingOwnershipRefreshIdentity == identity { return }
        let loadManifest: () async throws -> CloudManifest
        if let injected = meetingOwnershipManifestForTesting { loadManifest = injected }
        else {
            guard !Self.isRunningUnderXCTest, let service = minitiAPIService else { return }
            loadManifest = { try await service.manifest() }
        }
        meetingOwnershipRefreshTask?.cancel()
        meetingOwnershipRefreshIdentity = identity
        meetingOwnershipRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if meetingOwnershipRefreshIdentity == identity {
                    meetingOwnershipRefreshTask = nil
                    meetingOwnershipRefreshIdentity = nil
                }
            }
            _ = await meetingOwnership.initialize(account: account, stillAuthorized: {
                self.clientAuthManager.status.accountID == account && self.clientAuthManager.credentialGeneration == identity.credential
            }, manifest: loadManifest)
            refreshCloudSyncState()
        }
    }

    var cloudOwnershipActive: Bool { meetingOwnership.active }
    // A failed capability read blocks changed-account transitions, not already scoped sync.
    var cloudOwnershipReady: Bool { meetingAccountCopies?.blocked != true && meetingOwnership.ready(for: cloudAccountID) }
    func cloudReconcileOwnershipIdentity() {
        meetingAccountCopies?.retryCommit()
        refreshMeetingOwnership()
    }

    func maySettleAccountCopy(_ meeting: Meeting) -> Bool {
        meeting.id != cloudUploadProtectedMeetingID && !finalizingInsightMeetingIDs.contains(meeting.id)
    }

    func cloudProcessAccountCopies() async throws {
        guard cloudOwnershipActive, cloudOwnershipReady, cloudPauseReason == nil,
              let account = cloudAccountID, let service = minitiAPIService, let copies = meetingAccountCopies else { return }
        let credential = clientAuthManager.credentialGeneration
        try await copies.process(account: account, credential: credential, transport: service, isCurrent: {
            self.cloudOwnershipReady && self.cloudPauseReason == nil && self.clientAuthManager.status.accountID == account &&
                self.clientAuthManager.credentialGeneration == credential
        }, maySend: { self.maySettleAccountCopy($0) && !self.isMeetingDeleted($0.id) }, preserveFolder: preserveCopiedFolder)
    }

    func cloudReconcileAccountCopy(_ state: CloudMeetingState) throws -> Bool {
        guard cloudOwnershipActive, cloudOwnershipReady, let account = cloudAccountID, let copies = meetingAccountCopies else { return false }
        return try copies.reconcile(state, account: account, preserveFolder: preserveCopiedFolder)
    }

    private func preserveCopiedFolder(_ copy: MeetingAccountCopy, _ meeting: Meeting) -> Bool {
        guard let id = meeting.folderID else { return true }
        if meetingFolders.folder(id) != nil { return true }
        guard let json = copy.folderJSON, var folder = try? JSONDecoder().decode(MeetingFolder.self, from: Data(json.utf8)), folder.id == id else { return false }
        folder.localOnly = true
        return meetingFolders.edit(folder)
    }

    func cloudAllows(_ meeting: Meeting) -> Bool { meetingOwnership.allows(meeting, account: cloudAccountID) }
    func cloudAllows(_ tombstone: MeetingTombstone) -> Bool { meetingOwnership.allows(tombstone, account: cloudAccountID) }


    var cloudModelContext: ModelContext? { modelContext }

    var liveMeetingID: UUID? { currentMeeting?.id }

    var cloudUploadProtectedMeetingID: UUID? {
        guard isStartingMeeting || isRecording || isResumingRecording || isFinalizingMeeting else { return nil }
        return currentMeeting?.id
    }

    func cloudProtectsIncoming(_ id: UUID) -> Bool {
        currentMeeting?.id == id || finalizingInsightMeetingIDs.contains(id)
    }

    var cloudAccountID: String? { clientAuthStatus.accountID }

    /// Nil when every gate is open: switch on, managed mode, enrolled, private mode off, Pro.
    var cloudPauseReason: CloudSyncPause? {
        if !cloudSyncEnabled { return .off }
        if appMode != .managed { return .notManaged }
        if !clientAuthStatus.isEnrolled { return .notEnrolled }
        if privateModeEnabled { return .privateMode }
        if !isPro { return .notPro }
        return nil
    }

    func cloudRemoveLocally(_ meeting: Meeting) {
        noteMeetingDeleted(meeting, createTombstone: false)
        modelContext?.delete(meeting)
    }

    func cloudCommit(_ mutate: @escaping () -> Void) -> Bool {
        commit(.cloudSync, mutate: mutate)
    }

    func cloudFetchMeetings(_ descriptor: FetchDescriptor<Meeting>) -> [Meeting]? {
        fetchMeetings(.cloudSync, descriptor: descriptor)
    }

    func cloudFetchTombstones() -> [MeetingTombstone]? {
        guard let modelContext else { return nil }
        return load(.cloudSync) { try modelContext.fetch(FetchDescriptor<MeetingTombstone>()) }
    }

    func cloudDidInsertMeetings(_ meetings: [Meeting]) {
        #if os(macOS)
        if autoExportMarkdown {
            for meeting in meetings where !isMeetingDeleted(meeting.id) {
                exportMeetingAsMarkdownFile(markdown: meeting.fullMeetingAsMarkdown(), meeting: meeting)
            }
        }
        #endif
        NotificationCenter.default.post(name: .minitiMeetingsImported, object: nil)
    }

    func cloudDidChangeMeetings(_ updated: [Meeting]) {
        #if os(macOS)
        // Pulled edits refresh the markdown file the same way an insight update from History does.
        if autoExportMarkdown {
            for meeting in updated where !isMeetingDeleted(meeting.id) {
                exportMeetingAsMarkdownFile(markdown: meeting.fullMeetingAsMarkdown(), meeting: meeting)
            }
        }
        #endif
        NotificationCenter.default.post(name: .minitiMeetingsImported, object: nil)
    }

    func cloudTierChanged(isPro: Bool) {
        if !isPro { Task { await refreshUsage() } }
    }

    // MARK: Lifecycle

    /// Called when the model context arrives; also safe to call again.
    func configureCloudSyncIfNeeded() {
        guard !ScreenshotMode.isActive else { return }
        // The test host is the real app on the real store, with the Mac's own credentials. Its
        // own instance must never sync that store from a second process while the installed
        // app is open (the engine tests drive `CloudSyncEngine` directly with a fake host).
        guard !Self.isRunningUnderXCTest else { return }
        cloudSync.host = self
        if cloudSync.transport == nil {
            if minitiAPIService == nil { minitiAPIService = MinitiAPIService() }
            cloudSync.transport = minitiAPIService
        }
        cloudSync.start()
        if cloudPauseReason == nil { cloudSync.kick(reason: "launch") }
    }

    /// Re-evaluate after any gate moved (switch, mode, enrollment, private mode, tier).
    func refreshCloudSyncState() {
        cloudSync.refreshPause()
    }

    /// App became active: push anything pending and pull what the other devices did.
    func kickCloudSync(reason: String) {
        guard cloudPauseReason == nil else { return }
        cloudSync.kick(reason: reason)
    }

    // MARK: Settings actions

    enum CloudSwitchSource {
        case user
        /// Another device changed the account's switch.
        case account
        /// This device was on while its account said off, with no change to follow.
        case accountDisagreement
    }

    /// The switch. A person's flip is also written to the account (3.3.0), so every other
    /// device follows; a flip that follows the account is not written back.
    func setCloudSyncEnabled(_ on: Bool, source: CloudSwitchSource = .user) {
        cloudSyncEnabled = on
        refreshCloudSyncState()
        if on {
            configureCloudSyncIfNeeded()
            cloudSync.kick(reason: "enabled")
        }
        DebugLogger.shared.log(.app, "Cloud sync \(on ? "on" : "off")\(source == .user ? "" : " (follows the account)")")
        if source == .account {
            cloudSync.note(.info, on ? "Cloud on" : "Cloud off", "turned \(on ? "on" : "off") on another device")
        } else if source == .accountDisagreement {
            cloudSync.note(.info, "Cloud off", "this account has cloud sync off")
        } else if appMode == .managed {
            // Marked pending now, not when the write starts: a usage check that lands in
            // between must see this device's own choice and leave it alone.
            if let account = cloudAccountID { UserDefaults.standard.set(on, forKey: Self.cloudFlagPendingKey(account)) }
            pushCloudAccountFlag(on)
        }
    }

    // MARK: One switch per account (3.3.0)

    enum CloudAccountFlagAction: Equatable {
        case none
        /// The account already says what this device has; remember the version.
        case acknowledge
        /// Write this device's choice to the account.
        case push(Bool)
        /// Take the account's choice on this device.
        case follow(Bool)
        /// Turn off because the account says off, with no newer version to follow.
        case settleOff
    }

    /// What to do with the account's cloud switch after a usage check (`cloud_enabled`,
    /// `cloud_version` on `/api/usage`).
    ///
    /// - `pending` is a choice this device made that the account has not confirmed yet
    ///   (offline, failed write): it wins until it lands, so a flip made offline is never undone
    ///   by a stale server value.
    /// - An unset account (nil: created before 3.3.0, or new) learns this device's switch when
    ///   it is on; an off device teaches nothing, so a free account never writes anything.
    /// - A version this device has not applied means another device changed the switch:
    ///   follow it. "On" waits for Pro and the end of private mode, and leaves the version
    ///   unapplied so the next usage check tries again; "off" always applies.
    /// - At the version this device already applied, with nothing pending, a device that
    ///   is on while its account says off turns off (3.10.0 CS1.4). That state has no
    ///   owner, and off is the safe direction: nothing is uploaded that the account said
    ///   to stop. The opposite case, off while the account says on, stays as it is. An
    ///   answer older than the applied version is stale and changes nothing.
    nonisolated static func cloudAccountFlagAction(
        localOn: Bool, pending: Bool?, serverEnabled: Bool?, serverVersion: Int, appliedVersion: Int,
        isPro: Bool, privateMode: Bool
    ) -> CloudAccountFlagAction {
        if let pending { return .push(pending) }
        guard let serverEnabled else { return localOn ? .push(true) : .none }
        guard serverVersion > appliedVersion else {
            return serverVersion == appliedVersion && localOn && !serverEnabled ? .settleOff : .none
        }
        if serverEnabled == localOn { return .acknowledge }
        if serverEnabled { return isPro && !privateMode ? .follow(true) : .none }
        return .follow(false)
    }

    /// Per account, so joining another account starts from "never applied" without any reset.
    private static func cloudFlagVersionKey(_ account: String) -> String { "cloudSync.accountFlag.version.\(account)" }
    private static func cloudFlagPendingKey(_ account: String) -> String { "cloudSync.accountFlag.pending.\(account)" }

    /// The number for this device's next account switch write: the clock in milliseconds,
    /// or one more than the last number used if the clock has not moved past it.
    nonisolated static func nextCloudFlagIntent(account: String, now: Date = Date(), defaults: UserDefaults = .standard) -> Int64 {
        let key = "cloudSync.accountFlag.intent.\(account)"
        let last = (defaults.object(forKey: key) as? NSNumber)?.int64Value ?? 0
        let next = max(Int64(now.timeIntervalSince1970 * 1000), last + 1)
        defaults.set(NSNumber(value: next), forKey: key)
        return next
    }

    /// Never number a write at or below one the server has already accepted from this device.
    nonisolated static func noteCloudFlagIntent(_ accepted: Int64, account: String, defaults: UserDefaults = .standard) {
        let key = "cloudSync.accountFlag.intent.\(account)"
        let last = (defaults.object(forKey: key) as? NSNumber)?.int64Value ?? 0
        if accepted > last { defaults.set(NSNumber(value: accepted), forKey: key) }
    }

    /// Runs after every successful usage check.
    func applyAccountCloudFlag() {
        guard appMode == .managed, let usage = usageInfo, let account = cloudAccountID else { return }
        let defaults = UserDefaults.standard
        let version = usage.cloudVersion ?? 0
        let action = Self.cloudAccountFlagAction(
            localOn: cloudSyncEnabled,
            pending: defaults.object(forKey: Self.cloudFlagPendingKey(account)) as? Bool,
            serverEnabled: usage.cloudEnabled,
            serverVersion: version,
            appliedVersion: defaults.integer(forKey: Self.cloudFlagVersionKey(account)),
            isPro: isPro,
            privateMode: privateModeEnabled
        )
        switch action {
        case .none:
            break
        case .acknowledge:
            defaults.set(version, forKey: Self.cloudFlagVersionKey(account))
        case .push(let on):
            // Several usage checks finish close together at launch. The writer sends one.
            pushCloudAccountFlag(on)
        case .follow(let on):
            defaults.set(version, forKey: Self.cloudFlagVersionKey(account))
            setCloudSyncEnabled(on, source: .account)
        case .settleOff:
            setCloudSyncEnabled(false, source: .accountDisagreement)
        }
    }

    /// Write this device's choice to the account. The choice stays marked pending until the
    /// server confirms it, and `applyAccountCloudFlag` retries a pending one at every usage check.
    ///
    /// The account and credential are fixed here, when the choice is made, not when the
    /// request is sent: a write queued for one account is never sent as another. Writes go
    /// out one at a time in the order the choices were made (`AccountCloudSwitchWriter`),
    /// so the server cannot apply an older choice after a newer one.
    func pushCloudAccountFlag(_ on: Bool) {
        guard appMode == .managed, let account = cloudAccountID else { return }
        UserDefaults.standard.set(on, forKey: Self.cloudFlagPendingKey(account))
        guard let api = minitiAPIService else { return }
        let owner = AccountCloudSwitchWriter.Owner(account: account, generation: clientAuthManager.credentialGeneration)
        cloudFlagWriter.request(on, owner: owner,
            currentOwner: { [weak self] in
                guard let self, self.appMode == .managed, let account = self.cloudAccountID else { return nil }
                return .init(account: account, generation: self.clientAuthManager.credentialGeneration)
            },
            write: { on, owner in
                // Numbered when it is sent, so a retry is above the attempt it replaces.
                let intent = Self.nextCloudFlagIntent(account: owner.account)
                do {
                    return try await api.setAccountCloud(enabled: on, accountID: owner.account, credentialGeneration: owner.generation, intent: intent)
                } catch let stale as AccountCloudWriteStale {
                    // This device's clock went back, or its counter was reset: move past
                    // what the server has, so the retry at the next usage check is accepted.
                    Self.noteCloudFlagIntent(stale.lastIntent, account: owner.account)
                    throw stale
                }
            },
            finished: { [weak self] outcome in self?.cloudFlagWriteFinished(outcome) })
    }

    private func cloudFlagWriteFinished(_ outcome: AccountCloudSwitchWriter.Outcome) {
        switch outcome {
        case .confirmed(let on, let owner, let version):
            let defaults = UserDefaults.standard
            // The pending mark is this device's latest choice. It is cleared only by the
            // write that carried that same choice, with nothing newer waiting behind it.
            if (defaults.object(forKey: Self.cloudFlagPendingKey(owner.account)) as? Bool) == on {
                defaults.removeObject(forKey: Self.cloudFlagPendingKey(owner.account))
                defaults.set(version, forKey: Self.cloudFlagVersionKey(owner.account))
            }
            DebugLogger.shared.log(.app, "Cloud switch \(on ? "on" : "off") written to the account (version \(version))")
        case .superseded(let on):
            DebugLogger.shared.log(.app, "Cloud switch \(on ? "on" : "off") written, with a newer choice still to send")
        case .dropped:
            DebugLogger.shared.log(.app, "Cloud switch write dropped: the account or sign-in changed before it was sent")
        case .failed(let error as AccountCloudWriteStale):
            DebugLogger.shared.log(.app, "Cloud switch write refused: the server already holds a later one from this device (\(error.lastIntent))")
        case .failed(let error):
            DebugLogger.shared.log(.app, "Cloud switch not written to the account yet (\(error)); a choice still pending is sent again at the next usage check", level: .warning)
        }
    }

    /// Per-meeting "Keep off the cloud". Turning it on removes the cloud copy; turning it off
    /// lets the next sync upload the meeting.
    private func meetingMayHaveCloudCopy(_ meeting: Meeting) -> Bool {
        MeetingCloudPrivacyPresentation.needsRemoval(
            knownCopy: meeting.cloudRevision > 0 || meeting.syncedAt != nil || meeting.syncFingerprint != nil
                || cloudFetchTombstones()?.contains(where: { $0.id == meeting.id }) == true,
            uploadInFlight: cloudSync.isUploading(meeting.id), canSync: cloudPauseReason == nil,
            finished: meeting.endTime != nil)
    }

    @discardableResult
    func setMeetingExcludedFromCloud(_ meeting: Meeting, excluded: Bool) -> Bool {
        guard !meetingBelongsToAnotherAccount(meeting), !isMeetingDeleted(meeting.id), let modelContext else { return false }
        if currentMeeting?.id == meeting.id { activeMeetingCloudOverride = excluded }
        let needsRemoval = excluded && meetingMayHaveCloudCopy(meeting)
        let saved = commit(.cloudSync, mutate: {
            meeting.syncExcluded = excluded
            meeting.cloudRestoreRequested = !excluded
            if needsRemoval {
                if let pending = self.cloudFetchTombstones()?.first(where: { $0.id == meeting.id }) {
                    pending.cloudRevision = max(pending.cloudRevision, meeting.cloudRevision)
                } else {
                    modelContext.insert(MeetingTombstone(id: meeting.id, cloudRevision: meeting.cloudRevision, cloudAccountID: meeting.cloudAccountID ?? self.cloudAccountID))
                }
                meeting.cloudRevision = 0
                meeting.syncFingerprint = nil
                meeting.syncedAt = nil
            }
            if !excluded {
                // Undo a queued removal atomically with restoring upload eligibility.
                for pending in self.cloudFetchTombstones() ?? [] where pending.id == meeting.id {
                    modelContext.delete(pending)
                }
                meeting.syncFingerprint = nil
            }
        })
        DiagnosticTimeline.shared.record(.cloudChoice, fields: ["excluded": String(excluded), "reason": "manual", "outcome": saved ? "success" : "failed"])
        cloudSync.noteLocalChange()
        return saved
    }

    func meetingBelongsToAnotherAccount(_ meeting: Meeting) -> Bool {
        cloudOwnershipActive && meeting.cloudAccountID != nil && meeting.cloudAccountID != clientAuthManager.status.accountID
    }

    func toggleMeetingCloudStorage(_ meeting: Meeting) {
        guard !meetingBelongsToAnotherAccount(meeting) else {
            meetingCloudFeedback = MeetingCloudFeedback(meetingID: meeting.id, message: "This meeting stays local here. Sign in to its account to change its cloud storage.")
            return
        }
        if currentMeeting?.id == meeting.id, privateModeEnabled, privateModeLocked { return }
        let excluded = !meeting.syncExcluded
        let hadCloudCopy = meetingMayHaveCloudCopy(meeting)
        let saved = setMeetingExcludedFromCloud(meeting, excluded: excluded)
        let message: String
        if !saved {
            message = "This change could not be saved. Try again."
        } else if meetingBelongsToAnotherAccount(meeting) {
            message = "This meeting stays local on this device. Sign in to its account to sync it or finish a pending removal."
        } else if excluded {
            message = hadCloudCopy
                ? "This meeting won't be synced to your cloud. Cloud copy removal is pending."
                : "This meeting won't be synced to your cloud."
        } else if cloudPauseReason != nil {
            message = MeetingCloudPrivacyPresentation.uploadStatus(pause: cloudPauseReason)
        } else {
            message = "This meeting will be saved to the cloud."
        }
        meetingCloudFeedback = MeetingCloudFeedback(meetingID: meeting.id, message: message)
    }

    @discardableResult
    func addCloudExclusionRule(_ input: String) -> Bool {
        guard CloudRuleValidation.problem(input, existing: cloudExclusionRules) == nil else { return false }
        cloudExclusionRules.append(input.trimmingCharacters(in: .whitespacesAndNewlines))
        return true
    }

    /// "Delete cloud copy": every meeting, token and connected app on the server. Local
    /// meetings stay and are re-uploaded if the switch is on.
    func deleteCloudCopy() async -> Bool {
        guard let api = minitiAPIService else { return false }
        do {
            try await api.deleteCloudCopy()
            cloudSync.resetBookkeeping()
            return true
        } catch {
            DebugLogger.shared.log(.app, "Delete cloud copy FAILED: \(error)", level: .warning)
            return false
        }
    }
}

// MARK: - Sign in by email (3.0.0)

extension AppState {
    /// Ask for the approval link. Returns the link id to poll, or nil with the error set.
    func startEmailSignIn(email: String) async -> String? {
        managedEnrollmentError = nil
        do {
            return try await clientAuthManager.startEmailSignIn(email: email)
        } catch {
            let (message, code) = Self.emailStartFailure(for: error)
            managedEnrollmentError = message
            enqueueDiagnosticEvent("email_signin_failed", category: .app, level: .warning, details: ["stage": "start", "code": code])
            return nil
        }
    }

    /// Sending the link can fail in ways that are not the person's fault; each gets its own
    /// copy instead of the raw server code (A2e).
    nonisolated static func emailStartFailure(for error: Error) -> (message: String, code: String) {
        switch error {
        case ClientAuthError.rateLimited:
            return ("Too many attempts. Wait a few minutes and try again.", "rate_limited")
        case ClientAuthError.unavailable:
            return ("Email sign-in is not available right now. Try again later.", "unavailable")
        case ClientAuthError.network(let detail):
            return ("Could not reach miniti's servers. Check your connection and try again.", "network:\(detail.prefix(40))")
        case ClientAuthError.server(let code, _):
            switch code {
            case "email_send_failed": return ("The email could not be sent. Try again in a minute.", code)
            case "email_unavailable", "cloud_unavailable": return ("Email sign-in is not available right now. Try again later.", code)
            case "invalid_email": return ("That does not look like an email address.", code)
            default: return ("Could not send the link (\(code)). Try again.", code)
            }
        default:
            return (error.localizedDescription, "unknown")
        }
    }

    enum EmailSignInPoll: Equatable {
        case pending, approved, expired
        /// The status could not be checked (network, server); the link may still be fine.
        case unreachable
    }

    /// Poll the link. A failed check is reported as such, never as an expired link (A2e).
    func emailSignInStatus(linkID: String) async -> EmailSignInPoll {
        do {
            switch try await clientAuthManager.emailSignInStatus(linkID: linkID) {
            case .pending: return .pending
            case .approved: return .approved
            case .expired: return .expired
            }
        } catch ClientAuthError.server(let code, _) where code.hasPrefix("login_link") {
            return .expired
        } catch {
            return .unreachable
        }
    }

    /// Why a join did not complete, in the person's words (A2e).
    nonisolated static func joinFailure(for error: Error, keyWasUnusable: Bool) -> (message: String, code: String) {
        switch error {
        case ClientAuthError.deviceAlreadyEnrolled where keyWasUnusable:
            return (recoveryBelongsElsewhereMessage, "device_already_enrolled")
        case ClientAuthError.deviceAlreadyEnrolled:
            return (ClientAuthError.deviceAlreadyEnrolled.localizedDescription, "device_already_enrolled")
        case ClientAuthError.deviceCapReached(let cap):
            return (ClientAuthError.deviceCapReached(cap).localizedDescription, "device_cap_reached")
        case ClientAuthError.subscriptionConflict:
            return (ClientAuthError.subscriptionConflict.localizedDescription, "subscription_conflict")
        case ClientAuthError.server(let code, _) where code.hasPrefix("login_link"):
            return ("The link expired or was already used. Send a new one.", code)
        case ClientAuthError.network:
            return ("Could not reach miniti's servers. Check your connection and try again.", "network")
        case let authError as ClientAuthError:
            return (authError.localizedDescription, String(describing: authError).prefix(40).description)
        default:
            return (error.localizedDescription, "unknown")
        }
    }

    /// The link was approved on the web: join that account. An enrolled device moves (keeps
    /// its meetings, usage and integrations); an unenrolled one restores into it.
    func joinAccount(approvedLinkID: String, meetingChoice: AccountMeetingChoice? = nil) async -> Bool {
        guard !ScreenshotMode.isActive else { return true }
        guard await beginManagedAccountTransition(allowCredentialRepair: true) else { return false }
        defer { accountTransitionInFlight = false }
        managedEnrollmentError = nil
        let manager = clientAuthManager
        let keyWasUnusable = manager.credentialState == .keyUnusable
        var acknowledgement: AccountChangeAcknowledgement?
        let sourceAccount = manager.status.accountID
        do {
            if meetingChoice != nil || accountPolicyReviewRequired || !manager.keyNeedsReauthentication {
                acknowledgement = try await prepareAccountMeetingChange(meetingChoice, targetHash: Self.accountTransferTarget(approvedLinkID))
            }
            if manager.keyNeedsReauthentication {
                // The stored key failed: prove the link with a fresh key through restore, and
                // keep the old credential until the server accepts the new one.
                isEnrollingManagedDevice = true
                defer { isEnrollingManagedDevice = false }
                try await manager.reauthenticate(loginLinkID: approvedLinkID, label: Self.managedDeviceLabel, acknowledgement: acknowledgement)
            } else if manager.isEnrolled {
                _ = try await manager.attachToAccount(loginLinkID: approvedLinkID, acknowledgement: acknowledgement)
            } else {
                isEnrollingManagedDevice = true
                defer { isEnrollingManagedDevice = false }
                manager.discardDraft()
                try await manager.restoreAccount(loginLinkID: approvedLinkID, label: Self.managedDeviceLabel, acknowledgement: acknowledgement)
            }
            try finishAccountMeetingChange(acknowledgement)
            refreshClientAuthStatus()
            await loadManagedDevices()
            if appMode == .managed { await refreshUsage() }
            return true
        } catch {
            if await recoverAccountMeetingChange(acknowledgement, source: sourceAccount, error: error) { return true }
            consumeAccountPolicyRefusal(error)
            // Includes the A2d case: the approved email belongs to another account while this
            // installation is still active on its own. Say so; keep the credential.
            let (message, code) = Self.joinFailure(for: error, keyWasUnusable: keyWasUnusable)
            managedEnrollmentError = message
            enqueueDiagnosticEvent("email_signin_failed", category: .app, level: .warning, details: ["stage": "complete", "code": code])
            refreshClientAuthStatus()
            return false
        }
    }

    nonisolated static var recoveryBelongsElsewhereMessage: String {
        #if os(macOS)
        return "That email belongs to another miniti account. This Mac is still on its current one. Remove it from that account on another device or the web, then sign in again."
        #else
        return "That email belongs to another miniti account. This device is still on its current one. Remove it from that account on another device or the web, then sign in again."
        #endif
    }

    /// True when this device joined by email and holds no recovery key of its own.
    var managedDeviceHasNoRecoveryKey: Bool {
        clientAuthStatus.isEnrolled && (clientAuthManager.revealRecoveryKey()?.isEmpty ?? true)
    }
}

// MARK: - Account email (B6a, docs/archive/account-sending-consent-ux-plan.md)

/// The addresses on the account as the server returns them: the verified one, and a
/// replacement awaiting its link. Both can be set at once; "protected by email" means
/// `verified` is set, whatever is pending.
struct AccountEmail: Equatable {
    var verified: String?
    var pending: String?

    var isProtected: Bool { verified != nil }
    var isEmpty: Bool { verified == nil && pending == nil }
}

enum AccountEmailState: Equatable {
    /// No answer yet for this account.
    case loading
    /// The last load failed; the message says why. Never read as "no email".
    case unavailable(String)
    case loaded(AccountEmail)

    var email: AccountEmail? {
        if case .loaded(let email) = self { return email }
        return nil
    }
}

/// The outcome of adding an email, for the control that asked.
enum AccountEmailAddOutcome: Equatable, Sendable {
    /// A confirmation link went to the address; it is pending until opened.
    case sent(String)
    /// The address is already the verified one.
    case alreadyVerified
    /// Another account holds it; the account section offers Switch account.
    case inUse
    /// Delivery or the server failed; the previous state stands and the action can be retried.
    case failed(String)
    /// The account changed while the request ran: nothing was applied or shown (F1).
    case staleAccount
}

enum AccountEmailRemoveOutcome: Equatable, Sendable {
    case removed
    case failed(String)
    /// The account changed while the request ran: nothing was applied or shown (F1).
    case staleAccount
}

/// A refresh that could not run at once and waits for the in-flight work (F2).
struct AccountEmailRefreshRequest: Equatable {
    var reason: String
    var force: Bool
}

/// One consumable request to show a Settings destination and scroll to a row (F4). iOS
/// consumes it once; the Mac goes through `jumpToSetting` directly.
struct SettingsNavigationRequest: Equatable {
    let id: UUID
    let destination: SettingsDestination
    let target: String?

    init(destination: SettingsDestination, target: String?) {
        self.id = UUID()
        self.destination = destination
        self.target = target
    }
}

extension AppState {
    /// The Home card shows only when it can help: an enrolled account with a meeting saved,
    /// whose email state is known and empty, whose recovery key has not been acknowledged, and
    /// which the person has not dismissed. Loading and unavailable states suppress it, so a
    /// failed fetch never nags.
    nonisolated static func accessCardVisible(
        enrolled: Bool,
        emailState: AccountEmailState,
        hasSavedMeeting: Bool,
        recoveryKeyAcknowledged: Bool,
        dismissed: Bool
    ) -> Bool {
        guard enrolled, hasSavedMeeting, !dismissed, !recoveryKeyAcknowledged else { return false }
        guard case .loaded(let email) = emailState else { return false }
        return !email.isProtected
    }

    /// Reads under 60 s old are fresh enough for an activation; a mutation or an account change
    /// clears the stamp so the next refresh always goes out.
    static let accountEmailFreshness: TimeInterval = 60

    /// Load the account's email (F2). One read in flight at a time; a refresh that arrives
    /// while a read or a mutation runs is kept as one pending request (force merged with OR)
    /// and run once the in-flight work ends, for the account current at that time. A forced
    /// request bypasses the freshness check. A response applies only if the account generation
    /// is unchanged and no newer read or mutation was issued meanwhile.
    func refreshAccountEmail(reason: String, force: Bool = false) async {
        guard appMode == .managed, clientAuthStatus.isEnrolled, minitiAPIService != nil else {
            accountEmailPending = nil
            return
        }
        if accountEmailInFlight || accountEmailMutationInFlight {
            accountEmailPending = AccountEmailRefreshRequest(reason: reason, force: force || (accountEmailPending?.force ?? false))
            return
        }
        if !force, let last = accountEmailLastLoaded, Date().timeIntervalSince(last) < Self.accountEmailFreshness, case .loaded = accountEmailState { return }
        await performAccountEmailRead(reason: reason)
        await runPendingAccountEmailRefresh()
    }

    private func performAccountEmailRead(reason: String) async {
        guard let api = minitiAPIService else { return }
        accountEmailInFlight = true
        defer { accountEmailInFlight = false }
        let generation = accountGeneration
        accountEmailSequence += 1
        let sequence = accountEmailSequence
        do {
            let answer = try await api.cloudEmail()
            guard generation == accountGeneration, sequence == accountEmailSequence else {
                DebugLogger.shared.log(.app, "Account email: dropped a stale read (\(reason))")
                return
            }
            accountEmailState = .loaded(AccountEmail(verified: answer.email, pending: answer.pending))
            accountEmailLastLoaded = Date()
        } catch {
            guard generation == accountGeneration, sequence == accountEmailSequence else { return }
            accountEmailState = .unavailable(Self.accountEmailMessage(for: error))
            accountEmailLastLoaded = nil
            DebugLogger.shared.log(.app, "Account email: load failed (\(reason)): \(error)")
        }
    }

    /// Consume the pending request, if any, and run it for the current account. Completion
    /// alone never requeues work: only a new event during the replacement can.
    private func runPendingAccountEmailRefresh() async {
        guard let next = accountEmailPending else { return }
        accountEmailPending = nil
        guard appMode == .managed, clientAuthStatus.isEnrolled, !accountEmailMutationInFlight else { return }
        await refreshAccountEmail(reason: next.reason, force: next.force)
    }

    /// Send a confirmation link for `raw` (F1). Mutations from this client run one at a time;
    /// the account context is captured before dispatch, revalidated when the turn comes, and
    /// checked again after the server answers. A result for an account that is no longer
    /// current is `.staleAccount`: nothing applied, nothing shown. After any completed
    /// mutation a forced read reconciles the state with the server.
    func addAccountEmail(_ raw: String) async -> AccountEmailAddOutcome {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard address.contains("@"), address.count >= 3 else { return .failed("Enter an email address.") }
        if case .loaded(let current) = accountEmailState, current.verified == address { return .alreadyVerified }
        return await withAccountEmailMutation(stale: .staleAccount) { [weak self] generation in
            guard let self, let api = self.minitiAPIService else { return .failed("Not signed in.") }
            do {
                try await api.setCloudEmail(address)
                guard generation == self.accountGeneration else { return .staleAccount }
                let verified = self.accountEmailState.email?.verified
                self.accountEmailState = .loaded(AccountEmail(verified: verified, pending: address))
                self.accountEmailLastLoaded = nil
                return .sent(address)
            } catch CloudSyncError.server(let code, _) where code == "email_in_use" {
                guard generation == self.accountGeneration else { return .staleAccount }
                return .inUse
            } catch {
                guard generation == self.accountGeneration else { return .staleAccount }
                return .failed(Self.accountEmailMessage(for: error))
            }
        }
    }

    /// Remove the email (F1 rules as for add). Every web session and connected app on the
    /// account goes with it.
    func removeAccountEmail() async -> AccountEmailRemoveOutcome {
        await withAccountEmailMutation(stale: .staleAccount) { [weak self] generation in
            guard let self, let api = self.minitiAPIService else { return .failed("Not signed in.") }
            do {
                try await api.removeCloudEmail()
                guard generation == self.accountGeneration else { return .staleAccount }
                self.accountEmailState = .loaded(AccountEmail())
                self.accountEmailLastLoaded = nil
                return .removed
            } catch {
                guard generation == self.accountGeneration else { return .staleAccount }
                return .failed(Self.accountEmailMessage(for: error))
            }
        }
    }

    /// Serialize one mutation behind the previous one, revalidate the account before dispatch,
    /// invalidate older reads, and reconcile afterwards through the F2 queue.
    private func withAccountEmailMutation<T: Sendable>(stale: T, _ body: @escaping @MainActor (Int) async -> T) async -> T {
        let previous = accountEmailMutationTask
        let generation = accountGeneration
        let result = Task<T, Never> { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return stale }
            guard generation == self.accountGeneration, self.appMode == .managed, self.clientAuthStatus.isEnrolled else { return stale }
            self.accountEmailMutationInFlight = true
            self.accountEmailSequence += 1
            let value = await body(generation)
            self.accountEmailMutationInFlight = false
            if generation == self.accountGeneration {
                // The server's completed change must not be forgotten by any read that ran
                // alongside: read it back now, for this account.
                self.accountEmailLastLoaded = nil
                let queued = self.accountEmailPending
                self.accountEmailPending = nil
                await self.refreshAccountEmail(reason: queued?.reason ?? "after mutation", force: true)
            } else {
                await self.runPendingAccountEmailRefresh()
            }
            // The account may have changed during the reconciling read too: a result for
            // another account is never returned to a view that now shows this one.
            guard generation == self.accountGeneration else { return stale }
            return value
        }
        accountEmailMutationTask = Task { _ = await result.value }
        return await result.value
    }

    /// Refresh on the browser handoff (the link was opened) and on activation (a link may have
    /// been opened on another device, an address added elsewhere, or a failed load retried).
    func installAccountEmailObservers() {
        NotificationCenter.default.addObserver(forName: .minitiCloudCallback, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAccountEmail(reason: "browser callback", force: true) }
        }
        #if os(macOS)
        let activation = NSApplication.didBecomeActiveNotification
        #else
        let activation = UIApplication.didBecomeActiveNotification
        #endif
        NotificationCenter.default.addObserver(forName: activation, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAccountEmail(reason: "activate") }
        }
    }

    nonisolated static func accountEmailMessage(for error: Error) -> String {
        switch error {
        case CloudSyncError.offline: return "No connection."
        case CloudSyncError.rateLimited: return "Too many attempts. Try again in a minute."
        case CloudSyncError.unavailable: return "The account service is unavailable right now."
        case CloudSyncError.requiresManaged: return "Email needs the managed plan."
        case CloudSyncError.notEnrolled: return "Not signed in."
        case CloudSyncError.revoked: return "This device was signed out."
        case CloudSyncError.signInUnusable: return CloudSyncEngine.signInUnusableFailure
        case CloudSyncError.signInDelayed: return "Could not check this account's email right now. Try again in a minute."
        case CloudSyncError.server(let code, let status):
            if code == "email_unavailable" { return "Email delivery is not available right now. Try again later." }
            if code == "email_send_failed" { return "The confirmation email could not be sent. Try again in a minute." }
            if code == "invalid_email" { return "Enter a valid email address." }
            return "Could not check this account's email (\(status == 0 ? code : String(status)))."
        default:
            return "Could not check this account's email."
        }
    }
}

/// Sends the account's cloud switch one write at a time, in the order the choices were made.
///
/// Two overlapping requests can reach the server in either order, and the server gives the
/// later arrival the higher version, so "on then off" could end as "on" for every device.
/// Here a newer choice waits for the write before it, and only the latest waiting choice is
/// kept. Each choice carries the account and credential it was made under; if either has
/// changed by the time it would be sent or confirmed, it is dropped, never sent as the
/// account the device is on now.
@MainActor
final class AccountCloudSwitchWriter {
    struct Owner: Equatable {
        let account: String
        let generation: Int
    }

    enum Outcome {
        /// Written, with nothing newer waiting: the caller may clear its pending mark.
        case confirmed(on: Bool, owner: Owner, version: Int)
        /// Written, but a newer choice is waiting and goes next.
        case superseded(on: Bool)
        /// Not sent, or its answer ignored: the account or credential changed.
        case dropped
        case failed(Error)
    }

    private struct Intent {
        let on: Bool
        let owner: Owner
        let currentOwner: () -> Owner?
        let write: (Bool, Owner) async throws -> Int
        let finished: (Outcome) -> Void
    }

    private var sending: (on: Bool, owner: Owner)?
    private var waiting: Intent?

    /// The value being written or waiting to be, for diagnostics and tests.
    var latestValue: Bool? { waiting?.on ?? sending?.on }

    /// Ask for `on` to be written for `owner`. Returns at once; the same value already on
    /// its way for the same owner is not sent twice.
    func request(
        _ on: Bool, owner: Owner,
        currentOwner: @escaping () -> Owner?,
        write: @escaping (Bool, Owner) async throws -> Int,
        finished: @escaping (Outcome) -> Void
    ) {
        if let waiting {
            if waiting.on == on, waiting.owner == owner { return }
        } else if let sending, sending.on == on, sending.owner == owner {
            return
        }
        // Reserved before any suspension, so two callers in the same turn share one write.
        waiting = Intent(on: on, owner: owner, currentOwner: currentOwner, write: write, finished: finished)
        guard sending == nil else { return }
        sending = (on, owner)
        Task { await drain() }
    }

    private func drain() async {
        while let intent = waiting {
            waiting = nil
            sending = (intent.on, intent.owner)
            guard intent.currentOwner() == intent.owner else {
                intent.finished(.dropped)
                continue
            }
            do {
                let version = try await intent.write(intent.on, intent.owner)
                if intent.currentOwner() != intent.owner {
                    intent.finished(.dropped)
                } else if waiting != nil {
                    intent.finished(.superseded(on: intent.on))
                } else {
                    intent.finished(.confirmed(on: intent.on, owner: intent.owner, version: version))
                }
            } catch {
                intent.finished(.failed(error))
            }
        }
        sending = nil
    }
}

// MARK: Explicit account data review
extension AppState {
    nonisolated static func accountChangeFailure(_ error: Error) -> String {
        guard let cloud = error as? CloudSyncError else { return error.localizedDescription }
        switch cloud {
        case .superseded: return "Your account or meeting selection changed. Open the review again."
        case .offline: return "Connect to the internet to review this account change, then try again."
        case .rateLimited: return "Too many copy requests. Keep your meetings here and try copying again tomorrow."
        case .server(let code, _) where code == "copy_selection_changed":
            return "Some selected meetings changed. Open the review and choose them again."
        case .server(let code, _) where code == "copy_local_save_failed":
            return "Your copy choices could not be saved. Try again before changing accounts."
        default: return "Your account change could not be prepared. Your meetings stay on this device. Try again."
        }
    }

    var accountDataPolicy: AccountDataPolicy {
        if let refusal = accountDataPolicyRefusal { return refusal }
        return AccountDataPolicy(revision: usageInfo?.dataOwnershipPolicy,
                                 meeting: usageInfo?.meetingOwnership,
                                 integration: usageInfo?.integrationOwnership)
    }

    func consumeAccountPolicyRefusal(_ error: Error) {
        guard case ClientAuthError.accountDataPolicy(let policy) = error else { return }
        accountDataPolicyRefusal = policy
        accountPolicyReviewRequired = true
        _ = meetingOwnership.observe(account: clientAuthManager.status.accountID, latch: policy.revision != nil)
        objectWillChange.send()
    }

    func makeAccountMeetingReview() async throws -> AccountMeetingReview? {
        meetingAccountCopies?.retryCommit()
        guard meetingAccountCopies?.blocked != true else { throw CloudSyncError.unavailable }
        // A first enrollment has no source account to review; the server still guards reused IDs.
        if !cloudOwnershipActive && meetingOwnership.state?.eligibilityAccountID == nil { return nil }
        let startingAccount = clientAuthManager.status.accountID
        let startingCredential = clientAuthManager.credentialGeneration
        do {
            let policy = try await clientAuthManager.readAccountDataPolicy()
            guard startingAccount == clientAuthManager.status.accountID, startingCredential == clientAuthManager.credentialGeneration else { throw CloudSyncError.superseded }
            accountDataPolicyRefusal = policy
            _ = meetingOwnership.observe(account: startingAccount, latch: policy.revision != nil)
        } catch ClientAuthError.server(_, let status) where status == 404 && !cloudOwnershipActive {
            // Additive route absent on the released backend: preserve pre-activation behavior.
        }
        refreshMeetingOwnership()
        guard cloudOwnershipActive else { return nil }
        if let revision = accountDataPolicy.revision, revision != 1 { throw ClientAuthError.updateRequired }
        guard accountDataPolicy.ready else { throw ClientAuthError.accountDataPolicy(accountDataPolicy) }
        let account = clientAuthManager.status.accountID
        let credential = clientAuthManager.credentialGeneration
        if let task = meetingOwnershipRefreshTask { await task.value }
        if let account, !meetingOwnership.ready(for: account) {
            guard let service = minitiAPIService,
                  await meetingOwnership.initialize(account: account, stillAuthorized: {
                      self.clientAuthManager.status.accountID == account && self.clientAuthManager.credentialGeneration == credential
                  }, manifest: { try await service.manifest() }) else {
                throw CloudSyncError.unavailable
            }
        }
        guard let context = modelContext, !meetingOwnership.blocked else { throw CloudSyncError.unavailable }
        let all = try context.fetch(FetchDescriptor<Meeting>())
        let pending = Set(try meetingAccountCopies?.records().filter { $0.state == "pending" && $0.expiresAt > Date() && $0.destinationAccount != nil }.map(\.sourceID) ?? [])
        let rows = all.filter { row in
            row.endTime != nil && !row.syncExcluded && row.cloudOriginRaw != "downloaded" &&
            (row.cloudAccountID == nil || row.cloudAccountID == account) && !pending.contains(row.id) && maySettleAccountCopy(row)
        }.sorted { $0.startTime > $1.startTime }.map {
            AccountMeetingReview.Row(id: $0.id, title: $0.title, recordedHere: $0.cloudOriginRaw == "recorded_here")
        }
        var verifiedProviders = Set<AccountIntegrationProvider>()
        if !Self.isRunningUnderXCTest {
            for provider in AccountIntegrationProvider.allCases {
                if await refreshAccountConnections(provider, refreshCalendar: false) { verifiedProviders.insert(provider) }
            }
        }
        guard account == clientAuthManager.status.accountID, credential == clientAuthManager.credentialGeneration else { throw CloudSyncError.superseded }
        let counts = Dictionary(uniqueKeysWithValues: AccountIntegrationProvider.allCases.compactMap { provider -> (String, Int)? in
            guard verifiedProviders.contains(provider), let state = accountConnectionStates[provider],
                  !state.loading, state.error == nil, let list = state.list else { return nil }
            return (provider.title, list.connections.count)
        })
        return AccountMeetingReview(account: account, credential: credential, rows: rows,
                                    retainedCount: all.count, canCopy: account != nil && clientAuthManager.isEnrolled && !clientAuthManager.keyNeedsReauthentication,
                                    connectionCounts: counts)
    }

    /// Validation precedes minting; persisted consent precedes membership mutation.
    func prepareAccountMeetingChange(_ choice: AccountMeetingChoice?, targetHash: String) async throws -> AccountChangeAcknowledgement? {
        guard cloudOwnershipActive else { return nil }
        guard meetingAccountCopies?.blocked != true else { throw CloudSyncError.unavailable }
        guard accountDataPolicy.ready, let choice else { throw ClientAuthError.accountDataPolicy(accountDataPolicy) }
        let review = choice.review
        guard review.account == clientAuthManager.status.accountID, review.credential == clientAuthManager.credentialGeneration,
              choice.selectedIDs.isSubset(of: Set(review.rows.map(\.id))), !meetingOwnership.blocked else { throw CloudSyncError.superseded }
        let unbound = try meetingAccountCopies?.records().filter {
            $0.state == "pending" && $0.sourceAccount == review.account && $0.destinationAccount == nil
        } ?? []
        // Reuse only the exact selection explicitly confirmed again for this target.
        let reusable = Dictionary(grouping: unbound, by: \.grantID).first { _, rows in
            !choice.selectedIDs.isEmpty && Set(rows.map(\.sourceID)) == choice.selectedIDs &&
            rows.allSatisfy { $0.transferTargetHash == targetHash && $0.expiresAt > Date() }
        }?.key
        try meetingAccountCopies?.withdrawUnbound(except: reusable)
        if let reusable, let source = review.account {
            try meetingAccountCopies?.validateSelection(ids: choice.selectedIDs, source: source, allowingGrant: reusable)
            guard meetingOwnership.checkpointDeparture() else { throw CloudSyncError.unavailable }
            return AccountChangeAcknowledgement(grantID: reusable)
        }
        guard meetingOwnership.checkpointDeparture() else { throw CloudSyncError.unavailable }
        guard !choice.selectedIDs.isEmpty else { return AccountChangeAcknowledgement() }
        guard review.canCopy, let source = review.account, let copies = meetingAccountCopies,
              let service = minitiAPIService else { throw CloudSyncError.unavailable }
        try copies.validateSelection(ids: choice.selectedIDs, source: source)
        let folders = Dictionary(uniqueKeysWithValues: meetingFolders.active.map { ($0.id, $0) })
        let grant = try await service.mintMeetingExport(ids: choice.selectedIDs.sorted { $0.uuidString < $1.uuidString }, account: source, credential: review.credential)
        guard source == clientAuthManager.status.accountID, review.credential == clientAuthManager.credentialGeneration else { throw CloudSyncError.superseded }
        try copies.prepare(ids: choice.selectedIDs, source: source, grant: grant, folders: folders, targetHash: targetHash)
        return AccountChangeAcknowledgement(grantID: grant.id)
    }

    static func accountTransferTarget(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func recoverAccountMeetingChange(_ acknowledgement: AccountChangeAcknowledgement?, source: String?, error: Error) async -> Bool {
        guard acknowledgement != nil, let source else { return false }
        // Never reinterpret an explicit refusal as success; only a lost transport reply.
        guard case ClientAuthError.network = error else { return false }
        do {
            let account = try await clientAuthManager.confirmCurrentAccount()
            guard account != source else { return false }
            try finishAccountMeetingChange(acknowledgement)
            refreshClientAuthStatus()
            if appMode == .managed { await refreshUsage() }
            return true
        } catch { return false }
    }

    func finishAccountMeetingChange(_ acknowledgement: AccountChangeAcknowledgement?) throws {
        do {
            if let grant = acknowledgement?.grantID, let account = clientAuthManager.status.accountID {
                if try meetingAccountCopies?.records().first(where: { $0.grantID == grant })?.sourceAccount == account {
                    try meetingAccountCopies?.cancelUnbound(grant: grant)
                } else { try meetingAccountCopies?.bind(grant: grant, destination: account) }
            }
        } catch {
            // Membership already changed. The durable unbound mapping and save retry recover
            // the local copy state; reporting the transfer as failed would invite another move.
            DebugLogger.shared.log(.app, "Account changed; local copy binding is waiting to retry", level: .warning)
        }
        accountDataPolicyRefusal = nil
        accountPolicyReviewRequired = false
        cloudSync.resetBookkeeping()
    }

    var accountCopyProgress: String? {
        guard let stored = try? meetingAccountCopies?.records() else { return nil }
        // Keep unresolved mappings for duplicate prevention, but retire their notice after 30 days.
        let rows = stored.filter { $0.expiresAt > Date().addingTimeInterval(-30 * 86400) }
        guard !rows.isEmpty else { return nil }
        let expired = rows.filter { ($0.state == "pending" || $0.state == "expired") && $0.expiresAt <= Date() }.count
        let pending = rows.filter { $0.state == "pending" && $0.expiresAt > Date() }.count
        let failed = rows.filter { ["too_large", "unavailable", "already_present"].contains($0.state) }.count
        if pending > 0 { return "\(pending) \(pending == 1 ? "meeting is" : "meetings are") waiting to copy. Copying needs Pro and Cloud on in the destination account. miniti copies up to 25 each minute; permission expires after seven days." }
        if expired + failed > 0 { return "\(expired + failed) meeting copies could not be confirmed. The originals stay on this device; any copies already accepted by the destination are kept." }
        return nil
    }
}
