# FishWatch 网关

需要 Node.js 20 或更高版本，无第三方依赖。进入 `gateway/` 后复制 `config.example.json` 为 `config.json`。为每台设备生成独立令牌。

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

聊天、补拉和设备登记使用 `Authorization: Bearer <token>`，合计每令牌每滚动分钟 20 次、每滚动 24 小时 500 次。启用 `stream: true` 时，完整回复作为一个 SSE chunk 发送，随后发送 `[DONE]`。

```sh
node --test
npm test
```

测试只使用回环 HTTP 和模拟上游。

可选的 Aurabot 主动文字收件功能见 [接线和隔离测试](../docs/proactive-inbox.md)。未配置时不启动写入口。
