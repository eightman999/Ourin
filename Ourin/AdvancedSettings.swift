import SwiftUI

/// SSP 2.9.47「詳細設定」。画面外で編集された値も、利用時に公称範囲へ収める。
struct AdvancedSettings: Equatable {
    static let desktopKey = "Desktop.SnapOffset"
    static let characterKey = "Desktop.SnapOffsetChar"
    static let positionKey = "DontSaveWndPos"
    static let calendarKey = "calendar.notify.minutes"
    static let snapRange = 0...100
    static let minuteRange = 0...10_080
    static let readOnlyVolume = (try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true

    var desktop = 8
    var character = 5
    var dontSavePosition = false
    var minutes = 5

    static func load(from defaults: UserDefaults = .standard) -> Self {
        var value = Self()
        func integer(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> Int {
            guard let raw = defaults.string(forKey: key), let number = Int(raw) else { return fallback }
            return min(range.upperBound, max(range.lowerBound, number))
        }
        value.desktop = integer(desktopKey, value.desktop, snapRange)
        value.character = integer(characterKey, value.character, snapRange)
        value.minutes = integer(calendarKey, value.minutes, minuteRange)
        value.dontSavePosition = defaults.bool(forKey: positionKey)
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(min(Self.snapRange.upperBound, max(0, desktop)), forKey: Self.desktopKey)
        defaults.set(min(Self.snapRange.upperBound, max(0, character)), forKey: Self.characterKey)
        defaults.set(min(Self.minuteRange.upperBound, max(0, minutes)), forKey: Self.calendarKey)
        defaults.set(dontSavePosition, forKey: Self.positionKey)
    }

    static func rememberPositions(in defaults: UserDefaults, readOnly: Bool = readOnlyVolume) -> Bool {
        !readOnly && !defaults.bool(forKey: positionKey)
    }
}

struct AdvancedSettingsView: View {
    @State private var settings = AdvancedSettings()
    @State private var saved = AdvancedSettings()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("詳細設定").font(.title2)
                Text("キャラクターのドラッグ").font(.headline)
                distance("作業領域の端に吸い付く距離", key: AdvancedSettings.desktopKey,
                         value: $settings.desktop, range: AdvancedSettings.snapRange, unit: "px")
                distance("他のキャラクターに吸い付く距離", key: AdvancedSettings.characterKey,
                         value: $settings.character, range: AdvancedSettings.snapRange, unit: "px")
                Text("0 で吸着を無効にします。距離はディスプレイの表示倍率に合わせて調整されます。")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("ウインドウの位置を保存せず、毎回既定の位置で開く", isOn: $settings.dontSavePosition)
                Text(AdvancedSettings.positionKey).font(.caption).foregroundColor(.secondary)
                if AdvancedSettings.readOnlyVolume {
                    Text("読み取り専用のボリュームでは設定にかかわらず既定の位置で開きます。")
                        .font(.caption)
                }
                Divider()
                Text("カレンダー").font(.headline)
                distance("予定の開始をゴーストへ通知する時間", key: AdvancedSettings.calendarKey,
                         value: $settings.minutes, range: AdvancedSettings.minuteRange, unit: "分前")
                Text("0 で開始時に通知します。予定ごとに通知時間が指定されていれば、そちらを優先します。")
                    .font(.caption).foregroundColor(.secondary)
                HStack {
                    Button("設定を保存") {
                        settings.save()
                        saved = .load()
                        settings = saved
                    }.disabled(settings == saved)
                    Button("デフォルトに戻す") { settings = AdvancedSettings() }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            saved = .load()
            settings = saved
        }
    }

    private func distance(_ title: String, key: String, value: Binding<Int>,
                          range: ClosedRange<Int>, unit: String) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title)
                Text(key).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            TextField(title, text: Binding(
                get: { String(value.wrappedValue) },
                set: { text in
                    if text.isEmpty { value.wrappedValue = 0 }
                    else if let n = Int(text) { value.wrappedValue = min(range.upperBound, max(0, n)) }
                }
            ))
            .labelsHidden().multilineTextAlignment(.trailing).frame(width: 64)
            Stepper(unit, value: value, in: range).fixedSize()
        }
    }
}
