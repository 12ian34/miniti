import SwiftUI
import Charts
import Combine

struct InsightsView: View {
    @EnvironmentObject var appState: AppState
    
    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            // Mode Selector (macOS only — iOS has its own mode picker in MeetingView_iOS)
            InsightsModeSelector()
            
            Divider()
                .background(Color(hex: "1C1C1F"))
            #endif
            
            // Content
            Group {
                if appState.isRecording || !appState.liveSummary.isEmpty {
                    LiveInsightsContent()
                } else if let meeting = appState.currentMeeting, meeting.hasInsights {
                    TerminalInsightsContent(meeting: meeting)
                } else if appState.isGeneratingInsights {
                    TerminalGeneratingView()
                } else {
                    TerminalNoInsightsView()
                }
            }
        }
        .background(Color(hex: "09090B"))
    }
}

// MARK: - Mode Selector

#if os(macOS)
struct InsightsModeSelector: View {
    var body: some View {
        InsightsModeTabs()
    }
}

struct InsightsModeTabs: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openSettings) private var openSettings
    /// The template this surface shows: the saved meeting's own, or the live one. Nil falls
    /// back to the live/default template.
    var template: InsightTemplate? = nil
    /// Where a template pick goes. Nil selects for the live meeting and the default.
    var onSelectTemplate: ((String) -> Void)? = nil

    private var selectedSpecialist: InsightsMode? {
        appState.insightsMode.isSpecialist ? appState.insightsMode : nil
    }

    private var activeTemplate: InsightTemplate {
        template ?? appState.liveTemplate
    }

    /// The specialist to show on the tab: the selected one, else the one chosen earlier in
    /// this meeting (one click brings it back), else "More".
    private var shownSpecialist: InsightsMode? {
        selectedSpecialist ?? appState.rememberedSpecialistMode
    }

    private var specialistLabel: String {
        guard let shownSpecialist else { return "More" }
        return shownSpecialist == .template ? activeTemplate.shortName : shownSpecialist.displayName
    }

    private func selectTemplate(_ id: String) {
        if let onSelectTemplate {
            onSelectTemplate(id)
        } else {
            appState.selectInsightTemplate(id)
        }
    }

    var body: some View {
        HStack {
            MinitiTabStripSurface {
                HStack(spacing: 0) {
                    ForEach(InsightsMode.coreModes, id: \.self) { mode in
                        modeButton(mode)
                    }

                    if !appState.privateModeEnabled {
                        Rectangle()
                            .fill(ColorPalette.Border.primary)
                            .frame(width: 1, height: 18)
                            .padding(.horizontal, MinitiDesignSystem.Spacing.compact)

                        specialistMenu
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, MinitiDesignSystem.Spacing.standard)
        .padding(.vertical, MinitiDesignSystem.Spacing.standard)
    }

    private func modeButton(_ mode: InsightsMode) -> some View {
        let isSelected = appState.insightsMode == mode
        return Button {
            appState.switchInsightsMode(to: mode)
        } label: {
            MinitiTabLabel(title: mode.displayName, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .help(mode.description)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var specialistMenu: some View {
        Group {
            if selectedSpecialist == nil, let remembered = appState.rememberedSpecialistMode {
                // One click returns to the specialist chosen earlier; the indicator opens the menu.
                Menu {
                    specialistMenuContent
                } label: {
                    specialistTabLabel
                } primaryAction: {
                    appState.switchInsightsMode(to: remembered)
                }
            } else {
                Menu {
                    specialistMenuContent
                } label: {
                    specialistTabLabel
                }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Specialist insight views")
        .accessibilityLabel(selectedSpecialist.map { "Specialist view: \($0 == .template ? activeTemplate.name : $0.displayName), selected" } ?? (appState.rememberedSpecialistMode.map { "Back to \($0 == .template ? activeTemplate.name : $0.displayName)" } ?? "More insight views"))
    }

    private var specialistTabLabel: some View {
        MinitiTabLabel(
            title: specialistLabel,
            isSelected: selectedSpecialist != nil
        )
    }

    @ViewBuilder
    private var specialistMenuContent: some View {
            // Notes views, flat: Sales is a template with its own plumbing, so it heads the list.
            specialistButton(.meddpicc)
            InsightTemplateMenu(
                activeTemplateID: appState.insightsMode == .template ? activeTemplate.id : nil,
                onSelect: selectTemplate
            )

            Divider()
            // Playbook is a different kind of view: answers from connected docs, not notes.
            if appState.validatedDocsMCPURL != nil || appState.playbookInsightsEnabled {
                specialistButton(.docs)
            } else {
                Button {
                    appState.selectedSettingsTab = SettingsDestination.playbook.rawValue
                    openSettings()
                } label: {
                    Label("Set Up Playbook…", systemImage: "gearshape")
                }
            }

            if appState.salesInsightsEnabled || appState.playbookInsightsEnabled || appState.templateInsightsEnabled {
                Divider()
                Section("Enabled specialist views") {
                    if appState.salesInsightsEnabled {
                        Button {
                            appState.setInsightModeEnabled(.meddpicc, enabled: false)
                        } label: {
                            Label("Turn Off Sales Insights", systemImage: "eye.slash")
                        }
                    }

                    if appState.templateInsightsEnabled {
                        Button {
                            appState.setInsightModeEnabled(.template, enabled: false)
                        } label: {
                            Label("Turn Off Template Notes", systemImage: "eye.slash")
                        }
                    }

                    if appState.playbookInsightsEnabled {
                        Button {
                            appState.setInsightModeEnabled(.docs, enabled: false)
                        } label: {
                            Label("Hide Playbook", systemImage: "eye.slash")
                        }
                    }
                }
            }

            Divider()
            InsightTemplateMenu(
                activeTemplateID: nil,
                onSelect: selectTemplate
            ).manageButton
            Button {
                appState.selectedSettingsTab = SettingsDestination.templates.rawValue
                openSettings()
            } label: {
                Label("Insight settings…", systemImage: "gearshape")
            }
    }

    private func specialistButton(_ mode: InsightsMode) -> some View {
        Button {
            appState.switchInsightsMode(to: mode)
        } label: {
            Label {
                Text(mode.displayName)
            } icon: {
                Image(systemName: appState.insightsMode == mode ? "checkmark.circle.fill" : mode.systemImage)
            }
        }
    }
}
#endif

// MARK: - Private mode

/// What the insights pane shows in private mode instead of cloud-generated content.
struct PrivateModeInsightsNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(PrivateModeCopy.title, systemImage: "lock.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ColorPalette.Text.primary)
            Text(PrivateModeCopy.insightsNotice)
                .font(.system(size: 12))
                .foregroundStyle(ColorPalette.Text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(MinitiDesignSystem.Spacing.standard)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Live Insights Content

struct LiveInsightsContent: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.readingMetrics) private var readingMetrics
    
    var body: some View {
        #if os(iOS)
        LiveInsightsContent_iOSPlain()
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if appState.privateModeEnabled, appState.insightsMode != .training {
                    PrivateModeInsightsNotice()
                } else if appState.insightsMode == .training {
                    if let metrics = appState.trainingMetrics {
                        TrainingContent(metrics: metrics)
                    } else {
                        TrainingEmptyState()
                    }
                } else if appState.insightsMode == .questions {
                    if !appState.liveQuestions.isEmpty {
                        QuestionsContent(questions: appState.liveQuestions)
                    } else if appState.isRecording && !appState.hasReceivedQuestionsInsights {
                        QuestionsEmptyState(variant: .waiting)
                    } else {
                        QuestionsEmptyState(variant: appState.isRecording ? .needsMore : .noQuestions)
                    }
                } else if appState.insightsMode == .docs {
                    DocsTabContent(
                        topics: appState.liveDocTopics,
                        isExtracting: appState.isExtractingDocsTopics,
                        hasMCPURL: appState.validatedDocsMCPURL != nil,
                        autoLookup: appState.canAutoLookupDocs,
                        lookupsRemaining: appState.docsLookupsRemaining,
                        canRefresh: appState.canLookupDocs,
                        errorMessage: appState.docsLookupError,
                        onRefresh: {
                            Task { @MainActor in await appState.refreshDocsTopics() }
                        },
                        onLookup: { topicID in
                            Task { @MainActor in await appState.lookupDocTopic(id: topicID) }
                        }
                    )
                } else if appState.insightsMode == .meddpicc {
                    if appState.isRecording, appState.appMode == .managed, !appState.hasReceivedMeddpiccInsights {
                        Text("no sales insights yet…")
                            .font(.system(size: 12, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "8B949E"))
                    }
                    MEDDPICCContent()
                    
                    if appState.isGeneratingInsights {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.6)
                            Text("updating...")
                                .font(.system(size: 11, weight: .medium, design: .default))
                                .foregroundStyle(Color(hex: "8B949E"))
                        }
                        .padding(.top, 8)
                    }
                } else {
                    if appState.isRecording, appState.appMode == .managed, !appState.hasReceivedStandardInsights {
                        Text("no insights yet...")
                            .font(.system(size: 12, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "8B949E"))
                    }
                    StandardInsightSectionList(entries: StandardInsightSection.entries(
                        summary: appState.liveSummary, actions: appState.liveActionItems, topics: appState.liveTopics
                    )) { section in
                        TerminalSection(title: section.title, color: section.color) {
                            switch section {
                            case .summary(let text):
                                SelectableTextView(SelectableAttributed.body(
                                    text, fontSize: readingMetrics.insightBodySize, color: ColorPalette.Text.secondary,
                                    lineSpacing: readingMetrics.insightLineSpacing
                                ))
                            case .discussion(let items):
                                InsightList(items: items, markerColor: ColorPalette.Accent.orange, textColor: ColorPalette.Text.secondary)
                            case .actions(let items):
                                InsightList(items: items, markerColor: ColorPalette.Insights.actions, textColor: ColorPalette.Text.secondary)
                            case .decisions(let items):
                                InsightList(items: items, markerColor: ColorPalette.Insights.decisions, textColor: ColorPalette.Text.secondary)
                            case .topics(let items):
                                FlowLayout(spacing: 8) {
                                    ForEach(items, id: \.self) { topic in TerminalTag(text: topic) }
                                }
                            }
                        }
                    }
                    
                    // Loading indicator
                    if appState.isGeneratingInsights {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.6)
                            Text("updating...")
                                .font(.system(size: 11, weight: .medium, design: .default))
                                .foregroundStyle(Color(hex: "8B949E"))
                        }
                        .padding(.top, 8)
                    }
                }
            }
            .padding(20)
        }
        #endif
    }
}

#if os(iOS)
private struct LiveInsightsContent_iOSPlain: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.readingMetrics) private var readingMetrics

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                if appState.privateModeEnabled, appState.insightsMode != .training {
                    PrivateModeInsightsNotice()
                } else if appState.insightsMode == .training {
                    if let metrics = appState.trainingMetrics {
                        LiveTrainingContent_iOSPlain(metrics: metrics)
                    } else {
                        TrainingEmptyState()
                    }
                } else if appState.insightsMode == .questions {
                    if !appState.liveQuestions.isEmpty {
                        QuestionsContent(questions: appState.liveQuestions)
                    } else if appState.isRecording && !appState.hasReceivedQuestionsInsights {
                        QuestionsEmptyState(variant: .waiting)
                    } else {
                        QuestionsEmptyState(variant: appState.isRecording ? .needsMore : .noQuestions)
                    }
                } else if appState.insightsMode == .docs {
                    DocsTabContent(
                        topics: appState.liveDocTopics,
                        isExtracting: appState.isExtractingDocsTopics,
                        hasMCPURL: appState.validatedDocsMCPURL != nil,
                        autoLookup: appState.canAutoLookupDocs,
                        lookupsRemaining: appState.docsLookupsRemaining,
                        canRefresh: appState.canLookupDocs,
                        errorMessage: appState.docsLookupError,
                        onRefresh: {
                            Task { @MainActor in await appState.refreshDocsTopics() }
                        },
                        onLookup: { topicID in
                            Task { @MainActor in await appState.lookupDocTopic(id: topicID) }
                        }
                    )
                } else if appState.insightsMode == .template {
                    InsightTemplateCaption(template: appState.liveTemplate, fontSize: 11)
                    if appState.isRecording, !appState.hasReceivedTemplateInsights, !appState.hasLiveTemplateContent {
                        Text("no \(appState.liveTemplate.name.lowercased()) notes yet…")
                            .font(.system(size: 12, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "8B949E"))
                    }
                    LiveTemplateContent_iOSPlain()
                } else if appState.insightsMode == .meddpicc {
                    if appState.isRecording, appState.appMode == .managed, !appState.hasReceivedMeddpiccInsights {
                        Text("no sales insights yet…")
                            .font(.system(size: 12, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "8B949E"))
                    }
                    LiveMEDDPICCContent_iOSPlain()
                } else {
                    if appState.isRecording, appState.appMode == .managed, !appState.hasReceivedStandardInsights {
                        Text("no insights yet...")
                            .font(.system(size: 12, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "8B949E"))
                    }
                    StandardInsightSectionList(entries: StandardInsightSection.entries(
                        summary: appState.liveSummary, discussion: appState.liveDiscussionFlow, actions: appState.liveActionItems, topics: appState.liveTopics
                    )) { section in
                        InsightsPlainBlock_iOS(title: section.title, color: section.color) {
                            switch section {
                            case .summary(let text):
                                SelectableTextView(SelectableAttributed.body(
                                    text, fontSize: readingMetrics.insightBodySize, color: ColorPalette.Text.secondary,
                                    lineSpacing: readingMetrics.insightLineSpacing
                                ))
                            case .discussion(let items):
                                InsightList(items: items, markerColor: ColorPalette.Accent.orange, textColor: ColorPalette.Text.secondary)
                            case .actions(let items):
                                InsightList(items: items, markerColor: ColorPalette.Insights.actions, textColor: ColorPalette.Text.secondary)
                            case .decisions(let items):
                                InsightList(items: items, markerColor: ColorPalette.Insights.decisions, textColor: ColorPalette.Text.secondary)
                            case .topics(let items):
                                FlowLayout(spacing: 8) {
                                    ForEach(items, id: \.self) { topic in TerminalTag(text: topic) }
                                }
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }
}

struct LiveMEDDPICCContent_iOSPlain: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        SalesInsightSectionList(entries: SalesInsightField.entries(from: appState)) { field, value in
            InsightsPlainBlock_iOS(title: field.title, color: field.color) {
                MEDDPICCBulletText(value)
            }
        }
    }
}

private struct LiveTemplateContent_iOSPlain: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        InsightTemplateSectionList(template: appState.liveTemplate, sections: appState.liveTemplateSections) { title, color, value in
            InsightsPlainBlock_iOS(title: title, color: color) {
                MEDDPICCBulletText(value)
            }
        }
    }
}

private struct LiveTrainingContent_iOSPlain: View {
    let metrics: TrainingMetrics
    
