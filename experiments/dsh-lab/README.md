# 鱼信独立 DSH 网关 · 本地原型

**用途：先看代码、跑验收，不替换现网。** 这个原型只监听 `127.0.0.1:19100`，只连本机的一个独立 DSH 测试端口（默认 `19110`，限定 `19110–19119`）。不会启动 QQ、Aurabot、OneBot、Tunnel 或 APNs，也不会去读正式网关的配置、历史或密钥。

```text
手机 / 手表 → 鱼信测试入口（设备鉴权、202 回执、共享历史）
                    ↓ 本机 HTTP POST /v1/chat/completions
              独立 DSH 测试 Profile（自己的会话）
```

## 先看这些文件

- `gateway.mjs`：独立启动入口、路由和凭据限制、DSH 适配。测试机器人 ID 固定为 `dsh-lab`。上游只收到这一轮用户文字、固定的测试模型和会话 ID。不会把 App 附带的旧记录、令牌、工具配置或地址透传，也没有 QQ 回退。
- `gateway.test.mjs`：用回环里的假 DSH 验证完整 HTTP 流程。不读取 API 密钥，不调用真实模型，不花费模型额度。
- `lab-contract.test.mjs`：启动临时副本的真实 CLI，核对预检、双端并发去重、进程中断及恢复。测试会短时占用本机 19100、19110、19118，请在隔离环境、没有其他实验实例运行时执行。

`upstream/` 是 [鱼信仓库已知基线 f22c59e](https://github.com/MYSK-QC/fish-watch/tree/f22c59e646a734b77e1023ef1bc49ee95ba9b274/gateway) 的网关代码副本，用来保留已有的消息协议。只有此副本的 `upstream/index.mjs` 新增可选 `requireTextReceipt` 校验；入口固定开启。原仓库和线上文件未修改。

## 新增：启动前检查与只走回执

配置下方环境变量后运行 `node gateway.mjs --check`。它不会启动网关、建立会话、生成回复或写历史，只向**独立测试端口**发送一次带上游测试令牌的 `GET /v1/models`，3 秒截止、限制读取 256 KiB、拒绝跳转，不输出令牌、响应正文或历史。不要向未知服务发送令牌。

- 退出码 0、`model_listed`：发现配置中的确切模型 ID。**不证明**鉴权强制生效、DSH 能聊天、预设已加载、内部会话匹配、记忆可用或 QQ 已关闭。
- 退出码 1：`model_not_listed` 表示没有列出对应模型（包括默认别名未列出）；`discovery_unsupported` 代表无列表接口；这两种情况不能直接判定聊天不可用。其他可能包括 `unauthorized`、`invalid_discovery`、`timeout`、`unreachable`、`http_error`、`redirect_refused`、`response_too_large`。
- 退出码 2：配置或命令参数不合规，不访问上游。预检是可单独运行的诊断，不是强制启动门槛。

入口要求 `Prefer: respond-async`、`fishwatch_sync: true`、UUID 格式的 `client_msg_id`、`stream` 为 false 或不传、末条消息为非空 user 纯字符串（最多 16000 个 UTF-16 单元）。客户端首次可省略 `fishwatch_thread`，若传则须匹配。不同设备仍要用不同令牌。旧版默认同步发送或错误格式会被拒绝，不会绕过回执队列，也不会把不支持的内容先写入历史。相同会话下两设备使用相同 ID 和文本同时发送，只生成一次；ID 相同但文本不同返回 409。**不要将该实验入口直接替换给仅支持同步的旧版客户端。**

202 只确认这条消息已落到网关历史，不代表模型已回复。进程中断后请保留原测试目录及配置，用 `--resume`，再通过 `awaiting` 查状态。若为 `unconfirmed`，说明原请求可能已抵达 DSH，但回复未落盘；不会自动补发。只允许一个实验网关进程使用同一目录。只读记忆插件中的内部 DSH 会话 ID 需另行核对，不能用客户端 UUID 或 `X-Session-Id` 直接替代。

## 现在可直接跑

Node.js 22 或更新版；无需 `npm install`。

```sh
node --test
```

测试检查：

- 缺少或用错设备令牌，不接受发送或读取；
- DSH 还没回复时先回 `202`，另一设备已能从共享历史看到发送记录；
- 回复后两台设备可读同一个会话；同一消息 ID 重试不会再次调用 DSH；
- 重开网关仍能读历史；上游 503 时把该条标为失败，不自动重发；
- 不接受现网 DSH 端口、复用设备和上游凭据、配对或媒体接口。

## 真 DSH 接入条件（这次没有安装或联调）

1. 另起独立 `DSH_HOME` 和测试工作区，只监听回环的测试端口。关闭 QQ 类插件，选无敏感文件、无没必要的工具技能的测试代理，别复用生产角色配置或远程管理能力。
2. 为该 Profile 提供带独立 Bearer 令牌的 `POST /v1/chat/completions`。它应支持 `X-Session-Id` 作为服务端会话键，返回 `choices[0].message.content`。如需选择角色，也要支持 `X-Agent-Preset`。例如可先在独立 Profile 审查 [dsh-openai-api 的原始文档](https://github.com/huyang2024/dsh-openai-api#session-identity)；现网 DSH 版本是否兼容此插件未验证，不要往正在跑的实例里装。若上游不支持会话键，文字可能能回，但不能把它当作有连续记忆的版本。
3. 在 **测试环境** 设置这些环境变量，再运行 `node gateway.mjs`：

| 变量 | 值 |
| --- | --- |
| LAB_THREAD_ID | 新生成的 UUID；下次继续同一实验时保留 |
| LAB_PHONE_TOKEN / LAB_WATCH_TOKEN | 各自新生成的不同设备令牌，32–128 字符，Base64URL |
| LAB_DSH_TOKEN | 给独立 DSH 配置的另一把测试令牌，不填设备端 |
| LAB_DSH_PORT | 默认 19110，只允许在 19110–19119 |
| LAB_DSH_MODEL / LAB_DSH_PRESET | 上游实际接受的模型（默认 default）和可选的测试预设 |

令牌和 UUID 可以分别运行 `node -e "console.log(require('node:crypto').randomBytes(32).toString('base64url'))"` 和 `node -e "console.log(require('node:crypto').randomUUID())"` 生成。不要把真值写进 ZIP、截图、仓库或命令历史。再次启动同一个实验、保留本地历史时用 `node gateway.mjs --resume`。默认启动不复用已有目录。实验数据只落到本包旁单独命名的测试目录。

先查 `GET /health`（它只说明网关在运行）和带令牌的 DSH `GET /v1/models`（若上游支持）。验收时发到 **测试会话**，并分别拿两台设备令牌补拉：

- `POST /v1/chat/completions`，模型 `dsh-lab`，消息数组里最后一条是 user 文本，`client_msg_id` 使用新 UUID，`fishwatch_sync: true`，头部 `Prefer: respond-async`，无流式；
- `GET /v1/history?model=dsh-lab&after=0&awaiting=<client_msg_id>`，先看到发送记录，等待 reply_statuses 中变为 replied。
- 手机真机不能直接把电脑的回环地址当远程地址。要真机连，另开隔离的测试入口再验证，**本包没有添加公开入口或改现有地址**。

## 刻意没做

现有三条机器人的迁移、QQ 历史或记忆合并、APNs、配对、图片、语音都不在这版。测试中的双端同步是用两个设备令牌在 HTTP 层验证，不是 TestFlight 真机验收。下一步只接一条真正的隔离 DSH，确认不加载 QQ 插件时也能连续收发，再讨论正式切换。
