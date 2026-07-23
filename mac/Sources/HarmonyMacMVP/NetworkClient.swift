import Foundation
import Network

@MainActor
final class NetworkClient: ObservableObject {
    enum Backend { case detecting, harmony, android }

    @Published var host: String {
        didSet { UserDefaults.standard.set(host, forKey: "phoneHost") }
    }
    @Published private(set) var status = "未连接"
    @Published private(set) var isConnected = false
    @Published private(set) var receivedFiles: [URL] = []
    @Published private(set) var controlStatus = "键鼠：正在检测HDC…"
    @Published private(set) var phoneAspect = 1260.0 / 2844.0
    @Published private(set) var phoneCornerRatio = 0.11
    @Published private(set) var performanceStatus = "等待视频统计"

    weak var renderer: H264DisplayView? {
        didSet { if renderer !== oldValue { configureRenderer() } }
    }

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.aplier.harmonymac.network", qos: .userInitiated)
    private var incoming = Data()
    private var receivingFileHandle: FileHandle?
    private var receivingFileURL: URL?
    private var reconnectTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?
    private var shouldReconnect = false
    private var consecutiveFailures = 0
    private var backend: Backend = .detecting
    private var androidDevice: ADBDeviceInfo?
    private var androidVideoBuffer = Data()
    private var androidPTS: UInt64 = 0
    private var androidRestartTask: Task<Void, Never>?
    private var inputTail: Task<Void, Never>?
    private var statsStartedAt = DispatchTime.now().uptimeNanoseconds
    private var statsFrames = 0
    private var statsBytes = 0
    private var pendingInputAt: UInt64?
    private var latestResponseMS: Double?
    private var lastSourcePTS: UInt64?

    init() {
        host = UserDefaults.standard.string(forKey: "phoneHost")
            ?? ProcessInfo.processInfo.environment["HARMONY_PHONE_HOST"]
            ?? "127.0.0.1"
        Task {
            controlStatus = await HDCController.shared.prepareWireless(host: host)
        }
    }

    func connect() {
        shouldReconnect = true
        reconnectTask?.cancel()
        androidRestartTask?.cancel()
        status = "正在检测手机…"
        Task {
            if let device = await ADBController.shared.prepareWireless(fallbackHost: host) {
                backend = .android
                androidDevice = device
                controlStatus = "键鼠：ADB\(device.isWireless ? "局域网" : "USB")控制"
                configureRenderer()
                await startAndroidStream()
            } else {
                backend = .harmony
                androidDevice = nil
                configureRenderer()
                controlStatus = await HDCController.shared.prepareWireless(host: host)
                startConnection()
            }
        }
    }