    private var displaySpeakers: [TrainingMetrics.SpeakerStats] {
        let localSpeakers = metrics.speakers.filter(\.isLocalMic)
        let externalSpeakers = metrics.speakers.filter { !$0.isLocalMic }
        guard externalSpeakers.count > 1, !localSpeakers.isEmpty else {
            return metrics.speakers
        }
        
        var fillerCounts: [String: Int] = [:]
        
        let totalExternalWords = externalSpeakers.reduce(0) { $0 + $1.wordCount }
        let totalExternalSegments = externalSpeakers.reduce(0) { $0 + $1.segmentCount }
        let totalExternalQuestions = externalSpeakers.reduce(0) { $0 + $1.questionsAsked }
        let totalExternalFillers = externalSpeakers.reduce(0) { $0 + $1.totalFillers }
        let longestExternalMonologue = externalSpeakers.map(\.longestMonologueWords).max() ?? 0
        
        for speaker in externalSpeakers {
            for filler in speaker.fillers {
                fillerCounts[filler.word, default: 0] += filler.count
            }
        }
        
        let mergedFillers = fillerCounts
            .map { TrainingMetrics.FillerEntry(word: $0.key, count: $0.value) }
            .sorted {
                if $0.count == $1.count { return $0.word < $1.word }
                return $0.count > $1.count
            }
        
        let others = TrainingMetrics.SpeakerStats(
            speakerLabel: "Others",
            isLocalMic: false,
            wordCount: totalExternalWords,
            segmentCount: totalExternalSegments,
            fillers: mergedFillers,
            totalFillers: totalExternalFillers,
            fillersPerMinute: Double(totalExternalFillers) / max(metrics.durationMinutes, 0.01),
            wordsPerMinute: Double(totalExternalWords) / max(metrics.durationMinutes, 0.01),
            longestMonologueWords: longestExternalMonologue,
            questionsAsked: totalExternalQuestions,
            avgWordsPerTurn: totalExternalSegments > 0 ? Double(totalExternalWords) / Double(totalExternalSegments) : 0,
            excludedLanguageSegments: externalSpeakers.reduce(0) { $0 + $1.excludedLanguageSegments },
            legacyLanguageSegments: externalSpeakers.reduce(0) { $0 + $1.legacyLanguageSegments },
            limitedLegacyLanguageCoverage: externalSpeakers.contains { $0.limitedLegacyLanguageCoverage }
        )
        
        return localSpeakers + [others]
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(displaySpeakers) { speaker in
                if speaker.totalFillers > 0 || speaker.isLocalMic || !speaker.hasCompleteFillerCoverage {
                    InsightsPlainBlock_iOS(
                        title: "fillers: \(speaker.speakerLabel.lowercased())",
                        color: speaker.isLocalMic ? ColorPalette.Coaching.fillers : ColorPalette.Text.meta,
                        info: .fillers
                    ) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                Text(speaker.hasFillerCoverage ? "total \(speaker.totalFillers)" : "total —")
                                    .font(.system(size: 11, weight: .medium, design: .default))
                                    .foregroundStyle(Color(hex: "E6EDF3"))
                                Text(speaker.hasCompleteFillerCoverage ? "per min \(String(format: "%.1f", speaker.fillersPerMinute))" : "per min —")
                                    .font(.system(size: 11, weight: .medium, design: .default))
                                    .foregroundStyle(Color(hex: "8B949E"))
                            }
                            
                            if let note = speaker.languageCoverageNote {
                                Text(note).font(.caption).foregroundStyle(ColorPalette.Text.dim)
                            }
                            if speaker.speakerLabel != "Others" && !speaker.fillers.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(speaker.fillers) { entry in
                                        HStack(spacing: 6) {
                                            Text(entry.word)
                                                .font(.system(size: 11, weight: .medium, design: .default))
                                                .foregroundStyle(Color(hex: "D4D4D8"))
                                                .frame(width: 70, alignment: .trailing)
                                            Text("\(entry.count)")
                                                .font(.system(size: 11, weight: .semibold, design: .default))
                                                .foregroundStyle(ColorPalette.Coaching.fillers)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            
            if metrics.speakers.count > 1 {
                InsightsPlainBlock_iOS(title: "talk ratio", color: ColorPalette.Coaching.talkRatio, info: .talkRatio) {
                    HStack(spacing: 8) {
                        Text("you \(Int(metrics.talkRatioYou * 100))%")
                            .font(.system(size: 11, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "E6EDF3"))
                        Text("•")
                            .foregroundStyle(Color(hex: "484F58"))
                        Text("others \(Int((1 - metrics.talkRatioYou) * 100))%")
                            .font(.system(size: 11, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "8B949E"))
                    }
                }
            }
            
            InsightsPlainBlock_iOS(title: "pace", color: ColorPalette.Coaching.pace, info: .pace) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(displaySpeakers) { speaker in
                        TrainingMetricRow_iOS(
                            speaker: speaker,
                            value: "\(Int(speaker.wordsPerMinute)) wpm",
                            trailing: "\(speaker.wordCount) words"
                        )
                    }
                }
            }
            
            InsightsPlainBlock_iOS(title: "longest monologue", color: ColorPalette.Coaching.monologue, info: .longestMonologue) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(displaySpeakers) { speaker in
                        if speaker.longestMonologueWords > 0 {
                            TrainingMetricRow_iOS(
                                speaker: speaker,
                                value: "\(speaker.longestMonologueWords) words"
                            )
                        }
                    }
                }
            }
            
            InsightsPlainBlock_iOS(title: "questions asked", color: ColorPalette.Coaching.questions, info: .questionsAsked) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(displaySpeakers) { speaker in
                        TrainingMetricRow_iOS(
                            speaker: speaker,
                            value: "\(speaker.questionsAsked)"
                        )
                    }
                }
            }
            
            InsightsPlainBlock_iOS(title: "clarity", color: ColorPalette.Coaching.clarity, info: .clarity) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(displaySpeakers) { speaker in
                        TrainingMetricRow_iOS(
                            speaker: speaker,
                            value: String(format: "%.1f", speaker.avgWordsPerTurn),
                            trailing: "avg words/turn"
                        )
                    }
                    Text("lower = clearer = better")
                        .font(.system(size: 10, weight: .regular, design: .default))
                        .foregroundStyle(ColorPalette.Text.meta)
                }
            }
        }
    }
}

private struct TrainingMetricRow_iOS: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let speaker: TrainingMetrics.SpeakerStats
    let value: String
    var trailing: String? = nil
    
    var body: some View {
        HStack(spacing: 8) {
            Text(speaker.speakerLabel.lowercased())
                .font(.system(size: 10, weight: .semibold, design: .default))
                .foregroundStyle(speaker.isLocalMic ? ColorPalette.Speaker.mic : ColorPalette.Text.meta)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(.system(size: readingMetrics.insightBodySize, weight: .medium, design: .default))
                .foregroundStyle(Color(hex: "E6EDF3"))
            Spacer(minLength: 6)
            if let trailing {
                Text(trailing)
                    .font(.system(size: readingMetrics.insightSecondarySize, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.meta)
            }
        }
    }
}

struct InsightsPlainBlock_iOS<Content: View>: View {
    let title: String
    let color: Color
    let info: TerminalSectionInfo?
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        color: Color,
        info: TerminalSectionInfo? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.color = color
        self.info = info
        self.content = content
    }
    
    var body: some View {
        MinitiInsightSection(title: title, color: color, style: .mobile) {
            if let info { TerminalSectionInfoButton(info: info, accent: color) }
        } content: {
            content()
        }
    }
}
#endif

// MARK: - Questions Empty State

struct QuestionsEmptyState: View {
    enum Variant {
        case waiting
        case needsMore
        case noQuestions
    }

    let variant: Variant

    var body: some View {
        VStack(spacing: 12) {
            Text("?")
                .font(.system(size: 28, weight: .ultraLight, design: .default))
                .foregroundStyle(Color(hex: "58A6FF").opacity(0.3))

            switch variant {
            case .waiting:
                Text("generating questions...")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "58A6FF"))
                ProgressView()
                    .controlSize(.small)
            case .needsMore:
                Text("needs more conversation")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
                Text("questions appear once there's enough\nto find gaps and unstated assumptions")
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .multilineTextAlignment(.center)
            case .noQuestions:
                Text("no questions yet")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
                Text("use update above to generate, or\nrecord a longer conversation")
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
    }
}

// MARK: - Questions Content

struct QuestionsContent: View {
    let questions: [SuggestedQuestion]

    private static let typeColors: [String: String] = [
        "deeper": "58A6FF",
        "challenge": "F85149",
        "reframe": "D2A8FF",
        "clarify": "FFA657",
        "explore": "3FB950",
        "follow_up": "79C0FF"
    ]

    var body: some View {
        if !questions.isEmpty {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(questions) { q in
                    QuestionCard(question: q, typeColor: Color(hex: Self.typeColors[q.type] ?? "8B949E"))
                }
            }
        }
    }
}

private struct QuestionCard: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let question: SuggestedQuestion
    let typeColor: Color

    @State private var showCopied = false

    private var typeLabel: String {
        question.type.replacingOccurrences(of: "_", with: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Rectangle()
                    .fill(typeColor)
                    .frame(width: 3, height: 12)
                    .cornerRadius(1)
                Text(typeLabel)
                    .font(.system(size: 10, weight: .bold, design: .default))
                    .foregroundStyle(typeColor)

                Spacer()

                Button {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(question.question, forType: .string)
                    #else
                    UIPasteboard.general.string = question.question
                    #endif
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCopied = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showCopied = false
                        }
                    }
                } label: {
                    MinitiCopyLabel(isCopied: showCopied)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showCopied ? "Question copied" : "Copy question")
            }

            Text(question.question)
                .font(.system(size: readingMetrics.insightBodySize, weight: .regular, design: .default))
                .foregroundStyle(Color(hex: "E6EDF3"))
                .lineSpacing(readingMetrics.insightLineSpacing)
                .textSelection(.enabled)
                .padding(.leading, 12)

            Rectangle()
                .fill(ColorPalette.Border.primary)
                .frame(height: 1)
                .padding(.leading, 12)

            Text(question.context)
                .font(.system(size: readingMetrics.insightSecondarySize, weight: .regular, design: .default))
                .foregroundStyle(ColorPalette.Text.meta)
                .lineSpacing(readingMetrics.insightLineSpacing)
                .padding(.leading, 12)
        }
    }
}

// MARK: - Docs Topics Content

struct DocsEmptyState: View {
    enum Variant {
        case needsSetup
        case idle(auto: Bool)
        case extracting
        case error(String)
    }

    let variant: Variant

    #if os(macOS)
    @EnvironmentObject private var appState: AppState
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        VStack(spacing: 8) {
            Text("◇")
                .font(.system(size: 20, weight: .light, design: .default))
                .foregroundStyle(Color(hex: "484F58"))
            switch variant {
            case .needsSetup:
                Text("add a docs MCP URL")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
                #if os(macOS)
                Button {
                    appState.selectedSettingsTab = SettingsDestination.playbook.rawValue
                    openSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 9, weight: .semibold))
                        Text("open Settings → Playbook")
                            .font(.system(size: 10, weight: .semibold, design: .default))
                    }
                    .foregroundStyle(Color(hex: "D4D4D8"))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: "18181B")))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(hex: "27272A"), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
                #else
                Text("Settings → Playbook")
                    .font(.system(size: 10, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
                    .multilineTextAlignment(.center)
                #endif
                Text("e.g. https://docs.lightdash.com/mcp")
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .multilineTextAlignment(.center)
            case .idle(let auto):
                Text("topics will appear as you talk")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
                Text(auto ? "each one looks itself up in your docs" : "tap a topic to look it up in your docs")
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .multilineTextAlignment(.center)
            case .extracting:
                ProgressView()
                    .controlSize(.small)
                Text("finding topics...")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
            case .error(let message):
                Text("docs unavailable")
                    .font(.system(size: 11, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "8B949E"))
                Text(message)
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
    }
}

struct DocsTabContent: View {
    let topics: [DocTopic]
    let isExtracting: Bool
    let hasMCPURL: Bool
    let autoLookup: Bool
    let lookupsRemaining: Int?
    let canRefresh: Bool
    let errorMessage: String?
    let onRefresh: () -> Void
    let onLookup: (String) -> Void

    init(
        topics: [DocTopic],
        isExtracting: Bool,
        hasMCPURL: Bool,
        autoLookup: Bool,
        lookupsRemaining: Int? = nil,
        canRefresh: Bool = true,
        errorMessage: String? = nil,
        onRefresh: @escaping () -> Void,
        onLookup: @escaping (String) -> Void
    ) {
        self.topics = topics
        self.isExtracting = isExtracting
        self.hasMCPURL = hasMCPURL
        self.autoLookup = autoLookup
        self.lookupsRemaining = lookupsRemaining
        self.canRefresh = canRefresh
        self.errorMessage = errorMessage
        self.onRefresh = onRefresh
        self.onLookup = onLookup
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if hasMCPURL {
                header
            }

            if !hasMCPURL {
                DocsEmptyState(variant: .needsSetup)
            } else if topics.isEmpty {
                if isExtracting {
                    DocsEmptyState(variant: .extracting)
                } else if let errorMessage {
                    DocsEmptyState(variant: .error(errorMessage))
                } else {
                    DocsEmptyState(variant: .idle(auto: autoLookup))
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(topics) { topic in
                        DocTopicRow(
                            topic: topic,
                            autoLookup: autoLookup,
                            onLookup: { onLookup(topic.id) }
                        )
                    }
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 10, weight: .regular, design: .default))
                        .foregroundStyle(Color(hex: "F85149"))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: onRefresh) {
                HStack(spacing: 6) {
                    if isExtracting {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    Text(isExtracting ? "finding topics…" : (topics.isEmpty ? "find topics" : "refresh"))
                        .font(.system(size: 10, weight: .semibold, design: .default))
                }
                .foregroundStyle(Color(hex: "D4D4D8"))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: "18181B")))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(hex: "27272A"), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(!canRefresh || isExtracting)
            .opacity((!canRefresh || isExtracting) ? 0.5 : 1.0)

            Spacer()

            quotaBadge
        }
    }

    @ViewBuilder
    private var quotaBadge: some View {
        if autoLookup {
            Text("auto")
                .font(.system(size: 10, weight: .semibold, design: .default))
                .foregroundStyle(Color(hex: "3FB950"))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color(hex: "14251A")))
        } else if let remaining = lookupsRemaining {
            Text("\(remaining) lookup\(remaining == 1 ? "" : "s") left")
                .font(.system(size: 10, weight: .medium, design: .default))
                .foregroundStyle(remaining <= 0 ? Color(hex: "F85149") : Color(hex: "8B949E"))
        }
    }
}

/// One topic in the docs tab: shows its lookup state, expands to the grounded
/// answer when resolved, and is tappable to look up / retry when it isn't.
struct DocTopicRow: View {
    let topic: DocTopic
    let autoLookup: Bool
    let onLookup: () -> Void
    @State private var expanded = true

    private var accentColor: Color {
        (topic.card?.isHighPriority ?? false) ? Color(hex: "F85149") : Color(hex: "58A6FF")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: rowTapped) {
                HStack(spacing: 8) {
                    stateIndicator
                    Text(topic.label)
                        .font(.system(size: 11, weight: .semibold, design: .default))
                        .foregroundStyle(topic.lookupState == .answered ? accentColor : Color(hex: "C9D1D9"))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 6)
                    trailingControl
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("docs.topic.\(topic.id)")
            .disabled(topic.lookupState == .lookingUp)

            if topic.lookupState == .answered, let card = topic.card, expanded {
                DocAnswerBody(card: card)
                    .padding(.leading, 20)
            } else if topic.lookupState == .busy {
                // Transient: keep any prior answer visible, and make the retry clear.
                if let card = topic.card {
                    DocAnswerBody(card: card)
                        .padding(.leading, 20)
                }
                Text(topic.errorMessage ?? "Docs service is busy. Tap to try again.")
                    .font(.system(size: 10, weight: .medium, design: .default))
                    .foregroundStyle(Color(hex: "D29922"))
                    .padding(.leading, 20)
                    .fixedSize(horizontal: false, vertical: true)
            } else if topic.lookupState == .failed, let message = topic.errorMessage {
                Text(message)
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(Color(hex: "F85149"))
                    .padding(.leading, 20)
                    .fixedSize(horizontal: false, vertical: true)
            } else if topic.lookupState == .noMatch {
                Text("no docs match this topic")
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .padding(.leading, 20)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: "0F0F11")))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(hex: "1C1C1F"), lineWidth: 1))
    }

    private func rowTapped() {
        switch topic.lookupState {
        case .answered:
            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
        case .pending, .noMatch, .failed, .busy:
            onLookup()
        case .lookingUp:
            break
        }
    }

    @ViewBuilder
    private var stateIndicator: some View {
        switch topic.lookupState {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(ColorPalette.Text.meta)
        case .lookingUp:
            ProgressView().controlSize(.small)
        case .answered:
            Image(systemName: "circle.fill")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(accentColor)
        case .noMatch:
            Image(systemName: "minus.circle")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(ColorPalette.Text.meta)
        case .busy:
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(hex: "D29922"))
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(Color(hex: "F85149"))
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch topic.lookupState {
        case .answered:
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(ColorPalette.Text.dim)
        case .pending:
            chip(autoLookup ? "queued" : "look up")
        case .busy:
            chip("try again")
        case .noMatch, .failed:
            chip("retry")
        case .lookingUp:
            Text("looking up…")
                .font(.system(size: 10, weight: .medium, design: .default))
                .foregroundStyle(Color(hex: "8B949E"))
        }
    }

    private func chip(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold, design: .default))
            .foregroundStyle(Color(hex: "D4D4D8"))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(hex: "1C1C1F")))
    }
}

/// The grounded answer + citations for a resolved topic (no topic header — the
/// row already shows the label).
struct DocAnswerBody: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let card: DocPlaybookCard
    @State private var showCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                #if os(iOS)
                // Keep text selection inside its native view. SwiftUI Text's
                // selection interaction can swallow taps on the topic header.
                SelectableTextView(SelectableAttributed.body(
                    card.answer, fontSize: readingMetrics.insightBodySize,
                    color: ColorPalette.Text.secondary,
                    lineSpacing: readingMetrics.insightLineSpacing
                ))
                .frame(maxWidth: .infinity, alignment: .leading)
                #else
                Text(card.answer)
                    .font(.system(size: readingMetrics.insightBodySize, weight: .regular, design: .default))
                    .foregroundStyle(Color(hex: "E6EDF3"))
                    .lineSpacing(readingMetrics.insightLineSpacing)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                #endif

                Button(action: copyAnswer) {
                    MinitiCopyLabel(isCopied: showCopied)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showCopied ? "Answer copied" : "Copy answer")
            }

            if !card.citations.isEmpty {
                Rectangle()
                    .fill(Color(hex: "1C1C1F"))
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(card.citations) { citation in
                        if let urlString = citation.url, let url = docsCitationLinkURL(urlString) {
                            Link(destination: url) {
                                Text(citation.title)
                                    .font(.system(size: 10, weight: .medium, design: .default))
                                    .foregroundStyle(Color(hex: "58A6FF"))
                                    .underline()
                            }
                        } else {
                            Text(citation.title)
                                .font(.system(size: 10, weight: .medium, design: .default))
                                .foregroundStyle(Color(hex: "8B949E"))
                        }
                        if let snippet = citation.snippet, !snippet.isEmpty {
                            Text(snippet)
                                .font(.system(size: 10, weight: .regular, design: .default))
                                .foregroundStyle(ColorPalette.Text.dim)
                                .lineLimit(2)
                        }
                    }
                }
            }
        }
    }

    private func copyAnswer() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(card.answer, forType: .string)
        #else
        UIPasteboard.general.string = card.answer
        #endif
        withAnimation(.easeInOut(duration: 0.2)) { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) { showCopied = false }
        }
    }
}

