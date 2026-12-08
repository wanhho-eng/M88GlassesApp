import Foundation
import Network
import ImageIO
import Security

enum M88PhotoError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

// Photo requests must stay on cellular even while the glasses' Wi-Fi is active.
enum M88CellularGemini {
    private static let host = "generativelanguage.googleapis.com"
    private static let responseLimit = 2 * 1024 * 1024
    private static let lineBreak = Data([13, 10])
    private static let headerEnd = Data([13, 10, 13, 10])

    static func request(_ request: URLRequest) async throws -> (Int, Data) {
        guard let url = request.url, url.scheme == "https", url.host == host,
              request.httpMethod == "POST", let body = request.httpBody,
              let key = request.value(forHTTPHeaderField: "x-goog-api-key"),
              !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw M88PhotoError.message("Gemini 요청 설정이나 API 키 형식이 올바르지 않습니다.")
        }
        let path = url.path
        guard path.hasPrefix("/v1beta/models/"), path.hasSuffix(":generateContent"),
              path.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw M88PhotoError.message("Gemini 요청 주소가 올바르지 않습니다.")
        }
        // TLS uses the platform trust checks for the Google hostname.
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredInterfaceType = .cellular
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 443, using: parameters)
        let queue = DispatchQueue(label: "M88.gemini.cellular")
        let once = M88Once<(Int, Data)>()
        let headers = [
            "POST \(path) HTTP/1.1",
            "Host: \(host)",
            "Content-Type: application/json",
            "Accept-Encoding: identity",
            "Connection: close",
            "Content-Length: \(body.count)",
            "x-goog-api-key: \(key)"
        ].joined(separator: "\r\n") + "\r\n\r\n"
        let payload = Data(headers.utf8) + body

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
                once.arm(seconds: 45) {
                    once.finish(.failure(M88PhotoError.message("셀룰러 연결이나 Gemini 응답을 기다리는 시간이 지났습니다. M88 앱의 셀룰러 데이터가 켜져 있는지 확인해 주세요.")))
                    connection.cancel()
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.stateUpdateHandler = nil
                        connection.send(content: payload, completion: .contentProcessed { error in
                            if let error {
                                once.finish(.failure(error))
                                connection.cancel()
                            } else {
                                receive(connection, buffer: Data(), once: once)
                            }
                        })
                    case .failed(let error):
                        once.finish(.failure(error))
                        connection.cancel()
                    case .cancelled:
                        once.finish(.failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }, onCancel: {
            once.finish(.failure(CancellationError()))
            connection.cancel()
        })
    }

    private static func receive(_ connection: NWConnection, buffer: Data, once: M88Once<(Int, Data)>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, complete, error in
            do {
                var bytes = buffer
                if let data { bytes.append(data) }
                guard bytes.count <= responseLimit else { throw badResponse }
                if let result = try parseResponse(bytes, complete: complete) {
                    once.finish(.success(result))
                } else if let error {
                    throw error
                } else {
                    receive(connection, buffer: bytes, once: once)
                    return
                }
            } catch {
                once.finish(.failure(error))
            }
            connection.cancel()
        }
    }

    private static var badResponse: M88PhotoError { .message("셀룰러에서 받은 Gemini 응답이 불완전합니다.") }

    static func parseResponse(_ bytes: Data, complete: Bool) throws -> (Int, Data)? {
        guard let separator = bytes.range(of: headerEnd) else {
            if complete || bytes.count > 32768 { throw badResponse }
            return nil
        }
        guard separator.lowerBound <= 32768,
              let header = String(data: bytes[..<separator.lowerBound], encoding: .utf8) else { throw badResponse }
        let lines = header.components(separatedBy: "\r\n")
        let statusLine = lines.first?.split(separator: " ") ?? []
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."),
              let status = Int(statusLine[1]), (200...599).contains(status) else { throw badResponse }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw badResponse }
            fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let encoding = fields["content-encoding"], encoding.lowercased() != "identity" {
            throw badResponse
        }
        let body = Data(bytes[separator.upperBound...])
        if let encoding = fields["transfer-encoding"] {
            guard encoding.lowercased() == "chunked" else { throw badResponse }
            if let decoded = try decodeChunks(body) { return (status, decoded) }
        } else if let value = fields["content-length"] {
            guard let length = Int(value), (0...responseLimit).contains(length) else { throw badResponse }
            if body.count >= length { return (status, Data(body.prefix(length))) }
        } else if complete {
            return (status, body)
        }
        if complete { throw badResponse }
        return nil
    }

    private static func decodeChunks(_ bytes: Data) throws -> Data? {
        var cursor = bytes.startIndex
        var result = Data()
        while let line = bytes.range(of: lineBreak, in: cursor..<bytes.endIndex) {
            guard line.lowerBound - cursor < 1024,
                  let raw = String(data: bytes[cursor..<line.lowerBound], encoding: .ascii),
                  let size = Int(raw.prefix(while: { $0 != ";" }), radix: 16),
                  (0...(responseLimit - result.count)).contains(size) else { throw badResponse }
            cursor = line.upperBound
            guard bytes.endIndex - cursor >= size + 2 else { return nil }
            let end = cursor + size
            if size == 0 {
                if bytes[end..<(end + 2)].elementsEqual(lineBreak)
                    || bytes.range(of: headerEnd, in: end..<bytes.endIndex) != nil { return result }
                return nil
            }
            guard bytes[end..<(end + 2)].elementsEqual(lineBreak) else { throw badResponse }
            result.append(contentsOf: bytes[cursor..<end])
            cursor = end + 2
        }
        return nil
    }
}

