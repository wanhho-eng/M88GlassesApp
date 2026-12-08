import SwiftUI
import CoreBluetooth
import Speech
import AVFoundation
import AVKit
import UIKit
import Security
import Foundation
import Combine
import NetworkExtension

private let m88GeminiModelID = "gemini-3.8-flash"
private let m88GeminiFallbackModelID = "gemini-4-hydrogen"

// MARK: - API 키 저장

enum GeminiKeyStore {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "M88.Gemini",
            kSecAttrAccount as String: "api-key"
        ]
    }

    static func load() -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne

        var value: CFTypeRef?

        if SecItemCopyMatching(
            request as CFDictionary,
            &value
        ) == errSecSuccess,
           let data = value as? Data,
           let key = String(data: data, encoding: .utf8) {
            return key
        }

        // 기존 V3에 저장한 키가 있다면 Keychain으로 옮깁니다.
        if let oldKey = UserDefaults.standard.string(
            forKey: "gemini_api_key"
        ), !oldKey.isEmpty {
            if save(oldKey) {
                UserDefaults.standard.removeObject(
                    forKey: "gemini_api_key"
                )
            }
            return oldKey
        }

        return ""
    }

    @discardableResult
    static func save(_ value: String) -> Bool {
        let key = value.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        if key.isEmpty {
            let result = SecItemDelete(query as CFDictionary)
            return result == errSecSuccess
                || result == errSecItemNotFound
        }

        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updated = SecItemUpdate(
            query as CFDictionary,
            attributes as CFDictionary
        )

        if updated == errSecSuccess {
            return true
        }

        guard updated == errSecItemNotFound else {
            return false
        }

        var item = query

        attributes.forEach {
            item[$0.key] = $0.value
        }

        return SecItemAdd(
            item as CFDictionary,
            nil
        ) == errSecSuccess
    }
}

// MARK: - 앱 시작

@main
struct M88GlassesApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// MARK: - 검색된 기기

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    let name: String
    let rssi: Int
}

// MARK: - BLE 및 사진 진단

