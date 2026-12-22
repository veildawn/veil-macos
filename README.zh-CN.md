<div align="center">
  <img src="./Apps/VeilMac/Resources/Team.xcassets/HomeThread.imageset/HomeThread@2x.png" width="180" alt="">
  <h1>Veil</h1>
  <p><strong>为编程智能体打造的原生 Mac 工作台</strong><br>
  让多个智能体并行开发，在同一条线程里交接工作，完成后并排审阅。</p>
  <p><a href="https://github.com/veildawn/veil-macos/releases/latest"><strong>下载 macOS 版</strong></a> &nbsp; · &nbsp; <a href="#从源码构建">从源码构建</a> &nbsp; · &nbsp; <a href="./README.md">English</a></p>
  <sub>macOS 14+ &nbsp; / &nbsp; Apple Silicon 与 Intel &nbsp; / &nbsp; <a href="./LICENSE">Apache 2.0</a></sub>
</div>

![Veil 并排显示 Atlas 项目的两条线程，Codex 修复刷新后筛选条件丢失的问题，Claude Code 补上回归测试。](./Docs/screenshots/threads-zh-CN.webp)

## 一个仓库，两条线程

假设搜索页一刷新就丢失筛选条件。你可以请 **Codex** 修复 URL 处理逻辑，同时让 **Claude Code** 补上回归测试。为两条线程分别创建 Git 工作树，两个智能体就能在同一个仓库里并行修改，彼此不会覆盖对方的工作。

