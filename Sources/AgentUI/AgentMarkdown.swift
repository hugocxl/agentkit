import AgentCore
import AppKit
import QuartzCore
import AgentCore

/// Small native Markdown presentation layer. Foundation handles inline syntax; block structure
/// supplies readable typography with a sanitized inline-HTML subset and no executable link
/// schemes. Images go through the conversation's media loader, which applies the remote-image
/// setting; link icons follow it too and are never fetched while a message streams.
@MainActor
enum AgentMarkdown {
    enum TableAlignment: Equatable { case left, center, right }
    enum Block: Equatable {
        case paragraph(String)
        case reference(String, String)
        case footnoteDefinition(String, String)
        case nested(AgentResponsePart.Container, [Block])
        case footnotes([AgentMarkdownFootnote])
        case heading(Int, String)
        case list(String, String, Int, structure: AgentListItemStructure? = nil)
        case code(String, String, closed: Bool = true)
        case quote(String)
        case listBlock(String, String, Int, structure: AgentListItemStructure? = nil)
        case details(String, String, Bool)
        case divider
        case table([String], [[String]], [TableAlignment])
        /// A display equation: `$$…$$`, `\[…\]` or a closed `math`, `latex` or `katex` fence.
        case math(String)
        /// A closed `mermaid` fence's source.
        case diagram(String)

        /// Code fences and diagrams share the compatibility renderer's code surface.
        var isCodeLike: Bool {
            switch self {
            case .code, .diagram: return true
            default: return false
            }
        }
    }

    static func blocks(_ source: String) -> [Block] {
        AgentResponseParser.parse(source)
    }
    static func render(_ source: String, theme: AgentTheme) -> NSAttributedString {
        let blocks = blocks(source)
        return render(AgentMarkdownFootnotes.prepare(blocks, parseRawHTML: true), theme: theme, references: AgentMarkdownReferences.collect(blocks, parseRawHTML: true), rawHTML: true)
    }

