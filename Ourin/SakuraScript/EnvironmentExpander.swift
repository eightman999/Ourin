import Foundation
import AppKit

/// Expands SSP-style percent variables inside plain text segments.
/// - Supports date/time variables like `%month`, `%day`, ...
/// - Supports user/character names like `%username`, `%selfname`, `%keroname`.
/// - Supports screen metrics `%screenwidth`, `%screenheight`.
/// - Supports word-classes (単語-系) like `%ms`, `%mh`, `%me`, selecting randomly from `lexicon`.
/// - Supports `%property[system.year]` by delegating to `PropertyManager`.
/// - Unknown variables are kept as-is to allow later expansion by other layers.
public final class EnvironmentExpander {
    public var propertyManager: PropertyManager

    // Context values
    public var username: String?
    public var selfname: String?
    public var selfname2: String?
    public var keroname: String?

    /// Lexicon for word-classes (ms, mz, ml, mc, mh, mt, me, mp, m?, dms)
    public var lexicon: [String: [String]] = [:]

    /// 直前にインストールしたゴースト／オブジェクト名（OnInstall 系イベントの `%lastghostname`/`%lastobjectname` 用）。
    /// インストールは app-global な操作のため static で保持し、全ゴーストの expander から参照する。
    public static var lastInstalledGhostName: String?
    public static var lastInstalledObjectName: String?

    public init(propertyManager: PropertyManager) {
        self.propertyManager = propertyManager
        self.lexicon = SakuraScriptLexiconLoader.loadDefaultLexicon()
    }

    // Match one syntax family per expansion, in the original priority order.
    private static let patterns = [
        #"%\(([^\)]+)\(([^\)]+)\)\)"#,
        #"%([a-zA-Z?*]+)(?:\[([^\]]+)\]|\(([^\)]+)\))"#,
        #"%([a-zA-Z?*]+)"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// エスケープを含む生のスクリプト全体で `%` 変数を展開する。
    /// `\%` で出した `%` は環境変数の展開対象にしない（`\%month` は `%month` のまま残す）。
    /// `\%` 自体は後段のパーサーが `%` に戻すため、ここでは変換せず残す。
    /// `\\` は 1 組のエスケープとして読み飛ばし、その直後の `%` は通常どおり展開する。
    public func expand(script: String, now: Date = Date()) -> String {
        if script.isEmpty { return script }
        var result = ""
        var segment = ""
        let chars = Array(script)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count {
                if chars[i + 1] == "\\" {
                    segment.append("\\\\")
                    i += 2
                    continue
                }
                if chars[i + 1] == "%" {
                    result += expand(text: segment, now: now)
                    segment.removeAll()
                    result += "\\%"
                    i += 2
                    continue
                }
            }
            segment.append(chars[i])
            i += 1
        }
        result += expand(text: segment, now: now)
        return result
    }

    /// Expand percent variables in given text.
    public func expand(text: String, now: Date = Date()) -> String {
        guard text.utf8.contains(0x25) else { return text } // ASCII '%'
        let source = text as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        for regex in Self.patterns {
            let matches = regex.matches(in: text, range: fullRange)
            guard !matches.isEmpty else { continue }
            let result = NSMutableString(string: text)
            // ICU returns UTF-16 offsets. Replacing right-to-left preserves all earlier offsets
            // and the lookup order of stateful properties and random lexicon entries.
            for match in matches.reversed() {
                let key = source.substring(with: match.range(at: 1)).lowercased()
                let argumentRange = (2..<match.numberOfRanges)
                    .map { match.range(at: $0) }.first { $0.location != NSNotFound }
                let argument = argumentRange.map { source.substring(with: $0) }
                result.replaceCharacters(in: match.range, with: expandVariable(key: key, arg: argument, now: now))
            }
            return result as String
        }
        return text
    }

