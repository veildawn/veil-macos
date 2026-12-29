import SwiftUI
import VeilProtocol

struct ModelProviderIcon: View {
    let id: String
    let size: CGFloat

    var body: some View {
        Group {
            if let mark = Self.mark(for: id) {
                Image("provider.\(mark)")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(size * 0.13)
                    .background(.white)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            } else {
                Image("CustomProvider")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // Match complete ID components so regional and coding-plan variants share a mark.
    static func mark(for id: String) -> String? {
        var slug = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if slug.hasPrefix(VPCustomModelProvider.idPrefix) {
            slug.removeFirst(VPCustomModelProvider.idPrefix.count)
        }
        let parts = slug.split(whereSeparator: { "-_. ".contains($0) })
        var key = ""
        var match: String?
        for part in parts {
            key += part
            if let mark = marks[key] { match = mark }
        }
        return match
    }

    private static let marks: [String: String] = {
        let groups = [
            ["kimi", "moonshot", "moonshotai"], ["minimax"],
            ["glm", "zai", "zhipu", "zhipuai", "bigmodel", "chatglm"],
            ["openai", "chatgpt", "codex", "gpt"], ["claude", "anthropic"],
            ["gemini", "google"], ["deepseek"],
            ["qwen", "qianwen", "tongyi", "dashscope", "alibaba", "aliyun"],
            ["xai", "grok"], ["mistral", "mistralai"], ["openrouter"], ["ollama"],
            ["github", "copilot"], ["azure"], ["aws", "amazonbedrock", "bedrock"],
            ["vertex", "googlevertex", "googlecloud"], ["siliconflow"],
            ["doubao"], ["mimo", "xiaomi"], ["stepfun", "step"], ["groq"],
            ["together", "togetherai"], ["fireworks", "fireworksai"], ["nvidia"],
            ["meta", "llama"], ["perplexity"], ["cohere"], ["huggingface", "hf"],
            ["vercel"], ["opencode"], ["cloudflare"], ["hunyuan", "tencent"],
            ["cerebras"], ["baseten"], ["antling"], ["poe"], ["gitlab"],
            ["baidu", "ernie", "qianfan"], ["sensenova", "sensetime"],
            ["volcengine", "volces", "ark", "bytedance", "doubaocoding"], ["ai21"],
            ["huawei"], ["spark", "iflytek"], ["jdcloud"], ["ctyun"], ["cucloud"],
            ["scnet"], ["mthreads"], ["ucloud"], ["infini"], ["qiniu"]
        ]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { group in
            group.map { ($0, group[0]) }
        })
    }()
}
