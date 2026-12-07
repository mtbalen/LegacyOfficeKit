import Foundation

struct PowerPointPresentation {
    private struct Record {
        let type: UInt16
        let version: UInt16
        let instance: UInt16
        let body: Range<Int>
    }

    private enum RecordType {
        static let document: UInt16 = 0x03E8
        static let slide: UInt16 = 0x03EE
        static let slidePersist: UInt16 = 0x03F3
        static let slideShowInfo: UInt16 = 0x03F9
        static let drawing: UInt16 = 0x040C
        static let textChars: UInt16 = 0x0FA0
        static let textBytes: UInt16 = 0x0FA8
        static let slideList: UInt16 = 0x0FF0
        static let userEdit: UInt16 = 0x0FF5
        static let currentUser: UInt16 = 0x0FF6
        static let persistDirectory: UInt16 = 0x1772
        static let drawingContainer: UInt16 = 0xF002
        static let shapeGroup: UInt16 = 0xF003
        static let shape: UInt16 = 0xF004
        static let clientTextbox: UInt16 = 0xF00D
    }

    private struct SlideReference {
        let offset: Int
        var outline: [String] = []
    }

    private let stream: BinaryStream

    init(_ data: Data) {
        stream = BinaryStream(data)
    }

    func extract(currentUser: Data) throws -> LegacyPresentation {
        let user = BinaryStream(currentUser)
        var start = 0
        let current = try readRecord(in: user, at: &start, until: user.count)
        guard current.type == RecordType.currentUser, current.version == 0, current.body.count >= 20 else {
            throw malformed("invalid CurrentUserAtom")
        }
        let currentStart = current.body.lowerBound
        let token = user.uint32(at: currentStart + 4)
        if token == 0xF3D1C4DF { throw LegacyOfficeError.encrypted }
        guard token == 0xE391C05F else { throw malformed("invalid CurrentUserAtom token") }
        let newestEdit = Int(user.uint32(at: currentStart + 8))
        let (documentID, directory) = try readEditHistory(from: newestEdit)
        guard let documentOffset = directory[documentID] else { throw malformed("missing document persist object") }
        let document = try container(ofType: RecordType.document, at: documentOffset, until: newestEdit)

        var budget = ExtractionBudget()
        var references: [SlideReference] = []
        var offset = document.body.lowerBound
        var listFound = false
        while offset < document.body.upperBound {
            let child = try readRecord(in: stream, at: &offset, until: document.body.upperBound)
            if child.type == RecordType.slideList, child.instance == 0 {
                guard !listFound, child.version == 15 else { throw malformed("invalid presentation slide list") }
                references = try readSlideList(child, directory: directory, budget: &budget)
                listFound = true
            }
        }

        let starts = (references.map(\.offset) + [documentOffset]).sorted()
        var bounds: [Int: Int] = [:]
        for (start, next) in zip(starts, starts.dropFirst() + [newestEdit]) {
            guard start < next else { throw malformed("duplicate or out-of-range slide persist object") }
            bounds[start] = next
        }
        guard document.body.upperBound <= (bounds[documentOffset] ?? 0) else {
            throw malformed("overlapping presentation objects")
        }

        var slides: [LegacySlide] = []
        for (index, reference) in references.enumerated() {
            guard let end = bounds[reference.offset] else { throw malformed("missing slide bound") }
            let slide = try container(ofType: RecordType.slide, at: reference.offset, until: end)
            var blocks = reference.outline
            let hidden = try readSlide(slide, blocks: &blocks, budget: &budget)
            slides.append(LegacySlide(number: index + 1, isHidden: hidden, textBlocks: blocks))
        }
        return LegacyPresentation(slides: slides)
    }

    private func readEditHistory(from newestEdit: Int) throws -> (UInt32, [UInt32: Int]) {
        var editOffset = newestEdit
        var documentID: UInt32 = 0
        var directory: [UInt32: Int] = [:]
        repeat {
            var offset = editOffset
            let edit = try readRecord(in: stream, at: &offset, until: stream.count)
            guard edit.type == RecordType.userEdit, edit.version == 0, edit.body.count >= 28 else {
                throw malformed("invalid UserEditAtom")
            }
            let start = edit.body.lowerBound
            if editOffset == newestEdit {
                if edit.body.count >= 32, stream.uint32(at: start + 28) != 0 {
                    throw LegacyOfficeError.encrypted
                }
                documentID = stream.uint32(at: start + 16)
            }
            let previous = Int(stream.uint32(at: start + 8))
            let persistOffset = Int(stream.uint32(at: start + 12))
            guard previous <= persistOffset, persistOffset < editOffset else {
                throw malformed("out-of-order PowerPoint edit history")
            }
            try readPersistDirectory(at: persistOffset, until: editOffset, into: &directory)
            editOffset = previous
        } while editOffset != 0
        return (documentID, directory)
    }

