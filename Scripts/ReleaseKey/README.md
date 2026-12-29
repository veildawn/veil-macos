# 在另一台 Mac 恢复 Veil 更新签名密钥

两台 Mac 使用同一 Apple 账户，并在「系统设置 → iCloud → 密码与钥匙串」开启「同步此 Mac」。恢复工具需要 Xcode、XcodeGen 和 Veil 团队的 Apple Development 签名权限。

工具源码位于仓库的 `Scripts/ReleaseKey/`，由 `Scripts/sparkle-key.sh` 在本机 `build/ReleaseKey/` 中构建。构建目录已从 Git 排除。跨 Mac 通过仓库获取工具，通过 iCloud 钥匙串同步密钥。

1. 原发版 Mac 的登录钥匙串中已有 Veil 签名密钥时，在仓库根目录执行 `Scripts/sparkle-key.sh sync`。
2. 新 Mac 拉取代码后，双击 `Scripts/restore-sparkle-key.command`，或执行 `Scripts/sparkle-key.sh restore`。工具会校验工程公钥，并把匹配的密钥从 iCloud 钥匙串恢复到登录钥匙串。首次签名时 macOS 可能提示授权 Sparkle 读取密钥。
3. 在新 Mac 上执行 `Scripts/sparkle-key.sh check` 可再次核对两个条目。原机检查通过无法证明新 Mac 已收到同步条目。

本机 Sparkle 服务为 `https://sparkle-project.org`，账户为 `com.veildawn.veil`。同步工具使用独立的 `com.veildawn.veil.releasekey` 服务，按工程公钥区分同步条目。工具只添加缺少的条目，已有密钥不匹配时停止，不会生成或覆盖密钥。

`Scripts/prepare-release.sh` 在本机缺少该账户时自动尝试恢复。签名工具直接从钥匙串读取私钥，不需要私钥文件或 iCloud 云盘。显式设置 `SPARKLE_PRIVATE_KEY` 时，脚本通过标准输入将密钥传给 Sparkle，跳过钥匙串恢复。
