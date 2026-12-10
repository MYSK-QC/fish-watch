已按规格重做手表端。首页「鱼信」显示完整对话列表，每行有首字头像、名称、单行消息预览和 `HH:mm` 时间。点进对话可查看左灰右蓝的聊天气泡，返回列表即可切换。输入区使用 `safeAreaInset`，聊天页会滚动到最新消息，并显示发送状态和失败重试。

iPhone 通过 WatchConnectivity 同步全部对话及其接口配置和消息摘要。手表按对话 ID 保存聊天记录和待确认消息，离线时可查看本地历史，重试沿用原消息 ID。当前网关没有规格指定的 `/sessions/{model}/messages` 路由，因此聊天历史采用规格允许的 v1 本地缓存方案。

只修改了 `Sources/Watch` 和必要的 `Sources/Shared` 文件，iOS 界面和工程配置未改。已逐文件核对 Swift 语法、类型及调用关系，`git diff --check` 通过。当前 Windows 环境没有 `swiftc` 或 `xcodebuild`，两端编译和真机同步仍未验证。