/// Only render citation links for http/https URLs. Citation URLs originate in
/// third-party docs echoed through the LLM, so other schemes (javascript:,
/// file:, data:, …) must not be handed to `openURL`.
private func docsCitationLinkURL(_ raw: String) -> URL? {
    guard let url = URL(string: raw),
          let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else {
        return nil
    }
    return url
}

// MARK: - Standard insight sections

/// A visible section carries its own typed content. All screens share the order,
/// name and accent while choosing which existing fields they supply.
enum StandardInsightSection: Identifiable, Equatable {
    case summary(String)
    case discussion([String])
    case actions([String])
    case decisions([String])
    case topics([String])

    enum ID: String { case summary, discussion, actions, decisions, topics }

    var id: ID {
        switch self {
        case .summary: return .summary
        case .discussion: return .discussion
        case .actions: return .actions
        case .decisions: return .decisions
        case .topics: return .topics
        }
    }

    var title: String { id.rawValue }

    var color: Color {
        switch self {
        case .summary: return ColorPalette.Insights.summary
        case .discussion: return ColorPalette.Insights.discussion
        case .actions: return ColorPalette.Insights.actions
        case .decisions: return ColorPalette.Insights.decisions
        case .topics: return ColorPalette.Insights.topics
        }
    }

    static func entries(summary: String?, discussion: [String] = [], actions: [String] = [],
                        decisions: [String] = [], topics: [String] = [],
                        includesEmptySummary: Bool = false) -> [Self] {
        var result: [Self] = []
        if let summary, includesEmptySummary || !summary.isEmpty { result.append(.summary(summary)) }
        if !discussion.isEmpty { result.append(.discussion(discussion)) }
        if !actions.isEmpty { result.append(.actions(actions)) }
        if !decisions.isEmpty { result.append(.decisions(decisions)) }
        if !topics.isEmpty { result.append(.topics(topics)) }
        // Do not normalize, sort or deduplicate content. Standard insights do
        // not use Sales' sentinel filter, and Mac saved summary presence differs.
        return result
    }
}

struct StandardInsightSectionList<Section: View>: View {
    let entries: [StandardInsightSection]
    @ViewBuilder let section: (StandardInsightSection) -> Section

    var body: some View {
        ForEach(entries) { entry in section(entry) }
    }
}

// MARK: - MEDDPICC Content

/// Stable Sales identity, order and presentation. Full field names distinguish
/// decision criteria/process and champion/competition; letters cannot do that.
enum SalesInsightField: String, CaseIterable, Identifiable {
    case metrics, economicBuyer, decisionCriteria, decisionProcess, paperProcess, identifiedPain, champion, competition
    var id: Self { self }

    var title: String {
        switch self {
        case .metrics: return "metrics"
        case .economicBuyer: return "economic buyer"
        case .decisionCriteria: return "decision criteria"
        case .decisionProcess: return "decision process"
        case .paperProcess: return "paper process"
        case .identifiedPain: return "identified pain"
        case .champion: return "champion"
        case .competition: return "competition"
        }
    }

    var color: Color {
        switch self {
        case .metrics: return ColorPalette.MEDDPICC.metrics
        case .economicBuyer: return ColorPalette.MEDDPICC.economicBuyer
        case .decisionCriteria: return ColorPalette.MEDDPICC.decisionCriteria
        case .decisionProcess: return ColorPalette.MEDDPICC.decisionProcess
        case .paperProcess: return ColorPalette.MEDDPICC.paperProcess
        case .identifiedPain: return ColorPalette.MEDDPICC.identifiedPain
        case .champion: return ColorPalette.MEDDPICC.champion
        case .competition: return ColorPalette.MEDDPICC.competition
        }
    }

    struct Entry: Identifiable {
        let field: SalesInsightField
        let value: String
        var id: SalesInsightField { field }
    }

    @MainActor
    static func entries(from source: AppState) -> [Entry] {
        entries { field in
            switch field {
            case .metrics: return source.liveMetrics
            case .economicBuyer: return source.liveEconomicBuyer
            case .decisionCriteria: return source.liveDecisionCriteria
            case .decisionProcess: return source.liveDecisionProcess
            case .paperProcess: return source.livePaperProcess
            case .identifiedPain: return source.liveIdentifiedPain
            case .champion: return source.liveChampion
            case .competition: return source.liveCompetition
            }
        }
    }

    @MainActor
    static func entries(from source: Meeting) -> [Entry] {
        entries { field in
            switch field {
            case .metrics: return source.meddpiccMetrics
            case .economicBuyer: return source.meddpiccEconomicBuyer
            case .decisionCriteria: return source.meddpiccDecisionCriteria
            case .decisionProcess: return source.meddpiccDecisionProcess
            case .paperProcess: return source.meddpiccPaperProcess
            case .identifiedPain: return source.meddpiccIdentifiedPain
            case .champion: return source.meddpiccChampion
            case .competition: return source.meddpiccCompetition
            }
        }
    }

    private static func entries(valueForField: (Self) -> String?) -> [Entry] {
        allCases.compactMap { field in
            guard let value = valueForField(field) else { return nil }
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty, !["null", "n/a", "none"].contains(normalized) else { return nil }
            // Normalization is only for filtering; keep the original content.
            return Entry(field: field, value: value)
        }
    }
}

/// Shared ordered projection with each platform retaining its section layout.
struct SalesInsightSectionList<Section: View>: View {
    let entries: [SalesInsightField.Entry]
    @ViewBuilder let section: (SalesInsightField, String) -> Section

    var body: some View {
        ForEach(entries) { entry in
            section(entry.field, entry.value)
        }
    }
}

struct MEDDPICCContent: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        SalesInsightSectionList(entries: SalesInsightField.entries(from: appState)) { field, value in
            TerminalSection(title: field.title, color: field.color) {
                MEDDPICCBulletText(value)
            }
        }
    }
}

// MARK: - Templates specialist view (shared)

/// The template rows of the specialist menu: the built-in templates, then the person's own,
/// with the active one checked, plus the footer link into Settings → Templates. Used on both
/// platforms so the menus stay identical.
struct InsightTemplateMenu: View {
    @EnvironmentObject private var appState: AppState
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif
    let activeTemplateID: String?
    let onSelect: (String) -> Void

    private func templateButton(_ template: InsightTemplate) -> some View {
        Button {
            onSelect(template.id)
        } label: {
            Label {
                Text(template.name)
            } icon: {
                Image(systemName: template.id == activeTemplateID ? "checkmark.circle.fill" : template.systemImage)
            }
        }
    }

    private func openTemplateSettings() {
        appState.selectedSettingsTab = SettingsDestination.templates.rawValue
        appState.pendingSettingsSearchTarget = "templates.custom"
        #if os(macOS)
        openSettings()
        #else
        appState.showSettings = true
        #endif
    }

    /// The templates, flat: built-in first, then the person's own. Sales sits above these in
    /// the specialist menu because it is the same kind of view with its own plumbing.
    var body: some View {
        ForEach(InsightTemplate.builtIn) { template in
            templateButton(template)
        }
        if !appState.customInsightTemplates.isEmpty {
            Divider()
            ForEach(appState.customInsightTemplates) { template in
                templateButton(template)
            }
        }
    }

    /// The link into Settings → Templates, placed at the foot of the specialist menu.
    var manageButton: some View {
        Button {
            openTemplateSettings()
        } label: {
            Label("manage templates…", systemImage: "slider.horizontal.3")
        }
    }
}

/// One quiet line above the sections naming the template in use, so a filled view still
/// says which framework it follows.
struct InsightTemplateCaption: View {
    let template: InsightTemplate
    var fontSize: CGFloat = 10

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: template.systemImage)
                .font(.system(size: fontSize, weight: .medium))
            Text("\(template.name.lowercased()) · \(template.summary.lowercased())")
                .font(.system(size: fontSize, weight: .medium, design: .default))
        }
        .foregroundStyle(ColorPalette.Text.meta)
        .lineLimit(2)
        .accessibilityLabel("Template: \(template.name). \(template.summary)")
    }
}

/// The filled sections of a template in template order, each with its stable color.
struct InsightTemplateSectionList<Section: View>: View {
    let template: InsightTemplate
    let sections: [String: String]
    @ViewBuilder let section: (_ title: String, _ color: Color, _ value: String) -> Section

    var body: some View {
        let entries = template.orderedSections(from: sections)
        ForEach(Array(entries.enumerated()), id: \.element.section.key) { index, entry in
            section(entry.section.title, ColorPalette.Templates.color(forSectionAt: index), entry.value)
        }
    }
}

struct MEDDPICCBulletText: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let text: String
    let color: Color
    
    init(_ text: String, color: Color = ColorPalette.Text.secondary) {
        self.text = text
        self.color = color
    }
    
    private var bullets: [String] {
        let lines: [String]
        if text.contains("\n") {
            lines = text.components(separatedBy: "\n")
        } else if text.contains(";") {
            lines = text.components(separatedBy: ";")
        } else {
            return [text.trimmingCharacters(in: .whitespaces)]
        }
        return lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }
            .filter { !$0.isEmpty }
    }
    
    var body: some View {
        SelectableTextView(
            SelectableAttributed.bulletList(
                items: bullets,
                prefix: "•",
                prefixColor: color.opacity(0.5),
                fontSize: readingMetrics.insightBodySize,
                textColor: color,
                lineSpacing: readingMetrics.insightLineSpacing
            )
        )
    }
}

// MARK: - Training Content

struct TrainingContent: View {
    let metrics: TrainingMetrics
    
    private let accentColor = Color(hex: "22C55E")
    
    private var displaySpeakers: [TrainingMetrics.SpeakerStats] {
        let localSpeakers = metrics.speakers.filter(\.isLocalMic)
        let externalSpeakers = metrics.speakers.filter { !$0.isLocalMic }
        guard externalSpeakers.count > 1, !localSpeakers.isEmpty else {
            return metrics.speakers
        }
        
        var fillerCounts: [String: Int] = [:]
        
        let totalExternalWords = externalSpeakers.reduce(0) { $0 + $1.wordCount }
        let totalExternalSegments = externalSpeakers.reduce(0) { $0 + $1.segmentCount }
        let totalExternalQuestions = externalSpeakers.reduce(0) { $0 + $1.questionsAsked }
        let totalExternalFillers = externalSpeakers.reduce(0) { $0 + $1.totalFillers }
        let longestExternalMonologue = externalSpeakers.map(\.longestMonologueWords).max() ?? 0
        
        for speaker in externalSpeakers {
            for filler in speaker.fillers {
                fillerCounts[filler.word, default: 0] += filler.count
            }
        }
        
        let mergedFillers = fillerCounts
            .map { TrainingMetrics.FillerEntry(word: $0.key, count: $0.value) }
            .sorted {
                if $0.count == $1.count { return $0.word < $1.word }
                return $0.count > $1.count
            }
        
        let others = TrainingMetrics.SpeakerStats(
            speakerLabel: "Others",
            isLocalMic: false,
            wordCount: totalExternalWords,
            segmentCount: totalExternalSegments,
            fillers: mergedFillers,
            totalFillers: totalExternalFillers,
            fillersPerMinute: Double(totalExternalFillers) / max(metrics.durationMinutes, 0.01),
            wordsPerMinute: Double(totalExternalWords) / max(metrics.durationMinutes, 0.01),
            longestMonologueWords: longestExternalMonologue,
            questionsAsked: totalExternalQuestions,
            avgWordsPerTurn: totalExternalSegments > 0 ? Double(totalExternalWords) / Double(totalExternalSegments) : 0,
            excludedLanguageSegments: externalSpeakers.reduce(0) { $0 + $1.excludedLanguageSegments },
            legacyLanguageSegments: externalSpeakers.reduce(0) { $0 + $1.legacyLanguageSegments },
            limitedLegacyLanguageCoverage: externalSpeakers.contains { $0.limitedLegacyLanguageCoverage }
        )
        
        return localSpeakers + [others]
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if metrics.speakers.isEmpty {
                TrainingEmptyState()
            } else {
                // Filler words (You first, then others)
                ForEach(displaySpeakers) { speaker in
                    if speaker.totalFillers > 0 || speaker.isLocalMic || !speaker.hasCompleteFillerCoverage {
                        FillerWordsSection(speaker: speaker, durationMinutes: metrics.durationMinutes)
                    }
                }
                
                // Talk ratio (only when multiple speakers)
                if metrics.speakers.count > 1 {
                    TalkRatioSection(metrics: metrics)
                }
                
                // Pace
                PaceSection(speakers: displaySpeakers)
                
                // Monologue
                MonologueSection(speakers: displaySpeakers)
                
                // Questions
                QuestionsSection(speakers: displaySpeakers)
                
                // Clarity
                ClaritySection(speakers: displaySpeakers)
            }
        }
    }
}

struct TrainingEmptyState: View {
    var body: some View {
        VStack(spacing: 10) {
            Text("◇")
                .font(.system(size: 28, weight: .ultraLight, design: .default))
                .foregroundStyle(Color(hex: "1C1C1F"))
            Text("waiting for speech...")
                .font(.system(size: 11, weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
            Text("fillers, pace, clarity, and talk ratio\nupdate as you speak")
                .font(.system(size: 10, weight: .regular, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
    }
}

struct FillerWordsSection: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let speaker: TrainingMetrics.SpeakerStats
    let durationMinutes: Double
    
    var body: some View {
        TerminalSection(
            title: "fillers: \(speaker.speakerLabel.lowercased())",
            color: speaker.isLocalMic ? ColorPalette.Coaching.fillers : ColorPalette.Text.meta,
            headerStyle: .plain,
            info: .fillers
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text(speaker.hasCompleteFillerCoverage ? "\(speaker.totalFillers) fillers (\(String(format: "%.1f", speaker.fillersPerMinute))/min)" : (speaker.hasFillerCoverage ? "\(speaker.totalFillers) fillers in known-language text" : "Filler counts unavailable"))
                    .font(.system(size: readingMetrics.insightSecondarySize, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .accessibilityIdentifier("coaching.fillers.summary.\(speaker.speakerLabel)")
                
                if let note = speaker.languageCoverageNote {
                    Text(note).font(.caption).foregroundStyle(ColorPalette.Text.dim)
                }
                if speaker.speakerLabel != "Others" && !speaker.fillers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(speaker.fillers) { entry in
                            HStack(spacing: 6) {
                                Text(entry.word)
                                    .font(.system(size: readingMetrics.insightBodySize, weight: .medium, design: .default))
                                    .foregroundStyle(Color(hex: "D4D4D8"))
                                    .fixedSize()
                                
                                Text("\(entry.count)")
                                    .font(.system(size: readingMetrics.insightBodySize, weight: .semibold, design: .default))
                                    .foregroundStyle(ColorPalette.Coaching.fillers)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct TalkRatioSection: View {
    let metrics: TrainingMetrics
    
    var body: some View {
        TerminalSection(title: "talk ratio", color: ColorPalette.Coaching.talkRatio, headerStyle: .plain, info: .talkRatio) {
            VStack(alignment: .leading, spacing: 8) {
                // Bar
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(hex: "3FB950"))
                            .frame(width: max(4, geo.size.width * metrics.talkRatioYou))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(hex: "58A6FF").opacity(0.5))
                            .frame(width: max(4, geo.size.width * (1 - metrics.talkRatioYou)))
                    }
                }
                .frame(height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 2))
                
                // Labels
                HStack {
                    HStack(spacing: 4) {
                        Circle().fill(Color(hex: "3FB950")).frame(width: 6, height: 6)
                        Text("you \(Int(metrics.talkRatioYou * 100))%")
                            .font(.system(size: 10, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "D4D4D8"))
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        Text("others \(Int((1 - metrics.talkRatioYou) * 100))%")
                            .font(.system(size: 10, weight: .medium, design: .default))
                            .foregroundStyle(Color(hex: "D4D4D8"))
                        Circle().fill(Color(hex: "58A6FF").opacity(0.5)).frame(width: 6, height: 6)
                    }
                }
            }
        }
    }
}

private struct PaceSection: View {
    let speakers: [TrainingMetrics.SpeakerStats]
    
    var body: some View {
        TerminalSection(title: "pace", color: ColorPalette.Coaching.pace, headerStyle: .plain, info: .pace) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(speakers) { speaker in
                    TerminalTrainingMetricRow(
                        speaker: speaker,
                        primary: "\(Int(speaker.wordsPerMinute)) wpm",
                        secondary: "\(speaker.wordCount) words"
                    )
                }
            }
        }
    }
}

private struct MonologueSection: View {
    let speakers: [TrainingMetrics.SpeakerStats]
    
    var body: some View {
        TerminalSection(title: "longest monologue", color: ColorPalette.Coaching.monologue, headerStyle: .plain, info: .longestMonologue) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(speakers) { speaker in
                    if speaker.longestMonologueWords > 0 {
                        TerminalTrainingMetricRow(
                            speaker: speaker,
                            primary: "\(speaker.longestMonologueWords) words"
                        )
                    }
                }
            }
        }
    }
}

private struct QuestionsSection: View {
    let speakers: [TrainingMetrics.SpeakerStats]
    
    var body: some View {
        TerminalSection(title: "questions asked", color: ColorPalette.Coaching.questions, headerStyle: .plain, info: .questionsAsked) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(speakers) { speaker in
                    TerminalTrainingMetricRow(
                        speaker: speaker,
                        primary: "\(speaker.questionsAsked)"
                    )
                }
            }
        }
    }
}

