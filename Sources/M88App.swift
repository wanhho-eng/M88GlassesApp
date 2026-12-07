import SwiftUI
import CoreBluetooth
import Speech
import AVFoundation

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

// MARK: - BLE Manager
final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var stateText: String = "블루투스 초기화 중..."
    @Published var isScanning: Bool = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectedPeripheral: CBPeripheral?
    @Published var logs: [String] = []

    var onButtonPressed: (() -> Void)?

    private var centralManager: CBCentralManager!
    private var discoveredMap: [UUID: DiscoveredDevice] = [:]
    private var connectedAt: Date?

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "[\(formatter.string(from: Date()))] \(message)"
        DispatchQueue.main.async {
            self.logs.append(line)
            if self.logs.count > 100 { self.logs.removeFirst() }
        }
    }

    func startScan() {
        guard centralManager.state == .poweredOn else {
            log("블루투스가 꺼져 있습니다.")
            return
        }
        discoveredMap.removeAll()
        devices.removeAll()
        isScanning = true
        centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        log("M88 안경 검색 시작...")
    }

    func stopScan() {
        centralManager.stopScan()
        isScanning = false
    }

    func connect(to device: DiscoveredDevice) {
        stopScan()
        log("연결 시도: \(device.name)")
        centralManager.connect(device.peripheral, options: nil)
    }

    func disconnect() {
        guard let p = connectedPeripheral else { return }
        centralManager.cancelPeripheralConnection(p)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: stateText = "블루투스 준비 완료"
        case .poweredOff: stateText = "블루투스 꺼짐"
        case .unauthorized: stateText = "블루투스 권한 필요"
        default: stateText = "상태 확인 중..."
        }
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
        connectedAt = Date()
        DispatchQueue.main.async {
            self.connectedPeripheral = peripheral
        }
        peripheral.delegate = self
        log("연결 성공: \(peripheral.name ?? "M88")")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectedAt = nil
        DispatchQueue.main.async {
            self.connectedPeripheral = nil
        }
        log("연결 해제됨")
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for char in chars {
            if char.uuid.uuidString.uppercased() == "33F4" {
                peripheral.setNotifyValue(true, for: char)
                log("버튼 신호(33F4) 수신 대기 중")
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let uuid = characteristic.uuid.uuidString.uppercased()

        if uuid == "33F4", data[0] == 0x54 {
            // 연결 직후 4초간 들어오는 초기 상태 패킷 무시
            if let connectedAt = connectedAt, Date().timeIntervalSince(connectedAt) < 4.0 {
                return
            }
            let hex = data.prefix(3).map { String(format: "%02X", $0) }.joined(separator: " ")
            log("★ 안경 버튼 감지 (\(hex))")
            DispatchQueue.main.async {
                self.onButtonPressed?()
            }
        }
    }
}

// MARK: - Voice & Gemini Assistant Manager
final class AssistantManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    enum Status: String {
        case idle = "대기 중 (안경 버튼을 누르세요)"
        case listening = "듣는 중... 말씀하세요"
        case thinking = "Gemini가 답변 생성 중..."
        case speaking = "답변을 읽어주는 중..."
    }

    @Published var status: Status = .idle
    @Published var questionText: String = ""
    @Published var answerText: String = ""
    @Published var errorMessage: String = ""

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let synthesizer = AVSpeechSynthesizer()
    private var silenceTimer: Timer?

    private var currentApiKey: String = ""
    private var currentModel: String = "gemini-2.5-flash"

    override init() {
        super.init()
        synthesizer.delegate = self
        requestPermissions()
    }

    func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { _ in }
        AVAudioSession.sharedInstance().requestRecordPermission { _ in }
    }

    func toggleListening(apiKey: String, model: String) {
        if status == .listening {
            finishListeningAndAsk()
        } else if status == .speaking {
            synthesizer.stopSpeaking(at: .immediate)
            status = .idle
        } else if status == .idle {
            startListening(apiKey: apiKey, model: model)
        }
    }

    func startListening(apiKey: String, model: String) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            errorMessage = "먼저 상단에 Gemini API 키를 입력해 주세요."
            return
        }

        currentApiKey = trimmedKey
        currentModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = ""
        questionText = ""

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        stopAudioEngine()

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorMessage = "오디오 설정 오류: \(error.localizedDescription)"
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            errorMessage = "마이크 시작 오류: \(error.localizedDescription)"
            return
        }

        DispatchQueue.main.async {
            self.status = .listening
        }

        // 8초 동안 아무 말도 없으면 자동 종료
        resetSilenceTimer(seconds: 8.0)

        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            if let result = result {
                let text = result.bestTranscription.formattedString
                DispatchQueue.main.async {
                    self.questionText = text
                    // 말이 인식되면 2.5초 침묵 후 자동 전송
                    self.resetSilenceTimer(seconds: 2.5)
                }
            }
            if error != nil {
                DispatchQueue.main.async {
                    if self.status == .listening {
                        self.finishListeningAndAsk()
                    }
                }
            }
        }
    }

    private func resetSilenceTimer(seconds: TimeInterval) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.finishListeningAndAsk()
        }
    }

    func finishListeningAndAsk() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        stopAudioEngine()

        let prompt = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            DispatchQueue.main.async {
                self.status = .idle
                self.errorMessage = "인식된 음성이 없습니다. 다시 시도해 주세요."
            }
            return
        }

        askGemini(prompt: prompt)
    }

    private func stopAudioEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func askGemini(prompt: String) {
        DispatchQueue.main.async {
            self.status = .thinking
            self.answerText = ""
        }

        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(currentModel):generateContent?key=\(currentApiKey)"
        guard let url = URL(string: urlString) else {
            DispatchQueue.main.async {
                self.status = .idle
                self.errorMessage = "잘못된 모델명 또는 URL입니다."
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "contents": [
                [
                    "parts": [
                        ["text": "스마트 안경 음성 비서로서 핵심만 간결하고 자연스러운 한국어 구어체로 2~3문장 이내로 답해줘. 질문: \(prompt)"]
                    ]
                ]
            ]
        ]

        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async {
                    self.status = .idle
                    self.errorMessage = "네트워크 오류: \(error.localizedDescription)"
                }
                return
            }

            guard let data = data else { return }

            do {
                if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let candidates = json["candidates"] as? [[String: Any]],
                   let content = candidates.first?["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]],
                   let text = parts.first?["text"] as? String {
                    let cleanText = text.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    DispatchQueue.main.async {
                        self.answerText = cleanText
                        self.speak(cleanText)
                    }
                } else {
                    let raw = String(data: data, encoding: .utf8) ?? "응답 파싱 실패"
                    DispatchQueue.main.async {
                        self.status = .idle
                        self.errorMessage = "API 오류: \(raw.prefix(150))"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.status = .idle
                    self.errorMessage = "응답 처리 오류: \(error.localizedDescription)"
                }
            }
        }.resume()
    }

    private func speak(_ text: String) {
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetooth, .allowBluetoothA2DP])
            try audioSession.setActive(true)
        } catch {}

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ko-KR")
        utterance.rate = 0.52
        status = .speaking
        synthesizer.speak(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.status = .idle
        }
    }
}

