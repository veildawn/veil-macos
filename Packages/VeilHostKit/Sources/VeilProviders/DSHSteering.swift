import Foundation

extension DSHDriver {
    /// DSH's ACP endpoint exposes neither steering nor manual compaction.
    /// This per-process Cordis plugin uses the session's own agent for both.
    static let sessionPlugin = #"""
    import { StringDecoder } from "node:string_decoder"
    export const inject = ["agents"]
    export function apply(ctx) {
      const decoder = new StringDecoder("utf8")
      let buffer = ""
      let compacting = null
      function read(chunk) {
        buffer += typeof chunk === "string" ? chunk : decoder.write(chunk)
        let end
        while ((end = buffer.indexOf("\n")) >= 0) {
          const line = buffer.slice(0, end)
          buffer = buffer.slice(end + 1)
          if (!line.includes("_veil/") && !compacting) continue
          let request
          try { request = JSON.parse(line) } catch { continue }
          if (!request?.params) continue
          if (request.method === "_veil/steer") void deliver(request.params)
          if (request.method === "_veil/compact") void compact(request.params)
          if (request.method === "session/cancel" && compacting?.sessionId === request.params.sessionId) {
            compacting?.controller.abort()
          }
        }
      }
      // The ACP profile has no slash-command adapter. Use the same service
      // as DSH's manual compact command, which saves the replacement history.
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
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", method: "_veil/compactResult", params }) + "\n")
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
        process.stdout.write(JSON.stringify({
          jsonrpc: "2.0", method: "_veil/steerResult", params: { seq, accepted }
        }) + "\n")
      }
      let listening = false
      ctx.on("agent/created", () => {
        if (listening) return
        listening = true
        process.stdin.on("data", read)
      }, { global: true })
      ctx.on("dispose", () => {
        compacting?.controller.abort()
        process.stdin.off("data", read)
      })
    }
    """#
}