struct ClaritySection: View {
    let speakers: [TrainingMetrics.SpeakerStats]
    
    var body: some View {
        TerminalSection(title: "clarity", color: ColorPalette.Coaching.clarity, headerStyle: .plain, info: .clarity) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(speakers) { speaker in
                    TerminalTrainingMetricRow(
                        speaker: speaker,
                        primary: String(format: "%.1f", speaker.avgWordsPerTurn),
                        secondary: "avg words/turn"
                    )
                }
                
                Text("lower = clearer = better")
                    .font(.system(size: 10, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .padding(.top, 4)
            }
        }
    }
}

private struct TerminalTrainingMetricRow: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let speaker: TrainingMetrics.SpeakerStats
    let primary: String
    var secondary: String? = nil
    
    var body: some View {
        HStack(spacing: 8) {
            Text(speaker.speakerLabel.lowercased())
                .font(.system(size: 11, weight: .medium, design: .default))
                .foregroundStyle(speaker.isLocalMic ? ColorPalette.Speaker.mic : ColorPalette.Text.meta)
                .frame(width: 48, alignment: .leading)
            
            Text(primary)
                .font(.system(size: readingMetrics.insightBodySize, weight: .semibold, design: .default))
                .foregroundStyle(Color(hex: "E6EDF3"))
            
            if let secondary {
                Text(secondary)
                    .font(.system(size: readingMetrics.insightSecondarySize, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.meta)
            }
        }
    }
}

/// Compute training metrics from a saved Meeting's segments
struct SavedTrainingContent: View {
    let meeting: Meeting
    
    private var metrics: TrainingMetrics {
        let segments = meeting.segments.map {
            TrainingMetrics.Segment(
                text: $0.text,
                speaker: $0.speaker,
                isFinal: $0.isFinal,
                timestamp: $0.timestamp,
                languageCodeRaw: $0.languageCodeRaw,
                languageEvidenceRaw: $0.languageEvidenceRaw
            )
        }
        let duration = meeting.endTime?.timeIntervalSince(meeting.startTime) ?? 0
        return TrainingMetrics.compute(from: segments, duration: duration, language: meeting.language, transcriptionMode: meeting.transcriptionModeRaw, names: meeting.speakerNames, selfIDs: meeting.speakerLabelSelfIDs)
    }

    var body: some View {
        TrainingContent(metrics: metrics)
    }
}

struct TerminalInsightsContent: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let meeting: Meeting

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                StandardInsightSectionList(entries: StandardInsightSection.entries(
                    summary: meeting.summaryText, discussion: meeting.discussionFlow, actions: meeting.actionItems, decisions: meeting.keyDecisions, topics: meeting.topics, includesEmptySummary: true
                )) { section in
                    TerminalSection(title: section.title, color: section.color) {
                        switch section {
                        case .summary(let text):
                            SelectableTextView(SelectableAttributed.body(
                                text, fontSize: readingMetrics.insightBodySize, color: ColorPalette.Text.secondary,
                                lineSpacing: readingMetrics.insightLineSpacing
                            ))
                        case .discussion(let items):
                            InsightList(items: items, markerColor: ColorPalette.Accent.orange, textColor: ColorPalette.Text.secondary)
                        case .actions(let items):
                            InsightList(items: items, markerColor: ColorPalette.Insights.actions, textColor: ColorPalette.Text.secondary)
                        case .decisions(let items):
                            InsightList(items: items, markerColor: ColorPalette.Insights.decisions, textColor: ColorPalette.Text.secondary)
                        case .topics(let items):
                            FlowLayout(spacing: 8) {
                                ForEach(items, id: \.self) { topic in TerminalTag(text: topic) }
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }
}

struct TerminalSection<Content: View>: View {
    enum HeaderStyle: Equatable {
        case markdown
        case plain
    }

    let title: String
    let color: Color
    let headerStyle: HeaderStyle
    let info: TerminalSectionInfo?
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        color: Color,
        headerStyle: HeaderStyle = .markdown,
        info: TerminalSectionInfo? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.color = color
        self.headerStyle = headerStyle
        self.info = info
        self.content = content
    }
    
    var body: some View {
        MinitiInsightSection(title: title, color: color, style: headerStyle == .markdown ? .markdownCard : .plainCard) {
            if let info { TerminalSectionInfoButton(info: info, accent: color) }
        } content: {
            content()
        }
    }
}

struct TerminalSectionInfo {
    let title: String
    let summary: String
    let guidance: [String]
    var settingsNote: String? = nil
}

struct TerminalSectionInfoButton: View {
    let info: TerminalSectionInfo
    let accent: Color

    @State private var showInfo = false
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        Button {
            showInfo.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent.opacity(0.75))
                .padding(2)
                .minitiMinimumControlTarget()
        }
        .buttonStyle(.plain)
        .help("How to read this metric")
        .accessibilityLabel("About \(info.title.lowercased())")
        #if os(iOS)
        .fullScreenCover(isPresented: $showInfo) {
            ZStack {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        showInfo = false
                    }

                TerminalSectionInfoOverlayCard_iOS(info: info, accent: accent) {
                    showInfo = false
                }
                .padding(.horizontal, 20)
            }
            .background(Color.clear)
        }
        #else
        .popover(isPresented: $showInfo, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text(info.title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(hex: "E6EDF3"))
                Text(info.summary)
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(ColorPalette.Text.muted)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(info.guidance, id: \.self) { line in
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(accent.opacity(0.8))
                                .frame(width: 5, height: 5)
                                .padding(.top, 4)
                            Text(line)
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .foregroundStyle(ColorPalette.Text.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let note = info.settingsNote {
                    Divider()
                        .background(Color(hex: "30363D"))
                    Button {
                        showInfo = false
                        openSettings()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 9))
                            Text(note)
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(accent.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            .frame(width: 300, alignment: .leading)
            .background(Color(hex: "0F0F11"))
        }
        #endif
    }
}

#if os(iOS)
private struct TerminalSectionInfoOverlayCard_iOS: View {
    let info: TerminalSectionInfo
    let accent: Color
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text(info.title)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(hex: "E6EDF3"))
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ColorPalette.Text.muted)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(0.06))
                        )
                        .minitiMinimumControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close metric help")
            }

            Text(info.summary)
                .font(.system(size: 12, weight: .regular, design: .rounded))
                .foregroundStyle(ColorPalette.Text.muted)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 7) {
                ForEach(info.guidance, id: \.self) { line in
                    HStack(alignment: .top, spacing: 7) {
                        Circle()
                            .fill(accent.opacity(0.85))
                            .frame(width: 6, height: 6)
                            .padding(.top, 5)
                        Text(line)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(ColorPalette.Text.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let note = info.settingsNote {
                Divider()
                    .background(Color(hex: "30363D"))
                HStack(spacing: 5) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 10))
                    Text(note)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(accent.opacity(0.85))
            }
        }
        .padding(16)
        .frame(maxWidth: 340, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(hex: "0F0F11"))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(accent.opacity(0.28), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.4), radius: 20, x: 0, y: 10)
        )
        .onTapGesture {
            // Prevent backdrop tap gesture from triggering when tapping inside the card.
        }
    }
}
#endif

extension TerminalSectionInfo {
    static let fillers = TerminalSectionInfo(
        title: "Fillers",
        summary: "Lower is usually better. This counts detected fillers like um, uh, like, and similar verbal placeholders. Speech recognition misses some hesitations, so treat the number as a floor, not an exact count.",
        guidance: [
            "Rough coaching range: under 1-3 fillers/min is usually solid.",
            "3-6/min is common in casual conversation or when thinking live.",
            "6+/min can make delivery feel less confident or less crisp.",
            "Context matters: brainstorming and interviews usually spike filler usage."
        ],
        settingsNote: "You can add or edit your own filler words in Settings → Transcription."
    )
    
    static let talkRatio = TerminalSectionInfo(
        title: "Talk Ratio",
        summary: "There is no single best number. Good ratio depends on your role in the conversation.",
        guidance: [
            "Presenter/demo: you may be 60-90% and that can be correct.",
            "Interview or discovery call: balanced turns (roughly 40-60%) often feels stronger.",
            "Coaching/support roles usually improve when the other person talks more.",
            "Watch sudden extremes: very high ratio can mean not leaving space."
        ]
    )
    
    static let pace = TerminalSectionInfo(
        title: "Pace",
        summary: "Words spoken per minute. Faster is not always better; clarity usually drops when pace gets too high.",
        guidance: [
            "Common clear speaking range: ~120-170 wpm.",
            "Energetic but still understandable often lands around 150-190 wpm.",
            "Above ~200 wpm can feel rushed unless the audience is highly familiar.",
            "Below ~100 wpm can work for emphasis, but may feel slow if sustained."
        ]
    )
    
    static let longestMonologue = TerminalSectionInfo(
        title: "Longest Monologue",
        summary: "Tracks the longest uninterrupted stretch by word count. Lower is usually better in back-and-forth conversations.",
        guidance: [
            "Shorter monologues usually create more room for engagement.",
            "Long stretches are fine in demos or explanations when the listener expects it.",
            "If this keeps growing in meetings, pause and check for questions.",
            "Compare to your own baseline by meeting type, not a single fixed target."
        ]
    )
    
    static let questionsAsked = TerminalSectionInfo(
        title: "Questions Asked",
        summary: "This is directional, not a quality score. More questions can improve engagement, but only in the right context.",
        guidance: [
            "Discovery, coaching, and interviews usually benefit from more questions.",
            "Status updates and presentations may be strong even with few or no questions.",
            "Use this with talk ratio: low questions + high talk ratio can signal one-way delivery.",
            "Quality matters more than raw count."
        ]
    )
    
    static let clarity = TerminalSectionInfo(
        title: "Clarity (avg words/turn)",
        summary: "This metric is average words per speaking turn. Lower usually means shorter turns, which often feels easier to follow.",
        guidance: [
            "Lower is usually better for conversational clarity, but too low can sound choppy.",
            "Rough guide: ~5-15 words/turn often feels concise in discussion.",
            "15-25 can be fine for explanations; 25+ may feel dense if repeated.",
            "Do not compare across formats (presentation vs interview) without context."
        ]
    )
}

// MARK: - Training Main View (Sidebar)

enum CoachingOverviewTab: String, CaseIterable {
    case focus
    case stats
    case history

    var accessibilityHint: String {
        switch self {
        case .focus:
            return "Shows your next-meeting focus, strengths, trends, and examples"
        case .stats:
            return "Shows overall, recent, and latest coaching metrics"
        case .history:
            return "Shows coaching metrics for each meeting"
        }
    }
}

/// On-disk cache of computed Coaching rows, keyed by meeting and invalidated by the same
/// signature the store already uses (transcript revision, speakers, fillers and so on).
enum CoachingRowCache {
    struct Entry: Codable, Sendable {
        let signature: String
        let row: TrainingRow?
    }
    private struct File: Codable { var version = 1; var build: String; var entries: [String: Entry] }

    /// Any app update recomputes once, so analysis changes never leave stale rows behind.
    static var currentBuild: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0" }

    static var defaultURL: URL? {
        URL.applicationSupportDirectory.appendingPathComponent("Miniti/Coaching/rows-v1.json")
    }

    static func load(from url: URL, build: String = currentBuild) -> [UUID: Entry]? {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.version == 1, file.build == build else { return nil }
        // A damaged file with duplicate keys must not trap at launch.
        return Dictionary(file.entries.compactMap { key, entry in UUID(uuidString: key).map { ($0, entry) } },
                          uniquingKeysWith: { first, _ in first })
    }

    static func save(_ entries: [UUID: Entry], to url: URL, build: String = currentBuild) {
        let file = File(build: build, entries: Dictionary(entries.map { ($0.key.uuidString, $0.value) }, uniquingKeysWith: { first, _ in first }))
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

private struct CoachingMeetingInput: Sendable {
    let id: UUID
    let startTime: Date
    let title: String
    let segments: [TrainingMetrics.Segment]
    var transcriptionMode: String? = nil
    let duration: TimeInterval
    let language: String
    let speakerNames: [String: String]
    /// Nil = implicit single-mic default; empty = several unmarked mic speakers.
    let selfSpeakerIDs: Set<Int>?
}

/// Keeps locally derived Coaching rows alive while users move between destinations.
/// The parent navigation view prewarms this store, and only meetings whose inputs
/// changed are recomputed. Existing rows stay visible while replacements are built.
@MainActor
final class CoachingOverviewStore: ObservableObject {
    @Published private(set) var rows: [TrainingRow] = []
    @Published private(set) var homeTotals = HomeStats.MeetingTotals(count: 0, minutes: 0, longestMinutes: 0)
    @Published private(set) var homeCoaching = HomeStats.fillerStats([])
    private var homeEligibleIDs: Set<UUID> = []
    @Published private(set) var isComputing = false

    private var rowsByMeetingID: [UUID: TrainingRow] = [:]
    private var completedSignatures: [UUID: String] = [:]
    /// Computed rows survive relaunch, so Coaching and the Home stats start complete and
    /// only new or edited meetings are analysed again. Local file, same data as the store.
    private let cacheURL: URL?
    private var cacheSaveTask: Task<Void, Never>?

    init(cacheURL: URL? = AppState.isRunningUnderXCTest || ScreenshotMode.isActive ? nil : CoachingRowCache.defaultURL) {
        self.cacheURL = cacheURL
        if let cacheURL, let cached = CoachingRowCache.load(from: cacheURL) {
            for (id, entry) in cached {
                completedSignatures[id] = entry.signature
                // Date labels follow the current time zone, not the one at compute time.
                if let row = entry.row { rowsByMeetingID[id] = row.withCurrentDateString() }
            }
        }
    }

    /// Test hook: waits until no refresh is running, following any replacement refresh.
    func settle() async {
        while let task = refreshTask { await task.value }
    }

    /// Meetings submitted for analysis since this store was created (tests use it to prove
    /// cache hits; it can only over-count).
    private(set) var analysedMeetingCount = 0
    /// True only while a large first count (more than one batch) is running, so Home can
    /// say it is still counting older meetings without flashing after one new recording.
    @Published private(set) var isBackfilling = false
    private var cacheSaveSequence = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration = 0

    private static func fillerSignature() -> String {
        TranscriptionLanguage.allCases.map { language in
            language.rawValue + ":" + TrainingFillerPreferences.currentFillers(for: language.rawValue).joined(separator: "\u{1F}")
        }.joined(separator: "\u{1D}")
    }

    static func signature(for meeting: Meeting, fillers: String? = nil) -> String? {
        guard let endTime = meeting.endTime,
              let duration = meeting.duration, duration > 5 else { return nil }
        let fillers = fillers ?? fillerSignature()
        // Bump the version when TrainingMetrics, CoachingExampleExtractor or row fields
        // change meaning. The on-disk cache is also discarded on every app build.
        return [
            "coaching-v6",
            meeting.id.uuidString,
            String(meeting.startTime.timeIntervalSinceReferenceDate),
            String(endTime.timeIntervalSinceReferenceDate),
            String(meeting.segments.count),
            String(meeting.transcriptRevision),
            meeting.displayTitle,
            meeting.language,
            meeting.transcriptionModeRaw ?? "",
            String(meeting.updatedAt?.timeIntervalSinceReferenceDate ?? 0),
            meeting.speakerNamesJSON ?? "",
            meeting.selfSpeakerIDsJSON ?? "",
            meeting.inferredEnvironmentRaw ?? "",
            fillers
        ].joined(separator: "\u{1E}")
    }

    func refreshIfNeeded(meetings input: [Meeting]) {
        var seen = Set<UUID>()
        let meetings = input.filter { seen.insert($0.id).inserted }
        let homeMeetings = HomeStats.eligibleMeetings(meetings)
        homeEligibleIDs = Set(homeMeetings.map(\.id))
        homeTotals = HomeStats.totalsForEligibleMeetings(homeMeetings)
        let eligibleIDs = Set(meetings.compactMap { meeting -> UUID? in
            guard meeting.endTime != nil,
                  let duration = meeting.duration,
                  duration > 5 else { return nil }
            return meeting.id
        })

        for id in Set(rowsByMeetingID.keys).subtracting(eligibleIDs) {
            rowsByMeetingID.removeValue(forKey: id)
        }
        let removed = Set(completedSignatures.keys).subtracting(eligibleIDs)
        for id in removed {
            completedSignatures.removeValue(forKey: id)
        }
        publishRows(in: meetings)
        // Deleted meetings leave the on-disk cache too.
        if !removed.isEmpty { scheduleCacheSave() }

        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask?.cancel()

        guard !eligibleIDs.isEmpty else {
            isComputing = false
            refreshTask = nil
            return
        }

        if rows.isEmpty && eligibleIDs.contains(where: { completedSignatures[$0] == nil }) {
            isComputing = true
        }

        refreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            await self.performRefresh(meetings: meetings, generation: generation)
        }
    }

    /// Meetings analysed at once. Transcript reading stays on the main actor (SwiftData);
    /// the analysis itself runs off it, several meetings in parallel.
    private static let batchSize = 4

    private func performRefresh(meetings: [Meeting], generation: Int) async {
        var pending: [(meeting: Meeting, signature: String)] = []
        let fillers = Self.fillerSignature()
        for (offset, meeting) in meetings.enumerated() {
            // Signatures read each meeting's segment count from SwiftData: stay responsive.
            if offset % 25 == 24 { await Task.yield() }
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            guard let signature = Self.signature(for: meeting, fillers: fillers),
                  completedSignatures[meeting.id] != signature else { continue }
            pending.append((meeting, signature))
        }
        if !pending.isEmpty { isComputing = true }
        isBackfilling = pending.count > Self.batchSize
        defer { if generation == refreshGeneration { isBackfilling = false } }

        var index = 0
        while index < pending.count {
            await Task.yield()
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            let batch = pending[index..<min(index + Self.batchSize, pending.count)]
            index += batch.count

            var inputs: [(UUID, String, CoachingMeetingInput?)] = []
            for item in batch {
                inputs.append((item.meeting.id, item.signature, Self.input(from: item.meeting)))
                await Task.yield()
                guard generation == refreshGeneration, !Task.isCancelled else { return }
            }
            analysedMeetingCount += inputs.count
            let computed = await withTaskGroup(of: (UUID, TrainingRow?).self) { group in
                for (id, _, input) in inputs {
                    guard let input else { continue }
                    // Background priority: a first-launch backfill must not compete with a
                    // recording start or on-device transcription.
                    group.addTask(priority: .utility) { (id, Self.computeRow(from: input)) }
                }
                var results: [UUID: TrainingRow?] = [:]
                for await (id, row) in group { results[id] = row }
                return results
            }
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            for (id, signature, _) in inputs {
                if let row = computed[id] ?? nil {
                    rowsByMeetingID[id] = row
                } else {
                    rowsByMeetingID.removeValue(forKey: id)
                }
                completedSignatures[id] = signature
            }
            publishRows(in: meetings)
        }

        finishRefresh(generation: generation)
        if !pending.isEmpty { scheduleCacheSave() }
    }

    private func scheduleCacheSave() {
        guard let cacheURL else { return }
        var entries: [UUID: CoachingRowCache.Entry] = [:]
        for (id, signature) in completedSignatures {
            entries[id] = CoachingRowCache.Entry(signature: signature, row: rowsByMeetingID[id])
        }
        // Saves run in order, so an older snapshot can never land after a newer one, and a
        // queued save that a newer one has superseded skips its write.
        cacheSaveSequence += 1
        let sequence = cacheSaveSequence
        let previous = cacheSaveTask
        cacheSaveTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            let isLatest = await MainActor.run { () -> Bool in
                guard let self else { return true }
                return self.cacheSaveSequence == sequence
            }
            guard isLatest else { return }
            CoachingRowCache.save(entries, to: cacheURL)
        }
    }

