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

    func test_splitHTMLForInlineNUpPreservesOrderAndDropsEmptyFragments() {
        let html = """
        <p>Introduzione</p><p><!--ANE_PDF_NUP_SPLIT:pdf-1--></p><p>   </p><br><p>Testo centrale</p><!--ANE_PDF_NUP_SPLIT:pdf-2--><p></p><p>Conclusione</p>
        """
        let tokens = PDFComponentClassifier.splitHTMLForInlineNUp(html)
        XCTAssertEqual(tokens.count, 5)
        XCTAssertEqual(tokens[0], .html("<p>Introduzione</p>"))
        XCTAssertEqual(tokens[1], .pdfAttachment("pdf-1"))
        XCTAssertEqual(tokens[2], .html("<p>Testo centrale</p>"))
        XCTAssertEqual(tokens[3], .pdfAttachment("pdf-2"))
        XCTAssertEqual(tokens[4], .html("<p>Conclusione</p>"))
    }

    func test_inlineNUpCompositionKeepsParagraphOrder() throws {
        let beforeDoc = PDFDocument(data: try makeSyntheticPDF(pageCount: 1))!
        let attachmentSource = try makeSyntheticPDF(pageCount: 4)
        let nUpData = try PDFAttachmentNUpRenderer.renderNUp(sourcePDFData: attachmentSource, pagesPerSheet: .four)
        let nUpDoc = PDFDocument(data: nUpData)!
        let afterDoc = PDFDocument(data: try makeSyntheticPDF(pageCount: 1))!

        let merged = PDFDocument()
        merged.insert(beforeDoc.page(at: 0)!, at: 0)
        for i in 0..<nUpDoc.pageCount {
            merged.insert(nUpDoc.page(at: i)!, at: merged.pageCount)
        }
        merged.insert(afterDoc.page(at: 0)!, at: merged.pageCount)

        // [1 page text before] -> [1 N-up sheet for 4 pages @ 4-up] -> [1 page text after]
        XCTAssertEqual(merged.pageCount, 3)
    }

    func test_presetBackwardCompatibleCodableAndImageAlignmentCSS() async throws {
        var preset = PDFStylePreset.defaultOriginal
        preset.global.imageAlignment = .center
        preset.imageWidthOverrides["0"] = 60
        preset.imageAlignmentOverrides["1"] = .right
        preset.imageWidthOverrides["2"] = 50
        preset.imageHorizontalOffsetOverrides["2"] = 50

        let encoded = try JSONEncoder().encode(preset)
        let decoded = try JSONDecoder().decode(PDFStylePreset.self, from: encoded)
        XCTAssertEqual(decoded.global.imageAlignment, .center)
        XCTAssertEqual(decoded.imageAlignmentOverrides["1"], .right)
        XCTAssertEqual(decoded.imageHorizontalOffsetOverrides["2"], 50)
        XCTAssertEqual(decoded.customizedImageKeys, Set(["0", "1", "2"]))

        let css = PDFComponentClassifier.generateCSS(for: decoded)
        XCTAssertTrue(css.contains("display: block;"))
        XCTAssertTrue(css.contains("margin-left: auto; margin-right: auto;"))
        XCTAssertTrue(css.contains("img[data-ane-img-index=\"1\"]"))
        XCTAssertTrue(css.contains("margin-left: auto !important;\n    margin-right: 0 !important;"))
        // Manual offset 50% of (100 - 50)% = 25%
        XCTAssertTrue(css.contains("img[data-ane-img-index=\"2\"]"))
        XCTAssertTrue(css.contains("margin-left: 25% !important;"))

        // Verify saveAsNewPreset copies all image override dictionaries.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ane-preset-align-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let store = await MainActor.run { () -> PDFPresetStore in
            let s = PDFPresetStore(storageURL: tempURL)
            s.workingPreset = preset
            return s
        }
        let saved = await MainActor.run { store.saveAsNewPreset(name: "Allineato") }
        XCTAssertEqual(saved.imageWidthOverrides, preset.imageWidthOverrides)
        XCTAssertEqual(saved.imageAlignmentOverrides, preset.imageAlignmentOverrides)
        XCTAssertEqual(saved.imageHorizontalOffsetOverrides, preset.imageHorizontalOffsetOverrides)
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
