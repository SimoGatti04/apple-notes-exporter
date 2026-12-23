//
//  PDFPresetAndClassifierTests.swift
//  Apple Notes ExporterTests
//

import CoreGraphics
import PDFKit
import XCTest
@testable import Apple_Notes_Exporter

final class PDFPresetAndClassifierTests: XCTestCase {

    // MARK: - F1: Preset Store

    @MainActor
    func test_presetStoreStartsWithSingleEditableOriginalPreset() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ane-preset-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = PDFPresetStore(storageURL: tempURL)
        XCTAssertEqual(store.presets.count, 1)
        XCTAssertEqual(store.selectedPreset.name, "Originale")
        XCTAssertFalse(store.isDirty)

        // Modifying working copy does NOT mutate saved preset automatically.
        store.workingPreset.global.fontSizePt = 14
        XCTAssertTrue(store.isDirty)
        XCTAssertEqual(store.selectedPreset.global.fontSizePt, PDFGlobalStyle.default.fontSizePt)

        // Explicit save updates the preset and clears dirty flag.
        store.updateSelectedPreset()
        XCTAssertFalse(store.isDirty)
        XCTAssertEqual(store.selectedPreset.global.fontSizePt, 14)

        // Saving as a new preset creates an independent copy.
        store.workingPreset.global.lineHeight = 1.9
        let created = store.saveAsNewPreset(name: "Studio Esame")
        XCTAssertEqual(store.presets.count, 2)
        XCTAssertEqual(created.name, "Studio Esame")
        XCTAssertEqual(store.presets[0].global.lineHeight, PDFGlobalStyle.default.lineHeight)