    private func finishRefresh(generation: Int) {
        guard generation == refreshGeneration else { return }
        refreshTask = nil
        isComputing = false
    }

    private func publishRows(in meetings: [Meeting]) {
        var seen = Set<UUID>()
        rows = meetings.compactMap { meeting in
            guard seen.insert(meeting.id).inserted else { return nil }
            return rowsByMeetingID[meeting.id]
        }
        homeCoaching = HomeStats.fillerStats(rows.filter {
            homeEligibleIDs.contains($0.id) && completedSignatures[$0.id]?.hasPrefix("coaching-v6\u{1E}") == true
        })
    }

    private static func input(from meeting: Meeting) -> CoachingMeetingInput? {
        guard let duration = meeting.duration,
              meeting.endTime != nil,
              duration > 5 else { return nil }

        let segments = meeting.segments.map {
            TrainingMetrics.Segment(
                text: $0.text,
                speaker: $0.speaker,
                isFinal: $0.isFinal,
                timestamp: $0.timestamp,
                languageCodeRaw: $0.languageCodeRaw,
                languageEvidenceRaw: $0.languageEvidenceRaw
            )
        }
        guard !segments.isEmpty else { return nil }

        return CoachingMeetingInput(
            id: meeting.id,
            startTime: meeting.startTime,
            title: meeting.displayTitle,
            segments: segments,
            transcriptionMode: meeting.transcriptionModeRaw,
            duration: duration,
            language: meeting.language,
            speakerNames: meeting.speakerNames,
            selfSpeakerIDs: meeting.speakerLabelSelfIDs
        )
    }

    private nonisolated static func computeRow(from input: CoachingMeetingInput) -> TrainingRow? {
        guard !Task.isCancelled else { return nil }
        let metrics = TrainingMetrics.compute(
            from: input.segments,
            duration: input.duration,
            language: input.language,
            transcriptionMode: input.transcriptionMode,
            names: input.speakerNames,
            selfIDs: input.selfSpeakerIDs
        )
        guard !Task.isCancelled,
              let speaker = metrics.speakers.first(where: { $0.isLocalMic }) else { return nil }
        let topFiller = speaker.fillers.first?.word
        let hasOtherSpeaker = metrics.speakers.contains(where: { !$0.isLocalMic })
        let examples = CoachingExampleExtractor.examples(
            meetingID: input.id,
            meetingTitle: input.title,
            meetingDate: input.startTime,
            segments: input.segments,
            selfIDs: input.selfSpeakerIDs ?? [],
            detectedFillers: speaker.fillers.map(\.word),
            topFiller: topFiller,
            talkRatio: hasOtherSpeaker ? metrics.talkRatioYou : nil
        )
        return TrainingRow(
            id: input.id,
            date: input.startTime,
            dateString: TrainingRow.formatDate(input.startTime),
            title: input.title,
            fillers: speaker.fillersPerMinute,
            pace: speaker.wordsPerMinute,
            clarity: speaker.avgWordsPerTurn,
            questions: speaker.questionsAsked,
            durationMinutes: metrics.durationMinutes,
            talkRatio: hasOtherSpeaker ? metrics.talkRatioYou : nil,
            longestMonologue: speaker.longestMonologueWords,
            topFiller: topFiller,
            examples: examples,
            fillerCoverageComplete: speaker.hasCompleteFillerCoverage
        )
    }
}

struct TrainingMainView: View {
    let meetings: [Meeting]
    @ObservedObject var store: CoachingOverviewStore
    var onSelectMeeting: ((UUID) -> Void)? = nil
    @State private var sortColumn: TrainingSortColumn = .date
    @State private var sortAscending = false
    @State private var selectedTab: CoachingOverviewTab = ScreenshotMode.current?.coachingOverviewTab ?? .focus