    private func readPersistDirectory(at start: Int, until end: Int, into directory: inout [UInt32: Int]) throws {
        var offset = start
        let persist = try readRecord(in: stream, at: &offset, until: end)
        guard persist.type == RecordType.persistDirectory, persist.version == 0 else {
            throw malformed("invalid PersistDirectoryAtom")
        }
        offset = persist.body.lowerBound
        while offset < persist.body.upperBound {
            guard persist.body.upperBound - offset >= 4 else { throw malformed("truncated persist directory entry") }
            let packed = stream.uint32(at: offset)
            let base = packed & 0x000F_FFFF
            let count = Int(packed >> 20)
            offset += 4
            guard base > 0, count > 0, base + UInt32(count) <= 0x0010_0000,
                  count <= (persist.body.upperBound - offset) / 4 else {
                throw malformed("invalid persist directory range")
            }
            for index in 0..<count {
                let id = base + UInt32(index)
                // The latest edit wins. Older edits fill out the remainder of the directory.
                if directory[id] == nil { directory[id] = Int(stream.uint32(at: offset)) }
                offset += 4
            }
        }
    }

    private func readSlideList(
        _ list: Record, directory: [UInt32: Int], budget: inout ExtractionBudget
    ) throws -> [SlideReference] {
        var slides: [SlideReference] = []
        var offset = list.body.lowerBound
        while offset < list.body.upperBound {
            let child = try readRecord(in: stream, at: &offset, until: list.body.upperBound)
            switch child.type {
            case RecordType.slidePersist:
                guard child.body.count >= 20,
                      let slideOffset = directory[stream.uint32(at: child.body.lowerBound)] else {
                    throw malformed("missing slide persist object")
                }
                try budget.add(utf8Count: 0)
                slides.append(SlideReference(offset: slideOffset))
            case RecordType.textChars, RecordType.textBytes:
                guard !slides.isEmpty else { throw malformed("outline text without a slide") }
                try appendText(child, to: &slides[slides.count - 1].outline, budget: &budget)
            default:
                continue
            }
        }
        return slides
    }

    private func readSlide(_ slide: Record, blocks: inout [String], budget: inout ExtractionBudget) throws -> Bool {
        var offset = slide.body.lowerBound
        var hidden = false
        while offset < slide.body.upperBound {
            let child = try readRecord(in: stream, at: &offset, until: slide.body.upperBound)
            switch child.type {
            case RecordType.slideShowInfo:
                guard child.body.count >= 12 else { throw malformed("truncated slide-show information") }
                hidden = stream[child.body.lowerBound + 10] & 4 != 0
            case RecordType.drawing:
                try readDrawing(child, blocks: &blocks, budget: &budget)
            default:
                continue
            }
        }
        return hidden
    }

    private func readDrawing(_ drawing: Record, blocks: inout [String], budget: inout ExtractionBudget) throws {
        var pending = [drawing.body]
        while let range = pending.popLast() {
            var offset = range.lowerBound
            while offset < range.upperBound {
                let record = try readRecord(in: stream, at: &offset, until: range.upperBound)
                switch record.type {
                case RecordType.drawingContainer, RecordType.shapeGroup, RecordType.shape:
                    guard record.version == 15 else { throw malformed("invalid OfficeArt container") }
                    guard pending.count < 256 else { throw LegacyOfficeError.limitExceeded("OfficeArt nesting depth") }
                    pending.append(offset..<range.upperBound)
                    pending.append(record.body)
                    offset = range.upperBound
                case RecordType.clientTextbox:
                    var textOffset = record.body.lowerBound
                    while textOffset < record.body.upperBound {
                        let atom = try readRecord(in: stream, at: &textOffset, until: record.body.upperBound)
                        // OutlineTextRefAtom points to text already emitted from the slide list.
                        if atom.type == RecordType.textChars || atom.type == RecordType.textBytes {
                            try appendText(atom, to: &blocks, budget: &budget)
                        }
                    }
                default:
                    continue
                }
            }
        }
    }

    private func appendText(_ record: Record, to blocks: inout [String], budget: inout ExtractionBudget) throws {
        let wide = record.type == RecordType.textChars
        guard !wide || record.body.count.isMultiple(of: 2) else { throw malformed("odd UTF-16 text length") }
        guard record.body.count <= 64 * 1024 * 1024 else { throw LegacyOfficeError.limitExceeded("PowerPoint text atom") }
        let text = stream.unicode(in: record.body, wide: wide)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{000B}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            try budget.add(utf8Count: text.utf8.count)
            blocks.append(text)
        }
    }

    private func container(ofType type: UInt16, at start: Int, until end: Int) throws -> Record {
        var offset = start
        let record = try readRecord(in: stream, at: &offset, until: end)
        guard record.type == type, record.version == 15 else { throw malformed("invalid PowerPoint container \(type)") }
        return record
    }

    private func readRecord(in stream: BinaryStream, at offset: inout Int, until end: Int) throws -> Record {
        guard offset >= 0, end <= stream.count, end - offset >= 8 else {
            throw malformed("truncated PowerPoint record header")
        }
        let options = stream.uint16(at: offset)
        let type = stream.uint16(at: offset + 2)
        let length = Int(stream.uint32(at: offset + 4))
        let start = offset + 8
        guard length <= end - start else { throw malformed("truncated PowerPoint record body") }
        offset = start + length
        return Record(type: type, version: options & 15, instance: options >> 4, body: start..<offset)
    }

    private func malformed(_ reason: String) -> LegacyOfficeError { .malformed(reason) }
}