// Each operation completes exactly once, including cancellation before its callback is installed.
private final class M88Once<Value> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var timer: DispatchWorkItem?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let result = result {
            lock.unlock()
            continuation.resume(with: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func arm(seconds: Double, action: @escaping () -> Void) {
        let item = DispatchWorkItem(block: action)
        lock.lock()
        if result != nil { lock.unlock(); return }
        timer = item
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        timer?.cancel()
        timer = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private final class M88Socket {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "M88.photo.socket")

    init(host: String, port: UInt16, wifiOnly: Bool) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else {
            throw M88PhotoError.message("잘못된 전송 포트입니다.")
        }
        let parameters = NWParameters.tcp
        if wifiOnly { parameters.requiredInterfaceType = .wifi }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    }

    func open() async throws {
        let once = M88Once<Void>()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
                once.arm(seconds: 20) { [connection] in
                    once.finish(.failure(M88PhotoError.message(
                        "안경 Wi-Fi 연결 시간이 지났습니다. Wi-Fi 선택과 로컬 네트워크 권한을 확인해 주세요.")))
                    connection.cancel()
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.finish(.success(()))
                    case .failed(let error): once.finish(.failure(error))
                    case .cancelled: once.finish(.failure(CancellationError()))
                    default: break // .waiting may be the local-network permission dialog.
                    }
                }
                connection.start(queue: queue)
            }
        }, onCancel: { [connection] in
            once.finish(.failure(CancellationError()))
            connection.cancel()
        })
        try Task.checkCancellation()
    }

    func send(_ data: Data) async throws {
        let once = M88Once<Void>()
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
                once.arm(seconds: 10) { [connection] in
                    once.finish(.failure(M88PhotoError.message("안경으로 명령을 보내는 시간이 지났습니다.")))
                    connection.cancel()
                }
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error = error { once.finish(.failure(error)) }
                    else { once.finish(.success(())) }
                })
            }
        }, onCancel: { [connection] in
            once.finish(.failure(CancellationError()))
            connection.cancel()
        })
    }

    func receive(timeout: Double = 10) async throws -> (Data, Bool) {
        let once = M88Once<(Data, Bool)>()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
                once.arm(seconds: max(0.01, timeout)) { [connection] in
                    once.finish(.failure(M88PhotoError.message("사진 데이터 수신 시간이 지났습니다.")))
                    connection.cancel()
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
                    data, _, complete, error in
                    if let error = error { once.finish(.failure(error)) }
                    else { once.finish(.success((data ?? Data(), complete))) }
                }
            }
        }, onCancel: { [connection] in
            once.finish(.failure(CancellationError()))
            connection.cancel()
        })
    }

    func close() { connection.cancel() }
}

struct M88RemotePhoto {
    let name: String
    let size: Int?
    let modified: String?

    var isVideo: Bool { M88PhotoRules.isMP4Name(name) }

    var listingFingerprint: String {
        "\(size.map(String.init) ?? "?")|\(modified ?? "?")"
    }
}

enum M88PhotoRules {
    static let imageLimit = 20 * 1024 * 1024
    static let inlineMediaLimit = 10_000_000

