import Foundation
import Testing
@testable import Ourin

struct AdvancedSettingsTests {
    private func isolated(_ body: (UserDefaults, CalendarScheduleStore) throws -> Void) throws {
        let name = "OurinAdvanced-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        try body(defaults, CalendarScheduleStore(fileURL: root.appendingPathComponent("schedules.json")))
    }

    @Test
    func settingsDefaultsBoundsAndStoredPositions() throws {
        try isolated { defaults, _ in
            #expect(AdvancedSettings.load(from: defaults) == AdvancedSettings())
            let resources = ResourceManager(defaults: defaults)
            resources.setCharDefaultLeft(scope: 0, value: 32)
            resources.setCharDefaultTop(scope: 2, value: 64)
            resources.setBalloonTop(scope: 2, value: 75)
            AdvancedSettings(desktop: 0, character: 100, dontSavePosition: true, minutes: 10_080).save(to: defaults)
            #expect(defaults.integer(forKey: "Desktop.SnapOffset") == 0)
            #expect(defaults.integer(forKey: "Desktop.SnapOffsetChar") == 100)
            #expect(defaults.bool(forKey: "DontSaveWndPos"))
            #expect(defaults.integer(forKey: "calendar.notify.minutes") == 10_080)
            #expect(resources.getCharDefaultLeft(scope: 0) == nil)
            #expect(resources.savedExtraCharacterPositionScopes().isEmpty)
            #expect(resources.getBalloonTop(scope: 2) == nil)
            resources.setCharDefaultLeft(scope: 0, value: 400)
            resources.setCharDefaultTop(scope: 2, value: nil)
            resources.resetBalloonPositions()
            resources.sakuraDefaultX = 55
            #expect(resources.sakuraDefaultX == 55)
            defaults.set(false, forKey: "DontSaveWndPos")
            #expect(resources.getCharDefaultLeft(scope: 0) == 32)
            #expect(resources.getCharDefaultTop(scope: 2) == 64)
            #expect(resources.getBalloonTop(scope: 2) == 75)
            #expect(!AdvancedSettings.rememberPositions(in: defaults, readOnly: true))
            defaults.set(Int.max, forKey: "Desktop.SnapOffset")
            defaults.set(-4, forKey: "Desktop.SnapOffsetChar")
            defaults.set(Int.max, forKey: "calendar.notify.minutes")
            let value = AdvancedSettings.load(from: defaults)
            #expect(value.desktop == 100 && value.character == 0 && value.minutes == 10_080)
        }
    }

