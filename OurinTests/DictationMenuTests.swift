import AVFoundation
import Foundation
import Speech
import Testing
@testable import Ourin

@MainActor
struct DictationMenuTests {
    private func group(_ title: String = "Blue Shell(S)", names: [String] = ["Winter"]) -> OwnerDrawMenuItem {
        let children = names.map { OwnerDrawMenuItem(type: .button(action: "switch_shell:" + $0), caption: $0) }
        return OwnerDrawMenuItem(type: .submenu(items: children, action: nil), caption: title)
    }

    @Test func prefixedAndBareMenuWordsPreserveTitlesAndRequireFullMatch() {
        var menu = DictationMenu(items: [group()])
        #expect(menu.sections.first?.phrase == "メニュー Blue Shell")
        menu.recognize("お願い メニュー Blue Shell")
        #expect(menu.section == nil)
        menu.recognize("メニュー　b LuE sHE LL")
        #expect(menu.section == 0)
        #expect(menu.candidate == nil)
        menu.recognize("W I　NTER")
        #expect(menu.candidate == 0)
        #expect(menu.visibleRows.first?.action == "switch_shell:Winter")
        menu.recognize("キャンセル")
        #expect(menu.section == nil)
        menu.recognize("BLUEshell")
        #expect(menu.section == 0)
    }

    @Test func hiddenDisabledAndUnrelatedActionsNeverEnterTheMenu() {
        var hidden = group("Hidden")
        hidden.visible = false
        var disabled = group("Disabled")
        disabled.enabled = false
        var child = OwnerDrawMenuItem(type: .button(action: "switch_shell:bad"), caption: "Disabled child")
        child.enabled = false
        let unrelated = OwnerDrawMenuItem(type: .button(action: "menu_quit"), caption: "終了")
        let invalid = OwnerDrawMenuItem(type: .submenu(items: [child, unrelated], action: nil), caption: "Other")
        var menu = DictationMenu(items: [hidden, disabled, invalid, group("Two"), group("T WO")])
        #expect(menu.sections.count == 2)
        menu.recognize("メニュー TWO")
        #expect(menu.section == nil)
    }

    @Test func listedRowsArePageRelativeAndDoNotAcceptOffPageNames() {
        var menu = DictationMenu(items: [group("シェル", names: (1...12).map { "item\($0)" })])
        menu.recognize("メニューシェル")
        #expect(menu.pageCount == 2)
        menu.recognize("item11")
        #expect(menu.candidate == nil)
        menu.recognize("次へ")
        menu.recognize("2")
        #expect(menu.candidate == 11)
        menu.recognize("前へ")
        #expect(menu.page == 0)
        #expect(menu.candidate == nil)
    }

    @Test func recognitionRequiresAnOpenPaletteAndAvailableAuthorizedEngine() {
        #expect(!SpeechObserver.canRecognize(paletteVisible: false, authorization: .authorized, available: true))
        #expect(!SpeechObserver.canRecognize(paletteVisible: true, authorization: .notDetermined, available: true))
        #expect(!SpeechObserver.canRecognize(paletteVisible: true, authorization: .authorized, available: false))
        #expect(SpeechObserver.canRecognize(paletteVisible: true, authorization: .authorized, available: true))
    }

    @Test func programmaticCloseClearsNextLaunchEvenWithoutAWindow() throws {
        let suite = "Ourin.DictationTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let palette = DictationPalette(defaults: defaults)
        #expect(!palette.restoresOnLaunch)
        palette.rememberVisibility(true)
        #expect(DictationPalette(defaults: defaults).restoresOnLaunch)
        palette.showPalette(false)
        #expect(!DictationPalette(defaults: defaults).restoresOnLaunch)
    }

    @Test func speechRatePreservesSystemDefaultAndIncreasesWithSpeed() throws {
        #expect(SpeechRate.rate(for: 0) == nil)
        #expect(SpeechRate.rate(for: 1) == nil)
        #expect(SpeechRate.rate(for: .nan) == nil)
        let slow = try #require(SpeechRate.rate(for: 0.5))
        let fast = try #require(SpeechRate.rate(for: 2))
        #expect(slow >= AVSpeechUtteranceMinimumSpeechRate)
        #expect(slow < AVSpeechUtteranceDefaultSpeechRate)
        #expect(fast > AVSpeechUtteranceDefaultSpeechRate)
        #expect(fast <= AVSpeechUtteranceMaximumSpeechRate)
    }
}
