# LegacyOfficeKit

LegacyOfficeKit extracts indexable text from binary Excel 97–2003 `.xls` and PowerPoint 97–2003 `.ppt` files. It is a Swift 6.1 package for macOS 13 and iOS 16 or later. The package uses the shared `CfbKit` library product from the private MsgKit repository, pinned to 0.4.0.

```swift
import Foundation
import LegacyOfficeKit

let document = try LegacyOfficeExtractor.extract(from: fileURL)
index(document.plainText)

switch document {
case .workbook(let workbook):
    for sheet in workbook.sheets {
        for cell in sheet.cells {
            print(sheet.name, cell.row, cell.column, cell.value.plainText)
        }
    }
case .presentation(let presentation):
    for slide in presentation.slides {
        print(slide.number, slide.plainText)
    }
}
```

For in-memory files, use `LegacyOfficeExtractor.extract(from: data, format: .xls)` or pass `.ppt`. The URL entry point also accepts an explicit format when a filename extension is unavailable or inaccurate. `LegacyOfficeError` distinguishes unsupported formats, encryption, malformed streams and extraction limits.

## Excel

The workbook preserves worksheet tab order and returns populated cells with one-based row and column coordinates. It reads BIFF8 shared and inline strings, numbers, Boolean values, errors and cached formula values. Formula results use the last stored cache. Formulas are never evaluated. Numeric values use their raw stored representation, including date serials and percentages.

Workbook `plainText` includes visible worksheet names and cell text. It separates occupied rows with newlines and populated cells on the same row with tabs. The typed worksheet results include hidden and very hidden sheets. Extraction includes cell values in hidden rows and columns. Chart and macro sheets, dialog sheets, cell comments, text boxes and embedded objects are outside the indexing scope.

## PowerPoint

The presentation follows the current edit's logical slide order and returns text from slide outlines and OfficeArt text boxes. It normalizes slide paragraph and line breaks to newlines. Presentation `plainText` includes visible slides with extracted text. The typed slide results include hidden and empty slides. Speaker notes, master text, comments, WordArt geometry, embedded objects and image text are outside the indexing scope.

Both readers require compound-file inputs. Earlier BIFF and PowerPoint versions, password-encrypted documents, and `.xlsx` and `.pptx` are outside the supported formats. Extraction limits are 256 MiB of input, a one-million-entry budget and a 64 MiB text budget. The workbook shared-string table uses a separate budget with the same entry and text ceilings. OfficeArt traversal has a nesting limit of 256.

## Verification

Run `swift test` from this directory. Tests use generated compound files covering mini streams and regular streams, Unicode continuation records, cached formulas, incremental PowerPoint edits, encrypted files and malformed records.

- [Microsoft Excel Binary File Format specification](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-xls/)
- [Microsoft PowerPoint Binary File Format specification](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-ppt/)
