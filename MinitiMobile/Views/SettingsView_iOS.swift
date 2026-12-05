import SwiftUI
import AVFoundation
import SwiftData
import UniformTypeIdentifiers

struct SettingsView_iOS: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var searchText = ""
    @State private var selectedDestination: SettingsDestination? = .general
    /// Compact iPhone: the pushed detail, value based so a request can replace it (F4).
    @State private var path: [SettingsRoute] = []
    /// Regular iPad: screens pushed under the selected destination (Sending's Configure links);
    /// a request or a new selection clears them.
    @State private var detailPath: [SettingsRoute] = []
    /// Applied once the split view is on screen: a preview or a rendered test can start with
    /// screens pushed under the selection, as Sending's Configure does.
    private let initialDetailPath: [SettingsRoute]

    init(initialDetailPath: [SettingsRoute] = []) {
        self.initialDetailPath = initialDetailPath
    }

    private var searchResults: [SettingsSearchItem] {
        SettingsSearchCatalog.availableItems(on: .iOS, appMode: appState.appMode)
            .filter { $0.matches(searchText) }
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                regularWidthSettings
            } else {
                compactSettings
            }
        }
        .modifier(AccountUITestReadingScopeProbe(name: "settings"))
        .preferredColorScheme(.dark)
        .onAppear {
            let restored = SettingsDestination.fromLegacyID(appState.selectedSettingsTab)
            selectedDestination = SettingsDestination.available(on: .iOS).contains(restored) ? restored : .general
            if !initialDetailPath.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { detailPath = initialDetailPath }
            }
            consumeNavigationRequest()
        }
        .onChange(of: appState.settingsNavigationRequest) { _, _ in
            consumeNavigationRequest()
        }
        .onChange(of: horizontalSizeClass) { _, newClass in
            // Carry the visible screen and its target between the two layouts and clear the
            // stack that is no longer showing, so a resize never loses a pushed Configure
            // screen and a stale stack never resurfaces later (review 2026-10-27).
            if newClass == .regular {
                let plan = SettingsNavigationPlan.toRegular(path: path, selection: selectedDestination)
                selectedDestination = plan.selection
                detailPath = plan.detailPath
                path = []
                if let target = plan.target {
                    appState.pendingSettingsSearchTarget = nil
                    DispatchQueue.main.async { appState.pendingSettingsSearchTarget = target }
                }
            } else {
                path = SettingsNavigationPlan.toCompact(selection: selectedDestination, detailPath: detailPath)
                detailPath = []
            }
        }
    }

    /// Consume one navigation request (Home card, Cloud and API buttons, `jumpToSetting`):
    /// push or select the destination, then let the detail scroll to the target. A request for
    /// the destination already shown reuses it; an unavailable destination is dropped.
    private func consumeNavigationRequest() {
        guard let request = appState.settingsNavigationRequest else { return }
        appState.settingsNavigationRequest = nil
        let available = Set(SettingsDestination.available(on: .iOS))
        if horizontalSizeClass == .regular {
            guard let plan = SettingsNavigationPlan.regular(for: request, available: available) else { return }
            selectedDestination = plan.selection
            detailPath = plan.detailPath
        } else {
            guard let next = SettingsNavigationPlan.path(for: request, current: path, available: available) else { return }
            path = next
            selectedDestination = request.destination
        }
        appState.selectedSettingsTab = request.destination.rawValue
        appState.pendingSettingsSearchTarget = nil
        if let target = request.target {
            DispatchQueue.main.async { appState.pendingSettingsSearchTarget = target }
        }
    }

    private var compactSettings: some View {
        NavigationStack(path: $path) {
            List {
                if searchText.isEmpty {
                    ForEach(SettingsGroup.allCases) { group in
                        Section(group.title) {
                            ForEach(group.destinations.filter { SettingsDestination.available(on: .iOS).contains($0) }) { destination in
                                NavigationLink(value: SettingsRoute(destination: destination, target: nil)) {
                                    destinationLabel(destination)
                                }
                            }
                        }
                    }
                } else if searchResults.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ForEach(searchResults) { item in
                        NavigationLink(value: SettingsRoute(destination: item.destination, target: item.id)) {
                            searchResultLabel(item)
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .searchable(text: $searchText, prompt: "Search settings")
            .scrollContentBackground(.hidden)
            .background(ColorPalette.Background.primary)
            .navigationDestination(for: SettingsRoute.self) { route in
                SettingsDetailView_iOS(category: route.destination, initialSearchTarget: route.target)
            }
        }
    }

    private var regularWidthSettings: some View {
        NavigationSplitView {
            List(selection: $selectedDestination) {
                if searchText.isEmpty {
                    ForEach(SettingsGroup.allCases) { group in
                        Section(group.title) {
                            ForEach(group.destinations.filter { SettingsDestination.available(on: .iOS).contains($0) }) { destination in
                                Label(destination.title, systemImage: destination.systemImage)
                                    .tag(destination)
                            }
                        }
                    }
                } else if searchResults.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ForEach(searchResults) { item in
                        Button {
                            openSearchResult(item)
                        } label: {
                            searchResultLabel(item)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .searchable(text: $searchText, placement: .sidebar, prompt: "Search settings")
            .onChange(of: selectedDestination) { _, destination in
                guard let destination else { return }
                detailPath = []
                appState.selectedSettingsTab = destination.rawValue
                appState.pendingSettingsSearchTarget = nil
            }
        } detail: {
            NavigationStack(path: $detailPath) {
                SettingsDetailView_iOS(category: selectedDestination ?? .general)
                    .navigationDestination(for: SettingsRoute.self) { route in
                        SettingsDetailView_iOS(category: route.destination, initialSearchTarget: route.target)
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func destinationLabel(_ destination: SettingsDestination) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Image(systemName: destination.systemImage)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 30)
                .accessibilityIdentifier("settings.icon.\(destination.rawValue)")
            VStack(alignment: .leading, spacing: 3) {
                Text(destination.title).font(.headline)
                    .accessibilityIdentifier("settings.title.\(destination.rawValue)")
                Text(destination.subtitle)
                    .accessibilityIdentifier("settings.subtitle.\(destination.rawValue)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private func searchResultLabel(_ item: SettingsSearchItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.title)
                .foregroundStyle(.primary)
            Text(item.breadcrumb)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    private func openSearchResult(_ item: SettingsSearchItem) {
        selectedDestination = item.destination
        appState.selectedSettingsTab = item.destination.rawValue
        appState.pendingSettingsSearchTarget = nil
        DispatchQueue.main.async {
            appState.pendingSettingsSearchTarget = item.id
        }
    }
}

/// One pushed Settings detail on compact iPhone: the destination and, for a search hit or a
/// navigation request, the row to scroll to (F4).
struct SettingsRoute: Hashable {
    let destination: SettingsDestination
    let target: String?
}

/// Pure navigation decisions for the iOS Settings, so the rules are tested without views.
enum SettingsNavigationPlan {
    /// Compact: the path that shows the request. The displayed destination is reused (the
    /// detail scrolls to the new target itself); anything else replaces the stack with one
    /// route. Nil when the destination is not available on iOS.
    static func path(for request: SettingsNavigationRequest, current: [SettingsRoute], available: Set<SettingsDestination>) -> [SettingsRoute]? {
        guard available.contains(request.destination) else { return nil }
        if let last = current.last, last.destination == request.destination { return current }
        return [SettingsRoute(destination: request.destination, target: request.target)]
    }

    /// Regular (iPad): the sidebar selection for the request and an empty detail stack, so
    /// screens pushed under the previous selection (Sending's Configure) never stay on top of
    /// the requested destination. Nil when unavailable.
    static func regular(for request: SettingsNavigationRequest, available: Set<SettingsDestination>) -> (selection: SettingsDestination, detailPath: [SettingsRoute])? {
        guard available.contains(request.destination) else { return nil }
        return (request.destination, [])
    }

    static func sidebarSelection(for request: SettingsNavigationRequest, available: Set<SettingsDestination>) -> SettingsDestination? {
        regular(for: request, available: available)?.selection
    }

    /// Regular to compact: the visible screen is the top of the detail stack, or the sidebar
    /// selection; it becomes the one pushed route. General is a screen of its own
    /// (Appearance), so it is pushed like any other; only no selection means the list.
    static func toCompact(selection: SettingsDestination?, detailPath: [SettingsRoute]) -> [SettingsRoute] {
        if let top = detailPath.last { return [top] }
        guard let selection else { return [] }
        return [SettingsRoute(destination: selection, target: nil)]
    }

    /// Compact to regular: the visible screen becomes the sidebar selection with a fresh detail
    /// stack; its target is scrolled to by the detail.
    static func toRegular(path: [SettingsRoute], selection: SettingsDestination?) -> (selection: SettingsDestination, detailPath: [SettingsRoute], target: String?) {
        if let top = path.last { return (top.destination, [], top.target) }
        return (selection ?? .general, [], nil)
    }
}

private struct SettingsScrollTargetModifier_iOS: ViewModifier {
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let destination: SettingsDestination

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onAppear {
                    scrollIfNeeded(with: proxy, target: appState.pendingSettingsSearchTarget)
                }
                .onChange(of: appState.pendingSettingsSearchTarget) { _, target in
                    scrollIfNeeded(with: proxy, target: target)
                }
        }
    }

    private func scrollIfNeeded(with proxy: ScrollViewProxy, target: String?) {
        guard let target,
              SettingsSearchCatalog.items.first(where: { $0.id == target })?.destination == destination else { return }
        DispatchQueue.main.async {
            if reduceMotion {
                proxy.scrollTo(target, anchor: .center)
            } else {
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }
}

private extension View {
    func settingsSearchScrolling_iOS(for destination: SettingsDestination) -> some View {
        modifier(SettingsScrollTargetModifier_iOS(destination: destination))
    }
}

private struct SettingsDetailView_iOS: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    let category: SettingsDestination
    var initialSearchTarget: String? = nil
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @AppStorage("shareDiagnostics") private var shareDiagnostics: Bool = true
    @AppStorage(PersonalDictionaryPreferences.storageKey) private var personalDictionaryTermsData: Data = Data()
    @AppStorage(LiveActivityPreferences.showTranscriptKey) private var showTranscriptInLiveActivity = true
    @State private var versionTapCount = 0
    @State private var lastVersionTap: Date?
    @State private var showDebugLog = false
    @State private var isPurchasing = false
    @State private var isRestoringPurchases = false
    @State private var subscriptionMessage: String?
    @State private var isPresentingElsewhereEmail = false
    @State private var isPresentingElsewhereRecoveryKey = false
    @State private var isGranolaImporterPresented = false
    @State private var isImportingGranola = false
    @State private var granolaImportMessage: String?
    @State private var granolaImportFailed = false
    
    var body: some View {
            Form {
                if category == .general {
                HomeSetupSettingsSection()
                Section("Appearance") {
                    InterfaceScaleSlider()
                        .id("general.interfaceScale")
                }
                }

                if category == .transcription {
                Section {
                    Picker("Speakers", selection: Binding(
                        get: { appState.onDeviceSpeakerSeparationEnabled },
                        set: { appState.onDeviceSpeakerSeparationEnabled = $0; appState.refreshOnDeviceDiarizationAvailability() }
                    )) {
                        Text("Deepgram").tag(false)
                        Text("This device").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .id("transcription.speakers")
                    .disabled(!OnDeviceDiarizationService.isHardwareSupported)
                    if appState.onDeviceSpeakerSeparationEnabled {
                        OnDeviceSpeakerSeparationStatusText(service: appState.onDeviceDiarization)
                    }
                    Text("Who spoke when. This device runs NVIDIA's Nemotron speaker model, which ships inside miniti. Audio still goes to Deepgram for the words. Applies to new recordings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    HStack { Text("Models"); MinitiDocumentationLink(topic: .speakers) }
                }

                VoicePrintSettingsSection(store: appState.voicePrints, embedder: appState.voicePrintEmbedder)

                Section("Language") {
                    Picker("Default Language", selection: $appState.defaultLanguage) {
                        ForEach(TranscriptionLanguage.allCases, id: \.self) { lang in
                            Text(lang.displayName).tag(lang.rawValue)
                        }
                    }
                    .id("transcription.default")
                    
                    Text("Summaries use this language. Cloud transcription starts in Automatic. You can choose a fixed language before or during a call.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    NavigationLink(destination: FillerSettingsDetail_iOS()) {
                        HStack {
                            Text("Filler detection")
                            Spacer()
                            Text("\(TrainingFillerPreferences.currentFillers(for: appState.defaultLanguage).count) tracked")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("transcription.fillers")

                    NavigationLink(destination: PersonalDictionaryDetail_iOS()) {
                        HStack {
                            Text("Personal dictionary")
                            Spacer()
                            Text("\(personalDictionaryTermCount) terms")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("transcription.dictionary")
                }
                }
                
                if category == .templates {
                    InsightTemplatesSettingsSections()
                }

                if category == .account {
                if appState.appMode == .managed {
                    ManagedAccountSettingsSection()

                    Section {
                        let planLayout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard))
                            : AnyLayout(HStackLayout())
                        planLayout {
                            Text("Plan")
                                .accessibilityIdentifier("billing.plan.title")
                            if !dynamicTypeSize.isAccessibilitySize { Spacer() }
                            if appState.shouldShowManagedSubscriptionPlaceholder {
                                Text("Checking…")
                                    .foregroundStyle(.secondary)
                            } else if appState.planShowsPro {
                                Text(appState.compPro.map { PlanCopy.compPlan($0) }
                                     ?? "Pro, \(Int(appState.displayMinutesLimit)) min/month")
                                    .foregroundStyle(.purple)
                                    .fontWeight(.medium)
                                    .accessibilityIdentifier("billing.plan.value")
                            } else {
                                Text("Free, 500 min/month")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        
                        if let ended = appState.endedCompPro, !appState.shouldShowManagedSubscriptionPlaceholder {
                            Text(PlanCopy.compEnded(ended))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("billing.plan.compEnded")
                        }

                        // An App Store subscription the server has not credited to this account
                        // (3.11.0). The plan row above stays the server's answer.
                        AppleEntitlementNoticeRows(
                            isPresentingEmail: $isPresentingElsewhereEmail,
                            isPresentingRecoveryKey: $isPresentingElsewhereRecoveryKey
                        )

                        if appState.shouldShowManagedSubscriptionPlaceholder {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Checking subscription status…")
                                    .foregroundStyle(.secondary)
                            }
                        } else if appState.planShowsPro {
                            if appState.compPro != nil {
                                // Complimentary Pro has no subscription behind it: nothing to manage.
                                Text(PlanCopy.compCaption)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("billing.plan.comp")
                            } else if appState.isProViaAccount {
                                Text("Pro comes from another device on your account. Manage the subscription from that device.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .id("subscription.viaAccount")
                            } else {
                                Button("Manage Subscription") {
                                    Task { await appState.openManageSubscriptionPage() }
                                }
                            }
                        } else if appState.appleEntitlementNotice != .confirming || isPurchasing {
                            // While a subscription is being confirmed there is nothing to buy.
                            Button {
                                guard !isPurchasing else { return }
                                isPurchasing = true
                                subscriptionMessage = nil
                                Task {
                                    let success = await appState.purchaseProSubscription()
                                    isPurchasing = false
                                    if success {
                                        subscriptionMessage = "Pro subscription is now active."
                                    } else {
                                        subscriptionMessage = appState.appStorePurchaseFailureMessage(fallback: "Purchase not completed.")
                                    }
                                }
                            } label: {
                                if isPurchasing {
                                    HStack {
                                        ProgressView()
                                        Text("Purchasing…")
                                    }
                                } else {
                                    Text("Upgrade to Pro, $4.99/month")
                                }
                            }
                            .accessibilityIdentifier("billing.purchase")
                        }

                        if !appState.shouldShowManagedSubscriptionPlaceholder && !appState.planShowsPro {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Miniti Pro Monthly")
                                    .accessibilityIdentifier("billing.product")
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                Text("$4.99/month · auto-renewable")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    Link(destination: URL(string: "https://miniti.app/terms")!) {
                                        Text("Terms").minitiMinimumControlTarget()
                                    }
                                    .accessibilityIdentifier("billing.terms")
                                    Text("•")
                                        .foregroundStyle(.secondary)
                                    Link(destination: URL(string: "https://miniti.app/privacy")!) {
                                        Text("Privacy").minitiMinimumControlTarget()
                                    }
                                    .accessibilityIdentifier("billing.privacy")
                                }
                                .font(.caption2)
                            }
                        }
                        
                        Button {
                            guard !isRestoringPurchases else { return }
                            isRestoringPurchases = true
                            subscriptionMessage = nil
                            Task {
                                let restored = await appState.restoreAppStorePurchases()
                                isRestoringPurchases = false
                                if restored {
                                    subscriptionMessage = "Purchases restored."
                                } else {
                                    subscriptionMessage = appState.appStorePurchaseFailureMessage(fallback: "No active App Store subscription found.")
                                }
                            }
                        } label: {
                            if isRestoringPurchases {
                                HStack {
                                    ProgressView()
                                        Text("Restoring…")
                                }
                            } else {
                                Text("Restore App Store purchases")
                            }
                        }
                        .accessibilityIdentifier("billing.restore")
                        Text("This restores a purchase from the App Store. It does not sign you into an account. Bought Pro already? Sign in to that account first.")
                            .accessibilityIdentifier("billing.restore.explanation")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        
                        if let subscriptionMessage {
                            Text(subscriptionMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        
                    } header: {
                        Text("Plan and billing")
                    }
                    .id("account.subscription")
                    
                    Section("Usage") {
                        if let usage = appState.usageInfo {
                            HStack {
                                Text("Minutes Used")
                                Spacer()
                                Text("\(Int(appState.displayMinutesUsed.rounded())) / \(Int(appState.displayMinutesLimit))")
                                    .foregroundStyle(.secondary)
                            }
                            
                            ProgressView(value: appState.displayUsagePercentage)
                                .tint(appState.isPro ? .purple : (appState.displayMinutesRemaining < 60 ? .orange : .green))
                            
                            HStack {
                                Text("Remaining")
                                Spacer()
                                Text(appState.formattedDisplayRemaining)
                                    .foregroundStyle(appState.displayMinutesRemaining < 60 ? .orange : (appState.isPro ? .purple : .green))
                                    .fontWeight(.medium)
                            }
                            
                            HStack {
                                Text("Resets")
                                Spacer()
                                Text(usage.resetsAt.formatted(date: .abbreviated, time: .omitted))
                                    .foregroundStyle(.secondary)
                            }
                        } else if appState.isLoadingUsage {
                            HStack {
                                Text("Loading usage…")
                                Spacer()
                                ProgressView()
                            }
                        } else {
                            HStack {
                                Text("Usage data unavailable")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Refresh") {
                                    Task { await appState.refreshUsage() }
                                }
                            }
                        }
                    }
                    .id("account.usage")

                    ManagedAccountDangerSection()
                }

                Section("Mode") {
                    APIModeOptions()
                .id("account.apiMode")
                    .onChange(of: appState.appModeRaw) { _, newValue in
                        if newValue == AppMode.managed.rawValue {
                            Task { await appState.refreshUsage() }
                        }
                    }
                    
                    Text(appState.appMode == .managed
                         ? (appState.shouldShowManagedSubscriptionPlaceholder
                            ? "Checking subscription status…"
                            : (appState.planShowsPro
                               ? (appState.compPro.map { PlanCopy.compSummary($0, minutesLimit: Int(appState.displayMinutesLimit)) }
                                  ?? "Pro subscription active. \(Int(appState.displayMinutesLimit)) minutes per month.")
                               : "500 free minutes per month via Miniti's backend."))
                         : "Audio and text go straight to your own Deepgram and OpenAI accounts, billed by them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // API Keys (BYOK mode)
                if appState.appMode == .byok {
                    Section("API Keys") {
                        APIKeyRow(
                            label: "Deepgram",
                            key: $appState.deepgramApiKey,
                            placeholder: "Enter Deepgram API key"
                        )
                        .id("account.deepgramKey")
                        
                        APIKeyRow(
                            label: "OpenAI",
                            key: $appState.openaiApiKey,
                            placeholder: "Enter OpenAI API key"
                        )
                        .id("account.openAIKey")
                    }
                }
                }
                
                // Audio
                if category == .recording {
                Section("Audio") {
                    HStack {
                        Text("Microphone")
                        Spacer()
                        HomeSetupStateObserver(state: appState.homeSetupState) {
                            if let permission = appState.homeSetupMicrophonePermission {
                                PermissionBadge_iOS(granted: permission == .authorized)
                            } else {
                                Text(appState.homeSetupState.permissionCheckUnavailable ? "Access check unavailable" : "Checking access")
                                    .font(.caption).foregroundStyle(ColorPalette.Text.secondary)
                            }
                        }
                    }
                    
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                .id("recording.permissions")
                }
                
                // Models (read-only)
                if category == .ai {
                Section("Speaker names") {
                    SpeakerNamesPicker_iOS()
                }
                .id("ai.speakerNames")

                Section("Models") {
                    HStack {
                        Text("Transcription")
                        Spacer()
                        Text("Deepgram Nova-3")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Speakers")
                        Spacer()
                        Text(appState.onDeviceSpeakerSeparationEnabled ? "This device (Nemotron 3)" : "Deepgram")
                            .foregroundStyle(.secondary)
                    }

                    HStack {
                        Text("Insights")
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("gpt-6-luna · summaries and helpers")
                            Text("gpt-5.4-mini-2026-03-17 · specialist insights")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                    }

                    Text("Change the speaker model under Transcription. Summaries use the provider chosen under Account.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .id("ai.models")

                Section("Provider Mode") {
                    LabeledContent("Current mode", value: appState.appMode == .byok ? "My own accounts" : "Managed by Miniti")
                    Text(appState.appMode == .byok
                         ? "Transcription and insights use the Deepgram and OpenAI keys saved under Account. Calendar, webhooks, Playbook, and Smart meetings remain available in BYOK mode."
                         : "miniti supplies the transcription and insight providers for your plan. Integration and meeting-automation settings work the same way as in BYOK mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Meeting Investigations") {
                    Text("Web investigations run inside miniti using OpenAI only when you tap Investigate. Results include clickable source citations; nothing runs automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .id("ai.investigations")
                }
                
                // Device
                if category == .account {
                Section("Device") {
                    HStack {
                        Text("Device ID")
                        Spacer()
                        Text(DeviceIdentifier.getOrCreateDeviceId())
                            .foregroundStyle(.secondary)
                            .font(.system(.caption2, design: .default))
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                }
                .id("account.deviceID")
                }

                if category == .recording {
                Section("Recording") {
                    Picker("Auto-stop after silence", selection: $appState.autoStopMinutes) {
                        Text("Off").tag(0)
                        Text("3 minutes").tag(3)
                        Text("5 minutes").tag(5)
                        Text("10 minutes").tag(10)
                        Text("15 minutes").tag(15)
                    }
                    .id("recording.autoStop")
                    Text("Automatically stop recording when no speech is detected for the selected duration.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                }

                Section("Live Activity") {
                    Toggle("Show transcript on Lock Screen", isOn: $showTranscriptInLiveActivity)
                        .id("recording.liveActivityTranscript")
                        .onChange(of: showTranscriptInLiveActivity) { _, _ in
                            appState.refreshLiveActivityPrivacySetting()
                        }
                    Text("Shows the latest transcript line in the Lock Screen and expanded Dynamic Island while recording. Turn this off to keep transcript text private; the timer and recording status remain visible.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                }

                if category == .notifications {
                Section("Meeting Nudges") {
                    Toggle("Notify me about incisive questions", isOn: $appState.notifyOnIncisiveQuestions)
                        .id("notifications.questions")
                        .onChange(of: appState.notifyOnIncisiveQuestions) { _, newValue in
                            if newValue {
                                appState.requestQuestionNotificationPermission()
                            }
                        }
                    Text("Sends a notification during recording when the AI spots a high-priority question you should ask. Only fires when the app is in the background, limited to one every 2 minutes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Nudge me when I'm monologuing", isOn: $appState.notifyOnMonologue)
                        .id("notifications.monologue")
                        .onChange(of: appState.notifyOnMonologue) { _, newValue in
                            if newValue {
                                appState.requestNudgeNotificationPermission()
                            }
                        }
                    Text("Gently alerts you if you've been talking for roughly a minute or more without interruption. Only fires when the app is in the background, limited to one every 3 minutes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Nudge me when I'm using too many fillers", isOn: $appState.notifyOnHighFillerRate)
                        .id("notifications.fillers")
                        .onChange(of: appState.notifyOnHighFillerRate) { _, newValue in
                            if newValue {
                                appState.requestNudgeNotificationPermission()
                            }
                        }
                    Text("Alerts you when filler words like \"um\" and \"uh\" spike in your last minute of speaking. Uses your configured filler list per language. Only fires when the app is in the background, limited to one every 3 minutes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Remind me 1 minute before upcoming meetings", isOn: $appState.notifyOnUpcomingMeeting)
                        .id("notifications.upcomingMeeting")
                        .onChange(of: appState.notifyOnUpcomingMeeting) { _, newValue in
                            if newValue {
                                appState.requestNudgeNotificationPermission { _ in
                                    Task { @MainActor in appState.rescheduleMeetingReminders() }
                                }
                            } else {
                                appState.rescheduleMeetingReminders()
                            }
                        }
                    Text("Fires a notification about 60 seconds before each upcoming Google Calendar event starts. Requires Google Calendar to be connected. In addition to Calendar's own alerts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                WatchSettingsSection()
                }

                if category == .data {
                Section("Import from Granola") {
                    Link(destination: GranolaCSVImporter.exportURL) {
                        HStack {
                            Label("Export meetings in Granola", systemImage: "arrow.up.right.square")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        isGranolaImporterPresented = true
                    } label: {
                        if isImportingGranola {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Importing…")
                            }
                        } else {
                            Label("Import Granola export", systemImage: "tray.and.arrow.down")
                        }
                    }
                    .disabled(isImportingGranola || appState.persistentStoreFailure != nil)

                    if appState.persistentStoreFailure != nil {
                        Text("import is unavailable until the meeting database opens")
                            .font(.caption)
                            .foregroundStyle(ColorPalette.Status.error)
                    }

                    if let granolaImportMessage {
                        Label(
                            granolaImportMessage,
                            systemImage: granolaImportFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(granolaImportFailed ? ColorPalette.Status.error : ColorPalette.Accent.green)
                    }

                    Text("Granola opens Profile → Account management. Choose Generate CSV, then pick the emailed zip here, or the CSV files inside it. Granola's transcripts carry no speakers or timings, so an imported meeting shows one speaker and an estimated length. Importing again skips meetings already in miniti.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .id("data.granola")
                }

                if category == .calendar {
                Section("Calendar and automation") {
                    HStack {
                        Toggle("Smart meetings", isOn: $appState.smartMeetingsEnabled)
                        MinitiDocumentationLink(topic: .smartMeetings)
                    }
                        .id("integrations.smartMeetings")
                    Text("Notices when a meeting may have ended or another meeting is approaching, then helps you finish, save, and start the right recording. Works with or without Google Calendar.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Toggle("Enable Google Calendar", isOn: $appState.googleCalendarEnabled)
                        MinitiDocumentationLink(topic: .calendar)
                    }
                        .id("integrations.googleCalendar")
                    Text("Show upcoming meetings on the home screen and pre-fill meeting context with attendees.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if appState.googleCalendarEnabled {
                    if appState.accountConnectionsEnabled {
                        AccountConnectionPicker(provider: .google)
                    } else {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(appState.isGoogleCalendarConnected ? ColorPalette.Status.connected : ColorPalette.Status.disconnected)
                                .frame(width: 8, height: 8)

                            if appState.isGoogleCalendarConnected {
                                if let email = appState.googleCalendarEmail {
                                    Text(email)
                                        .font(.system(size: 12, design: .default))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else {
                                    Text("connected")
                                        .font(.system(size: 12, design: .default))
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text("not connected")
                                    .font(.system(size: 12, design: .default))
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if appState.isGoogleCalendarConnected {
                                Button("Disconnect") {
                                    Task { await appState.googleDisconnect() }
                                }
                            } else {
                                Button("Connect") {
                                    Task { await appState.googleConnect() }
                                }
                            }
                        }

                        }
                    Text("Read-only access to calendar events. miniti never modifies your calendar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if appState.isGoogleCalendarConnected {
                            Toggle("Auto-start recording", isOn: $appState.autoStartFromCalendar)
                                .id("integrations.autoStart")
                            Text("Show a 15-second countdown when a calendar meeting starts. Dismiss to skip. Only fires while miniti is open in the foreground.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Toggle("Auto-stop after meeting ends", isOn: $appState.autoStopFromCalendar)
                                .id("integrations.calendarAutoStop")
                            Text("Automatically stop recording when the calendar event ends and no one is speaking.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                }

                if category == .calendar, appState.accountConnectionsEnabled {
                    Section("Account CRM connections") {
                        Text("Attio").font(.headline)
                        AccountConnectionPicker(provider: .attio)
                        Text("Twenty").font(.headline)
                        AccountConnectionPicker(provider: .twenty)
                    }
                }
                if category == .calendar, appState.googleCalendarEnabled {
                    CalendarMeetingFiltersSection()
                }

                if category == .webhooks {
                Section("Webhooks") {
                    TextField("Webhook URL", text: $appState.webhookURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .id("integrations.webhook")
                    if !appState.webhookURL.isEmpty {
                        if let message = WebhookService.validationMessage(for: appState.webhookURL) {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(ColorPalette.Status.error)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Label("valid URL", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(ColorPalette.Accent.green)
                        }
                    }
                    Text("POST meeting data as JSON when a meeting is saved or insights are updated. Works with Zapier, Make, n8n, or any webhook endpoint. The payload includes the full transcript and attendee names, so it is only ever sent over https. A delivery that fails is retried for up to a day; each request carries an X-Miniti-Delivery-Id header so your receiver can ignore repeats.")
                    DeliveryStatusRow_iOS(outbox: appState.deliveryOutbox)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                }

                if category == .playbook {
                DocsMCPSettingsSection_iOS()
                    .id("playbook.server")
                }

                if category == .privacy {
                Section("Deepgram and OpenAI") {
                    ThirdPartyAIConsentRow()
                }
                .id("privacy.thirdPartyAI")
                Section("Folders") {
                    FolderSuggestionToggle()
                }
                .id("privacy.folderSuggestions")
                Section("Privacy") {
                    Text("Private mode is available in the Mac app. On this device, you can choose Local in a meeting to keep it off miniti cloud.")
                    Text("Voices (Settings, Transcription) keeps voice fingerprints on this device only: 192 numbers per person, never synced, exported or sent anywhere. Forget any of them there; turning Remember voices off deletes them all.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .id("privacy.privateMode")
                Section("Diagnostics") {
                    Toggle("Share Diagnostics", isOn: $shareDiagnostics)
                        .id("privacy.diagnostics")
                    Text("On by default in managed mode. Sends structured reliability events (errors, reconnects, health states) so problems can be fixed. Never includes transcript or audio content. Nothing is sent in bring-your-own-keys mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                }

                if category == .privacy {
                DataFlowRowsView { jump in
                    if let item = SettingsSearchCatalog.items.first(where: { $0.id == jump.target }) {
                        // Value based, so both the compact stack and the iPad detail stack own it
                        // and a navigation request can clear it.
                        if item.destination == .privacy {
                            Button("Configure") { appState.jumpToSetting(item.id) }
                                .accessibilityLabel("Configure: \(jump.label)")
                        } else {
                            NavigationLink("Configure", value: SettingsRoute(destination: item.destination, target: item.id))
                                .accessibilityLabel("Configure: \(jump.label)")
                        }
                    }
                }
                .id("sending.overview")
                }

                if category == .models {
                    LocalModelsSettingsSections(embedder: appState.voicePrintEmbedder) { target in
                        if let item = SettingsSearchCatalog.items.first(where: { $0.id == target }) {
                            NavigationLink("Configure", value: SettingsRoute(destination: item.destination, target: item.id))
                        }
                    }
                    .id("privacy.models")
                }

                if category == .api {
                    CloudSettingsSections(engine: appState.cloudSync, mode: .api)
                }

                if category == .cloud {
                    CloudSettingsSections(engine: appState.cloudSync)
                }

                if category == .help { HelpSettingsSections() }

                if category == .about {
                Section("About") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
                            .accessibilityIdentifier("settings.about.version")
                            .foregroundStyle(.secondary)
                            .onTapGesture {
                                handleVersionTap()
                            }
                    }
                    .id("about.version")
                    Text("Pro is an auto-renewable subscription. Cancel anytime in Apple ID subscriptions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Link(destination: URL(string: "https://miniti.app")!) {
                        HStack {
                            Text("Website")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Link(destination: URL(string: "https://miniti.app/docs")!) {
                        HStack {
                            Text("Docs")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("about.docs")
                    Link(destination: URL(string: "https://miniti.app/roadmap")!) {
                        HStack {
                            Text("Roadmap")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Link(destination: URL(string: "https://miniti.app/changelog")!) {
                        HStack {
                            Text("Changelog")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Link(destination: URL(string: "https://miniti.app/privacy")!) {
                        HStack {
                            Text("Privacy")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("about.legal")
                    Link(destination: URL(string: "https://miniti.app/terms")!) {
                        HStack {
                            Text("Terms")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Link(destination: URL(string: "itms-apps://apps.apple.com/app/id6759067308")!) {
                        HStack {
                            Text("Rate on App Store")
                            Spacer()
                            Image(systemName: "star")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    AcknowledgementsSection()
                        .id("about.acknowledgements")
                }
                }
            }
            // Section headers can be recycled after scrolling. Keep these presenters on the
            // persistent Form so either card action still opens its sheet below the fold.
            .modifier(SubscriptionElsewhereSheets(
                isPresentingEmail: $isPresentingElsewhereEmail,
                isPresentingRecoveryKey: $isPresentingElsewhereRecoveryKey
            ))
            .settingsSearchScrolling_iOS(for: category)
            .task {
                if category == .recording { appState.refreshHomeSetupMicrophonePermission() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, category == .recording { appState.refreshHomeSetupMicrophonePermission() }
            }
            .navigationTitle(category.title)
            .navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden)
            .background(ColorPalette.Background.primary)
            .minitiSheet(isPresented: $showDebugLog) {
                DebugLogView()
                    .modifier(AccountUITestReadingScopeProbe(name: "debugLog", alignment: .topLeading))
            }
            .fileImporter(
                isPresented: $isGranolaImporterPresented,
                allowedContentTypes: [.zip, .commaSeparatedText, .plainText],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    importGranolaCSV(from: urls)
                } else if case .failure(let error) = result {
                    granolaImportFailed = true
                    granolaImportMessage = error.localizedDescription
                }
            }
            .onAppear {
                appState.selectedSettingsTab = category.rawValue
                guard let initialSearchTarget else { return }
                appState.pendingSettingsSearchTarget = nil
                DispatchQueue.main.async {
                    appState.pendingSettingsSearchTarget = initialSearchTarget
                }
            }
        .preferredColorScheme(.dark)
    }

    private func importGranolaCSV(from urls: [URL]) {
        guard appState.persistentStoreFailure == nil, !urls.isEmpty else { return }
        isImportingGranola = true
        granolaImportMessage = nil
        granolaImportFailed = false
        Task {
            do {
                let parsed = try await GranolaCSVImporter.load(from: urls)
                let result = try GranolaCSVImporter.importMeetings(
                    parsed,
                    into: modelContext,
                    defaultLanguage: appState.defaultLanguage
                )
                granolaImportMessage = result.message
            } catch {
                granolaImportFailed = true
                granolaImportMessage = error.localizedDescription
                DebugLogger.shared.log(.app, "Granola CSV import FAILED: \(error.localizedDescription)")
            }
            isImportingGranola = false
        }
    }

    private var personalDictionaryTermCount: Int {
        guard let decoded = try? JSONDecoder().decode([String].self, from: personalDictionaryTermsData) else {
            return 0
        }

        return PersonalDictionaryPreferences.normalizedTerms(decoded).count
    }
    
    private func handleVersionTap() {
        let now = Date()
        if let last = lastVersionTap, now.timeIntervalSince(last) < 1.5 {
            versionTapCount += 1
        } else {
            versionTapCount = 1
        }
        lastVersionTap = now
        if versionTapCount >= 5 {
            showDebugLog = true
            versionTapCount = 0
        }
    }
    
}

struct FillerSettingsDetail_iOS: View {
    @EnvironmentObject var appState: AppState
    @State private var fillers: [String] = []
    @State private var newFiller = ""
    @State private var editingIndex: Int?
    @State private var editingText = ""
    @State private var validationMessage: String?
    
    var body: some View {
        Form {
            Section {
                Text("These words and phrases are tracked in Coaching. The list updates when you change the default language in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            Section("Tracked Fillers") {
                ForEach(Array(fillers.enumerated()), id: \.offset) { index, filler in
                    HStack {
                        Text(filler)
                            .lineLimit(2)
                        Spacer()
                        Button {
                            editingIndex = index
                            editingText = filler
                            validationMessage = nil
                        } label: {
                            Image(systemName: "pencil")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit \(filler)")
                        
                        Button(role: .destructive) {
                            removeFiller(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete \(filler)")
                    }
                }
                
                HStack {
                    TextField("Add phrase (example: i think)", text: $newFiller)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit {
                            addFiller()
                        }
                    Button("Add") {
                        addFiller()
                    }
                    .disabled(newFiller.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                
                if let validationMessage {
                    Text(validationMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            
            Section("Actions") {
                Button("Reset to defaults") {
                    fillers = TrainingFillerPreferences.defaultFillers(for: appState.defaultLanguage)
                    persistFillers()
                    validationMessage = "Restored default filler list."
                }
                HStack {
                    Text("Tracked phrases")
                    Spacer()
                    Text("\(fillers.count)")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Filler Detection")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            fillers = TrainingFillerPreferences.currentFillers(for: appState.defaultLanguage)
        }
        .alert("Edit filler phrase", isPresented: Binding(
            get: { editingIndex != nil },
            set: { showing in
                if !showing {
                    editingIndex = nil
                    editingText = ""
                }
            }
        )) {
            TextField("Phrase", text: $editingText)
            Button("Cancel", role: .cancel) {
                editingIndex = nil
                editingText = ""
            }
            Button("Save") {
                saveEditedFiller()
            }
        }
    }
    
    private func addFiller() {
        let trimmed = newFiller.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        fillers.append(trimmed)
        newFiller = ""
        persistFillers()
        validationMessage = nil
    }
    
    private func removeFiller(at index: Int) {
        guard fillers.indices.contains(index) else { return }
        fillers.remove(at: index)
        persistFillers()
        validationMessage = nil
    }
    
    private func saveEditedFiller() {
        guard let editingIndex, fillers.indices.contains(editingIndex) else { return }
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            validationMessage = "Filler phrase cannot be empty."
            return
        }
        fillers[editingIndex] = trimmed
        self.editingIndex = nil
        editingText = ""
        persistFillers()
        validationMessage = nil
    }
    
    private func persistFillers() {
        let normalized = TrainingFillerPreferences.normalizedFillers(fillers)
        fillers = normalized.isEmpty ? TrainingFillerPreferences.defaultFillers(for: appState.defaultLanguage) : normalized
        TrainingFillerPreferences.save(fillers, for: appState.defaultLanguage)
        appState.recomputeTrainingMetrics()
    }
}

struct PersonalDictionaryDetail_iOS: View {
    @EnvironmentObject private var appState: AppState
    @State private var dictionaryTerms: [String] = []
    @State private var newDictionaryTerm = ""
    @State private var editingIndex: Int?
    @State private var editingText = ""
    @State private var validationMessage: String?
    @State private var corrections: [PersonalDictionaryPreferences.CorrectionPair] = []
    @State private var newHeard = ""
    @State private var newCorrect = ""
    @State private var correctionValidationMessage: String?

    var body: some View {
        Form {
            Section {
                Text("Add product names, customer names, acronyms, or uncommon words that Deepgram should treat as real terms. Used when a new recording connects.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Personal Terms") {
                ForEach(Array(dictionaryTerms.enumerated()), id: \.offset) { index, term in
                    HStack {
                        Text(term)
                            .lineLimit(2)
                        Spacer()
                        Button {
                            editingIndex = index
                            editingText = term
                            validationMessage = nil
                        } label: {
                            Image(systemName: "pencil")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit \(term)")

                        Button(role: .destructive) {
                            removeDictionaryTerm(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete \(term)")
                    }
                }

                HStack {
                    TextField("Add word (example: Lightdash)", text: $newDictionaryTerm)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit {
                            addDictionaryTerm()
                        }
                    Button("Add") {
                        addDictionaryTerm()
                    }
                    .disabled(newDictionaryTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let validationMessage {
                    Text(validationMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Corrections") {
                Text("Heard → corrected. Applied live for the rest of the meeting, and on the next Deepgram connect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(Array(corrections.enumerated()), id: \.element.id) { index, pair in
                    HStack {
                        Text("\(pair.heard) → \(pair.correct)")
                            .lineLimit(2)
                        Spacer()
                        Button(role: .destructive) {
                            removeCorrection(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete correction \(pair.heard)")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    TextField("heard", text: $newHeard)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("correct to", text: $newCorrect)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { addCorrection() }
                    Button("Add correction") { addCorrection() }
                        .disabled(
                            newHeard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || newCorrect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                }

                if let correctionValidationMessage {
                    Text(correctionValidationMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Summary") {
                HStack {
                    Text("Personal terms")
                    Spacer()
                    Text("\(dictionaryTerms.count)")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Corrections")
                    Spacer()
                    Text("\(corrections.count)")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Personal Dictionary")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            dictionaryTerms = PersonalDictionaryPreferences.currentTerms()
            corrections = PersonalDictionaryPreferences.currentCorrections()
        }
        .alert("Edit dictionary term", isPresented: Binding(
            get: { editingIndex != nil },
            set: { showing in
                if !showing {
                    editingIndex = nil
                    editingText = ""
                }
            }
        )) {
            TextField("Term", text: $editingText)
            Button("Cancel", role: .cancel) {
                editingIndex = nil
                editingText = ""
            }
            Button("Save") {
                saveEditedDictionaryTerm()
            }
        }
    }

    private func addDictionaryTerm() {
        let trimmed = newDictionaryTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dictionaryTerms.append(trimmed)
        newDictionaryTerm = ""
        persistDictionaryTerms()
        validationMessage = nil
    }

    private func removeDictionaryTerm(at index: Int) {
        guard dictionaryTerms.indices.contains(index) else { return }
        dictionaryTerms.remove(at: index)
        persistDictionaryTerms()
        validationMessage = nil
    }

    private func saveEditedDictionaryTerm() {
        guard let editingIndex, dictionaryTerms.indices.contains(editingIndex) else { return }
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            validationMessage = "Dictionary term cannot be empty."
            return
        }
        dictionaryTerms[editingIndex] = trimmed
        self.editingIndex = nil
        editingText = ""
        persistDictionaryTerms()
        validationMessage = nil
    }

    private func persistDictionaryTerms() {
        dictionaryTerms = PersonalDictionaryPreferences.normalizedTerms(dictionaryTerms)
        PersonalDictionaryPreferences.save(dictionaryTerms)
    }

    private func addCorrection() {
        let heard = newHeard.trimmingCharacters(in: .whitespacesAndNewlines)
        let correct = newCorrect.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty, !correct.isEmpty else { return }
        guard heard.lowercased() != correct.lowercased() else {
            correctionValidationMessage = "Heard and corrected text must differ."
            return
        }
        switch PersonalDictionaryPreferences.upsertCorrection(heard: heard, correct: correct) {
        case .saved:
            newHeard = ""
            newCorrect = ""
            persistCorrections()
            correctionValidationMessage = nil
        case .full:
            correctionValidationMessage = "The dictionary holds up to \(PersonalDictionaryPreferences.maxCorrections) corrections. Remove one first."
        case .invalid:
            correctionValidationMessage = "Heard and corrected text must differ."
        }
    }

    private func removeCorrection(at index: Int) {
        guard corrections.indices.contains(index) else { return }
        corrections.remove(at: index)
        persistCorrections()
        correctionValidationMessage = nil
    }

    private func persistCorrections() {
        PersonalDictionaryPreferences.saveCorrections(corrections)
        corrections = PersonalDictionaryPreferences.currentCorrections()
        dictionaryTerms = PersonalDictionaryPreferences.currentTerms()
        appState.reloadTranscriptCorrector()
    }
}

// MARK: - API Key Row

struct APIKeyRow: View {
    let label: String
    @Binding var key: String
    let placeholder: String
    @State private var showKey = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.headline)
            
            HStack {
                if showKey {
                    TextField(placeholder, text: $key)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, design: .default))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } else {
                    SecureField(placeholder, text: $key)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, design: .default))
                }
                
                Button {
                    showKey.toggle()
                } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showKey ? "Hide \(label) API key" : "Show \(label) API key")
            }
            
            HStack(spacing: 4) {
                Circle()
                    .fill(key.isEmpty ? ColorPalette.Status.noApiKey : ColorPalette.Status.success)
                    .frame(width: 6, height: 6)
                Text(key.isEmpty ? "Not set" : "Configured")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct DocsMCPSettingsSection_iOS: View {
    @EnvironmentObject var appState: AppState
    @State private var isTesting = false
    @State private var testMessage: String?
    @State private var testSucceeded = false

    var body: some View {
        Section("Playbook") {
            TextField("Docs MCP URL", text: $appState.docsMCPURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !appState.docsMCPURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if appState.validatedDocsMCPURL != nil {
                    Label("valid https URL", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(ColorPalette.Accent.green)
                } else {
                    Label("invalid URL: https only, no localhost/private hosts", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(ColorPalette.Status.error)
                }
            }
            Button(isTesting ? "testing…" : "Test Connection") {
                Task { await testConnection() }
            }
            .disabled(isTesting || appState.validatedDocsMCPURL == nil)
            if let testMessage {
                Text(testMessage)
                    .font(.caption)
                    .foregroundStyle(testSucceeded ? ColorPalette.Accent.green : ColorPalette.Status.error)
            }
            Text("HTTPS Streamable HTTP MCP server for product docs. In the Playbook insight view, choose a topic when you want an answer with citations. Example: https://docs.lightdash.com/mcp")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Looking up docs sends recent transcript text from the meeting to this docs host to search for relevant pages.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @MainActor
    private func testConnection() async {
        guard let url = appState.validatedDocsMCPURL else { return }
        isTesting = true
        testMessage = nil
        defer { isTesting = false }
        do {
            let tool = try await DocsMCPService.probe(mcpURL: url)
            testSucceeded = true
            testMessage = "found search tool: \(tool.name)"
        } catch {
            testSucceeded = false
            testMessage = error.localizedDescription
        }
    }
}

// MARK: - Permission Badge

struct PermissionBadge_iOS: View {
    let granted: Bool
    
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
            Text(granted ? "Granted" : "Not Granted")
        }
        .font(.caption)
        .foregroundStyle(granted ? .green : .red)
    }
}


/// Live status line for the on-device speaker separation toggle.
private struct OnDeviceSpeakerSeparationStatusText: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var service: OnDeviceDiarizationService

    var body: some View {
        Text(service.statusDescription)
            .font(.caption)
            .foregroundStyle(.secondary)
        if appState.onDeviceSpeakerSeparationEnabled {
            switch service.retryAvailability(recordingActive: appState.isRecording || appState.isStartingMeeting || appState.isFinalizingMeeting) {
            case .hidden:
                EmptyView()
            case .available:
                Button { appState.refreshOnDeviceDiarizationAvailability() } label: {
                    MinitiControlLabel { Label("Load model again", systemImage: "arrow.clockwise") }
                }
                .buttonStyle(.plain)
            case .afterRecording:
                Text("You can load it again when this recording ends.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Webhook delivery health on iOS: waiting and failed counts with retry and discard.
struct DeliveryStatusRow_iOS: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var outbox: DeliveryOutbox

    var body: some View {
        if let error = appState.webhookResendError ?? outbox.persistenceError {
            Text(error).font(.caption).foregroundStyle(ColorPalette.Status.error)
            Button("Try again") { appState.retryWebhookDeliveries() }
        }
        if let line = appState.webhookDeliveryStatusLine {
            VStack(alignment: .leading, spacing: 6) {
                Label(line, systemImage: outbox.failed(.webhook).isEmpty ? "clock.arrow.circlepath" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(outbox.failed(.webhook).isEmpty ? Color.secondary : ColorPalette.Status.error)
                HStack(spacing: 12) {
                    Button(outbox.failed(.webhook).isEmpty ? "Retry now" : "Resend current meeting") {
                        if outbox.failed(.webhook).isEmpty { appState.retryWebhookDeliveries() }
                        else { appState.resendFailedWebhooks() }
                    }
                    if !outbox.failed(.webhook).isEmpty {
                        Button("Discard failed") { outbox.discardFailed(.webhook) }
                    }
                }
                .font(.caption)
            }
        }
    }
}


/// Off, GPT, or Jev (managed only, beta). One control for what used to be two toggles in two tabs.
private struct SpeakerNamesPicker_iOS: View {
    @EnvironmentObject private var appState: AppState

    private enum Choice: String, CaseIterable { case off, gpt, jev }

    private var choice: Binding<Choice> {
        Binding(
            get: {
                guard appState.autoInferSpeakerNames else { return .off }
                return appState.jevClassifierEnabled && appState.appMode == .managed ? .jev : .gpt
            },
            set: { value in
                appState.autoInferSpeakerNames = value != .off
                appState.jevClassifierEnabled = value == .jev
            }
        )
    }

    var body: some View {
        Picker("Speaker names", selection: choice) {
            Text("Off").tag(Choice.off)
            Text("GPT").tag(Choice.gpt)
            if appState.appMode == .managed {
                Text("Jev").tag(Choice.jev)
            }
        }
        .pickerStyle(.segmented)
        Text("Names speakers from the conversation, using calendar attendees as hints when connected. GPT reads the transcript. Jev, TypeSafe's classifier, matches attendees in under a second and also spots sales conversations; it sends short recent windows to TypeSafe through miniti's servers. Managed accounts only. Speakers stay \"You\" and \"Speaker N\" until a name is confident.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
