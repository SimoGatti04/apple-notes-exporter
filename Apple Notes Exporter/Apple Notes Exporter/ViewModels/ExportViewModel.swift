//
//  ExportViewModel.swift
//  Apple Notes Exporter
//
//  Copyright (C) 2026 Konstantin Zaremski
//
//  This program is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
//  This program is distributed in the hope that it will be useful,
//  but WITHOUT ANY WARRANTY; without even the implied warranty of
//  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
//  GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License
//  along with this program. If not, see <https://www.gnu.org/licenses/>.
//

import Foundation
import AppKit
import SwiftUI
import OSLog
import PDFKit
import WebKit

// MARK: - Export Errors

enum ExportError: Error, LocalizedError {
    case pdfGenerationTimeout
    case invalidPDFDestinationDirectory(String)
    case tooManyPDFNameCollisions
    case pdfNavigationFailed(String)
    case invalidGeneratedPDF
    case pdfPrintFailed(String)

    var errorDescription: String? {
        switch self {
        case .pdfGenerationTimeout:
            return "PDF generation exceeded its time limit. This note may contain many large images or corrupted attachments."
        case .invalidPDFDestinationDirectory(let name):
            return "The selected PDF destination is not an existing folder: \(name)"
        case .tooManyPDFNameCollisions:
            return "Could not choose an unused filename for the PDF after 10,000 attempts."
        case .pdfNavigationFailed(let message):
            return "Could not load note content for PDF rendering: \(message)"
        case .invalidGeneratedPDF:
            return "The PDF renderer produced an invalid or empty document."
        case .pdfPrintFailed(let message):
            return "AppKit could not finish PDF printing: \(message)"
        }
    }
}

// MARK: - Export Progress

struct ExportProgress: Equatable {
    var current: Int = 0
    var total: Int = 0
    var message: String = ""
    var percentage: Double {
        guard total > 0 else { return 0 }
        return Double(current) / Double(total)
    }
}

// MARK: - Export Statistics

struct ExportStatistics: Equatable {
    var successfulNotes: Int = 0
    var failedNotes: Int = 0
    var failedAttachments: Int = 0
    var completionDate: Date = Date()
}

// MARK: - Export State

enum ExportState: Equatable {
    case idle
    case exporting(ExportProgress)
    case completed(ExportStatistics)
    case cancelled
    case error(String)

    var isExporting: Bool {
        if case .exporting = self { return true }
        return false
    }
}

// MARK: - Main-actor WebKit navigation completion

@MainActor
private final class PDFNavigationDelegate: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var initialDocumentNavigationAllowed = false

    func load(_ html: String, in webView: WKWebView, baseURL: URL?) async throws {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            guard webView.loadHTMLString(html, baseURL: baseURL) != nil else {
                finish(.failure(ExportError.pdfNavigationFailed("WebKit did not start HTML loading.")))
                return
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        let isInitialLocalDocument = !initialDocumentNavigationAllowed
            && navigationAction.targetFrame?.isMainFrame == true
            && (scheme == "about" || scheme == "file")
        if isInitialLocalDocument {
            initialDocumentNavigationAllowed = true
        }
        decisionHandler(isInitialLocalDocument ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(ExportError.pdfNavigationFailed("The WebKit content process terminated.")))
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}

/// A fresh, ephemeral WebKit configuration for untrusted note HTML. Active
/// content is disabled, and the rule list blocks HTTP(S) loads even if a note
/// contains resource tags outside the expected parser output.
@MainActor
enum PDFWebViewIsolation {
    static let externalResourceBlockingRuleJSON = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#

    static func makeConfiguration() async throws -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false

        let ruleList = try await compileExternalResourceBlockingRule()
        configuration.userContentController.add(ruleList)
        return configuration
    }

    private static var cachedContentRuleList: WKContentRuleList?

    private static func compileExternalResourceBlockingRule() async throws -> WKContentRuleList {
        if let cachedContentRuleList {
            return cachedContentRuleList
        }
        return try await withCheckedThrowingContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "AppleNotesExporterPDFNoHTTP-v1",
                encodedContentRuleList: externalResourceBlockingRuleJSON
            ) { ruleList, error in
                if let ruleList {
                    cachedContentRuleList = ruleList
                    continuation.resume(returning: ruleList)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(throwing: ExportError.pdfNavigationFailed(
                        "WebKit did not create the PDF resource policy."
                    ))
                }
            }
        }
    }
}


/// AppKit/WebKit PDF capture is not safe to overlap. The permit remains held
/// until the print callback completes, including when its waiting task is
/// cancelled, so preview refreshes cannot race an export's pending print.
@MainActor
private final class PDFRenderCoordinator {
    static let shared = PDFRenderCoordinator()

    private var isOccupied = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withExclusiveAccess<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if !isOccupied {
            isOccupied = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            isOccupied = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

final class PDFPrintOperationDelegate: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    @MainActor
    func run(_ operation: NSPrintOperation, window: NSWindow) async throws {
        try await run { _ in
            operation.runModal(
                for: window,
                delegate: self,
                didRun: #selector(printOperationDidRun(_:success:contextInfo:)),
                contextInfo: nil
            )
        }
    }

    /// Shared completion gate. The injected starter is a deterministic test
    /// seam for the interval between AppKit starting a print and invoking its
    /// completion callback. Cancellation does not resume this continuation:
    /// callers remain joined until AppKit confirms printing has stopped.
    func run(_ startOperation: (@escaping (Bool) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()

            startOperation { [weak self] success in
                self?.finish(success: success)
            }
        }
    }

    @objc private func printOperationDidRun(
        _ operation: NSPrintOperation,
        success: Bool,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        // NSPrintOperation may call its delegate on the worker thread when
        // canSpawnSeparateThread is enabled. Resume the continuation without
        // touching actor-isolated or unsynchronized state from that callback.
        finish(success: success)
    }

    private func finish(success: Bool) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()

        guard let continuation else { return }
        if success {
            continuation.resume()
        } else {
            continuation.resume(throwing: ExportError.pdfPrintFailed("The print operation reported failure or cancellation."))
        }
    }
}

// MARK: - Export ViewModel

@MainActor
class ExportViewModel: ObservableObject {
    // MARK: - Published Properties

    @Published var exportState: ExportState = .idle
    @Published var shouldCancel: Bool = false
    @Published var exportLog: [String] = []
    @Published var configurations: ExportConfigurations

    // MARK: - Statistics Tracking

    private var failedNotesCount: Int = 0
    private var failedAttachmentsCount: Int = 0

    /// Pre-allocated note-id -> relative file path map, set at the start of each export.
    /// Used by generateHTML to rewrite applenotes:note/UUID links to real paths.
    private var internalLinkMap: [String: String] = [:]

    /// Attachments that could not be represented self-contained in the current
    /// flat-PDF export. The IDs let multiple diagnostics for one attachment be
    /// reported without inflating the final partial-failure count.
    private var flatPDFIncompleteAttachmentIDs: Set<String> = []
    private var flatPDFVerifiedDataByID: [String: Data] = [:]
    private var flatVerifiedImageDataByID: [String: Data] = [:]
    private var flatPDFPreviewDataByID: [String: Data] = [:]
    private var flatPDFInvalidPDFIDs: Set<String> = []
    private var flatPDFPageCountsByID: [String: Int] = [:]
    private var emitInlinePDFSplitMarkersForCurrentRender: Bool = false
    private var showInlineNUpPreviewCardsForCurrentRender: Bool = false
    private var flatPDFInsertions: [PDFHTMLAttachmentInsertion] = []

    /// WebViews currently owned by structured PDF rendering tasks. Cancellation
    /// and timeout watchers stop navigation, while the task group still waits
    /// for WebKit's PDF callback before releasing each instance.
    private var activePDFWebViews: [UUID: WKWebView] = [:]
    private var activePDFNavigationDelegates: [UUID: PDFNavigationDelegate] = [:]
    private var timedOutPDFRenderIDs: Set<UUID> = []
    private var suppressExportLogMessages = false

    // MARK: - Concurrency Settings

    /// Calculate optimal number of concurrent exports based on system resources
    /// Formula: min(core_count, total_ram_gb_rounded_up / 2)
    /// This balances CPU availability with memory constraints
    private var maxConcurrentExports: Int {
        let coreCount = ProcessInfo.processInfo.processorCount

        // Get total physical memory in bytes
        let totalMemory = ProcessInfo.processInfo.physicalMemory

        // Convert to gigabytes and round up to nearest gigabyte
        let totalMemoryGB = Int(ceil(Double(totalMemory) / 1_073_741_824.0))

        // Calculate memory-based limit (half of available RAM in GB)
        let memoryLimit = max(1, totalMemoryGB / 2)

        // Take the minimum to respect both CPU and memory constraints
        let optimal = min(coreCount, memoryLimit)

        // Ensure at least 1 concurrent task, cap at 16 for safety
        return max(1, min(optimal, 16))
    }

    private let logLock = NSLock()  // Thread-safe logging

    // MARK: - Dependencies

    private let repository: NotesRepository
    private let databasePath: String

    // MARK: - Initialization

    init(repository: NotesRepository = DatabaseNotesRepository(), databasePath: String = defaultNotesDatabasePath()) {
        self.repository = repository
        self.databasePath = resolvedFilePath(databasePath)
        self.configurations = ExportConfigurations.load()
    }

    // MARK: - Configuration Management

    func saveConfigurations() {
        configurations.save()
    }

    // MARK: - Export Operations

    /// Export notes to the specified output directory
    /// Root name used for both the staging folder and the archive.
    static let zipRootName = exportArchiveRootName

    /// A uniquely created, process-owned staging directory in the system temp
    /// area. Only a URL returned by `createFlatPDFStagingDirectory` may be
    /// passed to the matching cleanup helper.
    private static let flatPDFStagingDirectoryPrefix = "apple-notes-exporter-pdf-"
    private static let flatPDFDeliveryStagingDirectoryPrefix = ".apple-notes-exporter-pdf-delivery-"

