import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PhoneViewRepresentable: NSViewRepresentable {
    @ObservedObject var client: NetworkClient

    func makeNSView(context: Context) -> H264DisplayView {
        let view = H264DisplayView()
        client.renderer = view
        view.pointerHandler = { [weak client] action, x, y, x2, y2, duration in
            Task { @MainActor in client?.sendPointer(action: action, x: x, y: y, x2: x2, y2: y2, duration: duration) }
        }
        view.textHandler = { [weak client] text in
            Task { @MainActor in client?.sendText(text) }
        }
        view.keyHandler = { [weak client] command in
            Task { @MainActor in client?.sendKey(command) }
        }
        return view
    }

    func updateNSView(_ nsView: H264DisplayView, context: Context) {
        if client.renderer !== nsView { client.renderer = nsView }
    }
}

private struct WindowAccessor: NSViewRepresentable {
    let update: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { update(window) } }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { if let window = view.window { update(window) } }
    }
}

private final class WindowDragView: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

private struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowDragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class WindowPlacementKeeper {
    static let shared = WindowPlacementKeeper()
    private var observer: NSObjectProtocol?
    private weak var attachedWindow: NSWindow?
    private let xKey = "mirrorWindowOriginX"
    private let yKey = "mirrorWindowOriginY"

    func attach(to window: NSWindow) {
        guard attachedWindow !== window else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        attachedWindow = window

        let defaults = UserDefaults.standard
        if defaults.object(forKey: xKey) != nil, defaults.object(forKey: yKey) != nil {
            window.setFrameOrigin(NSPoint(x: defaults.double(forKey: xKey),
                                          y: defaults.double(forKey: yKey)))
        }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification,
                                                           object: window,
                                                           queue: .main) { [xKey, yKey] note in
            guard let moved = note.object as? NSWindow else { return }
            UserDefaults.standard.set(moved.frame.origin.x, forKey: xKey)
            UserDefaults.standard.set(moved.frame.origin.y, forKey: yKey)
        }
    }
}

struct ContentView: View {
    @StateObject private var client = NetworkClient()
    @AppStorage("windowPinned") private var isPinned = false
    @State private var dropTargeted = false
    @State private var didConfigureWindow = false
    @State private var toolbarHovered = false
    @State private var shellWidth: CGFloat = 300

    private var showControls: Bool { toolbarHovered || !client.isConnected }
    private var shellRadius: CGFloat { shellWidth * client.phoneCornerRatio }

