import AppKit
import AVFoundation
import CoreMedia
import ImageIO

enum RemoteKeyCommand {
    case key(Int)
    case combination(Int, Int)
    case back
}

final class H264DisplayView: NSView, NSTextInputClient {
    var pointerHandler: ((String, Double, Double, Double?, Double?, Int?) -> Void)?
    var textHandler: ((String) -> Void)?
    var keyHandler: ((RemoteKeyCommand) -> Void)?

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let snapshotLayer = CALayer()
    private let mediaQueue = DispatchQueue(label: "com.aplier.harmonymac.video", qos: .userInteractive)
    private var formatDescription: CMVideoFormatDescription?
    private var pendingSPS: Data?
    private var pendingPPS: Data?
    private var configuredSPS: Data?
    private var configuredPPS: Data?
    private var mouseDownPoint: NSPoint?
    private var markedText = NSMutableAttributedString()
    private var encodedAspect = 720.0 / 1280.0
    private var phoneAspect = 1260.0 / 2844.0
    private var cropsHarmonyPadding = true
    private var keyMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        snapshotLayer.contentsGravity = .resizeAspect
        snapshotLayer.backgroundColor = NSColor.black.cgColor
        snapshotLayer.isHidden = true
        layer?.addSublayer(snapshotLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if keyMonitor == nil {
            // SwiftUI 在状态刷新后可能把第一响应者移到承载视图。窗口级本地监听
            // 只处理当前镜像窗口的按键，使普通输入、组合键和 ESC 始终落到手机。
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window,
                      event.window === window, window.isKeyWindow else { return event }
                self.handleKeyDown(event)
                return nil
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func layout() {
        super.layout()
        if !cropsHarmonyPadding {
            displayLayer.setAffineTransform(.identity)
            displayLayer.frame = bounds
            snapshotLayer.frame = bounds
            return
        }
        // 手机原始画面比编码画布更窄，编码器会在左右补黑边；扩大画布层后只裁掉黑边。
        // 编码画布仅在左右保留安全边；只横向放大，保留完整状态栏和底部手势区。
        let encodedWidth = bounds.height * encodedAspect
        displayLayer.setAffineTransform(.identity)
        displayLayer.bounds = NSRect(x: 0, y: 0, width: encodedWidth, height: bounds.height)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.setAffineTransform(CGAffineTransform(scaleX: 1.05, y: 1))
        snapshotLayer.frame = bounds
    }

    func configureForHarmony() {
        phoneAspect = 1260.0 / 2844.0
        encodedAspect = 720.0 / 1280.0
        cropsHarmonyPadding = true
        snapshotLayer.isHidden = true
        displayLayer.isHidden = false
        displayLayer.videoGravity = .resizeAspect
        snapshotLayer.contentsGravity = .resizeAspect
        resetDecoder()
    }

    func configureForAndroid(width: Int, height: Int, usesSnapshots: Bool) {
        phoneAspect = Double(width) / Double(max(height, 1))
        encodedAspect = phoneAspect
        cropsHarmonyPadding = false
        snapshotLayer.isHidden = !usesSnapshots
        displayLayer.isHidden = usesSnapshots
        displayLayer.videoGravity = .resizeAspectFill
        snapshotLayer.contentsGravity = .resizeAspectFill
        resetDecoder()
    }

    func enqueueSnapshot(_ payload: Data) {
        mediaQueue.async { [weak self] in
            guard let source = CGImageSourceCreateWithData(payload as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            DispatchQueue.main.async { self?.snapshotLayer.contents = image }
        }
    }

    private func resetDecoder() {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            self.formatDescription = nil
            self.pendingSPS = nil
            self.pendingPPS = nil
            self.configuredSPS = nil
            self.configuredPPS = nil
            DispatchQueue.main.async {
                self.displayLayer.flushAndRemoveImage()
                self.needsLayout = true
            }
        }
    }

    func enqueueH264(_ payload: Data, flags: UInt16, pts: UInt64) {
        mediaQueue.async { [weak self] in
            autoreleasepool {
                self?.processH264(payload, flags: flags, pts: pts)
            }
        }
    }

    private func processH264(_ payload: Data, flags: UInt16, pts: UInt64) {
        let nalUnits = splitNALUnits(payload)
        if let sps = nalUnits.first(where: { ($0.first ?? 0) & 0x1F == 7 }) {
            pendingSPS = sps
        }
        if let pps = nalUnits.first(where: { ($0.first ?? 0) & 0x1F == 8 }) {
            pendingPPS = pps
        }
        if let sps = pendingSPS, let pps = pendingPPS,
           formatDescription == nil || sps != configuredSPS || pps != configuredPPS {
            createFormatDescription(sps: sps, pps: pps)
        } else if payload.first == 1 {
            parseAVCConfiguration(payload)
        }

        guard let formatDescription else { return }
        let frameNALs = nalUnits.filter {
            let type = ($0.first ?? 0) & 0x1F
            return type != 7 && type != 8
        }
        guard !frameNALs.isEmpty else { return }

        var avcc = Data()
        for nal in frameNALs {
            avcc.appendBigEndian(UInt32(nal.count))
            avcc.append(nal)
        }
        guard let sample = makeSample(data: avcc, format: formatDescription, pts: pts) else { return }
        if displayLayer.status == .failed {
            displayLayer.flushAndRemoveImage()
        }
        if displayLayer.isReadyForMoreMediaData {
            displayLayer.enqueue(sample)
        }
    }

    private func createFormatDescription(sps: Data, pps: Data) {
        sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                let pointers: [UnsafePointer<UInt8>] = [
                    spsBytes.bindMemory(to: UInt8.self).baseAddress!,
                    ppsBytes.bindMemory(to: UInt8.self).baseAddress!
                ]
                let sizes = [sps.count, pps.count]
                var description: CMFormatDescription?
                let result = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
                if result == noErr, let description {
                    self.formatDescription = description
                    self.configuredSPS = sps
                    self.configuredPPS = pps
                }
            }
        }
    }

