# FishWatch 网关 v1 实现要求

一个 Node 20 服务，跑在家里机器上，监听 127.0.0.1:18100，由 Cloudflare Tunnel 转到公网。

## 配置（gateway/config.json）
- token: 设备令牌（数组，每项 {id, tokenHash, label}）
- routes: 线路数组 {id:"su", label:"溯", port:3081, internalToken:"..."}，支持 ake/lead
- dataDir: 数据目录（默认 ./data）

## 接口
1. GET /v1/models → {object:"list", data:[{id:"su",...}]}，按 routes 动态生成。
2. POST /v1/chat/completions
   - 鉴权：Authorization: Bearer <token>
   - body 同 OpenAI；model 必须是 routes 里的 id
   - 必填 client_msg_id（没有就 400）
   - 幂等：同一 client_msg_id 重复请求直接返回上次结果，不再调模型
   - 转发到 http://127.0.0.1:<port>/aurabot/api/ext/watchapi/watch?text=...&token=<internalToken>
   - 支持 stream:true 时输出 SSE（单 chunk 收尾）
   - 落库：消息写入 data/messages.jsonl（conversation=model, msg_id, role=user/assistant, text, at）
3. GET /messages?since=<msg_id>&model=<id> → {messages:[...]}，最多 200 条，按时间升序；since 不存在就从头。
4. POST /devices → {device_id, apns_token, platform} 存 data/devices.json（v1 只存不用）。
5. GET /health → {ok:true, routes:n}

## 限流
- 每 token 每分钟 20 次、每天 500 次；超了 429。

## 安全
- 只监听 127.0.0.1。
- 日志不打印 token 和消息正文。
- token 存哈希（sha256），校验时哈希对比。

## 测试（node:test，不联网）
- 鉴权失败 401
- 路由不存在 404
- 幂等：同 client_msg_id 两次只调一次上游
- 补拉 since 正确
- 限流 429
- SSE 输出格式正确

## 交付
gateway/index.mjs、gateway/config.example.json、gateway/test/gateway.test.mjs、gateway/README.md（启动方式、生成 token 的小脚本）
只写 gateway/ 目录，不要动其它文件。跑 npm test 全绿。
