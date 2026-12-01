import Foundation

/// Represents a headline entry.
public struct Headline {
    public let name: String
    public let path: String
    public let craftmanw: String
    public let craftmanurl: String

    public init(name: String, path: String, craftmanw: String = "", craftmanurl: String = "") {
        self.name = name
        self.path = path
        self.craftmanw = craftmanw
        self.craftmanurl = craftmanurl
    }
}

/// Provides headline-related properties for `headlinelist.*`.
final class HeadlinePropertyProvider: PropertyProvider {
    private let headlines: [Headline]

    init(headlines: [Headline] = []) {
        self.headlines = headlines
    }

    func get(key: String) -> String? {
        if key == "count" {
            return String(headlines.count)
        }

        // headlinelist(name/path).property
        if let (identifier, prop) = PropertyAccess.named(key) {
            if let headline = findHeadline(by: identifier) {
                let idx = headlines.firstIndex { $0.name == headline.name && $0.path == headline.path }
                return getHeadlineProperty(headline, prop: prop, index: idx)
            }
        }

        // headlinelist.index(n).property
        if let (index, prop) = PropertyAccess.indexed(key) {
            guard headlines.indices.contains(index) else { return nil }
            return getHeadlineProperty(headlines[index], prop: prop, index: index)
        }

        return nil
    }

    // MARK: - Helpers

    private func getHeadlineProperty(_ headline: Headline, prop: String, index: Int? = nil) -> String? {
        switch prop {
        case "name":
            return headline.name
        case "path":
            return headline.path
        case "craftmanw":
            return headline.craftmanw
        case "craftmanurl":
            return headline.craftmanurl
        case "index":
            return index.map(String.init)
        default:
            return nil
        }
    }

    private func findHeadline(by identifier: String) -> Headline? {
        return headlines.first { h in
            h.name == identifier || h.path == identifier
        }
    }
}