        // Reloading from disk preserves both presets.
        let reloaded = PDFPresetStore(storageURL: tempURL)
        XCTAssertEqual(reloaded.presets.count, 2)
        XCTAssertEqual(reloaded.presets.map(\.name), ["Originale", "Studio Esame"])
    }

    // MARK: - F2: Classifier & Dynamic CSS

    func test_classifierMatchesChainedSymbolPrefixAndEmitsPageBreakCSS() {
        let customRule = ComponentRule(
            name: "Esempio",
            priority: 1,
            matchMode: .all,
            conditions: [.textPrefix(value: "→★", caseSensitive: true)],
            style: ComponentStyleOverride(
                fontSizePt: 10.5,
                lineHeight: 1.5,
                spaceBeforePt: 12,
                spaceAfterPt: 6,
                isItalic: true,
                pageBreakBefore: true,
                keepWithNext: false,
                avoidBreakInside: true
            )
        )

        let html = "<p>→★ Caso pratico</p><p>Testo normale</p>"
        let tagged = PDFComponentClassifier.classifyHTML(html, rules: [customRule])

        XCTAssertTrue(tagged.contains(customRule.cssClassName))
        XCTAssertTrue(tagged.contains("<p>Testo normale</p>"))

        var preset = PDFStylePreset.defaultOriginal
        preset.global.textAlignment = .justify
        preset.rules.insert(customRule, at: 0)
        let css = PDFComponentClassifier.generateCSS(for: preset)

        XCTAssertTrue(css.contains("text-align: justify"))
        XCTAssertTrue(css.contains(".\(customRule.cssClassName)"))
        XCTAssertTrue(css.contains("page-break-before: always"))
        XCTAssertTrue(css.contains("font-size: 10.5pt"))
    }

    func test_monostyleOverridesAreNotBlockedByImportant() {
        var preset = PDFStylePreset.defaultOriginal
        if let idx = preset.rules.firstIndex(where: { $0.name == "Monostile" }) {
            preset.rules[idx].style.spaceBeforePt = 28
            preset.rules[idx].style.spaceAfterPt = 32
            preset.rules[idx].style.lineHeight = 2.1
        }
        let css = PDFComponentClassifier.generateCSS(for: preset)
        XCTAssertTrue(css.contains("margin-top: 28pt"))
        XCTAssertTrue(css.contains("margin-bottom: 32pt"))
        XCTAssertTrue(css.contains("line-height: 2.1"))
        // Base monostyle rule must not carry !important; explicit component overrides do so they beat inline HTML styles.
        let baseMonoPart = css.components(separatedBy: ".ane-highlight-yellow").first ?? ""
        XCTAssertFalse(baseMonoPart.contains("!important"))
        XCTAssertTrue(css.contains("margin-top: 28pt !important"))
        XCTAssertTrue(css.contains("margin-bottom: 32pt !important"))
        XCTAssertTrue(css.contains("line-height: 2.1 !important"))
    }

    func test_classifierMatchesMonostyleAndHighlight() {
        let html = "<pre class=\"ane-monostyle\">let x = 1</pre><p><mark class=\"ane-highlight ane-highlight-yellow\">Importante</mark></p>"
        let tagged = PDFComponentClassifier.classifyHTML(html, rules: PDFStylePreset.defaultOriginal.rules)

        let monostyleRule = PDFStylePreset.defaultOriginal.rules.first { $0.name == "Monostile" }!
        let highlightRule = PDFStylePreset.defaultOriginal.rules.first { $0.name == "Testo evidenziato" }!

        XCTAssertTrue(tagged.contains(monostyleRule.cssClassName))
        XCTAssertTrue(tagged.contains(highlightRule.cssClassName))
    }

    // MARK: - F3: N-up Renderer

    func test_nUpRendererComposesExpectedSheetCounts() throws {
        let source = try makeSyntheticPDF(pageCount: 5)

        let oneUp = try PDFAttachmentNUpRenderer.renderNUp(sourcePDFData: source, pagesPerSheet: .one)
        let twoUp = try PDFAttachmentNUpRenderer.renderNUp(sourcePDFData: source, pagesPerSheet: .two)
        let fourUp = try PDFAttachmentNUpRenderer.renderNUp(sourcePDFData: source, pagesPerSheet: .four)
        let sixUp = try PDFAttachmentNUpRenderer.renderNUp(sourcePDFData: source, pagesPerSheet: .six)

        XCTAssertEqual(PDFDocument(data: oneUp)?.pageCount, 5)
        XCTAssertEqual(PDFDocument(data: twoUp)?.pageCount, 3)
        XCTAssertEqual(PDFDocument(data: fourUp)?.pageCount, 2)
        XCTAssertEqual(PDFDocument(data: sixUp)?.pageCount, 1)
    }

    // MARK: - Preview Session Cache

    func test_previewSessionCacheSupportsNUpAndLRUEviction() {
        let cache = PDFPreviewSessionCache(maxRenderedEntries: 2)
        let size = CGSize(width: 595, height: 842)
        let sample = Data([1, 2, 3])

        // N-up cache
        XCTAssertNil(cache.nUpData(for: "att-1", pagesPerSheet: .four, sheetSize: size))
        cache.storeNUpData(sample, for: "att-1", pagesPerSheet: .four, sheetSize: size)
        XCTAssertEqual(cache.nUpData(for: "att-1", pagesPerSheet: .four, sheetSize: size), sample)
        XCTAssertNil(cache.nUpData(for: "att-1", pagesPerSheet: .two, sheetSize: size))

        // LRU eviction (capacity = 2)
        let preset = PDFStylePreset.defaultOriginal
        cache.storeRenderedPDFData(Data([10]), for: "n1", preset: preset)
        cache.storeRenderedPDFData(Data([20]), for: "n2", preset: preset)
        _ = cache.renderedPDFData(for: "n1", preset: preset) // touch n1 so n2 is oldest
        cache.storeRenderedPDFData(Data([30]), for: "n3", preset: preset)

        XCTAssertEqual(cache.renderedPDFData(for: "n1", preset: preset), Data([10]))
        XCTAssertNil(cache.renderedPDFData(for: "n2", preset: preset))
        XCTAssertEqual(cache.renderedPDFData(for: "n3", preset: preset), Data([30]))

        cache.clear()
        XCTAssertNil(cache.renderedPDFData(for: "n1", preset: preset))
    }

    func test_classifierStripsStaleClassesAndAvoidsEmphasisFalsePositives() {
        let strikeRule = ComponentRule(
            name: "Barrato",
            priority: 1,
            conditions: [.hasEmphasis(bold: nil, italic: nil, underline: nil, strikethrough: true)],
            style: .empty
        )
        let prefixRule = ComponentRule(
            name: "Nota",
            priority: 2,
            conditions: [.textPrefix(value: ">>", caseSensitive: true)],
            style: .empty
        )

        // <span should NOT match <s (strikethrough); stale ane-comp-* must be stripped.
        let html = "<p class=\"ane-comp-00000000-0000-0000-0000-000000000999\"><span>Testo normale</span></p><p>>> Nota utile</p>"
        let tagged = PDFComponentClassifier.classifyHTML(html, rules: [strikeRule, prefixRule])

        XCTAssertFalse(tagged.contains("00000000-0000-0000-0000-000000000999"))
        XCTAssertFalse(tagged.contains(strikeRule.cssClassName))
        XCTAssertTrue(tagged.contains(prefixRule.cssClassName))
    }

    func test_structuralSignatureIgnoresStyleOnlyChanges() {
        var rule = ComponentRule(
            name: "Monostile",
            priority: 40,
            conditions: [.originalBlockType(.monostyle)],
            style: .empty
        )
        let before = rule.structuralSignature
        rule.style.lineHeight = 2.0
        rule.style.spaceBeforePt = 18
        rule.style.spaceAfterPt = 24
        XCTAssertEqual(before, rule.structuralSignature)

        rule.enabled = false
        XCTAssertNotEqual(before, rule.structuralSignature)
    }

    func test_normalizeBlocksMergesMonostyleAndWrapsLooseTextInParagraphs() {
        let raw = "<h1>Titolo</h1><br>Prima riga normale<br>>> Esempio speciale<br><pre class=\"ane-monostyle\">let a = 1</pre><br><pre class=\"ane-monostyle\">let b = 2</pre><br>Chiusura"
        let prefixRule = ComponentRule(
            name: "Esempio",
            priority: 1,
            conditions: [.textPrefix(value: ">>", caseSensitive: true)],
            style: .empty
        )
        let tagged = PDFComponentClassifier.classifyHTML(raw, rules: [prefixRule])

        // Loose lines are wrapped into <p>...</p> and matched by prefix rules.
        XCTAssertTrue(tagged.contains("<p>Prima riga normale</p>"))
        XCTAssertTrue(tagged.contains("<p class=\"\(prefixRule.cssClassName)\">>> Esempio speciale</p>"))
        XCTAssertTrue(tagged.contains("<p>Chiusura</p>"))

        // Consecutive <pre class="ane-monostyle"> blocks separated by <br> merge into one.
        let preOccurrences = tagged.components(separatedBy: "<pre").count - 1
        XCTAssertEqual(preOccurrences, 1)
        XCTAssertTrue(tagged.contains("let a = 1\nlet b = 2"))

        // Stray <br> directly after </h1> is removed so spaceAfterPt: 0 really means 0.
        XCTAssertFalse(tagged.contains("</h1><br>"))
    }

    func test_imageTaggingAndCSSOverridesRespectGlobalAndPerImageSizes() {
        let html = "<p><img src=\"data:image/png;base64,AAAA\"></p><img class=\"ane-pdf-attachment-preview\" src=\"data:image/png;base64,BBBB\"><p><img src=\"data:image/png;base64,CCCC\"></p>"
        let tagged = PDFComponentClassifier.classifyHTML(html, rules: [])

        XCTAssertTrue(tagged.contains("data-ane-img-index=\"0\""))
        XCTAssertTrue(tagged.contains("data-ane-img-index=\"1\""))
        XCTAssertFalse(tagged.contains("data-ane-img-index=\"2\""))

        var preset = PDFStylePreset.defaultOriginal
        preset.global.maxImageWidthPercent = 80
        preset.imageWidthOverrides["0"] = 45
        let css = PDFComponentClassifier.generateCSS(for: preset)

        XCTAssertTrue(css.contains("max-width: 80%"))
        XCTAssertTrue(css.contains("img[data-ane-img-index=\"0\"]"))
        XCTAssertTrue(css.contains("width: 45% !important"))
    }

    private func makeSyntheticPDF(pageCount: Int) throws -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 400, height: 300)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            XCTFail("Failed to create synthetic PDF context")
            return Data()
        }
        for i in 0..<pageCount {
            context.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
            let shade = CGFloat(i) / CGFloat(max(1, pageCount))
            context.setFillColor(CGColor(red: shade, green: 0.4, blue: 0.8, alpha: 1))
            context.fill(mediaBox)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }
}
