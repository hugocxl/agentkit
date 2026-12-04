import AppKit

/// Chinese and Japanese text in Markdown. CommonMark decides whether `**` opens or closes
/// emphasis from the characters around it, with rules made for languages that put spaces
/// between words: `**注意：**这是重要的` keeps its asterisks, because a closer after
/// full-width punctuation must be followed by a space or punctuation. Models write this
/// constantly, so emphasis left unmatched next to these scripts is applied afterwards, as
/// `remark-cjk-friendly` relaxes the rule for the web.
@MainActor
enum AgentMarkdownCJK {
    /// Han, Hiragana, Katakana, and CJK or full-width punctuation: text written without
    /// spaces between words. Hangul is written with spaces, so it is not included.
    nonisolated static func isSpacelessScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F, // CJK symbols and punctuation
             0x3040...0x30FF, // Hiragana, Katakana
             0x31F0...0x31FF, // Katakana phonetic extensions
             0x3400...0x4DBF, // CJK unified ideographs extension A
             0x4E00...0x9FFF, // CJK unified ideographs
             0xF900...0xFAFF, // CJK compatibility ideographs
             0xFF00...0xFF60, // full-width forms
             0xFF61...0xFF9F, // half-width Katakana
             0x20000...0x2FA1F: return true
        default: return false
        }
    }

    /// Any CJK character, Hangul included: emphasis touching one is relaxed.
    nonisolated static func isCJK(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return isSpacelessScript(character) || (0xAC00...0xD7AF).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value)
    }

    /// Applies `**strong**` and `*emphasis*` that the Markdown parser left as literal
    /// asterisks where a delimiter touches CJK text. Code, links and text whose source
    /// escapes an asterisk are left alone.
    static func applyEmphasis(to text: NSMutableAttributedString, source: String) {
        guard text.string.contains("*"), !source.contains("\\*") else { return }
        for marker in ["**", "*"] { apply(marker, to: text) }
    }

    private static func apply(_ marker: String, to text: NSMutableAttributedString) {
        let markerLength = (marker as NSString).length
        var searchFrom = 0
        while true {
            let string = text.string as NSString
            guard let opener = delimiter(marker, in: string, from: searchFrom, text: text) else { return }
            var closerSearch = opener + markerLength
            var closer: Int?
            while let candidate = delimiter(marker, in: string, from: closerSearch, text: text) {
                let between = string.substring(with: NSRange(location: opener + markerLength, length: candidate - opener - markerLength))
                if between.contains("\n") { break }
                if !between.isEmpty, between.first?.isWhitespace == false, between.last?.isWhitespace == false {
                    closer = candidate
                    break
                }
                closerSearch = candidate + markerLength
            }
            guard let closer else { searchFrom = opener + markerLength; continue }
            func character(at index: Int) -> Character? {
                guard index >= 0, index < string.length else { return nil }
                return Character(string.substring(with: string.rangeOfComposedCharacterSequence(at: index)))
            }
            let neighbours = [character(at: opener - 1), character(at: opener + markerLength),
                              character(at: closer - 1), character(at: closer + markerLength)]
            guard neighbours.contains(where: { $0.map(isCJK) == true }) else { searchFrom = opener + markerLength; continue }
            let content = NSRange(location: opener + markerLength, length: closer - opener - markerLength)
            text.enumerateAttribute(.font, in: content) { value, range, _ in
                guard let font = value as? NSFont else { return }
                text.addAttribute(.font, value: marker == "**" ? semibold(font) : italic(font), range: range)
            }
            text.deleteCharacters(in: NSRange(location: closer, length: markerLength))
            text.deleteCharacters(in: NSRange(location: opener, length: markerLength))
            searchFrom = closer - markerLength
        }
    }

    /// The next `marker` at or after `start` that is a whole delimiter run of its own
    /// length, outside code and links.
    private static func delimiter(_ marker: String, in string: NSString, from start: Int, text: NSAttributedString) -> Int? {
        var location = start
        let length = (marker as NSString).length
        while location < string.length {
            let found = string.range(of: marker, options: [], range: NSRange(location: location, length: string.length - location))
            guard found.location != NSNotFound else { return nil }
            var end = NSMaxRange(found)
            while end < string.length, string.character(at: end) == 0x2A { end += 1 }
            let preceded = found.location > 0 && string.character(at: found.location - 1) == 0x2A
            let attributes = text.attributes(at: found.location, effectiveRange: nil)
            if end - found.location == length, !preceded, attributes[.link] == nil,
               attributes[.agentInlineCodeBackground] == nil { return found.location }
            location = end
        }
        return nil
    }

    private static func semibold(_ font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.addingAttributes([.traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.semibold.rawValue]])
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    private static func italic(_ font: NSFont) -> NSFont {
        NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    }
}