    var body: some View {
        phoneShell
        .ignoresSafeArea(.all)
        .background(Color.clear)
        .frame(minWidth: 240, minHeight: 240 / max(client.phoneAspect, 0.1))
        .background(WindowAccessor { configure($0) })
        .onAppear { client.connect() }
        .onDisappear { client.disconnect() }
        .onChange(of: isPinned) { _ in
            if let window = NSApp.keyWindow { configure(window) }
        }
        .onChange(of: client.phoneAspect) { _ in
            if let window = NSApp.keyWindow ?? NSApp.windows.first { configure(window, resizeForDevice: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window == NSApp.keyWindow || window == NSApp.mainWindow else { return }
            let width = window.contentLayoutRect.width
            if width > 0, abs(shellWidth - width) > 0.5 { shellWidth = width }
        }
    }

    private var phoneShell: some View {
        ZStack {
            RoundedRectangle(cornerRadius: shellRadius, style: .continuous)
                .fill(shellGradient)

            mirror(radius: shellRadius)
                .clipShape(RoundedRectangle(cornerRadius: max(2, shellRadius - 1), style: .continuous))

            RoundedRectangle(cornerRadius: shellRadius, style: .continuous)
                .strokeBorder(edgeGradient, lineWidth: 1.4)
                .allowsHitTesting(false)

            // 顶部整条区域都可拖动；工具条按钮位于其上方，仍可正常点击。
            VStack(spacing: 0) {
                WindowDragArea().frame(height: 30)
                Spacer()
            }

            controlToolbar
        }
        .contentShape(RoundedRectangle(cornerRadius: shellRadius, style: .continuous))
    }

    private func mirror(radius: CGFloat) -> some View {
        ZStack {
            Color.black
            PhoneViewRepresentable(client: client)

            if !client.isConnected { disconnectedOverlay }
            if dropTargeted { dropOverlay(radius: radius) }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in client.sendFile(url) }
                }
            }
            return !providers.isEmpty
        }
    }

    private var shellGradient: LinearGradient {
        LinearGradient(colors: [
            Color(red: 0.72, green: 0.88, blue: 0.91),
            Color(red: 0.30, green: 0.53, blue: 0.72),
            Color(red: 0.42, green: 0.62, blue: 0.84),
            Color(red: 0.68, green: 0.87, blue: 0.92)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var edgeGradient: LinearGradient {
        LinearGradient(colors: [.white.opacity(0.85), .cyan.opacity(0.30), .blue.opacity(0.55), .white.opacity(0.48)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var controlToolbar: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                // 工具条隐藏时仍保留一块顶部中央的透明感应区；普通画面区域不再触发显示。
                Color.clear
                    .contentShape(Rectangle())

                HStack(spacing: 5) {
                    statusDot
                    toolbarButton("chevron.backward", help: "返回") { client.goBack() }
                    toolbarButton("house.fill", help: "主界面") { client.goHome() }
                    toolbarButton("rectangle.stack.fill", help: "多任务") { client.showRecents() }
                    toolbarButton(isPinned ? "pin.fill" : "pin", help: isPinned ? "取消置顶" : "置顶") { isPinned.toggle() }
                }
                .padding(5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay { Capsule().stroke(.white.opacity(0.30), lineWidth: 0.7) }
                .background(WindowDragArea().clipShape(Capsule()))
                .opacity(showControls ? 1 : 0)
                .allowsHitTesting(showControls)
                .animation(.easeOut(duration: 0.16), value: showControls)
            }
            .frame(width: 190, height: 46, alignment: .top)
            .onHover { toolbarHovered = $0 }

            Spacer()
        }
        .padding(.top, 1)
    }

    private var statusDot: some View {
        Circle()
            .fill(client.isConnected ? Color.green : Color.orange)
            .frame(width: 8, height: 8)
            .padding(.horizontal, 5)
            .help("\(client.status) · \(client.controlStatus) · \(client.performanceStatus)")
    }

    private func toolbarButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 25, height: 25)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var disconnectedOverlay: some View {
        VStack(spacing: 10) {
            Image(systemName: "iphone.and.arrow.forward").font(.system(size: 25, weight: .light))
            Text(client.status).font(.caption).lineLimit(2).multilineTextAlignment(.center)
            Button("立即重连") { client.connect() }.buttonStyle(.borderedProminent).controlSize(.small)
        }
        .foregroundStyle(.white)
        .padding(17)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .padding(24)
    }

    private func dropOverlay(radius: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: max(4, radius - 6))
                .stroke(.blue, style: StrokeStyle(lineWidth: 3, dash: [9])).padding(7)
            Text("松开发送到手机")
                .font(.headline).foregroundStyle(.white)
                .padding(.horizontal, 15).padding(.vertical, 9)
                .background(.black.opacity(0.72), in: Capsule())
        }
    }

    private func configure(_ window: NSWindow, resizeForDevice: Bool = false) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = nil
        window.styleMask.insert(.fullSizeContentView)
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovable = true
        window.isMovableByWindowBackground = true
        if !didConfigureWindow || resizeForDevice {
            // setContentSize 会同步触发 SwiftUI 更新，必须先锁存状态，避免配置函数重入形成布局死循环。
            didConfigureWindow = true
            let oldTop = window.frame.maxY
            let width = resizeForDevice ? max(window.contentLayoutRect.width, 240) : 300
            let height = width / max(client.phoneAspect, 0.1)
            shellWidth = width
            window.setContentSize(NSSize(width: width, height: height))
            window.setFrameOrigin(NSPoint(x: window.frame.origin.x, y: oldTop - window.frame.height))
        }
        window.contentAspectRatio = NSSize(width: client.phoneAspect, height: 1)
        window.minSize = NSSize(width: 240, height: 240 / max(client.phoneAspect, 0.1))
        WindowPlacementKeeper.shared.attach(to: window)
        window.level = isPinned ? .floating : .normal
        if isPinned {
            window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
        } else {
            window.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
    }
}
