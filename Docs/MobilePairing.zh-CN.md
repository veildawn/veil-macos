# 手机配对线协议 1

本约定是 Veil Mobile 与 Mac 宿主的配对协议；中继不解析、不验证
配对密钥，不是 HTTP 聊天接口。端点 ID 由 iroh 验证，不接受客户端在
消息中自报的身份。

1. Mac 本地打开一次性配对窗口，明确显示所有现有和新增会话的访问范围，可另行允许发文本。
2. 二维码为 `veilpair1:` 加不带填充的 Base64URL。解码内容是 UTF-8
   JSON，字段为 `version` (1)、`hostID` (64 位小写十六进制)、
   `hostName`、`secret` (32 字节，标准 Base64)、`addresses`（数字
   IP 与 UDP 端口）和可选 `relay`（`url`、可选 `discoveryPort`、
   可选 `credential` 为 `ticket` 或 `sharedToken`、与之对应的
   `token`）。整条码不超过 4096 字节。无中继时必须有直连地址。
3. 手机用同一个长期设备私钥拨号到 `hostID`，ALPN 为 `veil/pair/1`。
   流上各发一条消息，格式是 4 字节无符号大端长度（1–16384），随后为
   UTF-8 JSON。手机发送 `{version, inviteSecret, deviceName}`。
   同一报文不允许替换端点 ID。
4. Mac 恒定时间比较邀请，正确的邀请立刻作废，即使用户随后拒绝也不可重放。
   本地屏幕显示设备名与端点短指纹并等待用户明确批准。只有授权已持久化
   且侧车放行了该端点时才回复 `approved`。
5. 宿主回复 `{version, result, grant?}`；状态为 `approved`、
   `denied`、`expired`、`unsupportedVersion`、`invalid`、
   `unavailable`。`approved` 才含 `grant: {threadID, canSend}`。
   `threadID` 为 `*` 时可访问所有会话，具体会话 ID 仅授权该会话。旧授权需重新配对才能扩大范围。空值无效。一次性密钥和中继票据不保存。
6. 已授权端点使用 `veil/vp/1` 建立一条双向流；帧仍是 4 字节大端长度
   加现有二进制 Protobuf VPFrame。连接身份来自侧车已认证的 Unix
   对端及其传来的头，VP Hello 不是认证。宿主只开放已批准会话范围内的
   查看/文本发送，拒绝终端、工作区、设置、审批及其它本地操作。
7. Mac 移除设备后拒绝新的连接，关闭已有连接，并在每次 VP 请求与流
   更新处拒绝已撤销的授权。手机客户端「忘记」只清除本机配对。

会话列表分页返回 ID 和标题。文本发送仍要求设备具有发送权限且目标会话可接收消息。
尚未验证的宿主版本或中继组合不能以其配置替代实际的配对测试。
