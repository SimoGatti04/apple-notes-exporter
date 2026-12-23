//
//  PDFAttachmentNUpRenderer.swift
//  Apple Notes Exporter
//
//  Vectorially composes attached PDF pages into N-up sheets (1 / 2 / 4 / 6 pages per sheet).
//

import CoreGraphics
import Foundation
import PDFKit

enum PDFAttachmentNUpError: Error, LocalizedError {
    case unreadableSourcePDF
    case emptySourcePDF
    case contextCreationFailed

    var errorDescription: String? {
        switch self {
        case .unreadableSourcePDF:
            return "Impossibile leggere il PDF allegato."
        case .emptySourcePDF:
            return "Il PDF allegato non contiene pagine."
        case .contextCreationFailed:
            return "Impossibile creare il contesto grafico PDF N-up."
        }
    }
}

enum PDFAttachmentNUpRenderer {

    /// Renders `sourcePDFData` into a new vector PDF where each output sheet contains
    /// `pagesPerSheet` pages laid out in a clean grid with borders and margins.
    static func renderNUp(
        sourcePDFData: Data,
        pagesPerSheet: PDFPagesPerSheet,
        sheetSize: CGSize = CGSize(width: 595.28, height: 841.89), // A4 portrait in points
        marginPt: CGFloat = 24,
        gutterPt: CGFloat = 12
    ) throws -> Data {
        guard let sourceDocument = PDFDocument(data: sourcePDFData) else {
            throw PDFAttachmentNUpError.unreadableSourcePDF
        }
        let pageCount = sourceDocument.pageCount
        guard pageCount > 0 else {
            throw PDFAttachmentNUpError.emptySourcePDF
        }

        let isLandscape = sheetSize.width > sheetSize.height
        let (columns, rows) = pagesPerSheet.grid(landscape: isLandscape)
        let perSheet = columns * rows

        let contentWidth = max(1, sheetSize.width - (marginPt * 2) - (gutterPt * CGFloat(columns - 1)))
        let contentHeight = max(1, sheetSize.height - (marginPt * 2) - (gutterPt * CGFloat(rows - 1)))
        let cellWidth = contentWidth / CGFloat(columns)
        let cellHeight = contentHeight / CGFloat(rows)

        let outputData = NSMutableData()
        var mediaBox = CGRect(origin: .zero, size: sheetSize)
        guard let consumer = CGDataConsumer(data: outputData as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw PDFAttachmentNUpError.contextCreationFailed
        }

        var pageIndex = 0
        while pageIndex < pageCount {
            context.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
            context.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            context.fill(mediaBox)

            for slot in 0..<perSheet {
                let currentIndex = pageIndex + slot
                guard currentIndex < pageCount,
                      let pdfPage = sourceDocument.page(at: currentIndex),
                      let pageRef = pdfPage.pageRef else {
                    break
                }

                let col = slot % columns
                let rowFromTop = slot / columns
                let cellX = marginPt + CGFloat(col) * (cellWidth + gutterPt)
                let cellY = sheetSize.height - marginPt - cellHeight - CGFloat(rowFromTop) * (cellHeight + gutterPt)
                let cellRect = CGRect(x: cellX, y: cellY, width: cellWidth, height: cellHeight)

                draw(pageRef: pageRef, fittedIn: cellRect, context: context)
            }

            context.endPDFPage()
            pageIndex += perSheet
        }

        context.closePDF()
        return outputData as Data
    }

    private static func draw(pageRef: CGPDFPage, fittedIn cellRect: CGRect, context: CGContext) {
        let sourceBox = pageRef.getBoxRect(.mediaBox)
        guard sourceBox.width > 0, sourceBox.height > 0 else { return }

        let scale = min(cellRect.width / sourceBox.width, cellRect.height / sourceBox.height)
        let drawWidth = sourceBox.width * scale
        let drawHeight = sourceBox.height * scale
        let drawX = cellRect.minX + (cellRect.width - drawWidth) / 2
        let drawY = cellRect.minY + (cellRect.height - drawHeight) / 2
        let drawRect = CGRect(x: drawX, y: drawY, width: drawWidth, height: drawHeight)

        context.saveGState()
        context.setStrokeColor(CGColor(gray: 0.82, alpha: 1.0))
        context.setLineWidth(0.5)
        context.stroke(drawRect)

        context.clip(to: drawRect)
        context.translateBy(x: drawRect.minX, y: drawRect.minY)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -sourceBox.minX, y: -sourceBox.minY)
        context.drawPDFPage(pageRef)
        context.restoreGState()
    }
}
