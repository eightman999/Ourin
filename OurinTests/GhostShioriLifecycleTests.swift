import Foundation
import Testing
@testable import Ourin

@Suite(.serialized, .eventBridgeIsolated)
struct GhostShioriLifecycleTests {
    @MainActor
    @Test
    func startupReportsSharedBalloonBeforeBootWithoutAChangeScript() async throws {
        let base = try TestGhostFixture.makeRoot("ourin-startup-balloon")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let root = base.appendingPathComponent("ghost/startup-balloon")
        let master = try writeFixture(in: root)
        let descriptor = master.appendingPathComponent("descript.txt")
        let text = try String(contentsOf: descriptor, encoding: .utf8)
        try (text + "default.balloon.path,StartupRadio\n").write(to: descriptor, atomically: true, encoding: .utf8)
        let shared = base.appendingPathComponent("balloon/StartupRadio")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try "charset,UTF-8\nname,Startup Radio\n".write(
            to: shared.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let manager = GhostManager(ghostURL: root)
        defer { manager.shutdown() }
        let boot = try await start(manager)
        #expect(manager.balloonConfig?.name == "Startup Radio")
        #expect(try trace(in: master) == [
            "load", "NOTIFY|OnInitialize|", "NOTIFY|OnNotifyBalloonInfo|Startup Radio", bootLine(boot)
        ])
    }

    @MainActor
    @Test
    func initializationTargetsOneRuntimeBeforeBootAndDistinguishesCacheFromReload() async throws {
        let root = try TestGhostFixture.makeRoot("ourin-shiori-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }
        let master = try writeFixture(in: root)
        let appDelegate = AppDelegate.resolve() ?? AppDelegate()
        let other = GhostManager(ghostURL: root.appendingPathComponent("other"))
        let bystander = InitializationObserver()
        let otherToken = EventBridge.shared.register(runtime: bystander, ghostManager: other)
        defer { EventBridge.shared.unregister(otherToken) }

        let first = GhostManager(ghostURL: root)
        let restored = GhostManager(ghostURL: root)
        let reloaded = GhostManager(ghostURL: root)
        defer {
            first.shutdown()
            restored.shutdown()
            reloaded.shutdown()
        }
        let context = first.makeShioriLoadContext(moduleName: "shiolink.dll", ghostRoot: master)
        defer { appDelegate.shioriRuntimeCache.take(context: context)?.unload() }

        let firstBoot = try await start(first)
        let firstRuntime = try #require(first.shioriRuntime)
        #expect(try trace(in: master) == ["load", "NOTIFY|OnInitialize|", bootLine(firstBoot)])

        let suspended = try #require(first.shutdown(preserveRuntimeForCache: true))
        appDelegate.shioriRuntimeCache.store(runtime: suspended.runtime, context: suspended.context)
        let cachedBoot = try await start(restored)
        #expect(restored.shioriRuntime === firstRuntime)
        let afterRestore = try trace(in: master)
        #expect(Array(afterRestore.suffix(3)) == ["NOTIFY|OnCacheSuspend|", "NOTIFY|OnCacheRestore|", bootLine(cachedBoot)])
        #expect(afterRestore.filter { $0 == "NOTIFY|OnInitialize|" }.count == 1)

        let old = try #require(restored.shutdown(preserveRuntimeForCache: true))
        appDelegate.shioriRuntimeCache.store(runtime: old.runtime, context: old.context)
        let reloadBoot = try await start(reloaded, request: .reload)
        #expect(reloaded.shioriRuntime !== firstRuntime)
        #expect(!firstRuntime.isLoaded)
        #expect(reloadBoot.eventID == "OnBoot")
        #expect(try Array(trace(in: master).dropFirst(afterRestore.count)) == [
            "NOTIFY|OnCacheSuspend|", "NOTIFY|OnDestroy|reload", "unload",
            "load", "NOTIFY|OnInitialize|reload", "GET|OnBoot|master"
        ])
        #expect(bystander.initializationCount == 0)
    }

    @MainActor
    @Test
    func scriptReloadReplacesAnActiveShioriAndDoesNotBootTheGhostAgain() throws {
        let root = try TestGhostFixture.makeRoot("ourin-shiori-script-reload")
        defer { try? FileManager.default.removeItem(at: root) }
        let master = try writeFixture(in: root)
        let manager = GhostManager(ghostURL: root)
        manager.ghostConfig = GhostConfiguration.load(from: master)
        defer { manager.shutdown() }

        manager.executeLoad(target: "shiori")
        let firstRuntime = try #require(manager.shioriRuntime)
        manager.executeReload(target: "shiori", params: [])
        #expect(manager.shioriRuntime !== firstRuntime)
        #expect(!firstRuntime.isLoaded)
        manager.executeUnload(target: "shiori")
        #expect(manager.shioriRuntime == nil)
        #expect(try trace(in: master) == [
            "load", "NOTIFY|OnInitialize|", "NOTIFY|OnDestroy|reload", "unload",
            "load", "NOTIFY|OnInitialize|reload", "NOTIFY|OnDestroy|", "unload"
        ])
    }

    @MainActor
    private func start(_ manager: GhostManager, request: GhostBootRequest? = nil) async throws -> GhostBootResult {
        var result: GhostBootResult?
        manager.start(bootRequest: request) { _, bootResult in result = bootResult }
        let deadline = ContinuousClock.now + .seconds(8)
        while result == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let completed = try #require(result)
        #expect(completed.succeeded)
        return completed
    }

    private func bootLine(_ boot: GhostBootResult) -> String {
        let reference = boot.eventID == "OnFirstBoot" ? String(UserDefaults.standard.integer(forKey: "OurinVanishCount")) : "master"
        return "GET|\(boot.eventID)|\(reference)"
    }

    private func trace(in master: URL) throws -> [String] {
        let content = try String(contentsOf: master.appendingPathComponent("lifecycle.trace"), encoding: .utf8)
        return content.split(separator: "\n").map(String.init)
    }

    private func writeFixture(in root: URL) throws -> URL {
        let master = root.appendingPathComponent("ghost/master", isDirectory: true)
        try FileManager.default.createDirectory(at: master, withIntermediateDirectories: true)
        try "charset,UTF-8\nname,SHIORI lifecycle fixture\nsakura.name,Fixture\nshiori,shiolink.dll\nshiori.cache,1\n"
            .write(to: master.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let shell = try TestGhostFixture.makeShell(in: root)
        try TestGhostFixture.writeSolidPNG(to: shell.appendingPathComponent("surface0.png"), width: 16, height: 16)
        let helper = master.appendingPathComponent("lifecycle-helper")
        let script = #"""
        #!/bin/zsh
        while IFS= read -r control; do
          control=${control%$'\r'}
          case "$control" in
            \*L:*) printf 'load\n' >> lifecycle.trace ;;
            \*U:) printf 'unload\n' >> lifecycle.trace; exit 0 ;;
            \*S:*)
              printf '%s\r\n' "$control"
              IFS= read -r request || exit 1
              method=${request%% *}
              id=''
              reference=''
              while IFS= read -r header; do
                header=${header%$'\r'}
                case "$header" in
                  '') break ;;
                  'ID: '*) id=${header#'ID: '} ;;
                  'Reference0: '*) reference=${header#'Reference0: '} ;;
                esac
              done
              case "$id" in
                OnNotifyBalloonInfo)
                  if [ "$reference" = 'Startup Radio' ]; then
                    printf '%s|%s|%s\n' "$method" "$id" "$reference" >> lifecycle.trace
                  fi ;;
                OnInitialize|OnDestroy|OnBoot|OnFirstBoot|OnCacheSuspend|OnCacheRestore)
                  printf '%s|%s|%s\n' "$method" "$id" "$reference" >> lifecycle.trace ;;
              esac
              case "$id" in
                OnInitialize) printf 'SHIORI/3.0 500 Internal Server Error\r\n\r\n' ;;
                OnBoot|OnFirstBoot) printf 'SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \\e\r\n\r\n' ;;
                *) printf 'SHIORI/3.0 204 No Content\r\n\r\n' ;;
              esac
              ;;
          esac
        done
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        try "[SHIOLINK]\nexecutable=./lifecycle-helper\n"
            .write(to: master.appendingPathComponent("SHIOLINK.ourin.ini"), atomically: true, encoding: .utf8)
        return master
    }

    private final class InitializationObserver: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        private(set) var initializationCount = 0

        func load(context: ShioriRuntimeLoadContext) -> Bool { true }

        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            if id == EventID.OnInitialize.rawValue { initializationCount += 1 }
            return .init(ok: true, status: 204)
        }

        func unload() { isLoaded = false }
    }
}
