import Foundation
import LegacyOfficeKit
import Testing

@Test func extractsBiff8WorkbookAndCachedValues() throws {
    let workbook = try LegacyOfficeExtractor.workbook(from: compound([("Workbook", workbookStream())]))
    #expect(workbook.sheets.map(\.name) == ["Résumé", "Hidden"])
    let first = try #require(workbook.sheets.first)
    #expect(first.visibility == .visible)
    #expect(first.cells.map(\.row) == [1, 1, 2, 2, 2, 3, 3, 4])
    #expect(first.cells.map(\.column) == [1, 3, 1, 2, 3, 1, 2, 1])
    #expect(first.cells.map(\.value) == [
        .text("a😀"), .text("é"), .number(1.25), .number(-7), .number(2.5), .boolean(true), .error(0x07), .text("A雪")
    ])
    #expect(first.cells.map(\.isFormulaResult) == [false, false, false, false, false, false, false, true])
    #expect(workbook.sheets.last?.visibility == .veryHidden)
    #expect(workbook.sheets.last?.cells.first?.value == .text("Hidden cell"))
    #expect(workbook.plainText == "Résumé\na😀\té\n1.25\t-7.0\t2.5\nTRUE\t#DIV/0!\nA雪")
}

@Test func extractsCurrentPowerPointSlidesInPresentationOrder() throws {
    let (document, user) = presentationStreams()
    let data = compound([("PowerPoint Document", document), ("Current User", user)])
    let presentation = try LegacyOfficeExtractor.presentation(from: data)
    #expect(presentation.slides.map(\.number) == [1, 2])
    #expect(presentation.slides.map(\.isHidden) == [false, true])
    #expect(presentation.slides[0].textBlocks == ["Résumé\nLine", "雪\nNext", "Résumé\nLine"])
    #expect(presentation.slides[1].textBlocks == ["Second slide"])
    #expect(presentation.plainText == "Résumé\nLine\n雪\nNext\nRésumé\nLine")
}

@Test func readsRegularCompoundStreamAndDataSlice() throws {
    let stream = workbookStream() + [UInt8](repeating: 0, count: 4096)
    let bytes = Data([9, 8, 7]) + compound([("Book", stream)])
    let result = try LegacyOfficeExtractor.extract(from: bytes.dropFirst(3), format: .xls)
    #expect(result.plainText.contains("Résumé"))
}

@Test func infersFormatFromFileExtension() throws {
    let (document, user) = presentationStreams()
    let data = compound([("PowerPoint Document", document), ("Current User", user)])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).PPT")
    defer { try? FileManager.default.removeItem(at: url) }
    try data.write(to: url)
    guard case .presentation(let presentation) = try LegacyOfficeExtractor.extract(from: url) else {
        Issue.record("Expected presentation")
        return
    }
    #expect(presentation.slides.count == 2)
}

@Test func rejectsEncryptedAndUnsupportedFiles() throws {
    let encryptedWorkbook = biffBof(5) + biff(0x002F, [0, 0]) + biff(0x000A)
    #expect(throws: LegacyOfficeError.encrypted) {
        try LegacyOfficeExtractor.workbook(from: compound([("Workbook", encryptedWorkbook)]))
    }
    let (document, user) = presentationStreams(token: 0xF3D1C4DF)
    #expect(throws: LegacyOfficeError.encrypted) {
        try LegacyOfficeExtractor.presentation(from: compound([("PowerPoint Document", document), ("Current User", user)]))
    }
    #expect(throws: LegacyOfficeError.unsupportedFormat) {
        try LegacyOfficeExtractor.workbook(from: Data([1, 2, 3]))
    }
    let oldBiff = biff(0x0809, le16(0x0500) + le16(5)) + biff(0x000A)
    #expect(throws: LegacyOfficeError.unsupportedFormat) {
        try LegacyOfficeExtractor.workbook(from: compound([("Book", oldBiff)]))
    }
}

