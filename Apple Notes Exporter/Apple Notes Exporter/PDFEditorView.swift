//
//  PDFEditorView.swift
//  Apple Notes Exporter
//
//  Step-2 live PDF preview & inspector driven by PDFStylePreset,
//  semantic ComponentRules, and N-up PDF attachment settings.
//

import AppKit
import PDFKit
import SwiftUI
import WebKit

/// Full-window main workspace promoted from the former preview modal sheet.
struct PDFEditorWorkspace: View {
    @ObservedObject var exportViewModel: ExportViewModel
    @ObservedObject var presetStore: PDFPresetStore
    let selectedNotes: [NotesNote]
    let destinationLabel: String?
    var isSuspended: Bool = false
    var onChooseNotes: () -> Void
    var onChooseDestination: () -> Void
    var onShowAdvancedOptions: () -> Void
    var onShowLicensePermissions: () -> Void
    var onExport: () -> Void

    @State private var dummyPresented = true

    var body: some View {
        PDFEditorSheet(
            exportViewModel: exportViewModel,
            presetStore: presetStore,
            selectedNotes: selectedNotes,
            isPresented: $dummyPresented,
            onExport: onExport,
            isEmbeddedWorkspace: true,
            isSuspended: isSuspended,
            destinationLabel: destinationLabel,
            onChooseNotes: onChooseNotes,
            onChooseDestination: onChooseDestination,
            onShowAdvancedOptions: onShowAdvancedOptions,
            onShowLicensePermissions: onShowLicensePermissions
        )
    }
}

struct PDFEditorSheet: View {
    @ObservedObject var exportViewModel: ExportViewModel
    @ObservedObject var presetStore: PDFPresetStore
    let selectedNotes: [NotesNote]
    @Binding var isPresented: Bool
    var onExport: () -> Void
    var isEmbeddedWorkspace: Bool = false
    var isSuspended: Bool = false
    var destinationLabel: String? = nil
    var onChooseNotes: (() -> Void)? = nil
    var onChooseDestination: (() -> Void)? = nil
    var onShowAdvancedOptions: (() -> Void)? = nil
    var onShowLicensePermissions: (() -> Void)? = nil

    enum InspectorTab: String, CaseIterable, Identifiable {
        case preset = "Preset"
        case global = "Globale"
        case components = "Componenti"
        case attachments = "Allegati"

        var id: String { rawValue }
    }

    enum PreviewMode: String, CaseIterable, Identifiable {
        case live = "Rapida"
        case paginatedPDF = "PDF paginato"

        var id: String { rawValue }
    }

    @State private var previewMode: PreviewMode = .live
    @State private var showThumbnails: Bool = true
    @State private var currentPDFPage: Int = 1
    @State private var totalPDFPages: Int = 0
    @State private var currentLivePage: Int = 1
    @State private var totalLivePages: Int = 0
    @State private var selectedTab: InspectorTab = .global
    @State private var activeNoteIndex: Int = 0
    @State private var previewDocument: PDFDocument?
    @State private var liveBodyHTML: String = ""
    @State private var loadedLiveNoteID: String?
    @State private var liveCSS: String = ""
    @State private var rawHTMLByNoteID: [String: String] = [:]
    @State private var rawHTMLAttachmentKeyByNoteID: [String: String] = [:]
    @State private var lastClassifiedNoteID: String?
    @State private var lastClassifiedSignatures: [ComponentRule.StructuralSignature] = []
    @State private var previewError: String?
    @State private var isRenderingPreview: Bool = false
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration: Int = 0
    @State private var previewCache = PDFPreviewSessionCache(maxRenderedEntries: 10)
    @State private var newPresetName: String = ""
    @State private var showSavePresetPrompt: Bool = false
    @State private var selectedRuleID: UUID?