final class BLEManager:
    NSObject,
    ObservableObject,
    CBCentralManagerDelegate,
    CBPeripheralDelegate {

    @Published var stateText = "블루투스 초기화 중..."
    @Published var isScanning = false
    @Published var isConnecting = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectedPeripheral: CBPeripheral?
    @Published var logs: [String] = []

    @Published var photoDiagnosticMode = true
    @Published var diagnosticFileError = ""
    @Published private(set) var storedMediaFileCount: UInt32?
    @Published private(set) var canQueryMediaFiles = false
    @Published private(set) var isQueryingMediaFiles = false
    @Published private(set) var mediaFileQueryText = "안경 연결 후 파일 수를 확인할 수 있습니다."
    @Published private(set) var isOpeningPhotoWiFi = false
    @Published private(set) var photoWiFiReady = false
    @Published private(set) var photoWiFiText = "안경 BLE 연결 후 Wi-Fi를 켤 수 있습니다."
    @Published private(set) var expectedPhotoSSID: String?
    @Published private(set) var photoServerIP: String?

    let diagnosticLogURL: URL

    var onButtonPressed: (() -> Void)?

    private var centralManager: CBCentralManager!
    private var discoveredMap: [UUID: DiscoveredDevice] = [:]
    private var connectedAt: Date?
    private var pendingPeripheral: CBPeripheral?
    private var mediaControlCharacteristic: CBCharacteristic?
    private var mediaNotificationsReady = false
    private var mediaFileQueryTimeout: DispatchWorkItem?
    private var photoWiFiTimeout: DispatchWorkItem?
    private var controlWritePending = false

    private var logHandle: FileHandle?
    private var logBytes = 0
    private let logLimit = 10 * 1024 * 1024

    override init() {
        let directory = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]

        diagnosticLogURL = directory.appendingPathComponent(
            "M88-photo-\(UUID().uuidString).log"
        )

        super.init()

        _ = FileManager.default.createFile(
            atPath: diagnosticLogURL.path,
            contents: nil,
            attributes: [
                .protectionKey:
                    FileProtectionType
                        .completeUntilFirstUserAuthentication
            ]
        )

        do {
            logHandle = try FileHandle(
                forWritingTo: diagnosticLogURL
            )
        } catch {
            diagnosticFileError =
                "로그 파일 생성 실패: \(error.localizedDescription)"
        }

        centralManager = CBCentralManager(
            delegate: self,
            queue: nil
        )

        log("사진 가져오기 4 · 기존 안경 음성 기능 유지")
    }

    deinit {
        try? logHandle?.close()
    }

    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat =
            "yyyy-MM-dd HH:mm:ss.SSS ZZZZZ"

        let line =
            "[\(formatter.string(from: Date()))] \(message)"

        DispatchQueue.main.async {
            self.logs.append(line)

            if self.logs.count > 200 {
                self.logs.removeFirst(self.logs.count - 200)
            }

            guard let bytes = (line + "\n").data(
                using: .utf8
            ), self.logBytes < self.logLimit else {
                return
            }

            guard self.logBytes + bytes.count
                    <= self.logLimit else {
                self.logBytes = self.logLimit

                self.diagnosticFileError =
                    "로그가 10MB에 도달해 기록을 중지했습니다. "
                    + "새 진단은 앱을 다시 실행해 주세요."

                return
            }

            do {
                guard let handle = self.logHandle else {
                    return
                }

                try handle.write(contentsOf: bytes)
                self.logBytes += bytes.count
            } catch {
                self.diagnosticFileError =
                    "로그 저장 실패: \(error.localizedDescription)"
            }
        }
    }

    func markDiagnosticEvent() {
        log("===== 사용자가 촬영 시험 시각을 표시했습니다 =====")
    }

    // WheatAi 1.0.35 SDK의 getMediaFileState: 33F3에 54 05 + 18개의 00.
    // 파일 개수 조회만 수행하며 촬영·삭제·다운로드 완료 명령은 보내지 않습니다.
    func queryStoredMediaFiles() {
        guard !isQueryingMediaFiles, !isOpeningPhotoWiFi, !controlWritePending else {
            mediaFileQueryText = "다른 안경 명령을 처리 중입니다. 잠시 뒤 다시 눌러 주세요."
            return
        }
        guard canQueryMediaFiles,
              let peripheral = connectedPeripheral,
              peripheral.state == .connected,
              let characteristic = mediaControlCharacteristic,
              characteristic.properties.contains(.write) else {
            mediaFileQueryText = "M88 BLE 연결과 알림 준비를 먼저 확인해 주세요."
            return
        }

        let payload = Data([UInt8(0x54), UInt8(0x05)]
                           + Array(repeating: UInt8(0), count: 18))
        guard peripheral.maximumWriteValueLength(for: .withResponse) >= payload.count else {
            mediaFileQueryText = "20바이트 조회 명령을 보낼 수 없는 연결입니다."
            log(mediaFileQueryText)
            return
        }

        mediaFileQueryTimeout?.cancel()
        isQueryingMediaFiles = true
        mediaFileQueryText = "조회 명령을 보내고 안경의 응답을 기다립니다."
        log("===== 저장 파일 수 조회 시작 =====")
        log("TX 33F3, 20B: "
            + payload.map { String(format: "%02X", $0) }.joined(separator: " "))

        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.isQueryingMediaFiles else { return }
            self.controlWritePending = false
            self.finishMediaFileQuery("조회 응답 대기 시간이 지났습니다. 진단 로그를 공유해 주세요.")
        }
        mediaFileQueryTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: timeout)
        controlWritePending = true
        peripheral.writeValue(payload, for: characteristic, type: .withResponse)
    }

    // WheatAi SDK openWifiApMode: 20 bytes, 54 13 01 followed by 17 zeroes.
    // No undocumented AP-off or download-complete command is sent.
    func openPhotoWiFi() {
        guard !isOpeningPhotoWiFi, !isQueryingMediaFiles, !controlWritePending else {
            photoWiFiText = "다른 안경 명령을 처리 중입니다. 잠시 뒤 다시 눌러 주세요."
            log("PHOTO Wi-Fi 재시도 대기: BLE 명령 처리 중")
            return
        }
        guard
              canQueryMediaFiles,
              let peripheral = connectedPeripheral, peripheral.state == .connected,
              let characteristic = mediaControlCharacteristic,
              characteristic.properties.contains(.write) else {
            photoWiFiText = "안경 BLE 연결과 알림 준비를 먼저 확인해 주세요."
            return
        }
        let payload = Data([UInt8(0x54), 0x13, 0x01] + Array(repeating: UInt8(0), count: 17))
        guard peripheral.maximumWriteValueLength(for: .withResponse) >= payload.count else {
            photoWiFiText = "Wi-Fi 명령 20바이트를 보낼 수 없는 연결입니다."
            return
        }
        photoWiFiReady = false
        photoServerIP = nil
        isOpeningPhotoWiFi = true
        photoWiFiText = "안경 Wi-Fi 준비 응답을 기다립니다…"
        log("PHOTO TX 33F3: 54 13 01 + 17개의 00 (Wi-Fi AP 열기)")
        photoWiFiTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.isOpeningPhotoWiFi else { return }
            self.controlWritePending = false
            self.finishPhotoWiFi("안경 Wi-Fi 준비 응답이 없습니다. 진단 로그를 공유해 주세요.")
        }
        photoWiFiTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
        controlWritePending = true
        peripheral.writeValue(payload, for: characteristic, type: .withResponse)
    }

    private func finishPhotoWiFi(_ message: String) {
        photoWiFiTimeout?.cancel()
        photoWiFiTimeout = nil
        isOpeningPhotoWiFi = false
        photoWiFiText = message
        log("PHOTO " + message)
    }

    private func consumePhotoWiFiStatus(_ data: Data, peripheral: CBPeripheral) -> Bool {
        let bytes = [UInt8](data)
        // The vendor EC identity packet includes the six-byte Bluetooth address.
        if bytes.first == 0xEC, bytes.count >= 7 {
            let suffix = bytes[5...6].map { String(format: "%02X", $0) }.joined()
            let name = peripheral.name ?? "M88"
            expectedPhotoSSID = name + "-" + suffix
            return true
        }
        guard bytes.count >= 2, bytes[0] == 0x54 else { return false }
        if bytes[1] == 0x13 {
            guard bytes.count >= 3 else { return true }
            // Some M88 firmware sends the AP result without a GATT write callback.
            // A received result completes this write so the button can be tried again.
            controlWritePending = false
            if bytes[2] == 1 {
                photoWiFiReady = true
                finishPhotoWiFi("Wi-Fi 준비 알림 수신. 아이폰 설정 → Wi-Fi에서 안경 네트워크에 연결한 뒤 돌아와 주세요.")
            } else {
                photoWiFiReady = false
                finishPhotoWiFi("안경 Wi-Fi 상태: \(bytes[2]). 준비 완료 상태가 아닙니다.")
            }
            return true
        }
        if bytes[1] == 0x04 {
            // User's M88 reports 54 04 01 C0 A8 30 01 (192.168.48.1).
            // Both 01 and 02 variants carry the four-byte server address.
            if bytes.count >= 7, bytes[2] == 1 || bytes[2] == 2 {
                let address = bytes[3...6].map(String.init).joined(separator: ".")
                if M88PhotoRules.isLocalIPv4(address) {
                    photoServerIP = address
                    log("PHOTO 안경이 알린 파일 서버 IPv4: " + address)
                }
            }
            return true
        }
        return false
    }

    private func finishMediaFileQuery(_ message: String) {
        mediaFileQueryTimeout?.cancel()
        mediaFileQueryTimeout = nil
        isQueryingMediaFiles = false
        mediaFileQueryText = message
        log(message)
    }

    private func resetMediaFileQuery() {
        photoWiFiTimeout?.cancel()
        photoWiFiTimeout = nil
        controlWritePending = false
        isOpeningPhotoWiFi = false
        photoWiFiReady = false
        expectedPhotoSSID = nil
        photoServerIP = nil
        photoWiFiText = "안경 BLE 연결 후 Wi-Fi를 켤 수 있습니다."
        mediaFileQueryTimeout?.cancel()
        mediaFileQueryTimeout = nil
        mediaControlCharacteristic = nil
        mediaNotificationsReady = false
        canQueryMediaFiles = false
        isQueryingMediaFiles = false
        storedMediaFileCount = nil
        mediaFileQueryText = "안경 연결 후 파일 수를 확인할 수 있습니다."
    }

    private func consumeMediaFileStatus(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, bytes[0] == 0x54, bytes[1] == 0x06 else {
            return false
        }
        guard bytes.count >= 6 else {
            log("저장 파일 수 알림 길이 부족: \(bytes.count)B")
            return true
        }
        let count = UInt32(bytes[2])
            | (UInt32(bytes[3]) << 8)
            | (UInt32(bytes[4]) << 16)
            | (UInt32(bytes[5]) << 24)
        storedMediaFileCount = count
        if isQueryingMediaFiles {
            controlWritePending = false
            finishMediaFileQuery("조회 후 파일 수 알림 수신: \(count)개")
        } else {
            log("저장 파일 수 알림: \(count)개 (사진·영상·녹음 등을 포함할 수 있습니다.)")
        }
        return true
    }

    func startScan() {
        guard centralManager.state == .poweredOn else {
            log("블루투스가 꺼져 있거나 아직 준비되지 않았습니다.")
            return
        }

        guard connectedPeripheral == nil,
              !isConnecting else {
            log(
                "연결 또는 연결 시도 중입니다. "
                + "먼저 연결을 해제하거나 연결 시도를 취소해 주세요."
            )
            return
        }

        discoveredMap.removeAll()
        devices.removeAll()

        // 시스템에 연결된 BLE 기기를 조회합니다.
        // HFP 오디오 연결 목록과는 별개입니다.
        var known = centralManager.retrieveConnectedPeripherals(
            withServices: [
                CBUUID(string: "56FF"),
                CBUUID(string: "FA00")
            ]
        )

        if let raw = UserDefaults.standard.string(
            forKey: "m88_diag_peripheral_id"
        ), let identifier = UUID(uuidString: raw) {
            known += centralManager.retrievePeripherals(
                withIdentifiers: [identifier]
            )
        }

        for peripheral in known {
            let item = DiscoveredDevice(
                id: peripheral.identifier,
                peripheral: peripheral,
                name: peripheral.name ?? "기존 BLE 기기",
                rssi: 0
            )

            discoveredMap[peripheral.identifier] = item
        }

        devices = Array(discoveredMap.values)

        log(
            "기존 BLE 기기 조회: \(devices.count)개. "
            + "조회 성공과 연결 성공은 별도입니다."
        )

        isScanning = true

        centralManager.scanForPeripherals(
            withServices: nil,
            options: [
                CBCentralManagerScanOptionAllowDuplicatesKey:
                    false
            ]
        )

        log("M88 안경 검색 시작")
    }

    func stopScan() {
        centralManager.stopScan()
        isScanning = false
    }

    func connect(to device: DiscoveredDevice) {
        guard connectedPeripheral == nil,
              !isConnecting else {
            return
        }

        stopScan()

        pendingPeripheral = device.peripheral
        isConnecting = true

        log("연결 시도: \(device.name)")

        centralManager.connect(
            device.peripheral,
            options: nil
        )
    }

    func disconnect() {
        guard let peripheral =
                connectedPeripheral ?? pendingPeripheral else {
            return
        }

        pendingPeripheral = nil
        isConnecting = false

        centralManager.cancelPeripheralConnection(peripheral)
    }

    func centralManagerDidUpdateState(
        _ central: CBCentralManager
    ) {
        switch central.state {
        case .poweredOn:
            stateText = "블루투스 준비 완료"

        case .poweredOff:
            stateText = "블루투스 꺼짐"

        case .unauthorized:
            stateText = "블루투스 권한 필요"

        case .unsupported:
            stateText = "Bluetooth LE를 지원하지 않습니다."

        case .resetting:
            stateText = "블루투스 재설정 중"

        case .unknown:
            stateText = "블루투스 상태 확인 중"

        @unknown default:
            stateText = "블루투스 상태 확인 중"
        }

        log(stateText)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertisedName =
            advertisementData[
                CBAdvertisementDataLocalNameKey
            ] as? String

        let name =
            peripheral.name
            ?? advertisedName
            ?? "이름 없음"

        let item = DiscoveredDevice(
            id: peripheral.identifier,
            peripheral: peripheral,
            name: name,
            rssi: RSSI.intValue
        )

        discoveredMap[peripheral.identifier] = item

        devices = discoveredMap.values.sorted {
            if ($0.name != "이름 없음")
                != ($1.name != "이름 없음") {
                return $0.name != "이름 없음"
            }

            return $0.rssi > $1.rssi
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didConnect peripheral: CBPeripheral
    ) {
        resetMediaFileQuery()
        pendingPeripheral = nil
        isConnecting = false

        UserDefaults.standard.set(
            peripheral.identifier.uuidString,
            forKey: "m88_diag_peripheral_id"
        )

        connectedAt = Date()
        connectedPeripheral = peripheral
        peripheral.delegate = self

        log("연결 성공: \(peripheral.name ?? "M88")")

        let withResponse =
            peripheral.maximumWriteValueLength(
                for: .withResponse
            )

        let withoutResponse =
            peripheral.maximumWriteValueLength(
                for: .withoutResponse
            )

        log(
            "쓰기 최대 길이: "
            + "응답 있음 \(withResponse)B / "
            + "응답 없음 \(withoutResponse)B"
        )

        peripheral.discoverServices(nil)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        if isQueryingMediaFiles {
            finishMediaFileQuery("안경 연결이 해제되어 파일 조회를 중단했습니다.")
        }
        resetMediaFileQuery()
        pendingPeripheral = nil
        isConnecting = false
        connectedAt = nil
        connectedPeripheral = nil

        log(
            "연결 해제됨: "
            + (error?.localizedDescription ?? "오류 없음")
        )
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        pendingPeripheral = nil
        isConnecting = false

        log(
            "연결 실패: "
            + (error?.localizedDescription ?? "원인 미상")
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverServices error: Error?
    ) {
        if let error = error {
            log(
                "서비스 검색 실패: "
                + error.localizedDescription
            )
            return
        }

        guard let services = peripheral.services else {
            log("서비스 목록이 없습니다.")
            return
        }

        for service in services {
            log("SERVICE \(service.uuid.uuidString)")

            peripheral.discoverCharacteristics(
                nil,
                for: service
            )
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error = error {
            log(
                "특성 검색 실패: "
                + error.localizedDescription
            )
            return
        }

        guard let characteristics =
                service.characteristics else {
            return
        }

        for characteristic in characteristics {
            if service.uuid == CBUUID(string: "56FF"),
               characteristic.uuid == CBUUID(string: "33F3"),
               characteristic.properties.contains(.write) {
                mediaControlCharacteristic = characteristic
                canQueryMediaFiles = mediaNotificationsReady
            }
            var properties: [String] = []

            if characteristic.properties.contains(.read) {
                properties.append("READ")
            }

            if characteristic.properties.contains(.write) {
                properties.append("WRITE")
            }

            if characteristic.properties.contains(
                .writeWithoutResponse
            ) {
                properties.append("WRITE_NO_RESPONSE")
            }

            if characteristic.properties.contains(.notify) {
                properties.append("NOTIFY")
            }

            if characteristic.properties.contains(.indicate) {
                properties.append("INDICATE")
            }

            log(
                "CHAR "
                + "\(service.uuid.uuidString)/"
                + "\(characteristic.uuid.uuidString) "
                + "[\(properties.joined(separator: ","))]"
            )

            let deviceService =
                ["56FF", "57FF", "FA00"].contains {
                    service.uuid == CBUUID(string: $0)
                }

            let supportsUpdates =
                characteristic.properties.contains(.notify)
                || characteristic.properties.contains(.indicate)

            if deviceService && supportsUpdates {
                peripheral.setNotifyValue(
                    true,
                    for: characteristic
                )

                log(
                    "알림 구독 요청: "
                    + characteristic.uuid.uuidString
                )
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor
            characteristic: CBCharacteristic,
        error: Error?
    ) {
        log(
            "NOTIFY \(characteristic.uuid.uuidString): "
            + "\(characteristic.isNotifying), 오류 "
            + (error?.localizedDescription ?? "없음")
        )
        if characteristic.uuid == CBUUID(string: "33F4"),
           characteristic.service?.uuid == CBUUID(string: "56FF") {
            mediaNotificationsReady = error == nil && characteristic.isNotifying
            canQueryMediaFiles = mediaNotificationsReady && mediaControlCharacteristic != nil
            if !mediaNotificationsReady && isQueryingMediaFiles {
                finishMediaFileQuery("안경 알림 수신이 중단되어 파일 조회를 중단했습니다.")
            }
            if !mediaNotificationsReady && isOpeningPhotoWiFi {
                finishPhotoWiFi("안경 알림 수신이 중단됐습니다. 다시 연결해 주세요.")
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard peripheral.identifier == connectedPeripheral?.identifier,
              characteristic.uuid == CBUUID(string: "33F3") else { return }
        controlWritePending = false
        if let error = error {
            log("TX ACK 33F3 오류: \(error.localizedDescription)")
            if isQueryingMediaFiles {
                finishMediaFileQuery("파일 수 조회 명령 쓰기에 실패했습니다.")
            }
            if isOpeningPhotoWiFi {
                finishPhotoWiFi("안경 Wi-Fi 켜기 명령 쓰기에 실패했습니다.")
            }
        } else {
            log("TX ACK 33F3: 오류 없음 (실제 기능 응답과 별도입니다.)")
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error = error {
            log(
                "수신 오류 "
                + "\(characteristic.uuid.uuidString): "
                + error.localizedDescription
            )
            return
        }

        guard let data = characteristic.value,
              !data.isEmpty else {
            return
        }

        let uuid =
            characteristic.uuid.uuidString.uppercased()

        let fullHex = data.map {
            String(format: "%02X", $0)
        }.joined(separator: " ")

        log("RX \(uuid), \(data.count)B: \(fullHex)")

        if peripheral.identifier == connectedPeripheral?.identifier,
           uuid == "33F4", characteristic.service?.uuid == CBUUID(string: "56FF"),
           consumePhotoWiFiStatus(data, peripheral: peripheral) {
            return
        }
        // 54 06은 파일 개수 상태입니다. 음성 호출 버튼으로 취급하지 않습니다.
        if peripheral.identifier == connectedPeripheral?.identifier,
           uuid == "33F4", consumeMediaFileStatus(data) {
            return
        }

        // 진단 모드에서는 전체 데이터를 기록한 뒤 종료합니다.
        // 미확인 촬영·초기화·파일 전송 명령은 보내지 않습니다.
        if photoDiagnosticMode {
            return
        }

        // 진단 모드가 꺼졌을 때의 기존 V3 동작입니다.
        // 0x54 패킷의 정확한 의미는 추가 로그로 구분해야 합니다.
        if uuid == "33F4", data[0] == 0x54 {
            if let connectedAt = connectedAt,
               Date().timeIntervalSince(connectedAt) < 4 {
                return
            }

            let prefix = data.prefix(3).map {
                String(format: "%02X", $0)
            }.joined(separator: " ")

            log("기존 V3 버튼 후보 감지: \(prefix)")
            onButtonPressed?()
        }
    }
}

// MARK: - 안경 음성 입력 및 Gemini

final class AssistantManager:
    NSObject,
    ObservableObject,
    AVSpeechSynthesizerDelegate {

    enum Status: String {
        case idle = "대기 중"
        case preparing = "안경 오디오 연결 확인 중..."
        case listening = "안경 마이크로 듣는 중..."
        case thinking = "Gemini 답변 생성 중…"
        case speaking = "안경 스피커로 답변 중..."
    }

    @Published var status: Status = .idle
    @Published var questionText = ""
    @Published var answerText = ""
    @Published var errorMessage = ""
    @Published var routeText = "안경 오디오 경로 미확인"
    @Published private(set) var isLocalAudioTest = false
    var onDiagnosticLog: ((String) -> Void)?

    private let speechRecognizer =
        SFSpeechRecognizer(
            locale: Locale(identifier: "ko-KR")
        )

    private let audioEngine = AVAudioEngine()
    private let synthesizer = AVSpeechSynthesizer()

    private var recognitionRequest:
        SFSpeechAudioBufferRecognitionRequest?

    private var recognitionTask:
        SFSpeechRecognitionTask?

    private var silenceTimer: Timer?
    private var audioTapInstalled = false
    private var selectedInputUID: String?
    private var recognitionSessionID: UUID?

    private var currentApiKey = ""
    private var currentModel = m88GeminiModelID
    private var voiceQuestionPhotoURL: URL?

    override init() {
        super.init()

        synthesizer.delegate = self

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(audioRouteChanged),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )

        requestPermissions()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // 사용자가 Headset의 소리가 실제 M88에서 나옴을 확인했습니다.
    // 이름은 후보 선택에만 쓰고, 녹음 중에는 선택한 입력의 UID를 검사합니다.
    @MainActor
    private func configureGlassesAudio() async throws {
        let session = AVAudioSession.sharedInstance()
        selectedInputUID = nil

        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.allowBluetooth]
        )
        try session.setActive(true)

        var chosenInput: AVAudioSessionPortDescription?
        var lastInputSummary = ""

        // 오디오 세션 활성화 뒤 HFP 입력 목록이 나타날 시간을 줍니다.
        for _ in 0..<60 {
            let available = session.availableInputs ?? []
            let summary = available.map {
                "\($0.portName) [\($0.portType.rawValue)]"
            }.joined(separator: ", ")
            if summary != lastInputSummary {
                onDiagnosticLog?("사용 가능한 입력: \(summary)")
                lastInputSummary = summary
            }

            let candidates = available.filter {
                let name = $0.portName.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).uppercased()
                return $0.portType == .bluetoothHFP && self.isGlassesPortName(name)
            }

            if candidates.count > 1 {
                throw NSError(
                    domain: "M88Audio", code: 1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "안경 후보가 여러 개입니다. 다른 헤드셋 연결을 해제한 뒤 다시 시험해 주세요."]
                )
            }
            if let input = candidates.first {
                chosenInput = input
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        guard let input = chosenInput else {
            throw NSError(
                domain: "M88Audio", code: 2,
                userInfo: [NSLocalizedDescriptionKey:
                    "iPhone이 안경 마이크를 제공하지 않습니다. 설정 → Bluetooth에서 Headset 또는 M88 오디오 장치를 연결한 뒤 다시 시도해 주세요."]
            )
        }

        selectedInputUID = input.uid
        onDiagnosticLog?("안경 입력 선택: \(input.portName) [\(input.portType.rawValue)]")
        try session.setPreferredInput(input)

        // setPreferredInput은 변경 요청입니다. 실제 경로가 바뀐 뒤에만 녹음합니다.
        for _ in 0..<30 {
            updateRouteText()
            if isGlassesRouteActive() {
                onDiagnosticLog?("안경 HFP 경로 확인: \(routeText)")
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        onDiagnosticLog?("오디오 경로 적용 실패: \(routeText)")
        throw NSError(
            domain: "M88Audio", code: 3,
            userInfo: [NSLocalizedDescriptionKey:
                "입력과 출력이 안경의 통화용 경로로 바뀌지 않았습니다. 진단 로그를 공유해 주세요."]
        )
    }

    private var usesPhotoPlaybackRoute = false

    private func isGlassesPortName(_ name: String) -> Bool {
        name == "HEADSET" || name == "HEADEST" || name.contains("M88")
    }

    private func isGlassesPlaybackActive() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return !outputs.isEmpty && outputs.allSatisfy {
            let name = $0.portName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return ($0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP)
                && isGlassesPortName(name)
        }
    }

    @MainActor
    private func configurePhotoPlayback() async throws {
        let session = AVAudioSession.sharedInstance()
        if isGlassesPlaybackActive() {
            try session.setActive(true)
            updateRouteText()
            if isGlassesPlaybackActive() { return }
        }
        try session.setCategory(.playback, mode: .default, options: [.duckOthers])
        try session.setActive(true)
        for _ in 0..<30 {
            updateRouteText()
            if isGlassesPlaybackActive() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw M88PhotoError.message("‘안경 스피커 선택’에서 Headset 또는 M88을 선택하세요. 목록에 없으면 iPhone 설정 → Bluetooth에서 안경을 연결해 주세요.")
    }

    private func isGlassesRouteActive() -> Bool {
        guard let identifier = selectedInputUID else {
            return false
        }

        let route =
            AVAudioSession.sharedInstance().currentRoute

        let validInput =
            !route.inputs.isEmpty
            && route.inputs.allSatisfy {
                $0.portType == .bluetoothHFP
                && $0.uid == identifier
            }

        let validOutput =
            !route.outputs.isEmpty
            && route.outputs.allSatisfy {
                $0.portType == .bluetoothHFP
            }

        return validInput && validOutput
    }

    private func updateRouteText() {
        let route =
            AVAudioSession.sharedInstance().currentRoute

        let input = route.inputs.map {
            $0.portName
        }.joined(separator: ", ")

        let output = route.outputs.map {
            $0.portName
        }.joined(separator: ", ")

        routeText =
            "입력: \(input.isEmpty ? "없음" : input)"
            + " / 출력: \(output.isEmpty ? "없음" : output)"
    }

    @objc
    private func audioRouteChanged(
        _ notification: Notification
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                return
            }

            self.updateRouteText()
            self.onDiagnosticLog?("경로 변경: \(self.routeText)")

            let routeIsValid = self.status == .speaking && self.usesPhotoPlaybackRoute
                ? self.isGlassesPlaybackActive() : self.isGlassesRouteActive()
            if (self.status == .listening || self.status == .speaking), !routeIsValid {
                self.status = .idle

                self.silenceTimer?.invalidate()
                self.silenceTimer = nil

                self.stopAudioEngine()

                self.synthesizer.stopSpeaking(
                    at: .immediate
                )

                self.errorMessage = self.usesPhotoPlaybackRoute
                    ? "안경 스피커 연결이 끊겼습니다. 다시 연결하면 저장된 답변을 들을 수 있습니다."
                    : "안경 오디오 연결이 바뀌어 중단했습니다. iPhone 마이크로 전환하지 않습니다."
            }
        }
    }

    func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { _ in }

        AVAudioSession.sharedInstance()
            .requestRecordPermission { _ in }
    }

    func toggleListening(
        apiKey: String,
        model: String,
        photoURL: URL? = nil
    ) {
        if status == .listening {
            finishListeningAndAsk()
        } else if status == .speaking {
            synthesizer.stopSpeaking(at: .immediate)
            status = .idle
        } else if status == .idle {
            startListening(
                apiKey: apiKey,
                model: model,
                photoURL: photoURL
            )
        }
    }

    func startAudioTest() {
        if status == .listening && isLocalAudioTest {
            finishListeningAndAsk()
            return
        }
        guard status == .idle else { return }
        startListening(apiKey: "", model: m88GeminiModelID, localAudioTest: true)
    }

    func describePhoto(at url: URL, apiKey: String) {
        guard status == .idle else { return }
        answerText = ""
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorMessage = "사진 설명에는 Gemini API 키가 필요합니다. 아래 API 설정에 입력해 주세요."
            onDiagnosticLog?("사진 설명 보류: API 키 없음")
            return
        }
        do {
            let media = try readGeminiMedia(at: url)
            currentApiKey = key
            currentModel = m88GeminiModelID
            errorMessage = ""
            questionText = media.mimeType == "video/mp4"
                ? "이 동영상에서 무엇이 보이고 어떤 일이 일어나나요?"
                : "안경으로 찍은 사진에서 무엇이 보이나요?"
            askGemini(prompt: questionText, media: media)
        } catch {
            errorMessage = "저장된 안경 사진을 읽지 못했습니다: " + error.localizedDescription
        }
    }

    func startListening(
        apiKey: String,
        model: String,
        photoURL: URL? = nil,
        localAudioTest: Bool = false
    ) {
        guard status == .idle else { return }
        guard
            SFSpeechRecognizer.authorizationStatus()
                == .authorized,
            AVAudioSession.sharedInstance()
                .recordPermission == .granted
        else {
            errorMessage =
                "마이크와 음성 인식 권한을 허용해 주세요."
            return
        }

        guard speechRecognizer?.isAvailable == true else {
            errorMessage =
                "현재 한국어 음성 인식을 사용할 수 없습니다."
            return
        }

        let trimmedKey = apiKey.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard localAudioTest || !trimmedKey.isEmpty else {
            errorMessage =
                "먼저 Gemini API 키를 입력해 주세요."
            return
        }

        currentApiKey = trimmedKey
        currentModel = m88GeminiModelID
        voiceQuestionPhotoURL = photoURL
        isLocalAudioTest = localAudioTest

        errorMessage = ""
        questionText = ""
        answerText = ""

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        stopAudioEngine()

        status = .preparing
        onDiagnosticLog?(localAudioTest ? "안경 음성 시험 시작 (Gemini 호출 없음)" : "안경 질문 시작")
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                try await self.configureGlassesAudio()
                self.beginRecognitionOnGlasses()
            } catch {
                self.status = .idle
                self.errorMessage = "오디오 설정 오류: " + error.localizedDescription
                self.onDiagnosticLog?(self.errorMessage)
            }
        }
    }

    private func beginRecognitionOnGlasses() {
        guard isGlassesRouteActive() else {
            status = .idle
            errorMessage = "안경 마이크 경로가 변경되어 녹음을 시작하지 않았습니다."
            onDiagnosticLog?(errorMessage)
            return
        }
        let request =
            SFSpeechAudioBufferRecognitionRequest()

        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = speechRecognizer?.supportsOnDeviceRecognition == true
        recognitionRequest = request

        let sessionID = UUID()
        recognitionSessionID = sessionID

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        guard format.sampleRate > 0,
              format.channelCount > 0 else {
            status = .idle
            errorMessage =
                "안경 마이크의 오디오 형식이 준비되지 않았습니다."

            stopAudioEngine()
            return
        }

        inputNode.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: format
        ) { [weak self] buffer, _ in
            guard self?.isGlassesRouteActive() == true else {
                return
            }

            request.append(buffer)
        }

        audioTapInstalled = true
        audioEngine.prepare()

        do {
            try audioEngine.start()
        } catch {
            status = .idle
            errorMessage =
                "마이크 시작 오류: "
                + error.localizedDescription

            stopAudioEngine()
            return
        }

        status = .listening
        onDiagnosticLog?("안경 마이크 녹음 시작: \(routeText)")

        // 최초 전사 결과가 없으면 8초 후 종료합니다.
        resetSilenceTimer(seconds: 8)

        recognitionTask =
            speechRecognizer?.recognitionTask(
                with: request
            ) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self = self,
                          self.recognitionSessionID == sessionID,
                          self.status == .listening else {
                        return
                    }

                    if let result = result {
                        let text =
                            result.bestTranscription.formattedString

                        if text != self.questionText,
                           !text.isEmpty {
                            self.questionText = text

                            // 전사 갱신 간격을 이용한 종료입니다.
                            // PCM 기반 VAD는 아직 구현하지 않았습니다.
                            self.resetSilenceTimer(
                                seconds: 2.5
                            )
                        }

                        if result.isFinal {
                            self.finishListeningAndAsk()
                            return
                        }
                    }

                    if error != nil {
                        self.finishListeningAndAsk()
                    }
                }
            }
    }

    private func resetSilenceTimer(
        seconds: TimeInterval
    ) {
        silenceTimer?.invalidate()

        silenceTimer = Timer.scheduledTimer(
            withTimeInterval: seconds,
            repeats: false
        ) { [weak self] _ in
            self?.finishListeningAndAsk()
        }
    }

    func finishListeningAndAsk() {
        guard status == .listening else {
            return
        }

        status = .thinking

        silenceTimer?.invalidate()
        silenceTimer = nil

        stopAudioEngine()

        let prompt = questionText.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !prompt.isEmpty else {
            status = .idle

            errorMessage =
                "인식된 음성이 없습니다. 다시 시도해 주세요."

            return
        }

        if isLocalAudioTest {
            isLocalAudioTest = false
            answerText = "음성 시험: 인식한 내용을 안경으로 다시 읽습니다."
            onDiagnosticLog?("음성 시험 인식 완료: \(prompt.count)자 (Gemini 호출 없음)")
            speak("안경 마이크로 인식한 내용입니다. " + prompt)
            return
        }
        if let url = voiceQuestionPhotoURL {
            do {
                askGemini(prompt: prompt, media: try readGeminiMedia(at: url))
            } catch {
                status = .idle
                errorMessage = "질문에 사용할 파일을 읽지 못했습니다: " + error.localizedDescription
            }
        } else {
            askGemini(prompt: prompt)
        }
    }

    private func stopAudioEngine() {
        recognitionSessionID = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }

        if audioTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioTapInstalled = false
        }

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func readGeminiMedia(at url: URL) throws -> (data: Data, mimeType: String) {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard !data.isEmpty, data.count <= M88PhotoRules.inlineMediaLimit else {
            throw M88PhotoError.message("사진이나 동영상은 10MB 이하여야 합니다.")
        }
        return (data, M88PhotoRules.isMP4Name(url.lastPathComponent) ? "video/mp4" : "image/jpeg")
    }

    private func askGemini(prompt: String, media: (data: Data, mimeType: String)? = nil) {
        status = .thinking
        answerText = ""

        let urlString =
            "https://generativelanguage.googleapis.com/"
            + "v1beta/models/\(currentModel):generateContent"

        guard let url = URL(string: urlString) else {
            status = .idle
            errorMessage = "잘못된 모델명 또는 URL입니다."
            return
        }

        var request = URLRequest(
            url: url,
            timeoutInterval: 45
        )

        request.httpMethod = "POST"

        request.setValue(
            "application/json",
            forHTTPHeaderField: "Content-Type"
        )

        request.setValue(
            currentApiKey,
            forHTTPHeaderField: "x-goog-api-key"
        )

        let instruction: String
        if media?.mimeType == "video/mp4" {
            instruction =
                "스마트 안경으로 찍은 동영상입니다. 영상에서 실제로 보이는 사물과 어떤 움직임이나 변화가 일어나는지 "
                + "질문에 맞춰 한국어 2~3문장으로 설명해 주세요. 영상에 없는 내용은 단정하지 마세요. 질문: \(prompt)"
        } else if media != nil {
            instruction =
                "이 사진은 스마트 안경으로 찍었습니다. 사진에서 확인되는 "
                + "사물이나 글자를 한국어 2~3문장으로 간결하게 설명해 주세요. "
                + "불확실한 내용은 추측이라고 밝혀 주세요. 질문: \(prompt)"
        } else {
            instruction =
                "스마트 안경 비서로서 자연스러운 한국어 "
                + "2~3문장으로 답해줘. "
                + "이번 요청에는 사진이 없어 현재 눈앞의 "
                + "장면을 볼 수 없어. "
                + "장면을 봤다고 주장하지 마. "
                + "질문: \(prompt)"
        }

        var requestParts: [[String: Any]] = [["text": instruction]]
        if let media {
            requestParts.append([
                "inline_data": [
                    "mime_type": media.mimeType,
                    "data": media.data.base64EncodedString()
                ]
            ])
        }
        let body: [String: Any] = [
            "contents": [
                [
                    "parts": requestParts
                ]
            ]
        ]

        do {
            request.httpBody =
                try JSONSerialization.data(
                    withJSONObject: body
                )
        } catch {
            status = .idle
            errorMessage = "AI 요청을 만들지 못했습니다."
            return
        }

        if let media {
            onDiagnosticLog?("설명 요청 · \(media.mimeType) \(media.data.count)B · 셀룰러 전용 연결")
        }
        requestGemini(request)
    }

    private func requestGemini(_ request: URLRequest, canSwitchModel: Bool = true) {
        let handle: (Data?, Int?, Error?) -> Void = { [weak self] data, statusCode, error in
            guard let self = self else {
                return
            }

            if let error = error {
                DispatchQueue.main.async {
                    self.status = .idle

                    self.errorMessage =
                        "셀룰러 연결 오류: "
                        + error.localizedDescription
                }
                return
            }

            if let statusCode, !(200..<300).contains(statusCode) {
                DispatchQueue.main.async {
                    if statusCode == 503, canSwitchModel,
                       let fallbackURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(m88GeminiFallbackModelID):generateContent") {
                        var fallback = request
                        fallback.url = fallbackURL
                        let fallbackRequest = fallback
                        self.onDiagnosticLog?("Gemini 3.8 Flash HTTP 503 · Gemini 4 Hydrogen으로 한 번 전환")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                            self?.requestGemini(fallbackRequest, canSwitchModel: false)
                        }
                        return
                    }
                    self.status = .idle
                    self.errorMessage = statusCode == 503
                        ? "Gemini HTTP 503: 두 모델 모두 응답하지 못했습니다. 잠시 뒤 다시 시도해 주세요."
                        : "Gemini HTTP \(statusCode): API 권한·결제·사용량을 확인해 주세요."
                }
                return
            }

            guard let data, !data.isEmpty else {
                DispatchQueue.main.async {
                    self.status = .idle
                    self.errorMessage = "AI 응답 데이터가 없습니다."
                }
                return
            }

            do {
                guard
                    let json =
                        try JSONSerialization.jsonObject(
                            with: data
                        ) as? [String: Any],
                    let candidates =
                        json["candidates"] as? [[String: Any]],
                    let content =
                        candidates.first?["content"]
                            as? [String: Any],
                    let parts =
                        content["parts"] as? [[String: Any]]
                else {
                    DispatchQueue.main.async {
                        self.status = .idle

                        self.errorMessage =
                            "AI 응답에 예상한 답변 필드가 없습니다."
                    }
                    return
                }

                let text = parts
                    .filter {
                        ($0["thought"] as? Bool) != true
                    }
                    .compactMap {
                        $0["text"] as? String
                    }
                    .joined(separator: "\n")

                let cleanText = text
                    .replacingOccurrences(
                        of: "*",
                        with: ""
                    )
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines
                    )

                guard !cleanText.isEmpty else {
                    DispatchQueue.main.async {
                        self.status = .idle

                        self.errorMessage =
                            "읽을 수 있는 AI 답변이 없습니다."
                    }
                    return
                }

                DispatchQueue.main.async {
                    self.answerText = cleanText
                    self.speak(cleanText, photo: true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.status = .idle

                    self.errorMessage =
                        "응답 처리 오류: "
                        + error.localizedDescription
                }
            }
        }
        Task {
            do {
                let (code, data) = try await M88CellularGemini.request(request)
                handle(data, code, nil)
            } catch {
                handle(nil, nil, error)
            }
        }
    }

    func replayPhotoAnswer() {
        guard status == .idle, !answerText.isEmpty else { return }
        errorMessage = ""
        speak(answerText, photo: true)
    }

    func testGlassesSpeaker() {
        guard status == .idle else { return }
        errorMessage = ""
        speak("안경 스피커 연결을 확인합니다.", photo: true)
    }

    private func speak(_ text: String, photo: Bool = false) {
        status = .preparing
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            do {
                self.usesPhotoPlaybackRoute = false
                if photo {
                    try await self.configurePhotoPlayback()
                    self.usesPhotoPlaybackRoute = true
                } else {
                    try await self.configureGlassesAudio()
                }
                self.synthesizer.usesApplicationAudioSession = true
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = AVSpeechSynthesisVoice(language: "ko-KR")
                utterance.rate = 0.52
                self.status = .speaking
                self.onDiagnosticLog?("안경 음성 출력 시작: \(self.routeText)")
                self.synthesizer.speak(utterance)
            } catch {
                self.status = .idle
                self.errorMessage = "안경 음성 출력 오류: " + error.localizedDescription
                self.onDiagnosticLog?(self.errorMessage)
            }
        }
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        DispatchQueue.main.async {
            if self.status == .speaking {
                self.status = .idle
                self.onDiagnosticLog?("안경 음성 출력 완료")
            }
        }
    }
}