@Test func rejectsCorruptWorkbookAndPresentationRecords() throws {
    let brokenWorkbook = Array(workbookStream().dropLast())
    #expect(throws: LegacyOfficeError.malformed("truncated BIFF record header")) {
        try LegacyOfficeExtractor.workbook(from: compound([("Workbook", brokenWorkbook)]))
    }
    let (brokenDocument, user) = presentationStreams(cyclicEdit: true)
    #expect(throws: LegacyOfficeError.malformed("out-of-order PowerPoint edit history")) {
        try LegacyOfficeExtractor.presentation(from: compound([
            ("PowerPoint Document", brokenDocument), ("Current User", user),
        ]))
    }
    let (oddUnicode, validUser) = presentationStreams(oddUnicode: true)
    #expect(throws: LegacyOfficeError.malformed("odd UTF-16 text length")) {
        try LegacyOfficeExtractor.presentation(from: compound([
            ("PowerPoint Document", oddUnicode), ("Current User", validUser),
        ]))
    }
    let signature = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    #expect(throws: LegacyOfficeError.self) { try LegacyOfficeExtractor.workbook(from: signature) }
}

private func workbookStream() -> [UInt8] {
    var sst = biff(0x00FC, le32(2) + le32(2) + le16(3) + [8] + le16(1) + [0x61])
    sst += biff(0x003C, [1] + utf16("😀") + [0, 0])
    sst += biff(0x003C, [0, 0] + le16(1) + [0, 0xE9])
    var visible = biffBof(0x0010)
    visible += biff(0x00FD, cell(0, 0) + le32(0))
    visible += biff(0x00FD, cell(0, 2) + le32(1))
    visible += biff(0x0203, cell(1, 0) + le64(Double(1.25).bitPattern))
    let firstRK = le16(0) + le32(UInt32(bitPattern: -7 << 2) | 2)
    let secondRK = le16(0) + le32((250 << 2) | 3)
    visible += biff(0x00BD, le16(1) + le16(1) + firstRK + secondRK + le16(2))
    visible += biff(0x0205, cell(2, 0) + [1, 0])
    visible += biff(0x0205, cell(2, 1) + [0x07, 1])
    visible += biff(0x0006, cell(3, 0) + [0, 0, 0, 0, 0, 0, 0xFF, 0xFF] + [UInt8](repeating: 0, count: 8))
    visible += biff(0x04BC)
    visible += biff(0x0207, le16(2) + [0, 0x41])
    visible += biff(0x003C, [1] + utf16("雪"))
    visible += biff(0x000A)
    let hiddenText = "Hidden cell"
    let hidden = biffBof(0x0010) + biff(0x0204, cell(0, 0) + le16(hiddenText.utf16.count) + [0] + hiddenText.utf8)
        + biff(0x000A)
    func globals(visibleOffset: Int, hiddenOffset: Int) -> [UInt8] {
        biffBof(5) + boundSheet("Résumé", offset: visibleOffset) + boundSheet("Hidden", offset: hiddenOffset, state: 2)
            + sst + biff(0x000A)
    }
    // The second tab is physically stored first.
    let globalsSize = globals(visibleOffset: 0, hiddenOffset: 0).count
    return globals(visibleOffset: globalsSize + hidden.count, hiddenOffset: globalsSize) + hidden + visible
}

