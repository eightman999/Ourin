import Foundation

/// UKADOC OnExecuteICalComplete. Keep dates in the feed's wall clock: the
/// wire format has no offset, and date-only events must never shift a day.
struct ICalendarFeedParser {
    enum Failure: Error { case invalidCalendar, invalidDate, invalidOptions, invalidRule, tooLarge }
    private typealias Fields = [String: [String]]
    private static let separator = "\u{01}"
    private static let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    func parse(_ data: Data, arguments: [String], now: Date = Date()) throws -> [String] {
        let window = try Window(arguments: arguments, now: now)
        let (header, events) = try read(data)
        var result = [""]
        var outputBytes = 0
        func emit(_ event: Event, day: Int?) throws {
            let occurrence = day.map { Stamp(day: $0, seconds: event.start.seconds).wire } ?? ""
            outputBytes += event.prefix.utf8.count + occurrence.utf8.count
            guard outputBytes <= 16 * 1024 * 1024 else { throw Failure.tooLarge }
            result.append(event.prefix + occurrence)
        }
        if let window {
            var hits: [(day: Int, time: Int, index: Int)] = []
            var work = 2_000_000
            func sortHits() {
                hits.sort { ($0.day, $0.time, $0.index) < ($1.day, $1.time, $1.index) }
            }
            for (index, event) in events.enumerated() {
                let days = try event.days(in: window, work: &work)
                for day in days {
                    hits.append((day, event.start.seconds ?? -1, index))
                }
                // A finite default of 200 must not fail just because a feed
                // contains hundreds of long-running daily series.
                if hits.count > 50_000 && window.limit < 25_000 {
                    sortHits()
                    hits.removeSubrange(window.limit...)
                }
                guard hits.count <= 100_000 else { throw Failure.tooLarge }
            }
            sortHits()
            for hit in hits.prefix(window.limit) {
                try emit(events[hit.index], day: window.reportDay ? hit.day : nil)
            }
        } else {
            for event in events { try emit(event, day: nil) }
        }
        result[0] = [Self.escape(header["X-WR-CALNAME"]?.first ?? ""), header["X-WR-TIMEZONE"]?.first ?? "",
                     header["CALSCALE"]?.first ?? "GREGORIAN", String(result.count - 1), String(events.count),
                     window?.from.wire ?? "", window?.to.wire ?? ""].joined(separator: Self.separator)
        return result
    }

    private struct Window {
        let from: Stamp
        let to: Stamp
        let reportDay: Bool
        let expand: Bool
        let limit: Int

