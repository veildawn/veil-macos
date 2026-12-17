import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Use the same groups for bare filename detection and badge colors.
/// Explicit paths and links can have any extension.
enum FileBadge: Int {
    case java = 0xAF391E, python = 0x306A99, model = 0x6550AB, font = 0x774464
    case kotlin = 0x7943CF, markup = 0xBD500C, javascript = 0x956300, typescript = 0x1866B4
    case swift = 0xD24021, source = 0x4056AD, script = 0x197164, style = 0x8642AF
    case config = 0x516277, data = 0x007C88, document = 0x2166AB, pdf = 0xC42A39
    case image = 0x207D45, video = 0x7047A3, audio = 0xB22A76, archive = 0x94592F
    case binary = 0x494B55, other = 0x626D7B

    private static let groups: [String: Self] = {
        var groups = [String: Self]()
        func add(_ group: Self, _ extensions: String) {
            for ext in extensions.split(separator: " ") { groups[String(ext)] = group }
        }
        add(.kotlin, "kt kts kotlin")
        add(.java, "java jsp jspx tag jsh")
        add(.python, "py pyw pyi pyx pxd pxi ipynb bzl bazel python")
        add(.markup, "xml html htm xhtml xsl xslt xsd dtd xaml axml fxml pom vue svelte astro storyboard xib")
        add(.markup, "hbs pug ejs erb mustache jinja jinja2 twig liquid wxml rss atom")
        add(.javascript, "js jsx cjs mjs es6 vuejs")
        add(.typescript, "ts tsx cts mts")
        add(.swift, "swift swiftinterface")
        add(.source, "c h cc cpp cxx c++ c++m h++ hpp hh hxx inl ipp m mm cs csx fs fsx vb scala groovy dart go rs zig")
        add(.source, "lua luau r jl ex exs erl hrl clj cljs hs lhs ml mli sol asm s cu cuh proto graphql graphqls gql")
        add(.source, "glsl frag vert hlsl metal shader v vhd vhdl sv f f90 pas nim elm lisp scm el tf tfvars hcl nix")
        add(.script, "rb rake gemspec podspec php php4 php5 phtml pl pm sh bash zsh fish ksh csh ps1 psd1 psm1 bat cmd command tcl awk sed vim")
        add(.style, "css scss sass less styl wxss postcss")
        add(.config, "yaml yml toml ini conf config cfg properties env dotenv plist entitlements xcstrings strings stringsdict pbxproj xcconfig xcscheme xcworkspacedata resolved")
        add(.config, "gradle lock dockerfile makefile gitignore gitattributes gitmodules editorconfig npmrc cmake mk ninja build rc service manifest webmanifest mod sum pro sln csproj")
        add(.data, "json json5 jsonc jsonl ndjson geojson csv tsv sql sqlite sqlite3 db db3 dump xls xlsx xlsm ods numbers parquet avro arrow orc npy npz h5 pkl")
        add(.document, "mmd mermaid md mdx markdown mdown mkd rst adoc txt text log tex bib rtf doc docx docm odt pages ppt pptx pptm odp key diff patch org epub mobi eml ics vcf")
        add(.pdf, "pdf")
        add(.image, "svg svgz png apng jpg jpeg jpe jfif gif webp bmp tif tiff heic heif avif ico icns psd ai eps sketch fig raw dng cr2 nef exr tga")
        add(.video, "mp4 mov m4v mkv webm avi 3gp mpeg mpg wmv flv ogv m3u8 m2ts")
        add(.audio, "mp3 wav m4a ogg flac aac aif aiff oga opus weba wma mid midi caf m3u")
        add(.model, "3ds blend dae fbx glb gltf obj ply stl usd usda usdc usdz step stp dwg dxf")
        add(.font, "ttf otf woff woff2 eot ttc")
        add(.archive, "zip tar gz bz2 xz tgz tbz2 txz rar 7z zst lz4 jar war aar apk aab ipa dmg iso deb rpm whl gem vsix")
        add(.binary, "bin wasm app exe dylib so dll o a lib class pkg dex pyc pdb dat onnx gguf safetensors")
        add(.other, "pem crt cer csr pub p12 pfx keystore jks gpg sig sha256 md5 torrent")
        return groups
    }()

    static func known(_ ext: String) -> Self? {
        if let group = groups[ext] { return group }
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), type.isDeclared else { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .archive) { return .archive }
        if type.conforms(to: .sourceCode) { return .source }
        if type.conforms(to: .text) { return .document }
        return type.conforms(to: .data) ? .other : nil
    }
}

public struct WorkspaceFileIcon: View {
    private let path: String

    public init(_ path: String) { self.path = path }

    public var body: some View {
        Image(nsImage: Self.image(for: path))
            .resizable().scaledToFit().accessibilityHidden(true)
    }

    @MainActor private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    static func image(for path: String) -> NSImage {
        let name = (path as NSString).lastPathComponent as NSString
        let ext = name.pathExtension.isEmpty ? name.trimmingCharacters(in: CharacterSet(charactersIn: ".")) : name.pathExtension
        let key = ext.lowercased() as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let rgb = (FileBadge.known(key as String) ?? .other).rawValue
        let color = NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                            blue: CGFloat(rgb & 255) / 255, alpha: 1)
        let label: String
        switch key {
        case "swift": label = "SW"
        case "kotlin": label = "KT"
        case "java": label = "JV"
        case "json", "jsonc", "json5": label = "{}"
        case "html", "htm": label = "<>"
        case "yaml", "yml": label = "YML"
        case "markdown": label = "MD"
        case "jpeg": label = "JPG"
        case "webp": label = "WP"
        case "heic": label = "HC"
        case "ipynb": label = "NB"
        case "toml": label = "TML"
        case "properties": label = "CFG"
        case "graphql", "graphqls": label = "GQL"
        case "scala": label = "SC"
        case "astro": label = "AS"
        case "svelte": label = "SV"
        case "bash": label = "SH"
        case "dockerignore": label = "DK"
        case "gitignore", "gitattributes": label = "GIT"
        case "dockerfile": label = "DK"
        case "makefile": label = "MK"
        case "gradle": label = "GR"
        case "plist": label = "PL"
        case "sqlite", "sqlite3": label = "DB"
        default: label = String(ext.uppercased().prefix(3))
        }
        let sheet = Bundle.module.image(forResource: "FileSheet")
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { _ in
            sheet?.draw(in: NSRect(x: 0, y: 0, width: 32, height: 32))
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: 1, y: 3, width: 30, height: 18), xRadius: 4, yRadius: 4).fill()
            let text = NSAttributedString(string: label.isEmpty ? "•" : label, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: label.count > 2 ? 14 : 16, weight: .bold),
                .foregroundColor: NSColor.white
            ])
            text.draw(at: NSPoint(x: 16 - text.size().width / 2, y: 12 - text.size().height / 2))
            return true
        }
        cache.setObject(image, forKey: key)
        return image
    }
}
