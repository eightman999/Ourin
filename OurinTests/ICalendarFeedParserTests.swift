import Foundation
import Testing
@testable import Ourin

struct ICalendarFeedParserTests {
    private let parser = ICalendarFeedParser()

    private func feed(_ contents: String) -> Data {
        Data(("BEGIN:VCALENDAR\n" + contents + "\nEND:VCALENDAR\n").utf8)
    }

    private func event(_ title: String, _ date: String, _ extra: String = "") -> String {
        "BEGIN:VEVENT\nSUMMARY:\(title)\nDTSTART:\(date)\n\(extra)\nEND:VEVENT\n"
    }

    private func rows(_ contents: String, _ args: [String] = [], now: Date = Date()) throws -> [[String]] {
        try parser.parse(feed(contents), arguments: args, now: now).map { $0.components(separatedBy: "\u{1}") }
    }

    @Test func rawOrderUnfoldedEscapingAlarmAndAllDay() throws {
        let data = #"""
        X-WR-CALNAME:My%cal
        X-WR-TIMEZONE:Asia/Tokyo
        CALSCALE:GREGORIAN
        BEGIN:VEVENT
        UID:uid
        DTSTART;VALUE=DATE:20261231
        DTEND;VALUE=DATE:20270103
        SUMMARY:年末
         休暇
        DESCRIPTION:one\nline\\s%test
        LOCATION;ALTREP="https://example.org":A\,B
        URL:https://example.org/%20
        STATUS:CONFIRMED
        CATEGORIES:one,two
        CATEGORIES:three
        RRULE:FREQ=YEARLY
        BEGIN:VALARM
        DESCRIPTION:alarm
        END:VALARM
        END:VEVENT
        BEGIN:VEVENT
        DTSTART:20261201T000000Z
        BEGIN:VALARM
        SUMMARY:ignored
        END:VALARM
        END:VEVENT
        """# + "\n" + event("earlier", "20260101T231000Z", "DURATION:PT2H5M2S")
        let result = try rows(data, ["--async=OnCalendar"])
        #expect(result.count == 3)
        #expect(result[0] == ["My\\%cal", "Asia/Tokyo", "GREGORIAN", "2", "2", "", ""])
        #expect(result[1] == ["uid", "2026,12,31,,,", "2027,1,2,,,", "年末休暇", #"one line\\s\%test"#, "A,B",
                             #"https://example.org/\%20"#, "CONFIRMED", "one,two,three", "FREQ=YEARLY", "1", ""])
        #expect(result[2][2] == "2026,1,2,1,15,2")
    }

    @Test func dailyCountIncludesExcludedDatesAndMultiDayOverlap() throws {
        let data = event("daily", "20260901", "RRULE:FREQ=DAILY;COUNT=4;INTERVAL=2\nEXDATE:20260903,20260905") +
            event("long", "20260831", "DURATION:P4D\nEXDATE;VALUE=DATE:20260902")
        let expanded = try rows(data, ["--from=20260901", "--expand=10"])
        #expect(expanded[0].suffix(2).elementsEqual(["2026,9,1,,,", "2026,9,10,,,"]))
        #expect(expanded.dropFirst().map { $0[11] } == ["2026,9,1,,,", "2026,9,1,,,", "2026,9,3,,,", "2026,9,7,,,"])
        let filtered = try rows(data, ["--from=20260902", "--to=20260907"])
        #expect(filtered.dropFirst().map { $0[3] } == ["long", "daily"])
        #expect(filtered[1][11] == "2026,9,3,,,")
        #expect(filtered[2][11] == "2026,9,7,,,")
        let empty = try rows(data, ["--from=20260910", "--to=20260901"])
        #expect(empty.count == 1)
    }

    @Test func weekdaysMonthEndsAndLeapDay() throws {
        let weekly = event("weekly", "20260105T093000", "RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE;UNTIL=20260121T092959")
        let series = try rows(weekly, ["--from=20260101", "--expand"])
        #expect(series.dropFirst().map { $0[11] } == ["2026,1,5,9,30,0", "2026,1,7,9,30,0", "2026,1,19,9,30,0"])
        let sunday = event("week", "20260105", "RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,SU;WKST=SU")
        let shifted = try rows(sunday, ["--from=20260101", "--expand=20"])
        #expect(shifted.dropFirst().map { $0[11] } == ["2026,1,5,,,", "2026,1,18,,,", "2026,1,19,,,"])
        let data = event("last", "20260126", "RRULE:FREQ=MONTHLY;BYDAY=-1MO;COUNT=2") +
            event("day", "20260131", "RRULE:FREQ=MONTHLY;BYMONTHDAY=-1;COUNT=2") +
            event("leap", "20240229", "RRULE:FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=29")
        let expanded = try rows(data, ["--from=20260101", "--expand", "--to=20281231"])
        #expect(expanded.dropFirst().map { $0[11] } == ["2026,1,26,,,", "2026,1,31,,,", "2026,2,23,,,",
                                                    "2026,2,28,,,", "2028,2,29,,,"])
    }

    @Test func periodDefaultsAndLimitOnly() throws {
        let now = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 12)))
        let data = event("later", "20260101T110000") + event("earlier", "20260101T100000") + event("past", "20251231")
        let one = try rows(data, ["--limit=1"], now: now)
        #expect(one[0][3] == "1" && one[0][4] == "3")
        #expect(one[0][5] == "2026,1,1,,,")
        #expect(one[1][3] == "earlier" && one[1][11].isEmpty)
        let repeated = event("daily", "20260101", "RRULE:FREQ=DAILY")
        let capped = try rows(repeated, ["--expand=99999"], now: now)
        #expect(capped.count == 201)
        let unlimited = try rows(repeated, ["--expand", "--to=20400101", "--limit=0"], now: now)
        #expect(unlimited.count == 1831)
        #expect(unlimited[0][6] == unlimited.last?[11])
        let raw = try rows(String(repeating: data, count: 80))
        #expect(raw.count == 241)
        let many = try rows(String(repeating: repeated, count: 251), ["--expand=365"], now: now)
        #expect(many.count == 201 && many.last?[11] == "2026,1,1,,,")
    }

    @Test func foldedUTF8AndBadInput() throws {
        let split = Data("BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nDTSTART:20260101\r\nSUMMARY:".utf8) +
            Data([0xe6, 13, 10, 32, 0xa1, 0x9c]) + Data("\r\nEND:VEVENT\r\nEND:VCALENDAR".utf8)
        let result = try parser.parse(split, arguments: [])
        #expect(result[1].components(separatedBy: "\u{1}")[3] == "桜")
        for bad in [Data(), Data("BEGIN:VCALENDAR".utf8), feed("BEGIN:VEVENT"), feed("bad"),
                    feed(event("bad", "20260229")), feed(event("bad", "20261231T251000")),
                    feed(event("bad", "20260101", "DURATION:PT99999999999999999999999S")),
                    feed(event("bad", "20260101", "RRULE:FREQ=DAILY;INTERVAL=0")),
                    feed(event("bad\u{1}value", "20260101")), Data(repeating: 65, count: 8 * 1024 * 1024 + 1)] {
            #expect(throws: (any Error).self) { try parser.parse(bad, arguments: ["--expand"]) }
        }
        for arg in ["--from=20260132", "--limit=-1", "--expand=0", "--to=20250101T000000"] {
            #expect(throws: (any Error).self) { try parser.parse(feed(""), arguments: [arg]) }
        }
    }
}
