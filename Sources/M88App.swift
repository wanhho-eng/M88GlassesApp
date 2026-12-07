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

final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var stateText: String = "블루투스 초기화 중..."
    @Published var isScanning: Bool = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectedPeripheral: CBPeripheral?
    @Published var logs: [String] = []

    private var centralManager: CBCentralManager!
    private var discoveredMap: [UUID: DiscoveredDevice] = [:]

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
        DispatchQueue.main.async {
            self.connectedPeripheral = peripheral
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
        DispatchQueue.main.async {
            self.connectedPeripheral = nil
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
            var props: [String] = []
            if char.properties.contains(.read) { props.append("READ") }
            if char.properties.contains(.write) { props.append("WRITE") }
            if char.properties.contains(.writeWithoutResponse) { props.append("WRITE_NO_RESP") }
            if char.properties.contains(.notify) { props.append("NOTIFY") }
            if char.properties.contains(.indicate) { props.append("INDICATE") }
            log("    [Char] \(service.uuid.uuidString) -> \(char.uuid.uuidString) (\(props.joined(separator: ", ")))")

            if char.properties.contains(.notify) || char.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("NOTIFY 구독 실패(\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
        } else {
            log("NOTIFY 구독 성공: \(characteristic.uuid.uuidString) (isNotifying=\(characteristic.isNotifying))")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            log("수신 오류(\(characteristic.uuid.uuidString)): \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value else { return }
        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        log("RX [\(characteristic.uuid.uuidString)] (\(data.count)B): \(hex)")
    }
}

struct ContentView: View {
    @StateObject private var ble = BLEManager()
    @State private var copiedAlert = false

    var body: some View {
        NavigationView {
            VStack(spacing: 10) {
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
                    .frame(maxHeight: 240)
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
            .navigationTitle("M88 BLE 진단앱 V1")
            .alert("로그 복사 완료", isPresented: $copiedAlert) {
                Button("확인", role: .cancel) {}
            } message: {
                Text("진단 로그가 클립보드에 복사되었습니다.")
            }
        }
    }
}
