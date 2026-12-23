//
//  PDFStylePreset.swift
//  Apple Notes Exporter
//
//  Configurable PDF style model, rule-based text components, and preset storage.
//

import Foundation

// MARK: - Page & Global Style

enum PDFPageOrientation: String, Codable, CaseIterable, Identifiable, Equatable {
    case portrait = "portrait"
    case landscape = "landscape"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .portrait: return "Verticale"
        case .landscape: return "Orizzontale"
        }
    }
}

struct PDFPageMargins: Codable, Equatable {
    var topPt: Double
    var rightPt: Double
    var bottomPt: Double
    var leftPt: Double

    static let `default` = PDFPageMargins(topPt: 48, rightPt: 48, bottomPt: 48, leftPt: 48)

    var cssValue: String {
        "\(formatCSSNumber(topPt))pt \(formatCSSNumber(rightPt))pt \(formatCSSNumber(bottomPt))pt \(formatCSSNumber(leftPt))pt"
    }
}

enum PDFTextAlignment: String, Codable, CaseIterable, Identifiable, Equatable {
    case left = "left"
    case center = "center"
    case right = "right"
    case justify = "justify"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left: return "Sinistra"
        case .center: return "Centro"
        case .right: return "Destra"
        case .justify: return "Giustificato"
        }
    }

    var systemImage: String {
        switch self {
        case .left: return "text.alignleft"
        case .center: return "text.aligncenter"
        case .right: return "text.alignright"
        case .justify: return "text.justify"
        }
    }
}

enum PDFImageHorizontalAlignment: String, Codable, CaseIterable, Identifiable, Equatable {
    case left = "left"
    case center = "center"
    case right = "right"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left: return "Sinistra"
        case .center: return "Centro"
        case .right: return "Destra"
        }
    }

    var systemImage: String {
        switch self {
        case .left: return "align.horizontal.left"
        case .center: return "align.horizontal.center"
        case .right: return "align.horizontal.right"
        }
    }
}

struct PDFGlobalStyle: Codable, Equatable {
    var pageSize: PDFConfiguration.PageSize
    var orientation: PDFPageOrientation
    var margins: PDFPageMargins
    var fontFamily: HTMLConfiguration.FontFamily
    var fontSizePt: Double
    var lineHeight: Double
    var paragraphSpacingPt: Double
    var textAlignment: PDFTextAlignment
    var textColorHex: String
    var maxImageWidthPercent: Double
    var imageAlignment: PDFImageHorizontalAlignment

    enum CodingKeys: String, CodingKey {
        case pageSize, orientation, margins, fontFamily, fontSizePt
        case lineHeight, paragraphSpacingPt, textAlignment, textColorHex
        case maxImageWidthPercent, imageAlignment
    }

    init(
        pageSize: PDFConfiguration.PageSize,
        orientation: PDFPageOrientation,
        margins: PDFPageMargins,
        fontFamily: HTMLConfiguration.FontFamily,
        fontSizePt: Double,
        lineHeight: Double,
        paragraphSpacingPt: Double,
        textAlignment: PDFTextAlignment = .left,
        textColorHex: String,
        maxImageWidthPercent: Double = 100,
        imageAlignment: PDFImageHorizontalAlignment = .left
    ) {
        self.pageSize = pageSize
        self.orientation = orientation
        self.margins = margins
        self.fontFamily = fontFamily
        self.fontSizePt = fontSizePt
        self.lineHeight = lineHeight
        self.paragraphSpacingPt = paragraphSpacingPt
        self.textAlignment = textAlignment
        self.textColorHex = textColorHex
        self.maxImageWidthPercent = maxImageWidthPercent
        self.imageAlignment = imageAlignment
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pageSize = try c.decode(PDFConfiguration.PageSize.self, forKey: .pageSize)
        orientation = try c.decode(PDFPageOrientation.self, forKey: .orientation)
        margins = try c.decode(PDFPageMargins.self, forKey: .margins)
        fontFamily = try c.decode(HTMLConfiguration.FontFamily.self, forKey: .fontFamily)
        fontSizePt = try c.decode(Double.self, forKey: .fontSizePt)
        lineHeight = try c.decode(Double.self, forKey: .lineHeight)
        paragraphSpacingPt = try c.decode(Double.self, forKey: .paragraphSpacingPt)
        textAlignment = try c.decodeIfPresent(PDFTextAlignment.self, forKey: .textAlignment) ?? .left
        textColorHex = try c.decode(String.self, forKey: .textColorHex)
        maxImageWidthPercent = try c.decodeIfPresent(Double.self, forKey: .maxImageWidthPercent) ?? 100
        imageAlignment = try c.decodeIfPresent(PDFImageHorizontalAlignment.self, forKey: .imageAlignment) ?? .left
    }

