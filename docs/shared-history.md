# 双端收件、家用网关历史和 APNs

## 先验收手机收件

升级 iPhone 和 Watch 到同一预览版。在手机的对应鱼对话填入和手表相同的网关、令牌和模型。两端前台约每 25 秒拉取一次，下拉也能立即刷新 iPhone。暂时不改网关也可读取已启用的旧 `/v1/inbox`；这只同步主动消息，不是完整历史。同一个网关和模型在列表中重复配置时，只有第一条对话连接共享历史，以免同一消息出现在多个窗口。

## 打开完整历史

在网关配置中增加 `history`。示例（填写真实的已配置设备 ID，而不是令牌文本；每个会话生成一次 UUID 并保留）：

```json
{
  "history": [
    { "id": "89c5ac90-9cc0-4b44-8c25-2a047b9c3f8f", "model": "su", "deviceIds": ["my-fishwatch"] },
    { "id": "bc23fe2b-23a5-4d65-9203-0c292c500cb4", "model": "ake", "deviceIds": ["my-fishwatch"] }
  ]
}
```

在现有配置合并字段，不要覆盖 `token`、`routes`、`proactive`。每组 `deviceIds` 仅允许属于这个对话的设备；使用同一个手机同步给手表的设备令牌时，只需一项。若两个设备的令牌不同，两者必须都显式加入这条历史；要让两者都收到**新的**主动消息，它们也要在该鱼的主动消息读者里。升级前先备份网关目录和 `dataDir`，停止同一数据目录的旧网关后，再启动新版。不要把内部写入端口 18101 暴露到公网。

双端从网关 `/v1/history` 增量拉取，消息、主动消息和回复共用稳定 ID。网关重启后保留数据。旧主动收件箱的记录以原消息 ID 保留，不会批量触发推送，也不会自动扩大发给原本无权收到的设备。旧普通聊天继续留在原设备，不自动导入来源不清的旧日志；不会导入 QQ 或飞书。打开共享后的新消息才会在双端历史中出现。新文件 `shared-history.json` 是长期历史，备份它，不要放进 Git。该预览版使用单进程网关和本地文件，不支持两个网关进程同时写一个目录。

## 再接后台提醒

Apple 开发者账号需要为目标 App ID 和签名配置启用 Push Notifications：iPhone `com.mysk.fishwatch`；如需手表独立接收，也启用 `com.mysk.fishwatch.watchkitapp`。TestFlight 工作流的 `enable_push` 选项要求两个签名包都具备生产推送权限；缺权限时不要启用，普通历史测试包仍可构建。TestFlight 对应 `production`。详见 [Apple 的 watchOS 通知文档](https://developer.apple.com/documentation/watchos-apps/enabling-and-receiving-notifications) 与 [APNs 发送说明](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)。

在网关机器上设 `FISHWATCH_APNS_KEY_FILE`（有权限的 APNs .p8 的本机路径）、`FISHWATCH_APNS_KEY_ID`、`FISHWATCH_APNS_TEAM_ID`，再把 `"apns":{"environment":"production","platforms":["ios"]}` 合入网关配置。不要使用 TestFlight 上传用的 ASC .p8，不要把 Key 发到聊天或提交到 Git。先用 iPhone 接系统通知，实测配对手表的系统转发。若要单独走手表蜂窝或 Wi-Fi，可在有签名权限后将 `platforms` 加入 `watchos`，在手表内另行打开通知，再检查两端重复提醒。点击鱼信列表的铃铛，授予通知权限；通知默认只显示「收到一条新消息」，点击后通过已核对的会话 ID 打开对应对话。震动由系统通知和手表的触感设置决定，不额外强制震动。

## 真机验收

1. 先把两端 App 打开，让授权设备收到同一条主动测试消息，另一个鱼的对话不应出现这条消息。
2. 在手表发一条，再在手机发一条；两端应各显示一份发送文本和回复。退出重开或短时断网后重新打开，增量补拉不应重复。
3. 配好 APNs 后，锁定手机、戴上手表并离开鱼信；让测试实例主动发一条。检查系统提醒、触感和点击后的会话。分别检查已配对和独立手表的状态。APNs 只是提醒；没弹出时历史仍可拉取。