    static func listingDate(_ value: String, as format: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter.date(from: value)
    }

    static func ftpTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: date)
    }

    static func latestPhoto(_ photos: [M88RemotePhoto]) -> M88RemotePhoto? {
        photos.max {
            let left = $0.modified ?? ""
            let right = $1.modified ?? ""
            if left != right { return left < right }
            return $0.name.compare($1.name, options: .numeric) == .orderedAscending
        }
    }

    static func isLocalIPv4(_ host: String, allowLoopback: Bool = false) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let values = parts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(part), (0...255).contains(number) else { return nil }
            return number
        }
        guard values.count == 4 else { return false }
        return values[0] == 10
            || (values[0] == 172 && (16...31).contains(values[1]))
            || (values[0] == 192 && values[1] == 168)
            || (values[0] == 169 && values[1] == 254)
            || (allowLoopback && values[0] == 127)
    }

    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".."
            && !name.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || $0 == "/" || $0 == "\\"
            })
    }

    static func isJPEGName(_ name: String) -> Bool {
        safeName(name) && ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased())
    }

    static func isMP4Name(_ name: String) -> Bool {
        safeName(name) && (name as NSString).pathExtension.lowercased() == "mp4"
    }

    static func passivePort(_ reply: String, extended: Bool) throws -> UInt16 {
        guard let start = reply.firstIndex(of: "("), let end = reply[start...].firstIndex(of: ")") else {
            throw M88PhotoError.message("안경의 파일 전송 포트 응답을 읽지 못했습니다.")
        }
        let body = String(reply[reply.index(after: start)..<end])
        if extended {
            let characters = Array(body)
            if characters.count >= 5,
               characters[0] == characters[1], characters[1] == characters[2],
               characters.last == characters.first,
               let port = UInt16(String(characters[3..<(characters.count - 1)])), port > 0 {
                return port
            }
        } else {
            let fields = body.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if fields.count == 6, fields.allSatisfy({ (0...255).contains($0) }) {
                let port = fields[4] * 256 + fields[5]
                if port > 0 { return UInt16(port) }
            }
        }
        throw M88PhotoError.message("안경이 잘못된 파일 전송 포트를 보냈습니다.")
    }

    static func photos(in listing: String, format: String, includeVideo: Bool = false) -> [M88RemotePhoto] {
        listing.components(separatedBy: .newlines).prefix(1000).compactMap { line in
            let name: String
            var size: Int?
            var modified: String?
            if format == "MLSD" {
                guard let separator = line.firstIndex(of: " ") else { return nil }
                let facts = line[..<separator].split(separator: ";")
                var isFile = false
                for fact in facts {
                    let pair = fact.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    switch pair[0].lowercased() {
                    case "type": isFile = pair[1].lowercased() == "file"
                    case "size": size = Int(pair[1])
                    case "modify":
                        let value = String(pair[1].prefix(14))
                        if value.count == 14, value.allSatisfy(\.isNumber) { modified = value }
                    default: break
                    }
                }
                guard isFile else { return nil }
                name = String(line[line.index(after: separator)...])
            } else if format == "LIST" {
                let fields = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
                if fields.count == 9, fields[0].first == "-" {
                    size = Int(fields[4])
                    name = String(fields[8])
                    let day = "\(fields[5]) \(fields[6])"
                    let utc = Calendar(identifier: .gregorian)
                    let year = utc.component(.year, from: Date())
                    if fields[7].contains(":") {
                        if var date = listingDate("\(day) \(year) \(fields[7])", as: "MMM d yyyy HH:mm") {
                            if date > Date().addingTimeInterval(86400),
                               let lastYear = utc.date(byAdding: .year, value: -1, to: date) { date = lastYear }
                            modified = ftpTimestamp(date)
                        }
                    } else if let date = listingDate("\(day) \(fields[7])", as: "MMM d yyyy") {
                        modified = ftpTimestamp(date)
                    }
                } else {
                    let dos = line.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
                    guard dos.count == 4, let bytes = Int(dos[2]) else { return nil }
                    size = bytes
                    name = String(dos[3])
                    if let date = listingDate("\(dos[0]) \(dos[1])", as: "MM-dd-yy hh:mma") {
                        modified = ftpTimestamp(date)
                    }
                }
            } else {
                name = line // NLST: do not trim legitimate filename spaces.
            }
            let video = includeVideo && isMP4Name(name)
            guard (video || isJPEGName(name)),
                  size.map({ $0 > 0 && (video || $0 <= imageLimit) }) ?? true else { return nil }
            return M88RemotePhoto(name: name, size: size, modified: modified)
        }
    }

    static func validateJPEG(_ data: Data) throws -> CGImage {
        guard data.count >= 4, data.count <= imageLimit,
              data.starts(with: [0xFF, 0xD8]), data.suffix(2) == Data([0xFF, 0xD9]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 30000, height <= 30000,
              Double(width) * Double(height) <= 100_000_000,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else {
            throw M88PhotoError.message("수신한 데이터가 완전한 JPEG 사진인지 확인하지 못했습니다. 사진을 저장하지 않았습니다.")
        }
        return thumbnail
    }
}