    static let `default` = PDFGlobalStyle(
        pageSize: .a4,
        orientation: .portrait,
        margins: .default,
        fontFamily: .system,
        fontSizePt: 11.5,
        lineHeight: 1.45,
        paragraphSpacingPt: 8,
        textAlignment: .left,
        textColorHex: "#1c1c1e"
    )
}

// MARK: - Attachment Settings (including N-up)

enum PDFAttachmentDisplayMode: String, Codable, CaseIterable, Identifiable, Equatable {
    case embedOnly = "embed_only"
    case previewCardAndEmbed = "preview_card_and_embed"
    case inlinePages = "inline_pages"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .embedOnly: return "Solo file"
        case .previewCardAndEmbed: return "Scheda con anteprima"
        case .inlinePages: return "Pagine/slide inline (N-up)"
        }
    }
}

enum PDFPagesPerSheet: Int, Codable, CaseIterable, Identifiable, Equatable {
    case one = 1
    case two = 2
    case four = 4
    case six = 6

    var id: Int { rawValue }

    var displayName: String {
        rawValue == 1 ? "1 per pagina" : "\(rawValue) per pagina"
    }

    /// Returns `(columns, rows)` for the grid layout on a sheet.
    func grid(landscape: Bool) -> (columns: Int, rows: Int) {
        switch self {
        case .one:
            return (1, 1)
        case .two:
            return landscape ? (2, 1) : (1, 2)
        case .four:
            return (2, 2)
        case .six:
            return landscape ? (3, 2) : (2, 3)
        }
    }
}

struct PDFAttachmentSettings: Codable, Equatable {
    var mode: PDFAttachmentDisplayMode
    var pagesPerSheet: PDFPagesPerSheet
    var keepOriginalEmbedded: Bool

    static let `default` = PDFAttachmentSettings(
        mode: .previewCardAndEmbed,
        pagesPerSheet: .four,
        keepOriginalEmbedded: true
    )
}

// MARK: - Component Rules & Atomic Overrides

enum OriginalBlockType: String, Codable, CaseIterable, Identifiable, Equatable {
    case title
    case heading
    case subheading
    case monostyle
    case blockquote
    case listItem
    case body

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .title: return "Titolo"
        case .heading: return "Intestazione"
        case .subheading: return "Sottotitolo"
        case .monostyle: return "Monostile"
        case .blockquote: return "Citazione"
        case .listItem: return "Elemento elenco"
        case .body: return "Testo normale"
        }
    }
}

enum RuleMatchMode: String, Codable, CaseIterable, Identifiable, Equatable {
    case all = "all"
    case any = "any"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "Tutte le condizioni (AND)"
        case .any: return "Almeno una condizione (OR)"
        }
    }
}

enum RuleCondition: Codable, Equatable, Identifiable {
    case originalBlockType(OriginalBlockType)
    case originalFontSize(min: Double?, max: Double?)
    case hasHighlight(color: String?)
    case hasEmphasis(bold: Bool?, italic: Bool?, underline: Bool?, strikethrough: Bool?)
    case textPrefix(value: String, caseSensitive: Bool)
    case textContains(value: String, caseSensitive: Bool)
    case regex(pattern: String)

    var id: String {
        switch self {
        case .originalBlockType(let type):
            return "block:\(type.rawValue)"
        case .originalFontSize(let min, let max):
            let minText = min.map { String($0) } ?? ""
            let maxText = max.map { String($0) } ?? ""
            return "size:\(minText)-\(maxText)"
        case .hasHighlight(let color):
            return "highlight:\(color ?? "any")"
        case .hasEmphasis(let b, let i, let u, let s):
            let bText = b.map { String($0) } ?? ""
            let iText = i.map { String($0) } ?? ""
            let uText = u.map { String($0) } ?? ""
            let sText = s.map { String($0) } ?? ""
            return "emph:\(bText)-\(iText)-\(uText)-\(sText)"
        case .textPrefix(let value, let cs):
            return "prefix:\(cs):\(value)"
        case .textContains(let value, let cs):
            return "contains:\(cs):\(value)"
        case .regex(let pattern):
            return "regex:\(pattern)"
        }
    }

