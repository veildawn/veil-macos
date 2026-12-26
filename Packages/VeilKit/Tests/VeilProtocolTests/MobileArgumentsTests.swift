import Foundation
import Testing
import VeilProtocol

struct MobileArgumentsTests {
    @Test func appAndLinkFields() {
        for id in ["com.apple.Preferences", "net.example.demo-beta", "org.sample_android.app"] {
            #expect(VPMobileArguments.validBundleID(id))
        }
        for id in ["", ".", "App", ".a", "a.", "a..b", "-a.b", "a. b", "a;b.c", "a." + String(repeating: "b", count: 179)] {
            #expect(!VPMobileArguments.validBundleID(id))
        }
        for url in ["http://localhost:3000/", "https://example.org/path?a=1&b=2"] {
            #expect(VPMobileArguments.validURL(url))
        }
        for url in ["demo", "file:///tmp/test", "https://", "https://user:password@example.org", "http://demo/te'st",
                    "https://demo/a b", "https://demo/\\", "https://demo/\n", "https://demo/" + String(repeating: "x", count: 2048)] {
            #expect(!VPMobileArguments.validURL(url))
        }
    }

    @Test func typingAndPastingUseDifferentLimits() {
        for android in [false, true] {
            #expect(VPMobileArguments.validText("Ab3 +,-./:@_", android: android))
            #expect(VPMobileArguments.validText(String(repeating: "a", count: 512), android: android))
            #expect(!VPMobileArguments.validText(String(repeating: "a", count: 513), android: android))
            #expect(!VPMobileArguments.validText("中文", android: android))
            #expect(!VPMobileArguments.validText("A\n", android: android))
            #expect(!VPMobileArguments.validText("", android: android))
            #expect(VPMobileArguments.validText("a&b", android: android) == !android)
        }
        #expect(VPMobileArguments.validPaste("中文\n한국어"))
        #expect(VPMobileArguments.validPaste(String(repeating: "🪻", count: 1024)))
        #expect(!VPMobileArguments.validPaste(String(repeating: "🪻", count: 1025)))
        #expect(!VPMobileArguments.validPaste("text\0more"))
    }

    @Test func locationAndPushFields() throws {
        let location = try #require(VPMobileArguments.location("-90, 180"))
        #expect(location.latitude == -90 && location.longitude == 180)
        for bad in ["91,2", "4,-180.1", "1,", ",2", "1.2", "1,2,3", "1,,2", "nan,0", "0,inf", "0，1"] {
            #expect(VPMobileArguments.location(bad) == nil)
        }
        #expect(VPMobileArguments.validPush(#"{"aps":{"alert":"Hello"}}"#))
        for bad in ["", "[]", "{}", #"{"aps":false}"#, #"{"aps":{},"Simulator Target Bundle":"com.example.test"}"#,
                    #"{"aps":{}}"# + String(repeating: " ", count: 4096)] {
            #expect(!VPMobileArguments.validPush(bad))
        }
    }

    @Test func importsMatchTheSelectedTarget() {
        for kind: VPMobileKind in [.ios, .android, .emulator, .simulator, .avd] {
            let android = kind == .android || kind == .emulator
            let apple = kind == .ios || kind == .simulator
            #expect(VPMobileArguments.fileOperation(for: kind, extension: "APP") == (apple ? .install : nil))
            #expect(VPMobileArguments.fileOperation(for: kind, extension: "ipa") == (kind == .ios ? .install : nil))
            #expect(VPMobileArguments.fileOperation(for: kind, extension: "APK") == (android ? .install : nil))
            #expect(VPMobileArguments.fileOperation(for: kind, extension: "zip") == nil)
            for ext in ["jpg", "jpeg", "png", "heic", "mov", "MP4"] {
                #expect(VPMobileArguments.fileOperation(for: kind, extension: ext) == (android || kind == .simulator ? .media : nil))
            }
        }
    }
}
