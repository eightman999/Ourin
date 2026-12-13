import Foundation
import Testing
@testable import Ourin

struct SaoriLoaderTests {
    @Test func onlyAnEmptyAyasaoriVersionCharsetSelectsTheWindowsCodePage() throws {
        func charset(_ fields: String) throws -> String? {
            let response = try SaoriProtocol.parseResponse("SAORI/1.0 200 OK\r\n\(fields)\r\n\r\n")
            return SaoriLoader.windowsVersionCharset(response)
        }
        #expect(try charset("Sender: AYASAORI\r\nCharset: ") == "Shift_JIS")
        #expect(try charset("charset: \r\nsender: Ayasaori") == "Shift_JIS")
        #expect(try charset("Sender: AYASAORI\r\nCharset: UTF-8") == "UTF-8")
        #expect(try charset("Sender: AYASAORI") == nil)
        #expect(try charset("Sender: SAORI\r\nCharset: ") == nil)
        #expect(try charset("Sender: AYASAORI\r\nCharset: Binary") == nil)
    }

    @Test
    func loadsAndRequestsUsingStandardPosixSaoriABI() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let moduleURL = repositoryRoot.appendingPathComponent("satori_core/build/external_saori.dylib")
        try #require(FileManager.default.fileExists(atPath: moduleURL.path))

        let loader = try SaoriLoader(url: moduleURL)
        defer { loader.unload() }

        let version = try loader.send(
            "GET Version SAORI/1.0\r\nCharset: UTF-8\r\n\r\n"
        )
        let versionResponse = try SaoriProtocol.parseResponse(version)
        #expect(versionResponse.statusCode == 200)

        let response = try loader.send(
            "EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\nArgument0: ping\r\n\r\n"
        )
        let parsed = try SaoriProtocol.parseResponse(response)
        #expect(parsed.statusCode == 200)
        #expect(parsed.headerValue("Result") == "external-saori-ok")
        #expect(parsed.headerValue("Value0") == "fixture-value")
    }
}
