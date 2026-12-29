import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

@Suite struct ReadOnlyRoleTests {
    @Test func driversRequireSupervisionAndAnEnforcementPath() {
        for driver in DriverRegistry.builtInDrivers() {
            let caps = driver.declaredCapabilities
            let supervised = caps.permissionModes.contains(.supervised)
            #expect((caps.supervisedReadOnly == true) == supervised, "\(driver.kind)")
            if supervised { #expect(driver.descriptor.readOnlyRoles != .unsupported) }
        }
        #expect(ACPProfile.kimi.capabilities.supervisedReadOnly == true)
        #expect(OpenCodeDriver.httpCapabilities.supervisedReadOnly == true)
        #expect(ACPProfile.devin.capabilities.supervisedReadOnly != true)
        #expect(PiDriver().declaredCapabilities.supervisedReadOnly != true)
    }

    @Test func kimiLaunchProtectsFilesAndDescendantsWhileAllowingPrivateState() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let work = root.appendingPathComponent("project \"quoted\"")
        let home = root.appendingPathComponent("instance")
        let alias = root.appendingPathComponent("alias")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: alias, withDestinationURL: work)
        let source = work.appendingPathComponent("source")
        try Data("original".utf8).write(to: source)
        try fm.createSymbolicLink(at: home.appendingPathComponent("link"), withDestinationURL: source)
        let policy = try SessionFileAccess(workspace: alias.path, instanceRoot: home, socketDirectory: nil)
        let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let executable = root.appendingPathComponent("kimi")
        let script = #"""
        #!/bin/sh
        test "$1" = web || exit 8
        test "$(cat source)" = original || exit 1
        echo state > "$HOME/state" || exit 2
        echo edit > source && exit 3
        rm source && exit 4
        /bin/sh -c 'touch new' && exit 5
        echo bypass > "$HOME/link" && exit 6
        touch ../outside && exit 7
        echo '{"origin":"http://127.0.0.1:12345","token":"test"}'
        cat >/dev/null
        """#
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let id = InstanceID.make()
        var request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: alias.path,
                                     selection: .init(instance: id), runtimeMode: .supervised, environment: environment)
        request.fileAccess = policy
        let transport = try await KimiTransport.launch(executable.path, request: request)
        await transport.close()
        #expect(try Data(contentsOf: source) == Data("original".utf8))
        #expect(!fm.fileExists(atPath: work.appendingPathComponent("new").path))
        #expect(fm.fileExists(atPath: home.appendingPathComponent("state").path))
        let ordinary = try SessionFileAccess.standard.launch(executable: "/usr/bin/touch", arguments: ["new"],
                                                             environment: environment, directory: work.path)
        #expect(await ordinary.wait() == 0)
        #expect(fm.fileExists(atPath: work.appendingPathComponent("new").path))
        #expect(throws: ProviderFailure.self) {
            try SessionFileAccess(workspace: work.path, instanceRoot: URL(fileURLWithPath: "/"), socketDirectory: nil)
        }
    }
}
