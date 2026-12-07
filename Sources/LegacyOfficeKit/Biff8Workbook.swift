import Foundation

struct Biff8Workbook {
    private struct Record {
        let type: UInt16
        let body: Range<Int>
    }

    private enum RecordType {
        static let bof: UInt16 = 0x0809
        static let eof: UInt16 = 0x000A
        static let filePass: UInt16 = 0x002F
        static let boundSheet: UInt16 = 0x0085
        static let sst: UInt16 = 0x00FC
        static let continuation: UInt16 = 0x003C
        static let labelSst: UInt16 = 0x00FD
        static let label: UInt16 = 0x0204
        static let number: UInt16 = 0x0203
        static let rk: UInt16 = 0x027E
        static let mulRk: UInt16 = 0x00BD
        static let boolErr: UInt16 = 0x0205
        static let formula: UInt16 = 0x0006
        static let string: UInt16 = 0x0207
        static let array: UInt16 = 0x0221
        static let table: UInt16 = 0x0236
        static let sharedFormula: UInt16 = 0x04BC
        static let sub: UInt16 = 0x0091
        static let wsBool: UInt16 = 0x0081
    }

    private struct Sheet {
        let offset: Int
        let kind: UInt8
        let visibility: LegacyWorksheet.Visibility
        let name: String
    }

    private struct SharedString {
        let text: String
        let utf8Count: Int
    }

    private let stream: BinaryStream

    init(_ data: Data) {
        stream = BinaryStream(data)
    }

    func extract() throws -> LegacyWorkbook {
        var offset = 0
        let bof = try readRecord(at: &offset, until: stream.count)
        guard bof.type == RecordType.bof, bof.body.count >= 4,
              stream.uint16(at: bof.body.lowerBound) == 0x0600,
              stream.uint16(at: bof.body.lowerBound + 2) == 0x0005 else {
            throw LegacyOfficeError.unsupportedFormat
        }

        var sheets: [Sheet] = []
        var strings: [SharedString]?
        var budget = ExtractionBudget()
        while true {
            let record = try readRecord(at: &offset, until: stream.count)
            switch record.type {
            case RecordType.eof:
                return try workbook(sheets: sheets, after: offset, strings: strings ?? [], budget: &budget)
            case RecordType.filePass:
                throw LegacyOfficeError.encrypted
            case RecordType.boundSheet:
                let sheet = try readSheet(record)
                try budget.add(utf8Count: sheet.name.utf8.count)
                sheets.append(sheet)
            case RecordType.sst:
                guard strings == nil else { throw malformed("duplicate shared string table") }
                let segments = try continuations(of: record, at: &offset, until: stream.count)
                strings = try readSharedStrings(segments)
            default:
                continue
            }
        }
    }

    private func workbook(
        sheets: [Sheet], after globalsEnd: Int, strings: [SharedString], budget: inout ExtractionBudget
    ) throws -> LegacyWorkbook {
        let offsets = sheets.map(\.offset).sorted()
        var bounds: [Int: Int] = [:]
        for (offset, next) in zip(offsets, offsets.dropFirst() + [stream.count]) {
            guard offset >= globalsEnd, offset < next else { throw malformed("invalid or duplicate sheet offset") }
            bounds[offset] = next
        }

        var worksheets: [LegacyWorksheet] = []
        for sheet in sheets where sheet.kind == 0 {
            guard let end = bounds[sheet.offset],
                  let cells = try readCells(from: sheet.offset, until: end, strings: strings, budget: &budget) else {
                continue
            }
            worksheets.append(LegacyWorksheet(name: sheet.name, visibility: sheet.visibility, cells: cells))
        }
        return LegacyWorkbook(sheets: worksheets)
    }

    private func readSheet(_ record: Record) throws -> Sheet {
        try require(record, length: 8)
        let start = record.body.lowerBound
        let count = Int(stream[start + 6])
        let wide = stream[start + 7] & 1 != 0
        let end = start + 8 + count * (wide ? 2 : 1)
        guard (1...31).contains(count), end <= record.body.upperBound else { throw malformed("invalid sheet name") }
        let visibility: LegacyWorksheet.Visibility = switch stream[start + 4] & 3 {
        case 1: .hidden
        case 2: .veryHidden
        default: .visible
        }
        return Sheet(offset: Int(stream.uint32(at: start)), kind: stream[start + 5], visibility: visibility,
                     name: stream.unicode(in: start + 8..<end, wide: wide))
    }

