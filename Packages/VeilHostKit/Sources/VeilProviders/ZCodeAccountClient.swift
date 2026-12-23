extension ZCodeStandalone {
    /// ZCode 0.18.4's app-server requires a desktop host to supply account
    /// credentials on each request. Its standalone interactive CLI handles
    /// those requests itself and imports @zcode/tui for the UI. Supply just
    /// that UI for this process and reuse Veil's session and approval protocol.
    static let accountClient = #"""
    import { realpathSync } from 'node:fs'
    import { registerHooks } from 'node:module'
    import { pathToFileURL } from 'node:url'
    import { createInterface } from 'node:readline'

    const entry = pathToFileURL(realpathSync(process.argv[1])).href
    registerHooks({
        resolve(name, context, next) {
            if (name === '@zcode/tui' && context.parentURL === entry) {
                return { url: import.meta.url, shortCircuit: true }
            }
            return next(name, context)
        }
    })

    export async function runTui(cli) {
        const provider = process.env.VEIL_ZCODE_PROVIDER
        const send = frame => cli.stdout.write(JSON.stringify(frame) + '\n')
        const lines = createInterface({ input: cli.stdin })
        const pending = new Map()
        let sessionId, current, turn, unsubscribe
        const available = () => cli.listModelOptions().then(rows =>
            rows.filter(row => row.ref.providerId === provider && !row.disabledReason))
        const settings = () => ({ settings: { model: { current } } })

        async function select(ref) {
            const row = (await available()).find(m => m.ref.modelId === ref.modelId)
            const level = ref.options?.reasoningLevel ?? row?.reasoning?.defaultLevel
            if (!row || ref.providerId !== provider || !row.reasoning?.levels.some(l => l.value === level)) {
                throw Error('model unavailable')
            }
            const modelSelection = { ...row.ref, options: { reasoningLevel: level } }
            const result = await cli.submitPrompt({ text: '/model', modelSelection }, { abortSignal: AbortSignal.timeout(15000) })
            if (result.model !== provider + '/' + ref.modelId || result.thoughtLevel !== level) throw Error('model unavailable')
            current = modelSelection
            return settings()
        }

        const events = {
            turn_started: 'turn.started', turn_complete: 'turn.completed', turn_error: 'turn.failed',
            model_streaming: 'model.streaming', model_complete: 'session.updated',
            permission_requested: 'permission.requested', permission_resolved: 'permission.resolved',
            permission_denied: 'permission.resolved'
        }
        const tools = {
            tool_call_scheduled: 'scheduled', tool_call_started: 'started', tool_call_progress: 'progress',
            tool_call_result: 'result', tool_call_error: 'error', tool_batch_complete: 'batch'
        }
        function event(e) {
            if (e.sessionId !== sessionId) return
            const kind = tools[e.type]
            const type = kind ? 'tool.updated' : events[e.type]
            if (!type) return
            if (type === 'turn.started' && turn && !turn.id && e.payload.inputSource !== 'background_task') {
                turn.id = e.turnId
                turn.started({})
            }
            if ((type === 'turn.completed' || type === 'turn.failed') && turn?.id === e.turnId) turn = undefined
            const payload = kind ? { ...e.payload, kind } : e.payload
            send({ method: 'session/event', params: { sessionId, type, turnId: e.turnId, payload } })
        }
        cli.registerPermissionRequester((request, { signal } = {}) => new Promise(resolve => {
            const id = request.requestId
            const finish = result => {
                pending.delete(id)
                signal?.removeEventListener('abort', deny)
                resolve({ decision: result?.decision === 'allow' ? 'allow' : 'deny',
                          reason: result?.reason, resolvedAt: new Date() })
            }
            const deny = () => finish()
            if (signal?.aborted || !id || request.sessionId !== sessionId) return deny()
            pending.set(id, finish)
            signal?.addEventListener('abort', deny, { once: true })
            const options = [
                { kind: 'allow_once', optionId: 'allow_once', response: { decision: 'allow' } },
                { kind: 'deny', optionId: 'deny', response: { decision: 'deny' } }
            ]
            send({ method: 'interaction/requestPermission', id, params: { ...request, options } })
        }))

        async function call(method, p) {
            if (method === 'session/create' || method === 'session/resume') {
                const rows = await available()
                const startup = await cli.loadStartupOptions()
                sessionId = cli.getMainSessionId()
                if (!sessionId || (p.sessionId && p.sessionId !== sessionId)) throw Error('session unavailable')
                const initial = rows.find(m => provider + '/' + m.ref.modelId === startup.initialModel)
                if (initial) current = { ...initial.ref, options: { reasoningLevel: startup.initialThoughtLevel } }
                if (p.model) await select(p.model)
                const mode = await cli.setMode(p.mode ?? 'build')
                return { session: { sessionId }, settings: { mode: { current: mode.mode }, model: { current, available: rows } } }
            }
            if (p.sessionId !== sessionId) throw Error('session unavailable')
            switch (method) {
                case 'session/subscribe':
                    unsubscribe = cli.subscribeSessionEvents(event)
                    return {}
                case 'session/setModel': return select(p.model)
                case 'session/setThoughtLevel': return select({ ...current, options: { reasoningLevel: p.thoughtLevel } })
                case 'session/setMode': return cli.setMode(p.mode)
                case 'session/send': {
                    if (turn || !current) throw Error('turn unavailable')
                    const text = userMessage(p.content)
                    const attachments = p.attachments?.map(a => ({ type: a.kind, path: a.localPath }))
                    // submitPrompt completes at the end of the turn. Acknowledge its
                    // start so permission replies, guidance and stop can flow meanwhile.
                    return new Promise((started, reject) => {
                        const active = turn = { started, controller: new AbortController() }
                        const ended = () => {
                            if (turn !== active) return
                            if (active.id) event({ sessionId, type: 'turn_error', turnId: active.id, payload: {} })
                            else { turn = undefined; reject(Error('turn failed')) }
                        }
                        cli.submitPrompt({ text, attachments }, { inputId: p.inputId, abortSignal: active.controller.signal })
                            .then(ended, ended)
                    })
                }
                case 'v4/command': {
                    if (!turn?.id) return { status: 'rejected' }
                    const result = await cli.sendInput(userMessage(p.payload.text), {
                        inputId: p.commandId, delivery: 'guide', expectedTurnId: turn.id, abortSignal: turn.controller.signal
                    })
                    return { status: result.kind === 'queued' ? 'accepted' : 'rejected' }
                }
                case 'session/stop': turn?.controller.abort(); return {}
                case 'session/close': return {}
                default: throw Error('unsupported')
            }
        }

        try {
            for await (const line of lines) {
                const { id, method, params, result } = JSON.parse(line)
                if (!method) { pending.get(id)?.(result); continue }
                try {
                    send({ id, result: await call(method, params) })
                } catch {
                    send({ id, error: { code: -32603, message: 'ZCode CLI request failed' } })
                }
                if (method === 'session/close') break
            }
        } finally {
            unsubscribe?.()
            turn?.controller.abort()
            for (const deny of pending.values()) deny()
            lines.close()
        }
        return 0
    }

    // Chat text must never invoke the terminal's local login or configuration commands.
    function userMessage(text) {
        return text.trimStart().startsWith('/') ? '<user_message>\n' + text + '\n</user_message>' : text
    }
    """#
}
