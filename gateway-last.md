已按 `SPEC.md` 实现网关，改动仅在 `gateway/`。默认使用 WatchAPI，可按线路配置 OpenAI 兼容上游。网关支持 Bearer 鉴权、限流、跨重启幂等、消息补拉、设备登记和单 chunk SSE。

在 `gateway/` 运行了 `node --test` 和 `npm.cmd test`，均为 **8 项通过**。当前 Windows 沙箱禁止启动测试子进程，两次运行均设置了 `NODE_OPTIONS=--test-isolation=none`。上游使用模拟响应，实际 WatchAPI 响应字段仍需在部署环境确认。

启动和令牌生成见 [README.md](/D:/fish-tools/fish-watch/gateway/README.md)，设计取舍见 [NOTES.md](/D:/fish-tools/fish-watch/gateway/NOTES.md)。