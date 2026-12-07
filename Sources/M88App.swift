import SwiftUI
import CoreBluetooth

@main
struct M88GlassesApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    let name: String
    let rssi: Int
}

enum WriteTarget: String, CaseIterable, Identifiable {
    case c33F3 = "33F3"
    case cEA02 = "EA02"
    case cEA05 = "EA05"
    case cEA06 = "EA06"
    var id: String { rawValue }
}

final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var stateText: String = "블루투스 초기화 중..."
    @Published var isScanning: Bool = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectedPeripheral: CBPeripheral?
    @Published var lastEventText: String = "대기 중 (안경 버튼을 눌러보세요)"
    @Published var logs: [String] = []

    private var centralManager: CBCentralManager!
    private var discoveredMap: [UUID: DiscoveredDevice] = [:]
    private var charsByUUID: [String: CBCharacteristic] = [:]

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        DispatchQueue.main.async {
            self.logs.append(line)
        }
    }

    func startScan() {
        guard centralManager.state == .poweredOn else {
            log("블루투스가 켜져 있지 않습니다.")
            return
        }
        discoveredMap.removeAll()
        devices.removeAll()
        isScanning = true
        centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        log("BLE 기기 검색 시작...")
    }

    func stopScan() {
        centralManager.stopScan()
        isScanning = false
        log("BLE 기기 검색 중지")
    }

    func connect(to device: DiscoveredDevice) {
        stopScan()
        log("연결 시도: \(device.name) (\(device.id.uuidString))")
        centralManager.connect(device.peripheral, options: nil)
    }

    func disconnect() {
        guard let p = connectedPeripheral else { return }
        log("연결 해제 요청: \(p.name ?? "Unknown")")
        centralManager.cancelPeripheralConnection(p)
    }

    func clearLogs() {
        logs.removeAll()
    }

    func readFA00Registers() {
        guard let p = connectedPeripheral else {
            log("먼저 안경을 연결해 주세요.")
            return
        }
        for uuid in ["EA05", "EA06"] {
            if let char = charsByUUID[uuid] {
                log("READ 요청 -> [\(uuid)]")
                p.readValue(for: char)
            } else {
                log("특성 없음: \(uuid)")
            }
        }
    }

    func sendHex(_ rawHex: String, target: WriteTarget, padTo20: Bool) {
        guard let p = connectedPeripheral else {
            log("먼저 안경을 연결해 주세요.")
            return
        }
        guard let char = charsByUUID[target.rawValue] else {
            log("전송 실패: 특성 [\(target.rawValue)]을 찾지 못했습니다.")
            return
        }

        let cleaned = rawHex
            .replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty, cleaned.count % 2 == 0 else {
            log("HEX 형식 오류: 2자리씩 짝수로 입력해 주세요.")
            return
        }

        var bytes: [UInt8] = []
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let nextIndex = cleaned.index(index, offsetBy: 2)
            let byteStr = String(cleaned[index..<nextIndex])
            guard let byte = UInt8(byteStr, radix: 16) else {
                log("HEX 변환 오류: '\(byteStr)'")
                return
            }
            bytes.append(byte)
            index = nextIndex
        }

        if padTo20 && bytes.count < 20 {
            bytes.append(contentsOf: Array(repeating: 0x00, count: 20 - bytes.count))
        }

        let payload = Data(bytes)
        let hexPreview = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        log("TX [\(target.rawValue)] (\(bytes.count)B): \(hexPreview)")
        p.writeValue(payload, for: char, type: .withResponse)
    }

    // MARK: - CBCentralManagerDelegate
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: stateText = "블루투스 켜짐 (준비 완료)"
        case .poweredOff: stateText = "블루투스 꺼짐 (설정에서 켜주세요)"
        case .unauthorized: stateText = "블루투스 권한 거부됨"
        case .unsupported: stateText = "BLE 미지원 기기"
        default: stateText = "상태 확인 중..."
        }
        log("BLE 상태 변경: \(stateText)")
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "이름 없음"
        let item = DiscoveredDevice(id: peripheral.identifier, peripheral: peripheral, name: name, rssi: RSSI.intValue)
        discoveredMap[peripheral.identifier] = item
        DispatchQueue.main.async {
            self.devices = self.discoveredMap.values.sorted {
                if ($0.name != "이름 없음") != ($1.name != "이름 없음") {
                    return $0.name != "이름 없음"
                }
                return $0.rssi > $1.rssi
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        charsByUUID.removeAll()
        DispatchQueue.main.async {
            self.connectedPeripheral = peripheral
            self.lastEventText = "연결됨 (버튼 입력 대기 중)"
        }
        peripheral.delegate = self
        let withResp = peripheral.maximumWriteValueLength(for: .withResponse)
        let withoutResp = peripheral.maximumWriteValueLength(for: .withoutResponse)
        log("연결 성공: \(peripheral.name ?? "Unknown")")
        log("최대 쓰기 길이 - withResponse: \(withResp)B / withoutResponse: \(withoutResp)B")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("연결 실패: \(error?.localizedDescription ?? "알 수 없는 오류")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        charsByUUID.removeAll()
        DispatchQueue.main.async {
            self.connectedPeripheral = nil
            self.lastEventText = "연결 해제됨"
        }
        log("연결 해제됨: \(error?.localizedDescription ?? "정상 종료")")
    }

    // MARK: - CBPeripheralDelegate
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            log("서비스 검색 오류: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        log("서비스 \(services.count)개 발견")
        for service in services {
            log("  [Service] \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            log("특성 검색 오류(\(service.uuid.uuidString)): \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        for char in chars {
            let uuidKey = char.uuid.uuidString.uppercased()
            charsByUUID[uuidKey] = char

            var props: [String] = []
            if char.properties.contains(.read) { props.append("READ") }
            if char.properties.contains(.write) { props.append("WRITE") }
            if char.properties.contains(.writeWithoutResponse) { props.append("WRITE_NO_RESP") }
            if char.properties.contains(.notify) { props.append("NOTIFY") }
            if char.properties.contains(.indicate) { props.append("INDICATE") }
            log("    [Char] \(service.uuid.uuidString) -> \(uuidKey) (\(props.joined(separator: ", ")))")

            if char.properties.contains(.notify) || char.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("NOTIFY 구독 실패(\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
        } else {
            log("NOTIFY 구독 성공: \(characteristic.uuid.uuidString)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("TX 응답 오류[\(characteristic.uuid.uuidString)]: \(error.localizedDescription)")
        } else {
            log("TX 응답 확인[\(characteristic.uuid.uuidString)]: 기기 수신 완료")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("수신 오류(\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        let uuid = characteristic.uuid.uuidString.uppercased()
        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        log("RX [\(uuid)] (\(data.count)B): \(hex)")

        if uuid == "33F4", data.count >= 3, data[0] == 0x54 {
            let eventCode = String(format: "%02X %02X", data[1], data[2])
            let desc: String
            switch (data[1], data[2]) {
            case (0x06, 0x01): desc = "버튼 신호 A (54 06 01)"
            case (0x12, 0x04): desc = "버튼 신호 B (54 12 04)"
            default: desc = "이벤트 (54 \(eventCode))"
            }
            DispatchQueue.main.async {
                self.lastEventText = desc
            }
            log("★ [이벤트 감지] \(desc)")
        }
    }
}

struct ContentView: View {
    @StateObject private var ble = BLEManager()
    @State private var selectedTarget: WriteTarget = .c33F3
    @State private var hexInput: String = "01 00 01 00 01 00 01 00 02"
    @State private var padTo20: Bool = true
    @State private var copiedAlert = false

    var body: some View {
        NavigationView {
            VStack(spacing: 8) {
                HStack {
                    Text(ble.stateText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Spacer()
                    if ble.connectedPeripheral != nil {
                        Button("연결 해제") { ble.disconnect() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                    } else {
                        Button(ble.isScanning ? "검색 중지" : "안경 검색") {
                            ble.isScanning ? ble.stopScan() : ble.startScan()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal)

                if ble.connectedPeripheral == nil {
                    List(ble.devices) { device in
                        Button {
                            ble.connect(to: device)
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.name).font(.headline)
                                    Text(device.id.uuidString).font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                                Text("\(device.rssi) dBm").font(.caption).foregroundColor(.blue)
                            }
                        }
                    }
                    .frame(maxHeight: 200)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("최근 이벤트: \(ble.lastEventText)")
                            .font(.subheadline.bold())
                            .foregroundColor(.blue)

                        Picker("전송 대상", selection: $selectedTarget) {
                            ForEach(WriteTarget.allCases) { target in
                                Text(target.rawValue).tag(target)
                            }
                        }
                        .pickerStyle(.segmented)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                Button("EA05/06 읽기") {
                                    ble.readFA00Registers()
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.teal)

                                Button("AI응답(01..02)") {
                                    hexInput = "01 00 01 00 01 00 01 00 02"
                                    ble.sendHex(hexInput, target: selectedTarget, padTo20: padTo20)
                                }
                                .buttonStyle(.bordered)

                                Button("마이크(08..01)") {
                                    hexInput = "08 00 01 00 01 00 01 00 01"
                                    ble.sendHex(hexInput, target: selectedTarget, padTo20: padTo20)
                                }
                                .buttonStyle(.bordered)

                                Button("촬영(04..01)") {
                                    hexInput = "04 00 01 00 01 00 01 00 01"
                                    ble.sendHex(hexInput, target: selectedTarget, padTo20: padTo20)
                                }
                                .buttonStyle(.bordered)
                            }
                            .font(.caption)
                        }

                        HStack {
                            TextField("HEX 입력 (예: 01 00 01...)", text: $hexInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()

                            Toggle("20B", isOn: $padTo20)
                                .labelsHidden()
                            Text("20B")
                                .font(.caption2)

                            Button("전송") {
                                ble.sendHex(hexInput, target: selectedTarget, padTo20: padTo20)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(10)
                    .padding(.horizontal)
                }

                HStack {
                    Text("실시간 진단 로그 (\(ble.logs.count))").font(.headline)
                    Spacer()
                    Button("전체 복사") {
                        UIPasteboard.general.string = ble.logs.joined(separator: "\n")
                        copiedAlert = true
                    }
                    .buttonStyle(.bordered)
                    Button("지우기") { ble.clearLogs() }
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(ble.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal)
                }
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)
                .padding(.horizontal)
            }
            .navigationTitle("M88 BLE 진단앱 V2")
            .alert("로그 복사 완료", isPresented: $copiedAlert) {
                Button("확인", role: .cancel) {}
            } message: {
                Text("진단 로그가 클립보드에 복사되었습니다.")
            }
        }
    }
}