struct M88FTPReply { let code: Int; let text: String }

// This client intentionally has no delete, upload, or download-complete operation.
final class M88PhotoFTP {
    private let host: String
    private let wifiOnly: Bool
    private let control: M88Socket
    private var buffer = Data()
    private let report: (String) -> Void

    init(host: String, port: UInt16 = 21, wifiOnly: Bool = true,
         report: @escaping (String) -> Void = { _ in }) throws {
        guard M88PhotoRules.isLocalIPv4(host, allowLoopback: !wifiOnly) else {
            throw M88PhotoError.message("안경의 로컬 IPv4 주소를 확인하지 못했습니다.")
        }
        self.host = host
        self.wifiOnly = wifiOnly
        self.control = try M88Socket(host: host, port: port, wifiOnly: wifiOnly)
        self.report = report
    }

    private func line() async throws -> String {
        while true {
            if let range = buffer.range(of: Data([13, 10])) {
                guard range.lowerBound <= 8192 else { throw M88PhotoError.message("안경 응답이 너무 깁니다.") }
                let bytes = buffer[..<range.lowerBound]
                let value = String(data: bytes, encoding: .utf8) ?? String(decoding: bytes, as: UTF8.self)
                buffer.removeSubrange(..<range.upperBound)
                return value
            }
            guard buffer.count <= 8192 else { throw M88PhotoError.message("안경 응답이 너무 깁니다.") }
            let (data, complete) = try await control.receive()
            buffer.append(data)
            if complete && !buffer.contains(13) {
                throw M88PhotoError.message("안경이 응답 도중 연결을 닫았습니다.")
            }
            if complete && data.isEmpty { throw M88PhotoError.message("안경 응답이 중단됐습니다.") }
        }
    }

    private func reply() async throws -> M88FTPReply {
        let first = try await line()
        guard first.utf8.count >= 4, let code = Int(first.prefix(3)),
              first.dropFirst(3).first == " " || first.dropFirst(3).first == "-" else {
            throw M88PhotoError.message("안경의 FTP 응답 형식이 다릅니다.")
        }
        if first.dropFirst(3).first == "-" {
            var total = first.utf8.count
            for _ in 0..<100 {
                let next = try await line()
                total += next.utf8.count
                guard total <= 65536 else { break }
                if next.hasPrefix(String(code) + " ") { return M88FTPReply(code: code, text: next) }
            }
            throw M88PhotoError.message("안경의 여러 줄 응답이 끝나지 않았습니다.")
        }
        return M88FTPReply(code: code, text: first)
    }

    private func command(_ command: String) async throws -> M88FTPReply {
        guard !command.contains("\r"), !command.contains("\n") else {
            throw M88PhotoError.message("잘못된 파일 전송 명령입니다.")
        }
        try await control.send(Data((command + "\r\n").utf8))
        return try await reply()
    }

    private func require(_ response: M88FTPReply, _ codes: [Int], _ text: String) throws {
        guard codes.contains(response.code) else {
            throw M88PhotoError.message(text + " (응답 \(response.code))")
        }
    }

    private func passive() async throws -> M88Socket {
        let extended = try await command("EPSV")
        let port: UInt16
        if extended.code == 229 {
            port = try M88PhotoRules.passivePort(extended.text, extended: true)
        } else {
            let classic = try await command("PASV")
            try require(classic, [227], "안경의 수동 전송 모드를 열지 못했습니다.")
            port = try M88PhotoRules.passivePort(classic.text, extended: false)
        }
        // PASV's supplied IP is deliberately ignored: data must use the same glasses host.
        let data = try M88Socket(host: host, port: port, wifiOnly: wifiOnly)
        try await data.open()
        return data
    }

