import Testing
@testable import VeilUI

@Suite struct PreviewDataTests {
    @Test func quotedMultilineCSV() {
        let input = "\u{feff}name,note,age\r\n\"Doe, Jane\",\"a \"\"quote\"\"\r\nline\",12\r\n李,猫,\r\n"
        let table = PreviewTable(source: input, separator: ",")
        #expect(table?.columns == ["name", "note", "age"])
        #expect(table?.rows == [["Doe, Jane", "a \"quote\"\r\nline", "12"], ["李", "猫", ""]])
        #expect(PreviewTable(source: "a\n\"unfinished", separator: ",") == nil)
    }

    @Test func tabSeparatedValuesAndLimits() {
        let table = PreviewTable(source: "a\tb\n1\n2\t3\t4", separator: "\t")
        #expect(table?.columns == ["a", "b", ""])
        #expect(table?.rows == [["1"], ["2", "3", "4"]])
        #expect(PreviewTable(source: String(repeating: "1\n", count: 10002), separator: ",")?.truncated == true)
    }

    @Test func nestedJSON() throws {
        let node = try PreviewNode(json: #"{"a.b":[true,"茶",null]}"#, lines: false)
        let items = try #require(node.children?.first?.children)
        #expect(items.map(\.value) == ["true", "\"茶\"", "null"])
        #expect(items[1].path == #"$["a.b"][1]"#)
        #expect(try PreviewNode(json: "2.4", lines: false).value == "2.4")
        let rows = try PreviewNode(json: "1\r\n\n{\"name\":1}", lines: true)
        #expect(rows.children?.count == 2)
        #expect(throws: (any Error).self) { _ = try PreviewNode(json: "{", lines: true) }
    }

    @Test func dispatchFormats() {
        for ext in ["MD", "csv", "tsv", "ndjson", "jsonl", "json", "tex", "mmd", "html"] {
            #expect(FileReaderKind("example." + ext)?.hasSource == true)
        }
        for ext in ["ZIP", "sqlite", "pdf", "docx", "pptx", "xlsx", "mp4", "wav"] {
            #expect(FileReaderKind("example." + ext)?.hasSource == false)
        }
        #expect(FileReaderKind("example.swift") == nil)
        #expect(MarkdownParser.blocks("$$\nx^2\n$$") == [.code(language: "math", code: "x^2")])
        #expect(MarkdownParser.blocks("$$y$$") == [.code(language: "math", code: "y")])
        #expect(MarkdownParser.blocks("~~~text\n$$y$$\n~~~") == [.code(language: "text", code: "$$y$$")])
    }
}
