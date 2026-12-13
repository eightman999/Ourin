import Foundation

/// UKADOC execute,schedule-add. Only single occurrences can be represented
/// by the current calendar. Never silently turn a recurrence into one event.
struct ScheduleAddCommand {
    struct Result: Equatable {
        let event: String
        let references: [String]
    }

    private var options: [String: String] = [:]
    private var valid = true

    init(_ params: [String]) {
        let known: Set<String> = ["uid", "summary", "start", "end", "script", "type", "notify",
                                  "description", "location", "categories", "status", "url", "event"]
        for param in params {
            var token = param[...]
            if token.count >= 2, token.first == "\"", token.last == "\"" {
                token = token.dropFirst().dropLast()
            }
            guard token.hasPrefix("--"), let equal = token.firstIndex(of: "=") else {
                valid = false
                continue
            }
            let key = token[..<equal].dropFirst(2).lowercased()
            let value = String(token[token.index(after: equal)...])
            if !known.contains(key) || options[key] != nil || value.contains("\0") { valid = false }
            options[key] = value
        }
    }

    private var callback: String? {
        guard let event = options["event"], event.hasPrefix("On"),
              !event.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue == 0 }) else { return nil }
        return event
    }

    func success(_ uid: String) -> Result {
        Result(event: callback ?? "OnExecuteScheduleComplete", references: ["add", uid])
    }

    func failure(_ reason: String) -> Result {
        Result(event: callback.map { $0 + "Failure" } ?? "OnExecuteScheduleFailure",
               references: ["add", reason, options["uid"] ?? ""])
    }

    static func components(_ value: String, calendar: Calendar) -> DateComponents? {
        let bytes = Array(value.utf8.filter { $0 != 45 && $0 != 58 })
        guard [8, 13, 15].contains(bytes.count) else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            let digits = bytes[range]
            guard digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return digits.reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        guard let year = number(0..<4), year > 0, let month = number(4..<6), let day = number(6..<8) else { return nil }
        var date = DateComponents(year: year, month: month, day: day)
        if bytes.count > 8 {
            guard bytes[8] == 84, let hour = number(9..<11), let minute = number(11..<13),
                  let second = (bytes.count == 15 ? number(13..<15) : 0) else { return nil }
            date.hour = hour
            date.minute = minute
            date.second = second
        }
        return date.isValidDate(in: calendar) ? date : nil
    }

    func schedule(calendar: Calendar = .current) -> CalendarSchedule? {
        guard valid, let title = options["summary"], !title.isEmpty,
              let text = options["start"], let start = Self.components(text, calendar: calendar),
              let year = start.year, let month = start.month, let day = start.day else { return nil }
        let uid = options["uid"] ?? UUID().uuidString
        guard !uid.isEmpty, uid.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        var schedule = CalendarSchedule(type: options["type"] ?? "event", year: year, month: month, day: day,
                                        startHour: start.hour, startMinute: start.minute, caption: title,
                                        subtitle: options["description"] ?? "", script: options["script"] ?? "")
        schedule.ghostUID = uid
        schedule.startSecond = start.second
        if let endText = options["end"] {
            guard let end = Self.components(endText, calendar: calendar),
                  let a = calendar.date(from: start), let b = calendar.date(from: end), b >= a else { return nil }
            schedule.endDay = endText
            schedule.endHour = end.hour
            schedule.endMinute = end.minute
            schedule.endSecond = end.second
        }
        if let raw = options["notify"] {
            guard let minutes = Int(raw), AdvancedSettings.minuteRange.contains(minutes) else { return nil }
            schedule.notifyMinutes = minutes
        }
        if let status = options["status"], !["CONFIRMED", "TENTATIVE", "CANCELLED"].contains(status) { return nil }
        let details = options.filter { ["location", "url", "categories", "status"].contains($0.key) }
        if !details.isEmpty { schedule.details = details }
        return schedule
    }
}