    /// Renders blocks as one attributed string. `rawHTML` enables the sanitized inline-HTML subset
    /// of assistant Markdown; user text keeps its tags literal.
    static func render(_ blocks: [Block], theme: AgentTheme, fileLinks: Bool = false, references: [String: String] = [:], compact: Bool = false, lineBreaks: Bool = false, listIndents suppliedListIndents: [Int: CGFloat] = [:], rawHTML: Bool = false, cache: AgentMarkdownRenderCache? = nil) -> NSAttributedString {
        let colors = AgentMarkdownPalette(theme: theme)
        let output = NSMutableAttributedString(string: "")
        // A response's sections arrive with every list item's indent, resolved once over the
        // whole message; only text rendered on its own resolves them here.
        let suppliesAll = blocks.indices.allSatisfy { index in
            if case .list = blocks[index] { return suppliedListIndents[index] != nil }
            return true
        }
        let listIndents = suppliesAll ? suppliedListIndents
            : AgentListLayout.indents(blocks, font: AgentFont.system(compact ? 12 : 14, weight: .light)).merging(suppliedListIndents) { _, supplied in supplied }
        let context = AgentMarkdownRenderCache.Context(palette: theme.palette, scheme: theme.scheme, fileLinks: fileLinks, references: references,
                                                       compact: compact, lineBreaks: lineBreaks, rawHTML: rawHTML, listIndents: listIndents,
                                                       revision: AgentTextScale.revision)
        let reusable = cache?.context == context ? cache?.parts ?? [] : []
        var rendered: [AgentMarkdownRenderCache.Part] = []
        defer { cache?.context = context; cache?.parts = rendered }
        for (blockIndex, block) in blocks.enumerated() {
            // A block renders the same while it and its neighbour do; streaming changes only the last.
            let key = AgentMarkdownRenderCache.Key(block: block, first: blockIndex == 0,
                                                   previous: blockIndex > 0 ? blocks[blockIndex - 1] : nil)
            if cache != nil, reusable.indices.contains(blockIndex), reusable[blockIndex].key == key, let part = reusable[blockIndex].text {
                output.append(part)
                rendered.append(reusable[blockIndex])
                continue
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = (lineBreaks ? 19 : (compact ? 19.5 : 22.75)) * AgentTextScale.factor
            paragraph.maximumLineHeight = paragraph.minimumLineHeight
            paragraph.paragraphSpacingBefore = blockIndex == 0 ? 0 : (compact ? 8 : AgentMarkdownLayout.blockGap)
            paragraph.paragraphSpacing = 0
            paragraph.lineBreakMode = .byWordWrapping
            let text: NSAttributedString
            switch block {
            case .reference, .footnoteDefinition: continue
            case .nested(_, let blocks): text = render(blocks, theme: theme, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML)
            case .footnotes(let notes):
                let content = NSMutableAttributedString(string: "")
                for note in notes {
                    content.append(NSAttributedString(string: "\(note.number). ", attributes: [.font: AgentFont.system(12), .foregroundColor: colors.muted]))
                    content.append(render(note.blocks, theme: theme, fileLinks: fileLinks, references: references, compact: true, lineBreaks: lineBreaks, rawHTML: rawHTML))
                }
                text = content
            case .paragraph(let content):
                text = inline(content, theme: theme, font: AgentFont.system(compact ? 12 : 14, weight: .light), color: compact ? colors.muted : nil, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML)
            case .heading(let level, let content):
                let size: CGFloat = level == 1 ? 20 : level == 2 ? 18 : level == 3 ? 16 : 14
                paragraph.paragraphSpacingBefore = blockIndex == 0 ? 0 : 20
                paragraph.minimumLineHeight = AgentMarkdownLayout.units(AgentTextScale.size(size) * 1.3)
                paragraph.maximumLineHeight = AgentMarkdownLayout.units(AgentTextScale.size(size) * 1.3)
                text = inline(content, theme: theme, font: AgentFont.system(size, weight: .semibold), color: level == 6 ? colors.muted : colors.heading, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML)
            case .list(let marker, let content, let depth, let structure):
                paragraph.headIndent = listIndents[blockIndex] ?? CGFloat(depth + 1) * 20
                let markerFont = marker.hasSuffix(".") ? AgentFont.digits(compact ? 12 : 14, weight: .light) : AgentFont.system(compact ? 12 : 14, weight: .light)
                let markerWidth = ((marker + " ") as NSString).size(withAttributes: [.font: markerFont]).width
                paragraph.firstLineHeadIndent = paragraph.headIndent - markerWidth
                paragraph.tabStops = [NSTextTab(textAlignment: .natural, location: paragraph.headIndent)]
                if blockIndex > 0, case .list(_, _, let previousDepth, let previousStructure) = blocks[blockIndex - 1], previousDepth == depth, structure?.id == previousStructure?.id {
                    paragraph.paragraphSpacingBefore = structure?.isLoose == true ? (compact ? 8 : AgentMarkdownLayout.blockGap) : (compact ? AgentMarkdownLayout.compactListGap : 4)
                }
                let item = NSMutableAttributedString(string: marker + "\t", attributes: [.font: markerFont, .foregroundColor: compact ? colors.muted : colors.body])
                if AgentListBullet.recognizes(marker) {
                    paragraph.firstLineHeadIndent = paragraph.headIndent - 20
                    paragraph.tabStops = [NSTextTab(textAlignment: .natural, location: paragraph.headIndent)]
                    item.addAttributes([.agentListBullet: compact ? colors.muted : colors.body, .foregroundColor: NSColor.clear], range: NSRange(location: 0, length: 1))
                }
                if let state = AgentTaskCheckbox.state(marker: marker, dark: !theme.palette.isLight) {
                    let gutter = AgentListLayout.gutter(structure: structure, blocks: blocks, font: markerFont)
                    paragraph.firstLineHeadIndent = paragraph.headIndent - gutter
                    paragraph.tabStops = [NSTextTab(textAlignment: .natural, location: paragraph.headIndent - gutter + AgentTaskCheckbox.textInset(font: markerFont))]
                    // The checkbox is painted separately; its copyable Unicode character
                    // must not enlarge the line through a fallback symbol font.
                    item.addAttributes([.agentTaskCheckbox: state, .foregroundColor: NSColor.clear, .font: AgentFont.system(1), .agentMarkdownLineFont: markerFont], range: NSRange(location: 0, length: 1))
                }
                item.append(inline(content, theme: theme, font: AgentFont.system(compact ? 12 : 14, weight: .light), color: compact ? colors.muted : nil, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML))
                text = item
            case .math(let latex):
                paragraph.alignment = .center
                paragraph.minimumLineHeight = 0
                paragraph.maximumLineHeight = 0
                let math = NSMutableAttributedString(string: "\u{E000}", attributes: [.font: AgentFont.system(compact ? 12 : 14, weight: .light), .foregroundColor: colors.body])
                AgentMarkdownMath.substitute(["\u{E000}": AgentMarkdownMath.Span(latex: latex, display: true)], in: math, theme: theme)
                text = math
            case .code, .diagram:
                let language: String, content: String
                if case .code(let info, let body, _) = block { language = info; content = body }
                else if case .diagram(let source) = block { language = "mermaid"; content = source }
                else { continue }
                paragraph.lineSpacing = 4
                paragraph.paragraphSpacingBefore = 0
                paragraph.paragraphSpacing = 0
                paragraph.headIndent = 12
                paragraph.firstLineHeadIndent = 12
                let code = NSMutableAttributedString(string: "")
                if !language.isEmpty {
                    code.append(NSAttributedString(string: language + "\n", attributes: [.font: AgentFont.mono(10), .foregroundColor: theme.fgDim]))
                }
                code.append(NSAttributedString(string: content.isEmpty ? " " : content,
                    attributes: [.font: AgentFont.mono(12), .foregroundColor: theme.fg]))
                code.addAttribute(.agentCodeBackground, value: theme.fg(alpha: 0.045),
                                  range: NSRange(location: 0, length: code.length))
                text = code
            case .quote(let content):
                paragraph.headIndent = 16
                paragraph.firstLineHeadIndent = 16
                let quote = NSMutableAttributedString(attributedString: render(AgentResponseParser.parse(content, parseRawHTML: rawHTML), theme: theme, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML))
                if quote.length > 0 {
                    quote.addAttribute(.agentQuoteBorder, value: colors.quoteRule, range: NSRange(location: 0, length: quote.length))
                }
                text = quote
            case .listBlock(let marker, let source, let depth, _):
                paragraph.firstLineHeadIndent = CGFloat(depth) * 18
                paragraph.headIndent = CGFloat(depth) * 18 + 20
                let nested = NSMutableAttributedString(string: marker + "  ", attributes: [.font: AgentFont.system(14, weight: .light), .foregroundColor: colors.muted])
                nested.append(render(AgentResponseParser.parse(source, parseRawHTML: rawHTML), theme: theme, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML))
                text = nested
            case .details(let summary, let source, _):
                let nested = NSMutableAttributedString(attributedString: inline(summary, theme: theme, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML))
                nested.append(NSAttributedString(string: "\n"))
                nested.append(render(AgentResponseParser.parse(source, parseRawHTML: rawHTML), theme: theme, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML))
                text = nested
            case .divider:
                paragraph.paragraphSpacingBefore = 4
                text = NSAttributedString(string: "────────────", attributes: [.foregroundColor: colors.border, .font: AppFont.small])
            case .table(let headers, let rows, _):
                // Compatibility renderer: the rich response view uses a real native column grid.
                let table = ([headers] + rows).map { $0.joined(separator: "\t") }.joined(separator: "\n")
                text = inline(table, theme: theme, fileLinks: fileLinks, references: references, lineBreaks: lineBreaks, rawHTML: rawHTML)
            }
            if lineBreaks { paragraph.paragraphSpacingBefore = 0 }
            // Inline math keeps the line's height, as a fraction does in a browser, unless it
            // is so tall it would overlap the lines around it; then the line grows.
            if paragraph.maximumLineHeight > 0, tallestAttachment(in: text) > paragraph.maximumLineHeight * 1.5 {
                paragraph.maximumLineHeight = 0
            }
            let part = NSMutableAttributedString(attributedString: text)
            if case .heading = block, part.length > 0 {
                part.addAttribute(.agentMarkdownHeading, value: text.string, range: NSRange(location: 0, length: part.length))
            }
            part.append(NSAttributedString(string: "\n"))
            if case .quote = block {
                part.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: part.length)) { value, range, _ in
                    let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                    style.headIndent += 16
                    style.firstLineHeadIndent += 16
                    part.addAttribute(.paragraphStyle, value: style, range: range)
                }
            } else {
                part.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: part.length))
            }
            if rawHTML { AgentInlineHTML.applyBaseDirection(to: part) }
            if !block.isCodeLike { AgentWritingDirection.resolve(part) }
            if block.isCodeLike {
                let first = (part.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
                let firstStyle = paragraph.mutableCopy() as? NSMutableParagraphStyle ?? paragraph
                firstStyle.paragraphSpacingBefore = 10
                part.addAttribute(.paragraphStyle, value: firstStyle, range: first)
                let last = (part.string as NSString).paragraphRange(for: NSRange(location: max(0, part.length - 1), length: 0))
                let lastStyle = (part.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? paragraph
                lastStyle.paragraphSpacing = 16
                part.addAttribute(.paragraphStyle, value: lastStyle, range: last)
            }
            output.append(part)
            // A task list's gutter depends on every item in it, so those stay uncached.
            var taskList = false
            if case .list(let marker, _, _, _) = block { taskList = AgentTaskCheckbox.state(marker: marker, dark: false) != nil }
            if let cache {
                cache.renderedBlocks += 1
                rendered.append(.init(key: key, text: taskList ? nil : part))
            }
        }
        if output.length > 0 { output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1)) }
        return output
    }

    static func tallestAttachment(in text: NSAttributedString) -> CGFloat {
        var tallest: CGFloat = 0
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment { tallest = max(tallest, attachment.bounds.height) }
        }
        return tallest
    }

    static func plain(_ source: String, theme: AgentTheme, muted: Bool = false, monospaced: Bool = false) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = monospaced ? 3 : 5
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: source, attributes: [
            .font: monospaced ? AgentFont.mono(12) : AgentFont.system(14, weight: .light),
            .foregroundColor: muted ? theme.fgMuted : theme.fg, .paragraphStyle: paragraph,
        ])
    }

    static func inline(_ text: String, theme: AgentTheme, font: NSFont = AgentFont.system(14, weight: .light), color: NSColor? = nil,
                       fileLinks: Bool = false, references: [String: String] = [:], lineBreaks: Bool = false, normalizeWhitespace: Bool = true,
                       rawHTML: Bool = false) -> NSAttributedString {
        let colors = AgentMarkdownPalette(theme: theme)
        // Math is cut out first so references, escapes and emphasis never rewrite LaTeX.
        let math = AgentMarkdownMath.extract(text)
        // Assistant HTML becomes Markdown and placeholders before Foundation sees the source.
        let html = rawHTML ? AgentInlineHTML.extract(math.text) : AgentInlineHTML.Extraction(text: math.text)
        let text = AgentMarkdownSource.inlineSource(AgentMarkdownWhitespace.prepare(escapingSingleTildes(escapingLiteralUnderscores(AgentMarkdownReferences.resolve(html.text, definitions: references)))))
        var options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        options.appliesSourcePositionAttributes = true
        let labels = AgentMarkdownSource.InlineLabels(text)
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            let plain = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color ?? colors.body])
            AgentMarkdownMath.substitute(math.spans, in: plain, theme: theme)
            AgentInlineHTML.apply(html.pairs, to: plain, theme: theme)
            return plain
        }
        let result = NSMutableAttributedString(string: "")
        var lastChip: String?
        for (runIndex, run) in parsed.runs.enumerated() {
            if let url = run.link, let thread = AgentThreadLink(url.absoluteString) {
                // One chip per link, even when emphasis splits its label into several runs.
                guard url.absoluteString != lastChip else { continue }
                lastChip = url.absoluteString
                let label = String(parsed[run.range].characters)
                result.append(AgentThreadLink.chip(thread, title: thread.chipTitle(label: label, knownTitle: nil), font: font,
                                                   color: colors.link, background: colors.link.withAlphaComponent(0.12), identity: "thread:\(runIndex)"))
                continue
            }
            if let url = run.link, let citation = AgentAssistantCitation.parse(url.absoluteString) {
                // A sent quotation shows the quoted words, as it did in the composer.
                guard url.absoluteString != lastChip else { continue }
                lastChip = url.absoluteString
                result.append(AgentComposerCitation.chip(citation, font: font, color: colors.link,
                                                         background: colors.link.withAlphaComponent(0.12), identity: "citation:\(runIndex)"))
                continue
            }
            lastChip = nil
            let intent = run.inlinePresentationIntent ?? []
            let inheritedWeight = (font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? NSNumber
            var runFont = intent.contains(.code)
                ? AgentInlineCodeLayout.font(size: font.pointSize * 0.85, weight: NSFont.Weight(rawValue: inheritedWeight?.doubleValue ?? 0)) : font
            if intent.contains(.stronglyEmphasized) {
                if intent.contains(.code) { runFont = AgentInlineCodeLayout.font(size: runFont.pointSize, weight: .semibold) }
                else {
                    let descriptor = runFont.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue]])
                    runFont = NSFont(descriptor: descriptor, size: runFont.pointSize) ?? runFont
                }
            }
            if intent.contains(.emphasized) || font.fontDescriptor.symbolicTraits.contains(.italic) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: color ?? colors.body]
            if intent.contains(.lineBreak) { attributes[.agentMarkdownHardBreak] = true }
            if intent.contains(.code) {
                attributes[.foregroundColor] = colors.heading
                attributes[.agentInlineCodeBackground] = colors.inlineCodeBackground
                attributes[.agentInlineCode] = true
                attributes[.agentInlineCodeIdentity] = String(runIndex)
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            // Inline images keep their alternative text; assistant prose swaps it for a thumbnail.
            if run.link == nil, let image = run.imageURL { attributes[.agentInlineMediaSource] = image.relativeString }
            let value = String(parsed[run.range].characters)
            let originalLabel = run.markdownSourcePosition.flatMap { labels.label(at: $0) } ?? value
            let protocolLabel = originalLabel.lowercased()
            let keepsProtocol = run.link != nil && (protocolLabel.hasPrefix("http://") || protocolLabel.hasPrefix("https://"))
            let target = run.link.flatMap { AgentResponseLink.parse($0.relativeString) }
                ?? (run.link == nil && intent.contains(.code) && value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
                    ? AgentResponseLink.inferredFile(value) : nil)
            if let target {
                switch target {
                case .fragment where run.link != nil:
                    attributes[.link] = target.attributeURL
                    attributes[.foregroundColor] = colors.link
                case .external(let url) where run.link != nil:
                    attributes[.link] = url
                    attributes[.foregroundColor] = colors.link
                case .file(let path, let line) where fileLinks:
                    let column = run.link.flatMap { AgentConversationFileTarget.parse($0.relativeString)?.column }
                    attributes[.link] = AgentResponseLink.fileURL(path: path, line: line, column: column)
                    attributes[.foregroundColor] = colors.link
                default: break
                }
            }
            if run.link != nil, let position = run.markdownSourcePosition {
                attributes[.agentExternalLinkIdentity] = labels.identity(at: position)
            }
            if let url = run.link, url.scheme == "tab-agent-footnote",
               let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                attributes[.link] = url
                attributes[.font] = AgentFont.system(11, weight: .semibold)
                attributes[.foregroundColor] = colors.link
                if url.host == "reference" { attributes[.baselineOffset] = 4 }
                if let anchor = parts.queryItems?.first(where: { $0.name == "anchor" })?.value {
                    attributes[.agentMarkdownAnchor] = anchor
                }
            }
            if let url = run.link, url.scheme != "tab-agent-footnote",
               let position = run.markdownSourcePosition,
               let label = labels.label(at: position), label != text {
                let content = NSMutableAttributedString(attributedString: inline(label, theme: theme, font: runFont,
                    color: attributes[.foregroundColor] as? NSColor, fileLinks: false, lineBreaks: lineBreaks, normalizeWhitespace: false))
                let range = NSRange(location: 0, length: content.length)
                if let link = attributes[.link] { content.addAttribute(.link, value: link, range: range) }
                if let identity = attributes[.agentExternalLinkIdentity] { content.addAttribute(.agentExternalLinkIdentity, value: identity, range: range) }
                var codeIdentities: [(NSRange, String)] = []
                content.enumerateAttribute(.agentInlineCodeIdentity, in: range) { value, span, _ in
                    if let identity = value as? String { codeIdentities.append((span, "label:\(runIndex):\(identity)")) }
                }
                for (span, identity) in codeIdentities { content.addAttribute(.agentInlineCodeIdentity, value: identity, range: span) }
                if keepsProtocol, content.length > 0 { content.addAttribute(.agentExternalLinkProtocol, value: true, range: NSRange(location: 0, length: 1)) }
                if let strike = attributes[.strikethroughStyle] { content.addAttribute(.strikethroughStyle, value: strike, range: range) }
                result.append(content)
            } else {
                if keepsProtocol { attributes[.agentExternalLinkProtocol] = true }
                result.append(NSAttributedString(string: value, attributes: attributes))
            }
        }
        AgentMarkdownCJK.applyEmphasis(to: result, source: text)
        if normalizeWhitespace { result.setAttributedString(AgentMarkdownWhitespace.collapse(result, lineBreaks: lineBreaks)) }
        AgentMarkdownMath.substitute(math.spans, in: result, theme: theme)
        AgentInlineHTML.apply(html.pairs, to: result, theme: theme)
        if let detector = linkDetector {
            let string = result.string as NSString
            detector.enumerateMatches(in: result.string, range: NSRange(location: 0, length: result.length)) { match, _, _ in
                guard let match, let url = match.url, match.range.length > 0,
                      Self.isExplicitWebLink(string.substring(with: match.range)),
                      result.attribute(.link, at: match.range.location, effectiveRange: nil) == nil,
                      result.attribute(.agentInlineCode, at: match.range.location, effectiveRange: nil) == nil,
                      let target = AgentResponseLink.parse(url.absoluteString), case .external = target else { return }
                result.addAttributes([.link: url, .foregroundColor: colors.link, .agentExternalLinkProtocol: true, .agentExternalLinkIdentity: "detected:\(match.range.location):\(match.range.length)"], range: match.range)
            }
        }
        result.addAttribute(.agentMarkdownLineFont, value: font, range: NSRange(location: 0, length: result.length))
        if normalizeWhitespace {
            AgentExternalLinkLayout.mark(result, fontSize: font.pointSize, color: colors.link, theme: theme)
            AgentInlineCodeLayout.mark(result)
        }
        return result
    }
}

