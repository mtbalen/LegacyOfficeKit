import CfbKit
import Foundation

public enum LegacyOfficeFormat: String, Sendable {
    case xls
    case ppt
}

public enum LegacyOfficeError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedFormat
    case encrypted
    case malformed(String)
    case limitExceeded(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat: "Expected a BIFF8 Excel workbook or a PowerPoint 97–2003 presentation."
        case .encrypted: "The Office document is encrypted."
        case .malformed(let reason): "Malformed Office document (\(reason))."
        case .limitExceeded(let reason): "Office extraction limit exceeded (\(reason))."
        }
    }
}

public enum LegacyOfficeDocument: Sendable, Equatable {
    case workbook(LegacyWorkbook)
    case presentation(LegacyPresentation)

    /// Searchable text from visible sheets or slides, in document order.
    public var plainText: String {
        switch self {
        case .workbook(let workbook): workbook.plainText
        case .presentation(let presentation): presentation.plainText
        }
    }
}

public struct LegacyWorkbook: Sendable, Equatable {
    public let sheets: [LegacyWorksheet]

    public var plainText: String {
        sheets.lazy.filter { $0.visibility == .visible }.map(\.plainText).joined(separator: "\n\n")
    }
}

public struct LegacyWorksheet: Sendable, Equatable {
    public enum Visibility: Sendable, Equatable {
        case visible
        case hidden
        case veryHidden
    }

    public let name: String
    public let visibility: Visibility
    /// Populated cells in row and column order. Empty positions are omitted.
    public let cells: [LegacyCell]

    public var plainText: String {
        var text = name
        var previousRow: Int?
        for cell in cells {
            text.append(previousRow == cell.row ? "\t" : "\n")
            text.append(cell.value.plainText)
            previousRow = cell.row
        }
        return text
    }
}

public struct LegacyCell: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case text(String)
        case number(Double)
        case boolean(Bool)
        case error(UInt8)

        public var plainText: String {
            switch self {
            case .text(let text): text
            case .number(let number): String(number)
            case .boolean(let value): value ? "TRUE" : "FALSE"
            case .error(0x00): "#NULL!"
            case .error(0x07): "#DIV/0!"
            case .error(0x0F): "#VALUE!"
            case .error(0x17): "#REF!"
            case .error(0x1D): "#NAME?"
            case .error(0x24): "#NUM!"
            case .error(0x2A): "#N/A"
            case .error(0x2B): "#GETTING_DATA"
            case .error: "#ERROR!"
            }
        }
    }

    /// One-based worksheet row and column.
    public let row: Int
    public let column: Int
    public let value: Value
    public let isFormulaResult: Bool
}

public struct LegacyPresentation: Sendable, Equatable {
    public let slides: [LegacySlide]

    public var plainText: String {
        slides.lazy.filter { !$0.isHidden && !$0.textBlocks.isEmpty }.map(\.plainText).joined(separator: "\n\n")
    }
}

public struct LegacySlide: Sendable, Equatable {
    /// One-based position in the deck, including hidden slides.
    public let number: Int
    public let isHidden: Bool
    public let textBlocks: [String]

    public var plainText: String { textBlocks.joined(separator: "\n") }
}

public enum LegacyOfficeExtractor {
    /// Reads the format indicated by the path's extension unless `format` is supplied.
    public static func extract(from url: URL, format: LegacyOfficeFormat? = nil) throws -> LegacyOfficeDocument {
        guard let format = format ?? LegacyOfficeFormat(rawValue: url.pathExtension.lowercased()) else {
            throw LegacyOfficeError.unsupportedFormat
        }
        return try extract(from: Data(contentsOf: url, options: .mappedIfSafe), format: format)
    }

    public static func extract(from data: Data, format: LegacyOfficeFormat) throws -> LegacyOfficeDocument {
        switch format {
        case .xls: try .workbook(workbook(from: data))
        case .ppt: try .presentation(presentation(from: data))
        }
    }

    public static func workbook(from data: Data) throws -> LegacyWorkbook {
        let file = try compoundFile(data)
        let stream = try requiredStream("Workbook", alternateName: "Book", in: file)
        return try Biff8Workbook(stream).extract()
    }

    public static func presentation(from data: Data) throws -> LegacyPresentation {
        let file = try compoundFile(data)
        let currentUser = try requiredStream("Current User", in: file)
        let stream = try requiredStream("PowerPoint Document", in: file)
        return try PowerPointPresentation(stream).extract(currentUser: currentUser)
    }

    private static func compoundFile(_ data: Data) throws -> CompoundFile {
        guard data.count <= 256 * 1024 * 1024 else { throw LegacyOfficeError.limitExceeded("256 MiB input") }
        guard CompoundFile.isCompoundFile(data) else { throw LegacyOfficeError.unsupportedFormat }
        do {
            return try CompoundFile(data: data)
        } catch let error as CompoundFileError {
            switch error {
            case .unreadable(let reason): throw LegacyOfficeError.malformed(reason)
            }
        }
    }

    private static func requiredStream(
        _ name: String,
        alternateName: String? = nil,
        in file: CompoundFile
    ) throws -> Data {
        let entry = file.entry(at: name) ?? alternateName.flatMap { file.entry(at: $0) }
        guard let entry, entry.isStream else {
            if file.entry(at: "EncryptedPackage")?.isStream == true,
               file.entry(at: "EncryptionInfo")?.isStream == true {
                throw LegacyOfficeError.encrypted
            }
            throw LegacyOfficeError.unsupportedFormat
        }
        let stream = file.read(entry)
        guard stream.count == entry.size else { throw LegacyOfficeError.malformed("truncated \(name) stream") }
        return stream
    }
}
