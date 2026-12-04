import AppKit

/// Each paragraph's writing direction comes from its own text, as `dir="auto"` does on the
/// web: an Arabic or Hebrew paragraph reads right to left, with its list marker, checkbox
/// and quote rule on the right, even in a left-to-right conversation. TextKit's natural
/// direction follows the user's language instead, so it is resolved here.
enum AgentWritingDirection {
    /// The direction of `text`'s first strongly directional letter, or nil when it has none.
    nonisolated static func firstStrong(in text: NSString, range: NSRange) -> NSWritingDirection? {
        var index = range.location
        let end = NSMaxRange(range)
        while index < end {
            let composed = text.rangeOfComposedCharacterSequence(at: index)
            if let scalar = text.substring(with: composed).unicodeScalars.first {
                if isRightToLeft(scalar) { return .rightToLeft }
                if scalar.properties.isAlphabetic { return .leftToRight }
            }
            index = NSMaxRange(composed)
        }
        return nil
    }

    /// Hebrew, Arabic, Syriac, Thaana, N'Ko, Samaritan, Mandaic and their presentation forms.
    nonisolated static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
        default: return false
        }
    }

    /// Gives every paragraph of `text` whose style leaves the direction natural the
    /// direction of its first strong letter, when that is right to left. List markers,
    /// checkboxes and other neutral characters before it do not count.
    nonisolated static func resolve(_ text: NSMutableAttributedString) {
        let string = text.string as NSString
        guard string.length > 0 else { return }
        var location = 0
        while location < string.length {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(paragraph)
            guard let style = text.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle,
                  style.baseWritingDirection == .natural,
                  firstStrong(in: string, range: paragraph) == .rightToLeft else { continue }
            text.enumerateAttribute(.paragraphStyle, in: paragraph) { value, range, _ in
                guard let mutable = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return }
                mutable.baseWritingDirection = .rightToLeft
                if mutable.alignment == .left { mutable.alignment = .natural }
                text.addAttribute(.paragraphStyle, value: mutable, range: range)
            }
        }
    }

    /// True when `style` lays its paragraph out right to left.
    nonisolated static func isRightToLeft(_ style: NSParagraphStyle?) -> Bool {
        style?.baseWritingDirection == .rightToLeft
    }
}