    private func parseAVCConfiguration(_ data: Data) {
        guard data.count > 7 else { return }
        let spsCount = Int(data[5] & 0x1F)
        var offset = 6
        var sps: Data?
        for _ in 0..<spsCount {
            guard offset + 2 <= data.count else { return }
            let length = Int(data.readUInt16(at: offset)); offset += 2
            guard offset + length <= data.count else { return }
            sps = Data(data[offset..<(offset + length)]); offset += length
        }
        guard offset < data.count else { return }
        let ppsCount = Int(data[offset]); offset += 1
        var pps: Data?
        for _ in 0..<ppsCount {
            guard offset + 2 <= data.count else { return }
            let length = Int(data.readUInt16(at: offset)); offset += 2
            guard offset + length <= data.count else { return }
            pps = Data(data[offset..<(offset + length)]); offset += length
        }
        if let sps, let pps { createFormatDescription(sps: sps, pps: pps) }
    }

    private func makeSample(data: Data, format: CMFormatDescription, pts: UInt64) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let status = data.withUnsafeBytes { bytes in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: data.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: data.count,
                flags: 0,
                blockBufferOut: &block).flatMapStatus {
                    guard let base = bytes.baseAddress, let block else { return -1 }
                    return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                         offsetIntoDestination: 0, dataLength: data.count)
                }
        }
        guard status == noErr, let block else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                        dataBuffer: block,
                                        formatDescription: format,
                                        sampleCount: 1,
                                        sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private func splitNALUnits(_ data: Data) -> [Data] {
        var starts: [(Int, Int)] = []
        var index = 0
        while index + 3 < data.count {
            if data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 {
                starts.append((index, 3)); index += 3
            } else if index + 4 <= data.count, data[index] == 0, data[index + 1] == 0,
                      data[index + 2] == 0, data[index + 3] == 1 {
                starts.append((index, 4)); index += 4
            } else {
                index += 1
            }
        }
        if starts.isEmpty {
            // 编码器通常输出AVCC。按4字节长度拆分，失败时视为单个NAL。
            var result: [Data] = []
            var offset = 0
            while offset + 4 <= data.count {
                let length = Int(data.readUInt32(at: offset)); offset += 4
                guard length > 0, offset + length <= data.count else { return [data] }
                result.append(Data(data[offset..<(offset + length)])); offset += length
            }
            return result.isEmpty ? [data] : result
        }
        return starts.enumerated().compactMap { position, value in
            let begin = value.0 + value.1
            let end = position + 1 < starts.count ? starts[position + 1].0 : data.count
            return begin < end ? Data(data[begin..<end]) : nil
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        let end = convert(event.locationInWindow, from: nil)
        guard let start = mouseDownPoint,
              let a = normalized(start), let b = normalized(end) else { return }
        let distance = hypot(end.x - start.x, end.y - start.y)
        if distance < 5 {
            pointerHandler?("tap", a.x, a.y, nil, nil, 60)
        } else {
            pointerHandler?("drag", a.x, a.y, b.x, b.y, 280)
        }
        mouseDownPoint = nil
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.2 else { return }
        let startY = delta > 0 ? 0.42 : 0.62
        let endY = delta > 0 ? 0.62 : 0.42
        pointerHandler?("drag", 0.5, startY, 0.5, endY, 180)
    }

    override func keyDown(with event: NSEvent) {
        handleKeyDown(event)
    }

    private func handleKeyDown(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) {
            switch event.keyCode {
            case 9: // Command-V：直接发送Mac剪贴板，支持中文和多行文本。
                if let value = NSPasteboard.general.string(forType: .string), !value.isEmpty {
                    textHandler?(value)
                }
            case 0: keyHandler?(.combination(2072, 2017)) // Ctrl-A
            case 8: keyHandler?(.combination(2072, 2019)) // Ctrl-C
            case 7: keyHandler?(.combination(2072, 2040)) // Ctrl-X
            case 6: keyHandler?(.combination(2072, 2042)) // Ctrl-Z
            default: super.keyDown(with: event)
            }
            return
        }

        switch event.keyCode {
        case 51: keyHandler?(.key(2055))       // Backspace
        case 117: keyHandler?(.key(2071))      // Forward Delete
        case 36, 76: keyHandler?(.key(2054))   // Enter
        case 48: keyHandler?(.key(2049))       // Tab
        case 53: keyHandler?(.back)            // Escape -> phone Back
        case 123: keyHandler?(.key(2014))      // Left
        case 124: keyHandler?(.key(2015))      // Right
        case 125: keyHandler?(.key(2013))      // Down
        case 126: keyHandler?(.key(2012))      // Up
        default:
            interpretKeyEvents([event])
        }
    }

    // MARK: - NSTextInputClient（让macOS中文输入法完成组词后一次性提交）

    func insertText(_ string: Any, replacementRange: NSRange) {
        let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if !value.isEmpty { textHandler?(value) }
        markedText = NSMutableAttributedString()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attributed = string as? NSAttributedString {
            markedText = NSMutableAttributedString(attributedString: attributed)
        } else {
            markedText = NSMutableAttributedString(string: string as? String ?? "")
        }
    }

    func unmarkText() { markedText = NSMutableAttributedString() }
    func hasMarkedText() -> Bool { markedText.length > 0 }
    func markedRange() -> NSRange { hasMarkedText() ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0) }
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let local = NSRect(x: bounds.midX, y: bounds.maxY - 30, width: 1, height: 20)
        guard let window else { return local }
        return window.convertToScreen(convert(local, to: nil))
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(deleteBackward(_:)): keyHandler?(.key(2055))
        case #selector(deleteForward(_:)): keyHandler?(.key(2071))
        case #selector(insertNewline(_:)): keyHandler?(.key(2054))
        case #selector(insertTab(_:)): keyHandler?(.key(2049))
        case #selector(moveLeft(_:)): keyHandler?(.key(2014))
        case #selector(moveRight(_:)): keyHandler?(.key(2015))
        case #selector(moveDown(_:)): keyHandler?(.key(2013))
        case #selector(moveUp(_:)): keyHandler?(.key(2012))
        default: break
        }
    }

    private func normalized(_ point: NSPoint) -> (x: Double, y: Double)? {
        let viewAspect = bounds.width / max(bounds.height, 1)
        var rect = bounds
        if viewAspect > phoneAspect {
            let width = bounds.height * phoneAspect
            rect = NSRect(x: (bounds.width - width) / 2, y: 0, width: width, height: bounds.height)
        } else {
            let height = bounds.width / phoneAspect
            rect = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
        }
        guard rect.contains(point) else { return nil }
        return ((point.x - rect.minX) / rect.width,
                1.0 - (point.y - rect.minY) / rect.height)
    }
}

private extension OSStatus {
    func flatMapStatus(_ body: () -> OSStatus) -> OSStatus { self == noErr ? body() : self }
}
