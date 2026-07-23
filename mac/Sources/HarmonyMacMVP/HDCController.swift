import Foundation

actor HDCController {
    static let shared = HDCController()

    private let executable: URL?
    private let screenWidth = 1260
    private let screenHeight = 2844
    private let wirelessPort = 8710
    private var preferredTarget: String?
    private var phoneHost = "127.0.0.1"

    init() {
        let candidates = [
            "/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc",
            "/Applications/DevEco Studio.app/Contents/sdk/default/openharmony/toolchains/hdc",
            "/usr/local/bin/hdc",
            "/opt/homebrew/bin/hdc"
        ]
        executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map(URL.init(fileURLWithPath:))
    }

    func isAvailable() -> Bool { executable != nil }

    /// 优先连接局域网 HDC；首次可在 USB 在线时自动打开手机的 TCP 调试端口。
    func prepareWireless(host: String) async -> String {
        guard executable != nil else { return "键鼠：未找到HDC" }
        phoneHost = host
        let wirelessKey = "\(host):\(wirelessPort)"

        _ = await execute(["tconn", wirelessKey])
        var targets = await connectedTargets()
        if targets.contains(wirelessKey) {
            preferredTarget = wirelessKey
            return "键鼠：局域网控制"
        }

        if let usb = targets.first(where: { !$0.contains(":") }) {
            _ = await execute(["-t", usb, "tmode", "port", "\(wirelessPort)"])
            try? await Task.sleep(for: .milliseconds(900))
            _ = await execute(["tconn", wirelessKey])
            targets = await connectedTargets()
            if targets.contains(wirelessKey) {
                preferredTarget = wirelessKey
                return "键鼠：局域网控制"
            }
            preferredTarget = usb
            return "键鼠：USB控制"
        }

        preferredTarget = targets.first
        return preferredTarget == nil ? "键鼠：等待调试连接" : "键鼠：HDC控制"
    }

    func sendPointer(action: String, x: Double, y: Double, x2: Double?, y2: Double?, duration: Int?) async -> Bool {
        let startX = Int((x.clamped * Double(screenWidth)).rounded())
        let startY = Int((y.clamped * Double(screenHeight)).rounded())
        if action == "tap" {
            return await runDevice(["shell", "uitest", "uiInput", "click", "\(startX)", "\(startY)"])
        }
        let endX = Int(((x2 ?? x).clamped * Double(screenWidth)).rounded())
        let endY = Int(((y2 ?? y).clamped * Double(screenHeight)).rounded())
        let velocity = max(200, min(40_000, Int(1_000_000 / Double(max(duration ?? 280, 50)))))
        return await runDevice(["shell", "uitest", "uiInput", "swipe", "\(startX)", "\(startY)",
                                "\(endX)", "\(endY)", "\(velocity)"])
    }

    func sendText(_ text: String) async -> Bool {
        guard !text.isEmpty else { return true }
        if text == "\n" { return await sendNamedKey("Enter") }
        return await runDevice(["shell", "uitest", "uiInput", "text", text])
    }

    func sendKey(_ keyCode: Int) async -> Bool {
        await runDevice(["shell", "uitest", "uiInput", "keyEvent", "\(keyCode)"])
    }

    func sendKeyCombination(_ first: Int, _ second: Int) async -> Bool {
        await runDevice(["shell", "uitest", "uiInput", "keyEvent", "\(first)", "\(second)"])
    }

    func sendNamedKey(_ name: String) async -> Bool {
        await runDevice(["shell", "uitest", "uiInput", "keyEvent", name])
    }

    func sendHome() async -> Bool { await sendNamedKey("Home") }
    func sendBack() async -> Bool { await sendNamedKey("Back") }
    func sendMultitask() async -> Bool { await sendKey(2210) }

    func ensurePhoneAppRunning() async -> Bool {
        await runDevice(["shell", "aa", "start", "-a", "EntryAbility", "-b", "com.aplier.harmonymacmvp"])
    }

    private func connectedTargets() async -> [String] {
        let result = await execute(["list", "targets", "-v"])
        return result.output.split(separator: "\n").compactMap { line in
            let columns = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard let key = columns.first, line.contains("Connected") else { return nil }
            return String(key)
        }
    }

    private func runDevice(_ arguments: [String]) async -> Bool {
        if preferredTarget == nil {
            _ = await prepareWireless(host: phoneHost)
        }
        guard let target = preferredTarget else { return false }
        let result = await execute(["-t", target] + arguments)
        if result.ok { return true }

        // 无线目标短暂掉线时先重连一次，再回退到仍在线的USB目标。
        _ = await execute(["tconn", "\(phoneHost):\(wirelessPort)"])
        let targets = await connectedTargets()
        if targets.contains("\(phoneHost):\(wirelessPort)") {
            preferredTarget = "\(phoneHost):\(wirelessPort)"
        } else if let usb = targets.first(where: { !$0.contains(":") }) {
            preferredTarget = usb
        } else {
            preferredTarget = nil
            return false
        }
        return await execute(["-t", preferredTarget!] + arguments).ok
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
}

private extension Double {
    var clamped: Double { min(1, max(0, self)) }
}
