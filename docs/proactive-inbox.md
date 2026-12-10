# FishWatch 主动文字收件箱（评审版）

目的引擎还是决定何时、说什么，静默就不发送。启用后，只有原本发给主人的目的回合改发 FishWatch：`目的引擎 → fishwatch-outbound → 本机网关收件箱 → Watch`。没有新增定时唤醒，不复制 QQ 聊天，不接管白名单朋友、群聊、飞书或售后实例 `.dsh-lead`。失败或回执不明时重试同一个事件 ID，不转发到 QQ。启用此载体时停掉基于 QQ 活跃度的主动追问；不把手表回复当作 QQ 回执。

## 三处组件

1. Aurabot：将插件安装在测试副本的 `plugins-data/aurabot/modules/fishwatch-outbound/`。给该 DSH **进程**提供 `FISHWATCH_WRITER_TOKEN`；两条鱼使用不同的随机令牌。让目的引擎保持开启，开插件的「我的主动搭话只发到 FishWatch」（`ext["fishwatch-outbound"].purposeToWatch`）。默认不开，旧行为不变。
2. 网关：原隧道仍只转发到 `127.0.0.1:18100`。收件写入是独立的 `127.0.0.1:18101/internal/proactive`，**不要公开或接进隧道**。配置里为每条鱼绑定独立写入令牌的 SHA-256 和获准拉取的设备 ID。客户端用原网关设备令牌读 `GET /v1/inbox?model=su&after=0`；旧的普通聊天和 `/messages` 不改。
3. 手表：前台自动补拉，空闲约每 25 秒检查一次，重新打开会继续补。每个网关、每条鱼把收件箱绑定到列表中第一个对应会话。主动文本也进入本鱼的 WatchAPI 最近对话，接话时能看到刚发的话。此版**没有 APNs**，不开着 App 时不会弹通知；iPhone 端收件和语音、图片也都不在本版范围。

可将下面的可选配置合并到现有网关配置**副本**，不要覆盖原来的 `routes` 或 `token`。占位值必须替换，只使用测试设备 ID。关闭网关该功能时删掉整个 `proactive`，不要填空数组。

```json
{
  "proactive": [
    { "model": "su", "deviceIds": ["YOUR_TEST_DEVICE_ID"], "writerTokenHash": "REPLACE_WITH_SU_WRITER_SHA256" },
    { "model": "ake", "deviceIds": ["YOUR_TEST_DEVICE_ID"], "writerTokenHash": "REPLACE_WITH_AKE_WRITER_SHA256" }
  ]
}
```

生成上述令牌和散列的方式见 [网关说明](../gateway/README.md)。不要把令牌明文放进仓库、聊天、WatchAPI 的普通入站令牌或 Watch 客户端。两条鱼的明文分别只留在对应测试进程环境中。新收件箱保留每条鱼最近 500 条，落盘在网关数据目录中的 `proactive-inbox.json`。它不自动继承旧聊天，也不向新授权设备补发授权前的消息；如回滚或迁移数据，保留这份文件及游标。

## 生成补丁评审副本

```
node aurabot/prepare-purpose-patch.mjs <Aurabot包目录> <WatchAPI的index.mjs> <一个还不存在的目录>
```

脚本核对本次检查的 3 个源文件指纹，只生成评审副本，不覆盖本机插件、配置或会话。两条鱼分开准备，指纹不符就停止。先在隔离实例里应用生成的 `package/src/` 对应文件和 `modules/`，不要拿产生的文件覆盖同版本号但不同内容的安装，也不要把售后实例加入测试。当前版本不需要改 SnowLuma 和 QQ。

## 验收

- 先用虚拟线路和测试账户，分别替溯、阿壳投递一条合成文字，不要在 App 里先发送。每条文字只出现在对应手表对话。
- 模拟丢回执、手表离线和网关重启，验证不会重复。检查已收文字后接一句，WatchAPI 的最近上下文要包含她自己那句话。
- 隔离真机配对测试后，再讨论在真实账号上打开主动载体。需要抬腕立即收到提醒时，再单独接推送。
