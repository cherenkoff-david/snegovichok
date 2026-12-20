import Foundation

/// Как ведёт себя снег, лежащий на кромках окон.
public enum AccumulationMode: Int, CaseIterable {
    /// Снег копится шапкой, не тает. Когда слой становится толстым,
    /// по кромке пробегает котёнок и скатывает снеговика.
    case snowman
    /// Текущее поведение: шапка медленно тает/испаряется.
    case melting

    public var title: String {
        switch self {
        case .snowman: return "Снеговик (котёнок)"
        case .melting: return "Талый снег"
        }
    }
}
