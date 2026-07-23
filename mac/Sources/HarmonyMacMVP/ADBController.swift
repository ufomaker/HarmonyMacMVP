import Foundation
import Network

enum ADBStreamMode: Sendable, Equatable {
    case h264
    case scrcpy
    case snapshots
}

struct ADBDeviceInfo: Sendable, Equatable {
    let serial: String
    let model: String
    let width: Int
    let height: Int
    let isWireless: Bool
    let streamMode: ADBStreamMode
    let cornerRadiusPixels: Double?

    var aspectRatio: Double { Double(width) / Double(max(height, 1)) }
    var cornerRadiusRatio: Double {
        guard let cornerRadiusPixels, cornerRadiusPixels > 0 else { return 0.10 }
        return min(0.16, max(0.04, cornerRadiusPixels / Double(max(width, 1))))
    }
}

/// 标准 Android 设备通道。只依赖 Android SDK 自带的 ADB，不依赖手机品牌或厂商电脑套件。
actor ADBController {
    static let shared = ADBController()

    private let executable: URL?
    private var device: ADBDeviceInfo?
    private var streamProcess: Process?
    private var streamOutput: Pipe?
    private var streamError: Pipe?
    private var snapshotTask: Task<Void, Never>?
    private var scrcpyConnection: NWConnection?
    private var scrcpyPort: UInt16?
    private var controlShellProcess: Process?
    private var controlShellInput: Pipe?
    private var controlShellOutput: Pipe?
    private var controlShellSerial: String?
    private let streamQueue = DispatchQueue(label: "com.aplier.harmonymac.adb-video", qos: .userInteractive)
    private var previousInputMethod: String?
    private var verifiedBridgeSerial: String?
    private let bridgePackage = "com.aplier.phonebridge"
    private let bridgeIME = "com.aplier.phonebridge/.RemoteInputMethodService"

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "/Applications/Android Studio.app/Contents/plugins/android/resources/device-art-resources/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb"
        ]
        executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map(URL.init(fileURLWithPath:))
    }

    func isAvailable() -> Bool { executable != nil }

    /// 选择已经授权的 Android；USB 设备会尝试切到 5555 端口，从而支持同一局域网继续使用。
    func prepareWireless(fallbackHost: String) async -> ADBDeviceInfo? {
        guard executable != nil else { return nil }

        var targets = await connectedDevices()
        // 优先复用现成的无线连接，只探测最终要使用的设备，避免对 USB/WLAN
        // 同一台手机各执行一遍高成本的截屏能力探测。
        let ordered = targets.sorted { lhs, rhs in
            let lhsWireless = lhs.serial.contains(":") || lhs.serial.hasPrefix("emulator-")
            let rhsWireless = rhs.serial.contains(":") || rhs.serial.hasPrefix("emulator-")
            return lhsWireless && !rhsWireless
        }
        for candidate in ordered where candidate.serial.contains(":") || candidate.serial.hasPrefix("emulator-") {
            if let capable = await screenCaptureCapableDevice(candidate) {
                device = await enrich(capable)
                return device
            }
        }

        if let usbBase = ordered.first(where: { !$0.serial.contains(":") && !$0.serial.hasPrefix("emulator-") }),
           let usb = await screenCaptureCapableDevice(usbBase) {
            let discoveredHost = await wifiAddress(serial: usb.serial)
            let host = discoveredHost ?? fallbackHost
            if !host.isEmpty {
                _ = await execute(["-s", usb.serial, "tcpip", "5555"])
                try? await Task.sleep(for: .milliseconds(900))
                _ = await execute(["connect", "\(host):5555"])
                targets = await connectedDevices()
                if let wirelessBase = targets.first(where: { $0.serial == "\(host):5555" }),
                   let wireless = await screenCaptureCapableDevice(wirelessBase) {
                    device = await enrich(wireless)
                    return device
                }
            }
            // 部分 ROM 禁止传统 5555，但仍保留 USB 调试通道。
            targets = await connectedDevices()
            if let restoredUSB = targets.first(where: { $0.serial == usb.serial }) {
                device = await enrich(restoredUSB)
                return device
            }
            device = await enrich(usb)
            return device
        }

        // 已使用系统“无线调试”配对过时，ADB 通常会通过 mDNS 自动列出；同时兼容固定 5555。
        if !fallbackHost.isEmpty {
            _ = await execute(["connect", "\(fallbackHost):5555"])
            targets = await connectedDevices()
            for candidate in targets {
                if let connected = await screenCaptureCapableDevice(candidate) {
                    device = await enrich(connected)
                    return device
                }
            }
        }
        device = nil
        return nil
    }

    func startScreenStream(onH264: @escaping @Sendable (Data, UInt64?, Bool) -> Void,
                           onSnapshot: @escaping @Sendable (Data) -> Void,
                           onVideoSize: @escaping @Sendable (Int, Int) -> Void,
                           onExit: @escaping @Sendable () -> Void) async -> Bool {
        guard let executable, let device else { return false }
        await stopScreenStream()

        if device.streamMode == .scrcpy {
            return await startScrcpyStream(executable: executable, device: device,
                                           onH264: onH264, onVideoSize: onVideoSize, onExit: onExit)
        }

        if device.streamMode == .snapshots {
            let serial = device.serial
            snapshotTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    let result = await self.executeData(["-s", serial, "exec-out", "screencap", "-p"])
                    if result.ok, !result.data.isEmpty { onSnapshot(result.data) }
                    if !result.ok { break }
                    try? await Task.sleep(for: .milliseconds(45))
                }
                onExit()
            }
            return true
        }

        let targetSize = encodedSize(width: device.width, height: device.height)
        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = executable
        process.arguments = ["-s", device.serial, "exec-out", "screenrecord",
                             "--output-format=h264", "--bit-rate", "8000000",
                             "--size", "\(targetSize.width)x\(targetSize.height)", "-"]
        process.standardOutput = output
        process.standardError = error
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { onH264(data, nil, false) }
        }
        process.terminationHandler = { _ in onExit() }
        do {
            try process.run()
            streamProcess = process
            streamOutput = output
            streamError = error
            return true
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            return false
        }
    }

    func stopScreenStream() async {
        snapshotTask?.cancel()
        snapshotTask = nil
        scrcpyConnection?.cancel()
        scrcpyConnection = nil
        streamOutput?.fileHandleForReading.readabilityHandler = nil
        if let streamProcess, streamProcess.isRunning { streamProcess.terminate() }
        streamProcess = nil
        streamOutput = nil
        streamError = nil
        if let scrcpyPort, let device {
            _ = await execute(["-s", device.serial, "forward", "--remove", "tcp:\(scrcpyPort)"])
            self.scrcpyPort = nil
        }
    }

    func sendPointer(action: String, x: Double, y: Double, x2: Double?, y2: Double?, duration: Int?) async -> Bool {
        guard let device else { return false }
        let startX = Int((x.clamped * Double(device.width)).rounded())
        let startY = Int((y.clamped * Double(device.height)).rounded())
        if action == "tap" {
            return startFastShellCommand("input tap \(startX) \(startY)")
        }
        let endX = Int(((x2 ?? x).clamped * Double(device.width)).rounded())
        let endY = Int(((y2 ?? y).clamped * Double(device.height)).rounded())
        return startFastShellCommand("input swipe \(startX) \(startY) \(endX) \(endY) \(max(duration ?? 280, 50))")
    }

    func sendText(_ text: String) async -> Bool {
        guard !text.isEmpty else { return true }
        if text == "\n" { return await sendNamedKey("KEYCODE_ENTER") }
        if !text.unicodeScalars.allSatisfy({ $0.isASCII }) {
            guard await ensureUnicodeInputBridge() else { return false }
            guard let device else { return false }
            for attempt in 0..<3 {
                let result = await execute(["-s", device.serial, "shell", "am", "broadcast", "-a",
                                            "com.aplier.phonebridge.INPUT_TEXT", "--es", "text", text,
                                            "-p", bridgePackage])
                if result.ok, result.output.contains("data=\"committed\"") { return true }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(500)) }
            }
            return false
        }
        // ADB 的 input text 使用 %s 表示空格；Process 参数直传，不再进行 shell 转义。
        let escaped = text.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: " ", with: "%s")
        return await runDevice(["shell", "input", "text", escaped])
    }

    func restoreUserInputMethod() async {
        let saved = previousInputMethod ?? UserDefaults.standard.string(forKey: "androidPreviousInputMethod")
        if let saved, !saved.isEmpty, saved != bridgeIME {
            _ = await runDevice(["shell", "ime", "set", saved])
        }
        self.previousInputMethod = nil
        UserDefaults.standard.removeObject(forKey: "androidPreviousInputMethod")
        stopControlShell()
    }

    func sendHarmonyKey(_ code: Int) async -> Bool {
        let androidCodes: [Int: String] = [
            2055: "KEYCODE_DEL", 2071: "KEYCODE_FORWARD_DEL", 2054: "KEYCODE_ENTER",
            2049: "KEYCODE_TAB", 2014: "KEYCODE_DPAD_LEFT", 2015: "KEYCODE_DPAD_RIGHT",
            2013: "KEYCODE_DPAD_DOWN", 2012: "KEYCODE_DPAD_UP"
        ]
        guard let key = androidCodes[code] else { return false }
        return await sendNamedKey(key)
    }

    func sendHarmonyCombination(_ first: Int, _ second: Int) async -> Bool {
        guard first == 2072 else { return false }
        let commands: [Int: String] = [
            2017: "selectAll", 2019: "copy", 2040: "cut", 2042: "undo"
        ]
        guard let command = commands[second], await ensureUnicodeInputBridge(), let device else { return false }
        let result = await execute(["-s", device.serial, "shell", "am", "broadcast", "-a",
                                    "com.aplier.phonebridge.INPUT_COMMAND", "--es", "command", command,
                                    "-p", bridgePackage])
        return result.ok && result.output.contains("data=\"committed\"")
    }

    func sendNamedKey(_ key: String) async -> Bool {
        startFastShellCommand("input keyevent \(key)")
    }

    func sendHome() async -> Bool { await sendNamedKey("KEYCODE_HOME") }
    func sendBack() async -> Bool { await sendNamedKey("KEYCODE_BACK") }
    func sendMultitask() async -> Bool { await sendNamedKey("KEYCODE_APP_SWITCH") }

    func sendFile(_ url: URL) async -> Bool {
        guard let device, url.isFileURL else { return false }
        let safeName = url.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let remote = "/sdcard/Download/HarmonyMac/\(safeName)"
        _ = await runDevice(["shell", "mkdir", "-p", "/sdcard/Download/HarmonyMac"])
        let pushed = await execute(["-s", device.serial, "push", url.path, remote])
        if pushed.ok {
            _ = await runDevice(["shell", "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
                                 "-d", "file://\(remote)"])
        }
        return pushed.ok
    }

    private func connectedDevices() async -> [ADBDeviceInfo] {
        let result = await execute(["devices", "-l"])
        return result.output.split(separator: "\n").dropFirst().compactMap { raw in
            let line = String(raw)
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard fields.count >= 2, fields[1] == "device" else { return nil }
            let serial = String(fields[0])
            let modelField = fields.first(where: { $0.hasPrefix("model:") })
            let model = modelField.map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") } ?? "Android"
            return ADBDeviceInfo(serial: serial, model: model, width: 1080, height: 2400,
                                 isWireless: serial.contains(":"), streamMode: .h264,
                                 cornerRadiusPixels: nil)
        }
    }

    private func screenCaptureCapableDevice(_ candidate: ADBDeviceInfo) async -> ADBDeviceInfo? {
        // 完整发行包内置 scrcpy server，优先使用持续的硬件 H.264 通道；
        // 相比 screenrecord，它没有录制时长限制，并能提供帧边界与视频尺寸元数据。
        if scrcpyServerURL() != nil {
            return ADBDeviceInfo(serial: candidate.serial, model: candidate.model,
                                 width: candidate.width, height: candidate.height,
                                 isWireless: candidate.isWireless, streamMode: .scrcpy,
                                 cornerRadiusPixels: candidate.cornerRadiusPixels)
        }
        let probe = await execute(["-s", candidate.serial, "shell", "screenrecord", "--help"])
        // AOSP 的 screenrecord --help 在部分版本返回非零值，因此同时检查输出特征。
        if probe.ok || probe.output.contains("--output-format") || probe.output.contains("Usage: screenrecord") {
            return ADBDeviceInfo(serial: candidate.serial, model: candidate.model,
                                 width: candidate.width, height: candidate.height,
                                 isWireless: candidate.isWireless, streamMode: .h264,
                                 cornerRadiusPixels: candidate.cornerRadiusPixels)
        }
        // 最精简构建仍以系统 screencap 作为广泛兼容的保底采集通道。
        let snapshot = await executeData(["-s", candidate.serial, "exec-out", "screencap", "-p"])
        guard snapshot.ok, snapshot.data.count > 8 else { return nil }
        return ADBDeviceInfo(serial: candidate.serial, model: candidate.model,
                             width: candidate.width, height: candidate.height,
                             isWireless: candidate.isWireless, streamMode: .snapshots,
                             cornerRadiusPixels: candidate.cornerRadiusPixels)
    }

    private func enrich(_ base: ADBDeviceInfo) async -> ADBDeviceInfo {
        let sizeResult = await execute(["-s", base.serial, "shell", "wm", "size"])
        let sizes = regexGroups(pattern: "([0-9]{3,5})x([0-9]{3,5})", in: sizeResult.output)
        let values = sizes.last
        let width = values.flatMap { $0.indices.contains(0) ? Int($0[0]) : nil } ?? base.width
        let height = values.flatMap { $0.indices.contains(1) ? Int($0[1]) : nil } ?? base.height
        let modelResult = await execute(["-s", base.serial, "shell", "getprop", "ro.product.model"])
        let model = modelResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let radiusResult = await execute(["-s", base.serial, "shell", "cmd", "overlay", "lookup",
                                          "android", "android:dimen/rounded_corner_radius"])
        let vendorRadiusResult = await execute(["-s", base.serial, "shell", "getprop", "hw.config.roundcorner"])
        let densityResult = await execute(["-s", base.serial, "shell", "wm", "density"])
        let radiusDP = regexGroups(pattern: "([0-9]+(?:\\.[0-9]+)?)", in: radiusResult.output)
            .first?.first.flatMap(Double.init)
        let density = regexGroups(pattern: "([0-9]{2,4})", in: densityResult.output)
            .last?.first.flatMap(Double.init) ?? 160
        let radiusPixels = radiusDP.flatMap { $0 > 0 ? $0 * density / 160.0 : nil }
            ?? regexGroups(pattern: "([0-9]+(?:\\.[0-9]+)?)", in: vendorRadiusResult.output)
                .first?.first.flatMap(Double.init)
        return ADBDeviceInfo(serial: base.serial, model: model.isEmpty ? base.model : model,
                             width: width, height: height, isWireless: base.isWireless,
                             streamMode: base.streamMode, cornerRadiusPixels: radiusPixels)
    }

    private func wifiAddress(serial: String) async -> String? {
        let result = await execute(["-s", serial, "shell", "ip", "route"])
        return regexGroups(pattern: "src\\s+([0-9]+(?:\\.[0-9]+){3})", in: result.output).first?.first
    }

    private func encodedSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > 1280 else { return (width, height) }
        let scale = 1280.0 / Double(longest)
        let scaledWidth = max(8, Int(Double(width) * scale) / 8 * 8)
        let scaledHeight = max(8, Int(Double(height) * scale) / 8 * 8)
        return (scaledWidth, scaledHeight)
    }

    private func runDevice(_ arguments: [String]) async -> Bool {
        guard let device else { return false }
        var result = await execute(["-s", device.serial] + arguments)
        if result.ok { return true }
        if device.isWireless {
            _ = await execute(["connect", device.serial])
            result = await execute(["-s", device.serial] + arguments)
        }
        return result.ok
    }

    /// 保持 ADB shell 长连接，省去每次点击和按键的进程创建、设备枚举及无线握手。
    private func startFastShellCommand(_ command: String) -> Bool {
        guard let device, let executable else { return false }
        if controlShellProcess?.isRunning != true || controlShellSerial != device.serial {
            stopControlShell()
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = ["-s", device.serial, "shell"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            output.fileHandleForReading.readabilityHandler = { handle in
                // ADB 无线链路中断后 shell 会到达 EOF。若继续保留 readabilityHandler，
                // Foundation 会对空数据持续回调，导致单核满载。
                if handle.availableData.isEmpty { handle.readabilityHandler = nil }
            }
            process.terminationHandler = { _ in
                output.fileHandleForReading.readabilityHandler = nil
            }
            do {
                try process.run()
                controlShellProcess = process
                controlShellInput = input
                controlShellOutput = output
                controlShellSerial = device.serial
            } catch {
                return false
            }
        }
        do {
            try controlShellInput?.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
            return true
        } catch {
            stopControlShell()
            return false
        }
    }

    private func stopControlShell() {
        controlShellOutput?.fileHandleForReading.readabilityHandler = nil
        try? controlShellInput?.fileHandleForWriting.close()
        if let controlShellProcess, controlShellProcess.isRunning { controlShellProcess.terminate() }
        controlShellProcess = nil
        controlShellInput = nil
        controlShellOutput = nil
        controlShellSerial = nil
    }

    private func ensureUnicodeInputBridge() async -> Bool {
        guard let device else { return false }
        if verifiedBridgeSerial != device.serial {
            let packagePath = await execute(["-s", device.serial, "shell", "pm", "path", bridgePackage])
            let packageInfo = await execute(["-s", device.serial, "shell", "dumpsys", "package", bridgePackage])
            let installedVersion = regexGroups(pattern: "versionCode=([0-9]+)", in: packageInfo.output)
                .first?.first.flatMap(Int.init) ?? 0
            let needsInstall = !packagePath.output.contains("package:") || installedVersion < 2
            if needsInstall {
                guard let apk = bridgeAPKURL() else { return false }
                let install = await execute(["-s", device.serial, "install", "-r", apk.path])
                guard install.ok else { return false }
            }
            verifiedBridgeSerial = device.serial
        }
        let current = await execute(["-s", device.serial, "shell", "settings", "get", "secure", "default_input_method"])
            .output.trimmingCharacters(in: .whitespacesAndNewlines)
        if current == bridgeIME { return true }
        if previousInputMethod == nil, !current.isEmpty, current != "null" {
            previousInputMethod = current
            UserDefaults.standard.set(current, forKey: "androidPreviousInputMethod")
        }
        _ = await execute(["-s", device.serial, "shell", "ime", "enable", bridgeIME])
        let selected = await execute(["-s", device.serial, "shell", "ime", "set", bridgeIME])
        if selected.ok { try? await Task.sleep(for: .milliseconds(1200)) }
        return selected.ok
    }

    private func bridgeAPKURL() -> URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("android-input-bridge.apk"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("../android-companion/app/build/outputs/apk/debug/app-debug.apk")
        ].compactMap { $0 }
        return candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
    }

    private func execute(_ arguments: [String]) async -> (ok: Bool, output: String) {
        guard let executable else { return (false, "") }
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
                process.waitUntilExit()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                return (process.terminationStatus == 0, String(data: data, encoding: .utf8) ?? "")
            } catch {
                return (false, "")
            }
        }.value
    }

    private func executeData(_ arguments: [String]) async -> (ok: Bool, data: Data) {
        guard let executable else { return (false, Data()) }
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            let error = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = error
            do {
                try process.run()
                // PNG 往往超过 Pipe 缓冲区，必须边运行边读取，避免子进程写满后与 waitUntilExit 互相等待。
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (process.terminationStatus == 0, data)
            } catch {
                return (false, Data())
            }
        }.value
    }

    private func startScrcpyStream(executable: URL, device: ADBDeviceInfo,
                                   onH264: @escaping @Sendable (Data, UInt64?, Bool) -> Void,
                                   onVideoSize: @escaping @Sendable (Int, Int) -> Void,
                                   onExit: @escaping @Sendable () -> Void) async -> Bool {
        guard let server = scrcpyServerURL() else { return false }
        let remote = "/data/local/tmp/scrcpy-server-harmonymac.jar"
        guard await execute(["-s", device.serial, "push", server.path, remote]).ok else { return false }

        // 清理本应用上次异常退出遗留的通用 scrcpy 转发，不触碰带 SCID 的其他 scrcpy 会话。
        let existing = await execute(["-s", device.serial, "forward", "--list"]).output
        for line in existing.split(separator: "\n") where line.hasSuffix(" localabstract:scrcpy") {
            let columns = line.split(separator: " ")
            if columns.count >= 2 {
                _ = await execute(["-s", device.serial, "forward", "--remove", String(columns[1])])
            }
        }

        let port = UInt16(27_183 + Int.random(in: 0...900))
        guard await execute(["-s", device.serial, "forward", "tcp:\(port)", "localabstract:scrcpy"]).ok else {
            return false
        }
        scrcpyPort = port

        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["-s", device.serial, "shell", "CLASSPATH=\(remote)", "app_process", "/",
                             "com.genymobile.scrcpy.Server", "4.0", "tunnel_forward=true", "audio=false",
                             "control=false", "cleanup=false", "send_device_meta=false", "send_dummy_byte=false",
                             "max_size=1280",
                             "max_fps=30", "video_bit_rate=8000000"]
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        process.terminationHandler = { _ in
            output.fileHandleForReading.readabilityHandler = nil
        }
        do {
            try process.run()
            streamProcess = process
            streamOutput = output
        } catch {
            _ = await execute(["-s", device.serial, "forward", "--remove", "tcp:\(port)"])
            return false
        }

        try? await Task.sleep(for: .milliseconds(1100))
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        let exitOnce = CallbackOnce(onExit)
        connection.stateUpdateHandler = { state in
            if case .failed = state { exitOnce.call() }
            if case .cancelled = state { exitOnce.call() }
        }
        scrcpyConnection = connection
        connection.start(queue: streamQueue)
        let demuxer = ScrcpyPacketDemuxer(onPacket: onH264, onVideoSize: onVideoSize)
        receiveScrcpy(connection, demuxer: demuxer, onExit: exitOnce)
        return true
    }

    private nonisolated func receiveScrcpy(_ connection: NWConnection,
                                           demuxer: ScrcpyPacketDemuxer,
                                           onExit: CallbackOnce) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, complete, error in
            if let data, !data.isEmpty { demuxer.consume(data) }
            if complete || error != nil {
                onExit.call()
            } else {
                self?.receiveScrcpy(connection, demuxer: demuxer, onExit: onExit)
            }
        }
    }

    private func scrcpyServerURL() -> URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("scrcpy-server-v4.0"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("../third_party/scrcpy-server-v4.0")
        ].compactMap { $0 }
        return candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
    }

    private func regexGroups(pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.matches(in: text, range: range).map { match in
            (1..<match.numberOfRanges).compactMap { index in
                guard let swiftRange = Range(match.range(at: index), in: text) else { return nil }
                return String(text[swiftRange])
            }
        }
    }
}