    private static func createFlatPDFStagingDirectory(
        under temporaryRoot: URL = FileManager.default.temporaryDirectory,
        fileManager: FileManager = .default
    ) throws -> URL {
        let directory = temporaryRoot.appendingPathComponent(
            flatPDFStagingDirectoryPrefix + UUID().uuidString,
            isDirectory: true
        )
        // Do not use `withIntermediateDirectories`: creation must fail closed
        // if this supposedly unique path already belongs to somebody else.
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private static func removeFlatPDFStagingDirectory(
        at directory: URL,
        fileManager: FileManager = .default
    ) throws {
        guard directory.lastPathComponent.hasPrefix(flatPDFStagingDirectoryPrefix) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try fileManager.removeItem(at: directory)
    }

    /// What the finished export actually produced: the archive for a zip
    /// export, otherwise the output folder. The archive name can differ from
    /// the destination the user picked, so the UI cannot infer it.
    @Published var lastExportArtifactURL: URL?

    /// Optional active custom preset (rules, global typography, N-up attachments).
    /// When `nil`, the legacy PDF profile path is preserved unchanged.
    var activePDFPreset: PDFStylePreset?

    /// When true (used only during live preview), skips embedding original PDF
    /// bytes via `PDFEmbeddedFileWriter` to keep preview updates fast.
    var skipPDFFileEmbeddingForPreview: Bool = false

    /// Optional session cache shared across preview updates in `PDFEditorSheet`.
    var previewSessionCache: PDFPreviewSessionCache?


    func exportNotes(
        _ notes: [NotesNote],
        toDirectory destinationURL: URL,
        format: ExportFormat,
        includeAttachments: Bool = true
    ) async {
        // Reset state and clear log for new export
        shouldCancel = false
        exportLog = []
        failedNotesCount = 0
        failedAttachmentsCount = 0
        lastExportArtifactURL = nil
        let startTime = Date()

        // A zip export writes the tree into a staging folder next to where the
        // archive will land, so the archive has a single tidy root and the
        // user's chosen folder is never littered with loose note files. The
        // staging folder is removed once the archive exists.
        let archiveFormat = configurations.incrementalSync ? nil : configurations.archiveFormat
        let makeZip = archiveFormat != nil

        // In zip mode the destination may be the archive the user named in the
        // save panel, or a plain folder if they picked one before switching
        // modes. Either way the archive's own name becomes the root folder
        // inside it, so "Trip Notes.zip" expands to a "Trip Notes" folder.
        // With Single File the destination may be the file the user named in the
        // save panel. Attachments and folder paths still need a directory to work
        // in, and that has to be the file's containing folder: using the file path
        // itself buries the whole tree inside a folder called "Exported Notes.md"
        // and the final write then collides with that folder.
        let singleFileURL: URL? =
            (!makeZip && configurations.concatenateOutput && format.supportsConcatenation)
            ? concatenatedExportURL(destination: destinationURL, format: format)
            : nil

        let archiveURL: URL
        let outputURL: URL
        if makeZip {
            let locations = archiveExportLocations(destination: destinationURL, format: archiveFormat ?? .zip)
            archiveURL = locations.archive
            outputURL = locations.staging
        } else if let singleFileURL {
            archiveURL = singleFileURL
            outputURL = singleFileURL.deletingLastPathComponent()
        } else {
            archiveURL = destinationURL
            outputURL = destinationURL
        }

        do {
            if makeZip {
                try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)
            }
            // Incremental sync: load existing manifest and filter to new/changed notes
            let isSync = configurations.incrementalSync
            // Pruning must be judged against the whole library, not this run's
            // selection, or exporting a subset would delete the files of every
            // note the user did not happen to select this time.
            // nil means "the library is unknown", which suppresses pruning. A
            // failed read must keep that meaning: collapsing it to an empty set
            // would say "the library contains nothing", and every previously
            // exported note would be pruned from disk as deleted.
            var libraryNoteIds: Set<String>?
            if isSync {
                do {
                    libraryNoteIds = Set(try await repository.fetchNotes(includeDeleted: false).map(\.id))
                } catch {
                    libraryNoteIds = nil
                    log("⚠︎ Could not read the full library; deleted notes will not be pruned this run.")
                    Logger.noteExport.warning(
                        "Library read failed during incremental sync; skipping prune: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            let existingManifest = isSync ? SyncManifest.load(from: outputURL) : nil
            let syncTracker: SyncManifestTracker?

            let notesToExport: [NotesNote]
            var activeManifest = existingManifest
            if isSync, var manifest = existingManifest {
                // Repair entries that point somewhere the note no longer
                // belongs. Older versions parked unresolvable notes in
                // "Unknown Folder" and then overwrote them there forever; the
                // same applies to a note moved between folders in Apple Notes.
                let accounts = try await repository.fetchAccounts()
                let folders = try await repository.fetchFolders()
                var accountLookup: [String: String] = [:]
                for account in accounts { accountLookup[account.id] = account.name }
                var folderLookup: [String: NotesFolder] = [:]
                for folder in folders { folderLookup[folder.id] = folder }

                let relocated = healManifestPaths(
                    manifest: &manifest,
                    notes: notes,
                    accountLookup: accountLookup,
                    folderLookup: folderLookup,
                    outputRoot: outputURL
                )
                if !relocated.isEmpty {
                    log("Relocating \(relocated.count) note(s) whose export folder changed")
                }
                activeManifest = manifest

                notesToExport = manifest.notesNeedingExport(from: notes)
                // Start from existing manifest so we preserve entries for unchanged notes
                syncTracker = SyncManifestTracker(manifest: manifest)
                if notesToExport.isEmpty {
                    let removed: [SyncManifest.PrunedNote] = await pruneIfLibraryKnown(
                        tracker: syncTracker!,
                        libraryNoteIds: libraryNoteIds,
                        selected: notes,
                        outputRoot: outputURL
                    )
                    await syncTracker!.finishRun(pruned: removed)
                    let updatedManifest = await syncTracker!.getManifest()
                    try updatedManifest.save(to: outputURL)
                    log("✓ All notes are up to date, nothing to export")
                    exportState = .completed(ExportStatistics(
                        successfulNotes: 0,
                        failedNotes: 0,
                        failedAttachments: 0,
                        completionDate: Date()
                    ))
                    return
                }
                log("Incremental sync: \(notesToExport.count) new/changed notes of \(notes.count) total")
            } else {
                notesToExport = notes
                syncTracker = isSync ? SyncManifestTracker(manifest: .empty()) : nil
            }

            // Start exporting
            exportState = .exporting(ExportProgress(
                current: 0,
                total: notesToExport.count,
                message: isSync ? "Starting incremental sync..." : "Starting export..."
            ))

            // A folder tree can either flatten all notes into the selected
            // destination or preserve their Apple Notes account/folder paths.
            // Sync and concatenated exports have established path semantics and
            // intentionally ignore this presentation preference.
            let hierarchy = try await organizeNotesByHierarchy(notesToExport)
            let usesSingleFileLayout = configurations.concatenateOutput && format.supportsConcatenation
            let folderOrganization: ExportFolderOrganization =
                (isSync || usesSingleFileLayout) ? .asInNotes : configurations.folderOrganization

            // Create the hierarchy only when it will be written. In the flat
            // mode the chosen destination itself is every note's parent folder.
            if singleFileURL == nil && folderOrganization == .asInNotes {
                for (accountName, folders) in hierarchy {
                    let accountURL = outputURL.appendingPathComponent(sanitizeExportFilename(accountName))
                    try FileManager.default.createDirectory(at: accountURL, withIntermediateDirectories: true)

                    for (folderPath, _) in folders {
                        let folderURL = accountURL.appendingPathComponent(folderPath)
                        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
                    }
                }
            }

            // Preserve the old logical paths for concatenation, where no
            // individual per-note document path is actually delivered.
            let placementOrganization = usesSingleFileLayout ? .asInNotes : folderOrganization
            let notesWithPaths = flattenExportHierarchy(
                hierarchy,
                outputRoot: outputURL,
                organization: placementOrganization
            )

            // Pre-allocate filenames so applenotes:note/UUID internal links can be
            // rewritten to actual relative file paths during rendering.
            let simplifiedPairs = notesWithPaths.map { (note: $0.note, folderURL: $0.folderURL) }
            self.internalLinkMap = buildInternalLinkPathMap(
                allNotes: notes,
                notesWithPaths: simplifiedPairs,
                outputRoot: outputURL,
                format: format,
                addDatePrefix: configurations.addDateToFilename,
                dateFormat: configurations.filenameDateFormat.rawValue,
                existingManifest: existingManifest,
                includeAttachments: includeAttachments,
                sharedAttachmentsFolder: configurations.sharedAttachmentsFolder
            )
            defer { self.internalLinkMap = [:] }

            // Check if we should concatenate all notes into a single file
            let canConcatenate = format.supportsConcatenation
            if configurations.concatenateOutput && canConcatenate {
                try await exportNotesConcatenated(
                    notesWithPaths,
                    format: format,
                    includeAttachments: includeAttachments,
                    totalNotes: notesToExport.count,
                    outputURL: outputURL,
                    fileURL: singleFileURL
                        ?? concatenatedExportURL(destination: outputURL, format: format),
                    startTime: startTime
                )
            } else {
                // Export notes concurrently (default behavior)
                try await exportNotesConcurrently(
                    notesWithPaths,
                    format: format,
                    includeAttachments: includeAttachments,
                    totalNotes: notesToExport.count,
                    startTime: startTime,
                    syncTracker: syncTracker,
                    syncManifest: activeManifest,
                    outputRootURL: outputURL
                )
            }

            // Check if export was cancelled before marking as completed
            guard !shouldCancel else {
                // State already set to .cancelled in exportNotesConcurrently
                return
            }

            // Set folder timestamps based on their notes. Single File writes no
            // folder tree, and stamping paths that were never created throws.
            if singleFileURL == nil && folderOrganization == .asInNotes {
                try await setExportFolderTimestamps(hierarchy: hierarchy, outputURL: outputURL)
            }

            // Prune deleted notes from manifest, remove their files, then save.
            if let syncTracker = syncTracker {
                let removed: [SyncManifest.PrunedNote] = await pruneIfLibraryKnown(
                    tracker: syncTracker,
                    libraryNoteIds: libraryNoteIds,
                    selected: notes,
                    outputRoot: outputURL
                )
                await syncTracker.finishRun(pruned: removed)
                let finalManifest = await syncTracker.getManifest()
                try finalManifest.save(to: outputURL)
                log("✓ Sync manifest saved")
            }

            // Not when concatenating: there is no exported tree to index, and
            // outputURL is then the folder the user saved the file into, so
            // this would write an index.html into every directory under it.
            if format == .html && !configurations.concatenateOutput && configurations.html.writeFolderIndexes {
                try writeHTMLFolderIndexes(underRoot: outputURL)
            }

            if makeZip {
                log("Creating \(archiveURL.lastPathComponent)...")
                try createArchive(archiveFormat ?? .zip, at: outputURL, to: archiveURL)
                try? FileManager.default.removeItem(at: outputURL)
                log("✓ Wrote \(archiveURL.lastPathComponent)")
            }

            lastExportArtifactURL = (makeZip || singleFileURL != nil) ? archiveURL : outputURL

            // Export completed successfully
            let successfulNotes = notesToExport.count - failedNotesCount
            exportState = .completed(ExportStatistics(
                successfulNotes: successfulNotes,
                failedNotes: failedNotesCount,
                failedAttachments: failedAttachmentsCount,
                completionDate: Date()
            ))
            Logger.noteExport.info("Export completed: \(successfulNotes) successful, \(self.failedNotesCount) failed notes, \(self.failedAttachmentsCount) failed attachments")

        } catch {
            if makeZip {
                try? FileManager.default.removeItem(at: outputURL)
            }
            exportState = .error(error.localizedDescription)
            Logger.noteExport.error("Export failed: \(error.localizedDescription)")
        }
    }

    /// Export one note as a self-contained PDF into a user-selected folder.
    /// This is an opt-in app path; the existing tree, archive, sync, CLI and
    /// MCP routes continue to use `exportNotes` unchanged.
    static let pdfAttachmentCardCSS = """
    .ane-pdf-attachment-card { display: flex; align-items: center; gap: 10px; max-width: 420px; margin: 9px 0 12px; padding: 8px 10px; border: 1px solid #d1d5db; border-radius: 7px; background: #f8fafc; break-inside: avoid; page-break-inside: avoid; }
    .ane-pdf-attachment-preview { display: block; width: auto; height: auto; max-width: 80px; max-height: 108px; margin: 0 !important; object-fit: contain; border: 1px solid #e5e7eb; border-radius: 3px; box-shadow: none !important; }
    .ane-pdf-attachment-card figcaption { display: grid; grid-template-columns: auto 1fr; align-items: center; gap: 3px 8px; min-width: 0; }
    .ane-pdf-attachment-icon { display: inline-block; padding: 2px 4px; border-radius: 3px; background: #b91c1c; color: white; font: 700 7pt -apple-system, sans-serif; }
    .ane-pdf-attachment-name { overflow-wrap: anywhere; font-size: 9pt; font-weight: 600; }
    .ane-pdf-attachment-status { grid-column: 1 / -1; color: #475569; font-size: 7pt; }
    """

    /// Fetches, validates, and caches PDF attachment bytes/thumbnails/page-counts for a note
    /// off `@MainActor`, reusing `previewSessionCache` across both Rapida and PDF paginato.
    private func loadVerifiedPDFBundle(
        for note: NotesNote,
        needPreviews: Bool
    ) async throws -> PDFPreviewSessionCache.VerifiedPDFBundle {
        if let cached = previewSessionCache?.verifiedPDFs(for: note.id) {
            if !needPreviews || cached.verifiedDataByID.keys.allSatisfy({ cached.invalidPDFIDs.contains($0) || cached.previewDataByID[$0] != nil }) {
                return cached
            }
        }

        let pdfAttachments = note.attachments.filter { HTMLAttachmentProcessor.isPDFType($0.typeUTI) }
        var bundle = PDFPreviewSessionCache.VerifiedPDFBundle(
            verifiedDataByID: [:],
            previewDataByID: [:],
            invalidPDFIDs: [],
            incompleteAttachmentIDs: [],
            pageCountsByID: [:],
            filenamesByID: [:]
        )

        var totalPDFBytes = 0
        for attachment in pdfAttachments {
            try Task.checkCancellation()
            if shouldCancel { throw CancellationError() }
            let name = attachment.filename ?? attachment.name
            bundle.filenamesByID[attachment.id] = name
            do {
                let data = try await repository.fetchAttachment(id: attachment.id, ownedByNoteID: note.id)
                guard data.count <= PDFEmbeddedFileWriter.maximumAttachmentBytes else {
                    bundle.incompleteAttachmentIDs.insert(attachment.id)
                    log("⚠︎ PDF attachment ‘\(name)’ exceeds the per-file limit and will appear as an unavailable reference.")
                    continue
                }
                let total = totalPDFBytes.addingReportingOverflow(data.count)
                guard !total.overflow, total.partialValue <= PDFEmbeddedFileWriter.maximumTotalAttachmentBytes else {
                    bundle.incompleteAttachmentIDs.insert(attachment.id)
                    log("⚠︎ PDF attachment ‘\(name)’ exceeds the combined attachment limit and will appear as an unavailable reference.")
                    continue
                }
                totalPDFBytes = total.partialValue
                bundle.verifiedDataByID[attachment.id] = data

                let validation = await Task.detached(priority: .userInitiated) { () -> (isValid: Bool, pageCount: Int, preview: Data?) in
                    guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
                        return (false, 0, nil)
                    }
                    let thumb = needPreviews ? HTMLAttachmentProcessor.pdfPreviewData(from: data) : nil
                    return (true, document.pageCount, thumb)
                }.value

                if validation.isValid {
                    bundle.pageCountsByID[attachment.id] = validation.pageCount
                    if let preview = validation.preview {
                        bundle.previewDataByID[attachment.id] = preview
                    }
                } else {
                    bundle.invalidPDFIDs.insert(attachment.id)
                    bundle.incompleteAttachmentIDs.insert(attachment.id)
                    log("⚠︎ PDF attachment ‘\(name)’ appears damaged or locked; its original bytes will be preserved without a preview.")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                bundle.incompleteAttachmentIDs.insert(attachment.id)
                log("⚠︎ PDF attachment ‘\(name)’ is missing or could not be read; an unavailable reference will remain in the note.")
            }
        }

        previewSessionCache?.storeVerifiedPDFs(bundle, for: note.id)
        return bundle
    }

    /// Exports multiple notes as individual standalone PDFs using the active preset,
    /// inline N-up composition, and embedded file writer for every note.
    func exportMultipleStandalonePDFs(
        _ notes: [NotesNote],
        toDirectory destinationDirectory: URL
    ) async {
        shouldCancel = false
        exportLog = []
        failedNotesCount = 0
        failedAttachmentsCount = 0
        exportState = .exporting(ExportProgress(current: 0, total: notes.count, message: "Esportazione di \(notes.count) PDF…"))

        let folderOrg = configurations.folderOrganization
        var folderPathByNoteID: [String: [String]] = [:]
        if folderOrg == .asInNotes,
           let hierarchy = try? await repository.fetchHierarchy(sortBy: .name, foldersOnTop: true) {
            func collect(node: NotesHierarchy.FolderNode, prefix: [String]) {
                let nextPrefix = prefix + [Self.safeFlatPDFBaseName(node.folder.name)]
                for n in node.notes {
                    folderPathByNoteID[n.id] = nextPrefix
                }
                for child in node.subfolders {
                    collect(node: child, prefix: nextPrefix)
                }
            }
            for accountNode in hierarchy.accounts {
                let acctPrefix = [Self.safeFlatPDFBaseName(accountNode.account.name)]
                for folderNode in accountNode.folders {
                    collect(node: folderNode, prefix: acctPrefix)
                }
            }
        }

        var completed = 0
        var successfulNotes = 0
        var totalFailedNotes = 0
        var totalFailedAttachments = 0

        for note in notes {
            if shouldCancel || Task.isCancelled {
                exportState = .cancelled
                return
            }

            let targetDirectory: URL
            if folderOrg == .asInNotes, let components = folderPathByNoteID[note.id], !components.isEmpty {
                targetDirectory = components.reduce(destinationDirectory) { $0.appendingPathComponent($1, isDirectory: true) }
                try? FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
            } else {
                targetDirectory = destinationDirectory
            }

            await exportSingleNotePDF(note, toDirectory: targetDirectory)
            if failedNotesCount == 0 {
                successfulNotes += 1
            }
            totalFailedNotes += failedNotesCount
            totalFailedAttachments += failedAttachmentsCount
            completed += 1
            exportState = .exporting(ExportProgress(
                current: completed,
                total: notes.count,
                message: "Esportata \(completed) di \(notes.count): \(note.title)"
            ))
        }

        failedNotesCount = totalFailedNotes
        failedAttachmentsCount = totalFailedAttachments
        exportState = .completed(ExportStatistics(
            successfulNotes: successfulNotes,
            failedNotes: totalFailedNotes,
            failedAttachments: totalFailedAttachments,
            completionDate: Date()
        ))
    }

    /// Generates processed semantic HTML body (identical to the standalone PDF pipeline:
    /// inline base64 images, tables, PDF attachment cards, link cards) once per note so
    /// the live `WKWebView` preview stays faithful to the paginated PDF while updating instantaneously.
    func generateLivePreviewBodyHTML(for note: NotesNote) async throws -> String {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ane-live-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: staging,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: staging) }

        let mode = activePDFPreset?.attachments.mode ?? .previewCardAndEmbed
        let needPDFThumbnails = (mode == .previewCardAndEmbed || mode == .inlinePages)
        let bundle = try await loadVerifiedPDFBundle(for: note, needPreviews: needPDFThumbnails)

        let previousVerified = flatPDFVerifiedDataByID
        let previousVerifiedImages = flatVerifiedImageDataByID
        let previousPreviews = flatPDFPreviewDataByID
        let previousInvalid = flatPDFInvalidPDFIDs
        let previousPageCounts = flatPDFPageCountsByID
        let previousSplitFlag = emitInlinePDFSplitMarkersForCurrentRender
        let previousPreviewCardFlag = showInlineNUpPreviewCardsForCurrentRender
        let previousAttachmentMode = configurations.pdf.attachmentMode
        defer {
            flatPDFVerifiedDataByID = previousVerified
            flatVerifiedImageDataByID = previousVerifiedImages
            flatPDFPreviewDataByID = previousPreviews
            flatPDFInvalidPDFIDs = previousInvalid
            flatPDFPageCountsByID = previousPageCounts
            emitInlinePDFSplitMarkersForCurrentRender = previousSplitFlag
            showInlineNUpPreviewCardsForCurrentRender = previousPreviewCardFlag
            configurations.pdf.attachmentMode = previousAttachmentMode
        }

        flatPDFVerifiedDataByID = bundle.verifiedDataByID
        flatPDFPreviewDataByID = bundle.previewDataByID
        flatPDFInvalidPDFIDs = bundle.invalidPDFIDs
        flatPDFPageCountsByID = bundle.pageCountsByID
        emitInlinePDFSplitMarkersForCurrentRender = false
        showInlineNUpPreviewCardsForCurrentRender = (mode == .inlinePages)
        configurations.pdf.attachmentMode = (mode == .previewCardAndEmbed) ? .previewAndEmbed : .embedOnly

        var attachmentPaths: [String: String] = [:]
        var verifiedImages: [String: Data] = [:]
        let inlineImageAttachments = note.attachments.filter {
            HTMLAttachmentProcessor.isInlineImageType($0.typeUTI)
                && $0.typeUTI != "com.apple.notes.gallery"
        }
        for imgAtt in inlineImageAttachments {
            if let data = try? await repository.fetchAttachment(id: imgAtt.id, ownedByNoteID: note.id), !data.isEmpty {
                verifiedImages[imgAtt.id] = data
            }
        }
        flatVerifiedImageDataByID = verifiedImages
        if !inlineImageAttachments.isEmpty {
            let result = try await exportNoteAttachments(
                inlineImageAttachments,
                toDirectory: staging,
                outputRoot: staging,
                noteBaseName: Self.safeFlatPDFBaseName(note.title),
                noteTitle: note.title,
                creationDate: note.creationDate,
                modificationDate: note.modificationDate,
                sharedAttachmentsFolder: false,
                repository: repository
            )
            attachmentPaths = result.paths
        }

        var config = configurations.pdf.htmlConfiguration
        config.embedImagesInline = true
        config.linkEmbeddedImages = false

        let pageSize = (activePDFPreset?.global.pageSize ?? configurations.pdf.pageSize).dimensions
        return try await generateHTML(
            for: note,
            config: config,
            forPDF: true,
            attachmentPaths: attachmentPaths,
            exportDirectory: staging,
            pdfPageSize: CGSize(width: pageSize.width, height: pageSize.height),
            pdfMargins: activePDFPreset.map {
                NSEdgeInsets(
                    top: $0.global.margins.topPt,
                    left: $0.global.margins.leftPt,
                    bottom: $0.global.margins.bottomPt,
                    right: $0.global.margins.rightPt
                )
            } ?? config.toNSEdgeInsets(),
            standalonePDF: true,
            bodyOnly: true
        )
    }

    /// Render an in-memory PDF preview through the exact standalone-PDF path
    /// used by export, while keeping its temporary files and diagnostics isolated
    /// from the user's selected destination and from the active export model.
    func generatePDFPreviewData(for note: NotesNote) async throws -> Data {
        if let cached = previewSessionCache?.renderedPDFData(for: note.id, preset: activePDFPreset) {
            return cached
        }

        let previewRenderer = ExportViewModel(repository: repository, databasePath: databasePath)
        previewRenderer.configurations = configurations
        previewRenderer.activePDFPreset = activePDFPreset
        previewRenderer.skipPDFFileEmbeddingForPreview = true
        previewRenderer.previewSessionCache = previewSessionCache
        previewRenderer.suppressExportLogMessages = true

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-notes-exporter-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        await previewRenderer.exportSingleNotePDF(note, toDirectory: directory)
        try Task.checkCancellation()

        switch previewRenderer.exportState {
        case .completed:
            guard let artifactURL = previewRenderer.lastExportArtifactURL,
                  artifactURL.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else {
                throw ExportError.invalidGeneratedPDF
            }
            let data = try Data(contentsOf: artifactURL, options: [.mappedIfSafe])
            guard PDFDocument(data: data)?.pageCount ?? 0 > 0 else {
                throw ExportError.invalidGeneratedPDF
            }
            previewSessionCache?.storeRenderedPDFData(data, for: note.id, preset: activePDFPreset)
            return data
        case .cancelled:
            throw CancellationError()
        case .error(let message):
            throw NSError(
                domain: "AppleNotesExporter.PDFPreview",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        case .idle, .exporting:
            throw ExportError.invalidGeneratedPDF
        }
    }

    func exportSingleNotePDF(
        _ note: NotesNote,
        toDirectory destinationDirectory: URL
    ) async {
        shouldCancel = false
        exportLog = []
        failedNotesCount = 0
        failedAttachmentsCount = 0
        flatPDFIncompleteAttachmentIDs = []
        flatPDFVerifiedDataByID = [:]
        flatPDFPreviewDataByID = [:]
        flatPDFInvalidPDFIDs = []
        flatPDFInsertions = []
        internalLinkMap = [:]
        lastExportArtifactURL = nil
        exportState = .exporting(ExportProgress(current: 0, total: 1, message: "Preparing PDF..."))

        var stagingDirectory: URL?
        defer {
            if let stagingDirectory {
                do {
                    try Self.removeFlatPDFStagingDirectory(at: stagingDirectory)
                } catch {
                    log("⚠︎ Could not remove this export's temporary PDF files: \(error.localizedDescription)")
                }
            }
            internalLinkMap = [:]
            flatPDFVerifiedDataByID = [:]
            flatPDFPreviewDataByID = [:]
            flatPDFInvalidPDFIDs = []
            flatPDFInsertions = []
        }

        do {
            try Task.checkCancellation()

            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: destinationDirectory.path,
                isDirectory: &isDirectory
            ), isDirectory.boolValue else {
                throw ExportError.invalidPDFDestinationDirectory(destinationDirectory.lastPathComponent)
            }

            let staging = try Self.createFlatPDFStagingDirectory()
            stagingDirectory = staging
            log("Staging this single-note PDF in a private temporary directory")

            var uniquePDFAttachments: [NotesAttachment] = []
            var seenPDFAttachmentIDs = Set<String>()
            for attachment in note.attachments where HTMLAttachmentProcessor.isPDFType(attachment.typeUTI) {
                if seenPDFAttachmentIDs.insert(attachment.id).inserted {
                    uniquePDFAttachments.append(attachment)
                }
            }
            var totalPDFBytes = 0
            for attachment in uniquePDFAttachments {
                try Task.checkCancellation()
                if shouldCancel { throw CancellationError() }
                let name = attachment.filename ?? attachment.name
                do {
                    let data = try await repository.fetchAttachment(id: attachment.id, ownedByNoteID: note.id)
                    guard data.count <= PDFEmbeddedFileWriter.maximumAttachmentBytes else {
                        flatPDFIncompleteAttachmentIDs.insert(attachment.id)
                        log("⚠︎ PDF attachment ‘\(name)’ exceeds the per-file limit and will appear as an unavailable reference.")
                        continue
                    }
                    let total = totalPDFBytes.addingReportingOverflow(data.count)
                    guard !total.overflow, total.partialValue <= PDFEmbeddedFileWriter.maximumTotalAttachmentBytes else {
                        flatPDFIncompleteAttachmentIDs.insert(attachment.id)
                        log("⚠︎ PDF attachment ‘\(name)’ exceeds the combined attachment limit and will appear as an unavailable reference.")
                        continue
                    }
                    totalPDFBytes = total.partialValue
                    flatPDFVerifiedDataByID[attachment.id] = data

                    if let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 {
                        log("Verified original PDF bytes for ‘\(name)’; the attachment’s pages will not be added to the note PDF.")
                        if configurations.pdf.attachmentMode == .previewAndEmbed {
                            if let preview = HTMLAttachmentProcessor.pdfPreviewData(from: data) {
                                flatPDFPreviewDataByID[attachment.id] = preview
                            } else {
                                log("⚠︎ A compact preview could not be rendered for ‘\(name)’; the original file will still be embedded.")
                            }
                        }
                    } else {
                        flatPDFInvalidPDFIDs.insert(attachment.id)
                        flatPDFIncompleteAttachmentIDs.insert(attachment.id)
                        log("⚠︎ PDF attachment ‘\(name)’ appears damaged or locked; its original bytes will be embedded without a preview, but the reader may not open it.")
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    flatPDFIncompleteAttachmentIDs.insert(attachment.id)
                    log("⚠︎ PDF attachment ‘\(name)’ is missing or could not be read; an unavailable reference will remain in the note.")
                }
            }

            var attachmentPaths: [String: String] = [:]
            let inlineImageAttachments = note.attachments.filter {
                HTMLAttachmentProcessor.isInlineImageType($0.typeUTI)
                    && $0.typeUTI != "com.apple.notes.gallery"
            }
            if !inlineImageAttachments.isEmpty {
                // Stage only image sources that may be needed to render inline.
                // Other files are not delivered by this single-PDF mode and must
                // not be logged as exported before their staging copy is deleted.
                let attachmentResult = try await exportNoteAttachments(
                    inlineImageAttachments,
                    toDirectory: staging,
                    outputRoot: staging,
                    noteBaseName: Self.safeFlatPDFBaseName(note.title),
                    noteTitle: note.title,
                    creationDate: note.creationDate,
                    modificationDate: note.modificationDate,
                    sharedAttachmentsFolder: false,
                    repository: repository
                )
                attachmentPaths = attachmentResult.paths
                for event in attachmentResult.events {
                    let message = event.message
                        .replacingOccurrences(of: "Exported attachment:", with: "Prepared temporary inline image source:")
                        .replacingOccurrences(of: "Failed to export attachment -", with: "Could not prepare a temporary inline image source -")
                    log(message)
                }
            }

            try Task.checkCancellation()
            if shouldCancel { throw CancellationError() }

            let pdfConfig = configurations.pdf
            let basePageSize = (activePDFPreset?.global.pageSize ?? pdfConfig.pageSize).dimensions
            let pageSizeCG: CGSize = {
                if activePDFPreset?.global.orientation == .landscape {
                    return CGSize(width: max(basePageSize.width, basePageSize.height), height: min(basePageSize.width, basePageSize.height))
                }
                return CGSize(width: basePageSize.width, height: basePageSize.height)
            }()
            let pdfHTMLConfig = pdfConfig.htmlConfiguration
            var standaloneHTMLConfig = pdfHTMLConfig
            // A final PDF must not rely on images in the temporary staging
            // folder or on user preferences that disable inline images.
            standaloneHTMLConfig.embedImagesInline = true
            standaloneHTMLConfig.linkEmbeddedImages = false

            let html = try await generateHTML(
                for: note,
                config: standaloneHTMLConfig,
                forPDF: true,
                attachmentPaths: attachmentPaths,
                exportDirectory: staging,
                pdfPageSize: pageSizeCG,
                pdfMargins: activePDFPreset.map {
                    NSEdgeInsets(
                        top: $0.global.margins.topPt,
                        left: $0.global.margins.leftPt,
                        bottom: $0.global.margins.bottomPt,
                        right: $0.global.margins.rightPt
                    )
                } ?? standaloneHTMLConfig.toNSEdgeInsets(),
                standalonePDF: true
            )

            let stagedPDF = staging.appendingPathComponent("rendered.pdf")
            var stagedPDFForDelivery = stagedPDF
            let shouldSplitInlineNUp = activePDFPreset?.attachments.mode == .inlinePages
                && html.contains(HTMLAttachmentProcessor.inlinePDFSplitMarkerPrefix)

            if shouldSplitInlineNUp, let preset = activePDFPreset {
                log("Rendering standalone PDF with inline N-up PDF attachments...")
                let headPrefix: String
                let bodyContent: String
                if let mainStart = html.range(of: "<main class=\"ane-content\" id=\"ane-content\">"),
                   let mainEnd = html.range(of: "</main>", options: .backwards, range: mainStart.upperBound..<html.endIndex) {
                    headPrefix = String(html[..<mainStart.lowerBound])
                    bodyContent = String(html[mainStart.upperBound..<mainEnd.lowerBound])
                } else {
                    headPrefix = ""
                    bodyContent = html
                }

                let tokens = PDFComponentClassifier.splitHTMLForInlineNUp(bodyContent)
                let composedDocument = PDFDocument()
                var insertionsByID: [String: PDFHTMLAttachmentInsertion] = [:]
                for insertion in flatPDFInsertions where insertionsByID[insertion.attachmentID] == nil {
                    insertionsByID[insertion.attachmentID] = insertion
                }

                var partIndex = 0
                var insertedNUpPages = 0
                for token in tokens {
                    try Task.checkCancellation()
                    if shouldCancel { throw CancellationError() }

                    switch token {
                    case .html(let fragment):
                        let partHTML = headPrefix.isEmpty
                            ? fragment
                            : "\(headPrefix)<main class=\"ane-content\" id=\"ane-content\">\(fragment)</main></body></html>"
                        let partURL = staging.appendingPathComponent("part-\(partIndex).pdf")
                        partIndex += 1
                        let paginatedPart = pdfHTMLWithPageGeometry(partHTML, pageSize: pageSizeCG)
                        try await renderPDFHTML(
                            paginatedPart,
                            to: partURL,
                            pageSize: pageSizeCG,
                            margins: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
                        )
                        if let partDoc = PDFDocument(url: partURL) {
                            for idx in 0..<partDoc.pageCount {
                                if let page = partDoc.page(at: idx) {
                                    composedDocument.insert(page, at: composedDocument.pageCount)
                                }
                            }
                        }

                    case .pdfAttachment(let attachmentID):
                        guard let insertion = insertionsByID[attachmentID] else {
                            flatPDFIncompleteAttachmentIDs.insert(attachmentID)
                            log("⚠︎ Inline N-up attachment '\(attachmentID)' was missing from verified insertions.")
                            continue
                        }
                        do {
                            let nUpData: Data
                            if let cached = previewSessionCache?.nUpData(
                                for: insertion.attachmentID,
                                pagesPerSheet: preset.attachments.pagesPerSheet,
                                sheetSize: pageSizeCG
                            ) {
                                nUpData = cached
                            } else {
                                let rendered = try await Task.detached(priority: .userInitiated) {
                                    try PDFAttachmentNUpRenderer.renderNUp(
                                        sourcePDFData: insertion.data,
                                        pagesPerSheet: preset.attachments.pagesPerSheet,
                                        sheetSize: pageSizeCG
                                    )
                                }.value
                                previewSessionCache?.storeNUpData(
                                    rendered,
                                    for: insertion.attachmentID,
                                    pagesPerSheet: preset.attachments.pagesPerSheet,
                                    sheetSize: pageSizeCG
                                )
                                nUpData = rendered
                            }
                            guard let nUpDoc = PDFDocument(data: nUpData), nUpDoc.pageCount > 0 else {
                                throw PDFAttachmentNUpError.unreadableSourcePDF
                            }
                            for idx in 0..<nUpDoc.pageCount {
                                if let page = nUpDoc.page(at: idx) {
                                    composedDocument.insert(page, at: composedDocument.pageCount)
                                    insertedNUpPages += 1
                                }
                            }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            flatPDFIncompleteAttachmentIDs.insert(insertion.attachmentID)
                            log("⚠︎ Failed to render inline N-up PDF '\(insertion.filename)': \(error.localizedDescription)")
                        }
                    }
                }

                guard composedDocument.pageCount > 0, composedDocument.write(to: stagedPDF) else {
                    throw ExportError.invalidGeneratedPDF
                }
                log("Composed inline N-up PDF with \(composedDocument.pageCount) page(s) (\(insertedNUpPages) N-up sheet(s)).")
            } else {
                log("Rendering standalone PDF...")
                let paginatedHTML = pdfHTMLWithPageGeometry(html, pageSize: pageSizeCG)
                try await renderPDFHTML(
                    paginatedHTML,
                    to: stagedPDF,
                    pageSize: pageSizeCG,
                    margins: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
                )
            }

            let shouldEmbedOriginalFiles = !skipPDFFileEmbeddingForPreview && (activePDFPreset.map {
                $0.attachments.mode != .inlinePages || $0.attachments.keepOriginalEmbedded
            } ?? true)

            if shouldEmbedOriginalFiles && !flatPDFInsertions.isEmpty {
                try Task.checkCancellation()
                if shouldCancel { throw CancellationError() }
                let attachedPDF = staging.appendingPathComponent("rendered-with-attachments.pdf")
                let result = try PDFEmbeddedFileWriter.addAttachments(
                    flatPDFInsertions,
                    to: stagedPDFForDelivery,
                    writingTo: attachedPDF
                ) {
                    try Task.checkCancellation()
                    if self.shouldCancel { throw CancellationError() }
                }
                guard let renderedDocument = PDFDocument(url: stagedPDFForDelivery),
                      result.pageCount == renderedDocument.pageCount else {
                    throw PDFEmbeddedFileWriterError.invalidOutputPDF
                }
                stagedPDFForDelivery = attachedPDF
                log("Embedded \(result.embeddedFileCount) unique PDF attachment(s); note page count remains \(result.pageCount).")
            }

            try Task.checkCancellation()
            if shouldCancel { throw CancellationError() }

            try setExportFileTimestamps(
                stagedPDFForDelivery,
                creationDate: note.creationDate,
                modificationDate: note.modificationDate
            )

            let finalURL = try Self.moveFlatPDFWithoutOverwriting(
                stagedPDFForDelivery,
                noteTitle: note.title,
                toDirectory: destinationDirectory
            )
            // The defer removes staged image sources on every exit path, after
            // the final PDF has been moved out of the private staging folder.
            // Record delivery first so cleanup errors do not falsely imply the
            // final PDF itself was not written.
            lastExportArtifactURL = finalURL
            failedAttachmentsCount = flatPDFIncompleteAttachmentIDs.count

            if failedAttachmentsCount > 0 {
                log("⚠︎ PDF created with \(failedAttachmentsCount) attachment(s) not fully preserved; see attachment warnings above.")
            }
            log("✓ Wrote standalone PDF: \(finalURL.lastPathComponent)")
            exportState = .completed(ExportStatistics(
                successfulNotes: 1,
                failedNotes: 0,
                failedAttachments: failedAttachmentsCount,
                completionDate: Date()
            ))
        } catch is CancellationError {
            exportState = .cancelled
            log("Export cancelled; temporary PDF files will be removed")
        } catch {
            failedNotesCount = 1
            exportState = .error(error.localizedDescription)
            log("✗ Failed to export standalone PDF for '\(note.title)': \(error.localizedDescription)")
            if !suppressExportLogMessages {
                Logger.noteExport.error("Standalone PDF export failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Render and atomically write a PDF using a WebKit view owned by this
    /// main-actor-isolated export. HtmlToPdf's renderer enters its dependency
    /// cache from a task-group worker; under Xcode 27's XCTest context this
    /// crashes while reflecting Swift Testing's current Test.ID. Keeping
    /// WebKit creation, navigation, and PDF capture on MainActor avoids that
    /// dependency path and gives this export explicit ownership of the view.
    ///
    /// The timeout/cancellation tasks are structured: on either event they
    /// stop outstanding navigation and cancel the render child, but leaving
    /// this scope also waits for AppKit's in-flight print callback. AppKit
    /// exposes no cancellation method for a running NSPrintOperation, so a
    /// cancellation can take until printing completes. The PDF is written only after
    /// that callback completes, cancellation is rechecked, and PDFKit validates
    /// the resulting document. This avoids abandoned render tasks and partial
    /// output files. If WebKit is unresponsive during PDF capture, cancellation
    /// may take until WebKit completes; we deliberately do not return while it
    /// can still be rendering.
    private func renderPDFHTML(
        _ html: String,
        to url: URL,
        pageSize: CGSize,
        margins: NSEdgeInsets,
        baseURL: URL? = nil,
        timeoutSeconds: UInt64 = 60
    ) async throws {
        try await PDFRenderCoordinator.shared.withExclusiveAccess {
            try await self.renderPDFHTMLExclusive(
                html,
                to: url,
                pageSize: pageSize,
                margins: margins,
                baseURL: baseURL,
                timeoutSeconds: timeoutSeconds
            )
        }
    }

    private func renderPDFHTMLExclusive(
        _ html: String,
        to url: URL,
        pageSize: CGSize,
        margins: NSEdgeInsets,
        baseURL: URL?,
        timeoutSeconds: UInt64
    ) async throws {
        try Task.checkCancellation()
        if shouldCancel { throw CancellationError() }

        let renderID = UUID()
        let timeoutNanoseconds = timeoutSeconds.multipliedReportingOverflow(by: 1_000_000_000)
        let timeout = timeoutNanoseconds.overflow ? UInt64.max : timeoutNanoseconds.partialValue
        let pdfData: Data
        do {
            pdfData = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask { @MainActor in
                    try await self.createPDFData(
                        html,
                        pageSize: pageSize,
                        margins: margins,
                        baseURL: baseURL,
                        renderID: renderID
                    )
                }
                group.addTask { [weak self] in
                    try await Task.sleep(nanoseconds: timeout)
                    await self?.markPDFRenderTimedOutAndStop(renderID)
                    throw ExportError.pdfGenerationTimeout
                }
                group.addTask { [weak self] in
                    do {
                        while true {
                            try Task.checkCancellation()
                            guard let self else { throw CancellationError() }
                            if await self.isPDFCancellationRequested() {
                                await self.stopPDFRender(renderID)
                                throw CancellationError()
                            }
                            try await Task.sleep(nanoseconds: 50_000_000)
                        }
                    } catch {
                        // Task.sleep itself throws on cancellation. Always
                        // stop this render before the task-group joins it.
                        await self?.stopPDFRender(renderID)
                        throw error
                    }
                }

                guard let data = try await group.next() else {
                    throw ExportError.invalidGeneratedPDF
                }
                group.cancelAll()
                return data
            }
        } catch {
            if timedOutPDFRenderIDs.remove(renderID) != nil {
                throw ExportError.pdfGenerationTimeout
            }
            if Task.isCancelled || shouldCancel { throw CancellationError() }
            throw error
        }
        if timedOutPDFRenderIDs.remove(renderID) != nil {
            throw ExportError.pdfGenerationTimeout
        }

        try Task.checkCancellation()
        if shouldCancel { throw CancellationError() }
        guard let document = PDFDocument(data: pdfData), document.pageCount > 0 else {
            throw ExportError.invalidGeneratedPDF
        }
        try Task.checkCancellation()
        if shouldCancel { throw CancellationError() }
        try pdfData.write(to: url, options: .atomic)
    }

    @MainActor
    private func createPDFData(
        _ html: String,
        pageSize: CGSize,
        margins: NSEdgeInsets,
        baseURL: URL?,
        renderID: UUID
    ) async throws -> Data {
        try Task.checkCancellation()
        if shouldCancel { throw CancellationError() }

        let webViewConfiguration = try await PDFWebViewIsolation.makeConfiguration()
        let webView = WKWebView(
            frame: CGRect(origin: .zero, size: pageSize),
            configuration: webViewConfiguration
        )
        let navigationDelegate = PDFNavigationDelegate()
        activePDFWebViews[renderID] = webView
        activePDFNavigationDelegates[renderID] = navigationDelegate
        webView.navigationDelegate = navigationDelegate
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            activePDFNavigationDelegates.removeValue(forKey: renderID)
            activePDFWebViews.removeValue(forKey: renderID)
        }

        try await navigationDelegate.load(html, in: webView, baseURL: baseURL)
        try Task.checkCancellation()
        if shouldCancel { throw CancellationError() }

        // WKWebView.pdf(configuration:) captures a rectangle and clips a long
        // document instead of invoking automatic print pagination. Use the
        // same WebKit/AppKit print path as HtmlToPdf, but directly here: this
        // avoids its dependency-backed WebViewPool lookup while retaining the
        // configured page size, margins, pagination, selectable text, and
        // original data-URI images.
        let renderDirectory = try Self.createFlatPDFStagingDirectory()
        defer {
            do {
                try Self.removeFlatPDFStagingDirectory(at: renderDirectory)
            } catch {
                log("⚠︎ Could not remove this PDF render's temporary files: \(error.localizedDescription)")
            }
        }
        let renderedURL = renderDirectory.appendingPathComponent("rendered.pdf")
        let printInfo = NSPrintInfo(dictionary: [
            .jobDisposition: NSPrintInfo.JobDisposition.save,
            .jobSavingURL: renderedURL,
            .allPages: true,
            .topMargin: margins.top,
            .bottomMargin: margins.bottom,
            .leftMargin: margins.left,
            .rightMargin: margins.right,
            .paperSize: pageSize,
            .verticalPagination: NSNumber(value: NSPrintInfo.PaginationMode.automatic.rawValue)
        ])
        let operation = webView.printOperation(with: printInfo)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.canSpawnSeparateThread = true
        log("Printing standalone PDF pages...")
        let printDelegate = PDFPrintOperationDelegate()
        try await printDelegate.run(operation, window: webView.window ?? NSWindow())
        try Task.checkCancellation()
        if shouldCancel { throw CancellationError() }
        guard let document = PDFDocument(url: renderedURL), document.pageCount > 0 else {
            throw ExportError.invalidGeneratedPDF
        }
        return try Data(contentsOf: renderedURL)
    }

    @MainActor
    private func isPDFCancellationRequested() -> Bool {
        shouldCancel
    }

    @MainActor
    private func markPDFRenderTimedOutAndStop(_ renderID: UUID) {
        timedOutPDFRenderIDs.insert(renderID)
        // AppKit exposes no cancel method for a running NSPrintOperation. Stop
        // navigation immediately; if printing has started, the structured
        // render child remains joined until its print callback completes.
        stopPDFRender(renderID)
    }

    @MainActor
    private func stopPDFRender(_ renderID: UUID) {
        activePDFNavigationDelegates[renderID]?.cancel()
        activePDFWebViews[renderID]?.stopLoading()
    }

    /// Add explicit print-page geometry without changing the shared legacy HTML
    /// wrapper used by HTML, CLI, or MCP exporters.
    private func pdfHTMLWithPageGeometry(
        _ html: String,
        pageSize: CGSize
    ) -> String {
        func points(_ value: CGFloat) -> String { String(Double(value)) }
        let pageStyle = """
        <style id="ane-standalone-pdf-page">
        @page { size: \(points(pageSize.width))pt \(points(pageSize.height))pt; }
        </style>
        """
        if let headEnd = html.range(of: "</head>", options: .caseInsensitive) {
            var output = html
            output.insert(contentsOf: pageStyle, at: headEnd.lowerBound)
            return output
        }
        if let bodyEnd = html.range(of: "</body>", options: .caseInsensitive) {
            var output = html
            output.insert(contentsOf: pageStyle, at: bodyEnd.lowerBound)
            return output
        }
        return pageStyle + html
    }

    static func moveFlatPDFWithoutOverwriting(
        _ stagedPDF: URL,
        noteTitle: String,
        toDirectory destinationDirectory: URL
    ) throws -> URL {
        let fileManager = FileManager.default
        let deliveryStagingDirectory = destinationDirectory.appendingPathComponent(
            flatPDFDeliveryStagingDirectoryPrefix + UUID().uuidString,
            isDirectory: true
        )
        // Build a private, same-volume delivery stage. The main renderer can
        // stage under the system temp directory (which may be on another
        // volume); this final sibling move is therefore a rename, not a
        // cross-volume copy that could expose a partially written destination.
        try fileManager.createDirectory(
            at: deliveryStagingDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fileManager.removeItem(at: deliveryStagingDirectory) }

        let directoryPermissions = try fileManager.attributesOfItem(atPath: deliveryStagingDirectory.path)[.posixPermissions] as? NSNumber
        guard let directoryPermissions, directoryPermissions.intValue & 0o077 == 0 else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey: "The destination volume cannot provide private staging for an atomic PDF write."]
            )
        }
        let stagedPermissions = try fileManager.attributesOfItem(atPath: stagedPDF.path)[.posixPermissions] as? NSNumber
        let deliveryPDF = deliveryStagingDirectory.appendingPathComponent("payload.pdf")
        try fileManager.copyItem(at: stagedPDF, to: deliveryPDF)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: deliveryPDF.path)
        let filePermissions = try fileManager.attributesOfItem(atPath: deliveryPDF.path)[.posixPermissions] as? NSNumber
        guard let filePermissions, filePermissions.intValue & 0o077 == 0 else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey: "The destination volume cannot protect the staged PDF during atomic delivery."]
            )
        }
        if let stagedPermissions {
            // Restore the renderer's normal output mode while the file is still
            // inaccessible inside the private directory; preserve normal user
            // access on the delivered PDF instead of forcing it to 0600.
            try fileManager.setAttributes([.posixPermissions: stagedPermissions.intValue], ofItemAtPath: deliveryPDF.path)
        }

        let baseName = safeFlatPDFBaseName(noteTitle)

        for collisionNumber in 1...10_000 {
            let filename = collisionNumber == 1
                ? "\(baseName).pdf"
                : "\(baseName) (\(collisionNumber)).pdf"
            let destination = destinationDirectory.appendingPathComponent(filename)
            guard !fileManager.fileExists(atPath: destination.path) else { continue }

            do {
                // Both paths are on the destination volume. FileManager refuses
                // an existing destination, so the completed file appears in a
                // single same-volume move and never replaces a user's PDF.
                try fileManager.moveItem(at: deliveryPDF, to: destination)
                try? fileManager.removeItem(at: stagedPDF)
                return destination
            } catch {
                // A competing export may have claimed the same name after
                // the preflight check. Retry only if that exact path now
                // exists; propagate unrelated I/O and permission failures.
                if fileManager.fileExists(atPath: destination.path) { continue }
                throw error
            }
        }

        throw ExportError.tooManyPDFNameCollisions
    }

    private static func safeFlatPDFBaseName(_ title: String) -> String {
        let sanitized = sanitizeExportFilename(title).trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? "Untitled Note" : sanitized
    }

    /// Export notes concurrently using TaskGroup
    private func exportNotesConcurrently(
        _ notesWithPaths: [(note: NotesNote, folderURL: URL, folderName: String, accountName: String)],
        format: ExportFormat,
        includeAttachments: Bool,
        totalNotes: Int,
        startTime: Date,
        syncTracker: SyncManifestTracker? = nil,
        syncManifest: SyncManifest? = nil,
        outputRootURL: URL? = nil
    ) async throws {
        let tracker = ExportProgressTracker()

        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = notesWithPaths.makeIterator()
            var activeTaskCount = 0

            // Launch initial batch of concurrent exports
            while activeTaskCount < maxConcurrentExports, let noteWithPath = iterator.next() {
                let overridePath = syncManifest?.existingPath(for: noteWithPath.note.id)
                group.addTask {
                    await self.exportNoteConcurrently(
                        noteWithPath.note,
                        toDirectory: noteWithPath.folderURL,
                        format: format,
                        includeAttachments: includeAttachments,
                        tracker: tracker,
                        syncTracker: syncTracker,
                        overrideRelativePath: overridePath,
                        outputRootURL: outputRootURL,
                        folderName: noteWithPath.folderName,
                        accountName: noteWithPath.accountName
                    )
                }
                activeTaskCount += 1
            }

            // Process completed tasks and launch new ones
            for try await _ in group {
                // Check for cancellation
                if shouldCancel {
                    group.cancelAll()
                    exportState = .cancelled
                    Logger.noteExport.info("Export cancelled by user")
                    return
                }

                // Update progress
                let stats = await tracker.getStats()
                let completed = stats.completed

                // Update stats on main actor
                failedNotesCount = stats.failedNotes
                failedAttachmentsCount = stats.failedAttachments

                // Calculate time remaining
                let elapsedTime = Date().timeIntervalSince(startTime)
                let timePerNote = elapsedTime / Double(completed)
                let remainingNotes = totalNotes - completed
                let estimatedRemaining = timePerNote * Double(remainingNotes)

                // Update progress message
                let message = completed >= 10
                    ? "Exporting notes \(completed) of \(totalNotes) (\(formatTimeRemaining(estimatedRemaining)) remaining)"
                    : "Exporting notes \(completed) of \(totalNotes)"

                exportState = .exporting(ExportProgress(
                    current: completed,
                    total: totalNotes,
                    message: message
                ))

                // Launch next task if available
                if let noteWithPath = iterator.next() {
                    let overridePath = syncManifest?.existingPath(for: noteWithPath.note.id)
                    group.addTask {
                        await self.exportNoteConcurrently(
                            noteWithPath.note,
                            toDirectory: noteWithPath.folderURL,
                            format: format,
                            includeAttachments: includeAttachments,
                            tracker: tracker,
                            syncTracker: syncTracker,
                            overrideRelativePath: overridePath,
                            outputRootURL: outputRootURL,
                            folderName: noteWithPath.folderName,
                            accountName: noteWithPath.accountName
                        )
                    }
                }
            }
        }
    }

    /// Export all notes concatenated into a single file
    private func exportNotesConcatenated(
        _ notesWithPaths: [(note: NotesNote, folderURL: URL, folderName: String, accountName: String)],
        format: ExportFormat,
        includeAttachments: Bool,
        totalNotes: Int,
        outputURL: URL,
        fileURL: URL,
        startTime: Date
    ) async throws {
        var contentParts: [String] = []

        for (index, noteWithPath) in notesWithPaths.enumerated() {
            guard !shouldCancel else {
                exportState = .cancelled
                Logger.noteExport.info("Export cancelled by user")
                return
            }

            let note = noteWithPath.note

            exportState = .exporting(ExportProgress(
                current: index,
                total: totalNotes,
                message: "Processing note \(index + 1) of \(totalNotes)..."
            ))

            do {
                // Export attachments if needed (into the output root directory)
                var attachmentPaths: [String: String] = [:]
                if includeAttachments && note.hasAttachments {
                    let attachments = try await exportNoteAttachments(
                        note.attachments,
                        toDirectory: outputURL,
                        outputRoot: outputURL,
                        noteBaseName: note.sanitizedFileName,
                        noteTitle: note.title,
                        creationDate: note.creationDate,
                        modificationDate: note.modificationDate,
                        sharedAttachmentsFolder: configurations.sharedAttachmentsFolder,
                        repository: repository
                    )
                    attachmentPaths = attachments.paths
                    failedAttachmentsCount += attachments.failures
                    for event in attachments.events { log(event.message) }
                }

                // Generate content for this note
                let content = try await generateContent(
                    for: note,
                    format: format,
                    attachmentPaths: attachmentPaths,
                    exportDirectory: outputURL,
                    folderName: noteWithPath.folderName,
                    accountName: noteWithPath.accountName,
                    concatenating: true
                )
                contentParts.append(content)
                log("✓ Processed note: \(note.title)")
            } catch {
                failedNotesCount += 1
                log("✗ Failed to process note '\(note.title)': \(error.localizedDescription)")
                Logger.noteExport.error("Failed to process note for concatenation: \(note.title) - \(error.localizedDescription)")
            }
        }

        guard !shouldCancel else {
            exportState = .cancelled
            return
        }

        // Join the notes and apply whatever wrapper the format needs, shared
        // with the CLI so the two cannot describe a format differently.
        let concatenated = ConcatenatedExport.assemble(contentParts, format: format)

        // Write the single concatenated file. The caller resolved the path,
        // since it also had to derive the working directory from it.
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )

        if format == .pdf {
            // For PDF, the concatenated content is HTML — render it
            let pdfConfig = configurations.pdf
            let pageSize = pdfConfig.pageSize.dimensions
            let pageSizeCG = CGSize(width: pageSize.width, height: pageSize.height)
            let marginsNS = pdfConfig.htmlConfiguration.toNSEdgeInsets()
            let paginatedHTML = pdfHTMLWithPageGeometry(
                concatenated,
                pageSize: pageSizeCG
            )
            try await renderPDFHTML(
                paginatedHTML,
                to: fileURL,
                pageSize: pageSizeCG,
                margins: marginsNS,
                baseURL: outputURL,
                timeoutSeconds: UInt64(max(1, totalNotes)) * 60
            )
        } else {
            try concatenated.write(to: fileURL, atomically: true, encoding: .utf8)
        }

        log("✓ Exported concatenated file: \(fileURL.lastPathComponent)")
    }

    /// Export a single note concurrently (non-throwing wrapper for TaskGroup)
    private func exportNoteConcurrently(
        _ note: NotesNote,
        toDirectory directory: URL,
        format: ExportFormat,
        includeAttachments: Bool,
        tracker: ExportProgressTracker,
        syncTracker: SyncManifestTracker? = nil,
        overrideRelativePath: String? = nil,
        outputRootURL: URL? = nil,
        folderName: String? = nil,
        accountName: String? = nil
    ) async {
        do {
            try await exportNoteSafely(
                note,
                toDirectory: directory,
                format: format,
                includeAttachments: includeAttachments,
                tracker: tracker,
                syncTracker: syncTracker,
                overrideRelativePath: overrideRelativePath,
                outputRootURL: outputRootURL,
                folderName: folderName,
                accountName: accountName
            )
            _ = await tracker.noteCompleted()
        } catch {
            await tracker.noteFailed()

            // Build detailed error message for user logs
            var errorDetails = [
                "Note: '\(note.title)'",
                "ID: \(note.id)",
                "Format: \(format.rawValue)",
                "Error: \(error.localizedDescription)"
            ]

            if let nsError = error as NSError? {
                errorDetails.append("Domain: \(nsError.domain)")
                errorDetails.append("Code: \(nsError.code)")

                if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                    errorDetails.append("Underlying: \(underlyingError.localizedDescription)")
                }
            }

            let detailedMessage = "✗ Failed to export note - " + errorDetails.joined(separator: ", ")
            log(detailedMessage)
            Logger.noteExport.error("Failed to export note: \(errorDetails.joined(separator: ", "))")
        }
    }

    /// Export a single note to disk (thread-safe version for concurrent export)
    private func exportNoteSafely(
        _ note: NotesNote,
        toDirectory directory: URL,
        format: ExportFormat,
        includeAttachments: Bool,
        tracker: ExportProgressTracker,
        syncTracker: SyncManifestTracker? = nil,
        overrideRelativePath: String? = nil,
        outputRootURL: URL? = nil,
        folderName: String? = nil,
        accountName: String? = nil
    ) async throws {
        // Check for cancellation before starting export
        try Task.checkCancellation()

        // Determine file URL — either overwrite at existing path (sync) or generate new
        let fileURL: URL
        let uniqueBaseName: String

        if let relativePath = overrideRelativePath, let rootURL = outputRootURL {
            // Sync mode: overwrite at previously exported path
            fileURL = rootURL.appendingPathComponent(relativePath)
            // Ensure parent directory exists (in case folder structure was deleted)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            uniqueBaseName = fileURL.deletingPathExtension().lastPathComponent
        } else if let preAllocated = internalLinkMap[note.id] {
            // Use the pre-allocated filename so applenotes:note/UUID links
            // rewritten in other notes resolve to this actual file.
            let filename = (preAllocated as NSString).lastPathComponent
            fileURL = directory.appendingPathComponent(filename)
            uniqueBaseName = filename.replacingOccurrences(of: ".\(format.fileExtension)", with: "")
        } else {
            // Fallback: generate unique filename by hitting the filesystem
            let baseFilename: String
            if configurations.addDateToFilename {
                let formatter = DateFormatter()
                formatter.dateFormat = configurations.filenameDateFormat.rawValue
                let datePrefix = formatter.string(from: note.creationDate)
                baseFilename = "\(datePrefix) \(note.sanitizedFileName)"
            } else {
                baseFilename = note.sanitizedFileName
            }
            let filename = generateUniqueExportFilename(
                baseName: baseFilename,
                extension: format.fileExtension,
                inDirectory: directory
            )
            fileURL = directory.appendingPathComponent(filename)
            uniqueBaseName = filename.replacingOccurrences(of: ".\(format.fileExtension)", with: "")
        }

        // Export attachments before note content (required for HTML attachment path resolution)
        var attachmentPaths: [String: String] = [:]
        if includeAttachments && note.hasAttachments {
            // Check for cancellation before processing attachments
            try Task.checkCancellation()

            let attachments = try await exportNoteAttachments(
                note.attachments,
                toDirectory: directory,
                outputRoot: outputRootURL ?? directory,
                noteBaseName: uniqueBaseName,
                noteTitle: note.title,
                creationDate: note.creationDate,
                modificationDate: note.modificationDate,
                sharedAttachmentsFolder: configurations.sharedAttachmentsFolder,
                repository: repository,
                tracker: tracker
            )
            attachmentPaths = attachments.paths
            // Drained here, back on the main actor, so these lines still
            // precede the note's own "✓ Exported" line as they always did.
            for event in attachments.events { log(event.message) }
        }

        // Handle PDF export separately (binary format, requires WebKit)
        if format == .pdf {
            // Check for cancellation before expensive PDF generation
            try Task.checkCancellation()

            // Use PDF configuration
            let pdfConfig = configurations.pdf

            // Apply page size and margin configuration
            let pageSize = pdfConfig.pageSize.dimensions
            // Generate HTML with PDF-specific constraints
            let pageSizeCG = CGSize(width: pageSize.width, height: pageSize.height)
            let marginsNS = pdfConfig.htmlConfiguration.toNSEdgeInsets()

            let html = try await generateHTML(
                for: note,
                config: pdfConfig.htmlConfiguration,
                forPDF: true,
                attachmentPaths: attachmentPaths,
                exportDirectory: directory,
                pdfPageSize: pageSizeCG,
                pdfMargins: marginsNS
            )
            let paginatedHTML = pdfHTMLWithPageGeometry(
                html,
                pageSize: pageSizeCG
            )
            try await renderPDFHTML(
                paginatedHTML,
                to: fileURL,
                pageSize: pageSizeCG,
                margins: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
                baseURL: directory
            )

            log("✓ Exported PDF: \(note.title)")
        } else if format.isBinaryFormat {
            // Binary ZIP-based formats (DOCX, ODT, EPUB)
            try Task.checkCancellation()
            let data = try await generateBinaryContent(for: note, format: format, attachmentPaths: attachmentPaths, exportDirectory: directory)
            try data.write(to: fileURL)
            log("✓ Exported \(format.rawValue): \(note.title)")
        } else {
            // Generate content based on format
            let content = try await generateContent(for: note, format: format, attachmentPaths: attachmentPaths, exportDirectory: directory, folderName: folderName, accountName: accountName)

            // Write to file
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
            log("✓ Exported note: \(note.title)")
            if format == .enex,
               let warning = ENEXLimits.oversizeWarning(title: note.title, byteCount: content.utf8.count) {
                log("⚠︎ \(warning)")
            }
        }

        // Set file timestamps to match note's creation and modification dates
        try setExportFileTimestamps(fileURL, creationDate: note.creationDate, modificationDate: note.modificationDate)

        // Record in sync manifest if tracking
        if let syncTracker = syncTracker, let rootURL = outputRootURL {
            // Compute relative path from output root
            let relativePath = fileURL.path.replacingOccurrences(of: rootURL.path + "/", with: "")
            let attachmentRelPaths = attachmentPaths.values.map { path in
                // attachmentPaths values are relative to the note's directory, make them relative to root
                let noteDir = directory.path.replacingOccurrences(of: rootURL.path + "/", with: "")
                return noteDir.isEmpty ? path : "\(noteDir)/\(path)"
            }
            await syncTracker.recordExport(
                noteId: note.id,
                modificationDate: note.modificationDate,
                exportedPath: relativePath,
                attachmentPaths: attachmentRelPaths
            )
        }
    }

    /// Cancel the current export operation
    func cancelExport() {
        shouldCancel = true
    }

    /// Reset export state
    func reset() {
        exportState = .idle
        shouldCancel = false
    }

    /// Prune manifest entries for notes that have left Apple Notes, and delete
    /// their exported files.
    ///
    /// Only ever called with the full library. `libraryNoteIds` is nil when the
    /// library could not be read, and pruning is then skipped entirely: judging
    /// "deleted" against this run's selection would delete the exported files of
    /// every note the user simply did not select.
    private func pruneIfLibraryKnown(
        tracker: SyncManifestTracker,
        libraryNoteIds: Set<String>?,
        selected: [NotesNote],
        outputRoot: URL
    ) async -> [SyncManifest.PrunedNote] {
        guard let presentIds = prunePresentNoteIds(
            libraryNoteIds: libraryNoteIds,
            selectedNoteIds: selected.map(\.id)
        ) else { return [] }

        let removed = await tracker.pruneDeleted(presentNoteIds: presentIds)
        for pruned in removed {
            deleteExportedNoteFiles(outputRoot: outputRoot, entry: pruned.entry)
            log("✓ Pruned deleted note: \(pruned.entry.exportedPath)")
        }
        return removed
    }

    /// Add a log entry (thread-safe)
    private func log(_ message: String) {
        guard !suppressExportLogMessages else { return }
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLock.lock()
        defer { logLock.unlock() }
        exportLog.append("[\(timestamp)] \(message)")
    }

    // MARK: - Content Generation

    /// Generate content for a note in the specified format
    /// Render one note as text in the given format.
    ///
    /// This used to be a switch of its own, parallel to the CLI's. They drifted:
    /// the app's honoured `concatenating` for ENEX only, so a Single File XML or
    /// OPML export nested a whole document per note inside the wrapper, and the
    /// per-format HTML settings were spelled out again in each case.
    private func generateContent(
        for note: NotesNote,
        format: ExportFormat,
        attachmentPaths: [String: String] = [:],
        exportDirectory: URL? = nil,
        folderName: String? = nil,
        accountName: String? = nil,
        concatenating: Bool = false
    ) async throws -> String {
        if format.isBinaryFormat {
            fatalError("Binary format \(format.rawValue) should not use generateContent(). Use generateBinaryContent() instead.")
        }
        let html = try await generateHTML(
            for: note,
            attachmentPaths: attachmentPaths,
            exportDirectory: exportDirectory,
            targetFormat: format
        )
        // PDF is rendered from this HTML rather than converted from it.
        if format == .html || format == .pdf { return html }
        let enrichedNote = noteWithBody(note, html: html)

        // A .enex is a single document, so a link to a sibling file does not
        // survive the import. Anything the markup links to travels inside the
        // note as a resource, the way images already do.
        let resources = format == .enex
            ? linkedAttachmentResources(linkedIn: html, paths: attachmentPaths, outputRoot: exportDirectory)
            : []

        return generateExportTextContent(
            for: enrichedNote,
            format: format,
            folderName: folderName,
            accountName: accountName,
            concatenating: concatenating,
            attachmentResources: resources,
            rtfFontFamily: configurations.rtf.fontFamily.rtfFontName,
            rtfFontSize: configurations.rtf.fontSizePoints,
            latexTemplate: configurations.latex.template
        )
    }

    /// Generate binary content for ZIP-based formats (DOCX, ODT, EPUB)
    private func generateBinaryContent(for note: NotesNote, format: ExportFormat, attachmentPaths: [String: String] = [:], exportDirectory: URL? = nil) async throws -> Data {
        // Force inline base64 image embedding so the DOCX/ODT converters
        // can extract image bytes from the HTML and package them inside
        // the ZIP regardless of the user's HTML preferences.
        var binaryHTMLConfig = configurations.html
        binaryHTMLConfig.embedImagesInline = true
        binaryHTMLConfig.linkEmbeddedImages = false

        let html = try await generateHTML(
            for: note,
            config: binaryHTMLConfig,
            attachmentPaths: attachmentPaths,
            exportDirectory: exportDirectory
        )
        let noteWithHTML = noteWithBody(note, html: html)

        switch format {
        case .docx:
            return noteWithHTML.toDOCX()
        case .odt:
            return noteWithHTML.toODT()
        case .epub:
            return noteWithHTML.toEPUB()
        default:
            fatalError("Format \(format.rawValue) is not a binary format")
        }
    }

    /// Create a copy of a note with the given HTML body set
    private func noteWithBody(_ note: NotesNote, html: String) -> NotesNote {
        return NotesNote(
            id: note.id,
            title: note.title,
            plaintext: note.plaintext,
            htmlBody: html,
            creationDate: note.creationDate,
            modificationDate: note.modificationDate,
            folderId: note.folderId,
            accountId: note.accountId,
            attachments: note.attachments,
            identifier: note.identifier,
            isDeleted: note.isDeleted
        )
    }

    // MARK: - Content Generation

    func generateHTML(
        for note: NotesNote,
        config: HTMLConfiguration? = nil,
        forPDF: Bool = false,
        attachmentPaths: [String: String] = [:],
        exportDirectory: URL? = nil,
        targetFormat: ExportFormat? = nil,
        pdfPageSize: CGSize? = nil,
        pdfMargins: NSEdgeInsets? = nil,
        standalonePDF: Bool = false,
        bodyOnly: Bool = false
    ) async throws -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        // Use provided config or default from configurations
        // Shared with the CLI so the two cannot disagree about, say, whether
        // Markdown carries its images inline.
        let htmlConfig = config
            ?? targetFormat.map { htmlConfiguration(for: $0, base: configurations.html) }
            ?? configurations.html

        // Generate HTML on-demand during export if not already present
        let htmlBody: String
        if let existingHTML = note.htmlBody {
            htmlBody = existingHTML
        } else {
            // Generate HTML from protobuf during export
            do {
                htmlBody = try await repository.generateHTML(forNoteId: note.id)
            } catch {
                // Fallback to plaintext if HTML generation fails (corrupted protobuf, etc.)
                Logger.noteExport.warning("Failed to generate rich note HTML; falling back to plaintext.")
                if standalonePDF {
                    log("⚠︎ Rich note content could not be generated; the PDF uses a plain-text fallback.")
                }
                htmlBody = plaintextFallbackHTMLDocument(plaintext: note.plaintext)
            }
        }

        // Rewrite applenotes:note/UUID internal links to real relative paths.
        var linkRewrittenBody = htmlBody
        if let currentPath = internalLinkMap[note.id], !internalLinkMap.isEmpty {
            linkRewrittenBody = rewriteInternalLinks(
                html: htmlBody,
                currentNoteRelativePath: currentPath,
                noteIdToRelativePath: internalLinkMap
            )
        }

        // Strip the NoteHTMLGenerator's outer <html><body>...</body></html> wrapper
        // since we wrap the content in our own full HTML document below.
        var processedHTML = linkRewrittenBody

        // Only process attachments if we have a database connection and attachments to process.
        // A standalone PDF additionally records any attachment that cannot be
        // represented by bytes inside the PDF; temporary sibling links are not
        // a valid fallback for a single-file deliverable.
        let hasStandalonePDFMarkers = standalonePDF
            && HTMLAttachmentProcessor.containsAttachmentMarkers(in: linkRewrittenBody)
        if !note.attachments.isEmpty || hasStandalonePDFMarkers {
            let verifiedPDFData = standalonePDF ? flatPDFVerifiedDataByID : [:]
            let verifiedImageData = standalonePDF ? flatVerifiedImageDataByID : [:]
            let previewPDFData = standalonePDF ? flatPDFPreviewDataByID : [:]
            let invalidPDFIDs = standalonePDF ? flatPDFInvalidPDFIDs : []
            let pdfAttachmentMode = configurations.pdf.attachmentMode
            let exportDirPath = exportDirectory?.path
            let embedImages = htmlConfig.embedImagesInline
            let linkEmbeddedImages = htmlConfig.linkEmbeddedImages
            let noteAttachments = note.attachments

            let emitSplitMarkers = emitInlinePDFSplitMarkersForCurrentRender
                || (standalonePDF && !bodyOnly && activePDFPreset?.attachments.mode == .inlinePages)
            let showNUpCards = showInlineNUpPreviewCardsForCurrentRender
            let nUpPages = activePDFPreset?.attachments.pagesPerSheet ?? .four
            let pageCountsSnapshot = flatPDFPageCountsByID

            let processWithDB: (OpaquePointer?) -> (
                html: String,
                incompleteIDs: Set<String>,
                insertions: [PDFHTMLAttachmentInsertion],
                diagnostics: [String],
                notices: [String]
            )? = { database in
                guard let database else { return nil }
                let processor = HTMLAttachmentProcessor(database: database)
                let output = processor.processHTML(
                    html: linkRewrittenBody,
                    attachments: noteAttachments,
                    attachmentPaths: attachmentPaths,
                    exportDirectory: exportDirPath,
                    embedImages: embedImages,
                    linkEmbeddedImages: linkEmbeddedImages,
                    standalonePDF: standalonePDF,
                    verifiedPDFDataByID: verifiedPDFData,
                    verifiedImageDataByID: verifiedImageData,
                    pdfPreviewDataByID: previewPDFData,
                    invalidPDFIDs: invalidPDFIDs,
                    pdfAttachmentMode: pdfAttachmentMode,
                    emitInlinePDFSplitMarkers: emitSplitMarkers,
                    showInlineNUpPreviewCards: showNUpCards,
                    inlineNUpPagesPerSheet: nUpPages,
                    pdfPageCountsByID: pageCountsSnapshot
                )
                return (
                    html: output,
                    incompleteIDs: processor.incompleteAttachmentIDs,
                    insertions: processor.embeddedPDFInsertions,
                    diagnostics: processor.diagnostics,
                    notices: processor.notices
                )
            }

            let processResult: (
                html: String,
                incompleteIDs: Set<String>,
                insertions: [PDFHTMLAttachmentInsertion],
                diagnostics: [String],
                notices: [String]
            )?

            if let dbRepo = repository as? DatabaseNotesRepository {
                // Reuse the repository's cached NoteStore snapshot off @MainActor.
                processResult = await dbRepo.withSQLiteHandle(processWithDB)
            } else if let parserHandle = ane_open(databasePath) {
                defer { ane_close(parserHandle) }
                let rawHandle = ane_get_sqlite_handle(parserHandle)
                processResult = processWithDB(rawHandle.map { OpaquePointer($0) })
            } else {
                processResult = nil
            }

            if let processResult {
                processedHTML = processResult.html
                if standalonePDF {
                    flatPDFIncompleteAttachmentIDs.formUnion(processResult.incompleteIDs)
                    flatPDFInsertions.append(contentsOf: processResult.insertions)
                    for diagnostic in processResult.diagnostics {
                        log("⚠︎ \(diagnostic)")
                    }
                    for notice in processResult.notices {
                        log("ℹ︎ \(notice)")
                    }
                }
            } else if standalonePDF {
                processedHTML = replaceUnavailablePDFAttachmentMarkers(
                    in: linkRewrittenBody,
                    attachments: note.attachments,
                    reason: "The Notes database could not be opened to verify attachment data",
                    verifiedPDFDataByID: flatPDFVerifiedDataByID,
                    pdfPreviewDataByID: flatPDFPreviewDataByID,
                    invalidPDFIDs: flatPDFInvalidPDFIDs,
                    pdfAttachmentMode: configurations.pdf.attachmentMode
                )
            }
        }

        // The note's own markup carries an <html><body> wrapper, which has to
        // come off before it is embedded in the document built below. This used
        // to run *before* attachment processing and was then overwritten by it,
        // so any note with an attachment kept a nested <html><body>.
        processedHTML = extractHTMLBody(processedHTML)

        if bodyOnly {
            return processedHTML
        }

        if forPDF {
            let configuredSize = configurations.pdf.pageSize.dimensions
            let options = PDFDocumentOptions(
                profile: configurations.pdf.styleProfile,
                pageSize: pdfPageSize ?? CGSize(width: configuredSize.width, height: configuredSize.height),
                pageMargins: pdfMargins ?? htmlConfig.toNSEdgeInsets(),
                fontFamily: htmlConfig.fontFamily.cssFontStack,
                baseFontSizePoints: htmlConfig.fontSizePoints,
                // WebKit honors CSS @page margins but ignores NSPrintInfo
                // margins for this content. Apply the configured margin in CSS
                // and pass zero to NSPrintInfo so it is applied exactly once.
                embedPageMarginsInCSS: true,
                showHeader: false,
                customCSS: """
                .ane-pdf-attachment-card { display: flex; align-items: center; gap: 10px; max-width: 420px; margin: 9px 0 12px; padding: 8px 10px; border: 1px solid #d1d5db; border-radius: 7px; background: #f8fafc; break-inside: avoid; page-break-inside: avoid; }
                .ane-pdf-attachment-preview { display: block; width: auto; height: auto; max-width: 80px; max-height: 108px; margin: 0 !important; object-fit: contain; border: 1px solid #e5e7eb; border-radius: 3px; box-shadow: none !important; }
                .ane-pdf-attachment-card figcaption { display: grid; grid-template-columns: auto 1fr; align-items: center; gap: 3px 8px; min-width: 0; }
                .ane-pdf-attachment-icon { display: inline-block; padding: 2px 4px; border-radius: 3px; background: #b91c1c; color: white; font: 700 7pt -apple-system, sans-serif; }
                .ane-pdf-attachment-name { overflow-wrap: anywhere; font-size: 9pt; font-weight: 600; }
                .ane-pdf-attachment-status { grid-column: 1 / -1; color: #475569; font-size: 7pt; }
                """
            )
            if let preset = activePDFPreset {
                let rules = preset.rules
                let inputHTML = processedHTML
                let classifiedBody = await Task.detached(priority: .userInitiated) {
                    PDFComponentClassifier.classifyHTML(inputHTML, rules: rules)
                }.value
                let css = PDFComponentClassifier.generateCSS(for: preset) + "\n" + Self.pdfAttachmentCardCSS
                let escapedTitle = note.title
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "\"", with: "&quot;")
                return """
                <!DOCTYPE html>
                <html lang="it">
                <head>
                <meta charset="utf-8">
                <title>\(escapedTitle)</title>
                <style id="ane-preset-css">
                \(css)
                </style>
                </head>
                <body>
                <main class="ane-content" id="ane-content">
                \(classifiedBody)
                </main>
                </body>
                </html>
                """
            }

            return notePDFHTMLDocument(
                title: note.title,
                created: dateFormatter.string(from: note.creationDate),
                modified: dateFormatter.string(from: note.modificationDate),
                options: options,
                body: processedHTML
            )
        }

        // Keep the legacy document wrapper for non-PDF exports. CLI/MCP use
        // their independent compatibility path and are not changed here.
        let fontFamily = htmlConfig.fontFamily.cssFontStack
        let fontSize = "\(htmlConfig.fontSizePoints)pt"
        let marginValue = "\(htmlConfig.marginSize)\(htmlConfig.marginUnit.displayName)"

        return noteHTMLDocument(
            title: note.title,
            created: dateFormatter.string(from: note.creationDate),
            modified: dateFormatter.string(from: note.modificationDate),
            fontFamily: fontFamily,
            fontSize: fontSize,
            margin: marginValue,
            imageConstraint: imageHeightConstraint(forPDF: false, pageSize: nil, margins: nil),
            body: processedHTML
        )
    }

    private func recordFlatPDFAttachmentFailure(_ attachments: [NotesAttachment], reason: String) {
        flatPDFIncompleteAttachmentIDs.formUnion(attachments.map(\.id))
        for attachment in attachments {
            let label = attachment.filename ?? attachment.id
            log("⚠︎ Attachment '\(label)' was not verified for the PDF: \(reason).")
        }
    }

    private func replaceUnavailablePDFAttachmentMarkers(
        in html: String,
        attachments: [NotesAttachment],
        reason: String,
        verifiedPDFDataByID: [String: Data],
        pdfPreviewDataByID: [String: Data],
        invalidPDFIDs: Set<String>,
        pdfAttachmentMode: PDFAttachmentMode
    ) -> String {
        let fallback = HTMLAttachmentProcessor.replaceUnavailableMarkersWithoutDatabase(
            in: html,
            attachments: attachments,
            reason: reason,
            verifiedPDFDataByID: verifiedPDFDataByID,
            pdfPreviewDataByID: pdfPreviewDataByID,
            invalidPDFIDs: invalidPDFIDs,
            pdfAttachmentMode: pdfAttachmentMode
        )
        flatPDFIncompleteAttachmentIDs.formUnion(fallback.incompleteAttachmentIDs)
        flatPDFInsertions.append(contentsOf: fallback.embeddedPDFInsertions)
        for diagnostic in fallback.diagnostics {
            log("⚠︎ \(diagnostic)")
        }

        // Preserve reporting for attachments without inline markers while
        // avoiding duplicate warnings for markers replaced by the fallback.
        let fallbackRepresentedPDFIDs = Set(fallback.embeddedPDFInsertions.map(\.attachmentID))
        let unrepresentedAttachments = attachments.filter {
            !fallback.incompleteAttachmentIDs.contains($0.id)
                && !fallbackRepresentedPDFIDs.contains($0.id)
        }
        recordFlatPDFAttachmentFailure(unrepresentedAttachments, reason: reason)
        return fallback.html
    }

    // MARK: - Helper Methods

    /// Generate CSS constraint for image height in PDFs

    /// Organize notes by account and folder hierarchy
    private func organizeNotesByHierarchy(_ notes: [NotesNote]) async throws -> [String: [String: [NotesNote]]] {
        var hierarchy: [String: [String: [NotesNote]]] = [:]

        let accounts = try await repository.fetchAccounts()
        let folders = try await repository.fetchFolders()

        var accountLookup: [String: String] = [:]
        for account in accounts { accountLookup[account.id] = account.name }

        var folderLookup: [String: NotesFolder] = [:]
        for folder in folders { folderLookup[folder.id] = folder }

        for note in notes {
            let accountKey = sanitizeExportFilename(accountLookup[note.accountId] ?? "Unknown Account")
            let folderPath = buildExportFolderPath(folderId: note.folderId, folderLookup: folderLookup, accountId: note.accountId, isDeleted: note.isDeleted)
            hierarchy[accountKey, default: [:]][folderPath, default: []].append(note)
        }

        return hierarchy
    }

    /// Format time remaining for display
    private func formatTimeRemaining(_ seconds: TimeInterval) -> String {
        if seconds < 60 {
            return "\(Int(seconds))s"
        } else if seconds < 3600 {
            let minutes = Int(seconds / 60)
            return "\(minutes)m"
        } else {
            let hours = Int(seconds / 3600)
            let minutes = Int((seconds.truncatingRemainder(dividingBy: 3600)) / 60)
            return "\(hours)h \(minutes)m"
        }
    }

}