    private func readSharedStrings(_ segments: [Range<Int>]) throws -> [SharedString] {
        guard let first = segments.first, first.count >= 8 else { throw malformed("truncated shared string table") }
        let unique = Int(stream.uint32(at: first.lowerBound + 4))
        let total = Int(stream.uint32(at: first.lowerBound))
        guard unique <= total, unique <= (segments.reduce(0) { $0 + $1.count } - 8) / 3 else {
            throw malformed("invalid shared string count")
        }
        var cursor = BiffStringCursor(stream: stream, segments: segments, prefix: 8)
        var budget = ExtractionBudget()
        var strings: [SharedString] = []
        for _ in 0..<unique {
            let text = try cursor.readString(rich: true)
            let count = text.utf8.count
            try budget.add(utf8Count: count)
            strings.append(SharedString(text: text, utf8Count: count))
        }
        return strings
    }

    private func readCells(
        from start: Int, until end: Int, strings: [SharedString], budget: inout ExtractionBudget
    ) throws -> [LegacyCell]? {
        var offset = start
        let bof = try readRecord(at: &offset, until: end)
        guard bof.type == RecordType.bof, bof.body.count >= 4,
              stream.uint16(at: bof.body.lowerBound) == 0x0600,
              stream.uint16(at: bof.body.lowerBound + 2) == 0x0010 else { throw malformed("invalid worksheet BOF") }

        var cells: [LegacyCell] = []
        var depth = 0
        var pendingFormula: (row: Int, column: Int)?
        while true {
            let record = try readRecord(at: &offset, until: end)
            let at = record.body.lowerBound
            if depth > 0 {
                if record.type == RecordType.bof { depth += 1 }
                if record.type == RecordType.eof { depth -= 1 }
                continue
            }
            if let pending = pendingFormula {
                switch record.type {
                case RecordType.array, RecordType.table, RecordType.sharedFormula, RecordType.sub:
                    continue
                case RecordType.string:
                    let segments = try continuations(of: record, at: &offset, until: end)
                    var cursor = BiffStringCursor(stream: stream, segments: segments)
                    let value = try cursor.readString(rich: false)
                    try budget.add(utf8Count: value.utf8.count)
                    cells.append(LegacyCell(row: pending.row, column: pending.column, value: .text(value),
                                            isFormulaResult: true))
                    pendingFormula = nil
                    continue
                default:
                    throw malformed("missing cached formula string")
                }
            }

            switch record.type {
            case RecordType.eof:
                return cells.sorted { ($0.row, $0.column) < ($1.row, $1.column) }
            case RecordType.bof:
                depth += 1
            case RecordType.wsBool:
                try require(record, length: 2)
                if stream.uint16(at: at) & 0x0010 != 0 { return nil }
            case RecordType.labelSst:
                try require(record, length: 10)
                let index = Int(stream.uint32(at: at + 6))
                guard index < strings.count else { throw malformed("invalid shared string index") }
                try append(.text(strings[index].text), record: record, budget: &budget, cells: &cells,
                           utf8Count: strings[index].utf8Count)
            case RecordType.label:
                try require(record, length: 9)
                let segments = try continuations(of: record, at: &offset, until: end)
                var cursor = BiffStringCursor(stream: stream, segments: segments, prefix: 6)
                try append(.text(cursor.readString(rich: false)), record: record, budget: &budget, cells: &cells)
            case RecordType.number:
                try require(record, length: 14)
                try append(.number(stream.double(at: at + 6)), record: record, budget: &budget, cells: &cells)
            case RecordType.rk:
                try require(record, length: 10)
                try append(.number(rk(at: at + 6)), record: record, budget: &budget, cells: &cells)
            case RecordType.mulRk:
                try readMultipleRK(record, budget: &budget, cells: &cells)
            case RecordType.boolErr:
                try require(record, length: 8)
                let value: LegacyCell.Value = stream[at + 7] == 0 ? .boolean(stream[at + 6] != 0) : .error(stream[at + 6])
                try append(value, record: record, budget: &budget, cells: &cells)
            case RecordType.formula:
                try require(record, length: 22)
                let result: LegacyCell.Value
                if stream.uint16(at: at + 12) != 0xFFFF {
                    result = .number(stream.double(at: at + 6))
                } else {
                    switch stream[at + 6] {
                    case 0:
                        pendingFormula = try cellPosition(record)
                        continue
                    case 1: result = .boolean(stream[at + 8] != 0)
                    case 2: result = .error(stream[at + 8])
                    case 3: continue
                    default: throw malformed("invalid cached formula type")
                    }
                }
                try append(result, record: record, budget: &budget, cells: &cells)
            default:
                continue
            }
        }
    }

    private func cellPosition(_ record: Record) throws -> (row: Int, column: Int) {
        let at = record.body.lowerBound
        let column = Int(stream.uint16(at: at + 2))
        guard column < 256 else { throw malformed("invalid BIFF8 column") }
        return (Int(stream.uint16(at: at)) + 1, column + 1)
    }