// MARK: - 화면

struct M88SpeakerPicker: UIViewRepresentable {
    let onDismiss: () -> Void

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onDismiss: () -> Void

        init(onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            onDismiss()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .systemBlue
        picker.activeTintColor = .systemGreen
        picker.delegate = context.coordinator
        picker.accessibilityLabel = "안경 스피커 선택"
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        context.coordinator.onDismiss = onDismiss
    }
}

struct ContentView: View {
    @StateObject private var ble = BLEManager()
    @StateObject private var assistant = AssistantManager()
    @StateObject private var photoImport = M88PhotoImportManager()

    @State private var apiKey = GeminiKeyStore.load()
    @State private var autoPhotoEnabled = UserDefaults.standard.bool(forKey: "m88.autoPhotoAfterCapture")
    @State private var lastMediaCount: UInt32?
    @State private var autoPhotoPending = false
    @State private var autoPhotoStatus = "안경 버튼 촬영을 자동 감지할 수 있습니다."
    @State private var autoPhotoTask: Task<Void, Never>?
    @State private var temporaryPhotoSSID: String?
    @State private var postPhotoWiFiNotice = ""
    @State private var videoPlayer: AVPlayer?

    private let modelName = m88GeminiModelID

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    connectionSection
                    assistantSection.disabled(photoImport.isBusy || autoPhotoPending)
                    photoImportSection

