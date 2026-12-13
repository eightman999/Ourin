import Foundation

/// プロパティ値の取得・設定を行う基本インタフェース。
public protocol PropertyProvider {
    /// 正規化済みキーに対する値を返す。存在しない場合は `nil`。
    func get(key: String) -> String?
    /// 対応する場合は値を設定する。成功時は `true` を返す。
    func set(key: String, value: String) -> Bool
    /// 書き込み可能なプロパティのキーのリストを返す。
    func writableProperties() -> [String]
}

extension PropertyProvider {
    /// 既定では書き込み不可とする。
    public func set(key: String, value: String) -> Bool { return false }

    /// 既定では書き込み可能なプロパティがない。
    public func writableProperties() -> [String] { return [] }
}

/// Parses the selector in `prefix(identifier).property`. Names preserve case.
enum PropertyAccess {
    /// Only inspect a package directory from the local catalogue, never a selector
    /// or a runtime homeurl returned by SHIORI. Ignore the synthetic default ghost.
    static func identity(at path: String, ghost: Bool = false) -> UkagakaPackageIdentity? {
        guard path.hasPrefix("/") else { return nil }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        return UkagakaPackageIdentity(directory: ghost ? root.appendingPathComponent("ghost/master") : root)
    }

    private static func parts(_ key: String, prefix: String, requiresDot: Bool) -> (Substring, Substring)? {
        let opening = prefix + "("
        guard key.hasPrefix(opening) else { return nil }
        let arguments = key.dropFirst(opening.count)
        guard let close = arguments.firstIndex(of: ")") else { return nil }
        let selector = arguments[..<close]
        let tail = arguments[arguments.index(after: close)...]
        guard tail.first == "." else { return requiresDot ? nil : (selector, "") }
        return (selector, tail.dropFirst())
    }

    static func named(_ key: String, prefix: String = "", requiresDot: Bool = false) -> (String, String)? {
        guard let (name, property) = parts(key, prefix: prefix, requiresDot: requiresDot) else { return nil }
        return (String(name), String(property))
    }

    static func indexed(_ key: String, prefix: String = "index") -> (Int, String)? {
        guard let (raw, property) = parts(key, prefix: prefix, requiresDot: true),
              let index = Int(raw) else { return nil }
        return (index, String(property))
    }
}