    var shortDescription: String {
        switch self {
        case .originalBlockType(let type):
            return "Tipo: \(type.displayName)"
        case .originalFontSize(let min, let max):
            switch (min, max) {
            case let (lo?, hi?): return "Dim.: \(formatCSSNumber(lo))–\(formatCSSNumber(hi))pt"
            case let (lo?, nil): return "Dim.: ≥ \(formatCSSNumber(lo))pt"
            case let (nil, hi?): return "Dim.: ≤ \(formatCSSNumber(hi))pt"
            case (nil, nil): return "Dim.: qualsiasi"
            }
        case .hasHighlight(let color):
            return color.map { "Evidenziato (\($0))" } ?? "Evidenziato"
        case .hasEmphasis(let b, let i, let u, let s):
            var parts: [String] = []
            if b == true { parts.append("Grassetto") }
            if i == true { parts.append("Corsivo") }
            if u == true { parts.append("Sottolineato") }
            if s == true { parts.append("Barrato") }
            return parts.isEmpty ? "Stile originale" : parts.joined(separator: " + ")
        case .textPrefix(let value, _):
            return "Inizia con \"\(value)\""
        case .textContains(let value, _):
            return "Contiene \"\(value)\""
        case .regex(let pattern):
            return "Regex: /\(pattern)/"
        }
    }
}

struct ComponentStyleOverride: Codable, Equatable {
    var fontFamily: HTMLConfiguration.FontFamily?
    var fontSizePt: Double?
    var lineHeight: Double?
    var spaceBeforePt: Double?
    var spaceAfterPt: Double?
    var letterSpacingPx: Double?
    var isBold: Bool?
    var isItalic: Bool?
    var isUnderline: Bool?
    var textAlignment: PDFTextAlignment?
    var textColorHex: String?
    var backgroundColorHex: String?
    var borderLeftColorHex: String?
    var paddingLeftPt: Double?
    var pageBreakBefore: Bool
    var keepWithNext: Bool
    var avoidBreakInside: Bool

    static let empty = ComponentStyleOverride(
        fontFamily: nil,
        fontSizePt: nil,
        lineHeight: nil,
        spaceBeforePt: nil,
        spaceAfterPt: nil,
        letterSpacingPx: nil,
        isBold: nil,
        isItalic: nil,
        isUnderline: nil,
        textColorHex: nil,
        backgroundColorHex: nil,
        borderLeftColorHex: nil,
        paddingLeftPt: nil,
        pageBreakBefore: false,
        keepWithNext: false,
        avoidBreakInside: false
    )
}

struct ComponentRule: Codable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var enabled: Bool
    var priority: Int
    var matchMode: RuleMatchMode
    var conditions: [RuleCondition]
    var style: ComponentStyleOverride

    /// Stable CSS class name derived from the rule identifier.
    var cssClassName: String {
        "ane-comp-\(id.uuidString.lowercased())"
    }

    /// Structural matching signature excluding visual `style`, so style-only edits
    /// can update CSS instantaneously without re-classifying HTML or replacing the DOM.
    struct StructuralSignature: Equatable {
        let id: UUID
        let enabled: Bool
        let priority: Int
        let matchMode: RuleMatchMode
        let conditions: [RuleCondition]
    }

    var structuralSignature: StructuralSignature {
        StructuralSignature(
            id: id,
            enabled: enabled,
            priority: priority,
            matchMode: matchMode,
            conditions: conditions
        )
    }

    init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        priority: Int,
        matchMode: RuleMatchMode = .all,
        conditions: [RuleCondition],
        style: ComponentStyleOverride = .empty
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.priority = priority
        self.matchMode = matchMode
        self.conditions = conditions
        self.style = style
    }
}

// MARK: - Preset & Store

struct PDFStylePreset: Codable, Equatable, Identifiable {
    static let originalPresetID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    var id: UUID
    var name: String
    var isBuiltIn: Bool
    var global: PDFGlobalStyle
    var attachments: PDFAttachmentSettings
    var rules: [ComponentRule]
    /// Per-image width percentage overrides keyed by `"<imageIndex>"` (e.g. `"0": 60`).
    var imageWidthOverrides: [String: Double]
    /// Per-image fixed horizontal alignment overrides keyed by `"<imageIndex>"`.
    var imageAlignmentOverrides: [String: PDFImageHorizontalAlignment]
    /// Per-image manual horizontal offset overrides (`0...100` of remaining width) keyed by `"<imageIndex>"`.
    var imageHorizontalOffsetOverrides: [String: Double]

    enum CodingKeys: String, CodingKey {
        case id, name, isBuiltIn, global, attachments, rules
        case imageWidthOverrides, imageAlignmentOverrides, imageHorizontalOffsetOverrides
    }