// MARK: - Main UI
struct ContentView: View {
    @StateObject private var ble = BLEManager()
    @StateObject private var assistant = AssistantManager()

    @AppStorage("gemini_api_key") private var apiKey: String = ""
    @AppStorage("gemini_model") private var modelName: String = "gemini-2.5-flash"

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 14) {
                    // 1. BLE 연결 영역
                    HStack {
                        VStack(alignment: .leading) {
                            Text(ble.connectedPeripheral != nil ? "M88 연결됨" : ble.stateText)
                                .font(.headline)
                                .foregroundColor(ble.connectedPeripheral != nil ? .green : .secondary)
                        }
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
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    if ble.connectedPeripheral == nil && !ble.devices.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(ble.devices.prefix(6)) { device in
                                Button {
                                    ble.connect(to: device)
                                } label: {
                                    HStack {
                                        Text(device.name).font(.subheadline.bold())
                                        Spacer()
                                        Text("\(device.rssi) dBm").font(.caption).foregroundColor(.blue)
                                    }
                                    .padding(10)
                                    .background(Color(.tertiarySystemBackground))
                                    .cornerRadius(8)
                                }
                            }
                        }
                    }

                    // 2. Gemini API 설정
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Gemini API 설정").font(.subheadline.bold())
                        SecureField("Gemini API 키 붙여넣기", text: $apiKey)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("모델명 (예: gemini-2.5-flash)", text: $modelName)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    // 3. AI 비서 상태 및 수동 버튼
                    VStack(spacing: 12) {
                        Text(assistant.status.rawValue)
                            .font(.headline)
                            .foregroundColor(assistant.status == .listening ? .red : .blue)

                        Button {
                            assistant.toggleListening(apiKey: apiKey, model: modelName)
                        } label: {
                            Text(assistant.status == .listening ? "질문 끝내기" : (assistant.status == .speaking ? "읽기 중지" : "직접 말하기 테스트"))
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(assistant.status == .listening ? .red : .blue)

                        if !assistant.errorMessage.isEmpty {
                            Text(assistant.errorMessage)
                                .font(.caption)
                                .foregroundColor(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if !assistant.questionText.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("내 질문").font(.caption.bold()).foregroundColor(.secondary)
                                Text(assistant.questionText).font(.body)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color(.tertiarySystemBackground))
                            .cornerRadius(8)
                        }

                        if !assistant.answerText.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Gemini 답변").font(.caption.bold()).foregroundColor(.blue)
                                Text(assistant.answerText).font(.body)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.blue.opacity(0.1))
                            .cornerRadius(8)
                        }
                    }
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    // 4. 간단 로그
                    VStack(alignment: .leading, spacing: 4) {
                        Text("연결 로그").font(.caption.bold()).foregroundColor(.secondary)
                        ForEach(ble.logs.suffix(6), id: \.self) { line in
                            Text(line).font(.system(.caption2, design: .monospaced))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                }
                .padding()
            }
            .navigationTitle("M88 AI 비서 V3")
            .onAppear {
                ble.onButtonPressed = {
                    assistant.toggleListening(apiKey: apiKey, model: modelName)
                }
            }
        }
    }
}