    private func transfer(_ request: String, limit: Int, expected: Int? = nil) async throws -> (Data?, Int) {
        let socket = try await passive()
        defer { socket.close() }
        let preliminary = try await command(request)
        if ![125, 150].contains(preliminary.code) { return (nil, preliminary.code) }
        var payload = Data()
        let deadline = Date().addingTimeInterval(45)
        while true {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw M88PhotoError.message("사진 한 장의 전송 제한 시간이 지났습니다.") }
            let (bytes, complete) = try await socket.receive(timeout: min(10, remaining))
            guard bytes.count <= limit - payload.count else {
                throw M88PhotoError.message("사진 또는 파일 목록이 허용 크기를 초과했습니다.")
            }
            payload.append(bytes)
            if complete { break }
        }
        let final = try await reply()
        try require(final, [226, 250], "안경이 파일 전송을 완료하지 못했습니다.")
        if let expected = expected, expected != payload.count {
            throw M88PhotoError.message("사진 크기가 목록 정보와 다릅니다. 불완전한 사진은 저장하지 않았습니다.")
        }
        return (payload, final.code)
    }

    func fetchOne(previous: [String: String]? = nil, requireFresh: Bool = false,
                  includeVideo: Bool = false,
                  remember: ([String: String]) -> Void = { _ in }) async throws -> (M88RemotePhoto, Data) {
        defer { control.close() }
        report("안경 파일 서버 연결 중")
        try await control.open()
        try require(try await reply(), [220], "안경 파일 서버가 준비되지 않았습니다.")
        let user = try await command("USER bk7258")
        if user.code == 331 {
            try require(try await command("PASS 123456"), [230], "안경 파일 서버의 인증 규격이 다릅니다.")
        } else {
            try require(user, [230], "안경 파일 서버의 계정 규격이 다릅니다.")
        }
        try require(try await command("TYPE I"), [200], "사진의 바이너리 전송 모드를 설정하지 못했습니다.")
        _ = try await command("OPTS UTF8 ON")
        report("안경의 사진 목록 확인 중")
        var candidates: [M88RemotePhoto] = []
        for format in ["MLSD", "LIST", "NLST"] {
            let (listing, code) = try await transfer(format, limit: 512 * 1024)
            if let listing = listing {
                let text = String(data: listing, encoding: .utf8) ?? String(decoding: listing, as: UTF8.self)
                candidates = M88PhotoRules.photos(in: text, format: format, includeVideo: includeVideo)
                if !candidates.isEmpty { break }
            } else if ![500, 501, 502, 504, 550].contains(code) {
                throw M88PhotoError.message("안경 파일 목록 조회에 실패했습니다. (응답 \(code))")
            }
        }
        guard !candidates.isEmpty else {
            throw M88PhotoError.message(includeVideo
                ? "안경에서 JPEG 사진이나 MP4 동영상을 찾지 못했습니다. 촬영을 끝낸 뒤 다시 시도해 주세요."
                : "안경에서 JPEG 사진을 찾지 못했습니다.")
        }
        // Preserve the raw listing fingerprints so comparisons use the same metadata each time.
        let snapshot = Dictionary(candidates.map { ($0.name, $0.listingFingerprint) },
                                  uniquingKeysWith: { first, _ in first })
        var eligible = candidates
        if requireFresh, let previous {
            eligible = candidates.filter { previous[$0.name] != $0.listingFingerprint }
        }
        // MDTM gives second precision and can supply a date for bare filenames from NLST.
        if eligible.count > 1, eligible.count <= 32 {
            for index in eligible.indices {
                if let modified = eligible[index].modified, !modified.hasSuffix("00") { continue }
                let item = eligible[index]
                let reply = try await command("MDTM " + item.name)
                if [500, 501, 502, 504].contains(reply.code) { break }
                guard reply.code == 213 else { continue }
                let value = String(reply.text.dropFirst(4).prefix(14))
                if value.count == 14, value.allSatisfy(\.isNumber) {
                    eligible[index] = M88RemotePhoto(name: item.name, size: item.size, modified: value)
                }
            }
        }
        guard let photo = M88PhotoRules.latestPhoto(eligible) else {
            throw M88PhotoError.message("새 사진이나 동영상이 목록에 아직 없습니다. 녹화 중이라면 먼저 종료해 주세요.")
        }
        if requireFresh, previous == nil {
            let now = Date()
            let wallClock = now.addingTimeInterval(Double(TimeZone.current.secondsFromGMT(for: now)))
            let dated = photo.modified.flatMap { M88PhotoRules.listingDate($0, as: "yyyyMMddHHmmss") }
            let recent = dated.map {
                abs($0.timeIntervalSince(now)) <= 180 || abs($0.timeIntervalSince(wallClock)) <= 180
            } ?? false
            let tied = eligible.filter { $0.modified == photo.modified }.count > 1
            guard recent, !tied else {
                remember(snapshot)
                throw M88PhotoError.message("기존 파일 목록을 확인했습니다. 사진을 한 장 더 찍거나 새 동영상을 촬영하면 새 파일을 가져옵니다.")
            }
        }
        report("선택한 안경 파일: \(photo.name) · 수정 시각 \(photo.modified ?? "정보 없음")")
        var size = photo.size
        let transferLimit = photo.isVideo ? M88PhotoRules.inlineMediaLimit : M88PhotoRules.imageLimit
        let sizeMessage = photo.isVideo
            ? "동영상이 10MB를 넘습니다. 몇 초짜리 짧은 영상으로 다시 찍어 주세요."
            : "안경 사진 크기가 잘못되었거나 20MB를 초과합니다."
        if let size, size > transferLimit { throw M88PhotoError.message(sizeMessage) }
        let sizeReply = try await command("SIZE " + photo.name)
        if sizeReply.code == 213 {
            guard let bytes = Int(sizeReply.text.dropFirst(4).trimmingCharacters(in: .whitespaces)),
                  bytes > 0, bytes <= transferLimit else {
                throw M88PhotoError.message(sizeMessage)
            }
            if let listed = size, listed != bytes {
                throw M88PhotoError.message("사진 목록이 전송 전에 변경됐습니다. 다시 시도해 주세요.")
            }
            size = bytes
        }
        report(photo.isVideo ? "안경 동영상 수신 중" : "사진 한 장 수신 중")
        let (data, code) = try await transfer("RETR " + photo.name, limit: transferLimit, expected: size)
        guard let data = data else { throw M88PhotoError.message("안경 파일을 열지 못했습니다. (응답 \(code))") }
        if !photo.isVideo { _ = try M88PhotoRules.validateJPEG(data) }
        // No DELE and no BLE 54 07: leave the glasses original intact.
        _ = try? await command("QUIT")
        remember(snapshot)
        return (photo, data)
    }
}

