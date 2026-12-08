# FishWatch

Apple Watch 上和家里那几条鱼聊天的极简客户端（先跑通链路，再谈体验）。

## 现在有什么

- iPhone 端：聊天界面 + 设置（接口地址、令牌、模型名）
- 手表端：聊天界面（听写输入）、从 iPhone 同步设置
- 接口：OpenAI 兼容的 `/v1/chat/completions`，家里机器上的网关转发到对应那条鱼

## 接口约定

- 地址：`https://<你的隧道>/v1`
- 令牌：网关接受任意值（目前）
- 模型名：`su`（溯）/ `ake`（阿壳）

## 构建

GitHub Actions 自动出未签名 ipa（见 `.github/workflows/build.yml`），下载 artifact 后用 Sideloadly 自签安装。

## 已知限制

- 免费签名的 7 天有效期；手表端能否装上看签名方式，失败就先只用 iPhone 端验证。
- 目前是纯文字；语音、图片、推送还没做。
