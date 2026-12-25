import Foundation

/// Finds other feeds of the same channel, so playback can fail over when one is off. Catalogs
/// carry "US: ESPN HD", "US| ESPN FHD", "ESPN ᴴᴰ (Backup)"… which all reduce to "espn".
public enum ChannelMatcher {
    private static let countryPrefix = regex("^\\s*[^\\p{L}\\p{N}\\s]*\\s*[\\p{L}\\p{N}]{1,5}\\s*[:|▎]+\\s*")
    private static let bracketed = regex("[(\\[{][^)\\]}]*[)\\]}]")
    private static let quality = regex(
        "\\b(hd|fhd|uhd|sd|hq|lq|4k|8k|hevc|h264|h265|x264|x265|1080p?|720p?|2160p?|576p?|50fps|60fps|fps|backup|bkp|bk|alt|raw|direct|vip)\\b"
    )
    private static let nonAlnum = regex("[^\\p{L}\\p{N}]+")

    public static func baseName(_ name: String) -> String {
        // Folding turns styled characters such as "ᴴᴰ" or "ＨＤ" into plain "hd" and drops accents.
        var s = searchKey(name)
        s = replace(countryPrefix, in: s, with: "")
        s = replace(bracketed, in: s, with: " ")
        s = replace(nonAlnum, in: s, with: " ")
        s = replace(quality, in: s, with: " ")
        s = s.split(separator: " ").joined(separator: " ")
        return s.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : s
    }

    /// Lower case, without accents, and letters that don't split transliterated ("Fabuła" -> "fabula").
    public static func searchKey(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.lowercased() }
        var out = String.UnicodeScalarView()
        for scalar in text.decomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
        where scalar.properties.generalCategory != .nonspacingMark {
            if let plain = transliterations[scalar] { out.append(contentsOf: plain.unicodeScalars) } else { out.append(scalar) }
        }
        return String(out)
    }

    /// Whether [name] has every word of [query], in any order.
    public static func matches(_ name: String, _ query: String) -> Bool { matches(name, words(query)) }

    /// The same for many names: [words] worked out once.
    public static func matches(_ name: String, _ words: [String]) -> Bool {
        if words.isEmpty { return true }
        let key = searchKey(name)
        return words.allSatisfy { key.contains($0) }
    }

    public static func words(_ text: String) -> [String] {
        searchKey(text).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static let transliterations: [Unicode.Scalar: String] = [
        "ł": "l", "ø": "o", "đ": "d", "ß": "ss", "æ": "ae", "œ": "oe", "ı": "i",
    ]

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
