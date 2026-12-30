<div align="center">
  <img src="./Apps/VeilMac/Resources/Team.xcassets/HomeThread.imageset/HomeThread@2x.png" width="180" alt="">
  <h1>Veil</h1>
  <p><strong>A native Mac workspace for coding agents.</strong><br>
  Run agents in parallel, hand off work mid-thread, and review changes side by side.</p>
  <p><a href="https://github.com/veildawn/veil-macos/releases/latest"><strong>Download for macOS</strong></a> &nbsp; · &nbsp; <a href="#build-from-source">Build from source</a> &nbsp; · &nbsp; <a href="./README.zh-CN.md">简体中文</a></p>
  <sub>macOS 14+ &nbsp; / &nbsp; Apple Silicon &amp; Intel &nbsp; / &nbsp; <a href="./LICENSE">Apache 2.0</a></sub>
</div>

![Two Veil threads side by side in the Atlas project. Codex preserves search filters and Claude Code adds a regression test.](./Docs/screenshots/threads-en.webp)

## One repository, two threads

Say a search page drops its filters when you reload. Ask **Codex** to fix the URL handling and **Claude Code** to write a regression test. Give each thread its own Git worktree so both agents can edit the same repository without overwriting each other’s changes.

| While they work | In Veil |
| --- | --- |
| An agent needs permission to run a command | Open **Needs You** on Home. Approve or decline, then return to the other thread. |
| The fix is ready to try | Reload the page in the thread’s Chromium browser. Choose **Take Over** to sign in privately, then **Hand Back** to resume agent access. |
| Both threads are ready for review | Review both diffs side by side. If the project defines `verify`, use the [Merge Queue](#merge-queue) to verify and merge in order. You can also run the tests manually in the terminal. |

Choose **Direct** or **Orchestrated** when starting a thread. The mode stays fixed for that thread. A single-person icon identifies Direct threads. Ordinary orchestrated threads show an **Orchestrated** button beside the title. Click the title to rename, pin, or archive the thread, or choose **Workspace** to see its directory and branch.

**Thread orchestration** works with the primary agent alone. Choose **Orchestrated** and open **Execution rules** before sending your first message. You can set constraints, acceptance criteria, a required check, automatic follow-ups and concurrency. The panel opens when you create an ordinary orchestrated thread. Click **Orchestrated** or press `⌃⌘O` to toggle it. You can also search for **Orchestration** with `⌘K`.

**Overview** shows the goal, plan and evidence. Search **Tasks** by role or title, filter by status and inspect dependencies and wait reasons. Use the split button beside a task to compare its result with the main thread. Select another task’s split button to switch the side pane. Outstanding tasks remain visible. You can include completed work from earlier goals. **History** can show only issues or load earlier decisions. If a check fails, choose **Show command** to inspect its output. **Draft a follow-up** fills an empty composer for review and leaves existing drafts intact.

The primary agent and delegated tasks share concurrency slots. While the lead waits, the conversation shows how many direct tasks remain. You can stop the whole run from the main thread even before the first result arrives. Tokens and active time are for reference only throughout an ordinary thread, including nested subtasks. Token counts depend on provider reports. The preset’s time and token limits apply only to team tasks and pipeline stages.

Independent read-only tasks from one turn can run in parallel. The primary agent usually reviews their successful results together. You can send new instructions while it waits. Dependent tasks start after their prerequisites succeed and receive excerpts from those results. Changes in separate worktrees still require review and integration.

Choose **Revise** in **Overview** to draft a goal change. You can also send “new goal: …” to replace the goal, “add: …” to append a requirement or “undo goal change” to restore the previous revision. Undoing a goal leaves files untouched. **Task tree** shows nested delegations, prerequisites, wait reasons and checkpoints. Select **Local rules** for state-based advice without a key.

**Required check command** is optional. When set, verification requires the primary agent to run the exact command successfully after the last observed edit and report completion. Rerunning the check immediately clears the previous pass. Normal approvals apply. Without a command, the panel labels completion as agent-reported.

**Auto follow-ups** default to zero. Raise this limit to allow another turn for unfinished steps or a failed check. Agents that support steering can receive one corrective hint per turn. Eligible plain text requests can retry once within the limit if the provider exits or loses its session before accepting the request. The agent reports evidence against the goal. Missing evidence leaves completion unconfirmed. If the same check fails in 3 consecutive turns or Veil detects no progress in 2 consecutive follow-ups, Veil pauses follow-ups and explains why in the conversation. Send a message to continue. A stop, a declined approval or a blocked report also prevents automatic retries.

**Jev is optional.** Under **Settings → Threads & Concurrency → Orchestration → Orchestration decisions**, expand **Connect Jev (optional)** to store a TypeSafe API key in the host Keychain. Choose **Record suggestions only** or **Advise the primary agent**. Recording runs in the background so the primary agent can start immediately. Only **Advise the primary agent** adds eligible suggestions to a turn. Open the panel’s more menu and choose **Orchestration decisions** to override the default. Both Jev modes send task categories, counts and status flags at primary turn start, including child returns and follow-ups. This request excludes raw messages, code and paths. Unavailable, late or uncertain results leave the decision to the primary agent. Direct threads, one-off role or model routes, steering messages and pipeline stages do not independently call Jev.

Open **Overview** at the top right of a thread to see the selected model’s remaining quota and reset times. Shared account limits are labeled separately. Choose **Customize** to change the button label and show, hide, or reorder sections across all threads.

## Hand off work in the same thread

Once **Codex** fixes the filters, stay in the fix thread. Click the model button with the agent icon at the bottom right of the message box, switch to **Claude Code**, and ask “What happens if someone edits the page number in the URL?”

Claude Code continues in the same Git worktree. Between the two replies, Veil shows what it passed along, including the original request, recent messages, command results, and a list of changed files. Click **Show Handoff** to read the context Claude Code received.

Before sending the first message in a new thread, Veil checks whether your selected account is out of quota. If it is, Veil sends the message directly through the compatible account with the most remaining quota for the same provider and model. Your default account stays the same. If Veil can’t confirm quota availability, it keeps your selection.

If quota runs out during a task, Veil switches to a compatible account and asks the agent to continue. If the account switch succeeds immediately, existing queued messages take priority over this automatic follow-up. If all accounts are out of quota, choose another provider’s model or wait for the quota to reset. Turn off **Switch accounts automatically** in **Settings → Threads & Concurrency → Account quota** to disable automatic switching and the follow-up after a switch for all accounts on this host. Each thread controls resumption after a quota reset separately.

Veil forwards images and files from recent user messages to the next agent, prioritizing the newest messages. It adds attachments up to a total of 10 files and 12 MiB including your current message. The handoff shows how many attachments were skipped. Reattach any that you still need. Image support depends on the receiving agent and model.

When you return to an existing session, Veil fills in the turns it missed. If the history is too long, the handoff marks partial messages and flags omitted history. Agents with access to Veil tools can use `veil_thread_read` to retrieve the full text in chunks by message ordinal.

Type `@` to choose another thread or paste its full `@thr_…` ID. The thread title appears at the cursor and stays in place after you send. Your agent can read the referenced thread. Unmatched IDs stay as plain text.

![The handoff from Codex to Claude Code appears between the filter fix and a review finding that search.ts still accepts negative page numbers.](./Docs/screenshots/handoff-en.webp)

## Track tasks and review changes

Track either conversation as a task on the **Board**. Its history and workspace stay with it, so you can ask for a revision right where the work happened.

On the Board or in the task thread, **Pause** interrupts the current turn. **Continue** sends a follow-up in the same thread and starts another round in the existing workspace.

![The Atlas board shows both search tasks awaiting review and a separate task waiting for approval.](./Docs/screenshots/board-en.webp)

Home and the Board show project verification results. If you see only turn commands or an agent’s report, open Task Details to check the latest delivery. The details also show when verification has expired. You can rerun project verification there before accepting the task.

When a member delivers work assigned in a group chat for that project, the group lead can accept it or send it back for changes. You can accept the delivery or request changes from the task details even while the lead is reviewing it. If the lead is unavailable, runs out of quota, or stops without a verdict, the delivery appears in your review queue. The first verdict for the current delivery takes effect. If you ask the lead to merge, the lead runs Git in the shared checkout and checks the result. Acceptance alone leaves the changes in the task workspace.

In a project thread, you can ask the agent to create or switch local branches under the usual command permissions. A switch affects all threads using the same directory. Veil warns when it sees a switch request while another thread is active there. Use separate worktrees to work on different branches in parallel.

### Merge Queue

Set `verify` in `.veil/project.json` at the repository root. For a Swift project you can use the example below. For other projects, substitute your own verification command.

```json
{
  "verify": "swift test"
}
```

Check out the local base branch and keep it clean. Commit your worktree changes, then open **Merge Queue** from the thread’s workspace menu or the card, details, or thread bar of an accepted task. Veil preselects the source worktree when eligible. Review the order and command, then confirm. By default, Veil rebases, verifies, and fast-forwards the local base branch in order. Select the publish option to push branches and open draft PRs instead.

If A merges and B stops on a conflict or failed verification, C stays queued behind B. Choose **Open Thread** on B. For a rebase conflict, resolve it, stage the files, and run `git rebase --continue`. For a failed check, choose **View verify output** while the terminal session is available, then fix and commit. Return to the queue, refresh, review any changes, and confirm to continue with B and C.

For **Outcome unknown**, check the local base, remote branch, and PRs first. Only retry after confirming the action had no effect. If the push succeeded but PR creation failed, check for an existing PR, finish creating it manually if needed, then choose **I confirmed the PR is handled** to continue with the remaining items.

### View files and changes

Click a local image in a conversation to open it in a separate window. You can zoom, copy the image, or download the original. Right-click the image and choose **Quote in Conversation** to add it to the original conversation’s draft.

Use the folder button in **Files** to open a file or browse a folder anywhere on your Mac. Files outside the workspace open read-only. Click the back arrow beside the folder path to return to the workspace.

Click a local file in a conversation, terminal or file list to open it in **Files**. Unsupported formats stay in the panel. Choose **More → Reveal in Finder** to locate the file. A reference like `Route.swift:10` jumps to the line. Switch between preview and source for Markdown, CSV/TSV, JSON/JSONL, diagrams, math and static HTML. The panel also displays images, PDFs, system-supported media and Office documents, ZIP contents and read-only SQLite samples. Use **Changes** to review the diff.

![Veil in dark mode with the Codex conversation beside the changes to search.ts that preserve tags and page numbers.](./Docs/screenshots/changes-en.webp)

Markdown previews render common README markup, including centered headings, collapsible sections, section links and workspace images. Embedded remote images are not downloaded. YAML, TOML, INI and XML open as highlighted source. JSONC and Apple property lists have a data tree; binary plists open read-only. GitHub commit and release download links can show a short hash or filename. Hover to see the source and click to open the original link.

### Follow an agent on a simulator

When the active thread uses a device tool, `simctl`, `xcodebuild test`, or `adb`, Veil opens the live view in **Devices** if it can identify one simulator or emulator. Specify a device ID when several are running. Physical devices still require manual selection and confirmation.

Interact directly with the preview. Click the device name to switch devices or the sliders in the top right to adjust settings, open apps or access debugging tools. Use the bottom toolbar to take screenshots, mark them up or review recent actions.

For simulators started by Veil, choose **Hand over** to give the agent in this chat control. You can keep chatting and see where the agent touches the screen. Device input is locked while the agent has control. Choose **Take over** to resume input immediately. Access lasts 15 minutes, even if you close the preview. Android touch input uses ADB.

Veil includes native iOS simulator controls. With Xcode and the corresponding iOS simulator runtime installed, click, hold or drag directly on the preview. Click the display to type, or press ⌘V to paste text into the simulator. Veil uses private Xcode interfaces for the main display and input. If they are incompatible, Veil falls back to screenshot previews via `simctl`.

## Get started

1. **Install Veil.** Open the [latest release](https://github.com/veildawn/veil-macos/releases/latest). Choose the DMG ending in `arm64` for Apple Silicon or `x86_64` for Intel. Drag Veil into Applications.
2. **Connect a CLI.** Veil detects installed agents and shows the commands for installation and sign-in. Use your existing provider account or API key.
3. **Open a project.** Add a Git repository and start a thread from Home. Choose a separate worktree for each independent change.

**Upgrading from 0.2.28 or earlier requires a one-time manual install.** Veil changed its update signing key in 0.2.29, so older versions cannot verify the new feed. Quit Veil, download the [latest DMG](https://github.com/veildawn/veil-macos/releases/latest), drag Veil into Applications and choose Replace. You can install subsequent updates in the app.

Veil checks for app updates in the background at launch and every six hours while running. When a new version is available, Veil asks when to install it. To check manually, choose **Veil → Check for Updates…**.

Use `/veil-skill-creator` in a conversation to turn a workflow or reference into a skill. This guide updates with Veil and starts enabled. You can turn it off in **Skills**.

The guide stages new packages in `.veil/skills/<name>/SKILL.md` under the current agent’s isolated home. In **Skills**, select **Global defaults** and **All**, then refresh. **Available to Import** also lists unregistered skills from each Veil Codex instance’s `.codex/skills` folder. Use the folder button to review the files in Finder. Choose **Import Skill** to enable a separate copy globally. For project-only use, place the skill in `.agents/skills` at the project root.

**Skills** also includes [Impeccable](https://github.com/pbakaus/impeccable), the [Matt Pocock collection](https://github.com/mattpocock/skills), [Anthropic Documents](https://github.com/anthropics/skills) for DOCX, PDF, PPTX and XLSX files, and [Unslop](https://github.com/heydamir/unslop) for refining interface design. These four packages start disabled. Veil keeps existing imports with the same name. Open **Skill Updates** to compare versions and update packages. Updates preserve your settings and leave new skills disabled.

Choose **Scope** above the skill list to view global defaults, a project, or an agent. Use the switches in the sidebar to change individual skills for that scope. Expand a package to see its switches, or select it for bulk actions. Changes save immediately. Open a skill to set project overrides or assign agents. Agent assignments apply across projects, and the skill must also be enabled in the project.

Open **Skills → Skill Market** to browse popular skills by install count or press Return to search. [skills.sh](https://skills.sh) supplies the ranking and receives your query only when you submit it. Veil checks each indexed skill’s `SKILL.md` on the default GitHub branch. Switch between grid and list views, or filter by availability or installation status. More skills load automatically as you scroll. Select a skill to check its description and source, or open an existing copy in the library. A valid manifest does not guarantee that scripts or external dependencies will work. Review the source and commit before installing. Installed skills, including disabled built-ins, have no install button.

To raise GitHub API limits, open **Settings → Host Connection → GitHub Token** or click the key in Skill Market. Use a fine-grained personal access token with read-only access to public repositories. Veil verifies it before saving it in the host’s Keychain and sends it only to `api.github.com` for skills. Remove it to return to anonymous access.

In **Skills → Install from GitHub**, paste a public repository, skill folder, or `SKILL.md` link. Click **Find Skills**, review the source, then choose a skill to import. Repository links follow the latest stable release or the default branch when there are no releases. Folder and file links follow the specified branch or revision. **Skill Updates** checks for changes by commit and preserves toggles, agent assignments, and project settings. Without a release, Veil shows the declared skill version or a short commit ID.

For local imports, select a folder to include scripts and references, or select `SKILL.md` to import only that file. Custom skills start enabled. Only install skills you trust. Type `/` in a compatible agent to see the skills available in the current project.

Select a skill from one of these four packages and click **PDF Guide** to read its offline guide. Each of the four built-in packages has its own guide.

Skill descriptions are translated with each Veil release. A new skill without a translation shows its original description. Updating a package does not translate its instructions or change the language of the source file.

Import local conversations from Codex, TRAE CLI, Claude Code, Pi, Devin, and Antigravity by project, or open **All sessions** to preview, filter, and select individual conversations. Project selection includes new sessions from ready agents. Review updates to existing sessions separately. Pi imports the active branch from `~/.pi/agent/sessions`.

Imports preserve original message times when available. Click a work duration to inspect intermediate steps. Hover over the marks along the left edge of the conversation to preview questions and answers, then click to jump. ⌘F automatically searches earlier messages.

Codex and TRAE CLI support both JSONL and compressed JSONL (.jsonl.zst). Imports restore available user images, tool screenshots and Antigravity patches as local attachments. Historical commands and tools appear as read-only summaries. Plans, answers and activity use shared read-only views. Syncing an unchanged, linked text-only Codex import can restore richer content in place if you have not continued the conversation locally.

Antigravity requires local JSONL transcripts. Antigravity imports include read-only plans, questions, activity summaries, errors, and links to local artifacts. HTML previews start with scripts disabled. You can enable isolated interaction for supported local visualizations. If a previous text-only import shows **Original history changed**, choose **Keep both** to restore the expanded history in a new thread.

Under **Settings → Threads & Concurrency → Orchestration**, Automatic tries Apple Intelligence first and then a downloaded Qwen3.5 0.8B model. Download the optional 533 MB model on the host to generate titles and summaries offline. A bundled 1.1 MB LoRA adapter helps Qwen preserve product names and capitalization. If a personal adapter named `<model-digest>.summary-lora.gguf` is stored beside the base model, Veil loads it first. Remove that file and restart the host to return to the bundled adapter. Without a working local model, Veil uses the first line and an answer excerpt. Only the global utility role sends excerpts to your configured provider. The host build fetches a pinned llama.cpp XCFramework through SwiftPM.

<details>
<summary><strong>Supported agents and CLI commands</strong></summary>

| Integration | Agent and executable |
| --- | --- |
| Native | Claude Code (`claude`), Codex (`codex`), TRAE (`traecli`), ZCode (`zcode`), Pi (`pi`) |
| Agent Client Protocol | Antigravity (`agy`), Kiro (`kiro-cli`), Grok Build (`grok`), Kimi Code (`kimi`), Devin (`devin`), DeepSeek (`dsh`), OpenCode 2.x (`opencode`), WorkBuddy Code (`codebuddy`) |

Isolated agent instances without saved permissions can use your Mac’s Git and GitHub CLI configuration, SSH agent and npm configuration by default. Saved choices are preserved. Open **Isolation & Grants** for the instance to turn off individual permissions. Changes take effect on the next turn. Reopen any existing terminals.

Under **Settings → Proxy settings**, save a proxy address such as `http://127.0.0.1:7890`. In **Agents**, select an instance and check **Configuration → Use proxy**. Veil passes the address to that instance’s CLI through proxy environment variables starting with the next turn. HTTP, HTTPS and SOCKS5 support depends on the CLI. Omit credentials. Saving a blank address turns off the proxy for all instances.

Follow-up messages default to **Queue** on Mac, paired phones and the CLI. Veil keeps your saved preference. Messages run in order after the current turn. On Mac, use the arrows above the composer to reorder them or the play button to run a message next without interrupting the current turn. Click **Queue** or **Steer** in the Mac composer or press **⌥⌘S** to change the default in **Settings → Threads & Concurrency → Follow-up messages**. You can remap the shortcut in Settings. **Steer** sends eligible messages into the running turn. On Mac, click **Queue** beside **Steer** to queue just that message. If you switch agents or models while a reply is streaming, your next message waits for that turn to finish. When another agent takes over, the handoff includes the rest of the reply. A queued message for the same member and model can still be steered. The CLI accepts an explicit `--steer`. If steering is unavailable or rejected, the message is queued. If delivery is uncertain, check the conversation before resending.

When a usage limit pauses a thread, **Auto-resume after reset** is turned on by default. Once the limit resets, Veil resumes the interrupted task first and sends queued messages in order once that turn ends. If the provider gives no reset time, Veil tries again in 5 minutes. Turning off **Auto-resume after reset** keeps the queue on hold until you turn it back on.

Update older installations before starting a conversation. Veil requires TRAE CLI 0.226.0, Kimi Code 2.10.1, Antigravity 1.5.31, Kiro 3.13.0, Grok Build 2.0.0, Devin 3000.17.20, OpenCode 2.6.6, WorkBuddy Code CLI 2.192.0 and ZCode CLI 0.18.4 or later.

Veil no longer supports Grok Build 1.x. Go to **Agents → Grok Build** and choose **Update** to switch to the [unified CLI](https://docs.grok.com/build/whats-new). If the instance shows as signed out after the upgrade, sign in again there. The available models depend on that account’s access.

Kimi Code uses a private local server for conversations and ACP for model discovery. DeepSeek receives guidance through a temporary plugin in its ACP process. Each agent decides when to consume input during generation or tool use.

If ZCode still shows you as signed out after authorizing BigModel or Z.AI, go to **Agents → ZCode** and click **Check Again**. Veil checks the models available in that instance. Account models available only through ZCode’s interactive CLI have a separate session per model.

Codex, TRAE CLI and ZCode’s desktop app-server each share a process across workspaces within the same instance when launch settings match. Antigravity 1.6.1 and later can also share a process when the agent supports closing and resuming sessions and needs no dedicated relay. With external stdio MCP enabled, Antigravity shares a process only within the same working directory so tools start in the right location.

Veil periodically releases idle, resumable sessions and reopens them on your next message. For sessions using dedicated agents or stdio MCP, the default idle budget is two sessions per instance and six across all instances. A single session can start several tool processes.

The Mac app releases hidden conversation views and rendering caches under memory pressure. Saved history and drafts remain available when you reopen the page.

Background browser pages may pause scripts after five idle minutes, or after 30 seconds under memory pressure. Viewing or interacting with a page wakes it without reloading the document.

Run `veil status` to see live sessions, process counts and memory by instance. The physical footprint covers the tracked agent processes and excludes their child processes. `veil status --json` reports `liveSessions`, `processes` and, when available, `footprintBytes`.

Paste a video file into the composer to send it or steer with it. Keep the local file in place until the agent finishes. Kimi accepts video on compatible models. Codex and TRAE receive the file path and up to four sampled frames per video (eight per message), without audio. Other agents receive a file reference. Kiro, Grok and ZCode also use file references for image guidance. The agent needs permission to read referenced files.

Use `/compact` in a conversation with existing messages to summarize older context. Veil uses the agent’s native compaction and keeps the visible conversation history. Grok and Devin must advertise the command in the current session.

Codex, TRAE, Kimi Code, WorkBuddy Code and Pi (1.10.0 or later) support rollback. Use the rollback button below a reply or right-click the original prompt to undo that turn and all later turns. In a Git project you can also restore files. Rollback appears only for identifiable turns in the current session. Kimi Code and WorkBuddy Code cannot undo turns across a context compaction.

**Fork from here** starts a new thread with context through the selected message. Veil passes this context to the agent on the first ordinary prompt. **Retry** regenerates a reply with its original model after rollback. If rollback is unavailable, **Ask another model** sends a new message and keeps the earlier reply. A failed prompt can be retried directly if the agent never accepted it.

Veil uses a private ACP process for OpenCode 2.x. You can switch models, resume sessions and steer when the server advertises support. Rollback is unavailable. If several accounts are saved for one provider, use OpenCode to choose which account to sign out of.

DeepSeek requires `dsh` 0.3.0-rc.4 or later. Veil detects the Mac app in Applications or a CLI installed with `npm install -g @deepseek-ai/dsh@latest`. In **Model Providers**, add a DeepSeek API key or a custom provider. Each instance uses its own `DSH_HOME` and ACP profile. Desktop credentials and plugins are not imported.

Veil connects to [TRAE CLI](https://docs.trae.cn/cli_get-started-with-trae-cli?lang=zh) through its experimental native `app-server` interface. Open **Agents → TRAE** to install the CLI and choose personal or enterprise sign-in. Each instance has its own configuration, credentials, skills and session history. The history importer reads local TRAE CLI sessions from `~/.trae/cli/sessions`.

WorkBuddy Code uses the [standalone CLI over ACP](https://wb.tencentbuddy.com/docs/cli/acp). Install it from **Agents → WorkBuddy Code** or run `npm install -g @tencent-ai/codebuddy-code@latest`. Create one instance per account and choose mainland China or global sign-in to authorize in your browser. API keys use the mainland China service. Veil leaves desktop credentials untouched. Each instance gets its own configuration, login files, session history and `.codebuddy/skills` directory. Veil applies skill and MCP settings per instance and project. The CLI can still read files in a shared workspace, including project skills and `.codebuddy/models.json`.

WorkBuddy Code shows task progress, edit previews and command results in the conversation. Answer or skip questions on the card to continue the turn. Token usage includes all model requests in the turn. Older turns without a message ID from the CLI cannot be rolled back or regenerated.

After you sign in to WorkBuddy Code in a browser, **Usage & balances** shows the credits used and remaining for that account. Personal accounts show plan and bonus credits separately. Enterprise accounts show the individual allowance. API keys do not provide these account details.

Open **Settings → Model settings → Add custom provider**, select a provider, enter one API key and review the models. Presets automatically detect compatible APIs. For **Custom provider**, fill in one or more addresses for Chat Completions, Responses and Anthropic Messages. They can use different hosts or paths. Enter a base URL or a standard endpoint ending in `/v1/chat/completions`, `/v1/responses` or `/v1/messages`. Leave unused fields blank. Every address you enter must pass verification with the same key before Veil saves the connection. Choose **Link instance** to share the connection. Each instance uses a compatible API automatically. You can also choose **Link provider** in an instance’s **Model Providers** panel. Changes to the API key, endpoint or model settings apply to every linked instance. Unlinking affects only the selected instance. Unlink all instances before deleting a shared provider.

For Codex, TRAE and Claude Code, link one shared provider per instance before its first native sign-in. Signing out later does not restore eligibility. You can also use an untouched default instance from an earlier version. Veil checks its saved sign-in and session history, then verifies that the instance has no native credentials. If the option is missing, recheck the instance in **Agents**.

Codex and TRAE require a provider that supports Responses and keeps certificate verification enabled for HTTPS. You can switch between the provider’s models. Unlink it before using native sign-in. Codex also supports API key login and Azure after unlinking.

Claude Code requires **Anthropic Messages**. Under **Add custom provider → Coding subscriptions**, select your plan and region, then enter the plan key. Subscription and pay-as-you-go connections are separate. Enter model IDs manually if the plan has no model list. You can switch between selected models. Unlink before using native sign-in, API key login, Bedrock or Vertex.

For presets with a matching [public ZCode template](https://github.com/zai-org/ZCode/blob/main/config/provider/zcode-builtin.json), including GLM Coding Plan, **Fetch models** and **Refresh list** load the models enabled by default for that product and region. Veil contacts ZCode and its CDN only when you request the list. You don't need ZCode installed, and neither request includes your API key. If the download fails, Veil keeps the current list. You can retry or add IDs manually. Custom addresses and presets without a matching template still use the provider’s `/models` endpoint.

Veil combines the API-specific catalogs for OpenCode Zen and Go. **Chat**, **Responses** and **Messages** identify Chat Completions, OpenAI Responses and Anthropic Messages. A model can support more than one API. Claude Code only shows models compatible with Messages, and Codex and TRAE only show models compatible with Responses. Models that require an unsupported API are marked **Unsupported** and start unchecked.

When API information is missing, Veil uses automatic detection. While adding or editing a connection, use the API menu beside a model or open **Parameters** to pin an API. Refreshing the catalog keeps that choice. Choose **Automatic** to follow the catalog again. For existing connections, choose **Refresh list** and save to pick up API information. A successful test of one model does not guarantee access to other models.

Veil verifies the key before saving a model connection, including built-in subscriptions and manually entered model IDs. For each API, Veil sends a fixed prompt to one selected model, preferring a model that lists that API. It requests at most one output token for Chat Completions or Messages and 16 for Responses. Linking Claude also checks the Messages stream. Tests may incur charges and include no conversation or project data. If any entered address fails, a preset has no working API, or a linked instance loses its required API, Veil keeps the previous key and connection. To add another API to an existing connection, enter its address and re-enter the key. Editing only model parameters does not send a test.

After you save a supported shared provider, the host periodically checks its quota using the saved key. **Usage & balances → Provider quota & balance** shows one card per shared provider, even if no instance is linked. The DeepSeek and Kimi presets show API balances. Kimi Coding plan limits require the Coding endpoint.

In **Settings → Model settings**, select a shared provider and expand a model to edit its context window, maximum output, image input and reasoning levels. Saving changes affects every linked instance.

Existing custom providers stay private to their original instance. Under **Settings → Model settings → Instance providers**, choose **Move to model settings** to keep the saved key and models and automatically link the original instance. Providers with the same ID are never merged automatically. You can still add a private custom provider in the instance’s **Model Providers** panel.

For a custom endpoint, enter a provider ID, an optional display name, the endpoint addresses and an API key (optional for loopback). Pi, DeepSeek and OpenCode choose a verified API for each model. The display name identifies the provider in Settings and the model picker, while the ID stays visible in details. Choose **Fetch models** to request `GET <base URL>/models` (a bare origin uses `/v1`), or **Add manually** to enter IDs. Models are selected by default and known parameters are filled in automatically. Deselect unwanted models and adjust parameters before saving. Saving stores the key in Keychain and uses the reviewed list without fetching it again. Listing a model does not verify chat access.

Both HTTP and HTTPS are supported. HTTP sends keys and messages in plain text. For a self-signed HTTPS endpoint, you can enable **Skip certificate verification** for that provider on a trusted network. This setting applies to model discovery and chat. Changing the URL clears the checkbox and requires you to re-enter any saved key.

Choose **Parameters** beside a model to edit its thinking levels, image input, context window and maximum output. Other models on the same provider keep their settings. Manual settings take priority until you choose **Restore preset** and save.

Veil bundles chat presets from [veildawn/ai-model-registry](https://github.com/veildawn/ai-model-registry). These include Claude, OpenAI, Gemini, Grok, DeepSeek, GLM, MiniMax, Kimi, Qwen, MiMo, Step and Doubao. An explicit channel in the ID can select its own limits. Otherwise Veil prefers the original provider’s entry. It checks exact IDs and aliases before trying the nearest older version of the same variant. The editor shows the matched preset. Matching runs offline and preserves the endpoint’s original model ID.

Pi, DeepSeek and OpenCode support Off and six thinking levels. Choose **Add level** to pick an available level, then edit its display name and API value independently. For example, you can label High as “Deep thinking” in the picker and send `deep` to the endpoint. Leave the name blank to use the default label. Blank limits keep the agent’s defaults. Veil saves these settings locally without testing the endpoint. Choose only capabilities the model supports.

Model options, permissions and tools vary by CLI. For offline tests, start a development host with `--replay-agents 1` to enable Replay.

**Full access** skips Veil’s built-in command guardrails. Recursive deletion, force pushes, and hard resets may run without confirmation. Explicit global and project rules still apply, and Codex managed network requests still require approval.

</details>

## What runs on your Mac

The [Mac app](./Apps/VeilMac) and [command line](./Apps/VeilCLI) connect to the same local service, [`veild`](./Apps/VeilHost), over a Unix socket. It stores conversation history and task state in SQLite. Veil starts the host automatically when you open the app. Enable **Start at Login** to keep agents running after you quit the app.

Veil launches provider CLIs directly. Those tools can send prompts, code and tool output to their providers under your account settings. Each thread’s [browser](https://github.com/veildawn/veil-browser) has its own session, separate from your everyday browser.

Veil downloads its signed Chromium component from GitHub on first use. You can install it ahead of time in **Settings → Browser** or with `veil browser install`. Use `veil browser status` to check the download and `veil browser remove` to remove the component while keeping your profiles.

To preview static HTML in the workspace, the agent can call `veil_browser_preview(path="Prototypes/index.html?variant=A")`. Veil picks a free loopback port and waits for the server to be ready before opening a temporary tab. Call the tool again after editing to refresh. For existing URLs, use `veil_browser_open(url=...)`.

Previews support relative links to scripts, styles, images, fonts and other web assets in the HTML file’s directory and its subdirectories. Files are limited to 16 MiB each. Hidden files and symbolic links are excluded. Veil stops the server when the browser task or turn ends, including on interruption or failure. The temporary URL expires even if you keep the tab.

For Vite and Next.js, use `veil_browser_dev_server(framework="vite", directory="apps/web", route="/dashboard")` or set `framework="next"`. The directory defaults to the workspace root and the route defaults to `/`. Veil runs the installed framework CLI with Node.js under the thread’s command approval rules. This runs project code and can create build caches. Install dependencies first. Custom package scripts and their flags are skipped.

Veil waits for the server process or its child to listen on the assigned loopback port before opening a temporary tab. Additional routes in the same project reuse that server during the turn. Browser finish or turn end stops the managed process group. To visit a server you already started, pass its URL to `veil_browser_open`.

Installed browsers check for updates daily while idle. In **Settings → Browser**, you can turn automatic updates off, check now, update, restore the previous compatible version or remove old versions. The equivalent commands are `veil browser auto-off`, `auto-on`, `check`, `update`, `rollback` and `cleanup`, each under `veil browser`. Veil uses a signed [browser release](https://github.com/veildawn/veil-browser/releases) and tries a matching patch first. If the patch fails or the bundled patch tool is unavailable, it downloads the full ZIP. Rollback keeps your profiles and pauses automatic installation of that version. Cleanup removes the rollback copy.

## Phone access

Open **Settings → Host → Phone Access** and show the pairing code. Newly approved devices can read all current and future conversations. Pair again to expand an older single-conversation grant. Scan or paste the code in Veil Mobile. Both devices select the connection automatically. Compare the device fingerprint before approving on the Mac. On your phone, Recent appears above Projects. Expand a project to move its conversations out of Recent. Search project names or conversation titles, or filter for running conversations and those needing attention. Open a conversation for live VP updates. Tap the model below the message field for usage limits. With send access to all conversations, you can switch agents and models in direct conversations while keeping the existing permission mode. Select a supplier, account and model. Accounts show their plan when available. Matching account names include a short ID. Only supported reasoning levels appear. Switching models keeps a compatible level or uses the new default. Your choice syncs to the Mac unless you turn on **Next message only**.

New phones default to **All features**, including sending messages, assigning tasks, answering questions and approving agent actions. Update both apps to handle requests on the phone. After pairing, go to **Phone Access → Paired devices** to select **Read only**, restore **All features** or revoke access. Changes take effect on reconnect without scanning a new code. Existing read-only devices stay read-only. Devices that could send messages gain all actions. Older single-conversation pairings keep their original scope.

Update the Mac host and the iOS native app together. An approval can preview edits supplied by the agent. Tap a file in the conversation or under **Changes** to inspect it. The Mac can also show the net change between saved turn checkpoints for that file. If no preview is available, review the change on the Mac.

Both levels include conversations, recorded file changes, full commands, terminal output, thumbnails, original images and media linked in replies. These may contain private information. Pair only trusted devices. Phones with send access can also attach files, start conversations in existing projects, pin, rename and archive conversations, and grant agents full access to this Mac.

The Mac resolves relative links in the conversation’s workspace. Only files inside the workspace or temporary directories are eligible. The file must have been created by the time it was referenced. Edits in place are visible on the phone. Original files may include private metadata.

Direct connections need no setup. To add a self-hosted relay, paste its one-time registration code under **Relay service**, check the detected HTTPS address and save. The host clears the code from Keychain after registration.

When Veil or its background host starts, it reconnects to the saved relay and serves paired phones with their existing permissions. **Stop Phone Access** pauses access until you reconnect manually or restart the app or host. Only showing the QR code opens pairing. A single invitation supports both routes when available. If the relay cannot issue a ticket, the Mac can still offer a direct-only code when it has local addresses. Pair again after recovery to add relay access. Stop phone access before changing relays.

For a Debug build with phone access, run `make app VEIL_LINK_EXECUTABLE=/absolute/path/to/veil-link` with a trusted, compatible executable from the Veil relay project. The default build omits this component. Pairing requires a reachable network path.

## Build from source

Use Xcode with Swift 6 and Homebrew. From the repository root, run these commands to build the Swift targets, run tests and assemble the Mac app.

```sh
brew install xcodegen protobuf
make build
make test
make check
make app
```

`make app` generates the Xcode project and builds the app without Chromium. Open the debug build with `open .build/xcode/Build/Products/Debug/Veil.app`.

**Veil Debug** uses its own app and host identifiers, login item, preferences, Keychain services and `veil-debug://` links. It stores data in `~/Library/Application Support/Veil Debug` and workspaces in `~/.veil-debug`. The global shortcut defaults to off. Release data stays in place. Configure accounts and grant permissions separately in Debug. To connect the CLI to a running Debug host, use `VEIL_SOCKET="$HOME/Library/Application Support/Veil Debug/run/veild.sock" .build/debug/veil status`.

`make project` and `make app` look for a local Apple Development certificate for the installed release’s team, or the only available team when there is no installed release. Set `VEIL_TEAM_ID` to select a team explicitly. Use the same signing identity across rebuilds so macOS can recognize the app. Without a matching certificate the default build uses an ad-hoc signature and may require new permissions. An explicitly selected team requires a matching certificate.

To preview a window with temporary data, run `Scripts/preview-window.sh newThread 1180x800 light` after building. Substitute a route such as `home` or `newTask`, a window size in points and `light` or `dark`. The script starts an isolated host, prints the path to a PNG of the app's own content and closes both processes. It requires a graphical session but no Screen Recording permission.

For screenshot diagnostics, agents can use `veil_device_mac_capture_status` in the **Devices and displays** tool group. It checks the active display count and the host's Screen Recording permission separately without capturing pixels or asking for permission.

Update model facts in [ai-model-registry](https://github.com/veildawn/ai-model-registry). Run `make update-model-presets` to fetch a signed snapshot from its `main` branch, then review the [generated changes](./Packages/VeilHostKit/Sources/VeilProviders/Generated/ModelRegistry.swift) and run `swift test --filter CustomModelPresetTests`. To compare the local snapshot with the same upstream commit, run `python3 Scripts/model-presets.py --check`. Both update and comparison verify the signature before using the data. Regular builds use the checked-in snapshot.

Run `make browser` to fetch the pinned component for integration tests. For local browser development, set `VEIL_BROWSER_APP` to the built app path when running `make run-host`.

Browser tests check the actual screen scale, including the 1× fallback. For a strict Retina run, connect a 2× display and run `VEIL_REQUIRE_RETINA=1 swift test --no-parallel --filter BrowserEndToEndTests` after fetching the component.

Before running `Scripts/prepare-release.sh`, save the Chinese and English release notes in the GitHub Release draft for `vX.Y.Z` following [AGENTS.md](./AGENTS.md). Both signed feeds include these highlights for the update window. If you change the notes, rerun the script before publishing.

For the main app, `Scripts/prepare-release.sh` processes both architectures in parallel, checks older DMGs against their published digests, and applies and verifies each Sparkle patch. It assembles the release only after both architectures pass. Each release includes full DMGs so users without a matching patch can update directly.

`VEIL_DELTA_COUNT` sets how many earlier releases to consider per architecture. The default, `auto`, selects the two most recent earlier stable releases, or just the latest one if both shipped in the past 24 hours. You can set a value from `0` to `4`. Agents preparing a release should honor an explicit setting. Otherwise, choose `0` for an urgent full-only release, `1` for rapid iterations, `2` for routine releases, or `3` or `4` for broader coverage.

<details>
<summary><strong>Run an isolated development host</strong></summary>

After `make build`, run `make run-host` in one terminal. It uses `/tmp/veil-dev` for data and `/tmp/veil-dev.sock` for the socket. In a second terminal at the repository root, run:

```sh
eval "$(make cli-dev)"
.build/debug/veil status
.build/debug/veil agents list --refresh
```

Client code lives in [VeilKit](./Packages/VeilKit) and host services in [VeilHostKit](./Packages/VeilHostKit). After editing the [protocol definitions](./Proto), run `make proto` and `make check`.

</details>

<details>
<summary><strong>Package a release</strong></summary>

Run [package-dmg.sh](./Scripts/package-dmg.sh) once per architecture, passing `arm64` or `x86_64` and the version without a leading `v`. Build sequentially because both targets share a staging directory. On a clean checkout, the script creates an empty Debug signing configuration so you can package a release without first building the Debug app.

The app build scans `veild` for Swift compatibility libraries and embeds them in `Contents/Frameworks`. Packaging and release checks verify that bundled dependencies for both `Veil` and `veild` support the target architecture.

CI produces ad-hoc builds. For distribution, set `VEIL_TEAM_ID` and run [distribute.sh](./Scripts/distribute.sh) with the same arguments on a Mac with Developer ID access. Once both apps are notarized, run [prepare-release.sh](./Scripts/prepare-release.sh) with the version. Upload all generated assets before publishing the release. Forks need their own Sparkle key pair, `SUPublicEDKey` and `GITHUB_REPOSITORY`.

For phone access in a release, set `VEIL_LINK_EXECUTABLE` to the absolute path of a trusted `veil-link` build for the target architecture when running `Scripts/distribute.sh`. The helper is included before signing and notarization.

</details>