private func presentationStreams(
    token: UInt32 = 0xE391C05F, cyclicEdit: Bool = false, oddUnicode: Bool = false
) -> (document: [UInt8], currentUser: [UInt8]) {
    let title = ppt(0x0FA8, bytes: [0x52, 0xE9, 0x73, 0x75, 0x6D, 0xE9, 0x0D] + Array("Line".utf8))
    let textbox = ppt(0xF00D, version: 15, bytes: ppt(0x0F9F, bytes: le32(4))
                      + ppt(0x0FA0, bytes: oddUnicode ? [0x30] : utf16("雪\u{000B}Next")))
    let outlineRef = ppt(0xF00D, version: 15, bytes: ppt(0x0F9E, bytes: le32(0)))
    let repeatedTitle = ppt(0xF00D, version: 15, bytes: ppt(0x0F9F, bytes: le32(4)) + title)
    let shapes = ppt(0xF004, version: 15, bytes: outlineRef) + ppt(0xF004, version: 15, bytes: textbox)
        + ppt(0xF004, version: 15, bytes: repeatedTitle)
    let group = ppt(0xF003, version: 15, bytes: shapes)
    let drawing = ppt(0x040C, version: 15, bytes: ppt(0xF002, version: 15, bytes: group))
    var hiddenFlags = [UInt8](repeating: 0, count: 16)
    hiddenFlags[10] = 4
    var document = ppt(0x03EE, version: 15, bytes: ppt(0x03F9, bytes: hiddenFlags))
    let staleSlideOffset = document.count
    document += ppt(0x03EE, version: 15, bytes: [])
    let oldDocumentOffset = document.count
    document += ppt(0x03E8, version: 15, bytes: [])
    let oldDirectoryOffset = document.count
    document += ppt(0x1772, bytes: le32(0x0030_0001) + le32(oldDocumentOffset) + le32(staleSlideOffset) + le32(0))
    let oldEditOffset = document.count
    document += edit(previous: 0, directory: oldDirectoryOffset)
    let revisedSlideOffset = document.count
    document += ppt(0x03EE, version: 15, bytes: drawing)
    let newDocumentOffset = document.count
    let slide1 = ppt(0x03F3, bytes: le32(2) + [UInt8](repeating: 0, count: 16))
    let slide2 = ppt(0x03F3, bytes: le32(3) + [UInt8](repeating: 0, count: 16))
    let textHeader = ppt(0x0F9F, bytes: le32(0))
    let secondTitle = ppt(0x0FA8, bytes: Array("Second slide".utf8))
    let outline = ppt(0x0FF0, version: 15, bytes: slide1 + textHeader + title + slide2 + textHeader + secondTitle)
    let notes = ppt(0x0FF0, version: 15, instance: 2, bytes: ppt(0x0FA8, bytes: Array("Speaker notes".utf8)))
    document += ppt(0x03E8, version: 15, bytes: notes + outline)
    let newDirectoryOffset = document.count
    document += ppt(0x1772, bytes: le32(0x0020_0001) + le32(newDocumentOffset) + le32(revisedSlideOffset))
    let newEditOffset = document.count
    document += edit(previous: cyclicEdit ? newEditOffset : oldEditOffset, directory: newDirectoryOffset)
    return (document, ppt(0x0FF6, bytes: le32(20) + le32(token) + le32(newEditOffset) + [UInt8](repeating: 0, count: 8)))
}

private func cell(_ row: Int, _ column: Int) -> [UInt8] { le16(row) + le16(column) + le16(0) }
private func biff(_ type: Int, _ bytes: [UInt8] = []) -> [UInt8] { le16(type) + le16(bytes.count) + bytes }
private func biffBof(_ kind: Int) -> [UInt8] { biff(0x0809, le16(0x0600) + le16(kind) + [UInt8](repeating: 0, count: 12)) }
private func boundSheet(_ name: String, offset: Int, state: UInt8 = 0) -> [UInt8] {
    biff(0x0085, le32(offset) + [state, 0, UInt8(name.utf16.count), 1] + utf16(name))
}
private func ppt(_ type: Int, version: Int = 0, instance: Int = 0, bytes: [UInt8]) -> [UInt8] {
    le16((instance << 4) | version) + le16(type) + le32(bytes.count) + bytes
}
private func edit(previous: Int, directory: Int) -> [UInt8] {
    ppt(0x0FF5, bytes: le32(0) + le32(0) + le32(previous) + le32(directory) + le32(1) + le32(4) + le32(0))
}
private func utf16(_ text: String) -> [UInt8] { text.utf16.flatMap(le16) }
private func le16(_ value: some BinaryInteger) -> [UInt8] {
    [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]
}
private func le32(_ value: some BinaryInteger) -> [UInt8] { le16(value) + le16(value >> 16) }
private func le64(_ value: UInt64) -> [UInt8] { le32(value) + le32(value >> 32) }
