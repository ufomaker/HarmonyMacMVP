import Foundation

enum PacketType: UInt8 {
    case video = 1
    case fileToPhoneBegin = 10
    case fileToPhoneChunk = 11
    case fileToPhoneEnd = 12
    case pointerControl = 20
    case textControl = 21
    case fileToMacBegin = 30
    case fileToMacChunk = 31
    case fileToMacEnd = 32
}

struct Packet {
    static let magic: UInt32 = 0x484D434D
    static let headerSize = 20

    let type: PacketType
    let flags: UInt16
    let pts: UInt64
    let payload: Data

    var encoded: Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        data.appendBigEndian(Self.magic)
        data.append(1)
        data.append(type.rawValue)
        data.appendBigEndian(flags)
        data.appendBigEndian(UInt32(payload.count))
        data.appendBigEndian(pts)
        data.append(payload)
        return data
    }

    static func decodeHeader(_ data: Data) -> (PacketType, UInt16, UInt64, Int)? {
        guard data.count >= headerSize,
              data.readUInt32(at: 0) == magic,
              data[4] == 1,
              let type = PacketType(rawValue: data[5]) else { return nil }
        let flags = data.readUInt16(at: 6)
        let length = Int(data.readUInt32(at: 8))
        let pts = data.readUInt64(at: 12)
        guard length >= 0, length <= 64 * 1024 * 1024 else { return nil }
        return (type, flags, pts, length)
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    func readUInt16(at offset: Int) -> UInt16 {
        withUnsafeBytes { raw in
            UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
    }

    func readUInt32(at offset: Int) -> UInt32 {
        withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    func readUInt64(at offset: Int) -> UInt64 {
        withUnsafeBytes { raw in
            UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        }
    }
}
