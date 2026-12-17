import SwiftUI
import Testing
@testable import VeilUI

@Suite struct ConfigPreviewTests {
    @Test func recognizesTypesWithoutPromisingAYAMLOrTOMLTree() {
        #expect(FileReaderKind("docs/OPTIONS.JSONC") == .jsonComments)
        #expect(FileReaderKind("src/tsconfig.build.json") == .jsonComments)
        #expect(FileReaderKind("jsconfig.json") == .jsonComments)
        #expect(FileReaderKind("App.xcstrings") == .json)
        #expect(FileReaderKind("Package.resolved") == .json)
        #expect(FileReaderKind("Examples/Info.PLIST") == .propertyList)
        #expect(FileReaderKind("Access.entitlements") == .propertyList)
        #expect(FileReaderKind("Localized.stringsdict") == .propertyList)
        #expect(FileReaderKind("Project.yaml") == nil)
        #expect(FileReaderKind("Example.toml") == nil)
        #expect(FileReaderKind("source.xml") == nil)
        #expect(FileReaderKind.sourceLanguage(for: "Config.YML") == "yaml")
        #expect(FileReaderKind.sourceLanguage(for: "Config.YAML") == "yaml")
        #expect(FileReaderKind.sourceLanguage(for: "Example.XCSCHEME") == "xml")
    }

    @Test func jsoncCommentsTrailingCommasAndLiteralURLContents() throws {
        let raw = """
        {
          // Workspace options
          "enabled": true,
          "url": "https://example.org/a//b", /* regular comment */
          "paths": ["./Sources", "/* literal */",],
        }
        """
        let tree = try PreviewNode(json: raw, allowingComments: true)
        let children = try #require(tree.children)
        #expect(children.map(\.label) == ["enabled", "paths", "url"])
        #expect(children[0].value == "true")
        #expect(children[1].children?.map(\.value) == [#""./Sources""#, #""/* literal */""#])
        #expect(children[2].value == #""https://example.org/a//b""#)
        #expect(throws: (any Error).self) { _ = try PreviewNode(json: raw) }
        #expect(String(CodeHighlighter.highlight(raw, language: "JSONC").characters) == raw)
    }

    @Test func rejectsMalformedDuplicateAndExcessivelyDeepConfig() {
        for raw in [#"{"name": 1, "\u006eame": 2}"#, #"{"obj":{"x":1,"x":2}}"#, #"{,}"#, "[1,,]",
                    "[1 /* comment */ 2]", "{ /* unclosed", "[] some", #"{"a":[}"#] {
            #expect(throws: (any Error).self) { _ = try PreviewNode(json: raw, allowingComments: true) }
        }
        let deep = String(repeating: "[", count: 70) + "1" + String(repeating: "]", count: 70)
        #expect(throws: (any Error).self) { _ = try PreviewNode(json: deep, allowingComments: true) }
        #expect(throws: (any Error).self) { _ = try PreviewNode(json: String(repeating: " ", count: ConfigPreview.byteLimit + 1)) }
        let large = "[" + Array(repeating: "0", count: ConfigPreview.nodeLimit + 1).joined(separator: ",") + "]"
        #expect(throws: (any Error).self) { _ = try PreviewNode(json: large, allowingComments: true) }
    }

    @Test func yamlAliasesDocumentsAndSimilarConfigRemainVerbatim() {
        let yaml = """
        name: Veil # title
        presets: &base
          jobs:
            - name: "Build # not a comment"
            - count: 3
        ---
        selected: *base
        note: !example "plain string"
        ...
        """
        let rendered = CodeHighlighter.highlight(yaml, language: "YML")
        #expect(String(rendered.characters) == yaml)
        #expect(rendered.runs.contains { $0.foregroundColor == VeilTheme.link && String(rendered[$0.range].characters) == "selected" })
        #expect(rendered.runs.contains { $0.foregroundColor == VeilTheme.secondaryText && String(rendered[$0.range].characters) == "# title" })
        #expect(rendered.runs.contains { $0.foregroundColor == VeilTheme.added && String(rendered[$0.range].characters) == "\"Build # not a comment\"" })
        #expect(rendered.runs.contains { $0.foregroundColor != nil && String(rendered[$0.range].characters).contains("*base") })
        for (language, text, key) in [
            ("toml", "[application]\nname = \"Veil\" # title\n", "name"),
            ("ini", "[build]\nversion=3 ; note\n", "version"),
            ("xml", "<project id=\"veil\"><version>3</version></project>\n", "id"),
        ] {
            let result = CodeHighlighter.highlight(text, language: language)
            #expect(String(result.characters) == text)
            #expect(result.runs.contains { $0.foregroundColor == VeilTheme.link && String(result[$0.range].characters) == key })
        }
        let oversized = String(repeating: "name: Veil\n", count: 5_000)
        let plain = CodeHighlighter.highlight(oversized, language: "yaml")
        #expect(plain == AttributedString(oversized))
    }

    @Test func parsesXMLAndBinaryApplePropertyListsAsClosedShapes() throws {
        let fixture: [String: Any] = [
            "Name": "Veil", "Enabled": true, "Peers": ["sandbox", "local"],
            "Build": 3, "Data": Data([1, 2, 3]), "Date": Date(timeIntervalSince1970: 0),
        ]
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let bytes = try PropertyListSerialization.data(fromPropertyList: fixture, format: format, options: 0)
            let tree = try PreviewNode(propertyList: bytes)
            let children = try #require(tree.children)
            #expect(children.map(\.label) == ["Build", "Data", "Date", "Enabled", "Name", "Peers"])
            #expect(children[0].value == "3")
            #expect(children[1].value == "<3 B>")
            #expect(children[2].value.hasPrefix("1970-01-01"))
            #expect(children[3].value == "true")
            #expect(children[4].value == #""Veil""#)
            #expect(children[5].children?.count == 2)
        }
    }

    @Test func propertyListRejectsMalformedXMLDTDsAndOversizedBytes() {
        let doctype = #"<!DOCTYPE plist SYSTEM "urn:example:unsupported">"#
        for raw in ["bplist00", "not XML", "<plist><dict></plist>",
                    doctype + "<plist><string>Local</string></plist>",
                    "<plist>" + String(repeating: "<array>", count: 70) +
                        String(repeating: "</array>", count: 70) + "</plist>"] {
            #expect(throws: (any Error).self) { _ = try PreviewNode(propertyList: Data(raw.utf8)) }
        }
        #expect(throws: (any Error).self) { _ = try PreviewNode(propertyList: Data(repeating: 3, count: ConfigPreview.byteLimit + 1)) }
    }
}
