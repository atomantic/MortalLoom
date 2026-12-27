import Foundation

/// Text-field conversion for decimal values. The decimal keypad offers only the
/// region's separator, so `Double(text)` alone rejects input such as "1,25".
enum DecimalInput {
    /// Text for pre-filling a field. Keeps full precision, so saving an untouched
    /// field never changes the stored value.
    static func format(_ value: Double, locale: Locale = .current) -> String {
        let raw = value.isFinite && value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(value)
        return raw.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }

    /// The finite value typed by the user, with either a period or the region's
    /// separator (not both). Nil for empty or unparseable text.
    static func parse(_ text: String, locale: Locale = .current) -> Double? {
        var normalized = String(text.trimmingCharacters(in: .whitespacesAndNewlines).map(asciiDigit))
        let separator = locale.decimalSeparator ?? "."
        if separator != ".", normalized.contains(separator) {
            guard !normalized.contains(".") else { return nil }
            normalized = normalized.replacingOccurrences(of: separator, with: ".")
        }
        guard let value = Double(normalized), value.isFinite else { return nil }
        return value
    }

    /// Some keypads type their own digits (Arabic-Indic, for one), which `Double` rejects.
    private static func asciiDigit(_ character: Character) -> Character {
        guard character.unicodeScalars.first?.properties.generalCategory == .decimalNumber,
              let value = character.wholeNumberValue else { return character }
        return Character(String(value))
    }

    /// True when the field holds something that would be lost on save.
    /// An empty field is valid and means "no value".
    static func isInvalid(_ text: String, locale: Locale = .current) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && parse(text, locale: locale) == nil
    }
}