        init?(arguments: [String], now: Date) throws {
            var options: [String: String] = [:]
            for arg in arguments {
                let parts = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let key = parts.first?.lowercased(), ["--from", "--to", "--limit", "--expand"].contains(key) else { continue }
                if key == "--expand" && parts.count == 1 { options[key] = "30" }
                else if parts.count == 2 { options[key] = String(parts[1]) }
                else { throw Failure.invalidOptions }
            }
            guard !options.isEmpty else { return nil }
            func amount(_ key: String, _ fallback: Int) throws -> Int {
                guard let text = options[key] else { return fallback }
                guard text.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(text) else { throw Failure.invalidOptions }
                return n
            }
            expand = options["--expand"] != nil
            reportDay = expand || options["--from"] != nil || options["--to"] != nil
            let count = try amount("--limit", 200)
            limit = count == 0 ? Int.max : count
            let length = min(1830, try amount("--expand", 1830))
            guard length > 0 else { throw Failure.invalidOptions }
            if let raw = options["--from"] {
                from = try Stamp.parse(raw, dateOnly: true)
            } else {
                let today = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: now)
                guard let midnight = calendar.date(from: today) else { throw Failure.invalidDate }
                from = Stamp(day: Int(midnight.timeIntervalSince1970 / 86400), seconds: nil)
            }
            let end = try options["--to"].map { try Stamp.parse($0, dateOnly: true).day }
            to = Stamp(day: min(end ?? (from.day + length - 1), from.day + 1829), seconds: nil)
        }
    }

    private struct Stamp {
        let day: Int
        let seconds: Int?
        var components: DateComponents {
            calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(day) * 86400))
        }
        var wire: String {
            let c = components
            let time = seconds.map { "\($0 / 3600),\($0 / 60 % 60),\($0 % 60)" } ?? ",,"
            return "\(c.year!),\(c.month!),\(c.day!),\(time)"
        }

        static func parse(_ raw: String, dateOnly: Bool = false) throws -> Stamp {
            let bytes = Array(raw.utf8)
            let timed = !dateOnly && (bytes.count == 15 || (bytes.count == 16 && bytes.last == 90))
            guard bytes.count == 8 || (timed && bytes[8] == 84) else { throw Failure.invalidDate }
            func number(_ range: Range<Int>) throws -> Int {
                guard bytes[range].allSatisfy({ (48...57).contains($0) }) else { throw Failure.invalidDate }
                return bytes[range].reduce(0) { $0 * 10 + Int($1 - 48) }
            }
            let y = try number(0..<4), m = try number(4..<6), d = try number(6..<8)
            guard y > 0, let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { throw Failure.invalidDate }
            let check = calendar.dateComponents([.year, .month, .day], from: date)
            guard check.year == y, check.month == m, check.day == d else { throw Failure.invalidDate }
            var seconds: Int?
            if timed {
                let h = try number(9..<11), min = try number(11..<13), sec = try number(13..<15)
                guard h < 24, min < 60, sec < 60 else { throw Failure.invalidDate }
                seconds = h * 3600 + min * 60 + sec
            }
            return Stamp(day: Int(date.timeIntervalSince1970 / 86400), seconds: seconds)
        }

        func end(duration: String) throws -> Stamp {
            let pattern = #"^P(?:(\d+)W|(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?)$"#
            let regex = try NSRegularExpression(pattern: pattern)
            let ns = duration as NSString
            guard !duration.hasSuffix("T"), let match = regex.firstMatch(in: duration, range: NSRange(location: 0, length: ns.length)) else {
                throw Failure.invalidDate
            }
            var total = 0
            for (i, unit) in [604800, 86400, 3600, 60, 1].enumerated() {
                let range = match.range(at: i + 1)
                if range.location == NSNotFound { continue }
                guard let n = Int(ns.substring(with: range)), n <= 10_000_000,
                      seconds != nil || unit >= 86400 else { throw Failure.invalidDate }
                total += n * unit
            }
            guard total > 0 && total <= 36600 * 86400 else { throw Failure.invalidDate }
            total += seconds ?? 0
            return Stamp(day: day + total / 86400, seconds: seconds == nil ? nil : total % 86400)
        }
    }

    private struct Event {
        let start: Stamp
        let span: Int
        let rule: String
        let exceptions: Set<Int>
        let prefix: String

        init(_ fields: Fields) throws {
            func field(_ key: String) -> String { fields[key]?.first ?? "" }
            start = try Stamp.parse(field("DTSTART"))
            let allDay = start.seconds == nil
            var end = start
            if fields["DTEND"] != nil || fields["DURATION"] != nil {
                guard fields["DTEND"] == nil || fields["DURATION"] == nil else { throw Failure.invalidDate }
                end = try fields["DTEND"] != nil ? Stamp.parse(field("DTEND")) : start.end(duration: field("DURATION"))
                guard (end.seconds == nil) == allDay else { throw Failure.invalidDate }
                if allDay { end = Stamp(day: end.day - 1, seconds: nil) }
                guard (end.day, end.seconds ?? 0) >= (start.day, start.seconds ?? 0) else { throw Failure.invalidDate }
            }
            span = end.day - start.day
            rule = field("RRULE")
            var excluded: Set<Int> = []
            for value in fields["EXDATE"] ?? [] {
                for date in value.split(separator: ",", omittingEmptySubsequences: false) {
                    excluded.insert(try Stamp.parse(String(date)).day)
                }
            }
            exceptions = excluded
            let categories = (fields["CATEGORIES"] ?? []).joined(separator: ",")
            prefix = [field("UID"), start.wire, end.wire, escape(field("SUMMARY")), escape(field("DESCRIPTION")),
                      escape(field("LOCATION")), escape(field("URL")), field("STATUS"), escape(categories), rule,
                      allDay ? "1" : "0", ""].joined(separator: separator)
        }

        func days(in window: Window, work: inout Int) throws -> [Int] {
            guard window.from.day <= window.to.day, start.day <= window.to.day else { return [] }
            let recurrence = rule.isEmpty ? nil : try Rule(rule, start: start)
            var candidate = start.day
            if let recurrence, recurrence.count == nil {
                candidate = max(start.day, window.from.day - span)
            }
            let last = min(recurrence == nil ? start.day : window.to.day, recurrence?.until ?? window.to.day)
            var result: [Int] = []
            var occurrences = 0
            var next = window.from.day
            while candidate <= last {
                work -= 1
                guard work >= 0 else { throw Failure.tooLarge }
                if recurrence?.matches(candidate) != false {
                    occurrences += 1
                    var day = max(next, candidate)
                    let end = min(candidate + span, window.to.day)
                    while day <= end {
                        work -= 1
                        guard work >= 0 else { throw Failure.tooLarge }
                        if !exceptions.contains(day) {
                            result.append(day)
                            if !window.expand || result.count >= window.limit { return result }
                        }
                        day += 1
                    }
                    next = max(next, day)
                    if next > window.to.day || occurrences == recurrence?.count { break }
                }
                candidate += 1
            }
            return result
        }
    }

    private struct Rule {
        enum Frequency: String { case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY" }
        let frequency: Frequency
        let interval: Int
        let count: Int?
        let until: Int?
        let months: Set<Int>
        let monthDays: Set<Int>
        let weekdays: [Int: Set<Int>]
        let weekStart: Int
        let start: Stamp
        let base: DateComponents

        init(_ text: String, start: Stamp) throws {
            self.start = start
            base = start.components
            var values: [String: String] = [:]
            for part in text.uppercased().split(separator: ";", omittingEmptySubsequences: false) {
                let pair = part.split(separator: "=", maxSplits: 1)
                guard pair.count == 2, ["FREQ", "INTERVAL", "COUNT", "UNTIL", "BYMONTH", "BYMONTHDAY", "BYDAY", "WKST"].contains(String(pair[0])),
                      values.updateValue(String(pair[1]), forKey: String(pair[0])) == nil else { throw Failure.invalidRule }
            }
            guard let frequency = Frequency(rawValue: values["FREQ"] ?? "") else { throw Failure.invalidRule }
            self.frequency = frequency
            func positive(_ key: String) throws -> Int? {
                guard let text = values[key] else { return nil }
                guard let n = Int(text), n > 0 else { throw Failure.invalidRule }
                return n
            }
            interval = try positive("INTERVAL") ?? 1
            count = try positive("COUNT")
            if let raw = values["UNTIL"] {
                let final = try Stamp.parse(raw)
                until = final.day - ((final.seconds ?? 86400) < (start.seconds ?? 0) ? 1 : 0)
            } else { until = nil }
            func parts(_ key: String) -> [Substring] {
                values[key]?.split(separator: ",", omittingEmptySubsequences: false) ?? []
            }
            func numbers(_ key: String, _ range: ClosedRange<Int>) throws -> Set<Int> {
                try Set(parts(key).map {
                    guard let value = Int($0), value != 0, range.contains(value) else { throw Failure.invalidRule }
                    return value
                })
            }
            months = try numbers("BYMONTH", 1...12)
            monthDays = try numbers("BYMONTHDAY", -31...31)
            let labels = ["MO", "TU", "WE", "TH", "FR", "SA", "SU"]
            guard let first = labels.firstIndex(of: values["WKST"] ?? "MO") else { throw Failure.invalidRule }
            weekStart = first
            var days: [Int: Set<Int>] = [:]
            for spec in parts("BYDAY") {
                guard let weekday = labels.firstIndex(of: String(spec.suffix(2))) else {
                    throw Failure.invalidRule
                }
                var ordinal = 0
                if spec.count > 2 {
                    guard let n = Int(spec.dropLast(2)), (-53...53).contains(n), n != 0,
                          frequency == .monthly || frequency == .yearly else { throw Failure.invalidRule }
                    ordinal = n
                }
                days[weekday, default: []].insert(ordinal)
            }
            weekdays = days
        }

        // Monday is day zero. Tests use civil days, including across DST transitions.
        func weekday(_ day: Int) -> Int { ((day + 3) % 7 + 7) % 7 }

        func matches(_ day: Int) -> Bool {
            let delta = day - start.day
            let dow = weekday(day)
            switch frequency {
            case .daily:
                if delta % interval != 0 { return false }
            case .weekly:
                let offset = (weekday(start.day) + 7 - weekStart) % 7
                if (delta + offset) / 7 % interval != 0 { return false }
                if weekdays.isEmpty && dow != weekday(start.day) { return false }
            case .monthly, .yearly: break
            }
            let ordinals = weekdays[dow] ?? []
            if !weekdays.isEmpty && ordinals.isEmpty { return false }
            if (frequency == .daily || frequency == .weekly) && months.isEmpty && monthDays.isEmpty { return true }
            let date = Date(timeIntervalSince1970: Double(day) * 86400)
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            let years = c.year! - base.year!
            let month = c.month!, dom = c.day!
            let defaultDay = weekdays.isEmpty && monthDays.isEmpty
            if frequency == .yearly {
                if years % interval != 0 { return false }
                if defaultDay && months.isEmpty && month != base.month { return false }
            } else if frequency == .monthly && (years * 12 + month - base.month!) % interval != 0 { return false }
            if defaultDay && (frequency == .monthly || frequency == .yearly) && dom != base.day { return false }
            if !months.isEmpty && !months.contains(month) { return false }
            if !monthDays.isEmpty {
                guard let length = calendar.range(of: .day, in: .month, for: date)?.count,
                      monthDays.contains(dom) || monthDays.contains(dom - length - 1) else { return false }
            }
            if ordinals.isEmpty || ordinals.contains(0) { return true }
            let period: Calendar.Component = frequency == .yearly && months.isEmpty ? .year : .month
            guard let index = calendar.ordinality(of: .day, in: period, for: date),
                  let length = calendar.range(of: .day, in: period, for: date)?.count else { return false }
            return ordinals.contains((index - 1) / 7 + 1) || ordinals.contains(-((length - index) / 7 + 1))
        }
    }

    private static func escape(_ text: String) -> String {
        var result = ""
        var slash = false
        for c in text {
            if !slash && c == "\\" { slash = true; continue }
            if slash && (c == "n" || c == "N") { result.append(" ") }
            else {
                if slash && ![",", ";", "\\"].contains(c) { result += "\\\\" }
                if c == "\\" || c == "%" { result.append("\\") }
                result.append(c == "\t" ? " " : c)
            }
            slash = false
        }
        if slash { result += "\\\\" }
        return result
    }

    private func read(_ data: Data) throws -> (Fields, [Event]) {
        guard data.count <= 8 * 1024 * 1024 else { throw Failure.tooLarge }
        var stack: [String] = []
        var header = Fields(), fields = Fields()
        var events: [Event] = []
        var opened = false
        func consume(_ bytes: [UInt8]) throws {
            guard !bytes.isEmpty else { return }
            guard bytes.allSatisfy({ $0 >= 32 || $0 == 9 }), let line = String(bytes: bytes, encoding: .utf8) else {
                throw Failure.invalidCalendar
            }
            var quoted = false
            guard let colon = line.firstIndex(where: {
                if $0 == "\"" { quoted.toggle() }
                return $0 == ":" && !quoted
            }) else { throw Failure.invalidCalendar }
            let key = line[..<colon].prefix(while: { $0 != ";" }).uppercased()
            let value = String(line[line.index(after: colon)...])
            guard !key.isEmpty else { throw Failure.invalidCalendar }
            if key == "BEGIN" {
                let kind = value.uppercased()
                guard stack.count < 16, !kind.isEmpty else { throw Failure.invalidCalendar }
                if stack.isEmpty {
                    guard !opened, kind == "VCALENDAR" else { throw Failure.invalidCalendar }
                    opened = true
                } else if kind == "VCALENDAR" || (kind == "VEVENT" && stack.count != 1) {
                    throw Failure.invalidCalendar
                }
                stack.append(kind)
            } else if key == "END" {
                guard let kind = stack.popLast(), kind == value.uppercased() else { throw Failure.invalidCalendar }
                if kind == "VEVENT" {
                    if let title = fields["SUMMARY"]?.first, !title.isEmpty {
                        guard events.count < 20_000 else { throw Failure.tooLarge }
                        events.append(try Event(fields))
                    }
                    fields.removeAll()
                }
            } else if stack.isEmpty { throw Failure.invalidCalendar }
            else if stack.count == 1 {
                header[key, default: []].append(value)
            } else if stack.last == "VEVENT" {
                fields[key, default: []].append(value)
            }
        }

        // Unfold octets before decoding so a fold can split a UTF-8 character.
        var line = [UInt8]()
        var lines = 0
        let input = data.dropFirst(data.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0)
        for raw in input.split(separator: 10, maxSplits: 100_001, omittingEmptySubsequences: false) {
            lines += 1
            guard lines <= 100_000 else { throw Failure.tooLarge }
            let bytes = raw.last == 13 ? raw.dropLast() : raw
            if bytes.first == 32 || bytes.first == 9 {
                guard !line.isEmpty else { throw Failure.invalidCalendar }
                line.append(contentsOf: bytes.dropFirst())
            } else {
                try consume(line)
                line = Array(bytes)
            }
            guard line.count <= 128 * 1024 else { throw Failure.tooLarge }
        }
        try consume(line)
        guard opened && stack.isEmpty else { throw Failure.invalidCalendar }
        return (header, events)
    }
}
