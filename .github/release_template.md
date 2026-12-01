# FlClash TAG

基于 FlClash VERSION 的 Windows 修改版。

## 本版本更新

- **按应用代理**：可针对 EXE 路径设置默认策略、指定代理组、直连或阻止；也可以添加当前未运行的程序。
- **自定义 TUN 网卡名称**：可在「网络 → TUN」中设置 Windows 虚拟网卡名称。
- **Core 停止流程优化**：先通过 IPC 请求 Core 正常退出并等待确认，超时后才强制结束。强制结束时不保证 TUN、路由与 WFP 状态完成清理；真实设备 A/B 验证尚未完成。

## 下载

Windows 10 或更高版本。

| 架构 | 安装版 | 便携版 |
|---|---|---|
| x64 | [下载 .exe](https://github.com/REPOSITORY/releases/download/TAG/FlClash-VERSION-windows-amd64-setup.exe) | [下载 .zip](https://github.com/REPOSITORY/releases/download/TAG/FlClash-VERSION-windows-amd64-portable.zip) |
| ARM64 | [下载 .exe](https://github.com/REPOSITORY/releases/download/TAG/FlClash-VERSION-windows-arm64-setup.exe) | [下载 .zip](https://github.com/REPOSITORY/releases/download/TAG/FlClash-VERSION-windows-arm64-portable.zip) |

[SHA-256 校验文件](https://github.com/REPOSITORY/releases/download/TAG/FlClash-VERSION-SHA256SUMS) · [更新清单](https://github.com/REPOSITORY/releases/download/TAG/manifest.json)