private final class CallbackOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable () -> Void)?

    init(_ callback: @escaping @Sendable () -> Void) { self.callback = callback }
    func call() {
        lock.lock()
        let value = callback
        callback = nil
        lock.unlock()
        value?()
    }
}

private final class ScrcpyPacketDemuxer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var readCodec = false
    private let onPacket: @Sendable (Data, UInt64?, Bool) -> Void
    private let onVideoSize: @Sendable (Int, Int) -> Void

    init(onPacket: @escaping @Sendable (Data, UInt64?, Bool) -> Void,
         onVideoSize: @escaping @Sendable (Int, Int) -> Void) {
        self.onPacket = onPacket
        self.onVideoSize = onVideoSize
    }

    func consume(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var packets: [(Data, UInt64, Bool)] = []
        var sizes: [(Int, Int)] = []

        if !readCodec, buffer.count >= 4 {
            guard buffer.readUInt32(at: 0) == 0x68323634 else {
                buffer.removeAll(keepingCapacity: true)
                lock.unlock()
                return
            }
            buffer.removeSubrange(0..<4)
            readCodec = true
        }

        while readCodec, buffer.count >= 12 {
            let header = buffer.readUInt64(at: 0)
            if header & (1 << 63) != 0 {
                sizes.append((Int(buffer.readUInt32(at: 4)), Int(buffer.readUInt32(at: 8))))
                buffer.removeSubrange(0..<12)
                continue
            }
            let length = Int(buffer.readUInt32(at: 8))
            guard length >= 0, length <= 32 * 1024 * 1024 else {
                buffer.removeAll(keepingCapacity: true)
                break
            }
            guard buffer.count >= 12 + length else { break }
            let payload = Data(buffer[12..<(12 + length)])
            let isConfig = header & (1 << 62) != 0
            let pts = header & ((1 << 61) - 1)
            packets.append((payload, pts, !isConfig))
            buffer.removeSubrange(0..<(12 + length))
        }
        lock.unlock()

        for size in sizes where size.0 > 0 && size.1 > 0 { onVideoSize(size.0, size.1) }
        for packet in packets { onPacket(packet.0, packet.1, packet.2) }
    }
}

private extension Double {
    var clamped: Double { min(1, max(0, self)) }
}
