//
//  PDFComponentClassifier.swift
//  Apple Notes Exporter
//
//  Classifies semantic HTML blocks against user-configurable ComponentRules
//  and generates dynamic CSS for PDFStylePreset.
//

import Foundation

enum PDFComponentClassifier {

    // MARK: - Inline N-up HTML Splitting

    enum InlineNUpToken: Equatable {
        case html(String)
        case pdfAttachment(String)
    }

    /// Splits a classified HTML body on `<!--ANE_PDF_NUP_SPLIT:<uuid>-->` markers in strict O(N) time,
    /// discarding empty HTML fragments (whitespace, `<br>`, empty `<p></p>`) and unwrapping `<p>` around markers.
    static func splitHTMLForInlineNUp(_ html: String) -> [InlineNUpToken] {
        let prefix = "<!--ANE_PDF_NUP_SPLIT:"
        let suffix = "-->"
        guard html.contains(prefix) else {
            return isVisuallyEmptyHTMLFragment(html) ? [] : [.html(html)]
        }

        var tokens: [InlineNUpToken] = []
        var cursor = html.startIndex

        while cursor < html.endIndex {
            guard let startRange = html.range(of: prefix, range: cursor..<html.endIndex),
                  let endRange = html.range(of: suffix, range: startRange.upperBound..<html.endIndex) else {
                let tail = trimEmptyEdgeMarkup(String(html[cursor..<html.endIndex]))
                if !isVisuallyEmptyHTMLFragment(tail) {
                    tokens.append(.html(tail))
                }
                break
            }

            let leading = trimEmptyEdgeMarkup(stripTrailingEmptyOpenParagraph(String(html[cursor..<startRange.lowerBound])))
            if !isVisuallyEmptyHTMLFragment(leading) {
                tokens.append(.html(leading))
            }

            let attachmentID = String(html[startRange.upperBound..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !attachmentID.isEmpty {
                tokens.append(.pdfAttachment(attachmentID))
            }

            cursor = endRange.upperBound
            if cursor < html.endIndex {
                let remainder = html[cursor..<html.endIndex]
                if remainder.hasPrefix("</p>") {
                    cursor = html.index(cursor, offsetBy: 4)
                }
            }
        }
        return tokens
    }

    private static func trimEmptyEdgeMarkup(_ fragment: String) -> String {
        var result = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        let leadingPattern = #"^(?:<p(?:\s[^>]*)?>\s*</p>|<br\s*/?>|&nbsp;|\s)+"#
        let trailingPattern = #"(?:<p(?:\s[^>]*)?>\s*</p>|<br\s*/?>|&nbsp;|\s)+$"#
        result = result.replacingOccurrences(of: leadingPattern, with: "", options: [.regularExpression, .caseInsensitive])
        result = result.replacingOccurrences(of: trailingPattern, with: "", options: [.regularExpression, .caseInsensitive])
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTrailingEmptyOpenParagraph(_ fragment: String) -> String {
        fragment.replacingOccurrences(
            of: #"<p(?:\s[^>]*)?>\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func isVisuallyEmptyHTMLFragment(_ fragment: String) -> Bool {
        let stripped = fragment
            .replacingOccurrences(of: #"<p(?:\s[^>]*)?>\s*</p>"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<br\s*/?>"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "&nbsp;", with: "", options: [.caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty
    }

    // MARK: - Public API

    /// Tags top-level semantic blocks in an HTML fragment with matching `ane-comp-<id>` classes.
    /// Does not alter user text or attachment markers.
    static func classifyHTML(_ html: String, rules: [ComponentRule]) -> String {
        let normalizedHTML = normalizeBlocksForPDFLinear(in: stripComponentClasses(from: html))
        let activeRules = rules
            .filter { $0.enabled }
            .sorted { $0.priority < $1.priority }

        guard !activeRules.isEmpty, !normalizedHTML.isEmpty else {
            return tagImagesForResizing(in: normalizedHTML)
        }

        // Fast linear O(N) top-level block scan: never runs backtracking regexes over multi-MB base64 blobs.
        let pattern = #"<(h1|h2|h3|p|pre|blockquote|li|div)(\b[^>]*)>"#
        guard let openTagRegex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return normalizedHTML
        }

        let nsHTML = normalizedHTML as NSString
        var output = ""
        output.reserveCapacity(normalizedHTML.count + 256)
        var cursor = 0
        let totalLength = nsHTML.length

        while cursor < totalLength {
            let searchRange = NSRange(location: cursor, length: totalLength - cursor)
            guard let openMatch = openTagRegex.firstMatch(in: normalizedHTML, options: [], range: searchRange) else {
                output += nsHTML.substring(with: searchRange)
                break
            }

            if openMatch.range.location > cursor {
                output += nsHTML.substring(with: NSRange(location: cursor, length: openMatch.range.location - cursor))
            }

            let tag = nsHTML.substring(with: openMatch.range(at: 1)).lowercased()
            let attributes = nsHTML.substring(with: openMatch.range(at: 2))
            let contentStart = openMatch.range.location + openMatch.range.length
            let closeToken = "</\(tag)>"
            let closeRange = nsHTML.range(
                of: closeToken,
                options: [.caseInsensitive],
                range: NSRange(location: contentStart, length: totalLength - contentStart)
            )

            guard closeRange.location != NSNotFound else {
                output += nsHTML.substring(with: NSRange(location: openMatch.range.location, length: totalLength - openMatch.range.location))
                break
            }

            // Skip nested/card containers and pure image containers without running feature regexes on base64.
            let isContainerCard = attributes.contains("ane-pdf-attachment-card")
                || attributes.contains("ane-image-container")
                || attributes.contains("ane-url-card")
                || attributes.contains("ane-attachment")
                || attributes.contains("ane-content")

            let innerHTML = nsHTML.substring(with: NSRange(location: contentStart, length: closeRange.location - contentStart))
            let blockEnd = closeRange.location + closeRange.length

            if isContainerCard || (innerHTML.contains("data:image/") && innerHTML.count > 2048) {
                output += nsHTML.substring(with: NSRange(location: openMatch.range.location, length: blockEnd - openMatch.range.location))
                cursor = blockEnd
                continue
            }

            // Strip any small inline data: URIs before feature extraction so regexes stay instant.
            let featureHTML = innerHTML.contains("data:")
                ? innerHTML.replacingOccurrences(of: #"data:[^"'\s)]+"#, with: "data:", options: .regularExpression)
                : innerHTML

            let features = extractFeatures(tag: tag, attributes: attributes, innerHTML: featureHTML)
            if let matchedRule = activeRules.first(where: { matchesRule($0, features: features) }) {
                let updatedAttributes = appendClass(matchedRule.cssClassName, to: attributes)
                output += "<\(tag)\(updatedAttributes)>\(innerHTML)\(closeToken)"
            } else {
                output += nsHTML.substring(with: NSRange(location: openMatch.range.location, length: blockEnd - openMatch.range.location))
            }
            cursor = blockEnd
        }

        return tagImagesForResizing(in: output)
    }

    /// Assigns stable sequential `data-ane-img-index="N"` attributes to inline content images
    /// (never touching PDF attachment preview thumbnails or scanning base64 payload bytes).
    static func tagImagesForResizing(in html: String) -> String {
        guard html.contains("<img") else { return html }
        var output = ""
        output.reserveCapacity(html.count + 128)
        let nsHTML = html as NSString
        var cursor = 0
        let total = nsHTML.length
        var imgIndex = 0

        while cursor < total {
            let found = nsHTML.range(of: "<img", options: [.caseInsensitive], range: NSRange(location: cursor, length: total - cursor))
            guard found.location != NSNotFound else {
                output += nsHTML.substring(with: NSRange(location: cursor, length: total - cursor))
                break
            }
            output += nsHTML.substring(with: NSRange(location: cursor, length: found.location - cursor))

            let insertPos = found.location + found.length
            let tagClose = nsHTML.range(of: ">", options: [], range: NSRange(location: insertPos, length: total - insertPos))
            let attrEnd = tagClose.location != NSNotFound ? tagClose.location : min(total, insertPos + 200)
            let imgAttributes = nsHTML.substring(with: NSRange(location: insertPos, length: max(0, attrEnd - insertPos)))
            let isAttachmentPreview = imgAttributes.contains("ane-pdf-attachment-preview")
            let alreadyTagged = imgAttributes.contains("data-ane-img-index=")

            output += nsHTML.substring(with: found)
            if !isAttachmentPreview && !alreadyTagged {
                output += " data-ane-img-index=\"\(imgIndex)\""
                imgIndex += 1
            }
            cursor = insertPos
        }
        return output
    }

    /// Strict O(N) non-backtracking block normalization:
    /// - Merges adjacent `<pre class="ane-monostyle">...</pre><br><pre class="ane-monostyle"...>`
    /// - Merges adjacent `<blockquote class="ane-blockquote">...</blockquote><br><blockquote class="ane-blockquote"...>`
    /// - Strips stray `<br>` directly after closing block tags (`</h1><br>` -> `</h1>`)
    /// - Wraps short loose text lines separated by `<br>` (never base64 `<img>` blobs) in `<p>...</p>`.
    static func normalizeBlocksForPDFLinear(in html: String) -> String {
        guard !html.isEmpty else { return html }
        var normalized = html

        // 1. O(N) literal merges for adjacent monostyle / blockquote blocks (zero backtracking!)
        normalized = normalized.replacingOccurrences(
            of: #"</pre><br><pre class="ane-monostyle"[^>]*>"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        normalized = normalized.replacingOccurrences(
            of: #"</pre><br><pre class="ane-monostyle">"#,
            with: "\n",
            options: [.caseInsensitive]
        )
        normalized = normalized.replacingOccurrences(
            of: #"</blockquote><br><blockquote class="ane-blockquote"[^>]*>"#,
            with: "<br>",
            options: [.regularExpression, .caseInsensitive]
        )

        // 2. Remove stray <br> immediately after closing block tags.
        normalized = normalized.replacingOccurrences(
            of: #"(</(?:h1|h2|h3|pre|blockquote|ul|ol|table|figure)>)<br\s*/?>"#,
            with: "$1",
            options: [.regularExpression, .caseInsensitive]
        )

        // 3. Wrap only loose non-block text segments separated by <br> (linear scan, skips images/nested divs).
        return wrapLooseParagraphsLinear(in: normalized)
    }

    private static func wrapLooseParagraphsLinear(in html: String) -> String {
        let blockTags: Set<String> = ["h1", "h2", "h3", "p", "pre", "blockquote", "ul", "ol", "div", "table", "figure"]
        let nsHTML = html as NSString
        let total = nsHTML.length
        var output = ""
        output.reserveCapacity(total + 128)
        var cursor = 0

        func emitLoose(_ segment: String) {
            let split = segment.replacingOccurrences(
                of: #"<br\s*/?>"#,
                with: "\u{001F}",
                options: [.regularExpression, .caseInsensitive]
            )
            for raw in split.components(separatedBy: "\u{001F}") {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                // Preserve inline N-up split markers verbatim without wrapping in <p>.
                if trimmed.contains("data:image/") || trimmed.hasPrefix("<!--ANE_PDF_NUP_SPLIT:") {
                    output += trimmed
                } else {
                    output += "<p>\(trimmed)</p>"
                }
            }
        }

        guard let openRegex = try? NSRegularExpression(pattern: #"<(h1|h2|h3|p|pre|blockquote|ul|ol|div|table|figure)\b[^>]*>"#, options: [.caseInsensitive]) else {
            return html
        }

        while cursor < total {
            guard let match = openRegex.firstMatch(in: html, options: [], range: NSRange(location: cursor, length: total - cursor)) else {
                emitLoose(nsHTML.substring(with: NSRange(location: cursor, length: total - cursor)))
                break
            }

            if match.range.location > cursor {
                emitLoose(nsHTML.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }

            let tag = nsHTML.substring(with: match.range(at: 1)).lowercased()
            guard blockTags.contains(tag) else {
                output += nsHTML.substring(with: match.range)
                cursor = match.range.location + match.range.length
                continue
            }

            // Track nesting depth accurately for divs/lists/tables/blockquotes!
            let startLoc = match.range.location
            var scanPos = match.range.location + match.range.length
            var depth = 1
            let nestPattern = "</?\(tag)\\b[^>]*>"
            guard let nestRegex = try? NSRegularExpression(pattern: nestPattern, options: [.caseInsensitive]) else {
                output += nsHTML.substring(with: NSRange(location: startLoc, length: total - startLoc))
                break
            }
            while depth > 0 && scanPos < total {
                guard let token = nestRegex.firstMatch(in: html, options: [], range: NSRange(location: scanPos, length: total - scanPos)) else {
                    scanPos = total
                    break
                }
                let tokenText = nsHTML.substring(with: token.range)
                if tokenText.hasPrefix("</") {
                    depth -= 1
                } else if !tokenText.hasSuffix("/>") {
                    depth += 1
                }
                scanPos = token.range.location + token.range.length
            }

            output += nsHTML.substring(with: NSRange(location: startLoc, length: scanPos - startLoc))
            cursor = scanPos
        }

        return output
    }

    /// Removes any previously applied `ane-comp-<uuid>` classes so re-classification is idempotent.
    private static func stripComponentClasses(from html: String) -> String {
        guard html.contains("ane-comp-") else { return html }
        return html
            .replacingOccurrences(of: #"\s*\bane-comp-[0-9a-f-]+\b"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s*class="\s*""#, with: "", options: .regularExpression)
    }

    /// Generates complete PDF CSS driven by a `PDFStylePreset`.
    static func generateCSS(for preset: PDFStylePreset) -> String {
        let g = preset.global
        let pageSizeCSS = pageSizeDeclaration(size: g.pageSize, orientation: g.orientation)
        let globalImageMargins: String = {
            switch g.imageAlignment {
            case .left: return "margin-left: 0; margin-right: auto;"
            case .center: return "margin-left: auto; margin-right: auto;"
            case .right: return "margin-left: auto; margin-right: 0;"
            }
        }()
        var css = """
        @page {
            size: \(pageSizeCSS);
            margin: \(g.margins.cssValue);
        }

        html, body {
            margin: 0;
            padding: 0;
            font-family: \(g.fontFamily.cssFontStack);
            font-size: \(formatCSSNumber(g.fontSizePt))pt;
            line-height: \(formatCSSNumber(g.lineHeight));
            color: \(sanitizedColor(g.textColorHex) ?? "#1c1c1e");
            -webkit-print-color-adjust: exact;
            print-color-adjust: exact;
        }

        .ane-content {
            max-width: 100%;
            overflow-wrap: anywhere;
            text-align: \(g.textAlignment.rawValue);
            line-height: \(formatCSSNumber(g.lineHeight));
        }

        .ane-content p,
        .ane-content li,
        .ane-content div {
            line-height: \(formatCSSNumber(g.lineHeight));
        }

        .ane-content p {
            margin: 0 0 \(formatCSSNumber(g.paragraphSpacingPt))pt 0;
        }

        .ane-content img:not(.ane-pdf-attachment-preview) {
            display: block;
            max-width: \(formatCSSNumber(g.maxImageWidthPercent))%;
            height: auto;
            \(globalImageMargins)
        }

        .ane-content pre.ane-monostyle {
            white-space: pre-wrap;
            word-break: break-word;
            padding: 6pt 8pt;
            border-radius: 4pt;
            background: #f3f4f6;
        }

        .ane-content mark.ane-highlight {
            padding: 0 1pt;
            border-radius: 2pt;
        }

        .ane-highlight-yellow { background-color: #fef08a !important; }
        .ane-highlight-amber, .ane-highlight-orange { background-color: #fed7aa !important; }
        .ane-highlight-pink, .ane-highlight-red { background-color: #fbcfe8 !important; }
        .ane-highlight-purple { background-color: #e9d5ff !important; }
        .ane-highlight-blue { background-color: #bfdbfe !important; }
        .ane-highlight-green, .ane-highlight-mint { background-color: #bbf7d0 !important; }
        .ane-highlight-gray { background-color: #e5e7eb !important; }

        .ane-pdf-attachment-card {
            display: inline-block;
            border: 1px solid #d1d5db;
            border-radius: 6pt;
            padding: 6pt 8pt;
            margin: 6pt 0;
            background: #fafafa;
            break-inside: avoid;
            page-break-inside: avoid;
        }
        """

        for rule in preset.rules where rule.enabled {
            let declarations = cssDeclarations(for: rule.style)
            guard !declarations.isEmpty else { continue }
            css += "\n\n.ane-content .\(rule.cssClassName) {\n"
            for declaration in declarations {
                css += "    \(declaration) !important;\n"
            }
            css += "}"

            let inlineSpanDeclarations = declarations.filter { decl in
                decl.hasPrefix("font-") || decl.hasPrefix("line-height") || decl.hasPrefix("color:")
                    || decl.hasPrefix("text-decoration") || decl.hasPrefix("letter-spacing")
            }
            if !inlineSpanDeclarations.isEmpty {
                css += "\n.ane-content .\(rule.cssClassName) span {\n"
                for declaration in inlineSpanDeclarations {
                    css += "    \(declaration) !important;\n"
                }
                css += "}"
            }
        }

        for indexKey in preset.customizedImageKeys.sorted() {
            var decls: [String] = []
            let widthPercent = preset.imageWidthOverrides[indexKey].map { min(100, max(10, $0)) }
            if let widthPercent {
                decls.append("width: \(formatCSSNumber(widthPercent))% !important")
                decls.append("max-width: 100% !important")
                decls.append("height: auto !important")
            }

            if let manualOffset = preset.imageHorizontalOffsetOverrides[indexKey] {
                let p = min(100, max(0, manualOffset))
                let effectiveWidth = widthPercent ?? min(100, max(10, g.maxImageWidthPercent))
                let marginLeftPct = p * (100.0 - effectiveWidth) / 100.0
                decls.append("margin-left: \(formatCSSNumber(marginLeftPct))% !important")
                decls.append("margin-right: auto !important")
            } else if let alignment = preset.imageAlignmentOverrides[indexKey] {
                switch alignment {
                case .left:
                    decls.append("margin-left: 0 !important")
                    decls.append("margin-right: auto !important")
                case .center:
                    decls.append("margin-left: auto !important")
                    decls.append("margin-right: auto !important")
                case .right:
                    decls.append("margin-left: auto !important")
                    decls.append("margin-right: 0 !important")
                }
            }

            guard !decls.isEmpty else { continue }
            css += "\n\n.ane-content img[data-ane-img-index=\"\(indexKey)\"] {\n"
            for decl in decls {
                css += "    \(decl);\n"
            }
            css += "}"
        }

        return css
    }

    // MARK: - Block feature extraction

    private struct BlockFeatures {
        let blockType: OriginalBlockType
        let plainText: String
        let fontSizePt: Double?
        let hasHighlight: Bool
        let highlightColors: Set<String>
        let isBold: Bool
        let isItalic: Bool
        let isUnderline: Bool
        let isStrikethrough: Bool
    }

    private static func extractFeatures(tag: String, attributes: String, innerHTML: String) -> BlockFeatures {
        let blockType: OriginalBlockType
        switch tag {
        case "h1": blockType = .title
        case "h2": blockType = .heading
        case "h3": blockType = .subheading
        case "pre": blockType = attributes.contains("ane-monostyle") ? .monostyle : .monostyle
        case "blockquote": blockType = .blockquote
        case "li": blockType = .listItem
        default:
            if attributes.contains("ane-monostyle") {
                blockType = .monostyle
            } else {
                blockType = .body
            }
        }

        let plainText = decodeBasicEntities(stripTags(from: innerHTML)).trimmingCharacters(in: .whitespacesAndNewlines)

        let combinedSource = attributes + " " + innerHTML
        let fontSize = extractFontSizePt(from: combinedSource)
        let highlightColors = extractHighlightColors(from: innerHTML)
        let hasHighlight = !highlightColors.isEmpty || innerHTML.contains("<mark") || innerHTML.contains("ane-highlight")

        let lowerInner = innerHTML.lowercased()
        let isBold = lowerInner.range(of: #"<(b|strong)(?:\s|>|/)"#, options: .regularExpression) != nil
            || tag == "h1" || tag == "h2" || tag == "h3"
        let isItalic = lowerInner.range(of: #"<(i|em)(?:\s|>|/)"#, options: .regularExpression) != nil
        let isUnderline = lowerInner.range(of: #"<u(?:\s|>|/)"#, options: .regularExpression) != nil
            || lowerInner.contains("text-decoration: underline")
            || lowerInner.contains("text-decoration:underline")
        let isStrikethrough = lowerInner.range(of: #"<(s|del)(?:\s|>|/)"#, options: .regularExpression) != nil
            || lowerInner.contains("line-through")

        return BlockFeatures(
            blockType: blockType,
            plainText: plainText,
            fontSizePt: fontSize,
            hasHighlight: hasHighlight,
            highlightColors: highlightColors,
            isBold: isBold,
            isItalic: isItalic,
            isUnderline: isUnderline,
            isStrikethrough: isStrikethrough
        )
    }

    private static func matchesRule(_ rule: ComponentRule, features: BlockFeatures) -> Bool {
        guard !rule.conditions.isEmpty else { return false }
        switch rule.matchMode {
        case .all:
            return rule.conditions.allSatisfy { matchesCondition($0, features: features) }
        case .any:
            return rule.conditions.contains { matchesCondition($0, features: features) }
        }
    }

    private static func matchesCondition(_ condition: RuleCondition, features: BlockFeatures) -> Bool {
        switch condition {
        case .originalBlockType(let expected):
            return features.blockType == expected

        case .originalFontSize(let min, let max):
            guard let size = features.fontSizePt else { return false }
            if let min, size < min { return false }
            if let max, size > max { return false }
            return true

        case .hasHighlight(let color):
            guard features.hasHighlight else { return false }
            guard let color, !color.isEmpty else { return true }
            return features.highlightColors.contains(color.lowercased())

        case .hasEmphasis(let bold, let italic, let underline, let strikethrough):
            if let bold, features.isBold != bold { return false }
            if let italic, features.isItalic != italic { return false }
            if let underline, features.isUnderline != underline { return false }
            if let strikethrough, features.isStrikethrough != strikethrough { return false }
            return true

        case .textPrefix(let value, let caseSensitive):
            guard !value.isEmpty else { return false }
            let options: String.CompareOptions = caseSensitive ? [.anchored] : [.anchored, .caseInsensitive]
            return features.plainText.range(of: value, options: options) != nil

        case .textContains(let value, let caseSensitive):
            guard !value.isEmpty else { return false }
            let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            return features.plainText.range(of: value, options: options) != nil

        case .regex(let pattern):
            guard !pattern.isEmpty,
                  let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                return false
            }
            let nsText = features.plainText as NSString
            return regex.firstMatch(in: features.plainText, options: [], range: NSRange(location: 0, length: nsText.length)) != nil
        }
    }

    // MARK: - CSS helpers

    private static func cssDeclarations(for style: ComponentStyleOverride) -> [String] {
        var decls: [String] = []
        if let fontFamily = style.fontFamily {
            decls.append("font-family: \(fontFamily.cssFontStack)")
        }
        if let fontSizePt = style.fontSizePt {
            decls.append("font-size: \(formatCSSNumber(fontSizePt))pt")
        }
        if let lineHeight = style.lineHeight {
            decls.append("line-height: \(formatCSSNumber(lineHeight))")
        }
        if let spaceBeforePt = style.spaceBeforePt {
            decls.append("margin-top: \(formatCSSNumber(spaceBeforePt))pt")
        }
        if let spaceAfterPt = style.spaceAfterPt {
            decls.append("margin-bottom: \(formatCSSNumber(spaceAfterPt))pt")
        }
        if let letterSpacingPx = style.letterSpacingPx {
            decls.append("letter-spacing: \(formatCSSNumber(letterSpacingPx))px")
        }
        if let isBold = style.isBold {
            decls.append("font-weight: \(isBold ? "700" : "400")")
        }
        if let isItalic = style.isItalic {
            decls.append("font-style: \(isItalic ? "italic" : "normal")")
        }
        if let isUnderline = style.isUnderline {
            decls.append("text-decoration: \(isUnderline ? "underline" : "none")")
        }
        if let alignment = style.textAlignment {
            decls.append("text-align: \(alignment.rawValue)")
        }
        if let color = sanitizedColor(style.textColorHex) {
            decls.append("color: \(color)")
        }
        if let bg = sanitizedColor(style.backgroundColorHex) {
            decls.append("background-color: \(bg)")
        }
        if let border = sanitizedColor(style.borderLeftColorHex) {
            decls.append("border-left: 3pt solid \(border)")
        }
        if let paddingLeftPt = style.paddingLeftPt {
            decls.append("padding-left: \(formatCSSNumber(paddingLeftPt))pt")
        }
        if style.pageBreakBefore {
            decls.append("break-before: page")
            decls.append("page-break-before: always")
        }
        if style.keepWithNext {
            decls.append("break-after: avoid")
            decls.append("page-break-after: avoid")
        }
        if style.avoidBreakInside {
            decls.append("break-inside: avoid")
            decls.append("page-break-inside: avoid")
        }
        return decls
    }

    private static func pageSizeDeclaration(size: PDFConfiguration.PageSize, orientation: PDFPageOrientation) -> String {
        let base: String
        switch size {
        case .a4: base = "A4"
        case .letter: base = "letter"
        case .legal: base = "legal"
        case .a5: base = "A5"
        case .tabloid: base = "tabloid"
        }
        return orientation == .landscape ? "\(base) landscape" : "\(base) portrait"
    }

    private static func sanitizedColor(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.range(of: #"^#[0-9a-fA-F]{3,8}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    private static func appendClass(_ className: String, to attributes: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"class="([^"]*)""#, options: []),
           let match = regex.firstMatch(in: attributes, options: [], range: NSRange(location: 0, length: (attributes as NSString).length)),
           let existingRange = Range(match.range(at: 1), in: attributes) {
            let existing = String(attributes[existingRange])
            if existing.split(separator: " ").contains(Substring(className)) {
                return attributes
            }
            var updated = attributes
            updated.replaceSubrange(existingRange, with: existing.isEmpty ? className : "\(existing) \(className)")
            return updated
        }
        return "\(attributes) class=\"\(className)\""
    }

    private static func stripTags(from html: String) -> String {
        html.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    private static func decodeBasicEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    private static func extractFontSizePt(from text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"font-size:\s*([0-9]+(?:\.[0-9]+)?)\s*(pt|px)"#, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length)),
              let valueRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text),
              let value = Double(text[valueRange]) else {
            return nil
        }
        let unit = text[unitRange].lowercased()
        return unit == "px" ? value * 0.75 : value
    }

    private static func extractHighlightColors(from html: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: #"ane-highlight-([a-z]+)"#, options: [.caseInsensitive]) else {
            return []
        }
        let nsHTML = html as NSString
        var colors = Set<String>()
        for match in regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length)) {
            colors.insert(nsHTML.substring(with: match.range(at: 1)).lowercased())
        }
        return colors
    }
}