    init(
        id: UUID,
        name: String,
        isBuiltIn: Bool,
        global: PDFGlobalStyle,
        attachments: PDFAttachmentSettings,
        rules: [ComponentRule],
        imageWidthOverrides: [String: Double] = [:],
        imageAlignmentOverrides: [String: PDFImageHorizontalAlignment] = [:],
        imageHorizontalOffsetOverrides: [String: Double] = [:]
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.global = global
        self.attachments = attachments
        self.rules = rules
        self.imageWidthOverrides = imageWidthOverrides
        self.imageAlignmentOverrides = imageAlignmentOverrides
        self.imageHorizontalOffsetOverrides = imageHorizontalOffsetOverrides
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isBuiltIn = try c.decode(Bool.self, forKey: .isBuiltIn)
        global = try c.decode(PDFGlobalStyle.self, forKey: .global)
        attachments = try c.decode(PDFAttachmentSettings.self, forKey: .attachments)
        rules = try c.decode([ComponentRule].self, forKey: .rules)
        imageWidthOverrides = try c.decodeIfPresent([String: Double].self, forKey: .imageWidthOverrides) ?? [:]
        imageAlignmentOverrides = try c.decodeIfPresent([String: PDFImageHorizontalAlignment].self, forKey: .imageAlignmentOverrides) ?? [:]
        imageHorizontalOffsetOverrides = try c.decodeIfPresent([String: Double].self, forKey: .imageHorizontalOffsetOverrides) ?? [:]
    }

    /// Union of all image indices that currently have any per-image override.
    var customizedImageKeys: Set<String> {
        Set(imageWidthOverrides.keys)
            .union(imageAlignmentOverrides.keys)
            .union(imageHorizontalOffsetOverrides.keys)
    }

    /// The single default starting preset ("Originale"), fully editable by the user.
    static let defaultOriginal: PDFStylePreset = PDFStylePreset(
        id: originalPresetID,
        name: "Originale",
        isBuiltIn: true,
        global: .default,
        attachments: .default,
        rules: [
            ComponentRule(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000101")!,
                name: "Titolo",
                priority: 10,
                conditions: [.originalBlockType(.title)],
                style: ComponentStyleOverride(
                    fontSizePt: 22,
                    lineHeight: 1.2,
                    spaceBeforePt: 0,
                    spaceAfterPt: 12,
                    isBold: true,
                    pageBreakBefore: false,
                    keepWithNext: true,
                    avoidBreakInside: true
                )
            ),
            ComponentRule(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000102")!,
                name: "Intestazione",
                priority: 20,
                conditions: [.originalBlockType(.heading)],
                style: ComponentStyleOverride(
                    fontSizePt: 16,
                    lineHeight: 1.25,
                    spaceBeforePt: 16,
                    spaceAfterPt: 6,
                    isBold: true,
                    pageBreakBefore: false,
                    keepWithNext: true,
                    avoidBreakInside: true
                )
            ),
            ComponentRule(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000103")!,
                name: "Sottotitolo",
                priority: 30,
                conditions: [.originalBlockType(.subheading)],
                style: ComponentStyleOverride(
                    fontSizePt: 13.5,
                    lineHeight: 1.3,
                    spaceBeforePt: 12,
                    spaceAfterPt: 4,
                    isBold: true,
                    pageBreakBefore: false,
                    keepWithNext: true,
                    avoidBreakInside: true
                )
            ),
            ComponentRule(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000104")!,
                name: "Monostile",
                priority: 40,
                conditions: [.originalBlockType(.monostyle)],
                style: ComponentStyleOverride(
                    fontFamily: .monospace,
                    fontSizePt: 10,
                    lineHeight: 1.4,
                    spaceBeforePt: 8,
                    spaceAfterPt: 8,
                    backgroundColorHex: "#f3f4f6",
                    paddingLeftPt: 8,
                    pageBreakBefore: false,
                    keepWithNext: false,
                    avoidBreakInside: true
                )
            ),
            ComponentRule(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000105")!,
                name: "Citazione",
                priority: 50,
                conditions: [.originalBlockType(.blockquote)],
                style: ComponentStyleOverride(
                    spaceBeforePt: 8,
                    spaceAfterPt: 8,
                    isItalic: true,
                    textColorHex: "#4b5563",
                    borderLeftColorHex: "#9ca3af",
                    paddingLeftPt: 10,
                    pageBreakBefore: false,
                    keepWithNext: false,
                    avoidBreakInside: false
                )
            ),
            ComponentRule(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000106")!,
                name: "Testo evidenziato",
                priority: 60,
                conditions: [.hasHighlight(color: nil)],
                style: ComponentStyleOverride(
                    pageBreakBefore: false,
                    keepWithNext: false,
                    avoidBreakInside: false
                )
            )
        ]
    )
}

