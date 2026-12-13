import Foundation

/// Local registration only. Never send package names or menu captions as hints
/// to a speech service. Voice input can nominate a row but cannot execute it.
struct DictationMenu {
    struct Row: Equatable {
        let title: String
        let action: String
    }

    struct Section {
        let title: String
        let rows: [Row]
        var phrase: String { "メニュー " + title }
    }

    let sections: [Section]
    private var words: [String: Set<Int>] = [:]
    private(set) var section: Int?
    private(set) var page = 0
    private(set) var candidate: Int?

    init(items: [OwnerDrawMenuItem]) {
        var groups: [Section] = []
        for item in items where item.visible && item.enabled {
            guard case .submenu(let children, _) = item.type else { continue }
            let rows: [Row] = children.compactMap { child in
                guard child.visible, child.enabled, case .button(let action) = child.type,
                      ["switch_ghost:", "switch_shell:", "switch_balloon:"].contains(where: action.hasPrefix),
                      !Self.key(child.caption).isEmpty else { return nil }
                return Row(title: child.caption, action: action)
            }
            guard !rows.isEmpty else { continue }
            var title = item.caption.replacingOccurrences(of: #"\(&?[A-Za-z0-9]\)$"#,
                                                         with: "", options: .regularExpression)
            if let shortcut = item.shortcut, title.hasSuffix(" " + String(shortcut)) {
                title.removeLast(2)
            }
            title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            groups.append(Section(title: title, rows: rows))
            if rows.allSatisfy({ $0.action.hasPrefix("switch_ghost:") }) {
                groups.append(Section(title: "他のゴーストを呼ぶ", rows: rows.map {
                    Row(title: $0.title, action: "call_ghost:" + $0.action.dropFirst("switch_ghost:".count))
                }))
            }
        }
        sections = groups
        for (index, group) in sections.enumerated() {
            var aliases = [group.title, group.phrase]
            if group.title == "ゴースト" { aliases += ["ゴースト切り替え", "メニュー ゴースト切り替え"] }
            for alias in aliases { words[Self.key(alias), default: []].insert(index) }
        }
    }

    static func key(_ value: String) -> String {
        value.filter { $0 != " " && $0 != "　" }.lowercased()
    }

    var visibleRows: ArraySlice<Row> {
        guard let section else { return [] }
        return sections[section].rows.dropFirst(page * 10).prefix(10)
    }

    var pageCount: Int { section.map { (sections[$0].rows.count + 9) / 10 } ?? 0 }

    mutating func select(_ index: Int?) {
        guard index.map(sections.indices.contains) ?? true else { return }
        section = index
        page = 0
        candidate = nil
    }

    mutating func recognize(_ text: String) {
        let key = Self.key(text)
        guard !key.isEmpty else { return }
        guard section != nil else {
            if let matches = words[key], matches.count == 1 { select(matches.first) }
            return
        }
        candidate = nil
        let rows = visibleRows
        switch key {
        case "キャンセル": select(nil)
        case "次へ" where page + 1 < pageCount: page += 1
        case "前へ" where page > 0: page -= 1
        case "先へ" where page + 11 < pageCount: page += 10
        case "戻る" where page >= 10: page -= 10
        default:
            if let n = Int(key), (1...rows.count).contains(n) {
                candidate = rows.startIndex + n - 1
            } else {
                let matches = rows.indices.filter { Self.key(rows[$0].title) == key }
                if matches.count == 1 { candidate = matches.first }
            }
        }
    }
}
