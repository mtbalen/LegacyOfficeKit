import Foundation

/// Builds a small version 3 compound file with regular streams and a root mini stream.
func compound(_ streams: [(name: String, bytes: [UInt8])]) -> Data {
    let free: UInt32 = .max
    let end: UInt32 = 0xFFFF_FFFE
    let fatSector: UInt32 = 0xFFFF_FFFD
    var directory = [UInt8](repeating: 0, count: 512)
    var miniFAT = [UInt8](repeating: 0xFF, count: 512)
    var miniStream: [UInt8] = []
    var sectors = [directory, miniFAT]
    var fat = [end, end]
    var entries: [(start: UInt32, size: Int)] = []

    func appendRegular(_ bytes: [UInt8]) -> UInt32 {
        guard !bytes.isEmpty else { return end }
        let first = sectors.count
        for offset in stride(from: 0, to: bytes.count, by: 512) {
            let next = min(offset + 512, bytes.count)
            sectors.append(Array(bytes[offset..<next]) + [UInt8](repeating: 0, count: 512 - (next - offset)))
            fat.append(next == bytes.count ? end : UInt32(sectors.count))
        }
        return UInt32(first)
    }

    for stream in streams {
        if stream.bytes.count >= 4096 {
            entries.append((appendRegular(stream.bytes), stream.bytes.count))
        } else if stream.bytes.isEmpty {
            entries.append((end, 0))
        } else {
            let first = miniStream.count / 64
            let count = (stream.bytes.count + 63) / 64
            miniStream += stream.bytes + [UInt8](repeating: 0, count: count * 64 - stream.bytes.count)
            for sector in first..<(first + count) {
                put32(sector == first + count - 1 ? end : UInt32(sector + 1), into: &miniFAT, at: sector * 4)
            }
            entries.append((UInt32(first), stream.bytes.count))
        }
    }
    let rootStart = appendRegular(miniStream)
    sectors[1] = miniFAT

    putEntry(name: "Root Entry", kind: 5, right: free, child: streams.isEmpty ? free : 1,
             start: rootStart, size: miniStream.count, into: &directory, at: 0)
    for (i, stream) in streams.enumerated() {
        putEntry(name: stream.name, kind: 2, right: i + 1 == streams.count ? free : UInt32(i + 2), child: free,
                 start: entries[i].start, size: entries[i].size, into: &directory, at: (i + 1) * 128)
    }
    sectors[0] = directory

    let fatIndex = sectors.count
    fat.append(fatSector)
    var fatBytes = [UInt8](repeating: 0xFF, count: 512)
    for (i, sector) in fat.enumerated() { put32(sector, into: &fatBytes, at: i * 4) }
    sectors.append(fatBytes)

    var header = [UInt8](repeating: 0, count: 512)
    header.replaceSubrange(0..<8, with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    header[0x18] = 0x3E
    header[0x1A] = 3
    header[0x1C] = 0xFE
    header[0x1D] = 0xFF
    header[0x1E] = 9
    header[0x20] = 6
    put32(1, into: &header, at: 0x2C)
    put32(4096, into: &header, at: 0x38)
    put32(1, into: &header, at: 0x3C)
    put32(1, into: &header, at: 0x40)
    put32(end, into: &header, at: 0x44)
    put32(UInt32(fatIndex), into: &header, at: 0x4C)
    for i in 1..<109 { put32(free, into: &header, at: 0x4C + 4 * i) }
    return Data(header + sectors.flatMap { $0 })
}

private func putEntry(
    name: String, kind: UInt8, right: UInt32, child: UInt32, start: UInt32, size: Int,
    into bytes: inout [UInt8], at offset: Int
) {
    for (i, unit) in name.utf16.enumerated() {
        bytes[offset + 2 * i] = UInt8(truncatingIfNeeded: unit)
        bytes[offset + 2 * i + 1] = UInt8(truncatingIfNeeded: unit >> 8)
    }
    bytes[offset + 0x40] = UInt8((name.utf16.count + 1) * 2)
    bytes[offset + 0x42] = kind
    bytes[offset + 0x43] = 1
    put32(.max, into: &bytes, at: offset + 0x44)
    put32(right, into: &bytes, at: offset + 0x48)
    put32(child, into: &bytes, at: offset + 0x4C)
    put32(start, into: &bytes, at: offset + 0x74)
    put32(UInt32(size), into: &bytes, at: offset + 0x78)
}

private func put32(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
    for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
}