@MainActor
final class PDFPresetStore: ObservableObject {
    @Published private(set) var presets: [PDFStylePreset]
    @Published var selectedPresetID: UUID
    @Published var workingPreset: PDFStylePreset

    private let storageURL: URL

    var selectedPreset: PDFStylePreset {
        presets.first(where: { $0.id == selectedPresetID }) ?? .defaultOriginal
    }

    /// True when the active working copy diverges from the saved preset.
    var isDirty: Bool {
        workingPreset.global != selectedPreset.global
            || workingPreset.attachments != selectedPreset.attachments
            || workingPreset.rules != selectedPreset.rules
            || workingPreset.imageWidthOverrides != selectedPreset.imageWidthOverrides
            || workingPreset.imageAlignmentOverrides != selectedPreset.imageAlignmentOverrides
            || workingPreset.imageHorizontalOffsetOverrides != selectedPreset.imageHorizontalOffsetOverrides
    }

    init(storageURL: URL? = nil) {
        let url = storageURL ?? Self.defaultStorageURL()
        self.storageURL = url
        let loaded = Self.loadPresets(from: url)
        let initialPresets = loaded.isEmpty ? [.defaultOriginal] : loaded
        self.presets = initialPresets
        self.selectedPresetID = initialPresets[0].id
        self.workingPreset = initialPresets[0]
    }

    func applyPreset(id: UUID) {
        guard let preset = presets.first(where: { $0.id == id }) else { return }
        selectedPresetID = preset.id
        workingPreset = preset
    }

    func revertWorkingChanges() {
        workingPreset = selectedPreset
    }

    /// Explicitly overwrites the currently selected preset with the working changes.
    func updateSelectedPreset() {
        guard let idx = presets.firstIndex(where: { $0.id == selectedPresetID }) else { return }
        var updated = workingPreset
        updated.id = presets[idx].id
        updated.name = presets[idx].name
        updated.isBuiltIn = presets[idx].isBuiltIn
        presets[idx] = updated
        workingPreset = updated
        persist()
    }

    /// Saves the current working state as a brand-new named preset and selects it.
    @discardableResult
    func saveAsNewPreset(name: String) -> PDFStylePreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Preset \(presets.count + 1)" : trimmed
        let newPreset = PDFStylePreset(
            id: UUID(),
            name: finalName,
            isBuiltIn: false,
            global: workingPreset.global,
            attachments: workingPreset.attachments,
            rules: workingPreset.rules,
            imageWidthOverrides: workingPreset.imageWidthOverrides,
            imageAlignmentOverrides: workingPreset.imageAlignmentOverrides,
            imageHorizontalOffsetOverrides: workingPreset.imageHorizontalOffsetOverrides
        )
        presets.append(newPreset)
        selectedPresetID = newPreset.id
        workingPreset = newPreset
        persist()
        return newPreset
    }

    func renamePreset(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[idx].name = trimmed
        if selectedPresetID == id {
            workingPreset.name = trimmed
        }
        persist()
    }

    func deletePreset(id: UUID) {
        guard presets.count > 1 else { return }
        presets.removeAll { $0.id == id }
        if selectedPresetID == id, let fallback = presets.first {
            selectedPresetID = fallback.id
            workingPreset = fallback
        }
        persist()
    }

    /// Restores the "Originale" preset to factory defaults without removing custom presets.
    func resetOriginalToFactory() {
        if let idx = presets.firstIndex(where: { $0.id == PDFStylePreset.originalPresetID }) {
            presets[idx] = .defaultOriginal
        } else {
            presets.insert(.defaultOriginal, at: 0)
        }
        if selectedPresetID == PDFStylePreset.originalPresetID {
            workingPreset = .defaultOriginal
        }
        persist()
    }

    private func persist() {
        do {
            let directory = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(presets)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            // Best-effort persistence; failures should not crash the editor UI.
        }
    }

    private static func loadPresets(from url: URL) -> [PDFStylePreset] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PDFStylePreset].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func defaultStorageURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("Apple Notes Exporter", isDirectory: true)
            .appendingPathComponent("pdf-presets.json")
    }
}

// MARK: - Formatting helper

func formatCSSNumber(_ value: Double) -> String {
    if value.rounded() == value {
        return String(Int(value))
    }
    return String(format: "%.2f", value)
        .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
}
