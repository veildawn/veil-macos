"""Emit synthetic [request, title, response, outcome] examples as JSON lines."""

import json
import random

random.seed(38)
names = [
    "deepseek",
    "DeepSeek",
    "DEEPSEEK",
    "deepseek",
    "DeepSeek-R1",
    "deepseek-v3",
    "Qwen3.5",
    "Moonshot",
    "OpenAI",
    "MiniMax",
    "Claude",
    "Gemini",
    "ChatGPT",
    "CodePilot",
    "QuickSearch",
    "SwiftData",
    "CloudKit",
    "Ollama",
    "llama.cpp",
    "LMStudio",
    "FastAPI",
    "PostgreSQL",
    "Docker",
    "Kubernetes",
    "Redis",
    "macOS",
    "Xcode",
    "GitLab",
]
pairs = [
    (
        "能帮忙看下 {x} 的 API 报错吗",
        "{x} API 报错排查",
        "已定位到 {x} 的令牌已过期，要重新授权。",
        "{x} 令牌已过期，需重新授权。",
    ),
    (
        "给{x}增加一个模型选择入口",
        "添加 {x} 模型选择入口",
        "已实现 {x} 的模型选择入口，单测通过。",
        "已添加 {x} 选择入口，单测通过。",
    ),
    (
        "怎么在本地安装 {x} 啊",
        "本地安装 {x}",
        "已给出 {x} 安装步骤，未执行命令。",
        "已说明 {x} 的安装步骤，未执行命令。",
    ),
    (
        "帮我分析一下{x}跟{y}的价格差异",
        "{x} 与 {y} 价格对比",
        "缺少 {y} 的最新报价，暂时没法比较。",
        "缺少 {y} 最新报价，暂时无法比较。",
    ),
    (
        "让 {x} 支持自动重试，别直接上线",
        "{x} 自动重试",
        "已为 {x} 实现重试机制，尚未部署。",
        "{x} 已支持自动重试，未部署。",
    ),
    (
        "我想把默认模型换成{x}，你来改一下",
        "切换默认模型到 {x}",
        "已把默认模型改成 {x} 并验证成功。",
        "默认模型已切换为 {x}，验证通过。",
    ),
    (
        "{x} 的 token 限制在哪里调",
        "{x} token 限制设置",
        "已指出设置 {x} token 限制的选项，未改配置。",
        "已说明 {x} token 设置位置，配置未改。",
    ),
    (
        "修复{x}的会话记录不同步问题",
        "修复 {x} 会话同步",
        "{x} 的同步已修好，但回归测试因为网络中断没跑完。",
        "{x} 同步已修复，网络中断导致回归测试未完成。",
    ),
    (
        "测试 {x} 到 {y} 的迁移可行性",
        "{x} 到 {y} 的迁移评估",
        "已确认 {y} 格式不兼容，没有迁移任何数据。",
        "{y} 格式不兼容，未迁移数据。",
    ),
    (
        "帮我把 {x} 放进侧栏里",
        "侧栏添加 {x}",
        "侧栏已显示 {x}，还没验证深色模式。",
        "侧栏已添加 {x}，深色模式未验证。",
    ),
    (
        "这个标题生成器经常把 {x} 翻译错了，优化一下",
        "修正 {x} 名称误译",
        "已补充 {x} 的回归样本，暂未修改模型。",
        "已添加 {x} 回归样本，尚未修改模型。",
    ),
    (
        "能不能查查 {x} 最近有哪些更新？",
        "{x} 近期更新",
        "已整理 {x} 的改动，其中修复了登录问题。",
        "已整理 {x} 更新，包含登录修复。",
    ),
    (
        "检查{x}是不是可以替代{y}",
        "{x} 替代 {y} 的可行性",
        "{x} 目前不兼容 {y} 的插件接口，建议暂缓切换。",
        "{x} 与 {y} 插件接口不兼容，建议暂缓切换。",
    ),
    (
        "为啥 {x} 会卡死，有什么解决办法",
        "排查 {x} 卡死问题",
        "没有复现 {x} 卡死，需要提供运行日志。",
        "暂未复现 {x} 卡死，需提供运行日志。",
    ),
    (
        "Enable {x} for new projects",
        "Enable {x} for new projects",
        "Enabled {x} by default. All checks passed.",
        "Enabled {x} by default. All checks passed.",
    ),
    (
        "Can you debug the {x} timeout?",
        "Debug {x} timeout",
        "Traced the {x} timeout to DNS. No changes made.",
        "Traced the {x} timeout to DNS. No changes made.",
    ),
    (
        "Compare {x} with {y} for our app",
        "Compare {x} and {y}",
        "Both {x} and {y} work. Pricing is still unknown.",
        "Both work. Pricing remains unknown.",
    ),
]
plain = [
    ("能否把行距改小一点", "缩小行距", "行距从 18 调整为 16。", "已将行距从 18 调整为 16。"),
    ("跑完测试就发版", "测试与发布", "测试通过，但缺少签名证书，暂未发布。", "测试通过，缺少签名证书，尚未发布。"),
    (
        "点击返回时丢失选中状态，修一下",
        "修复返回时选中状态丢失",
        "已保留选中状态，测试通过。",
        "已修复选中状态丢失，测试通过。",
    ),
    ("修复构建错误了吗", "构建错误排查", "未能重现，需要完整的错误日志。", "尚未复现，需要完整错误日志。"),
    ("帮我翻译菜单", "翻译菜单", "完成了日文翻译，韩文还没做。", "已完成日文翻译，韩文待处理。"),
    ("怎么一直闪退", "排查闪退", "排查发现旧缓存损坏，清理后正常启动。", "旧缓存已清理，应用恢复正常启动。"),
    ("导出表格到文件", "导出表格", "当前没有文件写入权限，未导出。", "缺少写入权限，未导出表格。"),
    (
        "把首页改成列表",
        "首页切换为列表",
        "首页已改为列表，自动化测试仍在运行。",
        "首页已改为列表，自动化测试仍在运行。",
    ),
    (
        "Check the staging server",
        "Check staging server",
        "Staging is down. Investigating DNS.",
        "Staging is down. DNS investigation is ongoing.",
    ),
    (
        "Update the onboarding copy",
        "Update onboarding copy",
        "Copy updated. Waiting on review.",
        "Copy updated. Review is pending.",
    ),
]
rows = plain * 3
for i, pair in enumerate(pairs):
    for x in random.sample(names[4:], 8) + random.sample(names[:4], 2):
        y = random.choice([n for n in names if n.lower() != x.lower()])
        rows.append([s.format(x=x, y=y) for s in pair])
