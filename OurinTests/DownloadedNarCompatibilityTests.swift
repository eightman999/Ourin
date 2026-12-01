import CryptoKit
import Foundation
import Testing
@testable import Ourin

struct DownloadedNarCompatibilityTests {
    private struct UpstreamArchive: Sendable {
        let path: String
        let module: String
    }

    private static let fixtureDirectory = ProcessInfo.processInfo.environment["OURIN_DOWNLOADED_NAR_DIR"]
    private static let upstreamArchives: [UpstreamArchive] = [
        ("OURIN_PASTA_NAR", "pasta.dll"),
        ("OURIN_MINATO_ZIP", "minato.dll"),
        ("OURIN_EMILY4_OFFICIAL_NAR", "yaya.dll"),
        ("OURIN_NISHIKI_NAR", "tkytk_shiori\\tkytk.dll"),
    ].compactMap { key, module in
        guard let path = ProcessInfo.processInfo.environment[key], !path.isEmpty else { return nil }
        return UpstreamArchive(path: path, module: module)
    }

    @Test(.enabled(if: !upstreamArchives.isEmpty, "Provide the author NAR or ZIP as a local fixture"),
          arguments: upstreamArchives)
    private func upstreamGhostArchiveInstallsWithItsOriginalModuleName(fixture: UpstreamArchive) throws {
        let archive = URL(fileURLWithPath: fixture.path)
        try verifyGhostInstall(archive, digest: Self.digest(archive), expectedModule: fixture.module)
    }

    @Test(.enabled(if: fixtureDirectory?.isEmpty == false,
                   "Set TEST_RUNNER_OURIN_DOWNLOADED_NAR_DIR to the local ghost NAR fixture directory"))
    func downloadedGhostArchivesInstallWithTheirBundledBalloons() throws {
        let directory = URL(fileURLWithPath: try #require(Self.fixtureDirectory), isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory,
                                                               includingPropertiesForKeys: [.isRegularFileKey])
        let archives = try files.filter { url in
            guard url.pathExtension.lowercased() == "nar" else { return false }
            return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(!archives.isEmpty)

        var verified: Set<SHA256.Digest> = []
        for archive in archives {
            let digest = try Self.digest(archive)
            guard verified.insert(digest).inserted else { continue }
            try verifyGhostInstall(archive, digest: digest)
        }
        print("NAR install verification: \(verified.count) unique archives from \(archives.count) files")
    }

    private func verifyGhostInstall(_ archive: URL, digest: SHA256.Digest, expectedModule: String? = nil) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("Ourin-DownloadedNar-\(UUID())", isDirectory: true)
        let originalBase = OurinPaths.testBaseOverride
        OurinPaths.testBaseOverride = base
        defer {
            OurinPaths.testBaseOverride = originalBase
            try? fm.removeItem(at: base)
        }

        let installer = NarInstaller()
        let manifest = try installer.inspectManifest(fromNar: archive)
        // The fixture exercises only ghost and balloon file installation. It never starts a runtime.
        try #require(manifest.type.lowercased() == "ghost", "\(archive.lastPathComponent)")
        try #require(manifest.attachedComponents.allSatisfy { $0.type == "balloon" }, "\(archive.lastPathComponent)")
        #expect(!fm.fileExists(atPath: base.path))

        let result = try installer.installWithResult(fromNar: archive)
        let ghost = base.appendingPathComponent("ghost", isDirectory: true)
            .appendingPathComponent(manifest.directory, isDirectory: true)
        #expect(result.target.resolvingSymlinksInPath() == ghost.resolvingSymlinksInPath())
        #expect(result.manifest.name == manifest.name)
        let master = ghost.appendingPathComponent("ghost/master", isDirectory: true)
        let configuration = try #require(GhostConfiguration.load(from: master))
        if let expectedModule {
            #expect(configuration.shiori == expectedModule)
            #expect(ShioriRuntimeFactory.moduleName(for: configuration) == expectedModule)
            if expectedModule.contains("\\") {
                let relativePath = configuration.shiori.replacingOccurrences(of: "\\", with: "/")
                #expect(UkagakaModuleABI.resolveCaseInsensitive(relativePath, in: master) != nil)
            }
        }
        if ShioriRuntimeFactory.kind(for: configuration.shiori) == .yaya {
            let settings = try Data(contentsOf: master.appendingPathComponent("yaya.txt"))
            let text = try #require(TextEncodingDetector.decode(settings))
            var collector = DicCollector()
            collectDicEntries(content: text, baseURL: master, sourceName: "yaya.txt", collector: &collector, visited: [])
            try #require(!collector.entries.isEmpty)
            let missing = collector.entries.map(\.path).filter { file in
                !fm.fileExists(atPath: master.appendingPathComponent(file).path)
            }
            #expect(missing.isEmpty, "\(archive.lastPathComponent): missing dictionaries \(missing)")
            print("NAR YAYA load plan: \(archive.lastPathComponent), \(collector.entries.count) dictionaries")
        }
        for component in manifest.attachedComponents {
            let balloon = base.appendingPathComponent("balloon", isDirectory: true)
                .appendingPathComponent(component.directory, isDirectory: true)
            #expect(fm.fileExists(atPath: balloon.appendingPathComponent("descript.txt").path))
            #expect(result.objects.contains { $0.identifier == "balloon" && $0.name == component.directory })
        }
        #expect(try Self.digest(archive) == digest)
        print("NAR installed in a temporary directory: \(archive.lastPathComponent), \(manifest.attachedComponents.count) bundled balloons")
    }

    private static func digest(_ archive: URL) throws -> SHA256.Digest {
        SHA256.hash(data: try Data(contentsOf: archive, options: .mappedIfSafe))
    }
}
