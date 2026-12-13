import Foundation
import Testing
@testable import Ourin

@Suite(.serialized, .eventBridgeIsolated)
@MainActor
struct PluginBridgeIntegrationTests {

    @Test
    func directBundlesKeepDistinctIDsAndRediscoveryDoesNotDuplicate() throws {
        let base = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinDirectPlugins")
        OurinPaths.testBaseOverride = base
        let registry = PluginRegistry()
        defer {
            registry.unloadAll()
            OurinPaths.testBaseOverride = nil
            try? FileManager.default.removeItem(at: base)
        }
        let pluginRoot = try OurinPaths.subdirectory("plugin")
        for kind in [PluginFixtureKind.utf8Echo, .target] {
            let fixture = try PluginFixtureBuilder.build(kind, inPluginRoot: pluginRoot)
            try FileManager.default.moveItem(at: fixture.bundleURL,
                to: pluginRoot.appendingPathComponent(fixture.bundleURL.lastPathComponent))
            try FileManager.default.removeItem(at: fixture.packageURL)
        }
        for _ in 0..<2 {
            registry.discoverAndLoad()
            for id in [PluginFixtureKind.utf8Echo.pluginID, PluginFixtureKind.target.pluginID] {
                #expect(registry.compatibilityEntries.filter { $0.id == id && $0.canDispatchRequests }.count == 1)
            }
        }
    }