extension AgentMarkdown {
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Prose links only what is written as a link: a scheme or `www.`. The detector also
    /// reads `main.rs`, `lib.rs` or `notes.ai` as web hosts, which in a coding
    /// conversation are file names.
    nonisolated static func isExplicitWebLink(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return ["http://", "https://", "mailto:", "www."].contains { lowered.hasPrefix($0) }
    }

    /// Python's special names, which CommonMark would read as strong emphasis: `__init__`.
    nonisolated static let dunderNames: Set<String> = [
        "init", "main", "name", "file", "dict", "doc", "all", "slots", "class", "module", "repr", "str", "call",
        "enter", "exit", "aenter", "aexit", "len", "iter", "next", "getattr", "getattribute", "setattr", "getitem",
        "setitem", "eq", "hash", "new", "del", "version", "future", "pycache", "post_init", "init_subclass", "builtins",
        "tests", "mocks", "snapshots", "fixtures", "dirname", "filename",
    ]

    /// `source` with the underscores of paths and special names escaped, outside code spans,
    /// link destinations and autolinks: `src/__tests__/a_b.ts` and `__init__` are written
    /// out, not read as emphasis. A word wrapped whole in underscores keeps its emphasis.
    nonisolated static func escapingLiteralUnderscores(_ source: String) -> String {
        guard source.contains("__") || source.contains("_") && source.contains("/") else { return source }
        var output = ""
        output.reserveCapacity(source.utf8.count + 8)
        var word = ""
        func flushWord() {
            defer { word = "" }
            guard word.contains("_"), isLiteralUnderscoreWord(word) else { output += word; return }
            let characters = Array(word)
            // Underscores opening and closing a whole path are its emphasis; a special name's are its own.
            var leading = 0, trailing = characters.count
            if characters.first == "_" || characters.first == "*", !isDunder(word) {
                let last = characters.lastIndex { !".,;:!?)".contains($0) } ?? characters.count - 1
                if characters[last] == characters[0] {
                    while leading < characters.count, characters[leading] == characters[0] { leading += 1 }
                    trailing = last + 1
                    while trailing > leading, characters[trailing - 1] == characters[0] { trailing -= 1 }
                }
            }
            for (index, character) in characters.enumerated() {
                if character == "_", index >= leading, index < trailing, index == 0 || characters[index - 1] != "\\" { output += "\\_" }
                else { output.append(character) }
            }
        }
        let characters = Array(source)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace {
                flushWord(); output.append(character); index += 1; continue
            }
            switch character {
            case "`":
                flushWord()
                var count = 0
                while index + count < characters.count, characters[index + count] == "`" { count += 1 }
                var end = index + count
                var closing: Int?
                while end < characters.count {
                    guard characters[end] == "`" else { end += 1; continue }
                    var length = 0
                    while end + length < characters.count, characters[end + length] == "`" { length += 1 }
                    if length == count { closing = end + length; break }
                    end += length
                }
                let stop = closing ?? index + count
                output += String(characters[index..<stop]); index = stop
            case "]" where index + 1 < characters.count && characters[index + 1] == "(":
                word.append("]")
                flushWord()
                var end = index + 2, depth = 1
                while end < characters.count, depth > 0, !characters[end].isNewline {
                    if characters[end] == "\\" { end += 1 } else if characters[end] == "(" { depth += 1 } else if characters[end] == ")" { depth -= 1 }
                    end += 1
                }
                end = min(end, characters.count)
                output += String(characters[(index + 1)..<end]); index = end
            case "<":
                var end = index + 1
                while end < characters.count, characters[end] != ">", characters[end] != "<", !characters[end].isWhitespace { end += 1 }
                if end < characters.count, characters[end] == ">", characters[index..<end].contains(where: { $0 == ":" || $0 == "@" }) {
                    flushWord()
                    output += String(characters[index...end]); index = end + 1
                } else { word.append(character); index += 1 }
            case "[", "(":
                // A label or parenthesis starts a word of its own.
                flushWord(); output.append(character); index += 1
            default:
                word.append(character); index += 1
            }
        }
        flushWord()
        return output
    }

    /// A path (`a/b_c`, `x/__init__.py`), a file name with a special name (`__init__.py`), or a
    /// special name (`__main__`), possibly followed by punctuation or a call's parentheses.
    nonisolated static func isLiteralUnderscoreWord(_ word: String) -> Bool {
        let core = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)*\"'"))
        // Bare web addresses become links as written, so they keep their underscores unescaped.
        if core.contains("://") || core.lowercased().hasPrefix("www.") { return false }
        return core.contains("/") || isDunder(word)
    }

    /// A Python special name such as `__init__`, `__main__.py` or `__init__()`.
    nonisolated static func isDunder(_ word: String) -> Bool {
        var name = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?*\"'"))
        if name.hasSuffix("()") { name.removeLast(2) }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)*\"'"))
        if let dot = name.lastIndex(of: "."), name[name.index(after: dot)...].allSatisfy({ $0.isLetter || $0.isNumber }) {
            name = String(name[..<dot])
        }
        guard name.hasPrefix("__"), name.hasSuffix("__"), name.count > 4 else { return false }
        return dunderNames.contains(String(name.dropFirst(2).dropLast(2)))
    }

    /// `source` with each lone `~` escaped, outside code spans, link destinations and
    /// autolinks. Strikethrough takes `~~`: a single tilde means "about" (`~5 min`, `vs~3x`),
    /// and Foundation would strike everything between two of them.
    nonisolated static func escapingSingleTildes(_ source: String) -> String {
        guard source.contains("~") else { return source }
        let characters = Array(source)
        var output = ""
        output.reserveCapacity(characters.count + 8)
        var index = 0
        func run(of character: Character, from start: Int) -> Int {
            var end = start
            while end < characters.count, characters[end] == character { end += 1 }
            return end - start
        }
        while index < characters.count {
            let character = characters[index]
            switch character {
            case "\\" where index + 1 < characters.count:
                output.append(character); output.append(characters[index + 1]); index += 2
            case "`":
                // A code span is copied whole; an unmatched run is ordinary text.
                let count = run(of: "`", from: index)
                var end = index + count
                var closing: Int?
                while end < characters.count {
                    guard characters[end] == "`" else { end += 1; continue }
                    let length = run(of: "`", from: end)
                    if length == count { closing = end + length; break }
                    end += length
                }
                let stop = closing ?? index + count
                output += String(characters[index..<stop]); index = stop
            case "]" where index + 1 < characters.count && characters[index + 1] == "(":
                var end = index + 2, depth = 1
                while end < characters.count, depth > 0, !characters[end].isNewline {
                    if characters[end] == "\\" { end += 1 } else if characters[end] == "(" { depth += 1 } else if characters[end] == ")" { depth -= 1 }
                    end += 1
                }
                end = min(end, characters.count)
                output += String(characters[index..<end]); index = end
            case "<":
                var end = index + 1
                while end < characters.count, characters[end] != ">", characters[end] != "<", !characters[end].isWhitespace { end += 1 }
                if end < characters.count, characters[end] == ">", characters[index..<end].contains(where: { $0 == ":" || $0 == "@" }) {
                    output += String(characters[index...end]); index = end + 1
                } else { output.append(character); index += 1 }
            case "~":
                let count = run(of: "~", from: index)
                output += count == 1 ? "\\~" : String(repeating: "~", count: count)
                index += count
            default:
                output.append(character); index += 1
            }
        }
        return output
    }
}

