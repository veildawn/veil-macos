import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct CatalogRefreshTests {
    @Test(arguments: ["kimi", "pi"])
    func manualRefreshUpdatesInstanceBeforeReadingSnapshot(kind: String) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let executable = root.appendingPathComponent(kind)
        try Self.cli.write(to: executable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let driver: any ProviderDriver = kind == "kimi" ? ACPDriver(.kimi) : PiDriver()
        let env = ["HOME": home.path, "PATH": "/usr/bin:/bin", "KIMI_CODE_HOME": home.path, "PI_CODING_AGENT_DIR": home.path]
        var context = HarvestContext(instanceID: .make(), environment: env, executablePath: executable.path, workspacePath: root.path)

        let cached = await driver.harvestCatalog(context)
        #expect(cached.models.map(\.id) == ["example/old"])
        context.refreshSources = true
        let refreshed = await driver.harvestCatalog(context)
        #expect(refreshed.error == nil)
        #expect(refreshed.models.map(\.id) == ["example/new"])

        // A successful RPC reading yesterday's cache must not hide an upstream failure.
        context.environment["FAIL_REFRESH"] = "1"
        let failed = await driver.harvestCatalog(context)
        #expect(failed.error?.code == VPErrorCode.providerModelUnavailable)
        #expect(failed.models.isEmpty)
    }

    private static let cli = #"""
    #!/usr/bin/python3
    import http.server, json, os, pathlib, sys
    args = sys.argv[1:]
    env = os.environ
    cache = pathlib.Path(env['HOME']) / 'refreshed'
    failed = 'FAIL_REFRESH' in env
    model = 'new' if cache.exists() else 'old'

    if args == ['web', '--json', '--port', '0']:
        assert env['KIMI_CODE_HOME'] == env['HOME']
        assert env['KIMI_CODE_MODEL_CATALOG_REFRESH_ON_START'] == 'false'
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                assert self.path == '/api/v1/providers:refresh'
                assert self.headers['Authorization'] == 'Bearer example'
                self.rfile.read(int(self.headers['Content-Length']))
                if not failed: cache.touch()
                self.send_response(200)
                self.end_headers()
                data = {'failed': [{'provider':'example'}] if failed else []}
                self.wfile.write(json.dumps({'code':0, 'data':data}).encode())
        server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
        print(json.dumps(dict(origin='http://127.0.0.1:%d' % server.server_port, token='example')), flush=True)
        server.serve_forever()
    elif args == ['acp']:
        for line in sys.stdin:
            req = json.loads(line)
            result = {'protocolVersion':1}
            if req['method'] == 'session/new':
                option = dict(type='select', id='model', category='model', currentValue='example/'+model,
                              options=[dict(value='example/'+model, name=model)])
                result = dict(sessionId='sample', configOptions=[option])
                update = dict(sessionUpdate='available_commands_update', availableCommands=[dict(name='help', description='Help')])
                print(json.dumps(dict(jsonrpc='2.0', method='session/update', params=dict(update=update))))
            print(json.dumps(dict(jsonrpc='2.0', id=req['id'], result=result)), flush=True)
    elif args == ['update', '--models']:
        assert env['PI_CODING_AGENT_DIR'] == env['HOME'] and 'PI_OFFLINE' not in env
        if failed: sys.exit(1)
        cache.touch()
    else:
        assert args[:2] == ['--mode', 'rpc'] and env['PI_OFFLINE'] == '1'
        for line in sys.stdin:
            req = json.loads(line)
            data = {'models':[dict(provider='example', id=model)]} if req['type'] == 'get_available_models' else {}
            print(json.dumps(dict(type='response', command=req['type'], success=True, id=req['id'], data=data)), flush=True)
    """#
}