enum M88WiFiGateway {
    static func waitFor(_ expectedAddress: String, seconds: Double = 45) async throws -> String {
        guard M88PhotoRules.isLocalIPv4(expectedAddress) else {
            throw M88PhotoError.message("안경 파일 서버 주소가 올바르지 않습니다.")
        }
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        let once = M88Once<String>()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
                once.arm(seconds: seconds) {
                    once.finish(.failure(M88PhotoError.message(
                        "안경 Wi-Fi에 자동 연결되지 않았습니다. 아이폰 설정 → Wi-Fi에서 안경 네트워크를 선택해 주세요.")))
                    monitor.cancel()
                }
                monitor.pathUpdateHandler = { path in
                    let gateways = path.gateways.compactMap { endpoint -> String? in
                        if case .hostPort(let host, _) = endpoint {
                            let address = "\(host)"
                            return M88PhotoRules.isLocalIPv4(address) ? address : nil
                        }
                        return nil
                    }
                    if gateways.contains(expectedAddress) {
                        once.finish(.success(expectedAddress))
                        monitor.cancel()
                    }
                }
                monitor.start(queue: DispatchQueue(label: "M88.photo.wait-for-wifi"))
            }
        }, onCancel: {
            once.finish(.failure(CancellationError()))
            monitor.cancel()
        })
    }

    static func find() async throws -> String {
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        let once = M88Once<String>()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                once.install(continuation)
                once.arm(seconds: 4) {
                    once.finish(.failure(M88PhotoError.message(
                        "안경 Wi-Fi의 주소를 찾지 못했습니다. 아이폰 설정 → Wi-Fi에서 안경 네트워크에 연결한 뒤 돌아와 주세요.")))
                    monitor.cancel()
                }
                monitor.pathUpdateHandler = { path in
                    let gateways = path.gateways.compactMap { endpoint -> String? in
                        if case .hostPort(let host, _) = endpoint {
                            let address = "\(host)"
                            return M88PhotoRules.isLocalIPv4(address) ? address : nil
                        }
                        return nil
                    }
                    if let address = gateways.first {
                        once.finish(.success(address))
                        monitor.cancel()
                    }
                }
                monitor.start(queue: DispatchQueue(label: "M88.photo.gateway"))
            }
        }, onCancel: {
            once.finish(.failure(CancellationError()))
            monitor.cancel()
        })
    }
}