private extension NSAttributedString.Key {
    static let agentCodeBackground = NSAttributedString.Key("TabAgentCodeBackground")
    static let agentQuoteBorder = NSAttributedString.Key("TabAgentQuoteBorder")
    static let agentInlineCode = NSAttributedString.Key("TabAgentInlineCode")
}

extension NSAttributedString.Key {
    /// The leading whitespace of a code line, which a wrap never breaks after.
    static let agentCodeIndent = NSAttributedString.Key("TabAgentCodeIndent")
    static let agentMarkdownLineFont = NSAttributedString.Key("TabAgentMarkdownLineFont")
    static let agentTerminalBackground = NSAttributedString.Key("TabAgentTerminalBackground")
    static let agentInlineCodeBackground = NSAttributedString.Key("TabAgentInlineCodeBackground")
    /// A layout-manager temporary attribute (an `NSColor`) that Find paints behind its
    /// matches. It has its own key so that other temporary backgrounds, such as a followed
    /// citation, never erase it or are erased by it.
    static let agentFindHighlight = NSAttributedString.Key("TabFindHighlight")
}

/// Draw a single full-width surface around each fenced block, including wrapped lines.
private final class AgentTextLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    struct FadeSpan {
        let range: NSRange
        let startTime: CFTimeInterval
    }

    /// How long one word takes to fade in.
    static let fadeDuration: CFTimeInterval = 0.2
    /// The longest a streamed chunk's words are spread over. Updates arrive about every 80 ms;
    /// spreading a chunk's words over the time until the next one turns a chunk that would pop
    /// in at once into a steady reveal, without holding any text back.
    static let maxStagger: CFTimeInterval = 0.1
    /// The most time between two words' fades.
    static let wordStep: CFTimeInterval = 0.02
    /// Most fading spans one chunk makes: longer chunks fade in groups of words.
    static let maxWordGroups = 24
    /// A chunk longer than this, such as a row mounted mid-stream, fades in as one.
    static let maxStaggeredLength = 2_000

    /// Off while the text streams, so half-written link hosts are never looked up.
    var fetchesFavicons = true
    /// The theme branded link icons are drawn in: the conversation's.
    var iconTheme: AgentTheme?
    /// Where link icons come from; tests stand in their own.
    var favicons: AgentLinkFavicon?
    /// Newly streamed character ranges currently fading in, in text order; empty when idle.
    private(set) var activeFades: [FadeSpan] = []
    private var lastFadeTime: CFTimeInterval?
    override init() {
        super.init()
        // Rich-text rows ensure layout when measured. Background TextKit work
        // would queue work for evicted rows and delay the main run loop.
        backgroundLayoutEnabled = false
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Fades `range` in word by word, spread over about the time since the last chunk.
    func addFade(range: NSRange, now: CFTimeInterval = CACurrentMediaTime()) {
        guard range.length > 0 else { return }
        activeFades.removeAll { now - $0.startTime >= Self.fadeDuration || $0.range.location >= range.location }
        for index in activeFades.indices where NSMaxRange(activeFades[index].range) > range.location {
            let clamped = NSRange(location: activeFades[index].range.location, length: range.location - activeFades[index].range.location)
            activeFades[index] = FadeSpan(range: clamped, startTime: activeFades[index].startTime)
        }
        activeFades.removeAll { $0.range.length <= 0 }
        let interval = lastFadeTime.map { now - $0 } ?? Self.maxStagger
        lastFadeTime = now
        guard range.length <= Self.maxStaggeredLength, let string = textStorage?.string as NSString?,
              NSMaxRange(range) <= string.length else {
            activeFades.append(FadeSpan(range: range, startTime: now))
            return
        }
        let groups = Self.wordGroups(in: string, range: range, limit: Self.maxWordGroups)
        // Chunks closer together than the shortest spread overlap: earlier words keep their turns.
        let spread = min(Self.maxStagger, max(Self.maxStagger * 0.4, interval * 0.9))
        let step = groups.count > 1 ? min(Self.wordStep, spread / CFTimeInterval(groups.count - 1)) : 0
        for (index, group) in groups.enumerated() {
            activeFades.append(FadeSpan(range: group, startTime: now + CFTimeInterval(index) * step))
        }
    }

    /// `range` cut into words, each with the space after it, merged into at most `limit` groups.
    nonisolated static func wordGroups(in string: NSString, range: NSRange, limit: Int) -> [NSRange] {
        var words: [NSRange] = []
        var start = range.location
        var inSpace = false, hasWord = false
        let spaces = CharacterSet.whitespacesAndNewlines
        for index in range.location..<NSMaxRange(range) {
            let isSpace = Unicode.Scalar(string.character(at: index)).map { spaces.contains($0) } ?? false
            if !isSpace, inSpace, hasWord {
                words.append(NSRange(location: start, length: index - start))
                start = index
            }
            if !isSpace { hasWord = true }
            inSpace = isSpace
        }
        words.append(NSRange(location: start, length: NSMaxRange(range) - start))
        guard words.count > limit, limit > 0 else { return words }
        let size = (words.count + limit - 1) / limit
        return stride(from: 0, to: words.count, by: size).map { first in
            let last = words[min(words.count, first + size) - 1]
            return NSRange(location: words[first].location, length: NSMaxRange(last) - words[first].location)
        }
    }

    func clearFades() {
        activeFades.removeAll(keepingCapacity: false)
        lastFadeTime = nil
    }

    @discardableResult
    func pruneExpiredFades(now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        activeFades.removeAll { now - $0.startTime >= Self.fadeDuration }
        return !activeFades.isEmpty
    }

    func fadeDirtyRect(in container: NSTextContainer, origin: NSPoint) -> NSRect? {
        guard let storage = textStorage, !activeFades.isEmpty else { return nil }
        let length = storage.length
        var union: NSRect?
        for span in activeFades {
            let clamped = NSIntersectionRange(span.range, NSRange(location: 0, length: length))
            guard clamped.length > 0 else { continue }
            let glyphs = glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            let rect = boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -2, dy: -2)
            union = union?.union(rect) ?? rect
        }
        return union
    }

    private func alpha(for span: FadeSpan, now: CFTimeInterval) -> CGFloat {
        let progress = max(0, min(1, (now - span.startTime) / Self.fadeDuration))
        let eased = 1 - (1 - progress) * (1 - progress) * (1 - progress)
        return CGFloat(eased)
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes indexes: UnsafePointer<Int>,
                       font: NSFont, forGlyphRange range: NSRange) -> Int {
        guard let textStorage else { return 0 }
        var adjusted = Array(UnsafeBufferPointer(start: glyphs, count: range.length))
        var properties = Array(UnsafeBufferPointer(start: props, count: range.length))
        var changed = false
        for index in adjusted.indices {
            let key: NSAttributedString.Key = textStorage.attribute(.agentExternalLinkGroup, at: indexes[index], effectiveRange: nil) != nil ? .agentExternalLinkGroup : .agentInlineCodeBoundary
            guard textStorage.attribute(key, at: indexes[index], effectiveRange: nil) != nil else { continue }
            var character = NSRange()
            _ = textStorage.attribute(key, at: indexes[index], effectiveRange: &character)
            adjusted[index] = 0
            properties[index] = indexes[index] == character.location && (index == 0 || indexes[index - 1] != indexes[index]) ? .controlCharacter : .null
            changed = true
        }
        guard changed else { return 0 }
        layoutManager.setGlyphs(&adjusted, properties: &properties, characterIndexes: indexes, font: font, forGlyphRange: range)
        return range.length
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt index: Int) -> Bool {
        allowsLinkBreak(at: index)
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByHyphenatingBeforeCharacterAt index: Int) -> Bool {
        allowsLinkBreak(at: index)
    }

    private func allowsLinkBreak(at index: Int) -> Bool {
        guard let textStorage, index < textStorage.length else { return true }
        // A code line's indentation stays with its first word: breaking after it would leave
        // the indentation alone on a line and start the code at column zero.
        if textStorage.attribute(.agentCodeIndent, at: index, effectiveRange: nil) != nil
            || (index > 0 && textStorage.attribute(.agentCodeIndent, at: index - 1, effectiveRange: nil) != nil) { return false }
        // Each prefix carries its own value, so its start is where the value changes. Asking
        // for the longest effective range instead walks every attribute run of the storage,
        // which made each wrapped line cost O(document).
        guard let value = textStorage.attribute(.agentExternalLinkNoBreak, at: index, effectiveRange: nil) as? NSValue else { return true }
        return index == 0 || textStorage.attribute(.agentExternalLinkNoBreak, at: index - 1, effectiveRange: nil) as? NSValue != value
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        guard let textStorage else { return false }
        let range = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        var lineFont: NSFont?
        textStorage.enumerateAttribute(.agentMarkdownLineFont, in: range) { value, _, stop in
            if let font = value as? NSFont { lineFont = font; stop.pointee = true }
        }
        guard let font = lineFont,
              let paragraph = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle,
              paragraph.minimumLineHeight > 0, paragraph.minimumLineHeight == paragraph.maximumLineHeight else { return false }
        // Chromium rounds font ascent/descent, then floors half-leading. TextKit
        // places all extra leading above the baseline. Preserve table padding and
        // paragraph-before spacing already included in the supplied baseline.
        let ascent = font.ascender.rounded(), descent = (-font.descender).rounded()
        let lineHeight = paragraph.minimumLineHeight
        let browserBaseline = ascent + floor((lineHeight - ascent - descent) / 2)
        baselineOffset.pointee -= lineHeight - descent - browserBaseline
        // Inline math taller than the line grows its line box, as CSS grows one for an inline
        // block: a fraction's numerator or a superscript must not be cut off at the top of
        // the text or drawn over the line above.
        var math: [NSTextAttachment] = []
        textStorage.enumerateAttribute(.agentMathSource, in: range) { value, span, _ in
            if value != nil, let attachment = textStorage.attribute(.attachment, at: span.location, effectiveRange: nil) as? NSTextAttachment { math.append(attachment) }
        }
        if !math.isEmpty {
            // TextKit placed this baseline for the attachment's height; the line keeps the
            // text's baseline, as its neighbours do.
            let baseline = lineFragmentRect.pointee.height - lineHeight + browserBaseline
            let above = math.map { $0.bounds.maxY - baseline }.max() ?? 0
            let below = math.map { baseline - $0.bounds.minY - lineFragmentRect.pointee.height }.max() ?? 0
            let grow = ceil(max(0, above)), extra = ceil(max(0, below))
            baselineOffset.pointee = baseline + grow
            lineFragmentRect.pointee.size.height += grow + extra
            lineFragmentUsedRect.pointee.size.height += grow + extra
        }
        return true
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                       forControlCharacterAt index: Int) -> NSLayoutManager.ControlCharacterAction {
        let hasBox = textStorage?.attribute(.agentExternalLinkFontSize, at: index, effectiveRange: nil) != nil || textStorage?.attribute(.agentInlineCodeBoundary, at: index, effectiveRange: nil) != nil
        return hasBox ? .whitespace : action
    }

    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int,
                       for textContainer: NSTextContainer, proposedLineFragment: NSRect, glyphPosition: NSPoint,
                       characterIndex: Int) -> NSRect {
        guard let textStorage else { return .zero }
        let size = textStorage.attribute(.agentExternalLinkFontSize, at: characterIndex, effectiveRange: nil) as? CGFloat
        let key: NSAttributedString.Key = size != nil ? .agentExternalLinkGroup : .agentInlineCodeBoundary
        var range = NSRange()
        guard textStorage.attribute(key, at: characterIndex, effectiveRange: &range) != nil else { return .zero }
        let label = textStorage.attributedSubstring(from: range)
        let codeWidth = AgentInlineCodeLayout.additionalWidth(label)
        return NSRect(x: 0, y: 0, width: label.size().width + (size.map { AgentExternalLinkLayout.inset(fontSize: $0) } ?? 0) + codeWidth, height: label.size().height)
    }

    /// The remote-image setting of the conversation this text shows; text outside one
    /// fetches no link icon.
    @MainActor private var remoteImagePolicy: RemoteImagePolicy {
        var view: NSView? = textContainers.first?.textView
        while let current = view {
            if let scope = current as? AgentRemoteImageScope { return scope.remoteImagePolicy }
            view = current.superview
        }
        return .never
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if activeFades.isEmpty {
            super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        } else {
            drawGlyphsWithFades(forGlyphRange: glyphsToShow, at: origin)
        }
        guard let textStorage else { return }
        let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        for key in [NSAttributedString.Key.agentExternalLinkGroup, .agentInlineCodeBoundary] {
            textStorage.enumerateAttribute(key, in: visible) { value, visibleRange, _ in
                guard value != nil else { return }
                if key == .agentInlineCodeBoundary, textStorage.attribute(.agentExternalLinkGroup, at: visibleRange.location, effectiveRange: nil) != nil { return }
                var range = NSRange()
                _ = textStorage.attribute(key, at: visibleRange.location, effectiveRange: &range)
                let size = textStorage.attribute(.agentExternalLinkFontSize, at: range.location, effectiveRange: nil) as? CGFloat
                guard let font = textStorage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
                let glyph = self.glyphIndexForCharacter(at: range.location)
                let fragment = self.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let location = self.location(forGlyphAt: glyph)
                if let size, let url = textStorage.attribute(.link, at: range.location, effectiveRange: nil) as? URL {
                    let color = textStorage.attribute(.agentExternalLinkColor, at: range.location, effectiveRange: nil) as? NSColor ?? .linkColor
                    // Native text drawing runs on the UI actor; Foundation's enumeration
                    // callback does not carry that isolation in its signature.
                    let fileIcon = textStorage.attribute(.agentFileLinkImage, at: range.location, effectiveRange: nil) as? NSImage
                    let fetch = fetchesFavicons
                    let icon = fileIcon ?? MainActor.assumeIsolated {
                        (self.favicons ?? AgentLinkFavicon.shared).image(for: url, color: color, theme: self.iconTheme, manager: self,
                                                                         fetch: fetch, remoteImages: { self.remoteImagePolicy })
                    }
                    if let image = icon {
                        let rect = NSRect(x: origin.x + fragment.minX + location.x + size * 0.25,
                            y: origin.y + fragment.minY + location.y - 14 + size * 0.125, width: 14, height: 14)
                        NSGraphicsContext.saveGraphicsState()
                        if fileIcon == nil && AgentLinkFavicon.host(for: url).flatMap(AgentLinkFavicon.brand(for:)) == nil {
                            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).addClip()
                        }
                        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                        NSGraphicsContext.restoreGraphicsState()
                    }
                }
                let label = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: range))
                label.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: label.length))
                label.removeAttribute(.link, range: NSRange(location: 0, length: label.length))
                let leading = textStorage.attribute(.agentInlineCodeLeading, at: range.location, effectiveRange: nil) as? CGFloat ?? 0
                label.draw(at: NSPoint(x: origin.x + fragment.minX + location.x + (size.map { AgentExternalLinkLayout.inset(fontSize: $0) } ?? 0) + leading,
                                       y: origin.y + fragment.minY + location.y - font.ascender))
            }
        }
        textStorage.enumerateAttribute(.agentListBullet, in: visible) { value, range, _ in
            guard let color = value as? NSColor,
                  let font = textStorage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont,
                  let style = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle else { return }
            let glyph = self.glyphIndexForCharacter(at: range.location)
            let fragment = self.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let baseline = origin.y + fragment.minY + self.location(forGlyphAt: glyph).y
            var rect = AgentListBullet.rect(textX: origin.x + fragment.minX + style.headIndent, baseline: baseline, font: font)
            // A right-to-left item's marker stands to the right of its text.
            if AgentWritingDirection.isRightToLeft(style) { rect.origin.x = origin.x + fragment.maxX - (rect.maxX - origin.x - fragment.minX) }
            AgentListBullet.draw((textStorage.string as NSString).substring(with: range), rect: rect, color: color)
        }
        textStorage.enumerateAttribute(.agentTaskCheckbox, in: visible) { value, range, _ in
            guard let state = value as? Int else { return }
            let glyph = self.glyphIndexForCharacter(at: range.location)
            let fragment = self.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let location = self.location(forGlyphAt: glyph)
            let style = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let x = AgentWritingDirection.isRightToLeft(style)
                ? origin.x + fragment.maxX - (style?.firstLineHeadIndent ?? 0) - AgentTaskCheckbox.size
                : origin.x + fragment.minX + location.x
            MainActor.assumeIsolated {
                AgentTaskCheckbox.draw(state: state, in: NSRect(x: x,
                    y: origin.y + fragment.minY + (style?.paragraphSpacingBefore ?? 0) + AgentTaskCheckbox.top,
                    width: AgentTaskCheckbox.size, height: AgentTaskCheckbox.size))
            }
        }
    }

    private func drawGlyphsWithFades(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        let now = CACurrentMediaTime()
        guard pruneExpiredFades(now: now), let storage = textStorage, storage.length > 0 else {
            super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
            return
        }
        let maxGlyph = NSMaxRange(glyphsToShow)
        var cursor = glyphsToShow.location
        for span in activeFades {
            let clamped = NSIntersectionRange(span.range, NSRange(location: 0, length: storage.length))
            guard clamped.length > 0 else { continue }
            let fadeGlyphs = NSIntersectionRange(glyphRange(forCharacterRange: clamped, actualCharacterRange: nil), glyphsToShow)
            guard fadeGlyphs.length > 0, NSMaxRange(fadeGlyphs) > cursor else { continue }
            let start = max(cursor, fadeGlyphs.location)
            if start > cursor {
                super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: start - cursor), at: origin)
            }
            let segment = NSRange(location: start, length: NSMaxRange(fadeGlyphs) - start)
            let segmentAlpha = alpha(for: span, now: now)
            if segmentAlpha <= 0.001 {
                // A word whose turn has not come yet is laid out but not drawn.
            } else if segmentAlpha < 0.999, let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.setAlpha(segmentAlpha)
                super.drawGlyphs(forGlyphRange: segment, at: origin)
                context.restoreGState()
            } else {
                super.drawGlyphs(forGlyphRange: segment, at: origin)
            }
            cursor = NSMaxRange(segment)
        }
        if cursor < maxGlyph {
            super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: maxGlyph - cursor), at: origin)
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let textStorage, let container = textContainers.first {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            textStorage.enumerateAttribute(.agentInlineCodeIdentity, in: visible) { value, range, _ in
                guard value != nil, let color = textStorage.attribute(.agentInlineCodeBackground, at: range.location, effectiveRange: nil) as? NSColor,
                      let font = textStorage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
                let glyphs = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                self.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, lineGlyphs, _ in
                    let part = NSIntersectionRange(glyphs, lineGlyphs)
                    guard part.length > 0 else { return }
                    let baseline = fragment.minY + self.location(forGlyphAt: part.location).y
                    let character = self.characterIndexForGlyph(at: part.location)
                    let linkSize = textStorage.attribute(.agentExternalLinkFontSize, at: character, effectiveRange: nil) as? CGFloat
                    let inset = linkSize.map { AgentExternalLinkLayout.inset(fontSize: $0) } ?? 0
                    let leadingClone = part.location > glyphs.location ? AgentInlineCodeLayout.inset(font: font) : 0
                    let trailingClone = NSMaxRange(part) < NSMaxRange(glyphs) ? AgentInlineCodeLayout.inset(font: font) : 0
                    let painted = trailingClone > 0 ? AgentInlineCodeLayout.visibleGlyphs(part, manager: self, storage: textStorage) : part
                    let used = self.boundingRect(forGlyphRange: painted, in: container)
                    let rect = AgentInlineCodeLayout.backgroundRect(x: origin.x + used.minX + inset - leadingClone,
                        width: used.width - inset + leadingClone + trailingClone, baseline: origin.y + baseline, font: font)
                    color.setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
                }
            }
            textStorage.enumerateAttribute(.agentTerminalBackground, in: visible) { value, range, _ in
                guard let color = value as? NSColor,
                      let font = textStorage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
                let glyphs = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                color.setFill()
                self.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, lineGlyphs, _ in
                    let fragment = NSIntersectionRange(glyphs, lineGlyphs)
                    guard fragment.length > 0 else { return }
                    let used = self.boundingRect(forGlyphRange: fragment, in: container)
                    // CSS inline backgrounds cover the font box, not the full relaxed line height.
                    let height = floor(font.ascender - font.descender)
                    NSRect(x: origin.x + used.minX, y: origin.y + used.midY - height / 2,
                           width: used.width, height: height).fill()
                }
            }
            textStorage.enumerateAttribute(.agentQuoteBorder, in: visible) { value, range, _ in
                guard let color = value as? NSColor else { return }
                let glyphs = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let used = self.boundingRect(forGlyphRange: glyphs, in: container)
                let style = textStorage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
                let x = AgentWritingDirection.isRightToLeft(style)
                    ? self.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil).maxX - 4 : 2
                color.setFill()
                NSRect(x: origin.x + x, y: origin.y + used.minY, width: 2, height: used.height).fill()
            }
            textStorage.enumerateAttribute(.agentCodeBackground, in: visible) { value, range, _ in
                guard let color = value as? NSColor else { return }
                var fullRange = NSRange()
                _ = textStorage.attribute(.agentCodeBackground, at: range.location,
                    longestEffectiveRange: &fullRange, in: NSRange(location: 0, length: textStorage.length))
                let glyphs = self.glyphRange(forCharacterRange: fullRange, actualCharacterRange: nil)
                let used = self.boundingRect(forGlyphRange: glyphs, in: container)
                let rect = NSRect(x: origin.x, y: origin.y + used.minY - 6,
                                  width: container.containerSize.width, height: used.height + 12)
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            }
            drawFindHighlights(in: characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil), container: container, at: origin)
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    /// Find's matches, above block backgrounds and below text, selection and citations.
    private func drawFindHighlights(in visible: NSRange, container: NSTextContainer, at origin: NSPoint) {
        var location = visible.location
        while location < NSMaxRange(visible) {
            var effective = NSRange()
            let color = temporaryAttribute(.agentFindHighlight, atCharacterIndex: location,
                                           longestEffectiveRange: &effective, in: visible) as? NSColor
            defer { location = max(location + 1, NSMaxRange(effective)) }
            guard let color, effective.length > 0 else { continue }
            color.setFill()
            let glyphs = glyphRange(forCharacterRange: effective, actualCharacterRange: nil)
            enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                    in: container) { rect, _ in
                rect.offsetBy(dx: origin.x, dy: origin.y).fill()
            }
        }
    }
}