    private func startConnection() {
        let previous = connection
        connection = nil
        previous?.cancel()
        incoming.removeAll(keepingCapacity: true)
        closeReceivingFile()

        guard let port = NWEndpoint.Port(rawValue: 39876) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        let candidate = NWConnection(host: NWEndpoint.Host(host), port: port,
                                     using: NWParameters(tls: nil, tcp: tcp))
        connection = candidate
        isConnected = false
        status = "正在连接…"
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            Task { @MainActor in
                guard let self, let candidate, self.connection === candidate else { return }
                switch state {
                case .ready:
                    self.connectTimeoutTask?.cancel()
                    self.connectTimeoutTask = nil
                    self.reconnectTask?.cancel()
                    self.reconnectTask = nil
                    self.consecutiveFailures = 0
                    self.isConnected = true
                    self.status = "已连接"
                case .waiting:
                    self.status = "网络等待中，准备重连…"
                case .failed(let error):
                    self.connectTimeoutTask?.cancel()
                    self.connectTimeoutTask = nil
                    self.connection = nil
                    self.isConnected = false
                    self.consecutiveFailures += 1
                    self.status = "连接中断，正在重连…"
                    self.scheduleReconnect(after: 1.5, detail: error.localizedDescription)
                case .cancelled:
                    self.isConnected = false
                default:
                    break
                }
            }
        }
        candidate.start(queue: queue)
        receiveLoop(candidate)
        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { [weak self, weak candidate] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, let candidate,
                  self.connection === candidate, !self.isConnected else { return }
            self.connectTimeoutTask = nil
            self.connection = nil
            candidate.cancel()
            self.consecutiveFailures += 1
            self.status = "连接超时，正在重连…"
            self.scheduleReconnect(after: 1.0)
        }
    }

    func disconnect() {
        shouldReconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        androidRestartTask?.cancel()
        androidRestartTask = nil
        inputTail?.cancel()
        inputTail = nil
        Task {
            await ADBController.shared.stopScreenStream()
            await ADBController.shared.restoreUserInputMethod()
        }
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        connection?.cancel()
        connection = nil
        isConnected = false
        incoming.removeAll(keepingCapacity: true)
        closeReceivingFile()
        status = "已断开"
    }

    private func configureRenderer() {
        if let androidDevice, backend == .android {
            if abs(phoneAspect - androidDevice.aspectRatio) > 0.0001 {
                phoneAspect = androidDevice.aspectRatio
            }
            if abs(phoneCornerRatio - androidDevice.cornerRadiusRatio) > 0.0001 {
                phoneCornerRatio = androidDevice.cornerRadiusRatio
            }
            guard let renderer else { return }
            renderer.configureForAndroid(width: androidDevice.width, height: androidDevice.height,
                                         usesSnapshots: androidDevice.streamMode == .snapshots)
        } else {
            let harmonyAspect = 1260.0 / 2844.0
            if abs(phoneAspect - harmonyAspect) > 0.0001 { phoneAspect = harmonyAspect }
            if abs(phoneCornerRatio - 0.11) > 0.0001 { phoneCornerRatio = 0.11 }
            guard let renderer else { return }
            renderer.configureForHarmony()
        }
    }

    private func startAndroidStream() async {
        androidVideoBuffer.removeAll(keepingCapacity: true)
        androidPTS = 0
        let started = await ADBController.shared.startScreenStream(
            onH264: { [weak self] data, pts, isFrame in
                Task { @MainActor in
                    guard let self else { return }
                    if pts != nil {
                        self.androidPTS &+= isFrame ? 33_333 : 1
                        self.renderer?.enqueueH264(data, flags: 0, pts: self.androidPTS)
                        self.recordVideo(bytes: data.count, isFrame: isFrame, sourcePTS: pts)
                    } else {
                        self.consumeAndroidVideo(data)
                    }
                }
            },
            onSnapshot: { [weak self] data in
                Task { @MainActor in self?.renderer?.enqueueSnapshot(data) }
            },
            onVideoSize: { [weak self] width, height in
                Task { @MainActor in
                    guard let self, width > 0, height > 0 else { return }
                    let aspect = Double(width) / Double(height)
                    if abs(self.phoneAspect - aspect) > 0.0001 { self.phoneAspect = aspect }
                }
            },
            onExit: { [weak self] in
                Task { @MainActor in self?.androidStreamExited() }
            })
        isConnected = started
        status = started ? "已连接 · \(androidDevice?.model ?? "Android")" : "Android 投屏启动失败"
        if !started { scheduleAndroidRestart() }
    }

    private func androidStreamExited() {
        guard backend == .android else { return }
        isConnected = false
        status = "Android 投屏已中断，正在重连…"
        scheduleAndroidRestart()
    }

    private func scheduleAndroidRestart() {
        guard shouldReconnect, androidRestartTask == nil else { return }
        androidRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, self.shouldReconnect, self.backend == .android else { return }
            self.androidRestartTask = nil
            if let refreshed = await ADBController.shared.prepareWireless(fallbackHost: self.host) {
                self.androidDevice = refreshed
                self.configureRenderer()
                await self.startAndroidStream()
            } else {
                self.status = "等待 Android 调试连接…"
                self.scheduleAndroidRestart()
            }
        }
    }

    /// ADB screenrecord 输出 Annex-B H.264；按起始码整理为完整 NAL 后复用现有硬解码器。
    private func consumeAndroidVideo(_ data: Data) {
        androidVideoBuffer.append(data)
        let starts = annexBStarts(in: androidVideoBuffer)
        guard starts.count >= 2 else { return }
        if starts[0] > 0 { androidVideoBuffer.removeSubrange(0..<starts[0]) }
        let normalizedStarts = annexBStarts(in: androidVideoBuffer)
        guard normalizedStarts.count >= 2 else { return }
        for index in 0..<(normalizedStarts.count - 1) {
            let begin = normalizedStarts[index]
            let end = normalizedStarts[index + 1]
            guard end > begin else { continue }
            androidPTS &+= 16_667
            let nal = Data(androidVideoBuffer[begin..<end])
            renderer?.enqueueH264(nal, flags: 0, pts: androidPTS)
            let payloadIndex = nal.starts(with: [0, 0, 0, 1]) ? 4 : 3
            let type = nal.indices.contains(payloadIndex) ? nal[payloadIndex] & 0x1F : 0
            recordVideo(bytes: nal.count, isFrame: type == 1 || type == 5, sourcePTS: nil)
        }
        androidVideoBuffer.removeSubrange(0..<normalizedStarts.last!)
    }

    private func annexBStarts(in data: Data) -> [Int] {
        guard data.count >= 4 else { return [] }
        var result: [Int] = []
        var index = 0
        while index + 3 < data.count {
            if data[index] == 0, data[index + 1] == 0,
               data[index + 2] == 1 || (data[index + 2] == 0 && data[index + 3] == 1) {
                result.append(index)
                index += data[index + 2] == 1 ? 3 : 4
            } else {
                index += 1
            }
        }
        return result
    }

    private func recordVideo(bytes: Int, isFrame: Bool, sourcePTS: UInt64?) {
        if statsBytes == 0, statsFrames == 0 {
            performanceStatus = isFrame ? "已收到首帧" : "已收到视频配置"
        }
        statsBytes += bytes
        guard isFrame else { return }
        if let sourcePTS {
            guard sourcePTS != lastSourcePTS else { return }
            lastSourcePTS = sourcePTS
        }
        statsFrames += 1
        let now = DispatchTime.now().uptimeNanoseconds
        if let pendingInputAt {
            latestResponseMS = Double(now - pendingInputAt) / 1_000_000
            self.pendingInputAt = nil
        }
        let elapsed = Double(now - statsStartedAt) / 1_000_000_000
        guard elapsed >= 1 else { return }
        let fps = Double(statsFrames) / elapsed
        let mbps = Double(statsBytes * 8) / elapsed / 1_000_000
        let response = latestResponseMS.map { String(format: " · 响应 %.0fms", $0) } ?? ""
        performanceStatus = String(format: "%.1f FPS · %.2f Mbps", fps, mbps) + response
        statsStartedAt = now
        statsFrames = 0
        statsBytes = 0
    }

    private func scheduleReconnect(after seconds: Double, detail: String? = nil) {
        guard shouldReconnect, !isConnected, reconnectTask == nil else { return }
        if let detail, !detail.isEmpty { status = "连接中断，正在重连…" }
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.shouldReconnect, !self.isConnected else { return }
            self.reconnectTask = nil
            if self.consecutiveFailures >= 3 {
                self.status = "正在唤醒手机协同服务…"
                _ = await HDCController.shared.ensurePhoneAppRunning()
                self.consecutiveFailures = 0
                try? await Task.sleep(for: .milliseconds(600))
            }
            self.startConnection()
        }
    }

    private func receiveLoop(_ candidate: NWConnection) {
        candidate.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self, weak candidate] data, _, complete, error in
            Task { @MainActor in
                guard let self, let candidate, self.connection === candidate else { return }
                if let data, !data.isEmpty {
                    self.incoming.append(data)
                    self.consumePackets()
                }
                if complete || error != nil {
                    self.connectTimeoutTask?.cancel()
                    self.connectTimeoutTask = nil
                    self.connection = nil
                    self.isConnected = false
                    self.consecutiveFailures += 1
                    self.status = "连接中断，正在重连…"
                    self.scheduleReconnect(after: 1.5, detail: error?.localizedDescription)
                    return
                }
                self.receiveLoop(candidate)
            }
        }
    }

    private func consumePackets() {
        while incoming.count >= Packet.headerSize {
            let header = incoming.prefix(Packet.headerSize)
            guard let (type, flags, pts, length) = Packet.decodeHeader(Data(header)) else {
                incoming.removeAll()
                return
            }
            guard incoming.count >= Packet.headerSize + length else { return }
            let packetLength = Packet.headerSize + length
            let payload = incoming.subdata(in: Packet.headerSize..<packetLength)
            incoming.removeSubrange(0..<packetLength)
            handle(type: type, flags: flags, pts: pts, payload: payload)
        }
    }

    private func handle(type: PacketType, flags: UInt16, pts: UInt64, payload: Data) {
        switch type {
        case .video:
            renderer?.enqueueH264(payload, flags: flags, pts: pts)
        case .fileToMacBegin:
            beginReceivingFile(named: String(data: payload, encoding: .utf8) ?? "phone-file")
        case .fileToMacChunk:
            try? receivingFileHandle?.write(contentsOf: payload)
        case .fileToMacEnd:
            let url = receivingFileURL
            closeReceivingFile()
            if let url {
                receivedFiles.insert(url, at: 0)
                status = "已接收：\(url.lastPathComponent)"
            }
        default:
            break
        }
    }

    private func beginReceivingFile(named unsafeName: String) {
        closeReceivingFile()
        let name = unsafeName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HarmonyMacMVP", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var url = downloads.appendingPathComponent(name.isEmpty ? "phone-file" : name)
        if FileManager.default.fileExists(atPath: url.path) {
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            let suffix = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            url = downloads.appendingPathComponent("\(stem)-\(suffix)\(ext.isEmpty ? "" : ".\(ext)")")
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        receivingFileURL = url
        receivingFileHandle = try? FileHandle(forWritingTo: url)
    }

    private func closeReceivingFile() {
        try? receivingFileHandle?.close()
        receivingFileHandle = nil
        receivingFileURL = nil
    }

    func sendPointer(action: String, x: Double, y: Double, x2: Double? = nil, y2: Double? = nil,
                     duration: Int? = nil) {
        pendingInputAt = DispatchTime.now().uptimeNanoseconds
        var object: [String: Any] = ["action": action, "x": x, "y": y]
        if let x2 { object["x2"] = x2 }
        if let y2 { object["y2"] = y2 }
        if let duration { object["duration"] = duration }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let backend = backend
        enqueueInput { [weak self] in
            if backend == .android {
                _ = await ADBController.shared.sendPointer(action: action, x: x, y: y,
                                                            x2: x2, y2: y2, duration: duration)
                return
            }
            let handled = await HDCController.shared.sendPointer(action: action, x: x, y: y,
                                                                  x2: x2, y2: y2, duration: duration)
            if !handled { self?.send(Packet(type: .pointerControl, flags: 0, pts: 0, payload: data)) }
        }
    }

    func sendText(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        let backend = backend
        enqueueInput { [weak self] in
            if backend == .android {
                _ = await ADBController.shared.sendText(text)
                return
            }
            let handled = await HDCController.shared.sendText(text)
            if !handled { self?.send(Packet(type: .textControl, flags: 0, pts: 0, payload: data)) }
        }
    }

    func sendKey(_ command: RemoteKeyCommand) {
        pendingInputAt = DispatchTime.now().uptimeNanoseconds
        let backend = backend
        enqueueInput {
            switch command {
            case .key(let code):
                if backend == .android { _ = await ADBController.shared.sendHarmonyKey(code) }
                else { _ = await HDCController.shared.sendKey(code) }
            case .combination(let first, let second):
                if backend == .android { _ = await ADBController.shared.sendHarmonyCombination(first, second) }
                else { _ = await HDCController.shared.sendKeyCombination(first, second) }
            case .back:
                if backend == .android { _ = await ADBController.shared.sendBack() }
                else { _ = await HDCController.shared.sendBack() }
            }
        }
    }

    func goHome() {
        pendingInputAt = DispatchTime.now().uptimeNanoseconds
        let backend = backend
        enqueueInput {
            if backend == .android { _ = await ADBController.shared.sendHome() }
            else { _ = await HDCController.shared.sendHome() }
        }
    }

    func goBack() {
        pendingInputAt = DispatchTime.now().uptimeNanoseconds
        let backend = backend
        enqueueInput {
            if backend == .android { _ = await ADBController.shared.sendBack() }
            else { _ = await HDCController.shared.sendBack() }
        }
    }

    func showRecents() {
        pendingInputAt = DispatchTime.now().uptimeNanoseconds
        let backend = backend
        enqueueInput {
            if backend == .android { _ = await ADBController.shared.sendMultitask() }
            else { _ = await HDCController.shared.sendMultitask() }
        }
    }

    func sendFile(_ url: URL) {
        guard url.isFileURL else { return }
        if backend == .android {
            Task {
                let sent = await ADBController.shared.sendFile(url)
                status = sent ? "已发送到 Android 下载目录：\(url.lastPathComponent)" : "文件发送失败"
            }
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self,
                  let handle = try? FileHandle(forReadingFrom: url),
                  let name = url.lastPathComponent.data(using: .utf8) else { return }
            self.send(Packet(type: .fileToPhoneBegin, flags: 0, pts: 0, payload: name))
            while true {
                let chunk: Data
                do { chunk = try handle.read(upToCount: 256 * 1024) ?? Data() } catch { break }
                if chunk.isEmpty { break }
                self.send(Packet(type: .fileToPhoneChunk, flags: 0, pts: 0, payload: chunk))
            }
            try? handle.close()
            self.send(Packet(type: .fileToPhoneEnd, flags: 0, pts: 0, payload: Data()))
            await MainActor.run { self.status = "已发送：\(url.lastPathComponent)" }
        }
    }

    nonisolated private func send(_ packet: Packet) {
        Task { @MainActor [weak self] in
            guard let connection = self?.connection else { return }
            connection.send(content: packet.encoded, completion: .contentProcessed { _ in })
        }
    }

    /// 键鼠命令必须严格串行；逐键创建互不关联的 Task 会被调度器重排，导致输入字符错序。
    private func enqueueInput(_ operation: @escaping @Sendable () async -> Void) {
        let previous = inputTail
        inputTail = Task {
            if let previous { await previous.value }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }
}
