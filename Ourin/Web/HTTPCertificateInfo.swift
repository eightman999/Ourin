import Foundation
import Security

/// A display snapshot for OnExecuteHTTPSSLInfo and OnExecuteWebSocket_SSLInfo.
/// The transport owns validation. Do not evaluate the trust or change its policies here.
struct HTTPCertificateInfo {
    private let subject: String
    private let notBefore: String
    private let notAfter: String
    private let issuer: String
    private let commonNames: String

    init(trust: SecTrust) {
        let chain: [SecCertificate]
        if #available(macOS 12, *) {
            chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []
        } else {
            chain = (0..<SecTrustGetCertificateCount(trust)).compactMap { SecTrustGetCertificateAtIndex(trust, $0) }
        }
        self.init(chain: chain)
    }

    init(chain: [SecCertificate]) {
        commonNames = chain.compactMap { certificate -> String? in
            var value: CFString?
            guard SecCertificateCopyCommonName(certificate, &value) == errSecSuccess,
                  let value, CFStringGetLength(value) > 0 else { return nil }
            return Self.singleLine(value as String)
        }.joined(separator: ",")
        let keys = [kSecOIDX509V1SubjectName, kSecOIDX509V1IssuerName,
                    kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray
        let properties = chain.first.flatMap { SecCertificateCopyValues($0, keys, nil) as? [String: Any] }
        func value(_ key: CFString) -> Any? {
            (properties?[key as String] as? [String: Any])?[kSecPropertyKeyValue as String]
        }
        subject = Self.distinguishedName(value(kSecOIDX509V1SubjectName))
        issuer = Self.distinguishedName(value(kSecOIDX509V1IssuerName))
        notBefore = Self.timestamp(value(kSecOIDX509V1ValidityNotBefore))
        notAfter = Self.timestamp(value(kSecOIDX509V1ValidityNotAfter))
    }

    /// Exactly Reference3...9. Keep the empty slots on early verification failure.
    static func fields(certificate: HTTPCertificateInfo?, cipherSuite: UInt16?) -> [String] {
        let cipher = cipherSuite.flatMap { suites[$0] }
        return [cipher?.minimum ?? "", cipher?.name ?? "", certificate?.subject ?? "",
                certificate?.notBefore ?? "", certificate?.notAfter ?? "", certificate?.issuer ?? "",
                certificate?.commonNames ?? ""]
    }

    private static func timestamp(_ raw: Any?) -> String {
        let date: Date
        if let value = raw as? Date {
            date = value
        } else if let seconds = (raw as? NSNumber)?.doubleValue, seconds.isFinite {
            date = Date(timeIntervalSinceReferenceDate: seconds)
        } else {
            return ""
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
              let hour = parts.hour, let minute = parts.minute, let second = parts.second else { return "" }
        return [year, month, day, hour, minute, second].map(String.init).joined(separator: ",")
    }

    // Do not allow untrusted certificate text to introduce SHIORI header lines.
    private static func singleLine(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if scalar.value < 32 || scalar.value == 127 {
                result += String(format: "\\x%02X", scalar.value)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func distinguishedName(_ raw: Any?) -> String {
        guard let rows = raw as? [[String: Any]] else { return "" }
        // Preserve repeated attributes (e.g. OU) and certificate order. The
        // unlocalized property label is normally the attribute's numeric OID.
        return rows.compactMap { row -> String? in
            guard let label = row[kSecPropertyKeyLabel as String] as? String, !label.isEmpty,
                  let value = row[kSecPropertyKeyValue as String] as? String else { return nil }
            return "/" + (attributeNames[label] ?? singleLine(label)) + "=" + singleLine(value)
        }.joined()
    }

    private static let attributeNames = [
        "2.5.4.3": "CN", "2.5.4.4": "SN", "2.5.4.5": "serialNumber", "2.5.4.6": "C",
        "2.5.4.7": "L", "2.5.4.8": "ST", "2.5.4.9": "street", "2.5.4.10": "O",
        "2.5.4.11": "OU", "2.5.4.12": "title", "2.5.4.15": "businessCategory",
        "2.5.4.17": "postalCode", "2.5.4.42": "GN", "1.2.840.113549.1.9.1": "emailAddress",
        "0.9.2342.19200300.100.1.25": "DC", "0.9.2342.19200300.100.1.1": "UID",
        "Common Name": "CN", "Country": "C", "Locality": "L", "State/Province": "ST",
        "Organization": "O", "Organizational Unit": "OU"
    ]

    // Reference3 is the cipher's minimum protocol, not the negotiated version.
    // Use OpenSSL names for the pre-1.3 suites, not the longer IANA spellings.
    private static let suites: [UInt16: (minimum: String, name: String)] = [
        0x1301: ("TLSv1.3", "TLS_AES_128_GCM_SHA256"),
        0x1302: ("TLSv1.3", "TLS_AES_256_GCM_SHA384"),
        0x1303: ("TLSv1.3", "TLS_CHACHA20_POLY1305_SHA256"),
        0x1304: ("TLSv1.3", "TLS_AES_128_CCM_SHA256"),
        0x1305: ("TLSv1.3", "TLS_AES_128_CCM_8_SHA256"),
        0xC02B: ("TLSv1.2", "ECDHE-ECDSA-AES128-GCM-SHA256"),
        0xC02C: ("TLSv1.2", "ECDHE-ECDSA-AES256-GCM-SHA384"),
        0xC02F: ("TLSv1.2", "ECDHE-RSA-AES128-GCM-SHA256"),
        0xC030: ("TLSv1.2", "ECDHE-RSA-AES256-GCM-SHA384"),
        0xCCA8: ("TLSv1.2", "ECDHE-RSA-CHACHA20-POLY1305"),
        0xCCA9: ("TLSv1.2", "ECDHE-ECDSA-CHACHA20-POLY1305"),
        0xCCAA: ("TLSv1.2", "DHE-RSA-CHACHA20-POLY1305"),
        0x009C: ("TLSv1.2", "AES128-GCM-SHA256"),
        0x009D: ("TLSv1.2", "AES256-GCM-SHA384"),
        0x009E: ("TLSv1.2", "DHE-RSA-AES128-GCM-SHA256"),
        0x009F: ("TLSv1.2", "DHE-RSA-AES256-GCM-SHA384"),
        0xC023: ("TLSv1.2", "ECDHE-ECDSA-AES128-SHA256"),
        0xC024: ("TLSv1.2", "ECDHE-ECDSA-AES256-SHA384"),
        0xC027: ("TLSv1.2", "ECDHE-RSA-AES128-SHA256"),
        0xC028: ("TLSv1.2", "ECDHE-RSA-AES256-SHA384"),
        0x003C: ("TLSv1.2", "AES128-SHA256"),
        0x003D: ("TLSv1.2", "AES256-SHA256"),
        0x0067: ("TLSv1.2", "DHE-RSA-AES128-SHA256"),
        0x006B: ("TLSv1.2", "DHE-RSA-AES256-SHA256"),
        0xC009: ("TLSv1", "ECDHE-ECDSA-AES128-SHA"),
        0xC00A: ("TLSv1", "ECDHE-ECDSA-AES256-SHA"),
        0xC013: ("TLSv1", "ECDHE-RSA-AES128-SHA"),
        0xC014: ("TLSv1", "ECDHE-RSA-AES256-SHA"),
        0x002F: ("SSLv3", "AES128-SHA"),
        0x0035: ("SSLv3", "AES256-SHA"),
        0x0033: ("SSLv3", "DHE-RSA-AES128-SHA"),
        0x0039: ("SSLv3", "DHE-RSA-AES256-SHA")
    ]
}