| 开发进展 | 你在 Veil 里可以做什么 |
| --- | --- |
| 智能体请求执行命令 | 在首页的「需要你」里批准或拒绝，然后回到另一条线程。 |
| 修复完成，等待验证 | 在该线程的 Chromium 浏览器里刷新页面。遇到登录步骤，点「接管」暂停智能体访问，登录后再点「交还」。 |
| 两边都可以审阅了 | 并排审阅两份差异。若项目已配置 `verify`，可用[合并队列](#合并队列)依次验证并合入。也可以在内置终端手动运行测试。 |

点击线程右上角的「概览」，查看当前模型的剩余额度和重置时间。账号共享额度会单独标注。点击「自定义」可更改按钮显示的内容、选择要显示的栏目并调整顺序，所有线程共用此布局。

## 在同一条线程里交接工作

**Codex** 修好筛选逻辑后，留在修复线程里，点击输入框右下角的智能体名称，切换到 **Claude Code**，接着问「如果有人手动改了网址里的页码，会发生什么？」

Claude Code 会沿用原来的 Git 工作树。Veil 在两次回复之间标出交接，列出带过去的原始需求、近期消息、命令结果和改动文件。点击「查看交接内容」就能看到 Claude Code 收到的上下文。

交接时，Veil 会把近期用户消息里的图片和文件一并发给接手的智能体，优先保留最新消息的附件。计入当前消息后，最多补到 10 个附件、共 12 MiB。交接记录会标出跳过的附件数量。如果需要其中的文件，请重新附上。能否直接看图取决于接手的智能体和模型。

切回已有会话时，Veil 只补充它错过的轮次。如果历史太长，交接记录会标出哪些消息只带入了部分内容，并提示是否省略了更早的记录。支持 Veil 工具的智能体可用 `veil_thread_read` 按消息编号分段读回原文。

在输入框中键入 `@` 选择另一个会话，或粘贴完整的 `@thr_…`。匹配到的会话会在光标处显示名称，发送后仍保留在原句中。智能体可以读取你引用的会话。找不到匹配时，粘贴的内容保留为普通文本。

![Codex 将筛选修复交给 Claude Code。交接记录下方，Claude Code 指出 search.ts 仍会接受负数页码。](./Docs/screenshots/handoff-zh-CN.webp)

## 跟踪任务和审阅变更

任何一段对话都能转为任务，在**看板**上跟踪。原有记录和工作区会一起保留，需要返工时，在原对话里提出修改就好。

![Atlas 看板中，筛选修复和回归测试都在「待验收」列，分享搜索结果的任务正在等待批准。](./Docs/screenshots/board-zh-CN.webp)

首页和看板会标出项目验证结果。若只有命令记录或智能体自述，可打开任务详情核对最新交付。详情页还会提示验证是否已过期。验收前可在这里重新运行项目验证。

在项目群聊里指派给成员的任务，交付后由群聊负责人验收。负责人可以通过或退回修改。若负责人不可用或本轮未给出结论，交付会进入你的「待验收」。如果你要求合并，负责人会在共享主工作区执行本地合并并核对结果。只验收时，改动保留在任务工作区。

### 合并队列

在仓库根目录的 `.veil/project.json` 中配置 `verify`。Swift 项目可使用以下示例，其他项目请换成自己的验证命令。

```json
{
  "verify": "swift test"
}
```

检出本地基线分支并保持工作区干净。提交各工作树的改动后，从线程工作区菜单或已验收任务的卡片、详情或任务栏打开「合并队列」。Veil 会预选符合条件的来源工作树。核对分支顺序和命令后确认执行。默认按顺序变基、验证并快进合入本地基线分支。勾选「推送分支并创建草稿 PR」会改为发布草稿 PR。

若 A 已合入，B 遇到冲突或验证失败，C 会留在 B 后面。点「打开线程」处理 B。变基冲突时，解决冲突、暂存文件并运行 `git rebase --continue`。验证失败时，可在终端会话仍可用时点「查看验证输出」，修复后提交。返回队列，刷新并核对变化，再确认执行 B、C。

若显示「结果未知」，先核对本地基线、远端分支和 PR。仅在确认操作未生效时选择「已核实未执行，可重试」。若推送成功但创建 PR 失败，请检查已有 PR，必要时手动完成创建，再选择「确认 PR 已处理」继续处理后续项目。

### 查看文件和变更

点击会话里的本地图片，可在独立窗口中缩放查看、拷贝图片或下载原图。右键点击图片，选择「在会话中引用」，即可把图片加入原会话的草稿。

点击会话、终端或文件列表中的工作区文件，统一在「文件」面板打开。不支持的格式会在面板内提示。如需定位文件，选择「更多 → 在访达中显示」。像 `Route.swift:10` 这样的引用会定位到指定行。Markdown、CSV/TSV、JSON/JSONL、图表、公式和静态 HTML 支持切换预览与源码。面板也能查看图片、PDF、系统支持的音视频和 Office 文档、ZIP 目录及 SQLite 只读数据样本。通过「变更」查看差异。

![深色模式下，Veil 在 Codex 对话旁显示 search.ts 的代码差异，标出保留标签和页码的改动。](./Docs/screenshots/changes-zh-CN.webp)

Markdown 预览支持 README 常用排版、折叠区块、章节跳转和工作区图片，不会自动下载远程图片。YAML、TOML、INI 和 XML 支持源码高亮；JSONC 和 Apple 属性列表支持树状预览，二进制 plist 只读。会话里的 GitHub 提交链接可显示短提交号，Release 下载链接可显示文件名。悬停查看来源，点击打开原链接。

## 开始使用

1. **安装 Veil。** 打开[最新发布页](https://github.com/veildawn/veil-macos/releases/latest)，Apple Silicon 选 `arm64`，Intel 选 `x86_64`。打开 DMG，将 Veil 拖入「应用程序」。
2. **连接智能体。** Veil 会检测已安装的命令行工具，并展示安装和登录命令。使用你已有的服务商账号或 API 密钥即可。
3. **打开项目。** 添加 Git 仓库，从首页新建线程。需要同时处理几项独立改动时，为每条线程选择单独的工作树。

「技能」页内置 [Impeccable](https://github.com/pbakaus/impeccable)、[Matt Pocock 技能集](https://github.com/mattpocock/skills)、处理 DOCX、PDF、PPTX 和 XLSX 文件的 [Anthropic Documents](https://github.com/anthropics/skills)，以及改进界面设计的 [Unslop](https://github.com/heydamir/unslop)。内置技能默认停用。Veil 会保留手动导入的同名技能。在「技能更新」中可对比版本并更新技能包。更新时保留原有设置，新增技能默认停用。

在技能列表上方的「作用范围」中选择全局默认、某个项目或智能体。用左栏的开关调整当前范围内的技能。展开技能包可逐项调整，选中技能包可批量修改。改动即时保存。打开单个技能可设置项目覆盖和智能体分配。智能体分配对所有项目生效，使用时还需在对应项目中启用该技能。

在「技能 → 技能市场」浏览按安装量排序的热门技能，或输入关键词并按回车搜索。热门榜和搜索结果来自 [skills.sh](https://skills.sh)，搜索词只在提交时发送给该服务。Veil 从 GitHub 默认分支读取并核对 `SKILL.md`。可切换多栏或列表视图，按「可安装」「已安装」筛选，向下滚动时自动加载更多。点击技能可查看完整简介和来源，也可打开已安装的本地技能。市场只展示已收录且能解析的技能，不保证脚本或外部依赖可用。安装前请检查来源和提交。已安装的技能（包括停用的内置技能）不会重复提供安装按钮。

如需提高 GitHub API 请求额度，在「设置 → 宿主连接 → GitHub 令牌」或技能市场的钥匙按钮中填写细粒度个人访问令牌。只需公开仓库的只读权限。Veil 验证后才将令牌存入宿主的钥匙串，仅在技能相关请求中发给 `api.github.com`。移除后恢复匿名访问。

在「技能 → 从 GitHub 安装」粘贴公开仓库、技能目录或 `SKILL.md` 链接，点击「查找技能」，确认来源后选择要导入的技能。仓库链接优先使用最新正式版，没有正式版时跟踪默认分支。目录和文件链接跟踪链接中的分支或指定版本。「技能更新」按提交检查变化，并保留启用状态、智能体分配和项目设置。未发布正式版时显示技能声明的版本或短提交号。

本地导入时，选择整个技能目录可保留脚本和参考资料，单独选择 `SKILL.md` 只导入该文件。自定义技能导入后默认启用。只安装信任的技能。在兼容的智能体中，输入 `/` 查看当前项目可用的技能。

在「技能」中选中任一内置技能，点击「使用指南 PDF」即可离线预览。四个内置技能包各有一本指南。

技能简介的译文随 Veil 发版更新。在线更新技能包后，尚无译文的新技能会显示原始简介。预览和执行使用上游提供的原始指令。

可按项目批量导入 Codex、Claude Code、Pi、Devin 和 Antigravity 的本地对话，也可进入「全部会话」逐条预览、筛选和选择。按项目全选只包含已就绪智能体的新会话，已有会话可单独检查更新。Pi 从 `~/.pi/agent/sessions` 读取当前分支。

导入时会保留可用的原始消息时间。点击工作时长可查看中间步骤。将指针移到消息列表左侧的刻度上可预览问答，点击可跳转。按 ⌘F 查找时会自动搜索更早的消息。

Codex 支持 JSONL 和压缩的 JSONL（.jsonl.zst）。导入时会把可用的用户图片、工具截图和 Antigravity 补丁恢复为本地附件。历史命令和工具调用显示为只读摘要。计划、问答和活动记录使用统一的只读视图。此前导入的纯文本 Codex 会话若仍关联原始记录、已导入部分未改写且未在本地续聊，同步时可原地补全。

导入 Antigravity 会话需要本地 JSONL 日志。导入内容包括只读的计划、问答、活动摘要、错误和本地产物链接。HTML 预览默认禁用脚本，受支持的本地可视化文件可手动开启隔离交互。若旧版纯文本导入显示「原会话已改写」，可选「保留两份」，在新会话中恢复完整记录。

在「设置 → 线程与并行 → 任务编排」中，自动模式优先使用 Apple Intelligence，不可用时使用已下载的 Qwen3.5 0.8B。可按需在宿主下载约 533 MB 的模型，离线生成标题与摘要。应用内置约 1.1 MB 的 LoRA 适配器，帮助 Qwen 保留产品名称的原始拼写和大小写。若基础模型旁有同名的 `<模型摘要值>.summary-lora.gguf` 个人适配器，Veil 会优先加载它。移走该文件并重启宿主即可恢复内置版本。没有可用的本地模型时，Veil 使用首行标题和回答摘录。只有选择全局小任务角色才会将摘录交给配置的服务商。构建宿主时，SwiftPM 会下载锁定版本的 llama.cpp XCFramework。

<details>
<summary><strong>支持的智能体与命令</strong></summary>

| 接入方式 | 智能体与可执行文件 |
| --- | --- |
| 原生协议 | Claude Code（`claude`）、Codex（`codex`）、ZCode（`zcode`）、Pi（`pi`） |
| Agent Client Protocol | Antigravity（`agy`）、Kiro（`kiro-cli`）、Grok Build（`grok`）、Kimi Code（`kimi`）、Devin（`devin`）、DeepSeek Harness（`dsh`）、OpenCode 2.x（`opencode`） |
| macOS 辅助功能 | Gemini App（`gemini`） |

**Gemini App** 使用本机已登录的账号。在运行 macOS 15 或更高版本的 Apple 芯片 Mac 上，将 Gemini 安装到「应用程序」并打开登录。在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Veil（或运行 veild 的进程），然后刷新智能体。只保留一个 Gemini 窗口，展开边栏，处理未发送的草稿后按 ⌘H 隐藏。请保持 Mac 解锁。当前适配 Gemini 的简体中文和英文界面。Gemini 窗口显示或系统锁屏时，Veil 暂停读取。遇到权限请求时，请在 Gemini 中处理后再次隐藏。

Veil 仅使用 **Gemini Tasks**。在 Veil 中选择 **Helium（氦）** 或 **Neon**，实际可用性取决于账号。切换模型时 Gemini 窗口可能短暂显示。发送前 Veil 会核对模型，切换失败时不会发送。无项目线程无需关联目录。有项目时，请先在 Gemini 中关联工作区的具体目录，独立 worktree 也需单独关联。Veil 流式显示当前会话并回收后台结果。不安装 CLI，不隔离 Google 账号，不传递 MCP 工具或上传附件。可用 `veil thread start --scratch --agent gemini --model gemini-helium --mode supervised --follow "你好"` 验证。

未保存过权限设置的隔离实例默认可使用本机的 Git 和 GitHub CLI 配置、SSH Agent 及 npm 配置。已保存的选择保持不变。可在实例的「隔离与权限」中逐项关闭。更改从下一回合生效，已打开的终端需重新打开。

Mac、已配对的手机和命令行默认使用「引导」，立即向当前智能体提交追加消息。回复生成期间切换智能体或模型，下一条消息会排队等当前回合结束。切换到其他智能体时，交接内容也会包含切换后生成的回复。在「设置 → 线程与并行 → 追加消息」中可切换为「排队」，等本回合结束后按顺序发送。队列中发给同一成员和模型的消息仍可改为引导。命令行可使用 `--steer` 单独指定引导。无法引导或智能体明确拒收时，消息会转入队列。若无法确认送达，请先检查对话再决定是否重发。

如果智能体版本过旧，请先更新再开始会话。最低版本为 Kimi Code 2.10.1、Antigravity 1.5.31、Kiro 3.13.0、Grok Build 1.0.116、Devin 3000.17.20、OpenCode 2.6.6 和 ZCode CLI 0.18.4。

Kimi Code 使用独立的本地服务处理会话，通过 ACP 获取模型列表。DeepSeek Harness 通过 ACP 进程中的临时插件接收引导。生成回复或执行工具时，具体读取时机由各智能体决定。ZCode 对话统一使用交互服务，只能使用该服务提供的模型。若原账号模型不再可用，请刷新模型列表并选择可用模型。

可以将视频文件粘贴到输入框，直接发送或用于引导。请保留原文件直到智能体完成处理。Kimi 可向支持视频的模型发送视频。Codex 会收到原路径和每个视频最多 4 帧画面（每条消息共 8 帧），不含音频。其他智能体通过文件引用接收视频。Kiro、Grok 和 ZCode 在引导时也通过路径接收图片。智能体需要相应文件的读取权限。

Veil 通过独立的 ACP 进程接入 OpenCode 2.x，支持切换模型和恢复会话，服务端声明支持时还可引导。暂不支持回滚。如果同一模型提供商保存了多个账号，请在 OpenCode 中选择要退出的账号。

DeepSeek Harness 需要 `dsh` 0.3.0-rc.4 或更高版本。Veil 可检测「应用程序」中的桌面版或通过 `npm install -g @deepseek-ai/dsh@latest` 安装的 CLI。在「模型提供商」中添加 DeepSeek API 密钥或自定义提供商。每个实例使用独立的 `DSH_HOME` 和 ACP 配置，不导入桌面版的凭据和插件。

在「设置 → 模型设置 → 添加自定义提供商」中配置一次，再点「关联实例」，即可让多个 Pi 和 DeepSeek Harness 实例共用提供商。也可以在智能体实例的「专属配置 → 模型提供商 → 关联提供商」中选择。编辑密钥、接口地址或模型设置会更新所有关联实例。解除关联只影响所选实例，删除共享提供商前需先解除全部关联。

在「设置 → 模型设置」中选择共享提供商，展开模型即可调整上下文窗口、最大输出、图片输入和推理档位。保存后，所有关联实例都会使用新设置。

已有自定义提供商默认保留在原实例中。在「设置 → 模型设置 → 实例专属提供商」中点「移到模型设置」，即可保留原有密钥和模型，并自动关联原实例。同名提供商不会自动合并。仍可在实例的「模型提供商」中单独添加自定义提供商。

添加时输入提供商 ID、OpenAI 兼容接口地址和 API 密钥（本机回环地址可留空），选择 Chat Completions 或 Responses。点「获取模型列表」请求 `GET <接口地址>/models`，只填域名时默认使用 `/v1`。也可点「手动添加」输入模型 ID。获取后默认全选，自动填入已知模型的参数。可取消勾选或修改参数，再点「保存」。保存时只使用确认过的列表，不会重新获取。密钥存入钥匙串。获取到模型不代表已验证对话权限。

接口地址支持 HTTP 和 HTTPS。HTTP 会明文传输密钥和对话内容。在可信网络中使用自签名 HTTPS 证书时，可为该提供商勾选「跳过证书验证」，获取模型列表和对话时都会生效。更改地址会取消勾选，已保存的密钥也需要重新输入。

在模型列表中点具体型号旁的「参数设置」，可单独调整思考等级、图片输入、上下文窗口和最大输出。同一提供商的其他模型不受影响。手动配置优先，点「恢复预设」并保存可重新跟随内置参数。

Veil 内置的对话模型预设来自 [veildawn/ai-model-registry](https://github.com/veildawn/ai-model-registry)，覆盖 Claude、OpenAI、Gemini、Grok、DeepSeek、GLM、MiniMax、Kimi、通义千问、MiMo、Step、豆包等系列。模型 ID 明确标出渠道时可使用该渠道的参数，否则优先使用原厂记录。先匹配具体型号和别名，遇到新版时再尝试同系列、同分支最近的旧版。编辑器会显示预设来源。匹配在本地完成，发给接口的模型 ID 保持原样。

Pi 和 DeepSeek Harness 支持「关闭」及六个思考档位。点「添加等级」选择可用档位后，可分别填写显示名称和 API 参数值。例如，将「高」命名为「深度推理」，API 值填 `deep`，选择器中就会显示「深度推理」。名称留空时显示默认名称。上限留空时沿用智能体的默认值。Veil 只在本地保存这些设置，不会向接口验证，请按模型实际支持的能力填写。

模型选项、权限和工具取决于所选智能体。离线测试时，可在启动开发用 Host 时传入 `--replay-agents 1` 启用 Replay。

**完全访问**会跳过 Veil 的内置命令护栏，递归删除、强制推送和硬重置等操作可能无需确认就会执行。显式配置的全局规则和项目规则仍然生效，Codex 的受管网络请求仍需审批。

</details>

## 哪些数据留在 Mac 上

[桌面应用](./Apps/VeilMac)和[命令行客户端](./Apps/VeilCLI)通过 Unix 套接字连接到同一个本地服务 [`veild`](./Apps/VeilHost)。对话历史和任务状态保存在本机的 SQLite 数据库里。打开 Veil 时会自动启动宿主，无需开启登录项。开启「登录时启动」，退出应用后智能体仍可继续运行。

Veil 直接调用服务商的 CLI，通过 macOS 辅助功能向 Gemini App 发送请求。这些工具可能根据账号设置，将提示词、代码和工具输出发送给服务商。每条线程都有独立的[浏览器](https://github.com/veildawn/veil-browser)会话，与你日常使用的浏览器分开。

首次打开浏览器时，Veil 从 GitHub 下载经过签名的 Chromium 组件。可在「设置 → 浏览器」中提前安装，或运行 `veil browser install`。用 `veil browser status` 查看状态，`veil browser remove` 移除组件并保留浏览器配置和数据。

安装后，Veil 默认每天在浏览器空闲时检查更新。在「设置 → 浏览器」中可以关闭自动更新、立即检查、更新、回滚到上一个兼容版本或清理旧版本。命令行在 `veil browser` 后加 `auto-off`、`auto-on`、`check`、`update`、`rollback` 或 `cleanup`。Veil 验证[浏览器发布清单](https://github.com/veildawn/veil-browser/releases)的签名后优先下载匹配的增量补丁，补丁失败或缺少随应用分发的补丁工具时改用完整 ZIP。回滚保留用户资料，并暂停自动安装刚回退的版本。清理会删除回滚副本。

## 手机访问

在「设置 → 宿主功能 → 手机访问」中显示配对码，用 Veil Mobile 扫码或粘贴配对码。两端都无需选择连接方式。新配对的设备可查看所有现有和新增会话。原有单会话授权需重新配对才能扩大范围。核对设备指纹后在 Mac 上批准。手机的「最近会话」排在「项目」前。展开项目后，其中的会话移到项目下。可搜索项目名或会话标题，也可筛选「需要你」和「运行中」。进入会话后通过 VP 实时同步消息。轻点输入栏下方的模型可查看额度。有全部会话发送权限时，手机可在直接会话中切换支持当前权限模式的智能体和模型。按供应商选择账号和模型，账号列表显示供应商提供的套餐名称，同名账号会附上简短标识。仅显示模型支持的思考等级。切换时保留兼容的等级，否则使用新模型的默认值。选择会同步到 Mac，也可打开「仅下一条」临时切换。

新配对默认使用「全功能」，可发消息、派任务、回答问题和审批智能体的操作。手机和 Mac 均需更新后才能在手机上处理请求。配对后，可在「手机访问 → 已配对设备」中将手机改为「只读」、恢复「全功能」或撤销访问。更改后自动重连，无需重新扫码。已有只读设备仍为只读，原来能发送的设备可使用全部操作。旧的单会话配对仍限于原会话。

请同时更新 Mac 宿主和 iOS 原生应用。审批文件修改时可预览智能体提供的差异，也可在消息或「更改」中轻点文件查看。宿主保存了本轮前后检查点时，还可查看该文件的本轮净变化。没有预览时，请在 Mac 上核对改动。

两档都能查看会话、已记录的文件差异、完整命令、终端输出、图片缩略图和原图，以及回复中的图片、音频和视频。这些内容可能包含隐私信息，请只配对可信设备。可发消息的手机还能发送附件，在已有项目中新建会话，置顶、重命名和归档会话，以及授予智能体完全访问这台 Mac 的权限。

相对路径以会话工作区为准。仅允许读取工作区或临时目录中的文件。文件创建时间须不晚于引用时间，原地更新后会显示当前内容。原始文件可能包含隐私信息。

直连无需设置。使用自建中继时，在「中继服务」粘贴一次性登记码，核对自动识别的 HTTPS 地址后保存。登记成功后，宿主从钥匙串清除登记码。

Veil 或后台宿主启动时会自动连接已保存的中继，已配对的手机可按原有权限访问。点击「停止手机访问」后，服务会暂停，直到手动连接、重新打开应用或重启宿主。只有显示二维码时才开放配对。中继可用时同一个码支持直连和中继。无法获取中继票据时，若有直连地址仍可生成直连码。需要中继时请在服务恢复后重新配对。更换中继前请停止手机访问。

开发构建需使用 Veil 中继项目提供的可信兼容组件，运行 `make app VEIL_LINK_EXECUTABLE=/absolute/path/to/veil-link`。默认构建不包含该组件，配对需要设备间网络可达。

## 从源码构建

准备好支持 Swift 6 的 Xcode 和 Homebrew。在仓库根目录依次运行以下命令，构建 Swift 目标、运行测试与检查，最后打包 Mac 应用。

```sh
brew install xcodegen protobuf
make build
make test
make check
make app
```

`make app` 会生成 Xcode 工程并构建应用，无需下载 Chromium。运行 `open .build/xcode/Build/Products/Debug/Veil.app` 打开调试版。

**Veil Debug** 使用独立的应用与宿主标识、登录项、偏好设置、钥匙串服务和 `veil-debug://` 链接。数据保存在 `~/Library/Application Support/Veil Debug`，工作区保存在 `~/.veil-debug`，全局快捷键默认关闭。正式版数据保留在原处。调试版需要单独配置账号和授权。要用 CLI 连接运行中的调试版宿主，可执行 `VEIL_SOCKET="$HOME/Library/Application Support/Veil Debug/run/veild.sock" .build/debug/veil status`。

`make project` 和 `make app` 会在本机查找与已安装正式版团队匹配的 Apple Development 证书。未安装正式版时，若只有一个可用团队就选用该团队。可设置 `VEIL_TEAM_ID` 指定团队。重复构建时请保持签名身份一致，方便 macOS 识别同一应用。默认构建找不到匹配证书时使用临时签名，可能需要再次授权。显式指定团队时必须有匹配证书。

要用临时数据预览窗口，构建后运行 `Scripts/preview-window.sh newThread 1180x800 light`。页面可换成 `home`、`newTask` 等，窗口尺寸以点为单位，外观可选 `light` 或 `dark`。脚本启动隔离宿主，输出应用窗口内容的 PNG 路径，再关闭这两个临时进程。此操作需要图形会话，无需录屏权限。

截图失败时，智能体可用「设备与显示器」工具组中的 `veil_device_mac_capture_status` 分别检查活跃显示器数量和宿主的录屏权限。检查不会截取画面或请求授权。

模型参数统一在 [ai-model-registry](https://github.com/veildawn/ai-model-registry) 维护。运行 `make update-model-presets` 从该仓库的 `main` 分支获取签名快照，检查[生成文件](./Packages/VeilHostKit/Sources/VeilProviders/Generated/ModelRegistry.swift)的差异后运行 `swift test --filter CustomModelPresetTests`。用 `python3 Scripts/model-presets.py --check` 可与快照对应的上游提交核对。更新和核对都会先验证签名，常规构建直接使用仓库内的快照。

运行 `make browser` 下载集成测试用的固定版本。联调本地浏览器时，在运行 `make run-host` 前设置 `VEIL_BROWSER_APP` 指向自己构建的应用。

浏览器测试按实际屏幕倍率验证，包括仅有 1× 屏幕时的回退行为。要严格验证 Retina，请连接 2× 屏幕，下载组件后运行 `VEIL_REQUIRE_RETINA=1 swift test --no-parallel --filter BrowserEndToEndTests`。

主应用的 `Scripts/prepare-release.sh` 并行处理两种架构，按已发布的摘要核对旧版 DMG，逐个应用并验证 Sparkle 补丁。两个架构均通过后才汇总发布产物。每次都包含完整 DMG，未覆盖的旧版本可直接全量更新。

`VEIL_DELTA_COUNT` 控制每种架构要考虑的旧版数量。默认 `auto` 选最近两个更早的正式版，若这两版均在过去 24 小时内发布，则只选上一版。可显式指定 `0` 到 `4`。由 Agent 准备发布时，优先遵循指定值，否则根据发布情况选择。紧急发版可用 `0` 仅发完整包，高频迭代用 `1`，常规发布用 `2`，需要覆盖更多旧版时用 `3` 或 `4`。

<details>
<summary><strong>启动独立的开发服务</strong></summary>

完成 `make build` 后，在一个终端运行 `make run-host`。数据存放在 `/tmp/veil-dev`，套接字位于 `/tmp/veil-dev.sock`。另开一个终端，进入仓库根目录后运行以下命令。

```sh
eval "$(make cli-dev)"
.build/debug/veil status
.build/debug/veil agents list --refresh
```

客户端代码在 [VeilKit](./Packages/VeilKit)，本地服务在 [VeilHostKit](./Packages/VeilHostKit)。修改[协议定义](./Proto)后，依次运行 `make proto` 和 `make check`。

</details>

<details>
<summary><strong>打包与发布</strong></summary>

分别为两种架构运行 [package-dmg.sh](./Scripts/package-dmg.sh)，传入架构名（`arm64` 或 `x86_64`）和不带 `v` 的版本号。两个架构共用暂存目录，请依次构建。首次打包时，脚本会在缺少调试签名配置时创建空配置，无需先构建调试版。

构建应用时会扫描 `veild` 所需的 Swift 兼容库，并将其放入 `Contents/Frameworks`。打包和发布前会检查 `Veil` 和 `veild` 的包内依赖是否齐全并支持目标架构。

CI 产物采用临时签名。正式发布时，在具备 Developer ID 权限的 Mac 上设置 `VEIL_TEAM_ID`，用相同参数运行 [distribute.sh](./Scripts/distribute.sh)。两个应用都通过公证后，将版本号传给 [prepare-release.sh](./Scripts/prepare-release.sh)。上传全部产物后再发布。维护自己的分支发行版时，请配置独立的 Sparkle 密钥对、`SUPublicEDKey` 和 `GITHUB_REPOSITORY`。

要在正式版中提供手机访问，运行 `Scripts/distribute.sh` 时将 `VEIL_LINK_EXECUTABLE` 设为对应架构的可信 `veil-link` 可执行文件绝对路径。脚本会在签名和公证前将其打包。

</details>
