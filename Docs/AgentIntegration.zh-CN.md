# 智能体接入指南

每种智能体注册一个 `ProviderDriver`。同一种驱动可以有多个账号实例。宿主按实例分配目录、加载凭据和技能、筛选 MCP 服务并跟踪子进程。引擎和界面根据能力声明决定可用操作。

## 新增驱动

| 接入内容 | 统一入口 | 驱动负责的差异 |
| --- | --- | --- |
| 安装、检测与更新 | [ProviderManifest](../Packages/VeilHostKit/Sources/VeilToolchain/Manifest.swift)、`ToolchainDetection` | 可执行文件、搜索路径、版本参数、安装渠道、更新来源和允许的登录命令 |
| 探测和运行 | [ProviderDriver](../Packages/VeilHostKit/Sources/VeilProviders/Driver.swift)、`DriverCLI`、`DriverDescriptor` | 被动探测方式、是否需要会话验证登录、进程复用范围、目录刷新方式 |
| 账号和技能 | [AgentIsolation](../Packages/VeilHostKit/Sources/VeilProviders/AgentIsolation.swift)、`AgentEnvironment`、`AgentLibrary` | 已验证支持隔离的最低版本、配置与凭据路径、技能目录、热加载、API 密钥及云服务参数 |
| 登录 | [SetupFlows](../Packages/VeilHostKit/Sources/VeilHostServices/Setup.swift)、`prepareSetupLaunch` | 终端命令或协议登录、账号类型和区域。宿主处理超时、取消、输出保护及复查 |
| 权限和能力 | [DriverCapabilities](../Packages/VeilHostKit/Sources/VeilProviders/DriverCapabilities.swift) | 原生模式、客户端审批、回退目标、附件、引导、压缩、用量、子智能体、恢复和回滚边界 |
| ACP 会话 | [ACPProfile](../Packages/VeilHostKit/Sources/VeilProviders/ACP.swift)、[ACPExtensions](../Packages/VeilHostKit/Sources/VeilProviders/ACPExtensions.swift) | 启动参数、握手元数据、鉴权方法、模型选项、工具事件、权限选项和用量格式 |
| 安装提示与进度 | [AgentSetupRecipe](../Packages/VeilKit/Sources/VeilProtocol/AgentSetupRecipe.swift)、[进度解析](../Packages/VeilKit/Sources/VeilClientRuntime/AgentSetupRecipe+Progress.swift) | 仅为特殊终端格式声明命令。自动应答还要匹配本地清单、操作和当前步骤 |
| 登录网址 | [LoginDestination](../Packages/VeilKit/Sources/VeilProtocol/LoginDestination.swift) | 声明交互类型、可信域和更窄的自动打开路径。两类链接均要通过凭据与回调地址检查 |
| 自定义与共享模型 | [ModelProviderBinding](../Packages/VeilHostKit/Sources/VeilProviders/ModelProviderBinding.swift)、[AgentLibrary](../Packages/VeilHostKit/Sources/VeilHostServices/AgentLibrary.swift) | 声明可用协议和原生模型映射。共享目录无驱动身份，实例验证使用实际驱动。旧库的字段与密钥引用保持兼容 |
| 历史导入 | [HistoryImporter](../Packages/VeilHostKit/Sources/VeilHostServices/HistoryImport+Readers.swift)、HistorySource | 注册文件读取器或独立存储读取器。默认复用文件身份校验、缓存、去重、配额和排序。可嵌入 HTML 的位置单独声明 |
| 非 ACP 会话 | `ProviderDriver.openSession`、`ProviderSession` | 原生传输和事件翻译。仍使用同一套能力、实例环境、工具与会话生命周期 |

先在本地清单中声明 CLI，再通过 `DriverCLI` 引用。协议兼容版本和支持隔离的最低版本可分别提高。只声明已经验证的能力。运行时还要核对服务端协商结果。权限回退不能把不支持的模式标成可用。

标准 ACP 驱动可参考 [WorkBuddy Code](../Packages/VeilHostKit/Sources/VeilProviders/ACPWorkBuddy.swift)。模型与命令发现、会话创建与恢复、流式事件、权限响应和错误处理均由 ACP 适配器执行。新增协议差异时，在对应的扩展中指定转换规则。默认每个会话独占标准输入输出连接。需要独立服务或复用进程时，通过 [ACPTransport](../Packages/VeilHostKit/Sources/VeilProviders/ACPTransport.swift) 声明创建和关闭方法。扩展通知和任务列表字段只对声明它们的配置生效。所有配置都检查工具来源冲突和安全警告。最后在 `DriverRegistry.builtInDrivers()` 注册，补全名称、介绍、安装提示、图标和发行版本来源。

## 隔离边界

- 登录、探测、模型发现、正式会话和恢复必须使用同一实例的环境。凭据和配置路径由宿主从私有主目录生成。安装与更新沿用用户的包管理环境。
- 被动检测只读取状态。交互式登录需要用户发起。ACP 登录目标须同时出现在清单、驱动声明和 CLI 的握手响应中。登录响应不进入协议跟踪和终端记录。
- API 密钥由钥匙串按实例保存。切换到浏览器登录时，登录进程与验证会话均不带旧密钥。成功后使用浏览器账号，保留已保存的密钥。
- 技能包按项目启用状态及实例排除列表复制到私有目录。MCP 服务和密钥也按作用范围注入。进程复用需考虑实例、环境版本及启动时加载的技能。不要让其他实例沿用同一个后台进程。
- 工作区文件对有权限访问该项目的智能体可见。WorkBuddy Code 2.192.0 即使指定 `--setting-sources user` 也会读取项目的 `.codebuddy/models.json`。不要把私有密钥写进共享项目文件。需要不同项目配置时，使用独立工作目录。
- WorkBuddy Code 通过 `--append-system-prompt` 接收会话指令，首条消息中的 `/context` 等命令可以直接执行。拥有进程查看权限的本机用户可能看到启动参数。普通消息、附件和问题答案通过 ACP 发送。

## 验证

运行 `make check`、`make test` 和 `make app`。资源紧张时可用 `make build` 和 `Scripts/test-ci.sh` 串行执行测试。回归测试覆盖清单与驱动一致性、安装、登录切换、两个实例的凭据与技能、MCP 服务筛选及协议事件。

已安装 `codebuddy` 时，可额外运行官方 CLI 集成测试。测试使用临时主目录、模拟凭据和本机回环地址上的模型及 MCP 服务，验证未登录状态、技能、模型和推理强度切换、权限、流式回复、引导及跨进程恢复。真实浏览器授权需由账号持有人完成。

工具测试会在临时项目中编辑样例文件，执行退出码为 7 的命令，并检查提问与跳过、任务进度、用量、限流重试和压缩。宿主测试还会通过客户端回滚会话和 Git 文件，检查重新发送时的系统指令，以及自定义模型密钥失效时的错误提示。

```sh
VEIL_TEST_WORKBUDDY_CLI="$(command -v codebuddy)" swift test --filter WorkBuddy
```

TRAE CLI 0.226.0 起可通过原生 `app-server` 接入。与 Codex 共用协议和会话处理，分别管理进程、账号、模型路由和额度。下列测试在临时主目录中启动本机 Responses 与 MCP 服务，验证未登录探测、技能发现、模型切换、回滚、跨进程续聊和用量。测试无需真实账号。个人和企业账号授权、在线模型目录及订阅额度需另行验证。

```sh
VEIL_TEST_TRAE_CLI="$(command -v traecli)" swift test --filter TraeTests
```