    #if MINITI_TEST_HOST
    // Exercise the production history layout without timing synthetic tab input.
    init(meetings: [Meeting], store: CoachingOverviewStore,
         onSelectMeeting: ((UUID) -> Void)? = nil, initialTabForTesting: CoachingOverviewTab? = nil) {
        self.meetings = meetings
        self.store = store
        self.onSelectMeeting = onSelectMeeting
        _selectedTab = State(initialValue: initialTabForTesting ?? ScreenshotMode.current?.coachingOverviewTab ?? .focus)
    }
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("coaching")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(20), weight: .bold, design: .default))
                        .foregroundStyle(ColorPalette.Text.primary)
                    Text("personal coaching across your recent meetings")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(12), weight: .medium, design: .default))
                        .foregroundStyle(ColorPalette.Text.muted)
                }

                Text("Personal coaching covers \(store.rows.count) meetings with your speaker identified. If your voice is not identified in a phone or in-room recording, mark yourself in its transcript.")
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11)))
                    .foregroundStyle(ColorPalette.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                coachingTabs

                if store.isComputing && store.rows.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("computing metrics...")
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11), weight: .medium, design: .default))
                            .foregroundStyle(ColorPalette.Text.dim)
                    }
                    .padding(.vertical, 20)
                } else if !store.rows.isEmpty {
                    selectedTabContent
                } else if !store.isComputing {
                    Text("No personal coaching data yet. Coaching needs a finished meeting longer than 5 seconds, transcribed speech and your speaker identified.")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(12), weight: .medium, design: .default))
                        .foregroundStyle(ColorPalette.Text.dim)
                        .padding(.vertical, 20)
                }
            }
            #if os(iOS)
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            #else
            .padding(24)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ColorPalette.Background.primary)
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            store.refreshIfNeeded(meetings: meetings)
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            store.refreshIfNeeded(meetings: meetings)
        }
    }

    private var coachingTabs: some View {
        MinitiTabStripSurface {
            HStack(spacing: 0) {
                ForEach(CoachingOverviewTab.allCases, id: \.self) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        MinitiTabLabel(
                            title: tab.rawValue,
                            isSelected: isSelected,
                            fillsAvailableWidth: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("coaching.tab.\(tab.rawValue)")
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .accessibilityHint(tab.accessibilityHint)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: MinitiDesignSystem.CoachingLayout.compactColumnMaxWidth)
    }

    @ViewBuilder
    private var selectedTabContent: some View {
        switch selectedTab {
        case .focus:
            CoachingGuidanceView(rows: store.rows, onSelectMeeting: onSelectMeeting)
        case .stats:
            TrainingStatsOverview(rows: store.rows)
        case .history:
            #if os(iOS)
            ViewThatFits(in: .horizontal) {
                historyTable
                    .frame(minWidth: Self.minimumTableWidth, idealWidth: Self.minimumTableWidth,
                           maxWidth: .infinity, alignment: .leading)
                ScrollView(.horizontal) {
                    historyTable.frame(width: Self.minimumTableWidth)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("coaching.history.horizontal")
            }
            #else
            historyTable
            #endif
        }
    }

    private var historyTable: some View {
        VStack(alignment: .leading, spacing: 2) {
            trainingTableHeader
            ForEach(displayedRows) { row in
                trainingTableRow(row)
            }
        }
    }

    private var displayedRows: [TrainingRow] {
        store.rows.sorted { a, b in
            let result: Bool
            switch sortColumn {
            case .date: result = a.date < b.date
            case .name: result = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            case .fillers: result = a.fillers < b.fillers
            case .pace: result = a.pace < b.pace
            case .clarity: result = a.clarity < b.clarity
            case .questions: result = a.questions < b.questions
            }
            return sortAscending ? result : !result
        }
    }

    #if os(iOS)
    private static let dateColumnWidth: CGFloat = 62
    private static let statColumnWidth = MinitiDesignSystem.Control.minimumIconHitSize
    // Keep the meeting heading and its selected-sort chevron on one line.
    private static let meetingColumnMinimumWidth: CGFloat = 70
    // Date gap, meeting inset and outer padding stay aligned with the data rows.
    private static let minimumTableWidth = dateColumnWidth + 4 + meetingColumnMinimumWidth + 4 * statColumnWidth + 16
    #else
    private static let dateColumnWidth: CGFloat = 80
    private static let statColumnWidth: CGFloat = 70
    #endif

    private var trainingTableHeader: some View {
        HStack(spacing: 0) {
            #if os(iOS)
            sortableHeader("date", unit: nil, column: .date, width: Self.dateColumnWidth, alignment: .leading)
                .padding(.trailing, 4)
            sortableHeader("meeting", unit: nil, column: .name, alignment: .leading)
                .padding(.leading, 2)
                .frame(minWidth: Self.meetingColumnMinimumWidth, maxWidth: .infinity, alignment: .leading)
            compactStatHeader("f", fullLabel: "fillers", column: .fillers, color: ColorPalette.Coaching.fillers, info: .fillers)
            compactStatHeader("p", fullLabel: "pace", column: .pace, color: ColorPalette.Coaching.pace, info: .pace)
            compactStatHeader("c", fullLabel: "clarity", column: .clarity, color: ColorPalette.Coaching.clarity, info: .clarity)
            compactStatHeader("q", fullLabel: "questions", column: .questions, color: ColorPalette.Coaching.questions, info: .questionsAsked)
            #else
            sortableHeader("date", unit: nil, column: .date, width: Self.dateColumnWidth, alignment: .leading)
            sortableHeader("meeting", unit: nil, column: .name, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            sortableHeader("fillers", unit: "f/min", column: .fillers, width: Self.statColumnWidth)
            sortableHeader("pace", unit: "w/min", column: .pace, width: Self.statColumnWidth)
            sortableHeader("clarity", unit: "w/turn", column: .clarity, width: Self.statColumnWidth)
            sortableHeader("questions", unit: "qs", column: .questions, width: Self.statColumnWidth)
            #endif
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ColorPalette.Background.secondary)
    }

    #if os(iOS)
    @State private var infoPopupColumn: TrainingSortColumn?

    private func compactStatHeader(_ letter: String, fullLabel: String, column: TrainingSortColumn, color: Color, info: TerminalSectionInfo) -> some View {
        Button {
            if sortColumn == column {
                sortAscending.toggle()
            } else {
                sortColumn = column
                sortAscending = true
            }
        } label: {
            HStack(spacing: 1) {
                Text(letter)
                    .font(.system(size: 12, weight: .bold, design: .default))
                    .foregroundStyle(sortColumn == column ? color : color.opacity(0.5))
                if sortColumn == column {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(color.opacity(0.7))
                }
            }
            .frame(width: Self.statColumnWidth)
            .minitiMinimumControlTarget()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("coaching.sort.\(column.rawValue)")
        .accessibilityLabel("Sort by \(fullLabel)")
        .accessibilityValue(sortColumn == column ? (sortAscending ? "Ascending" : "Descending") : "Not sorted")
        .accessibilityAddTraits(sortColumn == column ? .isSelected : [])
        .accessibilityHint("Metric help is available in Actions")
        .accessibilityAction(named: "About \(fullLabel)") { infoPopupColumn = column }
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
            infoPopupColumn = column
        })
        .fullScreenCover(isPresented: Binding(
            get: { infoPopupColumn == column },
            set: { if !$0 { infoPopupColumn = nil } }
        )) {
            ZStack {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture { infoPopupColumn = nil }
                TrainingColumnInfoCard(info: info, accent: color) { infoPopupColumn = nil }
                    .padding(.horizontal, 20)
            }
            .background(Color.clear)
        }
    }
    #endif

    private func sortableHeader(_ label: String, unit: String?, column: TrainingSortColumn, width: CGFloat? = nil, alignment: Alignment = .trailing) -> some View {
        Button {
            if sortColumn == column {
                sortAscending.toggle()
            } else {
                sortColumn = column
                sortAscending = column == .name || column == .date ? false : true
            }
        } label: {
            HStack(spacing: 3) {
                if alignment == .leading {
                    headerContent(label, unit: unit, column: column, alignment: .leading)
                    Spacer()
                } else {
                    Spacer()
                    headerContent(label, unit: unit, column: column, alignment: .trailing)
                }
            }
            .minitiMinimumControlTarget()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("coaching.sort.\(column.rawValue)")
        .accessibilityLabel("Sort by \(label)")
        .accessibilityValue(sortColumn == column ? (sortAscending ? "Ascending" : "Descending") : "Not sorted")
        .accessibilityAddTraits(sortColumn == column ? .isSelected : [])
        .frame(width: width, alignment: alignment)
    }

    private func headerContent(_ label: String, unit: String?, column: TrainingSortColumn, alignment: HorizontalAlignment) -> some View {
        #if os(iOS)
        let labelSize: CGFloat = 11
        let chevronSize: CGFloat = 8
        let unitSize: CGFloat = 9
        #else
        let labelSize = MinitiDesignSystem.CoachingTypography.size(9)
        let chevronSize = MinitiDesignSystem.CoachingTypography.size(7)
        let unitSize = MinitiDesignSystem.CoachingTypography.size(8)
        #endif

        return VStack(alignment: alignment, spacing: 1) {
            HStack(spacing: 2) {
                Text(label)
                    .font(.system(size: labelSize, weight: .semibold, design: .default))
                    .foregroundStyle(sortColumn == column ? ColorPalette.Text.secondary : ColorPalette.Text.dim)
                if sortColumn == column {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: chevronSize, weight: .bold))
                        .foregroundStyle(ColorPalette.Text.muted)
                }
            }
            if let unit {
                Text(unit)
                    .font(.system(size: unitSize, weight: .medium, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim.opacity(0.6))
            }
        }
    }

    @ViewBuilder
    private func trainingTableRow(_ row: TrainingRow) -> some View {
        if let onSelectMeeting {
            Button {
                onSelectMeeting(row.id)
            } label: {
                trainingTableRowContent(row)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(row.title)")
            .accessibilityHint("Opens this meeting and its coaching details")
        } else {
            trainingTableRowContent(row)
        }
    }

    private func trainingTableRowContent(_ row: TrainingRow) -> some View {
        HStack(spacing: 0) {
            #if os(iOS)
            Text(row.dateString)
                .font(.system(size: 12, weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .frame(width: Self.dateColumnWidth, alignment: .leading)
                .padding(.trailing, 4)

            Text(row.title)
                .font(.system(size: 12, weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.primary)
                .lineLimit(1)
                .padding(.leading, 2)
                .frame(minWidth: Self.meetingColumnMinimumWidth, maxWidth: .infinity, alignment: .leading)

            Text(row.fillerDisplay)
                .font(.system(size: 12, weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.fillers)
                .frame(width: Self.statColumnWidth, alignment: .center)

            Text("\(Int(row.pace))")
                .font(.system(size: 12, weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.pace)
                .frame(width: Self.statColumnWidth, alignment: .center)

            Text("\(Int(row.clarity))")
                .font(.system(size: 12, weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.clarity)
                .frame(width: Self.statColumnWidth, alignment: .center)

            Text("\(row.questions)")
                .font(.system(size: 12, weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.questions)
                .frame(width: Self.statColumnWidth, alignment: .center)
            #else
            Text(row.dateString)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .frame(width: Self.dateColumnWidth, alignment: .leading)

            Text(row.title)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11), weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(row.fillerDisplay)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.fillers)
                .frame(width: Self.statColumnWidth, alignment: .trailing)

            Text("\(Int(row.pace))")
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.pace)
                .frame(width: Self.statColumnWidth, alignment: .trailing)

            Text("\(Int(row.clarity))")
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.clarity)
                .frame(width: Self.statColumnWidth, alignment: .trailing)

            Text("\(row.questions)")
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .semibold, design: .default))
                .foregroundStyle(ColorPalette.Coaching.questions)
                .frame(width: Self.statColumnWidth, alignment: .trailing)
            #endif
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(ColorPalette.Background.secondary.opacity(0.55))
        )
    }

}

private enum TrainingSortColumn: String {
    case date, name, fillers, pace, clarity, questions
}

#if os(iOS)
private struct TrainingColumnInfoCard: View {
    let info: TerminalSectionInfo
    let accent: Color
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text(info.title)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(ColorPalette.Text.primary)
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ColorPalette.Text.primary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                        .minitiMinimumControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("coaching.help.close")
                .accessibilityLabel("Close metric help")
            }

            Text(info.summary)
                .font(.system(size: 12, weight: .regular, design: .rounded))
                .foregroundStyle(ColorPalette.Text.muted)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 7) {
                ForEach(info.guidance, id: \.self) { line in
                    HStack(alignment: .top, spacing: 7) {
                        Circle()
                            .fill(accent.opacity(0.85))
                            .frame(width: 6, height: 6)
                            .padding(.top, 5)
                        Text(line)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(ColorPalette.Text.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 340, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(ColorPalette.Background.primary)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(accent.opacity(0.26), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.28), radius: 20, x: 0, y: 10)
        )
        .onTapGesture {}
    }
}
#endif

/// All-time totals for the Mac Home stats panel: meetings recorded with miniti, their
/// time, the filler word that most often tops a meeting, and fillers per meeting.
/// Imports (for example Granola) are left out: miniti did not record them.
struct HomeStats: Equatable {
    let meetingCount: Int
    let recordedMinutes: Int
    let topFiller: String?
    let topFillerMeetings: Int
    let fillersPerMeeting: Int?

    struct MeetingTotals: Equatable { let count: Int; let minutes: Int; let longestMinutes: Int }
    struct FillerStats: Equatable {
        let topFiller: String?; let topFillerMeetings: Int; let perMeeting: Int?; let questionsAsked: Int
        let coveredMeetings: Int; let fillerMeetings: Int
        var topFillerDisplay: String {
            fillerMeetings == 0 ? "unavailable" : (topFiller.map { "“\($0)”" } ?? "none")
        }
    }

    static func eligibleMeetings(_ meetings: [Meeting]) -> [Meeting] {
        var seen = Set<UUID>()
        return meetings.filter { meeting in
            guard meeting.isMinitiRecording, meeting.endTime != nil,
                  let duration = meeting.duration, duration > 0 else { return false }
            return seen.insert(meeting.id).inserted
        }
    }

    static func meetingTotals(_ meetings: [Meeting]) -> MeetingTotals {
        totalsForEligibleMeetings(eligibleMeetings(meetings))
    }

    static func totalsForEligibleMeetings(_ meetings: [Meeting]) -> MeetingTotals {
        var count = 0
        var seconds: TimeInterval = 0
        var longest: TimeInterval = 0
        for meeting in meetings {
            guard let duration = meeting.duration, duration > 0 else { continue }
            count += 1
            seconds += duration
            longest = max(longest, duration)
        }
        return MeetingTotals(count: count, minutes: Int((seconds / 60).rounded()), longestMinutes: Int((longest / 60).rounded()))
    }

    static func fillerStats(_ rows: [TrainingRow]) -> FillerStats {
        var tally: [String: Int] = [:]
        var fillerTotal = 0.0
        var fillerMeetings = 0
        var questions = 0
        var seen = Set<UUID>()
        for row in rows where seen.insert(row.id).inserted {
            questions += row.questions
            if row.fillerCoverageComplete != false,
               let word = row.topFiller?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !word.isEmpty {
                tally[word, default: 0] += 1
            }
            if row.durationMinutes > 0, row.fillerCoverageComplete != false {
                fillerTotal += row.fillers * row.durationMinutes
                fillerMeetings += 1
            }
        }
        let top = tally.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }
        return FillerStats(topFiller: top?.key, topFillerMeetings: top?.value ?? 0,
                           perMeeting: fillerMeetings > 0 ? Int((fillerTotal / Double(fillerMeetings)).rounded()) : nil,
                           questionsAsked: questions, coveredMeetings: seen.count, fillerMeetings: fillerMeetings)
    }

    static func compute(meetings: [Meeting], rows: [TrainingRow]) -> HomeStats {
        let totals = meetingTotals(meetings)
        let eligibleIDs = Set(eligibleMeetings(meetings).map(\.id))
        let fillers = fillerStats(rows.filter { eligibleIDs.contains($0.id) })
        return HomeStats(meetingCount: totals.count, recordedMinutes: totals.minutes, topFiller: fillers.topFiller,
                         topFillerMeetings: fillers.topFillerMeetings, fillersPerMeeting: fillers.perMeeting)
    }

    static func formatMinutes(_ minutes: Int) -> String {
        if minutes < 1 { return "under 1 min" }
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// The same duration in words, for VoiceOver.
    static func spokenMinutes(_ minutes: Int) -> String {
        if minutes < 1 { return "under 1 minute" }
        let hours = minutes / 60, rest = minutes % 60
        let h = hours == 0 ? "" : "\(hours) hour\(hours == 1 ? "" : "s")"
        let m = rest == 0 ? "" : "\(rest) minute\(rest == 1 ? "" : "s")"
        return [h, m].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

extension TrainingRow {
    func withCurrentDateString() -> TrainingRow {
        TrainingRow(id: id, date: date, dateString: TrainingRow.formatDate(date), title: title, fillers: fillers, pace: pace,
                    clarity: clarity, questions: questions, durationMinutes: durationMinutes, talkRatio: talkRatio,
                    longestMonologue: longestMonologue, topFiller: topFiller, examples: examples, fillerCoverageComplete: fillerCoverageComplete)
    }
}

struct TrainingRow: Identifiable, Sendable, Codable {
    let id: UUID
    let date: Date
    let dateString: String
    let title: String
    let fillers: Double
    let pace: Double
    let clarity: Double
    let questions: Int
    let durationMinutes: Double
    let talkRatio: Double?
    let longestMonologue: Int
    let topFiller: String?
    let examples: [CoachingMetric: CoachingExample]
    var fillerCoverageComplete: Bool? = nil
    var comparableFillers: Double? { fillerCoverageComplete == false ? nil : fillers }
    var fillerDisplay: String { comparableFillers.map { String(format: "%.1f", $0) } ?? "—" }

    var coachingSnapshot: CoachingSnapshot {
        CoachingSnapshot(
            date: date,
            fillersPerMinute: fillers,
            wordsPerMinute: pace,
            avgWordsPerTurn: clarity,
            // Avoid turning one question in a very short test recording into an
            // extreme rate while retaining duration comparability for real calls.
            questionsPer30Minutes: Double(questions) / max(durationMinutes, 5) * 30,
            talkRatio: talkRatio,
            longestMonologueWords: Double(longestMonologue),
            topFiller: topFiller,
            examples: examples,
            fillerCoverageComplete: fillerCoverageComplete != false
        )
    }

    /// One formatter for every row (loading a large cache used to build one per meeting).
    private nonisolated(unsafe) static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yy-MM-dd"
        return formatter
    }()

    static func formatDate(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}

// MARK: - Personalized Coaching Guidance

private struct CoachingTrendWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct CoachingGuidanceView: View {
    let rows: [TrainingRow]
    let onSelectMeeting: ((UUID) -> Void)?
    /// Measured width for the trend area; two columns only once both cards keep 460pt.
    @State private var trendAreaWidth: CGFloat = 0

    private var report: CoachingReport? {
        CoachingAdvisor.analyze(rows.map(\.coachingSnapshot))
    }

    var body: some View {
        if let report {
            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.section) {
                coachingFocus(report)
                    .frame(maxWidth: MinitiDesignSystem.CoachingLayout.trendColumnMaxWidth, alignment: .leading)

                VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("your trends")
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(13), weight: .bold, design: .default))
                            .foregroundStyle(ColorPalette.Text.primary)
                        Spacer()
                        Text(baselineLabel(report.meetingCount))
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                            .foregroundStyle(ColorPalette.Text.meta)
                    }

                    #if os(macOS)
                    // Wide windows use exactly two columns so Coaching does not leave half
                    // the window empty (Charlie's 3.8.0 feedback). Otherwise one column at
                    // the 720pt reading width. The choice follows the measured width.
                    Group {
                        if trendAreaWidth >= 2 * MinitiDesignSystem.CoachingLayout.trendCardMinimumWidth + MinitiDesignSystem.Spacing.page {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: MinitiDesignSystem.Spacing.page, alignment: .top), count: 2),
                                alignment: .leading,
                                spacing: MinitiDesignSystem.Spacing.page
                            ) {
                                trendCards(report)
                            }
                        } else {
                            LazyVStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.page) {
                                trendCards(report)
                            }
                            .frame(maxWidth: MinitiDesignSystem.CoachingLayout.trendColumnMaxWidth, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(GeometryReader { proxy in
                        Color.clear.preference(key: CoachingTrendWidthKey.self, value: proxy.size.width)
                    })
                    .onPreferenceChange(CoachingTrendWidthKey.self) { width in
                        if abs(width - trendAreaWidth) >= 1 { trendAreaWidth = width }
                    }
                    #else
                    LazyVStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.page) {
                        trendCards(report)
                    }
                    #endif
                }
            }
            #if os(macOS)
            .frame(maxWidth: MinitiDesignSystem.CoachingLayout.wideTrendGridMaxWidth, alignment: .leading)
            #else
            .frame(maxWidth: MinitiDesignSystem.CoachingLayout.trendColumnMaxWidth, alignment: .leading)
            #endif
        }
    }

    @ViewBuilder
    private func trendCards(_ report: CoachingReport) -> some View {
        ForEach(report.summaries) { summary in
            CoachingTrendCard(
                summary: summary,
                onSelectMeeting: onSelectMeeting
            )
        }
    }

    private func coachingFocus(_ report: CoachingReport) -> some View {
        let focus = report.focus
        let accent = focus.metric.accent
        return MinitiCardSurface(
            style: .accented(accent),
            contentPadding: MinitiDesignSystem.Spacing.section
        ) {
            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.comfortable) {
                HStack(spacing: MinitiDesignSystem.Spacing.small) {
                    Image(systemName: focus.status == .strong ? "sparkles" : "scope")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11), weight: .semibold))
                    Text(focus.status == .strong ? "keep building" : "next meeting focus")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .bold, design: .default))
                }
                .foregroundStyle(accent)

                VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.small) {
                    Text(focus.headline)
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(17), weight: .bold, design: .default))
                        .foregroundStyle(ColorPalette.Text.primary)
                    Text(focus.observation)
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(12), weight: .regular, design: .default))
                        .foregroundStyle(ColorPalette.Text.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(alignment: .top, spacing: MinitiDesignSystem.Spacing.standard) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11), weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.top, 2)
                    Text(focus.tip)
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(12), weight: .medium, design: .default))
                        .foregroundStyle(ColorPalette.Text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(MinitiDesignSystem.Spacing.comfortable)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.control)
                        .fill(accent.opacity(0.08))
                )

                if !report.strengths.isEmpty {
                    HStack(alignment: .top, spacing: MinitiDesignSystem.Spacing.small) {
                        Text("working well")
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .bold, design: .default))
                            .foregroundStyle(ColorPalette.Status.success)
                        Text(report.strengths.map(\.headline).joined(separator: " • "))
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                            .foregroundStyle(ColorPalette.Text.meta)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func baselineLabel(_ count: Int) -> String {
        if count < 4 { return "building a baseline • \(count) meeting\(count == 1 ? "" : "s")" }
        return "recent vs previous • \(count) meetings"
    }
}

private struct CoachingTrendCard: View {
    let summary: CoachingMetricSummary
    let onSelectMeeting: ((UUID) -> Void)?

    private var accent: Color { summary.metric.accent }

    private var content: some View {
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.comfortable) {
            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.control) {
                HStack(spacing: MinitiDesignSystem.Spacing.small) {
                    Image(systemName: summary.metric.systemImage)
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(13), weight: .semibold))
                    Text(summary.metric.displayName)
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(13), weight: .bold, design: .default))
                    Spacer(minLength: MinitiDesignSystem.Spacing.small)
                    trendLabel
                }
                .foregroundStyle(accent)

                MinitiFadingDivider(accent: accent)
            }

            HStack(alignment: .firstTextBaseline, spacing: MinitiDesignSystem.Spacing.small) {
                Text(summary.recentValue)
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(14), weight: .semibold, design: .default))
                    .monospacedDigit()
                    .foregroundStyle(ColorPalette.Text.primary)
                if let previous = summary.previousValue {
                    Text("from \(previous)")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                        .monospacedDigit()
                        .foregroundStyle(ColorPalette.Text.meta)
                }
            }

            Text(summary.observation)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11), weight: .regular, design: .default))
                .foregroundStyle(ColorPalette.Text.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: MinitiDesignSystem.Spacing.small) {
                Text("try")
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(11), weight: .bold, design: .default))
                    .foregroundStyle(accent)
                Text(summary.tip)
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(12), weight: .semibold, design: .default))
                    .foregroundStyle(ColorPalette.Text.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let example = summary.example {
                CoachingExampleView(
                    example: example,
                    accent: accent,
                    onSelectMeeting: onSelectMeeting
                )
                .padding(.horizontal, MinitiDesignSystem.Spacing.standard)
                .padding(.vertical, MinitiDesignSystem.Spacing.small)
            }
        }
    }

    var body: some View {
        content
            .accessibilityElement(children: .contain)
    }

    private var trendLabel: some View {
        HStack(spacing: MinitiDesignSystem.Spacing.compact) {
            Image(systemName: summary.trend.systemImage)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(9), weight: .bold))
            Text(summary.trend.label)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(9), weight: .bold, design: .default))
        }
        .foregroundStyle(summary.trend.color)
    }
}

private struct CoachingExampleView: View {
    let example: CoachingExample
    let accent: Color
    let onSelectMeeting: ((UUID) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        if let onSelectMeeting {
            Button {
                onSelectMeeting(example.meetingID)
            } label: {
                exampleContent(isInteractive: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if reduceMotion {
                    isHovered = hovering
                } else {
                    withAnimation(.easeOut(duration: MinitiDesignSystem.Motion.hoverDuration)) {
                        isHovered = hovering
                    }
                }
            }
            .accessibilityLabel(
                "Example from \(example.meetingTitle), \(example.meetingDate.formatted(date: .abbreviated, time: .omitted)): \(example.excerpt)"
            )
            .accessibilityHint("Opens the source meeting")
        } else {
            exampleContent(isInteractive: false)
                .accessibilityElement(children: .combine)
        }
    }

    private func exampleContent(isInteractive: Bool) -> some View {
        MinitiCardSurface(
            style: .inset,
            contentPadding: MinitiDesignSystem.Spacing.comfortable
        ) {
            #if os(iOS)
            // Phone widths cannot fit a side column: a long meeting title took
            // its full line width first and left the quote a few letters wide.
            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.small) {
                quoteColumn
                sourceColumn
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            #else
            HStack(alignment: .top, spacing: MinitiDesignSystem.Spacing.standard) {
                quoteColumn
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Cap the source so long titles wrap instead of squeezing the quote.
                sourceColumn
                    .frame(maxWidth: Self.sourceColumnMaxWidth, alignment: .trailing)
            }
            #endif
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay {
            RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.card)
                .fill(isInteractive && isHovered ? accent.opacity(0.06) : Color.clear)
                .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.card)
                .stroke(
                    isInteractive && isHovered ? accent.opacity(0.42) : Color.clear,
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
        .shadow(
            color: isInteractive && isHovered ? accent.opacity(0.14) : Color.clear,
            radius: 10,
            y: 3
        )
    }

    #if !os(iOS)
    private static let sourceColumnMaxWidth: CGFloat = 200
    #endif

    private var quoteColumn: some View {
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.small) {
            HStack(spacing: MinitiDesignSystem.Spacing.small) {
                Image(systemName: "quote.opening")
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(9), weight: .bold))
                Text(example.label)
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(9), weight: .bold, design: .default))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(accent)

