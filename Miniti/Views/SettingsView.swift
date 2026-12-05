import SwiftUI
import SwiftData
import ServiceManagement
import AppKit
import AVFoundation
import UniformTypeIdentifiers

struct SettingsSearchFocusActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var settingsSearchFocusAction: (() -> Void)? {
        get { self[SettingsSearchFocusActionKey.self] }
        set { self[SettingsSearchFocusActionKey.self] = newValue }
    }
}

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @State private var searchText = ""
    @State private var selectedDestination: SettingsDestination = .general
    @FocusState private var isSearchFocused: Bool

    private var searchResults: [SettingsSearchItem] {
        SettingsSearchCatalog.availableItems(on: .macOS, appMode: appState.appMode)
            .filter { $0.matches(searchText) }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search settings", text: $searchText)
                        .textFieldStyle(.plain)
                        .focused($isSearchFocused)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear settings search")
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                .padding(10)

                Divider()

            List(selection: $selectedDestination) {
                if searchText.isEmpty {
                    ForEach(SettingsGroup.allCases) { group in
                        Section(group.title) {
                            ForEach(group.destinations.filter { SettingsDestination.available(on: .macOS).contains($0) }) { destination in
                                destinationRow(destination)
                            }
                        }
                    }
                } else if searchResults.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    Section("Results") {
                        ForEach(searchResults) { item in
                            Button {
                                openSearchResult(item)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .foregroundStyle(.primary)
                                    Text(item.breadcrumb)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            }
            .frame(width: 230)

            Divider()

            VStack(spacing: 0) {
                HStack {
                    Text(selectedDestination.title)
                        .font(.title2.weight(.semibold))
                    Spacer()
                }
                .padding(.horizontal, 20)
                .frame(height: 52)

                Divider()

                settingsDetail(for: selectedDestination)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 800, idealWidth: 880, minHeight: 520, idealHeight: 600)
        .focusedSceneValue(\.settingsSearchFocusAction) {
            isSearchFocused = true
        }
        .onAppear {
            selectedDestination = SettingsDestination.fromLegacyID(appState.selectedSettingsTab)
        }
        .onChange(of: selectedDestination) { _, destination in
            guard appState.selectedSettingsTab != destination.rawValue else { return }
            appState.selectedSettingsTab = destination.rawValue
            appState.pendingSettingsSearchTarget = nil
        }
        .onChange(of: appState.selectedSettingsTab) { _, destinationID in
            let destination = SettingsDestination.fromLegacyID(destinationID)
            guard selectedDestination != destination else { return }
            selectedDestination = destination
        }
        .onReceive(NotificationCenter.default.publisher(for: .minitiGoogleOAuthCallback)) { notification in
            guard let callbackURL = notification.userInfo?["url"] as? URL else { return }
            Task { @MainActor in
                await appState.handleGoogleOAuthCallback(callbackURL)
            }
        }
    }

    @ViewBuilder
    private func destinationRow(_ destination: SettingsDestination) -> some View {
        Label(destination.title, systemImage: destination.systemImage)
            .tag(destination)
    }

    @ViewBuilder
    private func settingsDetail(for destination: SettingsDestination) -> some View {
        switch destination {
        case .general:
            GeneralSettingsView()
        case .account:
            AccountSettingsView()
        case .recording:
            AudioSettingsView()
        case .transcription:
            TranscriptionSettingsView()
        case .ai:
            AISettingsView()
        case .templates:
            InsightTemplatesSettingsView()
        case .notifications:
            NotificationsSettingsView()
        case .calendar:
            IntegrationsSettingsView(content: .calendar)
        case .crm:
            IntegrationsSettingsView(content: .crm)
        case .webhooks:
            IntegrationsSettingsView(content: .webhooks)
        case .playbook:
            IntegrationsSettingsView(content: .docsMCP)
        case .data:
            IntegrationsSettingsView(content: .dataExport)
        case .privacy:
            PrivacySettingsView()
        case .cloud:
            CloudSettingsView()
        case .models:
            ModelsSettingsView()
        case .api:
            APIAccessSettingsView()
        case .help:
            Form { HelpSettingsSections() }
                .formStyle(.grouped)
                .padding()
                .settingsSearchScrolling(for: .help)
        case .about:
            AboutSettingsView()
        }
    }

    private func openSearchResult(_ item: SettingsSearchItem) {
        selectedDestination = item.destination
        appState.pendingSettingsSearchTarget = nil
        DispatchQueue.main.async {
            appState.pendingSettingsSearchTarget = item.id
        }
    }
}

private struct SettingsScrollTargetModifier: ViewModifier {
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

extension View {
    func settingsSearchScrolling(for destination: SettingsDestination) -> some View {
        modifier(SettingsScrollTargetModifier(destination: destination))
    }
}

// MARK: - Account Settings (Mode + Usage)

struct AccountSettingsView: View {
    @EnvironmentObject var appState: AppState
    @State private var showRestoreSheet = false
    @State private var licenseKeyInput = ""
    @State private var isRestoring = false
    @State private var restoreError: String?
    
    var body: some View {
        Form {
            Section("Mode") {
                APIModeOptions()
                .id("account.apiMode")
                .onChange(of: appState.appModeRaw) { _, newValue in
                    if newValue == AppMode.managed.rawValue {
                        Task { await appState.refreshUsage() }
                    }
                }
                
                Text(appState.appMode == .managed
                     ? (appState.planShowsPro
                        ? (appState.compPro.map { PlanCopy.compSummary($0, minutesLimit: Int(appState.usageInfo?.minutesLimit ?? 5000)) }
                           ?? "Pro subscription active. \(Int(appState.usageInfo?.minutesLimit ?? 5000)) minutes per month.")
                        : "API calls routed through Miniti's backend. 500 free minutes per month.")
                     : "Use your own Deepgram and OpenAI API keys. No limits, no tracking.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            if appState.appMode == .managed {
                ManagedAccountSettingsSection()

                Section("Plan and billing") {
                    PurchaseReturnStatusView(controller: appState.purchaseReturn)
                    if appState.planShowsPro {
                        HStack {
                            Text("Plan")
                            Spacer()
                            Text(appState.compPro.map { PlanCopy.compPlan($0) }
                                 ?? "Pro, \(Int(appState.usageInfo?.minutesLimit ?? 5000)) min/month")
                                .foregroundStyle(Color(hex: "A78BFA"))
                                .fontWeight(.medium)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("billing.plan")
                        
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
                    } else {
                        HStack {
                            Text("Plan")
                            Spacer()
                            Text("Free, 500 min/month")
                                .foregroundStyle(.secondary)
                        }

                        if appState.usageInfo?.appStoreSubscriptionIOSOnly == true {
                            Text("Your App Store subscription covers iPhone and iPad. Pro on this Mac is separate.")
                                .font(.caption)
                                .foregroundStyle(ColorPalette.Text.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("billing.plan.appStoreIOSOnly")
                        }

                        if let ended = appState.endedCompPro {
                            Text(PlanCopy.compEnded(ended))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("billing.plan.compEnded")
                        }
                        
                        Button("Upgrade to Pro ($5/month, 5,000 min)") {
                            Task { await appState.openSubscribePage() }
                        }
                    }
                    
                    Button("Restore Pro purchase with a license key") {
                        showRestoreSheet = true
                    }
                    Text("This restores a purchase. It does not sign you into an account. Bought Pro already? Sign in to that account first.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .id("account.subscription")
                
                Section("Usage") {
                    if let usage = appState.usageInfo {
                        HStack {
                            Text("Minutes Used")
                            Spacer()
                            Text("\(Int(usage.minutesUsed.rounded())) / \(Int(usage.minutesLimit))")
                                .foregroundStyle(.secondary)
                        }
                        
                        ProgressView(value: usage.usagePercentage)
                            .tint(usage.isPro ? .purple : (usage.minutesRemaining < 60 ? .orange : .green))
                        
                        HStack {
                            Text("Remaining")
                            Spacer()
                            Text(usage.formattedRemaining)
                                .foregroundStyle(usage.minutesRemaining < 60 ? .orange : (usage.isPro ? .purple : .green))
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
                                .controlSize(.small)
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

            if appState.appMode == .byok {
                APISettingsView()
            }
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .account)
        .sheet(isPresented: $showRestoreSheet) {
            RestoreLicenseKeySheet(
                licenseKeyInput: $licenseKeyInput,
                isRestoring: $isRestoring,
                restoreError: $restoreError,
                onRestore: {
                    isRestoring = true
                    restoreError = nil
                    Task {
                        let outcome = await appState.restoreSubscription(licenseKey: licenseKeyInput)
                        isRestoring = false
                        switch outcome {
                        case .restored:
                            showRestoreSheet = false
                            licenseKeyInput = ""
                        case .failed(let message, _):
                            restoreError = message
                        }
                    }
                },
                onCancel: {
                    showRestoreSheet = false
                    licenseKeyInput = ""
                    restoreError = nil
                }
            )
        }
    }
}

struct TranscriptionSettingsView: View {
    @EnvironmentObject var appState: AppState
    @State private var fillers: [String] = []
    @State private var newFiller = ""
    @State private var editingIndex: Int?
    @State private var editingText = ""
    @State private var validationMessage: String?
    @State private var dictionaryTerms: [String] = []
    @State private var newDictionaryTerm = ""
    @State private var editingDictionaryIndex: Int?
    @State private var editingDictionaryText = ""
    @State private var dictionaryValidationMessage: String?
    @State private var dictionaryCorrections: [PersonalDictionaryPreferences.CorrectionPair] = []
    @State private var newHeard = ""
    @State private var newCorrect = ""
    @State private var correctionValidationMessage: String?
    
    var body: some View {
        Form {
            TranscriptionModelsSection()

            Section("Default Language") {
                Picker("Language", selection: $appState.defaultLanguage) {
                    ForEach(TranscriptionLanguage.allCases, id: \.self) { lang in
                        Text(lang.displayName).tag(lang.rawValue)
                    }
                }
                .id("transcription.default")
                .onChange(of: appState.defaultLanguage) { _, newLang in
                    fillers = TrainingFillerPreferences.currentFillers(for: newLang)
                    validationMessage = nil
                }
                
                Text("Summaries use this language. Cloud transcription starts in Automatic; this Mac uses the selected language. You can change transcription language during a call. Changing this setting also updates the filler list below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Personal Dictionary") {
                Text("Add product names, customer names, acronyms, or uncommon words that Deepgram should treat as real terms. Used when a new recording connects.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(Array(dictionaryTerms.enumerated()), id: \.offset) { index, term in
                    HStack {
                        Text(term)
                            .textSelection(.enabled)
                        Spacer()

                        Button {
                            editingDictionaryIndex = index
                            editingDictionaryText = term
                            dictionaryValidationMessage = nil
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Edit \(term)")
                        .help("Edit \(term)")

                        Button(role: .destructive) {
                            removeDictionaryTerm(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(term)")
                        .help("Delete \(term)")
                    }
                }

                HStack {
                    TextField("Add word (example: Lightdash)", text: $newDictionaryTerm)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            addDictionaryTerm()
                        }

                    Button("Add") {
                        addDictionaryTerm()
                    }
                    .disabled(newDictionaryTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let dictionaryValidationMessage {
                    Text(dictionaryValidationMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("Personal terms")
                    Spacer()
                    Text("\(dictionaryTerms.count)")
                        .foregroundStyle(.secondary)
                }
            }
            .id("transcription.dictionary")

            Section("Corrections") {
                Text("Heard → corrected. Applied live for the rest of the meeting, and on the next Deepgram connect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(Array(dictionaryCorrections.enumerated()), id: \.element.id) { index, pair in
                    HStack {
                        Text("\(pair.heard) → \(pair.correct)")
                            .textSelection(.enabled)
                        Spacer()
                        Button(role: .destructive) {
                            removeCorrection(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete correction \(pair.heard)")
                    }
                }

                HStack {
                    TextField("heard", text: $newHeard)
                        .textFieldStyle(.roundedBorder)
                    TextField("correct to", text: $newCorrect)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addCorrection() }
                    Button("Add") { addCorrection() }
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
            .id("transcription.corrections")
            
            Section("Filler Detection") {
                Text("These words and phrases are tracked in Coaching across live and saved meetings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                
                ForEach(Array(fillers.enumerated()), id: \.offset) { index, filler in
                    HStack {
                        Text(filler)
                            .textSelection(.enabled)
                        Spacer()
                        
                        Button {
                            editingIndex = index
                            editingText = filler
                            validationMessage = nil
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Edit \(filler)")
                        .help("Edit \(filler)")
                        
                        Button(role: .destructive) {
                            removeFiller(at: index)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Delete \(filler)")
                        .help("Delete \(filler)")
                    }
                }
                
                HStack {
                    TextField("Add phrase (example: i think)", text: $newFiller)
                        .textFieldStyle(.roundedBorder)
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
            .id("transcription.fillers")
            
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
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .transcription)
        .onAppear {
            fillers = TrainingFillerPreferences.currentFillers(for: appState.defaultLanguage)
            dictionaryTerms = PersonalDictionaryPreferences.currentTerms()
            dictionaryCorrections = PersonalDictionaryPreferences.currentCorrections()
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
        .alert("Edit dictionary term", isPresented: Binding(
            get: { editingDictionaryIndex != nil },
            set: { showing in
                if !showing {
                    editingDictionaryIndex = nil
                    editingDictionaryText = ""
                }
            }
        )) {
            TextField("Term", text: $editingDictionaryText)
            Button("Cancel", role: .cancel) {
                editingDictionaryIndex = nil
                editingDictionaryText = ""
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
        dictionaryValidationMessage = nil
    }

    private func removeDictionaryTerm(at index: Int) {
        guard dictionaryTerms.indices.contains(index) else { return }
        dictionaryTerms.remove(at: index)
        persistDictionaryTerms()
        dictionaryValidationMessage = nil
    }

    private func saveEditedDictionaryTerm() {
        guard let editingDictionaryIndex, dictionaryTerms.indices.contains(editingDictionaryIndex) else { return }
        let trimmed = editingDictionaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dictionaryValidationMessage = "Dictionary term cannot be empty."
            return
        }
        dictionaryTerms[editingDictionaryIndex] = trimmed
        self.editingDictionaryIndex = nil
        editingDictionaryText = ""
        persistDictionaryTerms()
        dictionaryValidationMessage = nil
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
        guard dictionaryCorrections.indices.contains(index) else { return }
        dictionaryCorrections.remove(at: index)
        persistCorrections()
        correctionValidationMessage = nil
    }

    private func persistCorrections() {
        PersonalDictionaryPreferences.saveCorrections(dictionaryCorrections)
        dictionaryCorrections = PersonalDictionaryPreferences.currentCorrections()
        dictionaryTerms = PersonalDictionaryPreferences.currentTerms()
        appState.reloadTranscriptCorrector()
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

struct AISettingsView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        Form {
            Section("Speaker names") {
                SpeakerNamesPicker()
            }
            .id("ai.speakerNames")

            Section("Models") {
                HStack {
                    Text("Transcription")
                    Spacer()
                    Text(appState.onDeviceTranscriptionEnabled ? "This Mac (Nemotron 3.5)" : "Deepgram Nova-3")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Speakers")
                    Spacer()
                    Text(appState.onDeviceSpeakerSeparationEnabled ? "This Mac (Nemotron 3)" : "Deepgram")
                        .foregroundStyle(.secondary)
                }

                HStack(alignment: .top) {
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

                Text("Change the transcription and speaker models under Transcription. Summaries use the provider chosen under Account.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id("ai.models")

            Section("Provider Mode") {
                LabeledContent("Current mode", value: appState.appMode == .byok ? "My own accounts" : "Managed by Miniti")
                Text(appState.appMode == .byok
                     ? "Transcription and insights use the Deepgram and OpenAI keys saved under Account. Calendar, CRM, webhooks, Playbook, and Smart meetings remain available in BYOK mode."
                     : "miniti supplies the transcription and insight providers for your plan. Integration and meeting-automation settings work the same way as in BYOK mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Meeting Investigations") {
                LabeledContent("Codebase folder") {
                    HStack(spacing: 8) {
                        Text(appState.investigationCodebaseFolderName ?? "Not configured")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 300, alignment: .trailing)

                        Button("Choose…") {
                            chooseInvestigationCodebaseFolder()
                        }

                        if appState.investigationCodebaseFolderName != nil {
                            Button {
                                appState.clearInvestigationCodebaseFolder()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Clear investigation codebase folder")
                        }
                    }
                }

                Text("Investigations run inside miniti with OpenAI only when you click. Web research includes clickable citations. Codebase investigation reads a bounded set of relevant excerpts from the folder you choose; OpenAI never receives unrestricted filesystem access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id("ai.investigations")
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .ai)
    }

    private func chooseInvestigationCodebaseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the codebase Miniti may search for explicitly requested OpenAI investigations."
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try appState.setInvestigationCodebaseFolder(url)
            } catch {
                DebugLogger.shared.log(.app, "Could not save investigation codebase permission: \(error.localizedDescription)")
            }
        }
    }
}

struct APISettingsView: View {
    @EnvironmentObject private var appState: AppState
    @AppStorage("deepgramApiKey") private var deepgramApiKey: String = ""
    @AppStorage("openaiApiKey") private var openaiApiKey: String = ""
    
    @State private var showDeepgramKey = false
    @State private var showOpenAIKey = false
    @State private var isTestingDeepgram = false
    @State private var isTestingOpenAI = false
    @State private var deepgramStatus: TestStatus = .none
    @State private var openaiStatus: TestStatus = .none
    @State private var showDeepgramInfo = false
    @State private var showOpenAIInfo = false
    
    enum TestStatus {
        case none, success, failure
    }
    
    var body: some View {
        Group {
            Section("API Keys") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 6) {
                        Text("Deepgram API Key")
                            .font(.headline)
                        
                        Button {
                            showDeepgramInfo.toggle()
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("About Deepgram API keys")
                        .help("About Deepgram API keys")
                        .popover(isPresented: $showDeepgramInfo, arrowEdge: .trailing) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Deepgram")
                                    .font(.headline)
                                Text("Powers real-time speech-to-text transcription with speaker diarization (who said what).")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                
                                Divider()
                                
                                Text("How to get your key:")
                                    .font(.caption.bold())
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("1. Create a free account at deepgram.com")
                                    Text("2. Go to Settings → Account")
                                    Text("3. Click \"Create a New API Key\"")
                                    Text("4. Copy and paste it here")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                
                                HStack(spacing: 12) {
                                    Link(destination: URL(string: "https://console.deepgram.com/signup")!) {
                                        Label("Sign Up", systemImage: "person.badge.plus")
                                            .font(.caption.bold())
                                    }
                                    Link(destination: URL(string: "https://console.deepgram.com/project/keys")!) {
                                        Label("API Keys", systemImage: "key")
                                            .font(.caption.bold())
                                    }
                                }
                                .padding(.top, 2)
                                
                                Text("Free tier includes $200 in credit.")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .frame(width: 260)
                        }
                    }
                    Text("Used for real-time speech-to-text transcription")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    HStack {
                        if showDeepgramKey {
                            TextField("Enter your Deepgram API key", text: $deepgramApiKey)
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("Enter your Deepgram API key", text: $deepgramApiKey)
                                .textFieldStyle(.roundedBorder)
                        }
                        
                        Button {
                            showDeepgramKey.toggle()
                        } label: {
                            Image(systemName: showDeepgramKey ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(showDeepgramKey ? "Hide Deepgram API key" : "Show Deepgram API key")
                        .help(showDeepgramKey ? "Hide API key" : "Show API key")
                        
                        Button {
                            testDeepgramKey()
                        } label: {
                            if isTestingDeepgram {
                                ProgressView()
                                    .scaleEffect(0.5)
                            } else {
                                Text("Test")
                            }
                        }
                        .disabled(deepgramApiKey.isEmpty || isTestingDeepgram)
                    }
                    
                    if deepgramStatus == .success {
                        Label("API key is valid", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    } else if deepgramStatus == .failure {
                        Label("API key is invalid. Check the key and try again.", systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
                .padding(.bottom, 8)
                .id("account.deepgramKey")
                
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 6) {
                        Text("OpenAI API Key")
                            .font(.headline)
                        
                        Button {
                            showOpenAIInfo.toggle()
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("About OpenAI API keys")
                        .help("About OpenAI API keys")
                        .popover(isPresented: $showOpenAIInfo, arrowEdge: .trailing) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("OpenAI")
                                    .font(.headline)
                                Text("Powers summaries, action items, questions, and any specialist insights you enable.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                
                                Divider()
                                
                                Text("How to get your key:")
                                    .font(.caption.bold())
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("1. Sign in at platform.openai.com")
                                    Text("2. Go to API Keys in the sidebar")
                                    Text("3. Click \"Create new secret key\"")
                                    Text("4. Copy and paste it here")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                
                                HStack(spacing: 12) {
                                    Link(destination: URL(string: "https://platform.openai.com/signup")!) {
                                        Label("Sign Up", systemImage: "person.badge.plus")
                                            .font(.caption.bold())
                                    }
                                    Link(destination: URL(string: "https://platform.openai.com/api-keys")!) {
                                        Label("API Keys", systemImage: "key")
                                            .font(.caption.bold())
                                    }
                                }
                                .padding(.top, 2)
                                
                                Text("Optional. Only needed for AI insights.")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(14)
                            .frame(width: 260)
                        }
                    }
                    Text("Used for generating meeting insights")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    HStack {
                        if showOpenAIKey {
                            TextField("Enter your OpenAI API key", text: $openaiApiKey)
                                .textFieldStyle(.roundedBorder)
                        } else {
                            SecureField("Enter your OpenAI API key", text: $openaiApiKey)
                                .textFieldStyle(.roundedBorder)
                        }
                        
                        Button {
                            showOpenAIKey.toggle()
                        } label: {
                            Image(systemName: showOpenAIKey ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(showOpenAIKey ? "Hide OpenAI API key" : "Show OpenAI API key")
                        .help(showOpenAIKey ? "Hide API key" : "Show API key")
                        
                        Button {
                            testOpenAIKey()
                        } label: {
                            if isTestingOpenAI {
                                ProgressView()
                                    .scaleEffect(0.5)
                            } else {
                                Text("Test")
                            }
                        }
                        .disabled(openaiApiKey.isEmpty || isTestingOpenAI)
                    }
                    // This field has its own stored binding. `AppState` holds the key it
                    // last wrote and would not see a change made past it, so a key removed
                    // here could still be used. Hand every edit to `AppState` as well.
                    .onChange(of: openaiApiKey) { _, key in
                        if appState.openaiApiKey != key { appState.openaiApiKey = key }
                    }
                    
                    if openaiStatus == .success {
                        Label("API key is valid", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    } else if openaiStatus == .failure {
                        Label("API key is invalid. Check the key and try again.", systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
                .id("account.openAIKey")
            }
        }
    }
    
    private func testDeepgramKey() {
        isTestingDeepgram = true
        deepgramStatus = .none
        
        Task {
            do {
                var request = URLRequest(url: URL(string: "https://api.deepgram.com/v1/projects")!)
                request.setValue("Token \(deepgramApiKey)", forHTTPHeaderField: "Authorization")
                
                let (_, response) = try await URLSession.shared.data(for: request)
                
                if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                    deepgramStatus = .success
                } else {
                    deepgramStatus = .failure
                }
            } catch {
                deepgramStatus = .failure
            }
            isTestingDeepgram = false
        }
    }
    
    private func testOpenAIKey() {
        isTestingOpenAI = true
        openaiStatus = .none
        
        Task {
            do {
                var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
                request.setValue("Bearer \(openaiApiKey)", forHTTPHeaderField: "Authorization")
                
                let (_, response) = try await URLSession.shared.data(for: request)
                
                if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                    openaiStatus = .success
                } else {
                    openaiStatus = .failure
                }
            } catch {
                openaiStatus = .failure
            }
            isTestingOpenAI = false
        }
    }
}

struct AudioSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("captureSystemAudio") private var captureSystemAudio: Bool = true
    @AppStorage("captureMicrophone") private var captureMicrophone: Bool = true
    
    var body: some View {
        Form {
            Section("Audio Sources") {
                Toggle("Capture Microphone", isOn: $captureMicrophone)
                    .id("recording.microphone")
                Text("Record audio from your microphone")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                MicrophoneDevicePicker()
                    .id("recording.microphoneDevice")
                
                Toggle("Capture System Audio", isOn: $captureSystemAudio)
                    .id("recording.systemAudio")
                Text("Record audio from other applications (e.g., video calls)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            Section("Permissions") {
                HStack {
                    Text("Microphone Access")
                    Spacer()
                    HomeSetupStateObserver(state: appState.homeSetupState) {
                        if let permission = appState.homeSetupMicrophonePermission {
                            PermissionStatusBadge(granted: permission == .authorized)
                        } else {
                            Text(appState.homeSetupState.permissionCheckUnavailable ? "Access check unavailable" : "Checking access")
                                .font(.caption).foregroundStyle(ColorPalette.Text.secondary)
                        }
                    }
                }
                
                HStack {
                    Text("System Audio")
                    Spacer()
                    Text("Check in System Settings")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                }
            }
            .id("recording.permissions")

            Section("Recording") {
                Picker("Auto-stop after silence", selection: $appState.autoStopMinutes) {
                    Text("Off").tag(0)
                    Text("3 minutes").tag(3)
                    Text("5 minutes").tag(5)
                    Text("10 minutes").tag(10)
                    Text("15 minutes").tag(15)
                }
                .id("recording.autoStop")
                Text("Advanced fallback: stops recording after prolonged silence. Intended for in-person meetings and unsupported call apps. Supported calls end automatically when the call ends.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

            }
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .recording)
        .task { appState.refreshHomeSetupMicrophonePermission() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { appState.refreshHomeSetupMicrophonePermission() }
        }
    }
    
}

struct PermissionStatusBadge: View {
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

struct GeneralSettingsView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("launchAtLogin") private var launchAtLogin: Bool = false
    @AppStorage("showInMenuBar") private var showInMenuBar: Bool = true

    var body: some View {
        Form {
            HomeSetupSettingsSection()

            Section("Startup") {
                Toggle("Launch at Login", isOn: $launchAtLogin)
                    .id("general.launchAtLogin")
                    .onChange(of: launchAtLogin) { _, newValue in
                        setLaunchAtLogin(newValue)
                    }
            }

            Section("Appearance") {
                Toggle("Show in Menu Bar", isOn: $showInMenuBar)
                    .id("general.showInMenuBar")
                Text(showInMenuBar
                     ? "Miniti icon is shown in the menu bar."
                     : "Turn this back on to restore the Miniti menu bar icon.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Show recording indicator", isOn: $appState.showRecordingIndicator)
                    .id("general.recordingIndicator")
                Text("Floating strip with the recording timer and controls, visible even when the main window is closed. Independent of Smart meetings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                InterfaceScaleSlider()
                    .id("general.interfaceScale")
            }
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .general)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            DebugLogger.shared.log(.app, "Launch at login update FAILED: \(error.localizedDescription)")
        }
    }
}

struct NotificationsSettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Form {
            Section("Meeting Nudges") {
                Toggle("Notify me about incisive questions", isOn: $appState.notifyOnIncisiveQuestions)
                    .id("notifications.questions")
                    .onChange(of: appState.notifyOnIncisiveQuestions) { _, newValue in
                        if newValue {
                            appState.requestQuestionNotificationPermission()
                        }
                    }
                Text("Shows a floating prompt while you're using miniti, or a system notification when your attention is elsewhere or the recording indicator is off. Limited to one every 2 minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Nudge me when I'm monologuing", isOn: $appState.notifyOnMonologue)
                    .id("notifications.monologue")
                    .onChange(of: appState.notifyOnMonologue) { _, newValue in
                        if newValue {
                            appState.requestNudgeNotificationPermission()
                        }
                    }
                Text("Gently alerts you if you've been talking for roughly a minute or more without interruption. Uses the floating recording surface in miniti and a system notification elsewhere, limited to one every 3 minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Nudge me when I'm using too many fillers", isOn: $appState.notifyOnHighFillerRate)
                    .id("notifications.fillers")
                    .onChange(of: appState.notifyOnHighFillerRate) { _, newValue in
                        if newValue {
                            appState.requestNudgeNotificationPermission()
                        }
                    }
                Text("Alerts you when filler words like \"um\" and \"uh\" spike in your last minute of speaking. Uses your configured filler list per language, the floating recording surface in Miniti, and a system notification elsewhere. Limited to one every 3 minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Suggest Sales analysis when a meeting sounds like a sales call", isOn: $appState.notifyOnSalesDetection)
                    .id("notifications.salesDetection")
                Text("When Sales analysis is off and the conversation mentions several commercial terms (pricing, contract, procurement, …), offers to enable live MEDDPICC analysis. At most once per meeting; detection runs locally on your transcript.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Calendar Reminders") {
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
                Text("Fires a system notification about 60 seconds before each upcoming Google Calendar event starts. Requires Google Calendar to be connected. In addition to Calendar's own alerts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Meeting Decisions") {
                Text("Smart meeting start, ending, and handoff decisions raise the floating recording surface. When miniti is behind another app or the surface is turned off, an actionable system notification is used when notification permission is available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .notifications)
    }
}

enum IntegrationsSettingsContent: Equatable {
    case calendar
    case crm
    case webhooks
    case docsMCP
    case dataExport

    var destination: SettingsDestination {
        switch self {
        case .calendar: return .calendar
        case .crm: return .crm
        case .webhooks: return .webhooks
        case .docsMCP: return .playbook
        case .dataExport: return .data
        }
    }
}

struct IntegrationsSettingsView: View {
    let content: IntegrationsSettingsContent
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @AppStorage("attioExportEnabled") private var attioExportEnabled: Bool = false
    @AppStorage("twentyExportEnabled") private var twentyExportEnabled: Bool = false
    @AppStorage("autoExportMarkdown") private var autoExportMarkdown: Bool = false
    @AppStorage("markdownExportFolderPath") private var markdownExportFolderPath: String = ""
    @AppStorage("generateAgentsMd") private var generateAgentsMd: Bool = false
    @State private var isExportingAll = false
    @State private var exportAllCount: Int?
    @State private var exportAllFailed = 0
    @State private var isGranolaImporterPresented = false
    @State private var isImportingGranola = false
    @State private var granolaImportMessage: String?
    @State private var granolaImportFailed = false

    var body: some View {
        Form {
            if content == .dataExport {
            Section("Import from Granola") {
                Text("Generate an export in Granola, then import it here. Imported meetings keep their Granola provenance, and importing the same export again skips duplicates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Link(destination: GranolaCSVImporter.exportURL) {
                        Label("Export meetings in Granola", systemImage: "arrow.up.right.square")
                    }

                    Spacer()

                    Button {
                        isGranolaImporterPresented = true
                    } label: {
                        if isImportingGranola {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("importing…")
                            }
                        } else {
                            Label("Import…", systemImage: "tray.and.arrow.down")
                        }
                    }
                    .disabled(isImportingGranola || appState.persistentStoreFailure != nil)
                }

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

                Text("Granola opens Profile → Account management. Choose Generate CSV; Granola emails a zip when it is ready. Import the zip, or the CSV files inside it. Granola's transcripts carry no speakers or timings, so an imported meeting shows one speaker and an estimated length.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id("data.granola")

            Section("Markdown Export") {
                HStack {
                    Text(appState.displayedExportFolderPath)
                        .font(.system(size: 11, design: .default))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose Folder") {
                        chooseExportFolder()
                    }
                }
                .id("data.markdownFolder")

                if let issue = appState.markdownExportIssue {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(ColorPalette.Status.error)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let last = appState.lastMarkdownExport {
                    Text("Last export: \(last.filename), \(last.at.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if appState.markdownExportFolderPath.isEmpty {
                    Text("No folder chosen yet. Exports go to miniti's own Documents folder inside its container until you choose one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle("Auto-export meetings as markdown", isOn: $autoExportMarkdown)
                    .id("data.autoExport")
                Text("Automatically saves each meeting as a markdown file. Works with Obsidian, Cursor, and other tools.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if autoExportMarkdown {
                    HStack {
                        Toggle("Help AI assistants find your meetings", isOn: $generateAgentsMd)
                        MinitiDocumentationLink(topic: .exports)
                    }
                    Text("Keeps a list of saved notes for AI tools that can read this folder. Skip this if you don’t use one.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button {
                        exportAllMeetings()
                    } label: {
                        if isExportingAll {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("exporting…")
                            }
                        } else if let count = exportAllCount {
                            Text(exportAllFailed > 0
                                 ? "exported \(count) of \(count + exportAllFailed), \(exportAllFailed) failed"
                                 : "exported \(count) meeting\(count == 1 ? "" : "s")")
                                .foregroundStyle(exportAllFailed > 0 ? ColorPalette.Status.error : ColorPalette.Accent.green)
                        } else {
                            Text("Export All Meetings")
                        }
                    }
                    .disabled(isExportingAll || appState.persistentStoreFailure != nil)
                    .id("data.exportAll")
                }

                if appState.persistentStoreFailure != nil {
                    Text("export is unavailable until the meeting database opens. use export meetings on the recovery screen instead")
                        .font(.caption)
                        .foregroundStyle(ColorPalette.Status.error)
                }
            }
            }

            if content == .calendar {
            Section("Calendar and automation") {
                HStack {
                    Toggle("Smart meetings", isOn: $appState.smartMeetingsEnabled)
                    MinitiDocumentationLink(topic: .smartMeetings)
                }
                    .id("integrations.smartMeetings")
                Text("Detects calls from apps like Zoom, Teams, Meet and Slack, keeps recordings separated, and finishes when a call ends, after a visible, cancellable countdown. Works with or without Google Calendar.")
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
                                    .foregroundStyle(.primary)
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
                        Text("A meeting with a Zoom, Meet, Teams or Slack link starts recording when the call connects, up to 5 minutes early or 10 minutes late, and asks once if nobody joins. Meetings without a link show a 15-second countdown at their start time. Needs Smart meetings on for call detection.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        
                        Toggle("Auto-stop after meeting ends", isOn: $appState.autoStopFromCalendar)
                            .id("integrations.calendarAutoStop")
                        Text("Advanced fallback: stop when the calendar event ends and no one is speaking. Supported calls already end automatically when the call ends.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    
                }
            }

            }

            if content == .calendar, appState.googleCalendarEnabled {
                CalendarMeetingFiltersSection()
            }

            if content == .crm {
            Section("Attio CRM") {
                if appState.accountConnectionsEnabled { AccountConnectionPicker(provider: .attio) }
                Toggle("Enable \"Send to Attio\"", isOn: $attioExportEnabled)
                Text(attioExportEnabled
                     ? "\"Send to Attio\" is available in saved meeting history."
                     : "\"Send to Attio\" is hidden until you enable it here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if attioExportEnabled {
                    Toggle("Auto-sync calendar meetings to Attio", isOn: $appState.autoAttioSync)
                    DeliveryStatusRow(kind: .attio, outbox: appState.deliveryOutbox)
                    Text("Match saved attendees to Attio and send once after the first completed recording. Send later changes manually.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .id("integrations.attio")

            Section("Twenty CRM") {
                if appState.accountConnectionsEnabled { AccountConnectionPicker(provider: .twenty) }
                Toggle("Enable \"Send to Twenty\"", isOn: $twentyExportEnabled)
                Text(twentyExportEnabled
                     ? "\"Send to Twenty\" is available in saved meeting history."
                     : "\"Send to Twenty\" is hidden until you enable it here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if twentyExportEnabled {
                    Toggle("Auto-sync calendar meetings to Twenty", isOn: $appState.autoTwentySync)
                    DeliveryStatusRow(kind: .twenty, outbox: appState.deliveryOutbox)
                    Text("Match saved attendees to Twenty and send once after the first completed recording. Send later changes manually.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .id("integrations.twenty")
            }

            if content == .webhooks {
            Section("Webhooks") {
                TextField("Webhook URL", text: $appState.webhookURL)
                    .textFieldStyle(.roundedBorder)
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
                DeliveryStatusRow(kind: .webhook, outbox: appState.deliveryOutbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            }

            if content == .docsMCP {
            DocsMCPSettingsSection()
                .id("playbook.server")
            }
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: content.destination)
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
                if result.imported > 0 {
                    NotificationCenter.default.post(name: .minitiMeetingsImported, object: nil)
                }
            } catch {
                granolaImportFailed = true
                granolaImportMessage = error.localizedDescription
                DebugLogger.shared.log(.app, "Granola CSV import FAILED: \(error.localizedDescription)")
            }
            isImportingGranola = false
        }
    }

    private func chooseExportFolder() {
        appState.presentExportFolderChooser()
    }

    private func exportAllMeetings() {
        guard appState.persistentStoreFailure == nil else { return }
        isExportingAll = true
        exportAllCount = nil
        guard let meetings = appState.fetchMeetings(.exportAll, in: modelContext) else {
            isExportingAll = false
            return
        }
        let finalized = meetings.filter { $0.endTime != nil && !$0.segments.isEmpty }
        DebugLogger.shared.log(.app, "Export all: \(meetings.count) total, \(finalized.count) finalized")
        var exported = 0
        var failed = 0
        for meeting in finalized {
            let markdown = meeting.fullMeetingAsMarkdown()
            // One index rebuild at the end rather than one per file; a missing folder
            // fails on the first meeting and is reported once rather than per meeting.
            if appState.exportMeetingAsMarkdownFile(markdown: markdown, meeting: meeting, updateIndex: false) {
                exported += 1
            } else {
                failed += 1
                if appState.markdownExportIssue != nil, exported == 0 { break }
            }
        }
        if exported > 0, appState.generateAgentsMd {
            appState.updateAgentsMdIndex()
        }
        isExportingAll = false
        exportAllFailed = failed
        exportAllCount = exported
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            exportAllCount = nil
        }
    }
}

private struct DocsMCPSettingsSection: View {
    @EnvironmentObject var appState: AppState
    @State private var isTesting = false
    @State private var testMessage: String?
    @State private var testSucceeded = false

    var body: some View {
        Section("Playbook") {
            TextField("Docs MCP URL", text: $appState.docsMCPURL)
                .textFieldStyle(.roundedBorder)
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
            HStack {
                Button(isTesting ? "testing…" : "Test Connection") {
                    Task { await testConnection() }
                }
                .disabled(isTesting || appState.validatedDocsMCPURL == nil)
                if let testMessage {
                    Text(testMessage)
                        .font(.caption)
                        .foregroundStyle(testSucceeded ? ColorPalette.Accent.green : ColorPalette.Status.error)
                        .lineLimit(2)
                }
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

struct PrivacySettingsView: View {
    @EnvironmentObject private var appState: AppState
    @AppStorage("shareDiagnostics") private var shareDiagnostics: Bool = true

    var body: some View {
        Form {
            Section("Deepgram and OpenAI") {
                ThirdPartyAIConsentRow()
            }
            .id("privacy.thirdPartyAI")

            Section("Folders") {
                FolderSuggestionToggle()
            }
            .id("privacy.folderSuggestions")

            Section("Privacy") {
                PrivateModeToggle()
            }
            .id("privacy.privateMode")

            Section("Diagnostics") {
                Toggle("Share Diagnostics", isOn: $shareDiagnostics)
                    .id("privacy.diagnostics")
                Text("On by default in managed mode. Sends structured reliability events (errors, reconnects, health states) so problems can be fixed. Never includes transcript or audio content. Nothing is sent in bring-your-own-keys mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            DataFlowRowsView { jump in
                Button("Configure") { appState.jumpToSetting(jump.target) }
                    .settingsJumpStyle()
                    .accessibilityLabel("Configure: \(jump.label)")
            }
            .id("sending.overview")
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .privacy)
    }
}

/// Local model inventory and links to the settings that use each model.
struct ModelsSettingsView: View {
    @EnvironmentObject private var appState: AppState
    var body: some View {
        Form {
            LocalModelsSettingsSections(embedder: appState.voicePrintEmbedder) { target in
                Button("Configure") { appState.jumpToSetting(target) }
                    .settingsJumpStyle()
            }
        }
        .id("privacy.models")
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .models)
    }
}

struct AboutSettingsView: View {
    @State private var versionTapCount = 0
    @State private var lastVersionTap: Date?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("About") {
                HStack {
                    Text("Version")
                    Spacer()
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
                        .foregroundStyle(.secondary)
                        .onTapGesture {
                            handleVersionTap()
                        }
                }
                .id("about.version")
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
                AcknowledgementsSection()
                    .id("about.acknowledgements")
            }
        }
        .formStyle(.grouped)
        .padding()
        .settingsSearchScrolling(for: .about)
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
            openWindow(id: "debug-log")
            versionTapCount = 0
        }
    }
}

#Preview {
    SettingsView()
}


/// Live status line for the on-device speaker separation toggle.
private struct OnDeviceSpeakerSeparationStatusText: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var service: OnDeviceDiarizationService

    var body: some View {
        LocalModelProgress(status: service.status)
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

private struct PrivateModeToggle: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Toggle(PrivateModeCopy.title, isOn: Binding(
            get: { appState.privateModeEnabled },
            set: { appState.setPrivateMode($0) }
        ))
        .id("privacy.privateMode")
        .disabled(!appState.privateModeAvailable || appState.privateModeLocked)
        if appState.privateModeAvailable {
            if appState.privateModeLocked {
                Text(PrivateModeCopy.lockedWhileRecording)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(PrivateModeCopy.description)
                .font(.caption)
                .foregroundStyle(.secondary)
            if appState.privateModeEnabled {
                OnDeviceTranscriptionStatusText(service: appState.onDeviceTranscription)
                Text(PrivateModeCopy.languagesNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(PrivateModeCopy.unavailable)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct OnDeviceTranscriptionStatusText: View {
    @ObservedObject var service: OnDeviceTranscriptionService

    var body: some View {
        LocalModelProgress(status: service.status)
    }
}

/// The two model pickers at the top of Transcription: the same two words everywhere, with the
/// model name in the caption. Greyed out while private mode forces them.
private struct TranscriptionModelsSection: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Section {
            choice("Transcription", identifier: "transcription.model",
                   options: AudioProcessingChoiceCopy.transcription,
                   selection: Binding(
                    get: { appState.onDeviceTranscriptionEnabled },
                    set: { appState.onDeviceTranscriptionEnabled = $0; appState.refreshOnDeviceTranscriptionAvailability() }),
                   disabled: appState.privateModeEnabled || !OnDeviceTranscriptionService.isHardwareSupported)
            if appState.onDeviceTranscriptionEnabled {
                OnDeviceTranscriptionStatusText(service: appState.onDeviceTranscription)
            }
            if appState.onDeviceTranscriptionEnabled, !appState.privateModeEnabled {
                Toggle("Use Deepgram for a meeting if the model is not ready", isOn: $appState.onDeviceTranscriptionCloudFallback)
                    .id("transcription.fallback")
                Text("Off: a recording started while the model is missing or still downloading is refused with a message instead of sending audio to Deepgram. A meeting that started on this Mac never switches to Deepgram.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            choice("Speaker separation", identifier: "transcription.speakers",
                   options: AudioProcessingChoiceCopy.speakers,
                   selection: Binding(
                    get: { appState.onDeviceSpeakerSeparationEnabled },
                    set: { appState.onDeviceSpeakerSeparationEnabled = $0; appState.refreshOnDeviceDiarizationAvailability() }),
                   disabled: appState.privateModeEnabled || !OnDeviceDiarizationService.isHardwareSupported)
            if appState.onDeviceSpeakerSeparationEnabled {
                OnDeviceSpeakerSeparationStatusText(service: appState.onDeviceDiarization)
            }

            if appState.privateModeEnabled {
                Label("Set by private mode. Change it under Privacy.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack { Text("Models"); MinitiDocumentationLink(topic: .transcription) }
        }

        VoicePrintSettingsSection(store: appState.voicePrints, embedder: appState.voicePrintEmbedder)
    }

    /// One Form row per choice: the title and picker first, what each option means beneath.
    /// As separate rows the comparison did not get the height its wrapped text needed and
    /// ran into the picker below it (3.10.0 ST1).
    private func choice(_ title: String, identifier: String, options: [(provider: String, benefit: String)],
                        selection: Binding<Bool>, disabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard) {
            HStack {
                Text(title).accessibilityIdentifier("\(identifier).title")
                Spacer(minLength: MinitiDesignSystem.Spacing.section)
                Picker(title, selection: selection) {
                    Text("Deepgram").tag(false)
                    Text("This Mac").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("\(identifier).picker")
                .disabled(disabled)
            }
            AudioProcessingComparison(options: options, identifier: identifier)
        }
        .id(identifier)
    }
}

/// Off, GPT, or Jev (managed only, beta). One control for what used to be two toggles in two tabs.
private struct SpeakerNamesPicker: View {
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
        .disabled(appState.privateModeEnabled)
        Text(appState.privateModeEnabled
             ? "Off while private mode is on."
             : "Names speakers from the conversation, using calendar attendees as hints when connected. GPT reads the transcript. Jev, TypeSafe's classifier, matches attendees in under a second and also spots sales conversations; it sends short recent windows to TypeSafe through miniti's servers. Managed accounts only. Speakers stay \"You\" and \"Speaker N\" until a name is confident.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}


/// Which microphone miniti records from. macOS moves the system default to earphones when
/// they connect, so a chosen device keeps a desk mic in use with the earphones as output only.
struct MicrophoneDevicePicker: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        Picker("Microphone", selection: $appState.preferredInputDeviceUID) {
            Text("System default").tag("")
            ForEach(appState.availableInputDevices) { device in
                Text(device.name).tag(device.uid)
            }
            if !appState.preferredInputDeviceUID.isEmpty,
               !appState.availableInputDevices.contains(where: { $0.uid == appState.preferredInputDeviceUID }) {
                Text("Chosen microphone (not connected)").tag(appState.preferredInputDeviceUID)
            }
        }
        .onAppear { appState.audioCaptureService?.refreshInputDevices() }
        Text(caption)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var caption: String {
        var lines = ["macOS switches the default input to earphones when they connect. Pick your mic here to keep miniti on it, with the earphones as output only."]
        if appState.isUsingFallbackInputDevice {
            lines.append("The chosen microphone is not connected, so miniti is using the system default.")
        } else if let name = appState.activeInputDeviceName {
            lines.append("Recording from \(name).")
        }
        return lines.joined(separator: " ")
    }
}

/// Delivery health for one outbox kind: what is waiting, what failed, retry and discard.
struct DeliveryStatusRow: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var outbox: DeliveryOutbox
    let kind: DeliveryOutbox.Kind

    init(kind: DeliveryOutbox.Kind, outbox: DeliveryOutbox) {
        self.kind = kind
        self._outbox = ObservedObject(wrappedValue: outbox)
    }

    var body: some View {
        if kind == .webhook, let error = appState.webhookResendError ?? outbox.persistenceError {
            HStack {
                Text(error).font(.caption).foregroundStyle(ColorPalette.Status.error)
                Button("Try again") { appState.retryWebhookDeliveries() }.controlSize(.small)
            }
        }
        if let line = kind == .webhook ? appState.webhookDeliveryStatusLine : outbox.statusLine(for: kind) {
            HStack(spacing: 10) {
                Label(line, systemImage: outbox.failed(kind).isEmpty ? "clock.arrow.circlepath" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(outbox.failed(kind).isEmpty ? Color.secondary : ColorPalette.Status.error)
                    .lineLimit(2)
                Spacer()
                Button(kind == .webhook && !outbox.failed(kind).isEmpty ? "Resend current meeting" : "Retry now") {
                    if kind == .webhook && !outbox.failed(kind).isEmpty { appState.resendFailedWebhooks() }
                    else if kind == .webhook { appState.retryWebhookDeliveries() }
                    else { outbox.retryNow(kind) }
                }
                    .controlSize(.small)
                if !outbox.failed(kind).isEmpty {
                    Button("Discard failed") { outbox.discardFailed(kind) }
                        .controlSize(.small)
                }
            }
        }
    }
}