    @Test
    func failedNativeLoadRemainsMetadataOnlyAndNeverDispatches() throws {
        let base = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinFailedPlugin")
        OurinPaths.testBaseOverride = base
        let registry = PluginRegistry()
        defer {
            registry.unloadAll()
            OurinPaths.testBaseOverride = nil
            try? FileManager.default.removeItem(at: base)
        }
        let fixture = try PluginFixtureBuilder.build(.target, inPluginRoot: try OurinPaths.subdirectory("plugin"))
        let source = base.appendingPathComponent("fail-load.c")
        try """
        #include <stdlib.h>
        #include <stddef.h>
        int load(char *owned, size_t n) { free(owned); return 0; }
        const unsigned char *request(const unsigned char *p, size_t n, size_t *out) { abort(); }
        void unload(void) { abort(); }
        """.write(to: source, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-dynamiclib", source.path, "-o",
            fixture.bundleURL.appendingPathComponent("Contents/MacOS/\(PluginFixtureKind.target.bundleName)").path]
        try compiler.run(); compiler.waitUntilExit()
        #expect(compiler.terminationStatus == 0)
        registry.discoverAndLoad()
        let entry = try #require(registry.compatibilityEntries.first { $0.id == PluginFixtureKind.target.pluginID })
        #expect(!entry.canDispatchRequests)
        #expect(entry.executionState == .metadataOnly)
        #expect(!registry.metas.values.contains { $0.id == entry.id })
        #expect(registry.dispatchGet(id: "OnAnything").isEmpty)
    }
    @Test @MainActor
    func dispatcherReportsMissingPluginTarget() {
        let dispatcher = PluginEventDispatcher(registry: PluginRegistry())
        defer { dispatcher.stop() }

        var failures: [String] = []
        dispatcher.onFailure = { _, notifyOnly, reason, plugin, event, references in
            failures.append("\(notifyOnly ? "notify" : "raise")|\(reason)|\(plugin)|\(event)|\(references.joined(separator: ","))")
        }

        dispatcher.dispatch(
            pluginSpec: "missing-dispatcher-plugin",
            event: "OnDispatcherRaiseTest",
            references: ["alpha"],
            notifyOnly: false
        )
        dispatcher.dispatchNotifyPlugin(
            pluginSpec: "missing-dispatcher-notify-plugin",
            event: "OnDispatcherNotifyTest",
            references: ["beta"]
        )

        #expect(failures == [
            "raise|notfound|missing-dispatcher-plugin|OnDispatcherRaiseTest|alpha",
            "notify|notfound|missing-dispatcher-notify-plugin|OnDispatcherNotifyTest|beta"
        ])
    }

    @Test @MainActor
    func dispatcherReportsPluginStatusFailure() async throws {
        let base = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinPluginBridgeFailure")
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = nil
            try? FileManager.default.removeItem(at: base)
        }

        let pluginRoot = try OurinPaths.subdirectory("plugin")
        _ = try PluginFixtureBuilder.build(.target, inPluginRoot: pluginRoot)

        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }
        let dispatcher = PluginEventDispatcher(registry: registry)
        defer { dispatcher.stop() }

        var failures: [(reason: String, plugin: String)] = []
        dispatcher.onFailure = { _, _, reason, plugin, _, _ in
            failures.append((reason, plugin))
        }
        dispatcher.dispatch(
            pluginSpec: "fixture-target",
            event: "OnUnknownFixtureEvent",
            references: ["alpha"],
            notifyOnly: false
        )

        for _ in 0..<20 where failures.isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(failures.count == 1)
        #expect(failures.first?.reason == "501")
        #expect(failures.first?.plugin == "fixture-target")
    }

    @Test
    func failedLoadsRemainMetadataOnlyForBothNativeABIs() throws {
        let fixture = try PluginFixtureBuilder.build(.utf8Echo)
        defer { fixture.cleanup() }
        let root = fixture.packageURL.deletingLastPathComponent()
        let dir = root.appendingPathComponent("refused")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "charset,UTF-8\nname,Refused\nid,fixture-refused\nfilename,main.dll\n"
            .write(to: dir.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let source = dir.appendingPathComponent("refused.c")
        try """
        #include <stdio.h>
        #include <stdlib.h>
        static char *marker;
        static void write_marker(const char *event) {
            FILE *file = fopen(marker, "a");
            if (file) { fputs(event, file); fclose(file); }
        }
        int loadu(char *directory, long length) {
            if (asprintf(&marker, "%sloadu.called", directory) > 0) write_marker("loadu");
            free(directory);
            return 0;
        }
        void *request(void *input, long *length) { write_marker("request"); return NULL; }
        void unload(void) { write_marker("unload"); }
        """.write(to: source, atomically: true, encoding: .utf8)
        try PluginFixtureBuilder.runClang(sourceURL: source, outputURL: dir.appendingPathComponent("main.dylib"))
        let target = try PluginFixtureBuilder.build(.target, inPluginRoot: root)
        let executable = target.bundleURL.appendingPathComponent("Contents/MacOS/\(PluginFixtureKind.target.bundleName)")
        try PluginFixtureBuilder.runClang(sourceURL: source, outputURL: executable)

        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        registry.discoverAndLoad(in: [root])
        #expect(registry.plugins.map(\.convention) == [.ourin])
        #expect(registry.metas.values.map(\.id) == [PluginFixtureKind.utf8Echo.pluginID])
        let inactive = registry.compatibilityEntries.filter { !$0.canDispatchRequests }
        #expect(Set(inactive.map(\.id)) == ["fixture-refused", PluginFixtureKind.target.pluginID])
        #expect(inactive.allSatisfy { $0.executionState == .metadataOnly })
        registry.dispatchNotify(id: "OnSecondChange")
        registry.unloadAll()
        for folder in [dir, target.packageURL] {
            let calls = try String(contentsOf: folder.appendingPathComponent("loadu.called"), encoding: .utf8)
            #expect(calls == "loadu")
        }
    }

    @Test
    func reloadFinishesInFlightRequestsBeforeReplacingTimersAndQueues() async throws {
        try await verifyPluginStop(.reload)
    }

    @Test
    func quitFlushesTheLastExitBeforeReplying() async throws {
        try await verifyPluginStop(.quit)
    }

    @Test
    func quitDuringReloadWaitsForUnloadAndSuppressesReplacement() async throws {
        try await verifyPluginStop(.quitDuringReload)
    }

    private enum StopTestCase { case reload, quit, quitDuringReload }

    private func verifyPluginStop(_ action: StopTestCase) async throws {
        let base = try TestGhostFixture.makeRoot("ourin-plugin-reload")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let source = base.appendingPathComponent("reload.c")
        try """
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        static char events[4096], resume[4096];
        static void record(const char *value) {
            FILE *out = fopen(events, "a");
            if (out) { fputs(value, out); fclose(out); }
        }
        int load(char *dir, long length) {
            snprintf(events, sizeof(events), "%sevents", dir);
            snprintf(resume, sizeof(resume), "%sresume", dir);
            free(dir);
            record("load ");
            return 1;
        }
        void *request(char *input, long *length) {
            if (strstr(input, "ID: version\\r\\n")) record("version ");
            if (strstr(input, "ID: installedplugin\\r\\n")) record("catalog ");
            if (strstr(input, "ID: OnSecondChange\\r\\n")) record("timer ");
            if (strstr(input, "ID: OnProbe\\r\\n")) record("probe ");
            if (strstr(input, "ID: OnGhostExit\\r\\n")) record("exit ");
            if (strstr(input, "ID: OnHold\\r\\n")) {
                record("started ");
                for (int n = 0; n < 300 && access(resume, F_OK); n++) usleep(10000);
                record("finished ");
            }
            free(input);
            char *reply = strdup("PLUGIN/2.0 204 No Content\\r\\nCharset: UTF-8\\r\\n\\r\\n");
            *length = (long)strlen(reply);
            return reply;
        }
        void unload(void) { record("unload "); }
        """.write(to: source, atomically: true, encoding: .utf8)
        func install(_ name: String) throws -> URL {
            let dir = base.appendingPathComponent(name + "/sample")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "charset,UTF-8\nname,\(name)\nid,fixture-reload\nfilename,main.dll\nsecondchangeinterval,1\n"
                .write(to: dir.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
            try PluginFixtureBuilder.runClang(sourceURL: source, outputURL: dir.appendingPathComponent("main.dylib"))
            return dir
        }
        func events(_ dir: URL) -> String {
            (try? String(contentsOf: dir.appendingPathComponent("events"), encoding: .utf8)) ?? ""
        }
        func waitUntil(_ matches: () -> Bool) async throws {
            for _ in 0..<250 where !matches() { try await Task.sleep(nanoseconds: 20_000_000) }
            try #require(matches())
        }
        let first = try install("old")
        let next = try install("new")
        let delegate = AppDelegate.resolve() ?? AppDelegate()
        let previousRegistry = delegate.pluginRegistry
        let previousDispatcher = delegate.pluginDispatcher
        let registry = PluginRegistry()
        registry.discoverAndLoad(in: [first.deletingLastPathComponent()])
        let old = PluginEventDispatcher(registry: registry)
        delegate.pluginRegistry = registry
        delegate.pluginDispatcher = old
        let properties = PropertyManager.shared
        properties.invalidatePluginList()
        defer {
            let current = delegate.pluginRegistry
            delegate.pluginDispatcher?.stop { current?.unloadAll() }
            delegate.pluginRegistry = previousRegistry
            delegate.pluginDispatcher = previousDispatcher
            properties.invalidatePluginList()
        }
        let oldUUID = try #require(properties.get("pluginlist(fixture-reload).uuid"))
        #expect(properties.get("pluginlist(\(oldUUID)).name") == "old")
        old.onArbitraryEvent(id: "OnHold", refs: [])
        try await waitUntil { events(first).contains("started ") }
        old.onArbitraryEvent(id: "OnProbe", refs: [])
        if action != .quit { delegate.reloadPlugins(in: [next.deletingLastPathComponent()]) }
        if action != .reload {
            old.onGhostExit(windows: [], ghostName: "test", shellName: "master", ghostID: "1", path: base.path)
            var replies = [String]()
            delegate.stopPluginsForTermination { replies.append(events(first)) }
            delegate.stopPluginsForTermination { replies.append("duplicate") }
            old.onArbitraryEvent(id: "OnProbe", refs: [])
            #expect(replies.isEmpty)
            #expect(!events(first).contains("unload "))
            try Data().write(to: first.appendingPathComponent("resume"))
            try await waitUntil { !replies.isEmpty }
            let expected = action == .quit ? "load version started finished probe exit unload " : "load version started finished unload "
            #expect(replies == [expected])
            #expect(events(first) == expected)
            #expect(events(next).isEmpty)
            #expect(delegate.pluginRegistry == nil)
            #expect(delegate.pluginDispatcher == nil)
            return
        }
        #expect(!events(first).contains("unload "))
        #expect(events(next).isEmpty)
        try Data().write(to: first.appendingPathComponent("resume"))
        try await waitUntil { delegate.pluginDispatcher != nil && delegate.pluginDispatcher !== old }
        let newUUID = try #require(properties.get("pluginlist(fixture-reload).uuid"))
        #expect(newUUID != oldUUID)
        #expect(properties.get("pluginlist(\(oldUUID)).name") == nil)
        #expect(properties.get("pluginlist(\(newUUID)).name") == "new")
        delegate.pluginDispatcher?.onArbitraryEvent(id: "OnProbe", refs: [])
        try await waitUntil { events(next).contains("timer ") }
        #expect(events(first) == "load version started finished unload ")
        #expect(events(next).hasPrefix("load version catalog probe timer "))
    }

    @Test
    func legacyOtherGhostTalkDeliversOnlySubscribedSixFieldNotifications() throws {
        let base = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinPluginTalk")
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = previous
            try? FileManager.default.removeItem(at: base)
        }
        let pluginRoot = try OurinPaths.subdirectory("plugin")
        let fixture = try PluginFixtureBuilder.build(.utf8Echo, inPluginRoot: pluginRoot)
        for dir in [fixture.packageURL, fixture.bundleURL.appendingPathComponent("Contents/Resources")] {
            let url = dir.appendingPathComponent("descript.txt")
            let descriptor = try String(contentsOf: url, encoding: .utf8)
            try (descriptor + "\notherghosttalk,after\n").write(to: url, atomically: true, encoding: .utf8)
        }
        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }
        let plugin = try #require(registry.plugins.first)
        let script = #"\0hello\e"#
        registry.dispatchOnOtherGhostTalk(script: script, ghostName: "Guest", baseName: "Sakura", phase: .before)
        #expect(try plugin.get(id: "OnReadTalkReceipt").value == "none")
        registry.dispatchOnOtherGhostTalk(script: script, ghostName: "Guest")
        #expect(try plugin.get(id: "OnReadTalkReceipt").value == "brief")
        registry.dispatchOnOtherGhostTalk(script: script, ghostName: "Guest", baseName: "Sakura",
                                          reasons: "communicate", eventID: "OnCommunicate", references: ["a", "", "b"])
        #expect(try plugin.get(id: "OnReadTalkReceipt").value == "full")
    }

    private final class TalkRuntime: GhostShioriRuntime {
        let kind: ShioriRuntimeKind = .native
        var isLoaded = true
        var resourceManager: ResourceManager?
        var inputCount = 0
        func load(context: ShioriRuntimeLoadContext) -> Bool { true }
        func unload() { isLoaded = false }
        func request(method: String, id: String, headers: [String: String], refs: [String],
                     timeout: TimeInterval) -> ShioriRuntimeResponse? {
            switch id {
            case "OnCommunicate": return .init(ok: true, status: 200, value: #"\![]"#)
            case "OnUserInput", "OnCustomInput":
                inputCount += 1
                return .init(ok: true, status: 200, value: "private response")
            default: return .init(ok: true, status: 204)
            }
        }
    }

    @Test(arguments: ["before", "after"])
    func ghostPlaybackRetainsTalkSourceAndSuppressesPrivateDialogs(phase: String) async throws {
        let fixture = try PluginFixtureBuilder.build(.utf8Echo)
        defer { fixture.cleanup() }
        let previous = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = fixture.rootURL
        defer { OurinPaths.testBaseOverride = previous }
        for dir in [fixture.packageURL, fixture.bundleURL.appendingPathComponent("Contents/Resources")] {
            let url = dir.appendingPathComponent("descript.txt")
            let descriptor = try String(contentsOf: url, encoding: .utf8)
            try (descriptor + "\notherghosttalk,\(phase)\nsecondchangeinterval,0\n")
                .write(to: url, atomically: true, encoding: .utf8)
        }
        let registry = PluginRegistry()
        registry.discoverAndLoad(in: [fixture.packageURL.deletingLastPathComponent()])
        defer { registry.unloadAll() }
        let plugin = try #require(registry.plugins.first)
        let delegate = AppDelegate.resolve() ?? AppDelegate()
        let previousDispatcher = delegate.pluginDispatcher
        let dispatcher = PluginEventDispatcher(registry: registry)
        delegate.pluginDispatcher = dispatcher
        defer {
            delegate.pluginDispatcher = previousDispatcher
            dispatcher.stop()
        }
        let runtime = TalkRuntime()
        let ghost = GhostManager(ghostURL: fixture.rootURL)
        ghost.ghostConfig = GhostConfiguration(name: "Guest", sakuraName: "Sakura", keroName: "Kero")
        ghost.shioriRuntime = runtime
        ghost.eventToken = EventBridge.shared.register(runtime: runtime, ghostManager: ghost)
        defer { _ = ghost.shutdown() }
        ghost.runScript(#"\0hello\x"#, translationContext: .init(eventID: "OnTalk", references: ["a", "", "b"]))
        #expect(ghost.requestDialogEvent(eventID: "OnCommunicate",
                                         references: GhostManager.communicateBoxReferences(sentence: "test")))
        ghost.emitUserInput(id: "field", value: "sample", isPrivateInput: true)
        ghost.emitUserInput(id: "OnCustomInput", value: "sample", isPrivateInput: true)
        #expect(runtime.inputCount == 2)
        let sstp = ScriptTranslationContext(reasons: ["sstp-send", "remote", "fine"], eventID: "OnRemote",
                                            references: ["line1\r\nReference6: line2"], isSSTP: true,
                                            securityLevel: "external")
        _ = EventBridge.shared.playTranslatedScriptOnGhostsResolving(ghostName: "Guest", notify: true,
                                                                     translationContext: sstp) { _ in "reply" }
        var history = ""
        for _ in 0..<200 {
            history = try plugin.get(id: "OnReadTalkHistory").value ?? ""
            if !ghost.hasPendingScriptPlayback && history.contains("OnRemote") { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let first = #"local|Guest|Sakura||OnTalk|\0hello\x|a"# + "\u{1}\u{1}b"
        let signal = #"local|Guest|Sakura|communicate|OnCommunicate|\![]|user"# + "\u{1}test"
        let last = "external|Guest|Sakura|remote,sstp-send|OnRemote|reply|line1 Reference6: line2"
        let stopped = first.replacingOccurrences(of: "||", with: "|break|")
        let expected = phase == "before" ? [first, signal, last] : [signal, stopped, last]
        #expect(history.components(separatedBy: ";") == expected)
    }

    @Test
    func utf8EchoFixtureRoundTripsThroughNativePlugin() throws {
        let fixture = try PluginFixtureBuilder.build(.utf8Echo)
        defer { fixture.cleanup() }

        let plugin = try Plugin(url: fixture.bundleURL)
        let value = "桜鈴 UTF-8 echo"
        let response = try plugin.get(id: "OnUTF8Echo", references: ["Reference0": value])

        #expect(response.statusCode == 200)
        #expect(response.charset == "UTF-8")
        #expect(response.value == value)
        #expect(response.otherHeaders["X-Fixture"] == "utf8_echo")
    }

    @Test
    func shiftJISEchoFixtureUsesDeclaredRequestAndResponseBytes() throws {
        let fixture = try PluginFixtureBuilder.build(.shiftJISEcho)
        defer { fixture.cleanup() }

        let plugin = try Plugin(url: fixture.bundleURL)
        let value = "桜鈴 Shift_JIS echo"
        let request = PluginRequest(
            method: .get,
            id: "OnShiftJISEcho",
            charset: "Shift_JIS",
            references: ["Reference0": value]
        )
        let wire = PluginProtocolBuilder.buildRequest(request)
        let requestData = PluginWireCodec.encodeRequest(wire, charset: request.charset)
        let expectedValueBytes = EncodingAdapter.encode(value, charset: "Shift_JIS")

        #expect(requestData.range(of: expectedValueBytes) != nil)
        #expect(String(data: requestData, encoding: .utf8) == nil)

        let responseData = try #require(plugin.send(requestData))
        #expect(responseData.range(of: expectedValueBytes) != nil)
        #expect(PluginWireCodec.responseCharset(in: responseData, default: "UTF-8") == "Shift_JIS")

        let responseText = try #require(PluginWireCodec.decodeResponse(responseData, requestCharset: "UTF-8"))
        let response = try PluginProtocolParser.parseResponse(responseText)
        #expect(response.statusCode == 200)
        #expect(response.charset == "Shift_JIS")
        #expect(response.value == value)
        #expect(response.otherHeaders["X-Fixture"] == "shift_jis_echo")
    }

    @Test
    func eventAndScriptFallbackFixtureProducesTransportAction() throws {
        let fixture = try PluginFixtureBuilder.build(.eventScriptFallback)
        defer { fixture.cleanup() }

        let plugin = try Plugin(url: fixture.bundleURL)
        let response = try plugin.get(id: "OnFallback")
        let action = try #require(OurinPluginEventBridge.transportAction(from: response, notifyOnly: false))

        #expect(action.eventName == "OnFixtureFallback")
        #expect(action.references["Reference0"] == "fixture-reference")
        #expect(action.script == "\\0fixture fallback\\e")
        #expect(action.scriptOptions == Set(["nobreak"]))

        var fallbackScript: String?
        let fallbackHandled = OurinPluginEventBridge.deliver(
            action,
            runScript: { fallbackScript = $0.script },
            emitEvent: { _ in false }
        )
        #expect(fallbackHandled == true)
        #expect(fallbackScript == "\\0fixture fallback\\e")

        var scriptRanAfterEvent = false
        let eventHandled = OurinPluginEventBridge.deliver(
            action,
            runScript: { _ in scriptRanAfterEvent = true },
            emitEvent: { _ in true }
        )
        #expect(eventHandled == true)
        #expect(scriptRanAfterEvent == false)
    }

    @Test
    func targetFixtureKeepsRawTargetForGhostResolution() throws {
        let fixture = try PluginFixtureBuilder.build(.target)
        defer { fixture.cleanup() }

        let plugin = try Plugin(url: fixture.bundleURL)
        let response = try plugin.get(id: "OnTarget")
        let action = try #require(OurinPluginEventBridge.transportAction(from: response, notifyOnly: false))
        let target = try #require(action.target)

        var targetConfig = GhostConfiguration(name: "Target Ghost", sakuraName: "Sakura", keroName: "Kero")
        targetConfig.id = "target-id"
        let targetGhost = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-target-ghost"))
        targetGhost.ghostConfig = targetConfig

        var otherConfig = GhostConfiguration(name: "Other Ghost", sakuraName: "Sakura", keroName: "Kero")
        otherConfig.id = "other-id"
        let otherGhost = GhostManager(ghostURL: URL(fileURLWithPath: "/tmp/ourin-other-ghost"))
        otherGhost.ghostConfig = otherConfig

        #expect(response.target == "Target Ghost")
        #expect(targetGhost.matchesPluginTarget(target))
        #expect(otherGhost.matchesPluginTarget(target) == false)
    }

    @Test
    func uuidDeliveryUsesOneLoadedPluginAndResolvesAgainAfterReload() throws {
        let fixture = try PluginFixtureBuilder.build(.property)
        defer { fixture.cleanup() }
        let root = fixture.packageURL.deletingLastPathComponent()
        let second = try PluginFixtureBuilder.build(.target, inPluginRoot: root)
        for item in [fixture, second] {
            let url = item.packageURL.appendingPathComponent("descript.txt")
            let descriptor = try String(contentsOf: url, encoding: .utf8)
            try (descriptor + "\nuuid_base,CaseSensitive\n").write(to: url, atomically: true, encoding: .utf8)
        }
        let registry = PluginRegistry()
        defer { registry.unloadAll() }
        let bridge = OurinPluginEventBridge(registry: registry, runScript: { _ in }, emitEvent: { _ in false })
        registry.discoverAndLoad(in: [root])
        let entries = registry.compatibilityEntries
        let uuid = try #require(entries.first?.uuid)
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.uuid == uuid && $0.uuidBase == "CaseSensitive" })
        func ids(_ spec: String) -> [String] {
            bridge.resolveTargets(spec: spec).compactMap { registry.metas[$0]?.id }
        }
        #expect(ids(uuid) == [PluginFixtureKind.property.pluginID])
        #expect(ids(uuid.lowercased()).isEmpty)
        let registeredPath = try #require(entries.first { $0.id == PluginFixtureKind.target.pluginID }?.packagePath)
        #expect(URL(fileURLWithPath: registeredPath).resolvingSymlinksInPath().path == second.packageURL.resolvingSymlinksInPath().path)
        #expect(ids(registeredPath) == [PluginFixtureKind.target.pluginID])
        #expect(ids(second.packageURL.path) == [PluginFixtureKind.target.pluginID])
        NarRegistry.shared.recordInstallation([.init(identifier: "plugin", name: "Target Fixture", path: second.packageURL.path)])
        #expect(ids("lastinstalled") == [PluginFixtureKind.target.pluginID])
        var failures: [String] = []
        bridge.dispatch(pluginSpec: uuid, event: "property.get", references: ["missing"], notifyOnly: false) {
            failures.append("\($0)|\($1)")
        }
        bridge.dispatchNotify(pluginSpec: uuid, event: "property.get", references: ["missing"]) {
            failures.append("\($0)|\($1)")
        }
        #expect(failures == ["404|fixture-property", "404|fixture-property"])

        registry.unloadAll()
        #expect(ids(uuid).isEmpty)
        #expect(ids("lastinstalled").isEmpty)
        let url = second.packageURL.appendingPathComponent("descript.txt")
        let descriptor = try String(contentsOf: url, encoding: .utf8)
        try descriptor.replacingOccurrences(of: "name,Target Fixture", with: "name,\(uuid)")
            .write(to: url, atomically: true, encoding: .utf8)
        registry.discoverAndLoad(in: [root])
        #expect(ids(uuid) == [PluginFixtureKind.target.pluginID])
    }

    @Test
    func onlySuccessfulHostMenuSelectionsEnterPluginHistory() async throws {
        let root = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinMenuHistory")
        let dir = root.appendingPathComponent("sample")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "charset,UTF-8\nname,Menu\nid,fixture-menu\nfilename,main.dll\nsecondchangeinterval,0\n"
            .write(to: dir.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        let source = dir.appendingPathComponent("menu.c")
        try #"""
        #include <stdlib.h>
        #include <string.h>
        void *request(char *input, long *length) {
            const char *status = strstr(input, "Reference5: fail\r\n") ? "500 Error" :
                                 strstr(input, "Reference5: empty\r\n") ? "204 No Content" : "200 OK";
            free(input);
            char *reply = malloc(128);
            strcpy(reply, "PLUGIN/2.0 ");
            strcat(reply, status);
            strcat(reply, "\r\nCharset: UTF-8\r\n\r\n");
            *length = (long)strlen(reply);
            return reply;
        }
        """#.write(to: source, atomically: true, encoding: .utf8)
        try PluginFixtureBuilder.runClang(sourceURL: source, outputURL: dir.appendingPathComponent("main.dylib"))
        let registry = PluginRegistry()
        registry.discoverAndLoad(in: [root])
        defer { registry.unloadAll() }
        let uuid = try #require(registry.compatibilityEntries.first?.uuid)
        let dispatcher = PluginEventDispatcher(registry: registry)
        defer { dispatcher.stop() }
        let history = PropertyManager()
        var recorded: [String] = []
        dispatcher.onMenuUse = { entry in
            recorded.append(entry.id)
            history.recordPluginUse(entry)
        }
        dispatcher.dispatch(pluginSpec: uuid, event: "OnMenuExec", references: [], notifyOnly: false)
        dispatcher.dispatchNotifyPlugin(pluginSpec: uuid, event: "OnMenuExec", references: [])
        for item in ["fail", "empty", "ok"] {
            dispatcher.onMenuExec(menuItemID: item, targetPluginID: "fixture-menu", windows: [],
                                  ghostName: "Caller", shellName: "master", ghostID: "1", path: root.path)
        }
        // The final, deliberately failing request is a barrier on the same plugin queue.
        var complete = false
        dispatcher.onFailure = { _, _, reason, _, event, _ in
            DispatchQueue.main.async { complete = event == "OnBarrier" && reason == "500" }
        }
        dispatcher.dispatch(pluginSpec: uuid, event: "OnBarrier", references: ["", "", "", "", "", "fail"], notifyOnly: false)
        for _ in 0..<100 where !complete { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(complete)
        #expect(recorded == ["fixture-menu", "fixture-menu"])
        #expect(history.get("history.plugin.count") == "1")
        #expect(history.get("history.plugin.index(0).id") == "fixture-menu")
    }

    @Test
    func propertyFixtureIsReachableThroughDispatcherGetAndSet() throws {
        let base = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinPluginBridgeProperty")
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = nil
            try? FileManager.default.removeItem(at: base)
        }

        let pluginRoot = try OurinPaths.subdirectory("plugin")
        _ = try PluginFixtureBuilder.build(.property, inPluginRoot: pluginRoot)

        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }

        let meta = try #require(registry.allMetas.first)
        #expect(registry.plugins.count == 1)
        #expect(meta.id == PluginFixtureKind.property.pluginID)
        #expect(meta.isNative == true)
        #expect(registry.compatibilityEntries.first?.canDispatchRequests == true)

        let dispatcher = PluginEventDispatcher(registry: registry)
        defer { dispatcher.stop() }

        #expect(dispatcher.propertyGet(pluginID: "missing", name: meta.name, path: "/missing", key: "fixture.value") == nil)
        #expect(dispatcher.propertyGet(pluginID: meta.id, name: "", path: "", key: "fixture.value") == "initial-value")
        #expect(dispatcher.propertySet(pluginID: meta.id, name: "", path: "", key: "fixture.value", value: "updated-value"))
        #expect(dispatcher.propertyGet(pluginID: meta.id, name: "", path: "", key: "fixture.value") == "updated-value")
        #expect(dispatcher.propertyGet(pluginID: meta.id, name: "", path: "", key: "missing.value") == nil)
    }

    @Test
    func legacyMetadataOnlyFixtureIsEnumeratedButNotDispatchable() throws {
        let base = PluginFixtureBuilder.temporaryBaseURL(prefix: "OurinPluginBridgeLegacy")
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = nil
            try? FileManager.default.removeItem(at: base)
        }

        let pluginRoot = try OurinPaths.subdirectory("plugin")
        try PluginFixtureBuilder.copyLegacyMetadataFixture(to: pluginRoot)

        let registry = PluginRegistry()
        registry.discoverAndLoad()
        defer { registry.unloadAll() }

        #expect(registry.plugins.isEmpty)
        #expect(registry.legacyMetas.count == 1)
        #expect(registry.dispatchGet(id: "version").isEmpty)

        let entry = try #require(registry.compatibilityEntries.first)
        #expect(entry.id == "fixture-legacy-metadata-only")
        #expect(entry.name == "Fixture Legacy Metadata")
        #expect(entry.filename == "legacy_fixture.dll")
        #expect(entry.native == false)
        #expect(entry.executionState == .metadataOnly)
        #expect(entry.canDispatchRequests == false)
        #expect(entry.localizedMessages["english"]?["menu.title"] == "Legacy Metadata Fixture")
        #expect(entry.localizedMessages["japanese"]?["menu.title"] == "レガシーメタデータfixture")

        let dispatcher = PluginEventDispatcher(registry: registry)
        defer { dispatcher.stop() }
        #expect(dispatcher.propertyGet(pluginID: entry.id, name: "", path: "", key: "fixture.value") == nil)
        #expect(dispatcher.propertySet(pluginID: entry.id, name: "", path: "", key: "fixture.value", value: "x") == false)
    }
}

private struct BuiltPluginFixture {
    let rootURL: URL
    let packageURL: URL
    let bundleURL: URL

    func cleanup() {
        try? FileManager.default.removeItem(at: rootURL)
    }
}

private enum PluginFixtureKind: String {
    case utf8Echo = "utf8_echo"
    case shiftJISEcho = "shift_jis_echo"
    case eventScriptFallback = "event_script_fallback"
    case target
    case property

    var sourceURL: URL {
        PluginFixtureBuilder.fixtureRootURL
            .appendingPathComponent(rawValue, isDirectory: true)
            .appendingPathComponent("plugin.c")
    }

    var bundleName: String {
        switch self {
        case .utf8Echo: return "UTF8EchoFixture"
        case .shiftJISEcho: return "ShiftJISEchoFixture"
        case .eventScriptFallback: return "EventScriptFallbackFixture"
        case .target: return "TargetFixture"
        case .property: return "PropertyFixture"
        }
    }

    var displayName: String {
        switch self {
        case .utf8Echo: return "UTF-8 Echo Fixture"
        case .shiftJISEcho: return "Shift_JIS Echo Fixture"
        case .eventScriptFallback: return "Event Script Fallback Fixture"
        case .target: return "Target Fixture"
        case .property: return "Property Fixture"
        }
    }

    var pluginID: String {
        "fixture-\(rawValue.replacingOccurrences(of: "_", with: "-"))"
    }

    var charset: String {
        switch self {
        case .shiftJISEcho: return "Shift_JIS"
        default: return "UTF-8"
        }
    }

    var bundleIdentifier: String {
        "furin-lab.OurinTests.PluginFixture.\(rawValue.replacingOccurrences(of: "_", with: "-"))"
    }
}

private enum PluginFixtureBuilder {
    static var fixtureRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/plugin", isDirectory: true)
    }

    static func temporaryBaseURL(prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    static func build(_ kind: PluginFixtureKind) throws -> BuiltPluginFixture {
        let root = temporaryBaseURL(prefix: "OurinPluginBridgeFixture")
        let pluginRoot = root.appendingPathComponent("plugin", isDirectory: true)
        return try build(kind, inPluginRoot: pluginRoot, cleanupRoot: root)
    }

    @discardableResult
    static func build(_ kind: PluginFixtureKind, inPluginRoot pluginRoot: URL) throws -> BuiltPluginFixture {
        try build(kind, inPluginRoot: pluginRoot, cleanupRoot: pluginRoot.deletingLastPathComponent())
    }

    private static func build(
        _ kind: PluginFixtureKind,
        inPluginRoot pluginRoot: URL,
        cleanupRoot: URL
    ) throws -> BuiltPluginFixture {
        let fm = FileManager.default
        let packageURL = pluginRoot.appendingPathComponent(kind.rawValue, isDirectory: true)
        let bundleURL = packageURL.appendingPathComponent("\(kind.bundleName).plugin", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        let executableURL = macOSURL.appendingPathComponent(kind.bundleName)

        try fm.createDirectory(at: macOSURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        try writeInfoPlist(for: kind, to: contentsURL.appendingPathComponent("Info.plist"))

        let descriptor = descriptorText(for: kind)
        try descriptor.write(to: packageURL.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        try descriptor.write(to: resourcesURL.appendingPathComponent("descript.txt"), atomically: true, encoding: .utf8)
        try installText(for: kind).write(to: packageURL.appendingPathComponent("install.txt"), atomically: true, encoding: .utf8)

        try runClang(sourceURL: kind.sourceURL, outputURL: executableURL)
        return BuiltPluginFixture(rootURL: cleanupRoot, packageURL: packageURL, bundleURL: bundleURL)
    }

    static func copyLegacyMetadataFixture(to pluginRoot: URL) throws {
        let fm = FileManager.default
        let sourceURL = fixtureRootURL.appendingPathComponent("legacy_metadata_only", isDirectory: true)
        let destinationURL = pluginRoot.appendingPathComponent("legacy_metadata_only", isDirectory: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        let files = [
            ("legacy_descript.txt", "descript.txt"),
            ("legacy_message.english.txt", "message.english.txt"),
            ("legacy_message.japanese.txt", "message.japanese.txt")
        ]
        for (sourceName, destinationName) in files {
            try fm.copyItem(
                at: sourceURL.appendingPathComponent(sourceName),
                to: destinationURL.appendingPathComponent(destinationName)
            )
        }
    }

    private static func descriptorText(for kind: PluginFixtureKind) -> String {
        """
        Charset,\(kind.charset)
        name,\(kind.displayName)
        craftman,Ourin Test
        filename,\(kind.bundleName).plugin
        id,\(kind.pluginID)
        homeurl,https://example.invalid/ourin-fixture
        """
    }

    private static func installText(for kind: PluginFixtureKind) -> String {
        """
        charset,UTF-8
        type,plugin
        directory,\(kind.rawValue)
        """
    }

    private static func writeInfoPlist(for kind: PluginFixtureKind, to url: URL) throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleName</key>
          <string>\(kind.bundleName)</string>
          <key>CFBundleIdentifier</key>
          <string>\(kind.bundleIdentifier)</string>
          <key>CFBundleVersion</key>
          <string>1.0</string>
          <key>CFBundleShortVersionString</key>
          <string>1.0</string>
          <key>CFBundlePackageType</key>
          <string>BNDL</string>
          <key>CFBundleExecutable</key>
          <string>\(kind.bundleName)</string>
          <key>LSMinimumSystemVersion</key>
          <string>10.15</string>
        </dict>
        </plist>
        """
        try plist.write(to: url, atomically: true, encoding: .utf8)
    }

    static func runClang(sourceURL: URL, outputURL: URL) throws {
        let clangTemporaryURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent("clang-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: clangTemporaryURL, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        process.arguments = [
            "-DOURIN_PLUGIN_FIXTURE_BUILD=1",
            "-std=c11",
            "-fvisibility=default",
            outputURL.pathExtension == "dylib" ? "-dynamiclib" : "-bundle",
            sourceURL.path,
            "-o",
            outputURL.path
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["TMPDIR"] = clangTemporaryURL.path
        process.environment = environment

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()

        let stdout = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "PluginBridgeIntegrationTests",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "clang failed for \(sourceURL.path)\nstdout:\n\(stdout)\nstderr:\n\(stderr)"
                ]
            )
        }
    }
}