    @Test
    func dragChoosesNearestEligibleEdgesInLogicalScreenCoordinates() {
        let area = CGRect(x: -1000, y: 35, width: 1000, height: 800)
        let proposed = CGRect(x: -992, y: 42, width: 100, height: 150)
        let peer = CGRect(x: -888, y: 120, width: 100, height: 150)
        let distant = CGRect(x: -891, y: 210, width: 100, height: 100)
        func snap(_ settings: AdvancedSettings) -> CGPoint {
            CharacterWindowSnap.origin(for: proposed, workArea: area, characters: [distant, peer], settings: settings)
        }
        #expect(snap(.init()) == CGPoint(x: -988, y: 35))
        #expect(snap(.init(character: 0)) == CGPoint(x: -1000, y: 35))
        #expect(snap(.init(desktop: 0)) == CGPoint(x: -988, y: 42))
        #expect(snap(.init(desktop: 0, character: 0)) == proposed.origin)
        #expect(snap(.init(desktop: 6, character: 3)) == proposed.origin)
        let upper = CGRect(x: -105, y: 680, width: 100, height: 150)
        #expect(CharacterWindowSnap.origin(for: upper, workArea: area, characters: [], settings: .init())
            == CGPoint(x: -100, y: 685))
    }

    @Test
    func remindersRespectOverrideZeroAndAllDayOnce() throws {
        try isolated { defaults, store in
            defaults.set(12, forKey: "calendar.notify.minutes")
            let calendar = Calendar(identifier: .gregorian)
            let shared = CalendarSchedule(year: 2026, month: 12, day: 14, startHour: 12, startMinute: 0, caption: "global")
            var zero = shared
            zero = zero.replacingID(UUID())
            zero.caption = "zero"
            zero.notifyMinutes = 0
            let tomorrow = CalendarSchedule(year: 2026, month: 12, day: 15, caption: "all-day")
            let later = CalendarSchedule(year: 2026, month: 12, day: 16, caption: "later", notifyMinutes: 10_080)
            try store.replace([shared, zero, tomorrow, later])
            let emitter = CalendarScheduleEmitter(store: store, defaults: defaults)
            var captions: [String] = []
            emitter.setHandler { if $0.id == .OnSchedule5MinutesToGo { captions.append($0.params["Reference1"] ?? "") } }
            _ = emitter.refresh(emitEvents: false)
            let start = try #require(shared.startDate(calendar: calendar))
            emitter.emitDueEvents(now: start.addingTimeInterval(-721), calendar: calendar)
            #expect(captions.isEmpty)
            emitter.emitDueEvents(now: start.addingTimeInterval(-720), calendar: calendar)
            emitter.emitDueEvents(now: start.addingTimeInterval(-1), calendar: calendar)
            #expect(captions == ["global"])
            emitter.emitDueEvents(now: start.addingTimeInterval(1), calendar: calendar)
            emitter.emitDueEvents(now: start.addingTimeInterval(5), calendar: calendar)
            #expect(captions == ["global", "zero"])
            defaults.set(5, forKey: "calendar.notify.minutes")
            let midnight = try #require(tomorrow.reminderStart(calendar: calendar))
            emitter.emitDueEvents(now: midnight.addingTimeInterval(-301), calendar: calendar)
            #expect(captions == ["global", "zero"])
            emitter.emitDueEvents(now: midnight.addingTimeInterval(-300), calendar: calendar)
            #expect(captions == ["global", "zero", "all-day"])
        }
    }

    @Test
    func scheduleAddPersistsGuestUIDAndNotifyWithoutReplacingUserOrSensorData() throws {
        try isolated { defaults, store in
            let user = CalendarSchedule(year: 2026, month: 12, day: 15, caption: "personal")
            try store.replace([user])
            let emitter = CalendarScheduleEmitter(store: store, defaults: defaults)
            let options = ["--uid=" + user.id.uuidString, "--summary=Meeting", "--start=2026-12-14T10:30:15",
                           "--end=20261214T1100", "--event=OnAdded"]
            let first = emitter.addGhostSchedule(options, security: .local)
            #expect(first.event == "OnAdded" && first.references == ["add", user.id.uuidString])
            let guestStore = try store.ghostStore()
            let initial = try #require(try guestStore.load().first)
            #expect(initial.notifyMinutes == nil)
            let script = #"\![execute,schedule-add,--uid=\#(user.id.uuidString),--summary=Meeting,--start=20261214T103015,--end=20261214T1100,--event=OnAdded,"--categories=A,B",--notify=20]"#
            let tokens = SakuraScriptEngine().parse(script: script, expandEnvironment: false)
            guard case .command("!", let args) = tokens.first, args.prefix(2) == ["execute", "schedule-add"] else {
                Issue.record("schedule-add command missing")
                return
            }
            let changed = emitter.addGhostSchedule(Array(args.dropFirst(2)), security: .local)
            #expect(changed == first)
            #expect(try store.load() == [user])
            let records = try guestStore.load()
            #expect(records.count == 1 && records.first?.id == initial.id && records.first?.notifyMinutes == 20)
            #expect(records.first?.details?["categories"] == "A,B")
            let fresh = CalendarScheduleEmitter(store: store, defaults: defaults)
            #expect(fresh.refresh(emitEvents: false).schedules.count == 2)
            let sensor = Data("event\t2026\t12\t13\t\t\t\t\tSensor\t\t".utf8)
            _ = fresh.importSensorData(sensor, sensorName: "test", emitEvents: false)
            #expect(try guestStore.load() == records)
            var events: [ShioriEvent] = []
            fresh.setHandler { events.append($0) }
            let start = try #require(initial.startDate())
            fresh.emitDueEvents(now: start.addingTimeInterval(-1201))
            #expect(events.isEmpty)
            fresh.emitDueEvents(now: start.addingTimeInterval(-1200))
            #expect(events.map(\.id) == [.OnSchedule5MinutesToGo])
            #expect(events.first?.params["Reference1"] == "Meeting")
        }
    }

    @Test
    func externalAndInvalidCommandsNeverCreateGuestFiles() throws {
        try isolated { defaults, store in
            let emitter = CalendarScheduleEmitter(store: store, defaults: defaults)
            let base = ["--summary=Day", "--start=20261214"]
            let denied = emitter.addGhostSchedule(base + ["--event=OnAdd"], security: .external(origin: "sstp"))
            #expect(denied.event == "OnAddFailure" && denied.references == ["add", "notauthorized", ""])
            for params in [base + ["--notify=-1"], base + ["--notify=10081"], base + ["--uid=x y"],
                           ["--summary=X", "--start=20260230"], ["--start=20261214"], base + ["--rrule=FREQ=YEARLY"]] {
                let result = emitter.addGhostSchedule(params, security: .local)
                #expect(result.event == "OnExecuteScheduleFailure")
                #expect(result.references[1] == "invalid")
            }
            let path = try store.ghostStore().fileURL()
            #expect(!FileManager.default.fileExists(atPath: path.path))
            let generated = emitter.addGhostSchedule(base, security: .local)
            #expect(generated.event == "OnExecuteScheduleComplete")
            #expect(generated.references.first == "add" && generated.references.last?.isEmpty == false)
        }
    }
}