            Text("“\(example.excerpt)”")
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .regular, design: .default))
                .foregroundStyle(ColorPalette.Text.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sourceColumn: some View {
        VStack(alignment: .trailing, spacing: MinitiDesignSystem.Spacing.hairline) {
            Text(example.meetingTitle)
                .fontWeight(.semibold)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
            Text(example.meetingDate, format: .dateTime.day().month(.abbreviated).year())
        }
        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
        .foregroundStyle(ColorPalette.Text.meta)
    }
}

private extension CoachingMetric {
    var displayName: String {
        switch self {
        case .fillers: return "fillers"
        case .pace: return "pace"
        case .clarity: return "clarity"
        case .questions: return "questions"
        case .talkRatio: return "talk ratio"
        case .monologue: return "longest monologue"
        }
    }

    var systemImage: String {
        switch self {
        case .fillers: return "pause.fill"
        case .pace: return "speedometer"
        case .clarity: return "text.alignleft"
        case .questions: return "questionmark.bubble.fill"
        case .talkRatio: return "person.2.fill"
        case .monologue: return "quote.bubble.fill"
        }
    }

    var accent: Color {
        MinitiDesignSystem.ContentAccent.coachingMetric(self)
    }
}

private extension CoachingTrend {
    var label: String {
        switch self {
        case .improving: return "improving"
        case .steady: return "steady"
        case .needsAttention: return "watch"
        case .buildingBaseline: return "baseline"
        }
    }

    var systemImage: String {
        switch self {
        case .improving: return "arrow.down.right"
        case .steady: return "arrow.right"
        case .needsAttention: return "arrow.up.right"
        case .buildingBaseline: return "ellipsis"
        }
    }

    var color: Color {
        switch self {
        case .improving: return ColorPalette.Accent.green
        case .steady, .buildingBaseline: return ColorPalette.Text.meta
        case .needsAttention: return ColorPalette.Status.warning
        }
    }
}

// MARK: - Training Stats Overview (Home Screen)

struct TrainingStatsOverview: View {
    let rows: [TrainingRow]

    var body: some View {
        let sorted = rows.sorted { $0.date > $1.date }
        let recent = Array(sorted.prefix(5))
        if !recent.isEmpty {
            let last = recent[0]
            let avgPace = recent.map(\.pace).reduce(0, +) / Double(recent.count)
            let avgFillers = average(recent.compactMap(\.comparableFillers))
            let avgClarity = recent.map(\.clarity).reduce(0, +) / Double(recent.count)
            let avgQuestions = recent.map(\.coachingSnapshot.questionsPer30Minutes).reduce(0, +) / Double(recent.count)
            let avgTalkRatio = average(recent.compactMap(\.talkRatio))
            let avgLongestMonologue = Double(recent.map(\.longestMonologue).reduce(0, +)) / Double(recent.count)

            let allPace = sorted.isEmpty ? 0 : sorted.map(\.pace).reduce(0, +) / Double(sorted.count)
            let allFillers = average(sorted.compactMap(\.comparableFillers))
            let allClarity = sorted.isEmpty ? 0 : sorted.map(\.clarity).reduce(0, +) / Double(sorted.count)
            let allQuestions = sorted.isEmpty ? 0 : sorted.map(\.coachingSnapshot.questionsPer30Minutes).reduce(0, +) / Double(sorted.count)
            let allTalkRatio = average(sorted.compactMap(\.talkRatio))
            let allLongestMonologue = sorted.isEmpty ? 0 : Double(sorted.map(\.longestMonologue).reduce(0, +)) / Double(sorted.count)
            let fillersChart = Self.chartPoints(from: sorted) { $0.comparableFillers }
            let paceChart = Self.chartPoints(from: sorted) { $0.pace }
            let clarityChart = Self.chartPoints(from: sorted) { $0.clarity }
            let questionsChart = Self.chartPoints(from: sorted) { $0.coachingSnapshot.questionsPer30Minutes }
            let talkRatioChart = Self.chartPoints(from: sorted) { row in
                row.talkRatio.map { $0 * 100 }
            }
            let monologueChart = Self.chartPoints(from: sorted) { Double($0.longestMonologue) }

            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.comfortable) {
                VStack(spacing: 2) {
                    TrainingStatHeader(meetingCount: recent.count, allCount: sorted.count)

                    VStack(spacing: 0) {
                    TrainingStatRow(
                        label: "fillers",
                        allValue: allFillers.map { String(format: "%.1f", $0) } ?? "—",
                        avgValue: avgFillers.map { String(format: "%.1f", $0) } ?? "—",
                        lastValue: last.fillerDisplay,
                        unit: "/ min",
                        trend: trend(last: last.comparableFillers, avg: avgFillers),
                        comparisonTone: CoachingAdvisor.comparisonTone(for: .fillers, latest: last.comparableFillers, baseline: avgFillers),
                        color: ColorPalette.Coaching.fillers,
                        info: .fillers
                    )
                    TrainingStatRow(
                        label: "pace",
                        allValue: "\(Int(allPace))",
                        avgValue: "\(Int(avgPace))",
                        lastValue: "\(Int(last.pace))",
                        unit: "words / min",
                        trend: trend(last: last.pace, avg: avgPace),
                        comparisonTone: CoachingAdvisor.comparisonTone(for: .pace, latest: last.pace, baseline: avgPace),
                        color: ColorPalette.Coaching.pace,
                        info: .pace
                    )
                    TrainingStatRow(
                        label: "clarity",
                        allValue: "\(Int(allClarity))",
                        avgValue: "\(Int(avgClarity))",
                        lastValue: "\(Int(last.clarity))",
                        unit: "words / turn",
                        trend: trend(last: last.clarity, avg: avgClarity),
                        comparisonTone: CoachingAdvisor.comparisonTone(for: .clarity, latest: last.clarity, baseline: avgClarity),
                        color: ColorPalette.Coaching.clarity,
                        info: .clarity
                    )
                    TrainingStatRow(
                        label: "questions",
                        allValue: String(format: "%.0f", allQuestions),
                        avgValue: String(format: "%.0f", avgQuestions),
                        lastValue: String(format: "%.0f", last.coachingSnapshot.questionsPer30Minutes),
                        unit: "/ 30 min",
                        trend: trend(last: last.coachingSnapshot.questionsPer30Minutes, avg: avgQuestions),
                        comparisonTone: CoachingAdvisor.comparisonTone(for: .questions, latest: last.coachingSnapshot.questionsPer30Minutes, baseline: avgQuestions),
                        color: ColorPalette.Coaching.questions,
                        info: .questionsAsked
                    )
                    TrainingStatRow(
                        label: "talk ratio",
                        allValue: formatPercentageNumber(allTalkRatio),
                        avgValue: formatPercentageNumber(avgTalkRatio),
                        lastValue: formatPercentageNumber(last.talkRatio),
                        unit: "% you",
                        trend: trend(last: last.talkRatio, avg: avgTalkRatio),
                        comparisonTone: CoachingAdvisor.comparisonTone(for: .talkRatio, latest: last.talkRatio, baseline: avgTalkRatio),
                        color: ColorPalette.Coaching.talkRatio,
                        info: .talkRatio
                    )
                    TrainingStatRow(
                        label: "longest monologue",
                        allValue: "\(Int(allLongestMonologue.rounded()))",
                        avgValue: "\(Int(avgLongestMonologue.rounded()))",
                        lastValue: "\(last.longestMonologue)",
                        unit: "words",
                        trend: trend(last: Double(last.longestMonologue), avg: avgLongestMonologue),
                        comparisonTone: CoachingAdvisor.comparisonTone(for: .monologue, latest: Double(last.longestMonologue), baseline: avgLongestMonologue),
                        color: ColorPalette.Coaching.monologue,
                        info: .longestMonologue
                    )
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(hex: "0F0F11"))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color(hex: "1C1C1F"), lineWidth: 1)
                            )
                    )
                }

                VStack(spacing: MinitiDesignSystem.Spacing.comfortable) {
                    CoachingMetricChartCard(
                        label: "fillers",
                        unit: "/ min",
                        color: ColorPalette.Coaching.fillers,
                        points: fillersChart,
                        meetingCount: sorted.count
                    )
                    CoachingMetricChartCard(
                        label: "pace",
                        unit: "words / min",
                        color: ColorPalette.Coaching.pace,
                        points: paceChart,
                        meetingCount: sorted.count
                    )
                    CoachingMetricChartCard(
                        label: "clarity",
                        unit: "words / turn",
                        color: ColorPalette.Coaching.clarity,
                        points: clarityChart,
                        meetingCount: sorted.count
                    )
                    CoachingMetricChartCard(
                        label: "questions",
                        unit: "/ 30 min",
                        color: ColorPalette.Coaching.questions,
                        points: questionsChart,
                        meetingCount: sorted.count
                    )
                    CoachingMetricChartCard(
                        label: "talk ratio",
                        unit: "% you",
                        color: ColorPalette.Coaching.talkRatio,
                        points: talkRatioChart,
                        meetingCount: sorted.count
                    )
                    CoachingMetricChartCard(
                        label: "longest monologue",
                        unit: "words",
                        color: ColorPalette.Coaching.monologue,
                        points: monologueChart,
                        meetingCount: sorted.count
                    )
                }
            }
            .frame(maxWidth: MinitiDesignSystem.CoachingLayout.statsColumnMaxWidth)
        }
    }

    enum Trend {
        case up, down, same
    }

    private func average(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    static func chartPoints(
        from rows: [TrainingRow],
        value: (TrainingRow) -> Double?
    ) -> [CoachingChartPoint] {
        Array(rows.reversed()).enumerated().compactMap { index, row in
            guard let metricValue = value(row), metricValue.isFinite else { return nil }
            return CoachingChartPoint(
                id: row.id,
                meetingIndex: Double(index + 1),
                date: row.date,
                value: metricValue
            )
        }
    }

    static func chartAxisMeetingIndices(meetingCount: Int) -> [Double] {
        guard meetingCount > 0 else { return [] }
        if meetingCount <= 5 {
            return (1...meetingCount).map(Double.init)
        }

        let roughStep = Double(meetingCount - 1) / 5
        let magnitude = pow(10, floor(log10(roughStep)))
        let normalized = roughStep / magnitude
        let stepFactor: Double
        if normalized <= 1 {
            stepFactor = 1
        } else if normalized <= 2 {
            stepFactor = 2
        } else if normalized <= 5 {
            stepFactor = 5
        } else {
            stepFactor = 10
        }
        let step = max(1, Int((stepFactor * magnitude).rounded()))

        var indices = [1]
        indices.append(contentsOf: stride(from: step, through: meetingCount, by: step))
        if indices.last != meetingCount {
            indices.append(meetingCount)
        }
        return Array(Set(indices)).sorted().map(Double.init)
    }

    private func formatPercentageNumber(_ value: Double?) -> String {
        guard let value else { return "n/a" }
        return "\(Int((value * 100).rounded()))"
    }

    fileprivate func trend(last: Double?, avg: Double?) -> Trend {
        guard let last, let avg, avg > 0 else { return .same }
        let ratio = last / avg
        if ratio > 1.10 { return .up }
        if ratio < 0.90 { return .down }
        return .same
    }
}

struct CoachingChartPoint: Identifiable, Equatable {
    let id: UUID
    let meetingIndex: Double
    let date: Date
    let value: Double

    static func nearest(to index: Double?, in points: [CoachingChartPoint]) -> CoachingChartPoint? {
        guard let index, index.isFinite else { return nil }
        return points.min { abs($0.meetingIndex - index) < abs($1.meetingIndex - index) }
    }
}

private struct TrainingStatHeader: View {
    let meetingCount: Int
    let allCount: Int

    var body: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: TrainingStatRow.labelWidth, height: 1)

            Spacer(minLength: 4)

            Text("all \(allCount)")
                .font(.system(size: TrainingStatRow.headerFontSize, weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .frame(width: TrainingStatRow.colWidth)

            Spacer(minLength: 8)

            Text("last \(meetingCount)")
                .font(.system(size: TrainingStatRow.headerFontSize, weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .frame(width: TrainingStatRow.colWidth)

            Spacer(minLength: 8)

            Text("last 1")
                .font(.system(size: TrainingStatRow.headerFontSize, weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .frame(width: TrainingStatRow.colWidth)

            Color.clear
                .frame(width: 28, height: 1)
        }
        .padding(.horizontal, 12)
    }
}

struct TrainingStatRow: View {
    let label: String
    let allValue: String
    let avgValue: String
    let lastValue: String
    let unit: String
    let trend: TrainingStatsOverview.Trend
    let comparisonTone: CoachingComparisonTone
    let color: Color
    let info: TerminalSectionInfo

    private var trendIcon: String {
        switch trend {
        case .up: return "arrow.up.right"
        case .down: return "arrow.down.right"
        case .same: return "arrow.right"
        }
    }

    private var trendColor: Color {
        switch comparisonTone {
        case .positive: return ColorPalette.Status.success
        case .negative: return ColorPalette.Status.error
        case .neutral: return ColorPalette.Text.meta
        }
    }

    #if os(iOS)
    fileprivate static let labelWidth: CGFloat = 150
    fileprivate static let colWidth: CGFloat = 36
    fileprivate static let fontSize: CGFloat = 12
    fileprivate static let headerFontSize: CGFloat = 10
    #else
    fileprivate static let labelWidth: CGFloat = 220
    fileprivate static let colWidth: CGFloat = 96
    fileprivate static let fontSize = MinitiDesignSystem.CoachingTypography.size(10)
    fileprivate static let headerFontSize = MinitiDesignSystem.CoachingTypography.size(9)
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.small) {
            HStack(spacing: 0) {
                (
                    Text(label)
                        .font(.system(size: Self.fontSize, weight: .semibold, design: .default))
                        .foregroundColor(color)
                    + Text(" \(unit)")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                        .foregroundColor(ColorPalette.Text.meta)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .padding(.leading, MinitiDesignSystem.Spacing.control)
                .frame(width: Self.labelWidth, alignment: .leading)

                Spacer(minLength: 4)

                Text(allValue)
                    .accessibilityIdentifier("coaching.stats.all.\(label)")
                    .font(.system(size: Self.fontSize, weight: .medium, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .frame(width: Self.colWidth, alignment: .center)

                Spacer(minLength: 8)

                Text(avgValue)
                    .font(.system(size: Self.fontSize, weight: .medium, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                    .frame(width: Self.colWidth, alignment: .center)

                Spacer(minLength: 8)

                Text(lastValue)
                    .font(.system(size: Self.fontSize, weight: .semibold, design: .default))
                    .foregroundStyle(ColorPalette.Text.primary)
                    .frame(width: Self.colWidth, alignment: .center)

                Image(systemName: trendIcon)
                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(12), weight: .bold))
                    .foregroundStyle(trendColor)
                    .frame(width: 28)
            }

            Text(info.summary)
                .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                .foregroundStyle(ColorPalette.Text.dim)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, MinitiDesignSystem.Spacing.control)

        }
        .padding(.horizontal, 12)
        .padding(.vertical, MinitiDesignSystem.Spacing.control)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: 3)
                .padding(.vertical, MinitiDesignSystem.Spacing.control)
                .padding(.leading, 12)
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ColorPalette.Border.primary.opacity(0.7))
                .frame(height: 1)
                .padding(.horizontal, 12)
        }
    }
}

private struct CoachingMetricChartCard: View {
    let label: String
    let unit: String
    let color: Color
    let points: [CoachingChartPoint]
    let meetingCount: Int

    var body: some View {
        MinitiCardSurface(
            style: .standard,
            contentPadding: MinitiDesignSystem.Spacing.control
        ) {
            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard) {
                (
                    Text(label)
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .semibold, design: .default))
                        .foregroundColor(color)
                    + Text(" \(unit)")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium, design: .default))
                        .foregroundColor(ColorPalette.Text.meta)
                )
                .lineLimit(1)
                .minimumScaleFactor(0.82)

                CoachingMetricLineChart(
                    points: points,
                    meetingCount: meetingCount,
                    color: color,
                    metricLabel: label,
                    unit: unit
                )
            }
        }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: 3)
                .padding(.vertical, MinitiDesignSystem.Spacing.control)
        }
    }
}

private struct CoachingMetricLineChart: View {
    let points: [CoachingChartPoint]
    let meetingCount: Int
    let color: Color
    let metricLabel: String
    let unit: String

    #if os(macOS)
    @State private var selectedIndex: Double?
    private var selectedPoint: CoachingChartPoint? { CoachingChartPoint.nearest(to: selectedIndex, in: points) }
    #endif

    private var valueDomain: ClosedRange<Double> {
        guard let minimum = points.map(\.value).min(),
              let maximum = points.map(\.value).max() else { return 0...1 }
        let spread = maximum - minimum
        let scale = max(abs(maximum), 1)
        let padding = max(spread * 0.16, scale * 0.08)
        return max(0, minimum - padding)...(maximum + padding)
    }

