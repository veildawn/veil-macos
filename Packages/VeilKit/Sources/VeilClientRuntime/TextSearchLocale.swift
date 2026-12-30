import Foundation

extension Locale {
    /// Repeated localized searches can consult system preferences for every
    /// string. Use a fixed locale for one scan, unless the user's sort order
    /// and region differ (notably for Turkish dotted and dotless I).
    package var textSearchLocale: Locale {
        guard let collation = collatorIdentifier,
              Locale.identifier(.bcp47, from: collation) == identifier(.bcp47) else { return self }
        return Locale(identifier: identifier)
    }
}
