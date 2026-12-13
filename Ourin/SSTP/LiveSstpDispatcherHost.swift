import AppKit
import Foundation

/// SstpDispatcherHost の実運用実装。AppDelegate / GhostManager の具体 UI API を扱う。
///
/// ステートレスな値型であり、呼び出し時に NSApp.delegate から実ゴーストを動的に解決する。
/// そのため初期化やAppDelegate側への配線は不要で、不変な `live` 1つを使い回す。
struct LiveSstpDispatcherHost: SstpDispatcherHost {
    /// 既定の実運用インスタンス（不変・ステートレス）。
    static let live = LiveSstpDispatcherHost()

    func apply(_ effect: SstpUIEffect) {
        // 現行挙動（DispatchQueue.main.async で UI スレッドへ委譲）を維持する。
        // effect は Sendable なのでメインスレッドへ安全にキャプチャできる。
        DispatchQueue.main.async {
            LiveSstpDispatcherHost.applyOnMain(effect)
        }
    }

    func notify(_ event: EventID, refs: [String: String], sessionID: String?) {
        guard let sessionID else {
            EventBridge.shared.notify(event, refs: refs)
            return
        }
        let send = {
            guard let manager = AppDelegate.resolve()?.ghostManagerForShioriRequest(
                headers: [SstpGhostTarget.sessionHeader: sessionID]
            ) else { return }
            _ = EventBridge.shared.notify(event, refs: refs, to: manager)
        }
        if Thread.isMainThread { send() } else { DispatchQueue.main.sync(execute: send) }
    }

    func collectFmoRecords() -> [FmoGhostRecord] {
        // The caller may be an SSTP worker. Resolve both the SwiftUI delegate
        // and the live window state on the main thread.
        let snapshot = { AppDelegate.resolve()?.collectFmoRecords() ?? [] }
        return Thread.isMainThread ? snapshot() : DispatchQueue.main.sync(execute: snapshot)
    }

    func collectCollisionList(params: [String]) -> String {
        collectCollisionList(params: params, requestHeaders: [:])
    }

    func collectCollisionList(params: [String], requestHeaders: [String: String]) -> String {
        let snapshot = {
            AppDelegate.resolve()?.ghostManagerForShioriRequest(headers: requestHeaders)?
                .collectCollisionNames(params: params) ?? ""
        }
        return Thread.isMainThread ? snapshot() : DispatchQueue.main.sync(execute: snapshot)
    }

    /// メインスレッド上で実行される効果適用の本体。
    /// DispatchQueue.main.async 経由で呼ばれることを前提とする（非 @MainActor 関数）。
    private static func applyOnMain(_ effect: SstpUIEffect) {
        guard let appDelegate = AppDelegate.resolve() else { return }
        guard let gm = appDelegate.ghostManagerForShioriRequest(headers: effect.requestHeaders) else { return }
        switch effect.kind {
        case .updateSurface(let id):
            gm.updateSurface(id: id)
        case .switchBalloon(let name):
            _ = gm.switchBalloon(named: name, scope: gm.currentScope, raiseEvent: true)
        case .balloonOffset(let x, let y, let isRelative):
            gm.handleBalloonOffset(x: x, y: y, isRelative: isRelative)
        case .setTaskTrayIcon(let filename, let text):
            gm.setTaskTrayIcon(filename: filename, text: text)
        case .dumpSurface(let params):
            gm.executeDumpSurface(params: params)
        case .moveWindowAsync(let scope, let x, let y, let time, let method, let ignoreSticky):
            gm.moveWindowAsync(scope: scope, x: x, y: y, time: time, method: method, ignoreStickyWindow: ignoreSticky)
        case .moveAsyncCommand(let args):
            gm.executeMoveCommand(args: args, async: true)
        case .setTrayBalloon(let options):
            gm.setTrayBalloon(options: options)
        case .callGhost(let name, let options):
            gm.callGhost(named: name, options: options)
        case .openURL(let url):
            gm.openURL(url)
        case .ssfExec(let path, let options):
            gm.executeSSF(path: path, options: options)
        case .taskListExec(let options):
            gm.executeTaskList(options: options)
        case .compressArchive(let params):
            gm.executeCompressArchive(params: params)
        case .extractArchive(let params):
            gm.executeExtractArchive(params: params)
        case .fineInput(let eventID, let initialText):
            gm.showInputBoxDialog(id: eventID, timeoutMs: nil, initialText: initialText)
        case .forceActivate:
            gm.forceActivateWindows()
        }
    }
}
