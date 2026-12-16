# Veil 浏览器组件设计

目标是让从未打开浏览器的用户无需下载 Chromium。首次明确打开网页时，Veil 下载对应架构的独立 `veil-browser.app`，在原线程继续打开页面。安装后可离线启动内核。聊天、终端、设置和 Host 启动都不依赖 GitHub 可用性。

## 体积与取舍

本机用 Release 产物的临时副本，排除浏览器主程序、CEF、五个 Helper、版本文件及两份许可证，按现有 HFS+ / UDZO 参数重新制作 DMG。对照为本地 0.1.3 发布包。临时副本仅用于估算压缩体积，未重新签名、未验证启动。

| 架构 | 现有 DMG | 模拟精简 DMG | 现有应用 → 模拟精简应用 |
| --- | ---: | ---: | ---: |
| arm64 | 181 MiB | 36.1 MiB | 448 → 120 MiB |
| x86_64 | 196 MiB | 38.5 MiB | 465 → 123 MiB |

预计主包缩小约 80%。首次使用增加一次大文件下载，实际大小以最终公证 ZIP 为准。重度浏览器用户的总下载量可能增加。设置中提供提前安装，后续升级复用相同版本。

## 仓库与发布契约

公开仓库 [veildawn/veil-browser](https://github.com/veildawn/veil-browser) 维护 CEF 进程、CMake、资源、构建脚本和许可证。主仓库保留 Swift 控制层、页面和权限策略、用户数据、安装器及精确版本锁。沿用 stdin/stdout 管道，不增加常驻服务或调试端口。

1. 独立仓库按架构构建，继续固定 CEF 来源和 SHA-256。给组件单独编号，例如 `v1.0.0`。即使 CEF 不变，只改 Helper 也发新版本。将组件版本、构建号写入 Info.plist，保留 `veil-kernel-version` 表示 CEF 版本。
2. CI 对普通 PR 只做构建和测试。首版沿用维护者受控 Mac 上的 Xcode 云签名流程，单独创建浏览器 archive，适配 Bundle ID、版本与嵌套代码权限。验证 Framework、各 Helper 和外层包的签名，保留 renderer 所需权限及 CEF 沙箱。独立完成 Developer ID 签名、公证、装订和 Gatekeeper 检查。现有本地 ad-hoc 包仅供开发。
3. 用 ditto 保留 bundle 结构打包。草稿 Release 上传 `veil-browser-1.0.0-macos-arm64.zip`、`veil-browser-1.0.0-macos-x86_64.zip`、`SHA256SUMS` 和机器可读的版本清单。对装订后最终 ZIP 计算摘要和字节数。附 CEF/Chromium 版本、源码提交、协议版本及变更说明。开启 [GitHub 不可变发布](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases)，两端验证通过后发布。保留旧版资产。
4. 主仓库通过 PR 导入清单，生成随 `veild` 编译的 Swift 常量，覆盖独立 Host 和 App 内 Host。锁定仓库、tag、文件名、架构、压缩及解压大小上限、SHA-256、最低系统、组件版本、CEF 版本和管道协议版本。允许的开发团队与 Bundle ID 由主仓库独立维护。CI 检查生成结果以及两个公网资产的实际摘要。
5. 初次安装使用主程序自带的已审阅清单。已安装后从固定仓库的 `releases/latest/download/browser-update.json` 请求至多 64 KiB 的清单，使用编译时内置的 Ed25519 公钥验签。下载地址由固定仓库、版本和架构构造。验证有效期、最低系统、协议、组件版本、CEF 版本和本地已知最高版本，拒绝同版本不同摘要。已安装版本可在离线或清单过期后继续使用。

默认在 Host 启动 30 秒后检查是否需要更新，之后每半小时判断一次。仅当组件已安装、启用自动更新、空闲且距离上次成功检查至少一天时查询。可通过设置或 `veil browser auto-off` 关闭。手动 `check` 仅检查，`update` 重新检查再安装。

按当前组件版本选择补丁。校验长度与摘要后，用随主应用签名的 BinaryDelta 在临时目录重建。缺少工具、没有匹配补丁或补丁校验与应用失败时改用完整 ZIP。验签并核对 CDHash，再用一次性配置目录执行握手。仅在内核空闲时切换，保存当前和上一兼容版本的签名记录。首个真实会话启动失败可自动回滚。手动 `rollback` 同样只允许回到相同 CEF 主版本，回滚后跳过该次自动升级，仍可手动重试。`cleanup` 移除旧版本，用户资料保持不变。

## 首次使用

| 入口 | 未安装时的行为 |
| --- | --- |
| 启动、线程恢复、面板刷新、surface.list、surface.prewarm、doctor、MCP 工具枚举 | 只读本地状态。预热仅在已就绪时执行。恢复的旧页显示点击加载 |
| 用户新建标签、明确打开链接 | 自动开始下载，原位置展示大小、进度、取消和重试。安装成功后继续原请求一次 |
| 设置 → 浏览器 | 展示版本、体积、安装、重试和移除组件。保留原有浏览数据清理入口 |
| Agent 首次请求打开页面 | 通过原有工具授权后，若未安装则提示用户确认下载及大小。确认前不联网，拒绝或无交互环境返回可操作的错误 |
| CLI | 提供显式 status/install/remove 子命令，支持脚本预装。无交互调用缺组件时提示安装命令 |

Mac 端通过 VeilKit 调用 Host。`surface.component` 接受 status、install、cancel、remove 四种操作。install 返回当前调用方的 waiter ID，前台按需轮询状态和字节进度，结束后停止。cancel 只取消对应调用方的等待。保留 `kernelAvailable` 的就绪语义。普通 surface.open 不隐式下载，避免恢复和自动操作触发流量。等待期间只在调用方内存保存原请求，关闭标签、切换失效线程或权限变化时取消续开，重试前重新校验权限。用户可见文案放入 String Catalog。

现有 `BrowserPanel.swift` 在 refresh 时发预热，不能把下载放在通用启动函数。修改 `MCPServer.swift` 的工具枚举条件，区分“支持安装”和“已经就绪”，保留 reportOnly、answer 和禁用组限制。允许安装时提前暴露可用的浏览器工具，避免客户端缓存空列表。首次调用经普通浏览器授权后单独确认组件下载，批准后返回安装状态及重试指引，避免长时间占用 MCP 调用或自动重复有副作用的操作。

## 安装与启动

- 在 VeilHostServices 增加 Host 级安装 actor。Host.swift 始终为支持的平台构造目标配置，解决当前路径缺失就返回 nil 的问题。VeilSurfaces 负责启动与管道通信。VeilEngine 保留既有状态决策。安装进度不进入线程历史。
- 路径采用 `<dataDirectory>/components/browser/<version>/<arch>/veil-browser.app`，开发数据目录自然隔离。只解析受信清单指定的路径，禁止扫描并挑选最高版本。保留显式开发参数 `--browser`，与自动下载互斥。未受管的旧目录忽略。安装目录不允许作为附件或工具输出暴露。
- 状态依次为未安装、下载中、校验中、安装中、就绪，另有失败和不支持。就绪表示本地包已经验证，进程存活单独记录。并发请求共用一个任务，各自持有等待标识，最后一个等待者取消再终止下载。Host 退出时取消并清理，下次安装清扫残留临时目录。
- URLSession 流式写入同卷私有临时目录。仅允许 HTTPS 和经实测的 GitHub 发布资产跳转域，限制跳转次数、超时及实际写入量。预检磁盘空间。只对网络瞬断和临时服务错误有限重试。日志不记录签名跳转 URL 或待打开网页。
- 发布审查需排除绝对路径、越界路径和外链，允许 CEF 框架内部合法链接。安装时先检查长度和 SHA-256，再解压并取出预期顶层 app。校验架构、版本、Apple 信任链、Developer ID 团队、`com.veildawn.veil.browser`、嵌套代码完整性和系统执行策略。保留隔离属性。失败关闭启动路径并报告具体阶段。
- 校验通过后同卷原子移入目标目录。每次新进程启动前重新验证，状态轮询读取缓存，替换 `Kernel.swift` 仅检查可执行位的判断。在现有 ready 事件增加组件版本和 protocolMajor，Swift 端超时或不匹配立即终止，握手成功后才下发页面命令。握手不替代执行前验签。
- 组件、`browser-profiles`、用户下载、录制和日志分开管理。运行中不覆盖或删除，移除前要求关闭页面并停止内核。清理组件不清理用户数据，未安装时仍能删除浏览记录和配置。升级 CEF 前需要用合成资料测试 profile 迁移，避免不兼容的旧内核写入已升级的数据。回退程序和恢复用户数据分开处理。

## 更新组件

1. 在独立仓库修改 VERSION 并提交。按其 README 构建、签名并公证两个架构，准备历史 ZIP，执行 `python3 Scripts/prepare-release.py --previous .build/updates/1.0.0.json`，最多可提供四份旧清单。核对 ZIP 的文件结构、许可文件、协议握手与提交，将 SHA256SUMS 及其列出的全部资产上传到同一份草稿，比较远端摘要后发布。
2. 在本仓库执行 `python3 Scripts/browser-release.py --pin ../veil-browser/dist/manifest.json`。检查 `Scripts/browser-release.json` 和 `Packages/VeilHostKit/Sources/VeilHostServices/BrowserRelease.swift` 的差异。两者一起提交，`make check` 校验生成结果。不要从未审阅的清单生成锁。
3. `make browser` 获取当前架构的已发布组件，运行 `swift test --filter 'BrowserToolTests|BrowserEndToEndTests'`。使用 `VEIL_TEST_BROWSER_RELEASE=1 swift test --filter BrowserReleaseIntegrationTests` 另行验证新数据目录中的真实下载、启动、重启和卸载。联调未发布组件可显式设置 `VEIL_BROWSER_APP` 后执行 `make run-host`。
4. 用 `VEIL_TEST_BROWSER_UPDATES="$PWD/../veil-browser/dist" swift test --filter BrowserUpdateTests` 验证从 1.0.0 应用补丁、回滚与损坏补丁回退。
5. 主应用的 `make app` 和 `Scripts/package-dmg.sh` 独立构建，打包脚本拒绝残留的内核。发布主应用前在原生双架构机器核对首次在线、后续离线、视频和输入，并验证从旧内置版通过 Sparkle 全量和增量升级。

## 限制

- 运行时先校验锁定的 ZIP 大小和 SHA-256，再使用系统 ditto 解压。安全边界依赖发布前对归档的审查。解压大小用于空间预检，没有独立的解压配额。运行时校验签名和架构，公证装订及 Gatekeeper 检查放在发版和集成验证中。
- 下载重试从头开始。退出时取消任务，下次安装清理遗留暂存目录。移除会删除当前架构的受管组件，保留用户资料。回滚不还原配置文件内容。
- Agent 已批准的下载由 Host 在后台完成，页面请求需要重试。设置可以查看安装状态。不会在批准下载时额外授予网页操作权限。
