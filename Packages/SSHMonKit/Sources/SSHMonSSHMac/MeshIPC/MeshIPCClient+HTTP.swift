#if os(macOS)
import Foundation
import SSHMonCore

extension MeshIPCClient {
    static func parseHTTPResponse(_ raw: Data) throws -> (statusCode: Int, headers: [String: String], body: Data) {
        let separator = Data("\r\n\r\n".utf8)
        guard let sepRange = raw.range(of: separator) else {
            throw MeshIPCError.malformedHTTPResponse
        }
        let headerText = String(decoding: raw[..<sepRange.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw MeshIPCError.malformedHTTPResponse
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/1."),
              let statusCode = Int(statusParts[1]) else {
            throw MeshIPCError.malformedHTTPResponse
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let bodySlice = Data(raw[sepRange.upperBound...])
        let decodedBody: Data
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            decodedBody = try decodeChunked(bodySlice)
        } else if let contentLength = headers["content-length"].flatMap(Int.init), contentLength >= 0 {
            guard bodySlice.count >= contentLength else {
                throw MeshIPCError.malformedHTTPResponse
            }
            decodedBody = Data(bodySlice.prefix(contentLength))
        } else {
            decodedBody = bodySlice
        }
        return (statusCode, headers, decodedBody)
    }

    private static func decodeChunked(_ data: Data) throws -> Data {
        let crlf = Data("\r\n".utf8)
        var cursor = data.startIndex
        let end = data.endIndex
        var output = Data()

        while cursor < end {
            guard let lineEnd = data.range(of: crlf, options: [], in: cursor..<end) else {
                throw MeshIPCError.malformedHTTPResponse
            }
            let sizeLine = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                throw MeshIPCError.malformedHTTPResponse
            }
            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                break
            }
            guard data.distance(from: cursor, to: end) >= chunkSize + 2 else {
                throw MeshIPCError.malformedHTTPResponse
            }
            let chunkEnd = data.index(cursor, offsetBy: chunkSize)
            if output.count + chunkSize > maximumResponseBytes {
                throw MeshIPCError.responseTooLarge
            }
            output.append(data[cursor..<chunkEnd])
            guard data[chunkEnd..<data.index(chunkEnd, offsetBy: 2)] == crlf else {
                throw MeshIPCError.malformedHTTPResponse
            }
            cursor = data.index(chunkEnd, offsetBy: 2)
        }
        return output
    }
}
#endif
