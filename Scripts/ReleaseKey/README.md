# 在另一台 Mac 恢复 Veil 更新签名密钥

两台 Mac 使用同一 Apple 账户，并在「系统设置 → iCloud → 密码与钥匙串」开启「同步此 Mac」。仓库内的脚本需要 Xcode、XcodeGen 和 Veil 团队的 Apple Development 签名权限。请在仓库根目录运行命令。

1. 原发版 Mac 上执行 `Scripts/sparkle-key.sh sync`。工具会先核对本机私钥和 `project.yml` 中的 `SUPublicEDKey`，再向 iCloud 钥匙串添加 Veil 专用条目。
2. 新 Mac 上双击 `Scripts/restore-sparkle-key.command`，或执行 `Scripts/sparkle-key.sh restore`。恢复后自动校验。若未设置 `SPARKLE_PRIVATE_KEY` 且本地私钥文件不存在，`Scripts/prepare-release.sh` 也会尝试恢复。
3. 在新 Mac 上执行 `Scripts/sparkle-key.sh check` 可再次核对。原机检查通过只表示本机存在匹配的可同步条目，无法证明新 Mac 已收到。

私钥恢复到 `~/.config/veil-release/ed25519`，权限为 `0600`，同目录的 `public-key-base64.txt` 记录公钥。已有文件相同就保留，冲突时停止。工具不生成新密钥，不访问 Sparkle 默认条目或 Conflux 访问组。不同公钥使用不同的同步条目，密钥轮换后请用对应版本的工具重新同步。不要把私钥放进仓库、发布包或 iCloud 云盘。
