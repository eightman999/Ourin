import Foundation
import Security
import Testing
@testable import Ourin

struct HTTPCertificateInfoTests {
    @Test func missingAndUnknownValuesDoNotShiftReferences() {
        let empty = [String](repeating: "", count: 7)
        #expect(HTTPCertificateInfo.fields(certificate: nil, cipherSuite: nil) == empty)
        #expect(HTTPCertificateInfo.fields(certificate: .init(chain: []), cipherSuite: 0xffff) == empty)
    }

    @Test func cipherMinimumAndOpenSSLNamesAreIndependentOfTheTrust() {
        for (code, version, name) in [
            (UInt16(0x1302), "TLSv1.3", "TLS_AES_256_GCM_SHA384"),
            (0xc02c, "TLSv1.2", "ECDHE-ECDSA-AES256-GCM-SHA384"),
            (0xcca8, "TLSv1.2", "ECDHE-RSA-CHACHA20-POLY1305"),
            (0xc013, "TLSv1", "ECDHE-RSA-AES128-SHA")
        ] {
            let fields = HTTPCertificateInfo.fields(certificate: nil, cipherSuite: code)
            #expect(fields == [version, name, "", "", "", "", ""])
        }
    }

    @Test func localCertificateNameValidityAndChainAreAvailableWithoutACipher() throws {
        // The public CA bundle is read as PEM data. Never import certificates,
        // touch the user's keychain or perform a network trust evaluation.
        let bundle = try String(contentsOfFile: "/etc/ssl/cert.pem", encoding: .utf8)
        let certificates = bundle.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst()
        var root: SecCertificate?
        var other: (SecCertificate, String)?
        for pem in certificates {
            guard let end = pem.range(of: "-----END CERTIFICATE-----"),
                  let data = Data(base64Encoded: String(pem[..<end.lowerBound]), options: .ignoreUnknownCharacters),
                  let certificate = SecCertificateCreateWithData(nil, data as CFData) else { continue }
            var commonName: CFString?
            guard SecCertificateCopyCommonName(certificate, &commonName) == errSecSuccess, let commonName else { continue }
            let name = commonName as String
            if name == "ISRG Root X1" { root = certificate }
            else if other == nil { other = (certificate, name) }
            if root != nil, other != nil { break }
        }
        let leaf = try #require(root)
        let next = try #require(other)
        let snapshot = HTTPCertificateInfo(chain: [leaf, next.0])
        let fields = HTTPCertificateInfo.fields(certificate: snapshot, cipherSuite: nil)
        let dn = "/C=US/O=Internet Security Research Group/CN=ISRG Root X1"
        #expect(fields == ["", "", dn, localTime(year: 2015), localTime(year: 2035), dn, "ISRG Root X1," + next.1])
    }

    private func localTime(year: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy,M,d,H,m,s"
        let date = ISO8601DateFormatter().date(from: "\(year)-06-04T11:04:38Z")!
        return formatter.string(from: date)
    }
}
