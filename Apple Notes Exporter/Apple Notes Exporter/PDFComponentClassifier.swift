//
//  PDFComponentClassifier.swift
//  Apple Notes Exporter
//
//  Classifies semantic HTML blocks against user-configurable ComponentRules
//  and generates dynamic CSS for PDFStylePreset.
//

import Foundation

enum PDFComponentClassifier {

    // MARK: - Public API

    /// Tags top-level semantic blocks in an HTML fragment with matching `ane-comp-<id>` classes.
    /// Does not alter user text or attachment markers.
    static func classifyHTML(_ html: String, rules: [ComponentRule]) -> String {
        let normalizedHTML = normalizeBlocksForPDF(in: stripComponentClasses(from: html))
        let activeRules = rules
            .filter { $0.enabled }
            .sorted { $0.priority < $1.priority }

        guard !activeRules.isEmpty, !normalizedHTML.isEmpty else {
            return normalizedHTML
        }

        let pattern = #"<(h1|h2|h3|p|pre|blockquote|li|div)(\b[^>]*)>([\s\S]*?)</\1>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return normalizedHTML
        }

        let nsHTML = normalizedHTML as NSString
        let matches = regex.matches(in: normalizedHTML, options: [], range: NSRange(location: 0, length: nsHTML.length))
        guard !matches.isEmpty else { return normalizedHTML }

        var result = normalizedHTML
        for match in matches.reversed() {
            let tag = nsHTML.substring(with: match.range(at: 1)).lowercased()
            let attributes = nsHTML.substring(with: match.range(at: 2))
            let innerHTML = nsHTML.substring(with: match.range(at: 3))

            // Do not hijack attachment/URL container cards.
            if attributes.contains("ane-pdf-attachment-card")
                || attributes.contains("ane-image-container")
                || attributes.contains("ane-url-card")
                || attributes.contains("ane-attachment") {
                continue
            }

            let features = extractFeatures(tag: tag, attributes: attributes, innerHTML: innerHTML)
            guard let matchedRule = activeRules.first(where: { matchesRule($0, features: features) }) else {
                continue
            }

            let updatedAttributes = appendClass(matchedRule.cssClassName, to: attributes)
            let replacement = "<\(tag)\(updatedAttributes)>\(innerHTML)</\(tag)>"
            if let swiftRange = Range(match.range, in: result) {
                result.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return result
    }

    /// Normalizes Apple Notes HTML for PDF layout & rule matching:
    /// 1. Merges consecutive `<pre class="ane-monostyle">` blocks separated only by `<br>`
    ///    into one unified `<pre>` block so margins & line-height apply to the block as a whole.
    /// 2. Merges consecutive `<blockquote class="ane-blockquote">` blocks separated only by `<br>`.
    /// 3. Wraps loose top-level body text separated by `<br>` into real `<p>...</p>` paragraphs
    ///    so global paragraph spacing and component rules (prefix, contains, highlight, regex) match.
    static func normalizeBlocksForPDF(in html: String) -> String {
        guard !html.isEmpty else { return html }
        var normalized = html

        // 1. Merge consecutive monostyle <pre> lines separated by <br>
        let monoMergePattern = #"(<pre\b[^>]*class="[^"]*ane-monostyle[^"]*"[^>]*>[\s\S]*?)</pre>\s*<br\s*/?>\s*<pre\b[^>]*class="[^"]*ane-monostyle[^"]*"[^>]*>([\s\S]*?</pre>)"#
        if let monoRegex = try? NSRegularExpression(pattern: monoMergePattern, options: [.caseInsensitive]) {
            var previous: String
            repeat {
                previous = normalized
                normalized = monoRegex.stringByReplacingMatches(
                    in: normalized,
                    options: [],
                    range: NSRange(location: 0, length: (normalized as NSString).length),
                    withTemplate: "$1\n$2"
                )
            } while normalized != previous
        }

        // 2. Merge consecutive <blockquote> lines separated by <br>
        let quoteMergePattern = #"(<blockquote\b[^>]*class="[^"]*ane-blockquote[^"]*"[^>]*>[\s\S]*?)</blockquote>\s*<br\s*/?>\s*<blockquote\b[^>]*class="[^"]*ane-blockquote[^"]*"[^>]*>([\s\S]*?</blockquote>)"#
        if let quoteRegex = try? NSRegularExpression(pattern: quoteMergePattern, options: [.caseInsensitive]) {
            var previous: String
            repeat {
                previous = normalized
                normalized = quoteRegex.stringByReplacingMatches(
                    in: normalized,
                    options: [],
                    range: NSRange(location: 0, length: (normalized as NSString).length),
                    withTemplate: "$1<br>$2"
                )
            } while normalized != previous
        }

        // 3. Remove stray <br> directly after closing block tags (so spaceAfterPt: 0 really means 0!)
        normalized = normalized.replacingOccurrences(
            of: #"(</(?:h1|h2|h3|pre|blockquote|ul|ol|table|figure)>)\s*<br\s*/?>"#,
            with: "$1",
            options: [.regularExpression, .caseInsensitive]
        )

        // 4. Wrap loose top-level text segments (outside block tags) separated by <br> into <p>...</p>.
        return wrapLooseParagraphs(in: normalized)
    }

    private static func wrapLooseParagraphs(in html: String) -> String {
        let blockPattern = #"<(h1|h2|h3|p|pre|blockquote|ul|ol|div|table|figure)\b[^>]*>[\s\S]*?</\1>"#
        guard let blockRegex = try? NSRegularExpression(pattern: blockPattern, options: [.caseInsensitive]) else {
            return html
        }

        let nsHTML = html as NSString
        let matches = blockRegex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length))

        var output = ""
        var cursor = 0

        func emitLoose(_ segment: String) {
            let normalizedBreaks = segment.replacingOccurrences(
                of: #"<br\s*/?>"#,
                with: "\u{001F}",
                options: [.regularExpression, .caseInsensitive]
            )
            for raw in normalizedBreaks.components(separatedBy: "\u{001F}") {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    output += "<p>\(trimmed)</p>"
                }
            }
        }

        for match in matches {
            if match.range.location > cursor {
                let loose = nsHTML.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                emitLoose(loose)
            }
            output += nsHTML.substring(with: match.range)
            cursor = match.range.location + match.range.length
        }

        if cursor < nsHTML.length {
            let trailing = nsHTML.substring(with: NSRange(location: cursor, length: nsHTML.length - cursor))
            emitLoose(trailing)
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

        .ane-content img {
            max-width: 100%;
            height: auto;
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
