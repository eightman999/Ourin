import Foundation
import Testing
@testable import Ourin

@Suite(.serialized)
struct AosoraEngineTests {
    private static var repository: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static var module: URL {
        ProcessInfo.processInfo.environment["OURIN_AOSORA_ENGINE"]
            .map { URL(fileURLWithPath: $0) }
            ?? repository.appendingPathComponent("build/engines/aosora/libaosora.dylib")
    }

    private func makeGhost(in root: URL) throws -> URL {
        let dictionary = root.appendingPathComponent("ghost/master/蒼空")
        try FileManager.default.createDirectory(at: dictionary, withIntermediateDirectories: true)
        let example = Self.repository.appendingPathComponent("engines/aosora/example")
        for file in ["ghost.asproj", "main.as", "root-init.as"] {
            try FileManager.default.copyItem(at: example.appendingPathComponent(file), to: dictionary.appendingPathComponent(file))
        }
        return dictionary
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: module.path),
                   "Build real Aosora first: python3 engines/aosora/build.py"), arguments: [false, true])
    func realInterpreterLifecycleAndSaveAcrossReload(isolated: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Ourin-Aosora-\(UUID().uuidString)")
        let dictionary = try makeGhost(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        for pass in 0..<2 {
            let loader = try #require(ShioriLoader(moduleURL: Self.module,
                xpcServiceName: isolated ? "jp.ourin.shiori" : nil, loadDirectory: dictionary))
            defer { loader.unload() }
            func request(_ id: String, ref: String? = nil, method: String = "GET") throws -> ShioriRuntimeResponse {
                let wire = ShioriWireCodec.makeRequest(method: method, id: id,
                    headers: ["SecurityLevel": "local"], refs: ref.map { [$0] } ?? [])
                let answer = try #require(loader.request(wire))
                return try #require(ShioriWireCodec.parseResponse(answer))
            }
            #expect(try request("OnBoot").value == #"\0蒼空・桜鈴起動\e"#)
            let initialization = try request("OnRootInitialized")
            #expect(initialization.value == "root initialized")
            #expect(initialization.headers?["ErrorLevel"] == nil)
            #expect(try request("OnEcho", ref: "表ソ・桜鈴😀").value == "表ソ・桜鈴😀")
            #expect(try request("OnUnknown", method: "NOTIFY").status == 204)
            #expect(loader.request("POST SHIORI/3.0\r\n\r\n")?.contains("400 Bad Request") == true)
            if pass == 0 {
                #expect(try request("OnSet", ref: "保存した蒼空😀").value == "saved")
            } else {
                #expect(try request("OnRead").value == "保存した蒼空😀")
            }
            #expect(try request("OnClose").value == #"蒼空終了\-"#)
            loader.unload()
            #expect(loader.request("GET SHIORI/3.0\r\n\r\n") == nil)
            #expect(FileManager.default.fileExists(atPath: dictionary.appendingPathComponent("savedata.asv").path))
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: module.path),
                   "Build real Aosora first: python3 engines/aosora/build.py"))
    func productionFactoryKeepsNestedWindowsDescriptor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Ourin-Aosora-Factory-\(UUID().uuidString)")
        let dictionary = try makeGhost(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = dictionary.appendingPathComponent("libaosora.dylib")
        try FileManager.default.copyItem(at: Self.module, to: local)
        try FileManager.default.copyItem(at: Self.module.appendingPathExtension("plist"), to: local.appendingPathExtension("plist"))
        let context = ShioriRuntimeLoadContext(ghostURL: root, ghostRoot: root.appendingPathComponent("ghost/master"),
                                              moduleName: "蒼空\\aosora.dll")
        let runtime = try #require(ShioriRuntimeFactory.makeRuntime(context: context))
        defer { runtime.unload() }
        #expect(runtime.kind == .native)
        #expect(runtime.load(context: context))
        #expect(runtime.request(method: "GET", id: "OnEcho", refs: ["Factory・日本語😀"], timeout: 5)?.value == "Factory・日本語😀")
    }
}
