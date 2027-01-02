import Foundation

/// Today's date as the phone writes it.
enum SigningDate {
    /// The best first. The app's own type has no Arabic or Indian digits, for example, so there are others to try.
    static func candidates(for date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> [String] {
        let digits = locale.identifier + (locale.identifier.contains("@") ? ";" : "@") + "numbers=latn"
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.dateStyle = .short
        var texts = [locale, Locale(identifier: digits)].map { locale -> String in
            formatter.locale = locale
            return plain(formatter.string(from: date))
        }
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        texts.append(formatter.string(from: date))
        return texts.enumerated().filter { texts.firstIndex(of: $0.element) == $0.offset }.map(\.element)
    }

    /// Without the invisible marks for the direction of writing, which no font draws, and with plain spaces.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.compactMap { scalar in
            switch scalar.properties.generalCategory {
            case .format: return nil
            case .spaceSeparator: return " "
            default: return scalar
            }
        }))
    }
}

/// A name as it was typed, without what can't be seen.
enum TypedName {
    static let longest = 60

    static func cleaned(_ text: String) -> String {
        String(text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").prefix(longest))
    }
}
