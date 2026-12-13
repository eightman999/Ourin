import Foundation

/// URLSession callbacks don't coincide with either characters or event boundaries.
final class HTTPStreamDecoder {
    private let encoding: String.Encoding
    private var format: String?
    private var pending = Data()
    private var previousCR = false
    private var fields: [String] = []
    private var fieldBytes = 0
    private var oversize = false
    private let limit = 128 * 1024

    init(encoding: String.Encoding, format: String?) {
        self.encoding = encoding
        self.format = format
    }

    func consume(_ data: Data, mimeType: String?) -> [String] {
        if format == nil {
            switch mimeType?.lowercased() {
            case "text/event-stream": format = "sse"
            case "application/x-ndjson", "application/jsonl", "application/ndjson": format = "text"
            default: format = "raw"
            }
        }
        guard format == "sse" || format == "text" else { return rawChunk(data) }

        var result = [String]()
        for byte in data {
            if byte == 10 && previousCR { previousCR = false; continue }
            previousCR = byte == 13
            if byte == 10 || byte == 13 {
                if let value = line() { result.append(value) }
            } else if pending.count < limit {
                pending.append(byte)
            } else {
                oversize = true
            }
        }
        return result
    }

    func finish() -> [String] {
        guard !pending.isEmpty, format != "sse", !oversize else { return [] }
        defer { pending.removeAll() }
        return [decode(pending)]
    }

    private func decode(_ bytes: Data) -> String {
        String(data: bytes, encoding: encoding) ?? String(decoding: bytes, as: UTF8.self)
    }

    private func line() -> String? {
        defer { pending.removeAll(keepingCapacity: true) }
        guard format == "sse" else {
            defer { oversize = false }
            return pending.isEmpty || oversize ? nil : decode(pending)
        }
        if pending.isEmpty {
            defer { fields.removeAll(); fieldBytes = 0; oversize = false }
            return fields.isEmpty || oversize ? nil : fields.joined(separator: "\n")
        }
        let text = decode(pending)
        guard text == "data" || text.hasPrefix("data:") else { return nil }
        fieldBytes += pending.count
        if fieldBytes > limit { oversize = true; return nil }
        fields.append(String(text.dropFirst(text.hasPrefix("data: ") ? 6 : 5)))
        return nil
    }

    private func rawChunk(_ data: Data) -> [String] {
        pending.append(data)
        // Hold a trailing CR for a possible CRLF in the following packet, and
        // at most three bytes for a partial UTF-8/Shift_JIS/EUC-JP character.
        let skip = pending.last == 13 ? 1 : 0
        for count in skip...min(3 + skip, pending.count) {
            if let text = String(data: pending.dropLast(count), encoding: encoding) {
                pending = Data(pending.suffix(count))
                return text.isEmpty ? [] : [text]
            }
        }
        let text = decode(pending)
        pending.removeAll()
        return [text]
    }
}
