import Foundation

extension DSHDriver {
    /// DSH's ACP endpoint omits steering, manual compaction, and its slash-command
    /// surface. This per-process Cordis plugin bridges all three through the
    /// session's own agent and command registry.
    static let sessionPlugin = #"""
    import { StringDecoder } from "node:string_decoder"
    import { randomUUID } from "node:crypto"
    export const inject = ["agents"]
    export function apply(ctx) {
      const decoder = new StringDecoder("utf8")
      let buffer = ""
      let compacting = null
      const activeCommands = new Set()
      const knownSessions = new Set()
      function reply(method, params) {
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n")
      }
      function read(chunk) {
        buffer += typeof chunk === "string" ? chunk : decoder.write(chunk)
        let end
        while ((end = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, end)
          buffer = buffer.slice(end + 1)
          if (!line.includes("_veil/") && !line.includes("session/cancel")) continue
          let request
          try { request = JSON.parse(line) } catch { continue }
          if (request.method === "_veil/steer") void deliver(request.params)
          if (request.method === "_veil/compact") void compact(request.params)
          if (request.method === "_veil/command") void runCommand(request.params)
          if (request.method === "_veil/commandList") {
            const sessionId = request.params?.sessionId
            if (typeof sessionId === "string") knownSessions.add(sessionId)
            publishCommands(sessionId)
          }
          if (request.method === "session/cancel" && request.params) {
            if (compacting?.sessionId === request.params.sessionId) compacting.controller.abort()
            for (const entry of activeCommands) {
              if (entry.sessionId === request.params.sessionId) entry.controller.abort()
            }
          }
        }
      }
      function publishCommands(sessionId) {
        const commands = ctx.get("commands")
        const agent = sessionId ? ctx.agents.get(sessionId) : undefined
        if (!commands || !agent || agent.session.id !== sessionId) return
        const list = commands.list(agent).map(entry => ({
          name: entry.name,
          description: entry.description,
          ...(entry.input ? { input: { hint: entry.input.hint } } : {}),
        }))
        reply("_veil/commands", { sessionId, commands: list })
      }
      // Commands such as /plan <message> or /goal <objective> wake model work on
      // the agent directly. Follow agent quiescence and seq stability so the
      // bridge settles after that work and its ACP updates, not at handler return.
      async function waitForQuiescence(agent, signal) {
        const aborted = new Promise(resolve => {
          if (signal.aborted) resolve()
          else signal.addEventListener("abort", resolve, { once: true })
        })
        const subagents = ctx.get("subagents")
        while (!signal.aborted) {
          await Promise.race([agent.whenIdle(), aborted])
          if (signal.aborted) break
          await new Promise(resolve => setTimeout(resolve, 60))
          if (signal.aborted || agent.status !== "idle") continue
          const idleSeq = agent.session.seq
          if (subagents) await Promise.race([subagents.waitForTreeWork(agent), aborted])
          if (signal.aborted) break
          if (agent.status === "idle" && agent.session.seq === idleSeq) break
        }
      }
      async function runCommand(params) {
        const { sessionId, seq, line } = params ?? {}
        const controller = new AbortController()
        const entry = { sessionId, controller }
        activeCommands.add(entry)
        const commands = ctx.get("commands")
        const agent = sessionId ? ctx.agents.get(sessionId) : undefined
        let offError, offEvent
        try {
          const match = typeof line === "string" ? /^\/([a-z][a-z0-9_-]*)(?=$|[\t\n\r ])/u.exec(line) : null
          if (!commands || !agent || agent.session.id !== sessionId || !match || !commands.find(agent, match[1])) {
            return reply("_veil/commandResult", { seq, handled: false })
          }
          knownSessions.add(sessionId)
          let turnError = null
          offError = ctx.on("agent/error", ({ agent: failed }) => {
            if (failed === agent) turnError ??= "agent_error"
          }, { global: true })
          offEvent = ctx.on("session/event", (session, event) => {
            if (session?.id !== agent.session.id) return
            if (event?.type === "turn/end" && event.data?.reason?.kind === "error") {
              const failure = event.data.reason.error
              turnError = failure?.message || String(failure ?? "turn_error")
            }
          }, { global: true })
          // First-turn host instructions travel on session/prompt normally;
          // inject them as context here so bypassing session/prompt never drops them.
          if (typeof params.instructions === "string" && params.instructions.trim() !== "" && agent.status === "idle") {
            agent.inject({
              id: randomUUID(), role: "user",
              content: [{ type: "text", text: params.instructions }],
              source: { kind: "user" },
            })
          }
          const submitted = Array.isArray(params.images)
            ? params.images.map(image => ({ type: "image", data: image.data, mediaType: image.mimeType }))
            : []
          const execution = await commands.execute(agent, line, submitted, controller.signal)
          if (execution === undefined) {
            return reply("_veil/commandResult", { seq, handled: false })
          }
          const result = execution.result
          if (result.text) reply("_veil/commandOutput", { sessionId, seq, text: result.text })
          await waitForQuiescence(agent, controller.signal)
          reply("_veil/commandResult", {
            seq, handled: true,
            cancelled: controller.signal.aborted,
            ...(turnError && !controller.signal.aborted ? { error: turnError } : {}),
          })
        } catch (error) {
          reply("_veil/commandResult", {
            seq, handled: true,
            cancelled: controller.signal.aborted,
            ...(controller.signal.aborted ? {} : { error: String(error?.message ?? error ?? "command failed") }),
          })
        } finally {
          offError?.()
          offEvent?.()
          activeCommands.delete(entry)
        }
      }
      // Direct compaction bridge using DSH's own service, which saves the
      // replacement history without going through a model turn.
      async function compact({ sessionId, seq }) {
        const controller = new AbortController()
        const params = { seq, success: false }
        try {
          const agent = ctx.agents.get(sessionId)
          if (!compacting && agent?.session.id === sessionId && agent.status === "idle") {
            compacting = { sessionId, controller }
            const result = await ctx.get("compaction").compactNow(agent, controller.signal)
            params.success = result != null
            params.empty = result === null
          }
        } catch {
          params.cancelled = controller.signal.aborted
        } finally {
          if (compacting?.controller === controller) compacting = null
          reply("_veil/compactResult", params)
        }
      }
      async function deliver({ sessionId, seq, messageId, text, caption, images }) {
        let accepted = false
        try {
          const agent = ctx.agents.get(sessionId)
          if (agent?.session.id === sessionId && agent.status === "running") {
            let content = [{ type: "text", text }]
            if (images.length) {
              try {
                const { provider, model } = agent.model.current()
                const info = await ctx.get("llm").resolveModelInfo(provider, model)
                if (info.inputModalities?.includes("image")) {
                  const refs = await ctx.get("attachments").saveImages(images.map(image => ({
                    data: Buffer.from(image.data, "base64"), mediaType: image.mimeType
                  })))
                  if (refs.length === images.length) {
                    content = refs.map(attachment => ({ type: "image", attachment }))
                    if (caption) content.unshift({ type: "text", text: caption })
                  }
                }
              } catch {} // Preserve the file references on a text-only route.
            }
            if (ctx.agents.get(sessionId) === agent && agent.status === "running") {
              // DSH deduplicates pending messages by id, including an absent id.
              agent.steer({ id: messageId, role: "user", content, source: { kind: "user" } })
              accepted = true
            }
          }
        } catch {}
        reply("_veil/steerResult", { seq, accepted })
      }
      let listening = false
      ctx.on("agent/created", () => {
        if (listening) return
        listening = true
        process.stdin.on("data", read)
      }, { global: true })
      ctx.on("commands/change", () => {
        for (const sessionId of knownSessions) publishCommands(sessionId)
      })
      ctx.on("dispose", () => {
        compacting?.controller.abort()
        for (const entry of activeCommands) entry.controller.abort()
        process.stdin.off("data", read)
      })
    }
    """#
}