    private func append(
        _ value: LegacyCell.Value, record: Record, budget: inout ExtractionBudget,
        cells: inout [LegacyCell], utf8Count: Int? = nil
    ) throws {
        let position = try cellPosition(record)
        let textBytes: Int
        if let utf8Count {
            textBytes = utf8Count
        } else if case .text(let text) = value {
            textBytes = text.utf8.count
        } else {
            textBytes = 32
        }
        try budget.add(utf8Count: textBytes)
        cells.append(LegacyCell(row: position.row, column: position.column, value: value,
                                isFormulaResult: record.type == RecordType.formula))
    }

    private func readMultipleRK(_ record: Record, budget: inout ExtractionBudget, cells: inout [LegacyCell]) throws {
        let at = record.body.lowerBound
        try require(record, length: 12)
        let position = try cellPosition(record)
        let count = (record.body.count - 6) / 6
        let finalColumn = Int(stream.uint16(at: record.body.upperBound - 2)) + 1
        guard (record.body.count - 6) % 6 == 0, finalColumn <= 256,
              finalColumn - position.column + 1 == count else { throw malformed("invalid MulRK range") }
        for index in 0..<count {
            try budget.add(utf8Count: 32)
            cells.append(LegacyCell(row: position.row, column: position.column + index,
                                    value: .number(rk(at: at + 6 + index * 6)), isFormulaResult: false))
        }
    }

    private func rk(at offset: Int) -> Double {
        let bits = stream.uint32(at: offset)
        let value = bits & 2 != 0
            ? Double(Int32(bitPattern: bits) >> 2)
            : Double(bitPattern: UInt64(bits & ~UInt32(3)) << 32)
        return bits & 1 != 0 ? value / 100 : value
    }

    private func continuations(of record: Record, at offset: inout Int, until end: Int) throws -> [Range<Int>] {
        var segments = [record.body]
        while end - offset >= 4, stream.uint16(at: offset) == RecordType.continuation {
            segments.append(try readRecord(at: &offset, until: end).body)
        }
        return segments
    }

    private func require(_ record: Record, length: Int) throws {
        guard record.body.count >= length else { throw malformed("truncated BIFF record \(record.type)") }
    }

    private func readRecord(at offset: inout Int, until end: Int) throws -> Record {
        guard offset >= 0, end <= stream.count, end - offset >= 4 else { throw malformed("truncated BIFF record header") }
        let type = stream.uint16(at: offset)
        let length = Int(stream.uint16(at: offset + 2))
        let start = offset + 4
        guard length <= end - start else { throw malformed("truncated BIFF record body") }
        offset = start + length
        return Record(type: type, body: start..<offset)
    }

    private func malformed(_ reason: String) -> LegacyOfficeError { .malformed(reason) }
}

/// BIFF8 inserts an encoding byte when character data crosses a Continue boundary.
/// Counts, new string headers, rich-text runs and phonetic data use raw bytes.
private struct BiffStringCursor {
    let stream: BinaryStream
    let segments: [Range<Int>]
    private var segment = 0
    private var offset: Int

    init(stream: BinaryStream, segments: [Range<Int>], prefix: Int = 0) {
        self.stream = stream
        self.segments = segments
        offset = segments[0].lowerBound + prefix
    }

    mutating func readString(rich: Bool) throws -> String {
        try enterNextNonemptySegmentIfNeeded()
        guard available >= 3 else { throw invalidString }
        let count = Int(stream.uint16(at: offset))
        let flags = stream[offset + 2]
        offset += 3
        let hasRuns = rich && flags & 8 != 0
        let hasPhonetics = rich && flags & 4 != 0
        guard available >= (hasRuns ? 2 : 0) + (hasPhonetics ? 4 : 0) else { throw invalidString }
        let runBytes = hasRuns ? Int(stream.uint16(at: offset)) * 4 : 0
        if hasRuns { offset += 2 }
        let phoneticBytes = hasPhonetics ? Int(stream.uint32(at: offset)) : 0
        if hasPhonetics { offset += 4 }

        var wide = flags & 1 != 0
        var units: [UInt16] = []
        while units.count < count {
            if available == 0 {
                try enterNextNonemptySegmentIfNeeded()
                wide = stream[offset] & 1 != 0
                offset += 1
            }
            let width = wide ? 2 : 1
            let characters = min(count - units.count, available / width)
            guard characters > 0 else { throw invalidString }
            for _ in 0..<characters {
                units.append(wide ? stream.uint16(at: offset) : UInt16(stream[offset]))
                offset += width
            }
        }

        var skip = runBytes + phoneticBytes
        while skip > 0 {
            try enterNextNonemptySegmentIfNeeded()
            let step = min(skip, available)
            offset += step
            skip -= step
        }
        return String(decoding: units, as: UTF16.self)
    }

    private var available: Int { segments[segment].upperBound - offset }
    private var invalidString: LegacyOfficeError { .malformed("truncated BIFF8 Unicode string") }

    private mutating func enterNextNonemptySegmentIfNeeded() throws {
        while available == 0 {
            segment += 1
            guard segment < segments.count else { throw invalidString }
            offset = segments[segment].lowerBound
        }
    }
}
