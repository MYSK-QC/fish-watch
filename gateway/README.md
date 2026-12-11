# FishWatch 网关

建议使用 Node.js 22 或 26。图片功能使用 `sharp`；部署前在 `gateway/` 运行 `npm install`。进入 `gateway/` 后复制 `config.example.json` 为 `config.json`。为每台设备生成独立令牌。

```sh
node --input-type=module -e "import {randomBytes,createHash} from 'node:crypto'; const token=randomBytes(32).toString('base64url'); console.log(JSON.stringify({token,tokenHash:createHash('sha256').update(token).digest('hex')},null,2));"
```

把 `tokenHash` 放进配置的 `token` 数组，并为每项填写唯一的 `id`。把明文 `token` 配到设备端。配置文件还包含各条线路的 `internalToken`，应保存在运行网关的机器上。

每条线路的 `id` 对应客户端请求的 `model`。配置中的端口必须是本机上游端口。

| `protocol` | 上游 | `internalToken` 的用法 |
| --- | --- | --- |
| 省略或 `watchapi` | GET `/aurabot/api/ext/watchapi/watch` | URL 中的 `token` 参数 |
| `openai` | POST `/v1/chat/completions` | 可选的 Bearer 令牌 |

```sh
node index.mjs
```

服务监听 `127.0.0.1:18100`。将同一台机器上的 Cloudflare Tunnel 源站设为 `http://127.0.0.1:18100`。可用 `node index.mjs /path/to/config.json` 指定配置文件。相对 `dataDir` 以配置文件所在目录为基准，默认为 `./data`。

| 接口 | 用法 |
| --- | --- |
| GET `/health` | 查看服务与线路数量 |
| GET `/v1/models` | 获取配置中的模型 |
| POST `/v1/chat/completions` | 发送 OpenAI 格式请求，并提供稳定的 `client_msg_id` 供重试使用 |
| GET `/messages?since=<msg_id>&model=<id>` | 补拉游标之后最多 200 条消息。下一页用本页最后一条的 `msg_id` |
| POST `/devices` | 保存 `device_id`、`apns_token` 和 `platform`。省略 `device_id` 时使用令牌配置中的 `id` |

已配置共享历史的鱼信客户端，可在上述 POST 带 `Prefer: respond-async`。
网关先存用户消息，回 `202` 和会话、消息编号，再排队请求机器人；完成后另存回复，并经已有的 APNs 设置通知双端。
旧客户端不发送此头，仍走原来的同步接口；新客户端也能读取旧网关的 `200` 同步回复。
回执丢失时可用同一个消息编号重试；网关重启后无法确认的请求不会自动重发，历史同步可显示其状态。
诊断日志只记请求编号、阶段、上游状态码及耗时，不记聊天正文或凭据。

聊天、补拉和设备登记使用 `Authorization: Bearer <token>`，合计每令牌每滚动分钟 20 次、每滚动 24 小时 500 次。启用 `stream: true` 时，完整回复作为一个 SSE chunk 发送，随后发送 `[DONE]`。

```sh
npm install
npm test
```

CI 设置 `FISHWATCH_TEST_NATIVE_IMAGES=1`，同时验证真实图片解码。

测试只使用回环 HTTP 和模拟上游。

可选的 Aurabot 主动文字收件功能见 [接线和隔离测试](../docs/proactive-inbox.md)。未配置时不启动写入口。

阿壳发图与权限配置见[鱼信收图](../docs/image-receive.md)。更新生产网关时，不替换 `config.json`、历史数据或密钥。重启后在本机检查 `/health` 返回 200；对 `/v1/image` 发一个不带凭据的 GET 应返回 401，而不是 404。后者通常表示实际运行的还是不支持图片的旧版网关。图片写入口仍只监听回环地址。

### 部署发送回执更新

上游回复等待和旧同步请求的 App 超时均保留 5 分钟；支持发送回执的 App 在网关确认后就结束「发送中」，不用等待机器人回复。
现有 Windows 安装若已包含收图，从同一个主线提交备份并替换 `gateway/index.mjs`、`gateway/history.mjs` 和 `gateway/proactive.mjs`。保留 `config.json`、历史数据目录、现有依赖和 APNs 配置，不要为这次更新重置整个工作目录。旧 `/v1/inbox` 继续只回文字，附件继续走 `/v1/history` 和专用下载接口。主动发图只启用 [主人专属发图插件](../docs/image-receive.md)，不要加载同名的旧入口。
等正在处理的消息结束后，只用原启动方式重启鱼信网关，不用重启 QQ 或机器人。先检查本机 `/health` 返回 `200`，再用新版发一条无副作用的短文字：发送状态先结束，机器人回复稍后另行同步。

### 给运维（`lead`）启用发送回执

如果生产配置已有 `lead` 路由，但 `history` 只有 `su` 和 `ake`，运维会继续走旧同步路径。App 需使用支持 `lead` 回执的版本，并同时在网关的 `history` 数组**追加**以下结构，将占位符换成实际值：
```json
{ "id": "生成一个未使用的 UUID", "model": "lead", "deviceIds": ["已明确授权的鱼信设备 ID"] }
```

只给原本应访问运维的鱼信设备授权，不复制别的会话 ID，不迁移旧记录，不改 QQ 映射、密钥或其他线路。备份原配置，等当前请求结束后只重启鱼信网关。先检查回执，再在真机验证同一条运维回复回到鱼信。回执只证明网关收到了请求；如果 QQ 有回复但 WatchAPI 没把那条回复交给网关，延长 App 超时并不能补回它。