/// A noneditable, selectable TextKit view measured at its actual row width.
/// CSS nowrap can overflow a narrow line. Widen only the fragment starting
/// with that prefix, leaving subsequent lines at the requested container width.
private final class AgentTextContainer: NSTextContainer {
    var requestedWidth: CGFloat = 1 {
        didSet { if oldValue != requestedWidth { layoutManager?.textContainerChangedGeometry(self) } }
    }
    override var isSimpleRectangularTextContainer: Bool { false }

    override func lineFragmentRect(forProposedRect proposedRect: NSRect, at characterIndex: Int,
                                   writingDirection baseWritingDirection: NSWritingDirection,
                                   remaining remainingRect: UnsafeMutablePointer<NSRect>?) -> NSRect {
        var rect = super.lineFragmentRect(forProposedRect: proposedRect, at: characterIndex,
                                          writingDirection: baseWritingDirection, remaining: remainingRect)
        rect.size.width = min(rect.width, max(0, requestedWidth - rect.minX))
        guard let storage = layoutManager?.textStorage, characterIndex < storage.length else { return rect }
        rect = AgentInlineCodeLayout.lineFragment(rect, storage: storage, at: characterIndex)
        // Bounded by the prefix's own length: a whole-storage lookup per line fragment made
        // layout quadratic in the number of attribute runs.
        guard let value = storage.attribute(.agentExternalLinkNoBreak, at: characterIndex, effectiveRange: nil) as? NSValue,
              characterIndex == 0 || storage.attribute(.agentExternalLinkNoBreak, at: characterIndex - 1, effectiveRange: nil) as? NSValue != value else { return rect }
        var prefix = NSRange()
        _ = storage.attribute(.agentExternalLinkNoBreak, at: characterIndex, longestEffectiveRange: &prefix,
                              in: NSRange(location: characterIndex, length: min(storage.length - characterIndex, max(1, value.rangeValue.length))))
        guard let fontSize = storage.attribute(.agentExternalLinkFontSize, at: characterIndex, effectiveRange: nil) as? CGFloat else { return rect }
        let label = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: prefix))
        label.removeAttribute(.paragraphStyle, range: NSRange(location: 0, length: label.length))
        rect.size.width = max(rect.width, label.size().width + AgentExternalLinkLayout.inset(fontSize: fontSize) + AgentInlineCodeLayout.additionalWidth(label) + lineFragmentPadding * 2)
        return rect
    }
}

