import Foundation
import CoreGraphics
import ImageIO

@main
struct PhotoTransferChecks {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw M88PhotoError.message("TEST FAILED: " + message) }
    }

    static func jpeg() throws -> Data {
        let pixels = [UInt8](repeating: 127, count: 12)
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 24,
                            bytesPerRow: 6, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                            decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let output = NSMutableData()
        let writer = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, image, nil)
        try check(CGImageDestinationFinalize(writer), "create JPEG")
        return output as Data
    }

    static func main() async throws {
        try check(M88PhotoRules.isLocalIPv4("192.168.4.1"), "private IPv4")
        try check(!M88PhotoRules.isLocalIPv4("8.8.8.8"), "reject public host")
        try check(!M88PhotoRules.isLocalIPv4("127.0.0.1"), "no production loopback")
        try check(!M88PhotoRules.isLocalIPv4("192.168.999.1"), "invalid octet")
        for name in ["../x.jpg", "a/b.jpg", "a\\b.jpg", "x.jpg\r\nDELE y", "\0x.jpg"] {
            try check(!M88PhotoRules.isJPEGName(name), "unsafe filename")
        }
        try check(try M88PhotoRules.passivePort("229 (|||12345|)", extended: true) == 12345, "EPSV")
        try check(try M88PhotoRules.passivePort("227 (203,0,113,1,48,57)", extended: false) == 12345, "PASV")
        let unix = M88PhotoRules.photos(in: "-rw-r--r-- 1 a b 100 Dec 8 09:00 my photo.jpg\r\n", format: "LIST")
        try check(unix.first?.name == "my photo.jpg", "UNIX filename with spaces")
        let dos = M88PhotoRules.photos(in: "12-08-26 09:01AM 100 my photo.jpg\r\n", format: "LIST")
        try check(dos.first?.size == 100, "DOS listing")
        let misleadingNames = M88PhotoRules.photos(in:
            "12-08-26 09:01AM 100 image-99.jpg\r\n12-08-26 09:02AM 100 image-01.jpg\r\n",
            format: "LIST")
        try check(M88PhotoRules.latestPhoto(misleadingNames)?.name == "image-01.jpg",
                  "actual modification time takes priority over a larger filename")
        let mixed = "type=file;size=100;modify=20261208090000; scene.jpg\r\n"
            + "type=file;size=400;modify=20261208090003; scene.MP4\r\n"
            + "type=file;size=200;modify=20261208090006; audio.wav\r\n"
        try check(M88PhotoRules.photos(in: mixed, format: "MLSD").count == 1,
                  "photo-only callers still skip videos")
        let media = M88PhotoRules.photos(in: mixed, format: "MLSD", includeVideo: true)
        try check(media.count == 2 && M88PhotoRules.latestPhoto(media)?.name == "scene.MP4",
                  "a newly captured MP4 is selected alongside JPEGs; stand-alone audio is excluded")
        let malicious = M88PhotoRules.photos(in: "type=file;size=100; ../a.jpg\r\ntype=dir; fake.jpg\r\n", format: "MLSD")
        try check(malicious.isEmpty, "directories and traversal excluded")
        let lengthResponse = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}".utf8)
        try check(try M88CellularGemini.parseResponse(lengthResponse, complete: false)?.1 == Data("{}".utf8),
                  "read a complete response without waiting for TLS socket closure")
        let chunked503 = Data("HTTP/1.1 503 Service Unavailable\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n".utf8)
        try check(try M88CellularGemini.parseResponse(Data(chunked503.dropLast()), complete: false) == nil,
                  "wait for the complete chunk terminator")
        let (serverStatus, serverBody) = try M88CellularGemini.parseResponse(chunked503, complete: false)!
        try check(serverStatus == 503 && serverBody == Data("{}".utf8),
                  "preserve Gemini status and unpack chunked JSON for retry handling")
        let fixture = try jpeg()
        _ = try M88PhotoRules.validateJPEG(fixture)
        do {
            _ = try M88PhotoRules.validateJPEG(Data(fixture.dropLast(10)))
            throw M88PhotoError.message("TEST FAILED: truncated JPEG accepted")
        } catch let error as M88PhotoError {
            if error.localizedDescription.hasPrefix("TEST FAILED:") { throw error }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixtureURL = directory.appendingPathComponent("fixture.jpg")
        let portsURL = directory.appendingPathComponent("ports.json")
        try fixture.write(to: fixtureURL)
        let mock = Process()
        mock.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        mock.arguments = ["node", "Tests/mock_m88_ftp.cjs", fixtureURL.path, portsURL.path]
        try mock.run()
        defer { if mock.isRunning { mock.terminate(); mock.waitUntilExit() } }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: portsURL.path) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let ports = try JSONDecoder().decode([String: UInt16].self, from: Data(contentsOf: portsURL))
        for mode in ["epsv", "pasv", "list", "nlst"] {
            let client = try M88PhotoFTP(host: "127.0.0.1", port: ports[mode]!, wifiOnly: false)
            let (photo, data) = try await client.fetchOne()
            try check(photo.name == "image-10.jpg", mode + " selects one JPEG")
            try check(data == fixture, mode + " preserves binary bytes")
            print("PASS: " + mode)
        }
        for mode in ["auth", "truncated", "empty"] {
            do {
                let client = try M88PhotoFTP(host: "127.0.0.1", port: ports[mode]!, wifiOnly: false)
                _ = try await client.fetchOne()
                throw M88PhotoError.message("TEST FAILED: " + mode + " accepted")
            } catch let error as M88PhotoError {
                if error.localizedDescription.hasPrefix("TEST FAILED:") { throw error }
            }
            print("PASS: rejects " + mode)
        }
        let started = Date()
        let task = Task {
            let client = try M88PhotoFTP(host: "127.0.0.1", port: ports["stalled"]!, wifiOnly: false)
            return try await client.fetchOne()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            throw M88PhotoError.message("TEST FAILED: cancellation ignored")
        } catch is CancellationError {}
        try check(Date().timeIntervalSince(started) < 3, "cancellation finishes promptly")
        print("PASS: cancellation; parsers; JPEG validation; read-only FTP integration")
    }
}