#if canImport(UIKit)
import UIKit
import Combine
import AVFoundation

@MainActor
final class M88PhotoImportManager: ObservableObject {
    @Published private(set) var isBusy = false
    @Published private(set) var status = "먼저 안경 Wi-Fi를 켜 주세요."
    @Published private(set) var preview: UIImage?
    @Published private(set) var photoURL: URL?
    private var task: Task<Void, Never>?

    func clearPreview() {
        preview = nil
        photoURL = nil
    }

    func receive(advertisedIP: String?, waitForWiFi: Bool = false, automaticDeviceID: UUID? = nil,
                 log: @escaping (String) -> Void) {
        guard !isBusy else { return }
        isBusy = true
        clearPreview()
        status = "안경 Wi-Fi 연결 주소 확인 중…"
        task = Task { [weak self] in
            guard let self = self else { return }
            defer { self.isBusy = false; self.task = nil }
            do {
                let host: String
                if waitForWiFi {
                    guard let address = advertisedIP else {
                        throw M88PhotoError.message("안경 파일 서버 주소를 확인하지 못했습니다.")
                    }
                    status = "안경 Wi-Fi 연결 대기 중…"
                    host = try await M88WiFiGateway.waitFor(address)
                } else if let address = advertisedIP, M88PhotoRules.isLocalIPv4(address) {
                    host = address
                } else {
                    host = try await M88WiFiGateway.find()
                }
                try Task.checkCancellation()
                log("PHOTO 안경 파일 서버 연결: \(host):21 (Wi-Fi 경로만 사용)")
                let client = try M88PhotoFTP(host: host) { [weak self] text in
                    Task { @MainActor in self?.status = text; log("PHOTO " + text) }
                }
                let snapshotKey = automaticDeviceID.map { "m88.photo-list.\($0.uuidString)" }
                let previous = snapshotKey.flatMap { UserDefaults.standard.dictionary(forKey: $0) as? [String: String] }
                let (remotePhoto, data) = try await client.fetchOne(
                    previous: previous, requireFresh: automaticDeviceID != nil, includeVideo: true
                ) { snapshot in
                    if let snapshotKey { UserDefaults.standard.set(snapshot, forKey: snapshotKey) }
                }
                try Task.checkCancellation()
                let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("ImportedM88Photos", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let fileExtension = remotePhoto.isVideo ? "mp4" : "jpg"
                let destination = directory.appendingPathComponent("M88-\(UUID().uuidString).\(fileExtension)")
                try data.write(to: destination, options: .atomic)
                do {
                    if remotePhoto.isVideo {
                        let asset = AVURLAsset(url: destination)
                        let tracks = try await asset.loadTracks(withMediaType: .video)
                        let duration = try await asset.load(.duration).seconds
                        guard !tracks.isEmpty, duration.isFinite, duration > 0 else {
                            throw M88PhotoError.message("동영상이 완전히 저장되지 않았습니다. 녹화를 종료한 뒤 다시 가져오세요.")
                        }
                    } else {
                        self.preview = UIImage(cgImage: try M88PhotoRules.validateJPEG(data))
                    }
                    try Task.checkCancellation()
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
                self.photoURL = destination
                self.status = "안경 파일 저장 완료 · \(remotePhoto.name) · \(data.count)바이트"
                log("PHOTO \(fileExtension.uppercased()) 검증 및 앱 저장 완료: \(data.count)B")
            } catch is CancellationError {
                self.status = "사진 가져오기를 취소했습니다."
                log("PHOTO 사용자 취소")
            } catch {
                self.status = error.localizedDescription
                log("PHOTO 실패: " + error.localizedDescription)
            }
        }
    }

    func cancel() { task?.cancel() }
}
#endif