@MainActor
final class AgentRichTextView: NSTextView {
    private let ownedStorage: NSTextStorage?
    /// Metadata tooltips over file links; nil unless a conversation supplies its services.
    private(set) var fileLinkHover: AgentFileLinkHover?

    /// The theme branded link icons are drawn in.
    var linkIconTheme: AgentTheme {
        get { (layoutManager as? AgentTextLayoutManager)?.iconTheme ?? .shared }
        set {
            guard let manager = layoutManager as? AgentTextLayoutManager, manager.iconTheme !== newValue else { return }
            manager.iconTheme = newValue
            needsDisplay = true
        }
    }

    /// Where link icons come from; tests stand in their own.
    var linkFavicons: AgentLinkFavicon? {
        get { (layoutManager as? AgentTextLayoutManager)?.favicons }
        set { (layoutManager as? AgentTextLayoutManager)?.favicons = newValue }
    }

    /// Whether link icons may be fetched; off while the message streams.
    var fetchesFavicons: Bool {
        get { (layoutManager as? AgentTextLayoutManager)?.fetchesFavicons ?? true }
        set {
            guard let manager = layoutManager as? AgentTextLayoutManager, manager.fetchesFavicons != newValue else { return }
            manager.fetchesFavicons = newValue
            if newValue { needsDisplay = true }
        }
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer? = nil) {
        let resolved: NSTextContainer
        if let container {
            ownedStorage = nil
            resolved = container
        } else {
            let storage = NSTextStorage()
            let manager = AgentTextLayoutManager()
            resolved = AgentTextContainer(containerSize: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
            storage.addLayoutManager(manager)
            manager.addTextContainer(resolved)
            ownedStorage = storage
        }
        super.init(frame: frameRect, textContainer: resolved)
        isEditable = false
        unregisterDraggedTypes()
        isSelectable = true
        isRichText = true
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        linkTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue]
        setAccessibilityRole(.textArea)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// True when this text goes on from the text view before it: a long answer's prose is
    /// cut into sections, and their texts join with one line break, not a blank line.
    var continuesPreviousText = false

    /// The text views one long answer's prose was cut into, and this one's place in their
    /// joined text, so VoiceOver reads them as one; nil for a text of its own.
    var sharedText: (views: [AgentRichTextView], range: NSRange)? {
        didSet { if sharedText == nil, oldValue != nil { setAccessibilityRoleDescription(nil) } }
    }

    // NSTextView answers these from its own storage; the sections' storages are separate.
    override func accessibilitySharedTextUIElements() -> [Any]? { sharedText?.views ?? super.accessibilitySharedTextUIElements() }
    override func accessibilitySharedCharacterRange() -> NSRange { sharedText?.range ?? super.accessibilitySharedCharacterRange() }
    override func accessibilityRoleDescription() -> String? {
        // The text goes on from the section before; only the first says what it is.
        guard let sharedText, sharedText.range.location > 0 else { return super.accessibilityRoleDescription() }
        return ""
    }

    /// The nearest enclosing view that offers transcript selection actions.
    var textSelectionHost: AgentTextSelectionHost? {
        var ancestor = superview
        while let view = ancestor {
            if let host = view as? AgentTextSelectionHost { return host }
            ancestor = view.superview
        }
        return nil
    }

    /// True while this view tracks a mouse drag it started.
    private var draggingSelection = false

    override func mouseDown(with event: NSEvent) {
        let host = textSelectionHost
        host?.textSelectionWillBegin(in: self, extending: !event.modifierFlags.intersection([.shift, .command]).isEmpty)
        // NSTextView tracks the drag until mouse-up before returning.
        draggingSelection = true
        super.mouseDown(with: event)
        draggingSelection = false
        host?.textSelectionDidEnd(in: self)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // A drag past this block carries on into the text around it.
        if stillSelecting, draggingSelection, let window {
            textSelectionHost?.textSelectionDidDrag(in: self, to: window.mouseLocationOutsideOfEventStream)
        }
        guard !stillSelecting, selectedRange().length == 0 else { return }
        textSelectionHost?.textSelectionDidCollapse(in: self)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        textSelectionHost?.textSelectionDidCollapse(in: self)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, textSelectionHost?.transcriptDidPressEscape() == true { return }
        super.keyDown(with: event)
    }

    override func copy(_ sender: Any?) {
        if textSelectionHost?.copyTextSelection(from: self) == true { return }
        super.copy(sender)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var menu = selectionMenu(super.menu(for: event))
        if let conversation = textSelectionHost?.conversationMenuItems(), !conversation.isEmpty {
            let target = menu ?? NSMenu()
            if !target.items.isEmpty { target.addItem(.separator()) }
            for item in conversation { target.addItem(item) }
            menu = target
        }
        let links = linkMenuItems(at: convert(event.locationInWindow, from: nil))
        guard !links.isEmpty else { return menu }
        // A right-clicked file or web link puts its own actions first.
        let result = menu ?? NSMenu()
        for (index, item) in links.enumerated() { result.insertItem(item, at: index) }
        if result.items.count > links.count { result.insertItem(.separator(), at: links.count) }
        return result
    }

    private func selectionMenu(_ menu: NSMenu?) -> NSMenu? {
        guard let menu, let items = textSelectionHost?.textSelectionMenuItems(for: self), !items.isEmpty else { return menu }
        // The transcript's Copy replaces the standard item; it adds HTML and a context fragment.
        for item in menu.items where item.action == #selector(NSText.copy(_:)) { menu.removeItem(item) }
        for (index, item) in items.enumerated() { menu.insertItem(item, at: index) }
        menu.insertItem(.separator(), at: items.count)
        return menu
    }

    /// The context-menu actions of the file or web link at `point`, when the conversation supplies them.
    func linkMenuItems(at point: NSPoint) -> [NSMenuItem] {
        guard let services = fileLinkHover?.services,
              let target = AgentLinkMenu.Target(link: AgentLinkMenu.link(at: point, in: self)) else { return [] }
        return AgentLinkMenu.menuItems(for: target, services: services)
    }

    /// What was last set, before the text storage fixed its attributes (such as giving a
    /// font to a bare line break), so the next content compares like with like.
    private var lastContent: NSAttributedString?
    /// Gently fades newly appended characters in, word by word, while streaming; respects
    /// Reduce Motion. Turning it off shows every character at once: a finished message
    /// never waits for a fade.
    var fadesStreamedTokens = false {
        didSet { if oldValue, !fadesStreamedTokens, hasActiveTokenFades { stopTokenFades(); needsDisplay = true } }
    }
    private var fadeDisplayLink: CADisplayLink?
    var hasActiveTokenFades: Bool { (layoutManager as? AgentTextLayoutManager)?.activeFades.isEmpty == false }
    /// How a streamed chunk is cut into words that fade in one after another.
    nonisolated static func revealWordGroups(in string: NSString, range: NSRange, limit: Int) -> [NSRange] {
        AgentTextLayoutManager.wordGroups(in: string, range: range, limit: limit)
    }
    /// The fading character ranges and when each starts, for tests.
    var tokenFadeSpans: [(range: NSRange, start: CFTimeInterval)] {
        (layoutManager as? AgentTextLayoutManager)?.activeFades.map { ($0.range, $0.startTime) } ?? []
    }

    func setContent(_ content: NSAttributedString) {
        guard let storage = textStorage, lastContent?.isEqual(to: content) != true, !storage.isEqual(to: content) else { return }
        let selection = selectedRanges
        let oldLength = storage.length
        // Streaming changes the end; replacing only that keeps the earlier lines' layout.
        let unchanged = lastContent.map { $0.length == storage.length ? Self.unchangedParagraphs($0, content) : 0 } ?? 0
        // Compared before the storage changes: its string is a live view of the storage.
        let fadeStart = fadesStreamedTokens && oldLength > 0 && content.length > oldLength
            ? Self.commonPrefixLength(storage.string as NSString, content.string as NSString, startingAt: unchanged) : 0
        lastContent = content.copy() as? NSAttributedString
        if unchanged > 0 {
            storage.replaceCharacters(in: NSRange(location: unchanged, length: storage.length - unchanged),
                                      with: content.attributedSubstring(from: NSRange(location: unchanged, length: content.length - unchanged)))
        } else { storage.setAttributedString(content) }
        let length = content.length
        selectedRanges = selection.map { value in
            let range = value.rangeValue
            return NSValue(range: NSRange(location: min(range.location, length), length: min(range.length, max(0, length - range.location))))
        }
        if fadesStreamedTokens, length > oldLength {
            if fadeStart < length {
                scheduleTokenFade(for: NSRange(location: fadeStart, length: length - fadeStart))
            }
        } else if !fadesStreamedTokens || unchanged == 0 {
            stopTokenFades()
        }
    }

    /// Replaces the text storage from `location` to the end without rebuilding the prefix.
    func replaceTail(from location: Int, with tail: NSAttributedString, fadeFrom: Int? = nil) {
        guard let storage = textStorage, location >= 0, location <= storage.length else { return }
        let selection = selectedRanges
        lastContent = nil
        storage.replaceCharacters(in: NSRange(location: location, length: storage.length - location), with: tail)
        let length = storage.length
        selectedRanges = selection.map { value in
            let range = value.rangeValue
            return NSValue(range: NSRange(location: min(range.location, length), length: min(range.length, max(0, length - range.location))))
        }
        if fadesStreamedTokens, let fadeFrom, fadeFrom < length {
            scheduleTokenFade(for: NSRange(location: fadeFrom, length: length - fadeFrom))
        }
    }

    private func scheduleTokenFade(for range: NSRange) {
        guard range.length > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let manager = layoutManager as? AgentTextLayoutManager else { return }
        manager.addFade(range: range)
        guard window != nil, fadeDisplayLink == nil else { return }
        let proxy = DisplayLinkProxy(owner: self)
        let link = displayLink(target: proxy, selector: #selector(DisplayLinkProxy.step(_:)))
        link.add(to: .main, forMode: .common)
        fadeDisplayLink = link
    }

    fileprivate func stepTokenFades() {
        guard let manager = layoutManager as? AgentTextLayoutManager else {
            stopTokenFades()
            return
        }
        let dirty = textContainer.flatMap { manager.fadeDirtyRect(in: $0, origin: textContainerOrigin) }
        let hasRemaining = manager.pruneExpiredFades()
        if let dirty { setNeedsDisplay(dirty) } else { needsDisplay = true }
        if !hasRemaining { stopDisplayLink() }
    }

    private func stopDisplayLink() {
        fadeDisplayLink?.invalidate()
        fadeDisplayLink = nil
    }

    private func stopTokenFades() {
        stopDisplayLink()
        (layoutManager as? AgentTextLayoutManager)?.clearFades()
    }

    private static func commonPrefixLength(_ old: NSString, _ new: NSString, startingAt start: Int) -> Int {
        let limit = min(old.length, new.length)
        var index = min(start, limit)
        while index < limit, old.character(at: index) == new.character(at: index) { index += 1 }
        return index
    }

    /// The length of the whole leading paragraphs `old` and `new` share, in characters and attributes.
    static func unchangedParagraphs(_ old: NSAttributedString, _ new: NSAttributedString) -> Int {
        let oldText = old.string as NSString, newText = new.string as NSString
        let limit = min(oldText.length, newText.length)
        guard limit > 0 else { return 0 }
        var common = 0
        var buffer = [unichar](repeating: 0, count: 2 * 1024)
        while common < limit {
            let count = min(1024, limit - common)
            buffer.withUnsafeMutableBufferPointer { pointer in
                guard let base = pointer.baseAddress else { return }
                oldText.getCharacters(base, range: NSRange(location: common, length: count))
                newText.getCharacters(base + 1024, range: NSRange(location: common, length: count))
            }
            let same: Bool = buffer.withUnsafeBufferPointer { pointer -> Bool in
                guard let base = pointer.baseAddress else { return false }
                return memcmp(base, base + 1024, count * MemoryLayout<unichar>.size) == 0
            }
            var index = same ? count : 0
            while index < count, buffer[index] == buffer[1024 + index] { index += 1 }
            common += index
            if index < count { break }
        }
        // Start at the paragraph the change is in: its style and layout may differ throughout.
        let paragraph = oldText.paragraphRange(for: NSRange(location: min(common, oldText.length - 1), length: 0)).location
        guard paragraph > 0 else { return 0 }
        let range = NSRange(location: 0, length: paragraph)
        return old.attributedSubstring(from: range).isEqual(to: new.attributedSubstring(from: range)) ? paragraph : 0
    }

    /// Enables file-link metadata tooltips backed by `services`, or removes them.
    func setFileLinkServices(_ services: AgentConversationLinkServices?, missingColor: NSColor, theme: AgentTheme) {
        guard let services else {
            fileLinkHover?.cancelRequests()
            fileLinkHover?.uninstall()
            fileLinkHover = nil
            return
        }
        let hover = fileLinkHover ?? AgentFileLinkHover(text: self)
        hover.services = services
        hover.missingColor = missingColor
        hover.theme = theme
        fileLinkHover = hover
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            fileLinkHover?.cancelRequests()
            stopTokenFades()
        }
    }

    func height(for width: CGFloat) -> CGFloat {
        guard let textContainer, let layoutManager else { return 0 }
        let requested = max(1, width)
        if let container = textContainer as? AgentTextContainer {
            let prefixWidth = textStorage.map { AgentExternalLinkLayout.minimumPrefixWidth($0) } ?? 0
            container.requestedWidth = requested
            // Even an unchanged size invalidates all layout, which a streamed tail must not.
            let size = NSSize(width: max(requested, ceil(prefixWidth)), height: .greatestFiniteMagnitude)
            if container.containerSize != size { container.containerSize = size }
        } else if textContainer.containerSize.width != requested {
            textContainer.containerSize = NSSize(width: requested, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: textContainer)
        return max(1, layoutManager.usedRect(for: textContainer).maxY)
    }
}

@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: AgentRichTextView?

    init(owner: AgentRichTextView) {
        self.owner = owner
    }

    @objc func step(_ link: CADisplayLink) {
        guard let owner else { link.invalidate(); return }
        owner.stepTokenFades()
    }
}
