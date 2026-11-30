import Foundation

extension String {
    /// Compiled once: `replacingOccurrences(options: .regularExpression)`
    /// recompiles the pattern per call, and this runs for every parsed
    /// title/author/summary of every refresh (~tens of thousands of calls on
    /// a large library). NSRegularExpression is immutable and thread-safe.
    private static let htmlTagRegex = try! NSRegularExpression(pattern: "<[^>]+>")

    func strippingHTML() -> String {
        // Most titles and authors carry no markup at all.
        let withoutTags: String
        if contains("<") {
            let range = NSRange(startIndex..., in: self)
            withoutTags = Self.htmlTagRegex.stringByReplacingMatches(
                in: self, range: range, withTemplate: " ")
        } else {
            withoutTags = self
        }
        return withoutTags.decodingHTMLEntities().sanitizingProblematicCharacters().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fast HTML entity decoding without WebKit initialization.
    /// Handles common named entities and numeric character references.
    ///
    /// Single pass: scan for '&', look for the terminating ';' within a bounded
    /// window, and resolve numeric or named references with one dictionary
    /// lookup. This runs on every parsed title/summary of every refresh, so the
    /// old shape — one full `replacingOccurrences` scan per map entry, ~140
    /// scans per string — was a measurable slice of refresh CPU.
    func decodingHTMLEntities() -> String {
        guard contains("&") else { return self }

        var result = ""
        result.reserveCapacity(count)
        var i = startIndex

        while i < endIndex {
            let ch = self[i]
            guard ch == "&" else {
                result.append(ch)
                i = index(after: i)
                continue
            }

            // Find ';' within the longest reference we handle (&#x10FFFF; is
            // 10 characters). Anything longer isn't an entity we decode.
            var semicolon: String.Index?
            var j = index(after: i)
            var steps = 0
            while j < endIndex, steps < 10 {
                if self[j] == ";" { semicolon = j; break }
                j = index(after: j)
                steps += 1
            }
            guard let semi = semicolon else {
                result.append(ch)
                i = index(after: i)
                continue
            }

            let entity = String(self[i...semi])
            if entity.hasPrefix("&#"), entity.count > 3 {
                // Numeric reference: &#123; or &#x7B;
                let body = entity.dropFirst(2).dropLast()
                let codePoint: UInt32? = (body.first == "x" || body.first == "X")
                    ? UInt32(body.dropFirst(), radix: 16)
                    : UInt32(body)
                if let cp = codePoint, let scalar = Unicode.Scalar(cp) {
                    result.unicodeScalars.append(scalar)
                    i = index(after: semi)
                    continue
                }
            } else if let replacement = String.htmlEntityMap[entity] {
                result.append(replacement)
                i = index(after: semi)
                continue
            }

            // Not a reference we know — emit the '&' and keep scanning from the
            // next character so "&unknown;" passes through untouched.
            result.append(ch)
            i = index(after: i)
        }

        return result
    }

    /// Removes problematic Unicode characters that cause display issues.
    ///
    /// One pass over the scalar view that also collapses space runs; the
    /// previous version allocated a String per scalar and re-scanned the whole
    /// string per collapse iteration (~10x slower on typical summaries).
    func sanitizingProblematicCharacters() -> String {
        var out = String.UnicodeScalarView()
        var lastWasSpace = false

        for scalar in unicodeScalars {
            let value = scalar.value
            // Replacement character, object replacement, lozenge (◊)
            if value == 0xFFFD || value == 0xFFFC || value == 0x25CA { continue }
            // Surrogate range (shouldn't appear in valid UTF-8)
            if value >= 0xD800 && value <= 0xDFFF { continue }
            // Private use area placeholders that render as boxes
            if value >= 0xE000 && value <= 0xF8FF { continue }
            // Specials block placeholders that render as boxes
            if value >= 0xFFF0 && value <= 0xFFFF { continue }

            if scalar == " " {
                if lastWasSpace { continue }
                lastWasSpace = true
            } else {
                lastWasSpace = false
            }
            out.append(scalar)
        }

        return String(out)
    }

    private static let htmlEntityMap: [String: String] = [
        // Common entities
        "&amp;": "&",
        "&lt;": "<",
        "&gt;": ">",
        "&quot;": "\"",
        "&apos;": "'",
        "&nbsp;": " ",

        // Punctuation
        "&ndash;": "–",
        "&mdash;": "—",
        "&lsquo;": "'",
        "&rsquo;": "'",
        "&ldquo;": "\u{201C}",
        "&rdquo;": "\u{201D}",
        "&hellip;": "…",
        "&bull;": "•",
        "&middot;": "·",
        "&copy;": "©",
        "&reg;": "®",
        "&trade;": "™",
        "&deg;": "°",
        "&plusmn;": "±",
        "&times;": "×",
        "&divide;": "÷",
        "&frac12;": "½",
        "&frac14;": "¼",
        "&frac34;": "¾",
        "&cent;": "¢",
        "&pound;": "£",
        "&euro;": "€",
        "&yen;": "¥",
        "&sect;": "§",
        "&para;": "¶",
        "&dagger;": "†",
        "&Dagger;": "‡",

        // Accented characters
        "&Aacute;": "Á",
        "&aacute;": "á",
        "&Agrave;": "À",
        "&agrave;": "à",
        "&Acirc;": "Â",
        "&acirc;": "â",
        "&Atilde;": "Ã",
        "&atilde;": "ã",
        "&Auml;": "Ä",
        "&auml;": "ä",
        "&Aring;": "Å",
        "&aring;": "å",
        "&AElig;": "Æ",
        "&aelig;": "æ",
        "&Ccedil;": "Ç",
        "&ccedil;": "ç",
        "&Eacute;": "É",
        "&eacute;": "é",
        "&Egrave;": "È",
        "&egrave;": "è",
        "&Ecirc;": "Ê",
        "&ecirc;": "ê",
        "&Euml;": "Ë",
        "&euml;": "ë",
        "&Iacute;": "Í",
        "&iacute;": "í",
        "&Igrave;": "Ì",
        "&igrave;": "ì",
        "&Icirc;": "Î",
        "&icirc;": "î",
        "&Iuml;": "Ï",
        "&iuml;": "ï",
        "&Ntilde;": "Ñ",
        "&ntilde;": "ñ",
        "&Oacute;": "Ó",
        "&oacute;": "ó",
        "&Ograve;": "Ò",
        "&ograve;": "ò",
        "&Ocirc;": "Ô",
        "&ocirc;": "ô",
        "&Otilde;": "Õ",
        "&otilde;": "õ",
        "&Ouml;": "Ö",
        "&ouml;": "ö",
        "&Oslash;": "Ø",
        "&oslash;": "ø",
        "&OElig;": "Œ",
        "&oelig;": "œ",
        "&szlig;": "ß",
        "&Uacute;": "Ú",
        "&uacute;": "ú",
        "&Ugrave;": "Ù",
        "&ugrave;": "ù",
        "&Ucirc;": "Û",
        "&ucirc;": "û",
        "&Uuml;": "Ü",
        "&uuml;": "ü",
        "&Yacute;": "Ý",
        "&yacute;": "ý",
        "&Yuml;": "Ÿ",
        "&yuml;": "ÿ",

        // Greek letters (common)
        "&Alpha;": "Α",
        "&alpha;": "α",
        "&Beta;": "Β",
        "&beta;": "β",
        "&Gamma;": "Γ",
        "&gamma;": "γ",
        "&Delta;": "Δ",
        "&delta;": "δ",
        "&pi;": "π",
        "&Pi;": "Π",
        "&sigma;": "σ",
        "&Sigma;": "Σ",
        "&omega;": "ω",
        "&Omega;": "Ω",

        // Math/symbols
        "&infin;": "∞",
        "&ne;": "≠",
        "&le;": "≤",
        "&ge;": "≥",
        "&sum;": "∑",
        "&prod;": "∏",
        "&radic;": "√",
        "&part;": "∂",
        "&int;": "∫",
        "&permil;": "‰",
        "&prime;": "′",
        "&Prime;": "″",

        // Arrows
        "&larr;": "←",
        "&rarr;": "→",
        "&uarr;": "↑",
        "&darr;": "↓",
        "&harr;": "↔",

        // Misc
        "&laquo;": "«",
        "&raquo;": "»",
        "&iexcl;": "¡",
        "&iquest;": "¿",
        "&shy;": "\u{00AD}",
        "&zwj;": "\u{200D}",
        "&zwnj;": "\u{200C}",
    ]
}
