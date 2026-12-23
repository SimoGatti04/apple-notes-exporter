//
//  PDFPreviewSessionCache.swift
//  Apple Notes Exporter
//
//  Lightweight in-memory cache scoped to a single PDFEditorSheet session.
//  Caches:
//  - Rendered N-up PDF bytes keyed by (attachmentID, pagesPerSheet, sheetSize)
//  - Rendered preview PDF data keyed by (noteID, presetKey) with LRU eviction
//

import CoreGraphics
import Foundation

final class PDFPreviewSessionCache {

    struct NUpKey: Hashable {
        let attachmentID: String
        let pagesPerSheet: Int
        let widthPoints: Int
        let heightPoints: Int
    }

    struct RenderedPDFKey: Hashable {
        let noteID: String
        let presetJSON: Data
    }

    private let maxRenderedEntries: Int
    private var nUpCache: [NUpKey: Data] = [:]
    private var renderedCache: [RenderedPDFKey: Data] = [:]
    private var renderedOrder: [RenderedPDFKey] = []

    init(maxRenderedEntries: Int = 10) {
        self.maxRenderedEntries = max(1, maxRenderedEntries)
    }

    // MARK: - N-up cache

    func nUpData(
        for attachmentID: String,
        pagesPerSheet: PDFPagesPerSheet,
        sheetSize: CGSize
    ) -> Data? {
        let key = NUpKey(
            attachmentID: attachmentID,
            pagesPerSheet: pagesPerSheet.rawValue,
            widthPoints: Int(sheetSize.width.rounded()),
            heightPoints: Int(sheetSize.height.rounded())
        )
        return nUpCache[key]
    }

    func storeNUpData(
        _ data: Data,
        for attachmentID: String,
        pagesPerSheet: PDFPagesPerSheet,
        sheetSize: CGSize
    ) {
        let key = NUpKey(
            attachmentID: attachmentID,
            pagesPerSheet: pagesPerSheet.rawValue,
            widthPoints: Int(sheetSize.width.rounded()),
            heightPoints: Int(sheetSize.height.rounded())
        )
        nUpCache[key] = data
    }

    // MARK: - Rendered preview PDF LRU cache

    func renderedPDFData(for noteID: String, preset: PDFStylePreset?) -> Data? {
        guard let key = makeRenderedKey(noteID: noteID, preset: preset),
              let data = renderedCache[key] else {
            return nil
        }
        // Refresh recency
        renderedOrder.removeAll { $0 == key }
        renderedOrder.append(key)
        return data
    }

    func storeRenderedPDFData(_ data: Data, for noteID: String, preset: PDFStylePreset?) {
        guard let key = makeRenderedKey(noteID: noteID, preset: preset) else { return }
        if renderedCache[key] != nil {
            renderedOrder.removeAll { $0 == key }
        }
        renderedCache[key] = data
        renderedOrder.append(key)

        while renderedOrder.count > maxRenderedEntries {
            let evicted = renderedOrder.removeFirst()
            renderedCache.removeValue(forKey: evicted)
        }
    }

    func clear() {
        nUpCache.removeAll()
        renderedCache.removeAll()
        renderedOrder.removeAll()
    }

    private func makeRenderedKey(noteID: String, preset: PDFStylePreset?) -> RenderedPDFKey? {
        guard let preset else {
            return RenderedPDFKey(noteID: noteID, presetJSON: Data())
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try? encoder.encode(preset) else { return nil }
        return RenderedPDFKey(noteID: noteID, presetJSON: json)
    }
}