    private var latestPoint: CoachingChartPoint? {
        points.last
    }

    private var meetingDomain: ClosedRange<Double> {
        0.5...(Double(max(meetingCount, 1)) + 0.5)
    }

    private var xAxisIndices: [Double] {
        TrainingStatsOverview.chartAxisMeetingIndices(meetingCount: meetingCount)
    }

    var body: some View {
        Group {
            if points.isEmpty {
                RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.control)
                    .fill(ColorPalette.Background.primary.opacity(0.35))
                    .overlay {
                        Text("not enough meeting history yet")
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(9), weight: .medium, design: .default))
                            .foregroundStyle(ColorPalette.Text.meta)
                    }
            } else {
                Chart {
                    ForEach(points) { point in
                        AreaMark(
                            x: .value("Meeting", point.meetingIndex),
                            yStart: .value("Chart baseline", valueDomain.lowerBound),
                            yEnd: .value(metricLabel, point.value)
                        )
                        .interpolationMethod(.monotone)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [color.opacity(0.20), color.opacity(0.01)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        LineMark(
                            x: .value("Meeting", point.meetingIndex),
                            y: .value(metricLabel, point.value)
                        )
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(color)
                    }

                    #if os(macOS)
                    if let selectedPoint {
                        RuleMark(x: .value("Selected meeting", selectedPoint.meetingIndex))
                            .foregroundStyle(ColorPalette.Text.secondary)
                        PointMark(x: .value("Meeting", selectedPoint.meetingIndex), y: .value(metricLabel, selectedPoint.value))
                            .symbolSize(60)
                            .foregroundStyle(color)
                    }
                    #endif
                    if let latestPoint {
                        PointMark(
                            x: .value("Latest meeting", latestPoint.meetingIndex),
                            y: .value(metricLabel, latestPoint.value)
                        )
                        .symbolSize(46)
                        .foregroundStyle(ColorPalette.Background.panel)

                        PointMark(
                            x: .value("Latest meeting", latestPoint.meetingIndex),
                            y: .value(metricLabel, latestPoint.value)
                        )
                        .symbolSize(20)
                        .foregroundStyle(color)
                    }
                }
                #if os(macOS)
                .chartXSelection(value: $selectedIndex)
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        Color.clear.contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let position):
                                    guard let plotFrame = proxy.plotFrame else { return }
                                    let frame = geometry[plotFrame]
                                    selectedIndex = frame.contains(position) ? proxy.value(atX: position.x - frame.minX, as: Double.self) : nil
                                case .ended: selectedIndex = nil
                                }
                            }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let selectedPoint {
                        Text("\(selectedPoint.date.formatted(date: .abbreviated, time: .omitted)): \(axisLabel(selectedPoint.value)) \(unit)")
                            .font(.system(size: MinitiDesignSystem.CoachingTypography.size(10), weight: .medium))
                            .foregroundStyle(ColorPalette.Text.primary)
                            .padding(MinitiDesignSystem.Spacing.small)
                            .background(ColorPalette.Background.panel, in: RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.control))
                            .padding(MinitiDesignSystem.Spacing.small)
                            .allowsHitTesting(false)
                    }
                }
                #endif
                .chartXScale(domain: meetingDomain)
                .chartYScale(domain: valueDomain)
                .chartXAxis {
                    AxisMarks(values: xAxisIndices) { value in
                        AxisTick(stroke: StrokeStyle(lineWidth: 1))
                            .foregroundStyle(ColorPalette.Border.light)
                        AxisValueLabel {
                            if let index = value.as(Double.self) {
                                Text("\(Int(index.rounded()))")
                                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(8), weight: .medium, design: .default))
                                    .foregroundStyle(ColorPalette.Text.meta)
                            }
                        }
                    }
                }
                .chartXAxisLabel(position: .bottom, alignment: .center) {
                    Text("meeting")
                        .font(.system(size: MinitiDesignSystem.CoachingTypography.size(8), weight: .semibold, design: .default))
                        .foregroundStyle(ColorPalette.Text.meta)
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [2, 4]))
                            .foregroundStyle(ColorPalette.Border.primary.opacity(0.75))
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text(axisLabel(number))
                                    .font(.system(size: MinitiDesignSystem.CoachingTypography.size(8), weight: .medium, design: .default))
                                    .foregroundStyle(ColorPalette.Text.meta)
                            }
                        }
                    }
                }
                .chartPlotStyle { plotArea in
                    plotArea
                        .background(ColorPalette.Background.primary.opacity(0.35))
                        .clipShape(RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.control))
                        .overlay {
                            RoundedRectangle(cornerRadius: MinitiDesignSystem.Radius.control)
                                .stroke(ColorPalette.Border.primary.opacity(0.7), lineWidth: 1)
                        }
                }
            }
        }
        .frame(height: MinitiDesignSystem.CoachingLayout.statsChartHeight)
        #if os(macOS)
        .onChange(of: points) { _, _ in selectedIndex = nil }
        .focusable()
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("coaching.chart.\(metricLabel)")
        .accessibilityLabel("\(metricLabel) history")
        .accessibilityValue(accessibilityValue)
        #if os(macOS)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            moveSelection(press.key == .leftArrow ? -1 : 1)
            return .handled
        }
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: moveSelection(1)
            case .decrement: moveSelection(-1)
            @unknown default: break
            }
        }
        #endif
    }

    #if os(macOS)
    private func moveSelection(_ direction: Int) {
        guard !points.isEmpty else { return }
        let current = selectedPoint.flatMap { selected in points.firstIndex { $0.id == selected.id } }
        let next = min(max((current ?? (direction > 0 ? -1 : points.count)) + direction, 0), points.count - 1)
        selectedIndex = points[next].meetingIndex
    }
    #endif

    private func axisLabel(_ value: Double) -> String {
        if value >= 10 || value.rounded() == value {
            return String(format: "%.0f", value)
        }
        return String(format: "%.1f", value)
    }

    private var accessibilityValue: String {
        #if os(macOS)
        let point = selectedPoint ?? latestPoint
        #else
        let point = latestPoint
        #endif
        guard let latestPoint = point else { return "Not enough meeting history yet" }
        let date = latestPoint.date.formatted(date: .abbreviated, time: .omitted)
        #if os(macOS)
        return "Meeting \(Int(latestPoint.meetingIndex)), \(axisLabel(latestPoint.value)) \(unit) on \(date), across \(points.count) meetings"
        #else
        return "Latest value \(axisLabel(latestPoint.value)) \(unit) on \(date), across \(points.count) meetings"
        #endif
    }
}

struct TerminalTag: View {
    let text: String
    
    var body: some View {
        Text("#\(text.lowercased().replacingOccurrences(of: "_", with: " "))")
            .font(.system(size: 11, weight: .medium, design: .default))
            .foregroundStyle(Color(hex: "A371F7"))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(hex: "A371F7").opacity(0.15))
            .cornerRadius(4)
    }
}

struct TerminalGeneratingView: View {
    @State private var dots = ""
    let timer = Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()
    
    var body: some View {
        VStack(spacing: 16) {
            Text("⟳")
                .font(.system(size: 32, weight: .light, design: .default))
                .foregroundStyle(Color(hex: "58A6FF"))
                .rotationEffect(.degrees(Double(dots.count) * 90))
                .animation(.linear(duration: 0.4), value: dots)
            
            Text("generating insights\(dots)")
                .font(.system(size: 13, weight: .medium, design: .default))
                .foregroundStyle(Color(hex: "8B949E"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onReceive(timer) { _ in
            if dots.count >= 3 {
                dots = ""
            } else {
                dots += "."
            }
        }
    }
}

struct TerminalNoInsightsView: View {
    @EnvironmentObject var appState: AppState
    
    private var hasTranscript: Bool {
        !appState.liveSegments.isEmpty
    }
    
    var body: some View {
        VStack(spacing: 16) {
            Text("◇")
                .font(.system(size: 40, weight: .ultraLight, design: .default))
                .foregroundStyle(Color(hex: "1C1C1F"))
            
            Text("no insights")
                .font(.system(size: 14, weight: .medium, design: .default))
                .foregroundStyle(Color(hex: "8B949E"))
            
            if hasTranscript {
                Text("$ generate --from=transcript")
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
                
                Button {
                    Task {
                        await appState.generateInsights()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("⚡")
                        Text("generate")
                            .font(.system(size: 12, weight: .semibold, design: .default))
                    }
                    .foregroundStyle(Color(hex: "58A6FF"))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color(hex: "58A6FF").opacity(0.15))
                    .cornerRadius(6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(hex: "58A6FF").opacity(0.3), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(appState.appMode == .byok && appState.openaiApiKey.isEmpty)
                .padding(.top, 8)

                if appState.appMode == .byok && appState.openaiApiKey.isEmpty {
                    HStack(spacing: 6) {
                        Text("⚠")
                            .foregroundStyle(Color(hex: "D29922"))
                        Text("openai api key not set")
                            .foregroundStyle(Color(hex: "D29922"))
                    }
                    .font(.system(size: 11, weight: .medium, design: .default))
                }
            } else {
                Text("record a session first")
                    .font(.system(size: 12, weight: .regular, design: .default))
                    .foregroundStyle(ColorPalette.Text.dim)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Flow Layout (keep for compatibility)

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = FlowResult(in: proposal.width ?? 0, subviews: subviews, spacing: spacing)
        return result.size
    }
    
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = FlowResult(in: bounds.width, subviews: subviews, spacing: spacing)
        for (index, position) in result.positions.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y), proposal: .unspecified)
        }
    }
    
    struct FlowResult {
        var positions: [CGPoint] = []
        var size: CGSize = .zero
        
        init(in maxWidth: CGFloat, subviews: Subviews, spacing: CGFloat) {
            var currentX: CGFloat = 0
            var currentY: CGFloat = 0
            var lineHeight: CGFloat = 0
            
            for subview in subviews {
                let size = subview.sizeThatFits(.unspecified)
                
                if currentX + size.width > maxWidth && currentX > 0 {
                    currentX = 0
                    currentY += lineHeight + spacing
                    lineHeight = 0
                }
                
                positions.append(CGPoint(x: currentX, y: currentY))
                lineHeight = max(lineHeight, size.height)
                currentX += size.width + spacing
                
                self.size.width = max(self.size.width, currentX)
            }
            
            self.size.height = currentY + lineHeight
        }
    }
}

// Legacy components kept for compatibility
struct InsightSection<Content: View>: View {
    let title: String
    let icon: String
    let color: Color
    @ViewBuilder let content: () -> Content
    
    var body: some View {
        TerminalSection(title: title.lowercased(), color: color, content: content)
    }
}

/// Standard insight lists share reading metrics and a single native selection
/// surface. Selection may span items; there is no task-completion state.
struct InsightList: View {
    @Environment(\.readingMetrics) private var readingMetrics
    let items: [String]
    var marker: SelectableAttributed.ListMarker = .literal("→")
    let markerColor: Color
    var textColor: Color = ColorPalette.Text.secondary

    var body: some View {
        SelectableTextView(SelectableAttributed.list(
            items: items, marker: marker, markerColor: markerColor,
            fontSize: readingMetrics.insightBodySize, textColor: textColor,
            lineSpacing: readingMetrics.insightLineSpacing
        ))
    }
}

struct TopicTag: View {
    let text: String
    var body: some View {
        TerminalTag(text: text)
    }
}

#Preview("With Insights") {
    let appState = AppState()
    let meeting = Meeting()
    meeting.summaryText = "The team discussed the upcoming API integration project. Key focus areas include authentication, rate limiting, and documentation."
    meeting.actionItems = [
        "Review API documentation by Friday",
        "Set up development environment",
        "Schedule follow-up with backend team"
    ]
    meeting.keyDecisions = [
        "Use OAuth 2.0 for authentication",
        "Implement rate limiting at 1000 req/min"
    ]
    meeting.topics = ["API Integration", "Auth", "Rate Limiting"]
    appState.currentMeeting = meeting
    
    return InsightsView()
        .environmentObject(appState)
        .frame(width: 700, height: 500)
}

#Preview("Empty") {
    InsightsView()
        .environmentObject(AppState())
        .frame(width: 700, height: 400)
}


/// Shared Home content; the navigation root supplies its existing Coaching store.
struct HomeStatsPanel: View {
    @ObservedObject var store: CoachingOverviewStore
    @State private var showsInfo = false
    @Environment(\.readingMetrics) private var readingMetrics

    var body: some View {
        let totals = store.homeTotals
        let coaching = store.homeCoaching
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.comfortable) {
            HStack(alignment: .firstTextBaseline) {
                Text("in your history")
                    .accessibilityIdentifier("home.stats.heading")
                    .font(.system(size: readingMetrics.dialogHeadingSize, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: MinitiDesignSystem.Spacing.standard)
                Button { showsInfo.toggle() } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: readingMetrics.dialogBodySize))
                        .foregroundStyle(ColorPalette.Text.secondary)
                        .minitiMinimumControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("About your stats")
                .accessibilityIdentifier("home.stats.info")
                .help("How your stats are counted")
                #if os(iOS)
                .minitiSheet(isPresented: $showsInfo) { statsInfo }
                #else
                .popover(isPresented: $showsInfo) { statsInfo.frame(width: 360) }
                #endif
            }
            if totals.count == 0 {
                Text("Finish a recording to see your stats here. Recordings from miniti on Mac, iPhone and Apple Watch count when they are in this device's history.")
                    .font(.system(size: readingMetrics.dialogBodySize))
                    .foregroundStyle(ColorPalette.Text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if store.isBackfilling {
                    Text("counting your meetings")
                        .font(.system(size: readingMetrics.dialogBodySize))
                        .foregroundStyle(ColorPalette.Text.secondary)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MinitiDesignSystem.Spacing.standard),
                                         count: readingMetrics.dialogBodySize >= 22 ? 1 : 2),
                          spacing: MinitiDesignSystem.Spacing.standard) {
                    tile("\(totals.count)", label: totals.count == 1 ? "meeting" : "meetings", icon: "calendar", accent: ColorPalette.Text.primary)
                    tile(HomeStats.formatMinutes(totals.minutes), spoken: HomeStats.spokenMinutes(totals.minutes), label: "recorded", icon: "clock", accent: ColorPalette.Accent.blue)
                    tile(coaching.topFillerDisplay,
                         label: coaching.topFiller == nil ? "top filler word" : "top filler in \(coaching.topFillerMeetings) meeting\(coaching.topFillerMeetings == 1 ? "" : "s")", icon: "quote.opening", accent: ColorPalette.Coaching.fillers)
                    tile(coaching.perMeeting.map(String.init) ?? "unavailable", label: "fillers per meeting", icon: "waveform", accent: ColorPalette.Coaching.fillers)
                    tile(coaching.coveredMeetings == 0 ? "unavailable" : String(coaching.questionsAsked), label: "questions you asked", icon: "questionmark.bubble", accent: ColorPalette.Coaching.questions)
                    tile(HomeStats.formatMinutes(totals.longestMinutes), spoken: HomeStats.spokenMinutes(totals.longestMinutes), label: "longest meeting", icon: "hourglass", accent: ColorPalette.Accent.purple)
                }
            }
        }
        .foregroundStyle(ColorPalette.Text.primary)
        .frame(maxWidth: MinitiDesignSystem.HomeSetup.maximumWidth, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.stats.panel")
    }

    private var statsInfo: some View {
        VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard) {
            HStack(alignment: .top) {
                Text("About your stats")
                    .font(.system(size: readingMetrics.dialogHeadingSize, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: MinitiDesignSystem.Spacing.standard)
                Button { showsInfo = false } label: {
                    Image(systemName: "xmark").minitiMinimumControlTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close stats explanation")
                .accessibilityIdentifier("home.stats.info.close")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.standard) {
                    Text("Personal stats cover \(store.homeCoaching.coveredMeetings) of \(store.homeTotals.count) meetings where your speaker is identified. Filler counts cover \(store.homeCoaching.fillerMeetings).")
                    Text("Personal metrics need transcribed speech in a meeting longer than 5 seconds. Mark yourself in a transcript to include your voice.")
                    Text("Top filler is the word most often top in a meeting.")
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            #if os(macOS)
            .frame(maxHeight: 450)
            .fixedSize(horizontal: false, vertical: true)
            #endif
        }
        .font(.system(size: readingMetrics.dialogBodySize))
        .foregroundStyle(ColorPalette.Text.primary)
        .padding(MinitiDesignSystem.Spacing.page)
    }

    private func tile(_ value: String, spoken: String? = nil, label: String, icon: String, accent: Color) -> some View {
        MinitiCardSurface(style: .inset, contentPadding: MinitiDesignSystem.Spacing.comfortable) {
            VStack(alignment: .leading, spacing: MinitiDesignSystem.Spacing.small) {
                Image(systemName: icon).foregroundStyle(accent).accessibilityHidden(true)
                Text(value).font(.system(size: readingMetrics.dialogHeadingSize, weight: .semibold)).monospacedDigit()
                Text(label).font(.system(size: readingMetrics.dialogBodySize)).foregroundStyle(ColorPalette.Text.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(spoken ?? value), \(label)")
    }
}