    private func expandVariable(key: String, arg: String?, now: Date) -> String {
        // Date/time
        let cal = Calendar.current
        switch key {
        case "month":   return String(cal.component(.month, from: now))
        case "day":     return String(cal.component(.day, from: now))
        case "hour":    return String(cal.component(.hour, from: now))
        case "minute":  return String(cal.component(.minute, from: now))
        case "second":  return String(cal.component(.second, from: now))
        case "username":
            if let v = username, !v.isEmpty { return v }
            return NSFullUserName().isEmpty ? NSUserName() : NSFullUserName()
        case "selfname":  return selfname ?? ""
        case "selfname2": return selfname2 ?? ""
        case "keroname":  return keroname ?? ""
        case "lastghostname": return Self.lastInstalledGhostName ?? ""
        case "lastobjectname": return Self.lastInstalledObjectName ?? ""
        case "charname":
            // %(charname[scope]) - Get character name for scope
            if let arg = arg, let scope = Int(arg) {
                switch scope {
                case 0:
                    return selfname ?? ""
                case 1:
                    return keroname ?? ""
                default:
                    return ""
                }
            }
            return ""
        case "screenwidth":
            return String(Int(NSScreen.main?.frame.width ?? 0))
        case "screenheight":
            return String(Int(NSScreen.main?.frame.height ?? 0))
        case "exh":
            // OS uptime in hours (rounded down)
            let hours = Int(ProcessInfo.processInfo.systemUptime / 3600)
            return String(hours)
        case "et":
            // Wrong (random) uptime with OS-localized units.
            let h = Int.random(in: 0...999)
            let m = Int.random(in: 0...59)
            let s = Int.random(in: 0...59)
            let total = h * 3600 + m * 60 + s
            let fmt = DateComponentsFormatter()
            fmt.allowedUnits = [.hour, .minute, .second]
            fmt.unitsStyle = .abbreviated // OS/Locale-compliant like "1時間23分45秒" in ja_JP
            if let localized = fmt.string(from: TimeInterval(total)), !localized.isEmpty {
                return localized
            }
            // Fallback
            return "\(h)h\(m)m\(s)s"
        case "wronghour":
            // Random hour (0-23) as per request
            return String(Int.random(in: 0...23))
        case "*":
            // UKADOC defines %* as the textual shorthand for \![*]. Keep it
            // as a SakuraScript command so the later parser/executor can
            // deliver the communication marker to the active balloon.
            return "\\![*]"
        case "property":
            if let name = arg { return propertyManager.get(name) ?? "" }
            return ""
        case "ms", "mz", "ml", "mc", "mh", "mt", "me", "mp", "m?", "dms":
            let items = lexicon[key] ?? []
            return items.randomElement() ?? ""
        default:
            // Unknown: keep original placeholder intact by returning with leading '%'
            // However, our caller replaces based on matched range; to preserve, return placeholder
            if let arg = arg { return "%\(key)[\(arg)]" } else { return "%\(key)" }
        }
    }
}

private enum SakuraScriptLexiconLoader {
    private static let resourceName = "SakuraScriptLexicon"
    private static let supportedKeys: Set<String> = [
        "ms", "mz", "ml", "mc", "mh", "mt", "me", "mp", "m?", "dms",
    ]

    static func loadDefaultLexicon(bundle: Bundle = .main) -> [String: [String]] {
        guard let url = resourceURL(in: bundle) else {
            Foundation.NSLog("%@", "[EnvironmentExpander] Default lexicon resource not found: \(resourceName).json")
            return [:]
        }

        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode([String: [String]].self, from: data)
            return sanitize(decoded)
        } catch {
            Foundation.NSLog("%@", "[EnvironmentExpander] Failed to load default lexicon: \(error)")
            return [:]
        }
    }

    private static func resourceURL(in bundle: Bundle) -> URL? {
        bundle.url(forResource: resourceName, withExtension: "json")
            ?? bundle.url(forResource: resourceName, withExtension: "json", subdirectory: "Resources")
    }

    private static func sanitize(_ lexicon: [String: [String]]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (key, words) in lexicon where supportedKeys.contains(key) {
            let cleaned = words.reduce(into: [String]()) { acc, word in
                let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !acc.contains(trimmed) {
                    acc.append(trimmed)
                }
            }
            if !cleaned.isEmpty {
                result[key] = cleaned
            }
        }
        return result
    }
}