                    if ble.connectedPeripheral == nil
                        && !ble.devices.isEmpty {
                        deviceSection
                    }

                    diagnosticSection
                    mediaFileQuerySection
                    audioTestSection.disabled(photoImport.isBusy || ble.isOpeningPhotoWiFi)
                    apiSection
                }
                .padding()
            }
            .navigationTitle("M88 · 사진·동영상 비서")
            .onAppear {
                lastMediaCount = ble.storedMediaFileCount
                assistant.onDiagnosticLog = { message in
                    ble.log("AUDIO " + message)
                }
                ble.log("사진 가져오기 4 · Headset 안경 오디오 지원 유지")
                ble.onButtonPressed = {
                    guard !photoImport.isBusy, !ble.isOpeningPhotoWiFi else { return }
                    assistant.toggleListening(
                        apiKey: apiKey,
                        model: modelName,
                        photoURL: photoImport.photoURL
                    )
                }
            }
            .onChange(of: apiKey) { value in
                if !GeminiKeyStore.save(value) {
                    assistant.errorMessage =
                        "API 키를 Keychain에 저장하지 못했습니다."
                }
            }
            .onChange(of: autoPhotoEnabled) { value in
                UserDefaults.standard.set(value, forKey: "m88.autoPhotoAfterCapture")
                if !value {
                    if autoPhotoPending { stopAutomaticPhoto() }
                    else { leaveTemporaryPhotoWiFi() }
                }
            }
            .onChange(of: ble.storedMediaFileCount) { value in
                guard let count = value else {
                    lastMediaCount = nil
                    if autoPhotoPending {
                        stopAutomaticPhoto()
                        autoPhotoStatus = "안경 연결이 끊겼습니다."
                    } else {
                        leaveTemporaryPhotoWiFi()
                    }
                    return
                }
                defer { lastMediaCount = count }
                guard autoPhotoEnabled, let prior = lastMediaCount,
                      count > prior, count - prior == 1 else { return }
                guard !autoPhotoPending, !photoImport.isBusy,
                      assistant.status == .idle else {
                    autoPhotoStatus = "새 파일은 감지했지만 다른 작업 중이라 자동 가져오기를 시작하지 못했습니다."
                    return
                }
                autoPhotoPending = true
                postPhotoWiFiNotice = ""
                photoImport.clearPreview()
                autoPhotoStatus = "새 파일 1개 감지 · 안경 Wi-Fi를 켜는 중…"
                ble.log("AUTO 파일 수 \(prior) → \(count): 안경 Wi-Fi 준비 시작")
                autoPhotoTask = Task { await prepareAutomaticPhoto() }
            }
            .onChange(of: photoImport.status) { status in
                if !photoImport.isBusy && autoPhotoPending
                    && !status.hasPrefix("안경 파일 저장 완료") {
                    autoPhotoStatus = "자동 가져오기에 실패했습니다: " + photoImport.status
                    leaveTemporaryPhotoWiFi()
                    autoPhotoPending = false
                }
            }
            .onChange(of: photoImport.photoURL) { url in
                videoPlayer?.pause()
                videoPlayer = nil
                guard let url = url else { return }
                let isVideo = M88PhotoRules.isMP4Name(url.lastPathComponent)
                if isVideo { videoPlayer = AVPlayer(url: url) }
                let shouldListen = autoPhotoPending
                if shouldListen {
                    if temporaryPhotoSSID != nil {
                        leaveTemporaryPhotoWiFi()
                        postPhotoWiFiNotice = "사진 전송을 마쳐 앱이 연결했던 안경 Wi-Fi를 해제했습니다."
                    } else {
                        postPhotoWiFiNotice = "설정에서 직접 연결한 안경 Wi-Fi는 앱이 해제할 수 없습니다. 다른 앱의 인터넷이 끊기면 안경 Wi-Fi 연결을 해제해 주세요."
                    }
                    autoPhotoStatus = isVideo
                        ? "동영상을 받았습니다. ‘듣는 중’이 뜨면 무엇이 보이는지 물어보세요."
                        : "사진을 받았습니다. ‘듣는 중’이 뜨면 안경에 질문해 주세요."
                    autoPhotoPending = false
                }
                if shouldListen {
                    assistant.startListening(apiKey: apiKey, model: modelName, photoURL: url)
                }
            }
        }
    }

    @MainActor
    private func prepareAutomaticPhoto() async {
        let ssid = ble.expectedPhotoSSID
        // This address was advertised by this specific device in the successful import log.
        let knownAddress = ble.photoServerIP ?? (ssid == "M88-D182" ? "192.168.48.1" : nil)
        if let address = knownAddress,
           (try? await M88WiFiGateway.waitFor(address, seconds: 1)) != nil {
            guard !Task.isCancelled else { return }
            receiveAutomaticPhoto(address)
            return
        }
        guard !Task.isCancelled else { return }
        ble.openPhotoWiFi()
        autoPhotoStatus = "안경 Wi-Fi 연결 대기 중…"
        // A unit with an already active hotspot may omit its BLE ready reply.
        if let ssid, let address = knownAddress {
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                if (try? await M88WiFiGateway.waitFor(address, seconds: 1)) == nil {
                    try Task.checkCancellation()
                    let configuration = NEHotspotConfiguration(
                        ssid: ssid, passphrase: "12345678", isWEP: false
                    )
                    configuration.joinOnce = true
                    try await NEHotspotConfigurationManager.shared.apply(configuration)
                    if Task.isCancelled {
                        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
                        return
                    }
                    temporaryPhotoSSID = ssid
                }
            } catch is CancellationError {
                return
            } catch {
                let failure = error as NSError
                ble.log("AUTO iOS Wi-Fi 연결 요청 결과: \(failure.domain) \(failure.code)")
                autoPhotoStatus = "iOS가 앱의 Wi-Fi 연결 요청을 처리하지 못했습니다. 저장된 안경 Wi-Fi 연결을 기다립니다."
            }
        }
        guard !Task.isCancelled else { return }
        for _ in 0..<24 where knownAddress == nil && ble.photoServerIP == nil {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
        }
        guard let address = ble.photoServerIP ?? knownAddress else {
            autoPhotoStatus = "안경에서 사진 서버 주소를 받지 못했습니다."
            autoPhotoPending = false
            return
        }
        receiveAutomaticPhoto(address)
    }

    @MainActor
    private func receiveAutomaticPhoto(_ address: String) {
        guard let deviceID = ble.connectedPeripheral?.identifier else {
            autoPhotoStatus = "안경 연결이 끊겼습니다."
            leaveTemporaryPhotoWiFi()
            autoPhotoPending = false
            return
        }
        ble.log("AUTO 안경 Wi-Fi 경로 확인 후 사진 수신: \(address)")
        photoImport.receive(advertisedIP: address, waitForWiFi: true, automaticDeviceID: deviceID) { message in
            ble.log(message)
        }
    }

    private func leaveTemporaryPhotoWiFi() {
        if let ssid = temporaryPhotoSSID {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            temporaryPhotoSSID = nil
        }
    }

    @MainActor
    private func stopAutomaticPhoto() {
        autoPhotoTask?.cancel()
        autoPhotoTask = nil
        photoImport.cancel()
        leaveTemporaryPhotoWiFi()
        autoPhotoPending = false
    }

    private var photoImportSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("안경 사진·동영상 가져오기").font(.headline)
            Toggle("촬영 후 자동 가져오기", isOn: $autoPhotoEnabled)
            Text(autoPhotoStatus).font(.caption).textSelection(.enabled)
            Text("사진은 앞 버튼 한 번. 동영상은 뒤 버튼으로 촬영을 시작하고 다시 눌러 끝내세요. 10MB 이하의 짧은 MP4를 가져올 수 있습니다.")
                .font(.caption).foregroundColor(.secondary)
            Button(ble.isOpeningPhotoWiFi ? "안경 Wi-Fi 준비 중…" : "① 안경 Wi-Fi 켜기") {
                ble.openPhotoWiFi()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!ble.canQueryMediaFiles || ble.isOpeningPhotoWiFi
                      || ble.isQueryingMediaFiles || autoPhotoPending || photoImport.isBusy || assistant.status != .idle)
            Text(ble.photoWiFiText).font(.caption).textSelection(.enabled)
            if ble.photoWiFiReady {
                Text("② 아이폰 설정 → Wi-Fi에서 안경 네트워크 선택")
                    .font(.subheadline.bold())
                if let ssid = ble.expectedPhotoSSID {
                    Text("예상 이름: " + ssid).textSelection(.enabled)
                } else {
                    Text("예상 이름: M88-로 시작하는 네트워크")
                }
                Text("제조사 기본 Wi-Fi 암호: 12345678").textSelection(.enabled)
                Text("인터넷 연결 없음으로 표시될 수 있습니다. 안경 Wi-Fi에 연결한 뒤 이 앱으로 돌아와 주세요.")
                    .font(.caption).foregroundColor(.secondary)
                Button("③ 연결했어요 · 최신 파일 받기") {
                    photoImport.receive(advertisedIP: ble.photoServerIP) { message in ble.log(message) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(photoImport.isBusy || assistant.status != .idle)
            }
            if photoImport.isBusy {
                ProgressView()
                Button("사진 가져오기 취소") { photoImport.cancel() }
            }
            Text(photoImport.status).font(.caption).textSelection(.enabled)
            if let image = photoImport.preview {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxHeight: 320).accessibilityLabel("안경에서 받은 사진")
            }
            if let videoPlayer, assistant.status == .idle {
                VideoPlayer(player: videoPlayer)
                    .frame(height: 220)
                    .accessibilityLabel("안경에서 받은 동영상")
            }
            if photoImport.photoURL != nil {
                if !postPhotoWiFiNotice.isEmpty {
                    Text(postPhotoWiFiNotice).font(.caption).foregroundColor(.secondary)
                }
                Text("안경에 질문하면 받은 사진 또는 동영상과 질문을 함께 보냅니다.")
                    .font(.caption)
                Text(assistant.status.rawValue).font(.caption)
                if !assistant.answerText.isEmpty {
                    Text(assistant.answerText).textSelection(.enabled)
                    HStack {
                        Text("안경 스피커 선택").font(.subheadline)
                        Spacer()
                        M88SpeakerPicker {
                            guard assistant.status == .idle else { return }
                            assistant.replayPhotoAnswer()
                        }
                        .frame(width: 44, height: 44)
                        .disabled(assistant.status != .idle)
                    }
                }
                if !assistant.errorMessage.isEmpty {
                    Text(assistant.errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                }
                Button(assistant.answerText.isEmpty ? "받은 파일 설명 듣기" : "저장된 답변 읽기") {
                    guard let url = photoImport.photoURL else { return }
                    if assistant.answerText.isEmpty {
                        assistant.describePhoto(at: url, apiKey: apiKey)
                    } else {
                        assistant.replayPhotoAnswer()
                    }
                }
                .disabled(assistant.status != .idle || photoImport.isBusy)
            }
            if let url = photoImport.photoURL {
                ShareLink(item: url) {
                    Label("받은 파일 공유·저장", systemImage: "square.and.arrow.up")
                }
            }
            Text("가져온 안경 파일은 미리보기에서 확인할 수 있습니다.")
                .font(.caption).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(Color(.secondarySystemBackground)).cornerRadius(12)
    }

    private var connectionSection: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(
                    ble.connectedPeripheral != nil
                    ? "M88 BLE 연결됨"
                    : ble.stateText
                )
                .font(.headline)
                .foregroundColor(
                    ble.connectedPeripheral != nil
                    ? .green
                    : .secondary
                )
            }

            Spacer()

            if ble.connectedPeripheral != nil {
                Button("연결 해제") {
                    ble.disconnect()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else if ble.isConnecting {
                Button("연결 시도 취소") {
                    ble.disconnect()
                }
                .buttonStyle(.bordered)
            } else {
                Button(
                    ble.isScanning
                    ? "검색 중지"
                    : "안경 검색"
                ) {
                    if ble.isScanning {
                        ble.stopScan()
                    } else {
                        ble.startScan()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(
            Color(.secondarySystemBackground)
        )
        .cornerRadius(12)
    }

    private var deviceSection: some View {
        VStack(spacing: 6) {
            ForEach(ble.devices) { device in
                Button {
                    ble.connect(to: device)
                } label: {
                    HStack {
                        Text(device.name)
                            .font(.subheadline.bold())

                        Spacer()

                        if device.rssi == 0 {
                            Text("기존 기기")
                                .font(.caption)
                        } else {
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                        }
                    }
                    .padding(10)
                    .background(
                        Color(.tertiarySystemBackground)
                    )
                    .cornerRadius(8)
                }
                .disabled(ble.isConnecting)
            }
        }
    }

    private var diagnosticSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("진단 로그")
                .font(.headline)

            Toggle(
                "사진 진단 모드",
                isOn: $ble.photoDiagnosticMode
            )
            .disabled(assistant.status != .idle)

            Text(
                "켜짐: 안경의 전체 수신 데이터를 기록합니다. "
                + "버튼에 의한 AI 자동 호출은 중지합니다. "
                + "미확인 촬영·초기화 명령은 보내지 않습니다."
            )
            .font(.caption)
            .foregroundColor(.secondary)

            Button("촬영 시험 시각 표시") {
                ble.markDiagnosticEvent()
            }
            .buttonStyle(.bordered)

            ShareLink(item: ble.diagnosticLogURL) {
                Label(
                    "진단 로그 파일 공유",
                    systemImage: "square.and.arrow.up"
                )
            }

            Button("화면의 최근 로그 복사") {
                UIPasteboard.general.string =
                    ble.logs.joined(separator: "\n")
            }

            Text(
                "공유 파일: 이번 실행의 전체 기록, 최대 10MB\n"
                + "화면 버퍼: 최근 200줄"
            )
            .font(.caption)
            .foregroundColor(.secondary)

            if !ble.diagnosticFileError.isEmpty {
                Text(ble.diagnosticFileError)
                    .foregroundColor(.red)
                    .font(.caption)
            }

            Divider()

            Text("최근 수신 로그")
                .font(.caption.bold())
                .foregroundColor(.secondary)

            ForEach(
                Array(
                    ble.logs.suffix(12).enumerated()
                ),
                id: \.offset
            ) { item in
                Text(item.element)
                    .font(
                        .system(
                            .caption2,
                            design: .monospaced
                        )
                    )
                    .textSelection(.enabled)
            }
        }
        .frame(
            maxWidth: .infinity,
            alignment: .leading
        )
        .padding()
        .background(
            Color(.secondarySystemBackground)
        )
        .cornerRadius(12)
    }

    private var mediaFileQuerySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("사진 전송 진단").font(.headline)
            Text("제조사 규격에 따른 저장 파일 수 조회를 시험합니다.")
                .font(.caption).foregroundColor(.secondary)
            if let count = ble.storedMediaFileCount {
                Text("안경 저장 파일: \(count)개")
                    .font(.headline)
            } else {
                Text("안경 저장 파일: 아직 확인되지 않음")
                    .font(.subheadline)
            }
            Button(ble.isQueryingMediaFiles ? "응답 기다리는 중…" : "안경 파일 수 확인") {
                ble.queryStoredMediaFiles()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!ble.canQueryMediaFiles
                      || ble.isQueryingMediaFiles
                      || ble.isOpeningPhotoWiFi || photoImport.isBusy
                      || assistant.status != .idle)
            Text(ble.mediaFileQueryText).font(.caption)
                .textSelection(.enabled)
            Text("개수에는 사진·영상·녹음이 함께 포함될 수 있습니다.")
                .font(.caption).foregroundColor(.secondary)
            ShareLink(item: ble.diagnosticLogURL) {
                Label("진단 로그 파일 공유", systemImage: "square.and.arrow.up")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var audioTestSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("안경 음성 시험").font(.headline)
            Text("안경 오디오 이름: Headset")
            Text("API 키 없이 말한 내용을 글자로 확인하고 안경으로 다시 듣습니다. 사진 진단 모드를 켠 채 사용할 수 있습니다.")
                .font(.caption).foregroundColor(.secondary)
            Button(assistant.status == .listening && assistant.isLocalAudioTest
                   ? "말하기 끝내기" : "안경 마이크·스피커 시험") {
                assistant.startAudioTest()
            }
            .buttonStyle(.borderedProminent)
            .disabled(assistant.status != .idle
                      && !(assistant.status == .listening && assistant.isLocalAudioTest))
            Text(assistant.status.rawValue).font(.caption)
            Text(assistant.routeText).font(.caption)
            if !assistant.questionText.isEmpty {
                Text("인식한 말: " + assistant.questionText)
                    .textSelection(.enabled)
            }
            if !assistant.errorMessage.isEmpty {
                Text(assistant.errorMessage).font(.caption).foregroundColor(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var apiSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Gemini API 설정")
                .font(.subheadline.bold())

            Text(
                "사진 진단 로그 수집에는 API 키가 필요하지 않습니다."
            )
            .font(.caption)
            .foregroundColor(.secondary)

            SecureField(
                "Gemini API 키",
                text: $apiKey
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)

            Text("자동: Gemini 3.8 Flash 우선 · 503일 때 Gemini 4 Hydrogen")
                .font(.caption)
        }
        .padding()
        .background(
            Color(.secondarySystemBackground)
        )
        .cornerRadius(12)
    }

    private var assistantSection: some View {
        VStack(spacing: 12) {
            Text("안경 AI 비서").font(.headline)
            HStack {
                Text("안경 스피커 선택")
                Spacer()
                M88SpeakerPicker {}
                    .frame(width: 44, height: 44)
            }
            Button("스피커 소리 확인") { assistant.testGlassesSpeaker() }
                .disabled(assistant.status != .idle)
            Text(assistant.status.rawValue)
                .font(.headline)
                .foregroundColor(
                    assistant.status == .listening
                    ? .red
                    : .blue
                )

            Text(assistant.routeText)
                .font(.caption)
                .foregroundColor(.secondary)

            Button {
                assistant.toggleListening(
                    apiKey: apiKey,
                    model: modelName,
                    photoURL: photoImport.photoURL
                )
            } label: {
                Text(assistantButtonTitle)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(
                assistant.status == .listening
                ? .red
                : .blue
            )
            .disabled(assistant.status == .preparing || assistant.status == .thinking)
            Text(photoImport.photoURL == nil ? "안경 마이크로 일반 질문을 합니다." : "안경 마이크의 질문과 현재 사진 또는 동영상을 함께 사용합니다.")
                .font(.caption).foregroundColor(.secondary)

            if !assistant.errorMessage.isEmpty {
                Text(assistant.errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .frame(
                        maxWidth: .infinity,
                        alignment: .leading
                    )
            }

            if !assistant.questionText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("내 질문")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)

                    Text(assistant.questionText)
                }
                .frame(
                    maxWidth: .infinity,
                    alignment: .leading
                )
                .padding(10)
                .background(
                    Color(.tertiarySystemBackground)
                )
                .cornerRadius(8)
            }

            if !assistant.answerText.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Gemini 답변")
                        .font(.caption.bold())
                        .foregroundColor(.blue)

                    Text(assistant.answerText)
                }
                .frame(
                    maxWidth: .infinity,
                    alignment: .leading
                )
                .padding(10)
                .background(
                    Color.blue.opacity(0.1)
                )
                .cornerRadius(8)
            }
        }
        .padding()
        .background(
            Color(.secondarySystemBackground)
        )
        .cornerRadius(12)
    }

    private var assistantButtonTitle: String {
        switch assistant.status {
        case .preparing:
            return "안경 오디오 연결 확인 중"

        case .idle:
            return "안경으로 질문하기"

        case .listening:
            return "질문 끝내기"

        case .thinking:
            return "답변 생성 중"

        case .speaking:
            return "읽기 중지"
        }
    }
}
