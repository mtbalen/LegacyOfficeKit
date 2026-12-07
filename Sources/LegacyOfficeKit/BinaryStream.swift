import Foundation

/// A zero-based stream. Callers validate containing record spans before reading individual fields.
struct BinaryStream {
    let data: Data

    init(_ data: Data) {
        self.data = data.startIndex == 0 ? data : Data(data)
    }

    var count: Int { data.count }

    subscript(offset: Int) -> UInt8 { data[offset] }

    func uint16(at offset: Int) -> UInt16 {
        UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
    }

    func uint32(at offset: Int) -> UInt32 {
        UInt32(uint16(at: offset)) | UInt32(uint16(at: offset + 2)) << 16
    }

    func double(at offset: Int) -> Double {
        Double(bitPattern: UInt64(uint32(at: offset)) | UInt64(uint32(at: offset + 4)) << 32)
    }

    func unicode(in range: Range<Int>, wide: Bool) -> String {
        if wide {
            let units = (0..<(range.count / 2)).lazy.map { uint16(at: range.lowerBound + $0 * 2) }
            return String(decoding: units, as: UTF16.self)
        }
        return String(decoding: data[range].lazy.map(UInt16.init), as: UTF16.self)
    }
}

/// Limits the materialized index even when many cells refer to the same long shared string.
struct ExtractionBudget {
    private var entries = 0
    private var bytes = 0

    mutating func add(utf8Count: Int) throws {
        entries += 1
        bytes += utf8Count + 1
        guard entries <= 1_000_000, bytes <= 64 * 1024 * 1024 else {
            throw LegacyOfficeError.limitExceeded("one million entries or 64 MiB of extracted text")
        }
    }
}