    private var activeNote: NotesNote? {
        guard !selectedNotes.isEmpty else { return nil }
        let safeIndex = min(max(0, activeNoteIndex), selectedNotes.count - 1)
        return selectedNotes[safeIndex]
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            HSplitView {
                previewPane
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                inspectorPane
                    .frame(minWidth: 340, idealWidth: 380, maxWidth: 440, maxHeight: .infinity)
            }
            Divider()
            footerBar
        }
        .frame(minWidth: 880, idealWidth: 1080, minHeight: 620, idealHeight: 720)
        .onAppear {
            if selectedRuleID == nil {
                selectedRuleID = presetStore.workingPreset.rules.first?.id
            }
        }
        .onDisappear {
            previewTask?.cancel()
            previewTask = nil
            previewCache.clear()
            exportViewModel.previewSessionCache = nil
            exportViewModel.skipPDFFileEmbeddingForPreview = false
        }
        .task(id: "\(isSuspended)|\(previewMode.rawValue)|\(activeNote?.id ?? "none")") {
            guard !isSuspended else {
                previewTask?.cancel()
                previewTask = nil
                return
            }
            schedulePreviewRender()
        }
        .onChange(of: presetStore.workingPreset) { _ in
            schedulePreviewRender()
        }
        .onChange(of: selectedNotes.map(\.id)) { _ in
            if activeNoteIndex >= selectedNotes.count {
                activeNoteIndex = max(0, selectedNotes.count - 1)
            }
            if !isSuspended {
                schedulePreviewRender()
            }
        }
        .sheet(isPresented: $showSavePresetPrompt) {
            saveNewPresetDialog
        }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        HStack(spacing: 12) {
            if isEmbeddedWorkspace, let onChooseNotes {
                Button(action: onChooseNotes) {
                    Label(
                        selectedNotes.count == 1 ? "1 nota" : "\(selectedNotes.count) note",
                        systemImage: "checklist"
                    )
                }
                .controlSize(.small)
            }

            if selectedNotes.count > 1 {
                HStack(spacing: 4) {
                    Button {
                        activeNoteIndex = max(0, activeNoteIndex - 1)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .disabled(activeNoteIndex == 0)

                    Text("\(activeNoteIndex + 1)/\(selectedNotes.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(minWidth: 34)

                    Button {
                        activeNoteIndex = min(selectedNotes.count - 1, activeNoteIndex + 1)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.borderless)
                    .disabled(activeNoteIndex >= selectedNotes.count - 1)
                }
            }

            if let note = activeNote, !note.title.isEmpty {
                Text(note.title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if presetStore.isDirty {
                Text("Modificato")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(SwiftUI.Color.orange.opacity(0.18))
                    .foregroundColor(.orange)
                    .clipShape(Capsule())
            }

            Spacer(minLength: 12)

            if (previewMode == .paginatedPDF && totalPDFPages > 0) || (previewMode == .live && totalLivePages > 0) {
                HStack(spacing: 6) {
                    Button {
                        showThumbnails.toggle()
                    } label: {
                        Image(systemName: "sidebar.left")
                    }
                    .buttonStyle(.borderless)
                    .help(showThumbnails ? "Nascondi miniature" : "Mostra miniature")
                    .foregroundColor(showThumbnails ? .accentColor : .secondary)

                    Text("Pag. \(previewMode == .live ? currentLivePage : currentPDFPage) di \(previewMode == .live ? totalLivePages : totalPDFPages)")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(SwiftUI.Color.secondary.opacity(0.12))
                        .cornerRadius(4)
                }
            }

            Picker("", selection: $previewMode) {
                ForEach(PreviewMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 196)

            if isEmbeddedWorkspace {
                Menu {
                    if let onShowAdvancedOptions {
                        Button("Opzioni avanzate…", action: onShowAdvancedOptions)
                    }
                    if let onShowLicensePermissions {
                        Divider()
                        Button("Permessi e licenza…", action: onShowLicensePermissions)
                    }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 24)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            if isEmbeddedWorkspace, let onChooseDestination {
                Button(action: onChooseDestination) {
                    Label(
                        destinationLabel ?? "Scegli cartella di destinazione…",
                        systemImage: destinationLabel == nil ? "folder.badge.plus" : "folder"
                    )
                }
                .controlSize(.regular)
            } else {
                Button("Chiudi") {
                    isPresented = false
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            Button {
                schedulePreviewRender()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Aggiorna anteprima")
            .disabled(activeNote == nil)

            Button {
                if !isEmbeddedWorkspace {
                    isPresented = false
                }
                onExport()
            } label: {
                Label(
                    selectedNotes.count == 1 ? "Esporta PDF" : "Esporta \(selectedNotes.count) PDF",
                    systemImage: "square.and.arrow.down"
                )
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(selectedNotes.isEmpty || (isEmbeddedWorkspace && destinationLabel == nil))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Preview Pane

    private var previewPane: some View {
        ZStack(alignment: .topTrailing) {
            if previewMode == .live {
                if loadedLiveNoteID != nil {
                    LiveHTMLPreviewRepresentable(
                        bodyHTML: liveBodyHTML,
                        css: liveCSS,
                        margins: presetStore.workingPreset.global.margins,
                        pageSize: presetStore.workingPreset.global.pageSize,
                        orientation: presetStore.workingPreset.global.orientation,
                        showThumbnails: showThumbnails,
                        onPageInfoChanged: { current, total in
                            currentLivePage = current
                            totalLivePages = total
                        },
                        onImageLayoutChanged: { change in
                            switch change {
                            case .resize(let indexKey, let widthPercent):
                                presetStore.workingPreset.imageWidthOverrides[indexKey] = widthPercent
                            case .alignment(let indexKey, let alignment):
                                presetStore.workingPreset.imageHorizontalOffsetOverrides.removeValue(forKey: indexKey)
                                presetStore.workingPreset.imageAlignmentOverrides[indexKey] = alignment
                            case .manualOffset(let indexKey, let widthPercent, let offsetPercent):
                                presetStore.workingPreset.imageAlignmentOverrides.removeValue(forKey: indexKey)
                                presetStore.workingPreset.imageWidthOverrides[indexKey] = widthPercent
                                presetStore.workingPreset.imageHorizontalOffsetOverrides[indexKey] = offsetPercent
                            case .reset(let indexKey):
                                presetStore.workingPreset.imageWidthOverrides.removeValue(forKey: indexKey)
                                presetStore.workingPreset.imageAlignmentOverrides.removeValue(forKey: indexKey)
                                presetStore.workingPreset.imageHorizontalOffsetOverrides.removeValue(forKey: indexKey)
                            }
                        }
                    )
                } else if let error = previewError {
                    previewErrorView(error)
                } else if isSuspended {
                    loadingView("In attesa della selezione note…")
                } else {
                    loadingView("Caricamento anteprima rapida…")
                }
            } else {
                if let document = previewDocument {
                    PDFKitPreviewWithThumbnailsRepresentable(
                        document: document,
                        showThumbnails: showThumbnails,
                        currentPage: $currentPDFPage,
                        totalPages: $totalPDFPages
                    )
                } else if let error = previewError {
                    previewErrorView(error)
                } else {
                    loadingView("Generazione PDF paginato…")
                }
            }

            if isRenderingPreview && (previewMode == .paginatedPDF ? previewDocument != nil : loadedLiveNoteID != nil) {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Aggiornamento anteprima…")
                        .font(.caption2.weight(.medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial)
                .cornerRadius(8)
                .padding(12)
                .allowsHitTesting(false)
            }
        }
        .background(SwiftUI.Color(nsColor: .windowBackgroundColor))
    }

    private func previewErrorView(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundColor(.orange)
            Text(message)
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadingView(_ text: String) -> some View {
        VStack(spacing: 8) {
            ProgressView()
            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Inspector Pane

    private var inspectorPane: some View {
        VStack(spacing: 0) {
            Picker("", selection: $selectedTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch selectedTab {
                    case .preset:
                        presetTabContent
                    case .global:
                        globalTabContent
                    case .components:
                        componentsTabContent
                    case .attachments:
                        attachmentsTabContent
                    }
                }
                .padding(14)
            }
        }
    }

    // MARK: - Tab: Preset

    private var presetTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preset attivo")
                .font(.subheadline.weight(.semibold))

            Picker("Preset", selection: Binding(
                get: { presetStore.selectedPresetID },
                set: { presetStore.applyPreset(id: $0) }
            )) {
                ForEach(presetStore.presets) { preset in
                    Text(preset.name).tag(preset.id)
                }
            }
            .labelsHidden()

            Text("Le modifiche eseguite nell'editor non vengono salvate automaticamente nel preset.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()

            Button {
                presetStore.updateSelectedPreset()
            } label: {
                Label("Aggiorna \"\(presetStore.selectedPreset.name)\"", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .disabled(!presetStore.isDirty)

            Button {
                newPresetName = ""
                showSavePresetPrompt = true
            } label: {
                Label("Salva come nuovo preset…", systemImage: "plus.square.on.square")
                    .frame(maxWidth: .infinity)
            }

            Button {
                presetStore.revertWorkingChanges()
            } label: {
                Label("Annulla modifiche non salvate", systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity)
            }
            .disabled(!presetStore.isDirty)

            if presetStore.selectedPresetID == PDFStylePreset.originalPresetID {
                Button("Ripristina preset Originale di fabbrica") {
                    presetStore.resetOriginalToFactory()
                }
                .font(.caption)
                .foregroundColor(.secondary)
            } else {
                Button(role: .destructive) {
                    presetStore.deletePreset(id: presetStore.selectedPresetID)
                } label: {
                    Label("Elimina preset selezionato", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    // MARK: - Tab: Global

    private var globalTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                Text("Pagina").font(.subheadline.weight(.semibold))
                Picker("Formato", selection: $presetStore.workingPreset.global.pageSize) {
                    ForEach(PDFConfiguration.PageSize.allCases, id: \.self) { size in
                        Text(size.rawValue).tag(size)
                    }
                }
                Picker("Orientamento", selection: $presetStore.workingPreset.global.orientation) {
                    ForEach(PDFPageOrientation.allCases) { orientation in
                        Text(orientation.displayName).tag(orientation)
                    }
                }
            }

            Divider()

            Group {
                Text("Tipografia base").font(.subheadline.weight(.semibold))
                Picker("Carattere", selection: $presetStore.workingPreset.global.fontFamily) {
                    ForEach(HTMLConfiguration.FontFamily.allCases, id: \.self) { family in
                        Text(family.rawValue).tag(family)
                    }
                }

                labeledSlider(
                    title: "Dimensione",
                    value: $presetStore.workingPreset.global.fontSizePt,
                    range: 8...22,
                    step: 0.5,
                    unit: "pt"
                )
                labeledSlider(
                    title: "Interlinea",
                    value: $presetStore.workingPreset.global.lineHeight,
                    range: 1.0...2.4,
                    step: 0.05,
                    unit: "×"
                )
                labeledSlider(
                    title: "Spaziatura paragrafo",
                    value: $presetStore.workingPreset.global.paragraphSpacingPt,
                    range: 0...28,
                    step: 1,
                    unit: "pt"
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text("Allineamento").font(.caption)
                    Picker("", selection: $presetStore.workingPreset.global.textAlignment) {
                        ForEach(PDFTextAlignment.allCases) { alignment in
                            Image(systemName: alignment.systemImage)
                                .help(alignment.displayName)
                                .tag(alignment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            Divider()

            Group {
                Text("Margini (pt)").font(.subheadline.weight(.semibold))
                HStack {
                    labeledStepper("Sopra", value: $presetStore.workingPreset.global.margins.topPt, range: 0...120)
                    labeledStepper("Sotto", value: $presetStore.workingPreset.global.margins.bottomPt, range: 0...120)
                }
                HStack {
                    labeledStepper("Sinistra", value: $presetStore.workingPreset.global.margins.leftPt, range: 0...120)
                    labeledStepper("Destra", value: $presetStore.workingPreset.global.margins.rightPt, range: 0...120)
                }
            }

            Divider()

            Group {
                Text("Immagini incorporate").font(.subheadline.weight(.semibold))
                labeledSlider(
                    title: "Larghezza massima",
                    value: $presetStore.workingPreset.global.maxImageWidthPercent,
                    range: 20...100,
                    step: 5,
                    unit: "%"
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text("Allineamento immagini").font(.caption)
                    Picker("", selection: $presetStore.workingPreset.global.imageAlignment) {
                        ForEach(PDFImageHorizontalAlignment.allCases) { alignment in
                            Image(systemName: alignment.systemImage)
                                .help(alignment.displayName)
                                .tag(alignment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                Text("In modalità Rapida clicca un'immagine per allinearla, spostarla orizzontalmente o ridimensionarla dall'angolo (doppio clic per ripristinare).")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !presetStore.workingPreset.customizedImageKeys.isEmpty {
                    Button {
                        presetStore.workingPreset.imageWidthOverrides.removeAll()
                        presetStore.workingPreset.imageAlignmentOverrides.removeAll()
                        presetStore.workingPreset.imageHorizontalOffsetOverrides.removeAll()
                    } label: {
                        Label(
                            "Ripristina immagini personalizzate (\(presetStore.workingPreset.customizedImageKeys.count))",
                            systemImage: "arrow.uturn.backward"
                        )
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Tab: Components

    private var componentsTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Regole componenti")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    addCustomRule()
                } label: {
                    Label("Aggiungi", systemImage: "plus")
                }
                .controlSize(.small)
            }

            ForEach($presetStore.workingPreset.rules) { $rule in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Toggle("", isOn: $rule.enabled)
                            .labelsHidden()
                        TextField("Nome componente", text: $rule.name)
                            .textFieldStyle(.plain)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button {
                            selectedRuleID = (selectedRuleID == rule.id) ? nil : rule.id
                        } label: {
                            Image(systemName: selectedRuleID == rule.id ? "chevron.up" : "chevron.down")
                        }
                        .buttonStyle(.borderless)
                    }

                    Text(rule.conditions.map(\.shortDescription).joined(separator: rule.matchMode == .all ? " · " : " oppure "))
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if selectedRuleID == rule.id {
                        Divider()
                        componentRuleEditor(rule: $rule)
                    }
                }
                .padding(8)
                .background(SwiftUI.Color(nsColor: .controlBackgroundColor))
                .cornerRadius(6)
            }
        }
    }

    @ViewBuilder
    private func componentRuleEditor(rule: Binding<ComponentRule>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Corrispondenza", selection: rule.matchMode) {
                ForEach(RuleMatchMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .controlSize(.small)

            // Conditions list + add menu
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Condizioni")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Menu {
                        ForEach(OriginalBlockType.allCases) { blockType in
                            Button("Tipo: \(blockType.displayName)") {
                                rule.wrappedValue.conditions.append(.originalBlockType(blockType))
                            }
                        }
                        Divider()
                        Button("Evidenziato (qualsiasi colore)") {
                            rule.wrappedValue.conditions.append(.hasHighlight(color: nil))
                        }
                        Button("Grassetto originale") {
                            rule.wrappedValue.conditions.append(.hasEmphasis(bold: true, italic: nil, underline: nil, strikethrough: nil))
                        }
                        Button("Corsivo originale") {
                            rule.wrappedValue.conditions.append(.hasEmphasis(bold: nil, italic: true, underline: nil, strikethrough: nil))
                        }
                        Button("Dimensione originale ≥ 14pt") {
                            rule.wrappedValue.conditions.append(.originalFontSize(min: 14, max: nil))
                        }
                        Divider()
                        Button("Inizia con prefisso/simboli…") {
                            rule.wrappedValue.conditions.append(.textPrefix(value: ">>", caseSensitive: false))
                        }
                        Button("Contiene testo…") {
                            rule.wrappedValue.conditions.append(.textContains(value: "NOTA", caseSensitive: false))
                        }
                        Button("Espressione regolare…") {
                            rule.wrappedValue.conditions.append(.regex(pattern: "^[0-9]+\\."))
                        }
                    } label: {
                        Label("Aggiungi condizione", systemImage: "plus.circle")
                            .font(.caption2)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                ForEach(Array(rule.wrappedValue.conditions.enumerated()), id: \.offset) { index, condition in
                    conditionRow(rule: rule, index: index, condition: condition)
                }
            }
            .padding(6)
            .background(SwiftUI.Color(nsColor: .textBackgroundColor).opacity(0.6))
            .cornerRadius(5)

            Divider()

            // Font family override
            HStack {
                Toggle("Carattere", isOn: Binding(
                    get: { rule.wrappedValue.style.fontFamily != nil },
                    set: { enabled in
                        rule.wrappedValue.style.fontFamily = enabled ? presetStore.workingPreset.global.fontFamily : nil
                    }
                ))
                .font(.caption)
                .controlSize(.small)
                Spacer()
                if rule.wrappedValue.style.fontFamily != nil {
                    Picker("", selection: Binding(
                        get: { rule.wrappedValue.style.fontFamily ?? presetStore.workingPreset.global.fontFamily },
                        set: { rule.wrappedValue.style.fontFamily = $0 }
                    )) {
                        ForEach(HTMLConfiguration.FontFamily.allCases, id: \.self) { family in
                            Text(family.rawValue).tag(family)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 140)
                } else {
                    Text("Eredita")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            // Style toggles (Bold / Italic / Underline)
            HStack(spacing: 8) {
                triStateToggle(title: "B", value: rule.style.isBold)
                triStateToggle(title: "I", value: rule.style.isItalic)
                triStateToggle(title: "U", value: rule.style.isUnderline)
                Spacer()
                TextField("#colore", text: Binding(
                    get: { rule.wrappedValue.style.textColorHex ?? "" },
                    set: { rule.wrappedValue.style.textColorHex = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 78)
                TextField("#sfondo", text: Binding(
                    get: { rule.wrappedValue.style.backgroundColorHex ?? "" },
                    set: { rule.wrappedValue.style.backgroundColorHex = $0.isEmpty ? nil : $0 }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 78)
            }

            HStack(spacing: 6) {
                Toggle("Allineamento", isOn: Binding(
                    get: { rule.wrappedValue.style.textAlignment != nil },
                    set: { enabled in
                        rule.wrappedValue.style.textAlignment = enabled ? presetStore.workingPreset.global.textAlignment : nil
                    }
                ))
                .font(.caption)
                .controlSize(.small)
                Spacer()
                if rule.wrappedValue.style.textAlignment != nil {
                    Picker("", selection: Binding(
                        get: { rule.wrappedValue.style.textAlignment ?? presetStore.workingPreset.global.textAlignment },
                        set: { rule.wrappedValue.style.textAlignment = $0 }
                    )) {
                        ForEach(PDFTextAlignment.allCases) { alignment in
                            Image(systemName: alignment.systemImage)
                                .help(alignment.displayName)
                                .tag(alignment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 150)
                } else {
                    Text("Eredita")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            optionalSliderRow(
                title: "Dimensione font",
                value: rule.style.fontSizePt,
                defaultValue: presetStore.workingPreset.global.fontSizePt,
                range: 8...36,
                step: 0.5,
                unit: "pt"
            )
            optionalSliderRow(
                title: "Interlinea",
                value: rule.style.lineHeight,
                defaultValue: presetStore.workingPreset.global.lineHeight,
                range: 1.0...2.6,
                step: 0.05,
                unit: "×"
            )
            optionalSliderRow(
                title: "Spazio sopra",
                value: rule.style.spaceBeforePt,
                defaultValue: 0,
                range: 0...48,
                step: 1,
                unit: "pt"
            )
            optionalSliderRow(
                title: "Spazio sotto",
                value: rule.style.spaceAfterPt,
                defaultValue: presetStore.workingPreset.global.paragraphSpacingPt,
                range: 0...48,
                step: 1,
                unit: "pt"
            )

            Toggle("Nuova pagina prima", isOn: rule.style.pageBreakBefore)
                .controlSize(.small)
            Toggle("Tieni con elemento successivo", isOn: rule.style.keepWithNext)
                .controlSize(.small)
            Toggle("Evita spezzamento interno", isOn: rule.style.avoidBreakInside)
                .controlSize(.small)

            HStack {
                Spacer()
                Button(role: .destructive) {
                    presetStore.workingPreset.rules.removeAll { $0.id == rule.wrappedValue.id }
                } label: {
                    Label("Rimuovi regola", systemImage: "trash")
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: - Tab: Attachments

    private var attachmentsTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Allegati PDF")
                .font(.subheadline.weight(.semibold))

            Picker("Visualizzazione", selection: $presetStore.workingPreset.attachments.mode) {
                ForEach(PDFAttachmentDisplayMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                attachmentModeDescription(
                    mode: .embedOnly,
                    title: "Solo file",
                    detail: "Nella nota compare solo una riga compatta col nome file. Il PDF originale resta incorporato nel documento finale (nessuna pagina aggiunta)."
                )
                attachmentModeDescription(
                    mode: .previewCardAndEmbed,
                    title: "Scheda con anteprima",
                    detail: "Nella nota compare una scheda con la miniatura della prima pagina del PDF. Il file originale resta incorporato (nessuna pagina aggiunta)."
                )
                attachmentModeDescription(
                    mode: .inlinePages,
                    title: "Pagine/slide inline (N-up)",
                    detail: "Le pagine del PDF allegato vengono inserite vettorialmente nella posizione dell'allegato tra i paragrafi (1, 2, 4 o 6 per foglio). Opzionalmente mantiene anche il file originale incorporato."
                )
            }
            .padding(10)
            .background(SwiftUI.Color(nsColor: .controlBackgroundColor))
            .cornerRadius(6)

            if presetStore.workingPreset.attachments.mode == .inlinePages {
                Picker("Pagine/slide per foglio", selection: $presetStore.workingPreset.attachments.pagesPerSheet) {
                    ForEach(PDFPagesPerSheet.allCases) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                Toggle("Mantieni anche il PDF originale incorporato", isOn: $presetStore.workingPreset.attachments.keepOriginalEmbedded)
            }

            if previewMode == .live && presetStore.workingPreset.attachments.mode == .inlinePages {
                Button {
                    previewMode = .paginatedPDF
                } label: {
                    Label("Vedi pagine N-up in PDF paginato", systemImage: "doc.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
            }
        }
    }

    private func attachmentModeDescription(mode: PDFAttachmentDisplayMode, title: String, detail: String) -> some View {
        let isActive = presetStore.workingPreset.attachments.mode == mode
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isActive ? SwiftUI.Color.accentColor : SwiftUI.Color.secondary.opacity(0.35))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.caption.weight(isActive ? .semibold : .regular))
                    .foregroundColor(isActive ? .primary : .secondary)
            }
            Text(detail)
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 12)
        }
    }

    // MARK: - Save New Preset Sheet

    private var saveNewPresetDialog: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Salva come nuovo preset")
                .font(.headline)
            TextField("Nome preset", text: $newPresetName)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Annulla") { showSavePresetPrompt = false }
                Button("Salva") {
                    presetStore.saveAsNewPreset(name: newPresetName)
                    showSavePresetPrompt = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    // MARK: - Helpers

    private func addCustomRule() {
        let nextPriority = (presetStore.workingPreset.rules.map(\.priority).max() ?? 0) + 10
        let rule = ComponentRule(
            name: "Nuova componente",
            priority: nextPriority,
            conditions: [.textPrefix(value: ">>", caseSensitive: false)],
            style: .empty
        )
        presetStore.workingPreset.rules.append(rule)
        selectedRuleID = rule.id
    }

    private func labeledSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        unit: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text("\(formatCSSNumber(value.wrappedValue))\(unit)")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private func labeledStepper(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title): \(formatCSSNumber(value.wrappedValue))").font(.caption2)
            Stepper("", value: value, in: range, step: 4)
                .labelsHidden()
        }
    }

    @ViewBuilder
    private func conditionRow(rule: Binding<ComponentRule>, index: Int, condition: RuleCondition) -> some View {
        HStack(spacing: 6) {
            switch condition {
            case .textPrefix(let value, let cs):
                Text("Prefisso:")
                    .font(.caption2)
                TextField("es. →★", text: Binding(
                    get: { value },
                    set: { newVal in
                        if index < rule.wrappedValue.conditions.count {
                            rule.wrappedValue.conditions[index] = .textPrefix(value: newVal, caseSensitive: cs)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.mini)
            case .textContains(let value, let cs):
                Text("Contiene:")
                    .font(.caption2)
                TextField("es. NOTA", text: Binding(
                    get: { value },
                    set: { newVal in
                        if index < rule.wrappedValue.conditions.count {
                            rule.wrappedValue.conditions[index] = .textContains(value: newVal, caseSensitive: cs)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.mini)
            case .regex(let pattern):
                Text("Regex:")
                    .font(.caption2)
                TextField("pattern", text: Binding(
                    get: { pattern },
                    set: { newVal in
                        if index < rule.wrappedValue.conditions.count {
                            rule.wrappedValue.conditions[index] = .regex(pattern: newVal)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.mini)
            default:
                Text(condition.shortDescription)
                    .font(.caption2)
                    .foregroundColor(.primary)
            }

            Spacer(minLength: 4)

            Button {
                if index < rule.wrappedValue.conditions.count {
                    rule.wrappedValue.conditions.remove(at: index)
                }
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
        }
    }

    private func triStateToggle(title: String, value: Binding<Bool?>) -> some View {
        Button {
            switch value.wrappedValue {
            case nil: value.wrappedValue = true
            case true?: value.wrappedValue = false
            case false?: value.wrappedValue = nil
            }
        } label: {
            Text(title)
                .font(.caption.weight(value.wrappedValue == true ? .bold : .regular))
                .frame(width: 24, height: 22)
                .background(
                    value.wrappedValue == true
                        ? SwiftUI.Color.accentColor.opacity(0.25)
                        : (value.wrappedValue == false ? SwiftUI.Color.red.opacity(0.15) : SwiftUI.Color.clear)
                )
                .cornerRadius(4)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func optionalSliderRow(
        title: String,
        value: Binding<Double?>,
        defaultValue: Double,
        range: ClosedRange<Double>,
        step: Double,
        unit: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Toggle(title, isOn: Binding(
                    get: { value.wrappedValue != nil },
                    set: { enabled in value.wrappedValue = enabled ? defaultValue : nil }
                ))
                .font(.caption)
                .controlSize(.small)
                Spacer()
                if let current = value.wrappedValue {
                    Text("\(formatCSSNumber(current))\(unit)")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                } else {
                    Text("Eredita")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            if let current = value.wrappedValue {
                Slider(
                    value: Binding(get: { current }, set: { value.wrappedValue = $0 }),
                    in: range,
                    step: step
                )
            }
        }
    }

    private func schedulePreviewRender() {
        previewTask?.cancel()
        previewTask = nil

        guard !isSuspended else { return }

        guard let note = activeNote else {
            previewDocument = nil
            isRenderingPreview = false
            return
        }

        previewGeneration += 1
        let currentGeneration = previewGeneration
        let preset = presetStore.workingPreset

        // FAST PATH: Synchronous <0.1ms CSS update when note HTML is cached and rules didn't change.
        // Never mutate `exportViewModel.configurations` during live tweaks (avoids cascading SwiftUI redraws & disk saves).
        if previewMode == .live {
            previewError = nil
            let currentAttachmentKey = "\(preset.attachments.mode.rawValue)|\(preset.attachments.pagesPerSheet.rawValue)"
            let attachmentModeChanged = (rawHTMLAttachmentKeyByNoteID[note.id] != currentAttachmentKey)
            let currentSignatures = preset.rules.map(\.structuralSignature)
            let rulesChanged = (lastClassifiedNoteID != note.id) || (lastClassifiedSignatures != currentSignatures) || attachmentModeChanged

            if !attachmentModeChanged, let cachedRaw = rawHTMLByNoteID[note.id] {
                if !rulesChanged {
                    liveCSS = PDFComponentClassifier.generateCSS(for: preset) + "\n" + ExportViewModel.pdfAttachmentCardCSS
                    loadedLiveNoteID = note.id
                    isRenderingPreview = false
                    return
                }

                let rules = preset.rules
                let cardCSS = ExportViewModel.pdfAttachmentCardCSS
                previewTask = Task {
                    let (body, css) = await Task.detached(priority: .userInitiated) {
                        (
                            PDFComponentClassifier.classifyHTML(cachedRaw, rules: rules),
                            PDFComponentClassifier.generateCSS(for: preset) + "\n" + cardCSS
                        )
                    }.value
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard self.previewGeneration == currentGeneration else { return }
                        self.liveBodyHTML = body
                        self.loadedLiveNoteID = note.id
                        self.liveCSS = css
                        self.lastClassifiedNoteID = note.id
                        self.lastClassifiedSignatures = currentSignatures
                        self.isRenderingPreview = false
                    }
                }
                return
            }

            isRenderingPreview = true
            exportViewModel.activePDFPreset = preset
            exportViewModel.previewSessionCache = previewCache
            previewTask = Task {
                do {
                    let raw = try await exportViewModel.generateLivePreviewBodyHTML(for: note)
                    guard !Task.isCancelled else { return }
                    let rules = preset.rules
                    let cardCSS = ExportViewModel.pdfAttachmentCardCSS
                    let (classified, css) = await Task.detached(priority: .userInitiated) {
                        (
                            PDFComponentClassifier.classifyHTML(raw, rules: rules),
                            PDFComponentClassifier.generateCSS(for: preset) + "\n" + cardCSS
                        )
                    }.value
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard self.previewGeneration == currentGeneration else { return }
                        self.rawHTMLByNoteID[note.id] = raw
                        self.rawHTMLAttachmentKeyByNoteID[note.id] = currentAttachmentKey
                        self.liveBodyHTML = classified
                        self.loadedLiveNoteID = note.id
                        self.liveCSS = css
                        self.lastClassifiedNoteID = note.id
                        self.lastClassifiedSignatures = currentSignatures
                        self.isRenderingPreview = false
                    }
                    } catch is CancellationError {
                    await MainActor.run {
                        if self.previewGeneration == currentGeneration {
                            self.isRenderingPreview = false
                        }
                    }
                    return
                } catch {
                    await MainActor.run {
                        guard self.previewGeneration == currentGeneration else { return }
                        self.previewError = error.localizedDescription
                        self.isRenderingPreview = false
                    }
                }
            }
            return
        }

        // Sync global settings back into the active PDF configuration only for paginated PDF rendering.
        exportViewModel.activePDFPreset = preset
        exportViewModel.previewSessionCache = previewCache
        exportViewModel.skipPDFFileEmbeddingForPreview = false
        exportViewModel.configurations.pdf.pageSize = preset.global.pageSize
        exportViewModel.configurations.pdf.htmlConfiguration.fontFamily = preset.global.fontFamily
        exportViewModel.configurations.pdf.htmlConfiguration.fontSizePoints = preset.global.fontSizePt
        exportViewModel.configurations.pdf.htmlConfiguration.marginSize = preset.global.margins.topPt
        exportViewModel.configurations.pdf.htmlConfiguration.marginUnit = .pt
        // Only show the compact first-page thumbnail card in previewCardAndEmbed mode;
        // embedOnly and inlinePages both keep the inline marker compact without duplicating a thumbnail.
        exportViewModel.configurations.pdf.attachmentMode = (preset.attachments.mode == .previewCardAndEmbed) ? .previewAndEmbed : .embedOnly

        // PAGINATED PDF PATH: Full WebKit print with clean preset CSS (no legacy !important conflicts)
        isRenderingPreview = true
        previewError = nil

        previewTask = Task {
            guard !Task.isCancelled else { return }

            do {
                let data = try await exportViewModel.generatePDFPreviewData(for: note)
                guard !Task.isCancelled else { return }
                guard let document = PDFDocument(data: data) else {
                    await MainActor.run {
                        guard self.previewGeneration == currentGeneration else { return }
                        self.previewError = "Il PDF di anteprima non è valido."
                        self.isRenderingPreview = false
                    }
                    return
                }
                await MainActor.run {
                    guard self.previewGeneration == currentGeneration else { return }
                    self.previewDocument = document
                    self.totalPDFPages = document.pageCount
                    self.currentPDFPage = min(max(1, self.currentPDFPage), max(1, document.pageCount))
                    self.isRenderingPreview = false
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard self.previewGeneration == currentGeneration else { return }
                    self.previewError = error.localizedDescription
                    self.isRenderingPreview = false
                }
            }
        }
    }
}

private struct PDFKitPreviewWithThumbnailsRepresentable: NSViewRepresentable {
    let document: PDFDocument
    let showThumbnails: Bool
    @Binding var currentPage: Int
    @Binding var totalPages: Int

    final class Coordinator: NSObject {
        weak var pdfView: PDFView?
        var parent: PDFKitPreviewWithThumbnailsRepresentable
        var pageObserver: NSObjectProtocol?

        init(parent: PDFKitPreviewWithThumbnailsRepresentable) {
            self.parent = parent
        }

        deinit {
            if let pageObserver {
                NotificationCenter.default.removeObserver(pageObserver)
            }
        }

        func attachObserver(to pdfView: PDFView) {
            self.pdfView = pdfView
            if let pageObserver {
                NotificationCenter.default.removeObserver(pageObserver)
            }
            pageObserver = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self] _ in
                self?.syncPageInfo()
            }
        }

        func syncPageInfo() {
            guard let pdfView, let doc = pdfView.document else { return }
            let total = doc.pageCount
            let idx = pdfView.currentPage.map { doc.index(for: $0) } ?? 0
            let pageNumber = total > 0 ? (idx + 1) : 0
            DispatchQueue.main.async {
                if self.parent.totalPages != total {
                    self.parent.totalPages = total
                }
                if self.parent.currentPage != pageNumber {
                    self.parent.currentPage = pageNumber
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSSplitView {
        let splitView = NSSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false

        let thumbnailView = PDFThumbnailView()
        thumbnailView.thumbnailSize = CGSize(width: 92, height: 120)
        thumbnailView.backgroundColor = NSColor.controlBackgroundColor
        thumbnailView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailView.widthAnchor.constraint(greaterThanOrEqualToConstant: 112).isActive = true
        thumbnailView.widthAnchor.constraint(lessThanOrEqualToConstant: 148).isActive = true

        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.document = document
        pdfView.translatesAutoresizingMaskIntoConstraints = false

        thumbnailView.pdfView = pdfView

        splitView.addArrangedSubview(thumbnailView)
        splitView.addArrangedSubview(pdfView)
        splitView.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)
        thumbnailView.isHidden = !showThumbnails

        context.coordinator.attachObserver(to: pdfView)
        context.coordinator.syncPageInfo()
        return splitView
    }

    func updateNSView(_ splitView: NSSplitView, context: Context) {
        context.coordinator.parent = self
        guard splitView.arrangedSubviews.count == 2,
              let thumbnailView = splitView.arrangedSubviews[0] as? PDFThumbnailView,
              let pdfView = splitView.arrangedSubviews[1] as? PDFView else {
            return
        }

        if thumbnailView.isHidden == showThumbnails {
            thumbnailView.isHidden = !showThumbnails
            splitView.adjustSubviews()
        }

        if pdfView.document !== document {
            pdfView.document = document
            thumbnailView.pdfView = pdfView
            context.coordinator.syncPageInfo()
        }
    }
}

private struct LiveHTMLPreviewRepresentable: NSViewRepresentable {
    enum ImageLayoutChange {
        case resize(index: String, widthPercent: Double)
        case alignment(index: String, alignment: PDFImageHorizontalAlignment)
        case manualOffset(index: String, widthPercent: Double, offsetPercent: Double)
        case reset(index: String)
    }

    let bodyHTML: String
    let css: String
    let margins: PDFPageMargins
    let pageSize: PDFConfiguration.PageSize
    let orientation: PDFPageOrientation
    let showThumbnails: Bool
    var onPageInfoChanged: ((Int, Int) -> Void)? = nil
    var onImageLayoutChanged: ((ImageLayoutChange) -> Void)? = nil

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var isPageLoaded = false
        var lastBodyHTML = ""
        var lastCSS = ""
        var lastGeometryKey = ""
        var lastShowThumbnails: Bool?
        var pendingBodyHTML: String?
        var pendingCSS: String?
        var pendingMargins: PDFPageMargins?
        var pendingPageSize: CGSize?
        var pendingGeometryKey: String?
        var onPageInfoChanged: ((Int, Int) -> Void)?
        var onImageLayoutChanged: ((ImageLayoutChange) -> Void)?

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "anePageInfo",
               let payload = message.body as? [String: Any],
               let current = payload["current"] as? Int,
               let total = payload["total"] as? Int {
                DispatchQueue.main.async {
                    self.onPageInfoChanged?(max(1, current), max(1, total))
                }
                return
            }

            guard message.name == "aneImageResize",
                  let payload = message.body as? [String: Any],
                  let index = payload["index"] as? String else {
                return
            }

            let action = payload["action"] as? String
            DispatchQueue.main.async {
                switch action {
                case "reset":
                    self.onImageLayoutChanged?(.reset(index: index))
                case "alignment":
                    if let raw = payload["alignment"] as? String,
                       let align = PDFImageHorizontalAlignment(rawValue: raw) {
                        self.onImageLayoutChanged?(.alignment(index: index, alignment: align))
                    }
                case "manualOffset":
                    if let width = payload["widthPercent"] as? Double,
                       let offset = payload["offsetPercent"] as? Double {
                        let clampedWidth = min(100, max(10, width.rounded()))
                        let clampedOffset = min(100, max(0, offset.rounded()))
                        self.onImageLayoutChanged?(.manualOffset(index: index, widthPercent: clampedWidth, offsetPercent: clampedOffset))
                    }
                default:
                    if let widthPercent = payload["widthPercent"] as? Double {
                        let clamped = min(100, max(10, widthPercent.rounded()))
                        self.onImageLayoutChanged?(.resize(index: index, widthPercent: clamped))
                    } else {
                        self.onImageLayoutChanged?(.reset(index: index))
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isPageLoaded = true
            flushPendingUpdates(to: webView)
        }

        func flushPendingUpdates(to webView: WKWebView) {
            guard isPageLoaded else { return }

            if let css = pendingCSS,
               let margins = pendingMargins,
               let pageSize = pendingPageSize,
               let geometryKey = pendingGeometryKey,
               (css != lastCSS || geometryKey != lastGeometryKey) {
                let fullCSS = LiveHTMLPreviewRepresentable.sheetCSS(margins: margins, pageSize: pageSize) + "\n" + css
                let escapedCSS = LiveHTMLPreviewRepresentable.jsStringLiteral(fullCSS)
                webView.evaluateJavaScript("""
                    (function() {
                        var el = document.getElementById('ane-preset-css');
                        if (el) { el.textContent = \(escapedCSS); }
                    })();
                """, completionHandler: nil)
                lastCSS = css
                lastGeometryKey = geometryKey
                pendingCSS = nil
                pendingMargins = nil
                pendingPageSize = nil
                pendingGeometryKey = nil
            }

            if let body = pendingBodyHTML, body != lastBodyHTML {
                let escapedBody = LiveHTMLPreviewRepresentable.jsStringLiteral(body)
                webView.evaluateJavaScript("""
                    (function() {
                        var el = document.getElementById('ane-content');
                        if (el) { el.innerHTML = \(escapedBody); }
                    })();
                """, completionHandler: nil)
                lastBodyHTML = body
                pendingBodyHTML = nil
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private var geometryKey: String {
        "\(pageSize.rawValue)-\(orientation.rawValue)-\(margins.cssValue)"
    }

    private var resolvedPageSize: CGSize {
        let base = pageSize.dimensions
        if orientation == .landscape {
            return CGSize(width: max(base.width, base.height), height: min(base.width, base.height))
        }
        return CGSize(width: base.width, height: base.height)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "aneImageResize")
        config.userContentController.add(context.coordinator, name: "anePageInfo")
        context.coordinator.onPageInfoChanged = onPageInfoChanged
        context.coordinator.onImageLayoutChanged = onImageLayoutChanged
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        let shell = Self.makeDocumentHTML(
            bodyHTML: bodyHTML,
            css: css,
            margins: margins,
            pageSize: resolvedPageSize,
            showThumbnails: showThumbnails
        )
        context.coordinator.isPageLoaded = false
        context.coordinator.lastBodyHTML = bodyHTML
        context.coordinator.lastCSS = css
        context.coordinator.lastGeometryKey = geometryKey
        context.coordinator.lastShowThumbnails = showThumbnails
        webView.loadHTMLString(shell, baseURL: nil)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.onPageInfoChanged = onPageInfoChanged
        coord.onImageLayoutChanged = onImageLayoutChanged
        if coord.isPageLoaded && coord.lastShowThumbnails != showThumbnails {
            let displayVal = showThumbnails ? "flex" : "none"
            webView.evaluateJavaScript("""
                (function() {
                    var rail = document.getElementById('ane-thumb-rail');
                    if (rail) { rail.style.display = '\(displayVal)'; }
                    if (window.__aneFitSheet) { window.__aneFitSheet(); }
                })();
            """, completionHandler: nil)
            coord.lastShowThumbnails = showThumbnails
        }
        if coord.lastCSS != css || coord.lastGeometryKey != geometryKey {
            coord.pendingCSS = css
            coord.pendingMargins = margins
            coord.pendingPageSize = resolvedPageSize
            coord.pendingGeometryKey = geometryKey
        }
        if coord.lastBodyHTML != bodyHTML {
            coord.pendingBodyHTML = bodyHTML
        }
        coord.flushPendingUpdates(to: webView)
    }

    private static func sheetCSS(margins: PDFPageMargins, pageSize: CGSize) -> String {
        let widthPt = formatCSSNumber(Double(pageSize.width))
        let heightPt = formatCSSNumber(Double(pageSize.height))
        return """
        html, body {
            background: #e5e7eb !important;
            padding: 0 !important;
            margin: 0 !important;
            height: 100%;
            overflow: hidden !important;
        }
        #ane-shell {
            display: flex;
            width: 100%;
            height: 100vh;
            overflow: hidden;
        }
        #ane-thumb-rail {
            width: 104px;
            min-width: 104px;
            height: 100vh;
            overflow-y: auto;
            background: #f3f4f6;
            border-right: 1px solid #d1d5db;
            padding: 10px 8px;
            box-sizing: border-box;
            display: flex;
            flex-direction: column;
            gap: 10px;
            flex-shrink: 0;
        }
        .ane-thumb-item {
            display: flex;
            flex-direction: column;
            align-items: center;
            gap: 4px;
            cursor: pointer;
        }
        .ane-thumb-box {
            width: 72px;
            height: 96px;
            background: #ffffff;
            border: 2px solid #cbd5e1;
            border-radius: 3px;
            box-shadow: 0 1px 3px rgba(0,0,0,0.08);
            display: flex;
            align-items: center;
            justify-content: center;
            font: 600 13px -apple-system, sans-serif;
            color: #64748b;
            box-sizing: border-box;
        }
        .ane-thumb-item.active .ane-thumb-box {
            border-color: #2563eb;
            color: #2563eb;
            box-shadow: 0 0 0 1px rgba(37,99,235,0.2);
        }
        .ane-thumb-label {
            font: 500 10px -apple-system, sans-serif;
            color: #64748b;
        }
        #ane-scroll-area {
            flex: 1;
            height: 100vh;
            overflow-y: auto;
            overflow-x: hidden;
            padding: 16px 0;
            box-sizing: border-box;
        }
        #ane-zoom-wrapper {
            display: flex;
            justify-content: center;
            width: 100%;
            box-sizing: border-box;
        }
        main.ane-content {
            background-color: #ffffff;
            background-image: repeating-linear-gradient(
                to bottom,
                transparent 0,
                transparent calc(\(heightPt)pt - 1px),
                rgba(59, 130, 246, 0.35) calc(\(heightPt)pt - 1px),
                rgba(59, 130, 246, 0.35) \(heightPt)pt
            );
            box-shadow: 0 2px 12px rgba(0,0,0,0.14);
            border-radius: 2px;
            width: \(widthPt)pt;
            min-width: \(widthPt)pt;
            max-width: \(widthPt)pt;
            min-height: \(heightPt)pt;
            margin: 0 auto;
            padding: \(margins.cssValue);
            box-sizing: border-box;
            flex-shrink: 0;
        }
        """
    }

    private static func makeDocumentHTML(bodyHTML: String, css: String, margins: PDFPageMargins, pageSize: CGSize, showThumbnails: Bool) -> String {
        let widthPt = formatCSSNumber(Double(pageSize.width))
        let heightPt = formatCSSNumber(Double(pageSize.height))
        let railDisplay = showThumbnails ? "flex" : "none"
        return """
        <!DOCTYPE html>
        <html lang="it">
        <head>
        <meta charset="utf-8">
        <style id="ane-preset-css">
        \(sheetCSS(margins: margins, pageSize: pageSize))
        \(css)
        </style>
        </head>
        <body>
        <div id="ane-shell">
            <aside id="ane-thumb-rail" style="display:\(railDisplay);"></aside>
            <div id="ane-scroll-area">
                <div id="ane-zoom-wrapper">
                    <main class="ane-content" id="ane-content">
                    \(bodyHTML)
                    </main>
                </div>
            </div>
        </div>
        <script>
        (function() {
            var scrollArea = document.getElementById('ane-scroll-area');
            var rail = document.getElementById('ane-thumb-rail');
            var sheet = document.getElementById('ane-content');
            var pageHeightPt = \(heightPt);
            var pageWidthPt = \(widthPt);
            var pageHeightPx = pageHeightPt * (96 / 72);
            var currentReported = { current: 0, total: 0 };

            function postPageInfo(current, total) {
                if (currentReported.current === current && currentReported.total === total) return;
                currentReported = { current: current, total: total };
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.anePageInfo) {
                    window.webkit.messageHandlers.anePageInfo.postMessage({ current: current, total: total });
                }
            }

            function rebuildThumbnails() {
                if (!sheet || !rail) return;
                var total = Math.max(1, Math.ceil((sheet.scrollHeight || pageHeightPx) / pageHeightPx));
                var zoom = parseFloat(sheet.style.zoom) || 1;
                var scaledPageH = pageHeightPx * zoom;
                var current = Math.min(total, Math.max(1, Math.floor((scrollArea.scrollTop + scaledPageH * 0.25) / scaledPageH) + 1));

                if (rail.children.length !== total) {
                    rail.innerHTML = '';
                    var aspect = Math.max(0.55, Math.min(1.5, pageHeightPt / pageWidthPt));
                    var thumbH = Math.round(72 * aspect);
                    for (var i = 1; i <= total; i++) {
                        (function(pageNum) {
                            var item = document.createElement('div');
                            item.className = 'ane-thumb-item' + (pageNum === current ? ' active' : '');
                            var box = document.createElement('div');
                            box.className = 'ane-thumb-box';
                            box.style.height = thumbH + 'px';
                            box.textContent = String(pageNum);
                            var label = document.createElement('div');
                            label.className = 'ane-thumb-label';
                            label.textContent = 'Pag. ' + pageNum;
                            item.appendChild(box);
                            item.appendChild(label);
                            item.addEventListener('click', function() {
                                var z = parseFloat(sheet.style.zoom) || 1;
                                scrollArea.scrollTo({ top: (pageNum - 1) * pageHeightPx * z, behavior: 'smooth' });
                            });
                            rail.appendChild(item);
                        })(i);
                    }
                } else {
                    for (var j = 0; j < rail.children.length; j++) {
                        rail.children[j].classList.toggle('active', (j + 1) === current);
                    }
                }
                postPageInfo(current, total);
            }

            function fitSheet() {
                if (!sheet || !scrollArea) return;
                sheet.style.zoom = '1';
                var available = Math.max(200, scrollArea.clientWidth - 28);
                var natural = sheet.offsetWidth || 794;
                var scale = Math.min(1, available / natural);
                sheet.style.zoom = String(scale);
                rebuildThumbnails();
            }
            window.__aneFitSheet = fitSheet;
            window.addEventListener('resize', fitSheet);
            window.addEventListener('load', fitSheet);
            scrollArea.addEventListener('scroll', rebuildThumbnails);
            new MutationObserver(function() { setTimeout(fitSheet, 10); }).observe(document.getElementById('ane-preset-css'), { childList: true, characterData: true, subtree: true });
            new MutationObserver(function() { setTimeout(rebuildThumbnails, 30); }).observe(sheet, { childList: true, subtree: true });
            fitSheet();

            // Word-like interactive click-and-drag corner resize, fixed alignment toolbar, and X-axis drag.
            var selectedImg = null;
            var overlay = document.createElement('div');
            overlay.style.cssText = 'position:fixed;border:2px solid #2563eb;pointer-events:none;display:none;z-index:9999;box-sizing:border-box;';

            var toolbar = document.createElement('div');
            toolbar.style.cssText = 'position:absolute;left:50%;top:-34px;transform:translateX(-50%);background:#0f172a;color:#fff;padding:3px 4px;border-radius:6px;display:flex;gap:3px;pointer-events:auto;box-shadow:0 2px 8px rgba(0,0,0,0.25);white-space:nowrap;';
            function makeToolbarBtn(label, title, onClick) {
                var b = document.createElement('button');
                b.type = 'button';
                b.textContent = label;
                b.title = title;
                b.style.cssText = 'background:rgba(255,255,255,0.12);color:#fff;border:none;border-radius:4px;padding:3px 7px;font:600 10px -apple-system,sans-serif;cursor:pointer;';
                b.addEventListener('click', function(ev) {
                    ev.preventDefault();
                    ev.stopPropagation();
                    onClick();
                });
                return b;
            }
            var btnLeft = makeToolbarBtn('←', 'Allinea a sinistra', function() { applyAlignment('left'); });
            var btnCenter = makeToolbarBtn('↔', 'Centra', function() { applyAlignment('center'); });
            var btnRight = makeToolbarBtn('→', 'Allinea a destra', function() { applyAlignment('right'); });
            var btnReset = makeToolbarBtn('↺', 'Ripristina immagine', function() { resetSelectedImage(); });
            toolbar.appendChild(btnLeft);
            toolbar.appendChild(btnCenter);
            toolbar.appendChild(btnRight);
            toolbar.appendChild(btnReset);

            var moveGrip = document.createElement('div');
            moveGrip.title = 'Trascina orizzontalmente';
            moveGrip.style.cssText = 'position:absolute;left:50%;bottom:-7px;transform:translateX(-50%);width:28px;height:10px;background:#2563eb;border:2px solid #fff;border-radius:5px;cursor:ew-resize;pointer-events:auto;';

            var handle = document.createElement('div');
            handle.title = 'Trascina per ridimensionare';
            handle.style.cssText = 'position:absolute;right:-6px;bottom:-6px;width:12px;height:12px;background:#fff;border:2px solid #2563eb;border-radius:2px;cursor:nwse-resize;pointer-events:auto;';

            var badge = document.createElement('div');
            badge.style.cssText = 'position:absolute;right:8px;bottom:-24px;background:#1e293b;color:#fff;font:600 10px -apple-system,sans-serif;padding:2px 6px;border-radius:4px;display:none;white-space:nowrap;';

            overlay.appendChild(toolbar);
            overlay.appendChild(moveGrip);
            overlay.appendChild(handle);
            overlay.appendChild(badge);
            document.body.appendChild(overlay);

            function postLayout(msg) {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.aneImageResize) {
                    window.webkit.messageHandlers.aneImageResize.postMessage(msg);
                }
            }

            function getSheetMetrics(img) {
                var sheet = document.getElementById('ane-content');
                var sheetStyle = window.getComputedStyle(sheet);
                var zoom = parseFloat(sheet.style.zoom) || 1;
                var innerWidth = Math.max(100, (sheet.getBoundingClientRect().width / zoom) - parseFloat(sheetStyle.paddingLeft) - parseFloat(sheetStyle.paddingRight));
                var imgWidth = img.getBoundingClientRect().width / zoom;
                var widthPct = Math.round(Math.min(100, Math.max(10, (imgWidth / innerWidth) * 100)));
                return { sheet: sheet, zoom: zoom, innerWidth: innerWidth, imgWidth: imgWidth, widthPct: widthPct };
            }

            function applyAlignment(align) {
                if (!selectedImg) return;
                selectedImg.style.marginLeft = (align === 'left') ? '0' : 'auto';
                selectedImg.style.marginRight = (align === 'right') ? '0' : 'auto';
                var idx = selectedImg.getAttribute('data-ane-img-index');
                if (idx !== null) {
                    postLayout({ index: idx, action: 'alignment', alignment: align });
                }
                setTimeout(positionOverlay, 20);
            }

            function resetSelectedImage() {
                if (!selectedImg) return;
                selectedImg.style.width = '';
                selectedImg.style.marginLeft = '';
                selectedImg.style.marginRight = '';
                var idx = selectedImg.getAttribute('data-ane-img-index');
                if (idx !== null) {
                    postLayout({ index: idx, action: 'reset' });
                }
                setTimeout(positionOverlay, 20);
            }

            function positionOverlay() {
                if (!selectedImg || !selectedImg.isConnected) { overlay.style.display = 'none'; return; }
                var r = selectedImg.getBoundingClientRect();
                overlay.style.display = 'block';
                overlay.style.left = r.left + 'px';
                overlay.style.top = r.top + 'px';
                overlay.style.width = r.width + 'px';
                overlay.style.height = r.height + 'px';
            }

            document.addEventListener('click', function(e) {
                if (e.target === handle || e.target === moveGrip || toolbar.contains(e.target)) return;
                if (e.target.tagName === 'IMG' && !e.target.classList.contains('ane-pdf-attachment-preview') && e.target.hasAttribute('data-ane-img-index')) {
                    selectedImg = e.target;
                    positionOverlay();
                } else {
                    selectedImg = null;
                    overlay.style.display = 'none';
                }
            });

            document.addEventListener('dblclick', function(e) {
                if (e.target.tagName === 'IMG' && e.target.hasAttribute('data-ane-img-index')) {
                    selectedImg = e.target;
                    resetSelectedImage();
                }
            });

            window.addEventListener('scroll', positionOverlay, true);
            window.addEventListener('resize', positionOverlay);
            new MutationObserver(function() { setTimeout(positionOverlay, 10); }).observe(document.getElementById('ane-preset-css'), { childList: true, characterData: true, subtree: true });

            // Horizontal-only manual drag with gentle magnetic snap at 50% center.
            moveGrip.addEventListener('mousedown', function(e) {
                if (!selectedImg) return;
                e.preventDefault();
                e.stopPropagation();
                var m = getSheetMetrics(selectedImg);
                var startX = e.clientX;
                var startMarginLeft = parseFloat(window.getComputedStyle(selectedImg).marginLeft) || 0;
                var maxMargin = Math.max(0, m.innerWidth - m.imgWidth);
                var lastOffsetPct = maxMargin > 0 ? Math.round((startMarginLeft / maxMargin) * 100) : 0;

                badge.textContent = lastOffsetPct === 50 ? '50% · Centro' : lastOffsetPct + '%';
                badge.style.display = 'block';

                function onMove(ev) {
                    if (maxMargin <= 0) return;
                    var delta = (ev.clientX - startX) / m.zoom;
                    var nextMargin = Math.min(maxMargin, Math.max(0, startMarginLeft + delta));
                    var pct = (nextMargin / maxMargin) * 100;
                    if (Math.abs(pct - 50) <= 2) {
                        pct = 50;
                        nextMargin = maxMargin * 0.5;
                    }
                    lastOffsetPct = Math.round(pct);
                    var marginLeftPct = (pct * (100 - m.widthPct)) / 100;
                    selectedImg.style.width = m.widthPct + '%';
                    selectedImg.style.marginLeft = marginLeftPct + '%';
                    selectedImg.style.marginRight = 'auto';
                    badge.textContent = lastOffsetPct === 50 ? '50% · Centro' : lastOffsetPct + '%';
                    positionOverlay();
                }

                function onUp() {
                    document.removeEventListener('mousemove', onMove);
                    document.removeEventListener('mouseup', onUp);
                    badge.style.display = 'none';
                    var idx = selectedImg.getAttribute('data-ane-img-index');
                    if (idx !== null) {
                        postLayout({ index: idx, action: 'manualOffset', widthPercent: m.widthPct, offsetPercent: lastOffsetPct });
                    }
                }

                document.addEventListener('mousemove', onMove);
                document.addEventListener('mouseup', onUp);
            });

            // Corner resize drag handle.
            handle.addEventListener('mousedown', function(e) {
                if (!selectedImg) return;
                e.preventDefault();
                e.stopPropagation();
                var startX = e.clientX;
                var m = getSheetMetrics(selectedImg);
                var startWidth = m.imgWidth;
                var lastPct = m.widthPct;
                badge.textContent = lastPct + '%';
                badge.style.display = 'block';

                function onMove(ev) {
                    var delta = (ev.clientX - startX) / m.zoom;
                    var nextWidth = Math.max(40, startWidth + delta);
                    lastPct = Math.round(Math.min(100, Math.max(10, (nextWidth / m.innerWidth) * 100)));
                    selectedImg.style.width = lastPct + '%';
                    selectedImg.style.height = 'auto';
                    badge.textContent = lastPct + '%';
                    positionOverlay();
                }

                function onUp() {
                    document.removeEventListener('mousemove', onMove);
                    document.removeEventListener('mouseup', onUp);
                    badge.style.display = 'none';
                    var idx = selectedImg.getAttribute('data-ane-img-index');
                    if (idx !== null) {
                        postLayout({ index: idx, action: 'resize', widthPercent: lastPct });
                    }
                }

                document.addEventListener('mousemove', onMove);
                document.addEventListener('mouseup', onUp);
            });
        })();
        </script>
        </body>
        </html>
        """
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode([value]),
              let json = String(data: data, encoding: .utf8),
              json.count >= 2 else {
            return "\"\""
        }
        return String(json.dropFirst().dropLast())
    }
}
