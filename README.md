# FishWatch

Apple Watch 上和家里那几条鱼聊天的极简客户端（先跑通链路，再谈体验）。

## 现在有什么

- iPhone 端：聊天界面 + 设置（接口地址、令牌、模型名）
- 手表端：聊天界面（听写输入）、从 iPhone 同步当前打开的对话设置。两端的聊天记录暂不互相同步。
- 接口：OpenAI 兼容的 `/v1/chat/completions`，家里机器上的网关转发到对应那条鱼

## 接口约定

- 地址：`https://<你的隧道>/v1`
- 令牌：使用本机网关时，填写对应设备的 Bearer 令牌，见[网关说明](gateway/README.md)。
- 模型名：`su`（溯）/ `ake`（阿壳）

## 构建

GitHub Actions 自动出未签名 ipa（见 `.github/workflows/build.yml`），下载 artifact 后用 Sideloadly 自签安装。

## 配对与重试

在 iPhone 上配置好网关和模型后打开对应对话，手表会显示该对话的名称。WatchConnectivity 异步同步配置；若没更新，先确认配对，再在手机上重新打开该对话。

已有记录或待确认消息的对话不能换接口、令牌或模型，返回列表新建对话即可。发送超时后点「重试」会复用同一消息 ID；请求是否去重取决于网关。iPhone 的待确认消息可跨重启恢复；手表的对话和待确认消息暂存于运行内存。

本地回归检查：`bash tests/smoke.sh`（需要 Swift 编译器）和 `cd gateway && npm test`。

## 已知限制

- 免费签名的 7 天有效期；手表端能否装上看签名方式，失败就先只用 iPhone 端验证。
- 目前是纯文字；语音、图片、推送还没做。