for row in rows:
    print(json.dumps(row, ensure_ascii=False))
for x, bad in [
    ("DeepL", "深度L"),
    ("SwiftUI", "迅速UI"),
    ("QuickSearch", "快速Search"),
    ("FastAPI", "快速API"),
    ("OpenRouter", "开放Router"),
    ("CloudKit", "云Kit"),
    ("Moonshot", "月亮shot"),
    ("GitHub", "Git中心"),
    ("QuickTime", "快速时间"),
    ("DeepMind", "深度Mind"),
]:
    for q in [
        f"不要把 {x} 翻成 {bad}",
        f"修下标题，老是把{x}写成{bad}",
        f"为什么每次 {x} 都变成 {bad} 了",
        f"改进小模型，它有时把 {x} 错写为 {bad}",
        f"在中英文切换时保留 {x} 原名",
    ]:
        print(
            json.dumps(
                [
                    q,
                    f"保留 {x} 原名",
                    f"已修改提示词，要求保留 {x} 名称。效果待验证。",
                    f"已调整提示词保留 {x}，效果待验证。",
                ],
                ensure_ascii=False,
            )
        )
for feature in ["搜索", "排序", "消息", "文件", "账号", "页面", "通知", "订单", "项目", "下载"]:
    for q, t, r in [
        ("修复{}页显示异常的问题", "修复{}页显示异常", "已修复显示问题，测试通过。"),
        ("{}能不能支持快捷键", "{}快捷键支持", "已添加快捷键，尚未验证。"),
        ("排查一下{}列表为什么不刷新", "排查{}列表刷新异常", "已定位到缓存失效，暂未修复。"),
        ("{}模块的单元测试跑了吗", "{}模块单元测试", "测试因环境缺少依赖未运行。"),
        ("帮我优化一下{}的性能", "优化{}性能", "已完成优化，性能测试仍在进行。"),
    ]:
        print(json.dumps([q.format(feature), t.format(feature), r, r], ensure_ascii=False))
for name in [
    "FastAPI",
    "Docker",
    "ServiceDesk",
    "GitLab",
    "Xcode",
    "HelpDesk",
    "DataStore",
    "Zapier",
    "Runner",
    "Chrome",
]:
    for q, t, r in [
        (
            "Fix the {} parser failure",
            "Fix {} parser failure",
            "Parser fixed. Release blocked by missing approval.",
        ),
        (
            "Investigate {} performance",
            "Investigate {} performance",
            "A memory leak was identified. No changes were made.",
        ),
        ("Upgrade {} for the team", "Upgrade {} for the team", "Upgrade failed because the service was offline."),
        ("Test the new {} features", "Test new {} features", "Local tests passed. Staging tests have not run."),
        ("Document the {} setup", "Document {} setup", "Updated the instructions. Review is pending."),
    ]:
        print(json.dumps([q.format(name), t.format(name), r, r]))
