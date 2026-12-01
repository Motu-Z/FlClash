# FlClash (Windows 修改版)

基于 [chen08209/FlClash](https://github.com/chen08209/FlClash) 的 Windows 桌面修改版（`Motu-Z/FlClash`）。本仓库正式支持与发布的平台仅限 **Windows x64** 与 **Windows ARM64**。Mihomo 内核、订阅管理、TUN 模式与数据结构沿用上游，以下改动均为增量，且只针对 Windows 桌面使用场景。

[English](README.md) · **简体中文**

## 本修改版新增

- **应用代理页面 (Windows)**：位于「工具 → 应用代理」。枚举运行中的进程并显示 PID、进程名、图标与完整 EXE 路径；同一路径的多个进程合并，同名不同路径的进程分开显示；可浏览添加未启动的 EXE 并持久化；路径失效时给出提示。每个应用通过 `PROCESS-PATH` 规则设置目标：默认、指定代理组、`DIRECT` 或 `BLOCK`。
- **应用列表自动刷新**：进入页面立即扫描一次，页面可见时每 5 秒扫描一次；页面隐藏或应用挂起时停止定时器，返回时恢复并立即扫描。扫描不会并发；失败时保留上一次有效结果，且不重置搜索词与筛选状态。
- **虚拟网卡名称自定义 (Windows)**：在「网络 → TUN」新增「虚拟网卡名称」，写入 Mihomo 的 `tun.device`。保存前按 Windows 网卡命名规则校验长度与非法字符。
- **精简「关于」页面**：版本显示为 `0.9.5 · M.3`，移除多余的身份徽标与贡献者卡片，保留仓库入口、检查更新与上游 Core 来源链接。

## Core 生命周期与停止流程 (Windows 桌面)

过去停止 Core 是「发出结束请求即视为成功」。现在改为让 Core 有机会自行清理：

- 先重置 IPC 连接，再停止 Core，让 Go 侧收到 EOF 并执行自己的退出清理：listener 关闭、TUN listener 关闭、Wintun session 与适配器释放、WFP/AutoRedirect 拆除、网络接口监控停止。
- Direct 启动方式最多等待 4 秒优雅退出，超时才强制结束，并且只有在进程确实消失后才报告 `stopped`。
- Helper 同样等待 4 秒，超时强制结束并在 1.5 秒内确认退出，确认后才释放所管理的 Core。
- 整个停止过程共用一个预算：默认 10 秒，其中最多 3 秒用于重置对端连接，剩余时间交给停止请求。

### 限制与行为变化

- **强杀不等于清理完成。** 优雅窗口耗尽后进程被强制结束时，TUN 适配器、路由与 WFP 状态没有清理保证；只有 EOF 路径有。
- 上游 `closeTunListener` / `StopListener` 忽略 `Close()` 返回的错误，sing-tun 的 `NativeTun.Close()` 也不显式删除 AutoRoute 路由。本修改版不修改这些子模块，这些风险只做记录，没有修复。
- Dio 的取消只停止客户端读取，不关闭 socket，因此客户端已经放弃的停止请求，Helper 仍可能继续执行完。
- 退出未确认时关闭窗口，可能仍有 Core 进程残留。这是有意为之：此时应用本身正在退出。
- 停止路径有 Windows 上的 Dart 与 Rust 单元测试覆盖；**尚未**在真实 Windows 环境做适配器释放、路由残留、WFP 会话与接口监控的 A/B 实测。

## 版本说明

数字版本始终对应该修改版所基于的上游版本，修改版只追加自己的修订后缀：

```
v0.9.5-M.3
│      │ └─ lib/common/constant.dart 中的 zmotuRevision
│      └─── 修改版标记（兼容历史 vX.Y.Z-ZMotu.N 标签）
└────────── 上游版本
```

- 每次修改版发布递增 `zmotuRevision`。带 `vX.Y.Z-M.N`（或历史 `vX.Y.Z-ZMotu.N`）tag 构建时显示该 tag；本地未打 tag 的构建显示 `vX.Y.Z-M.<zmotuRevision>`。
- 版本比较将 `-M.N` 与 `-ZMotu.N` 视为同一优先级层级，确保已安装的 `v0.9.5-ZMotu.3` 可以正常识别并更新到 `v0.9.5-M.4` 及后续版本。
- 发布方式：推送 tag `vX.Y.Z-M.N`，或在 Actions 中手动运行 `build`，勾选 `release` 并在 `tag` 填入同一个 tag。
- 修改版自己的 Release 在 `Motu-Z/FlClash` 标记为 Latest；应用内更新只检查 `Motu-Z/FlClash`，不再查询上游。

## 安装

Windows 10 及以上（x64 或 ARM64）：从 [Releases](https://github.com/Motu-Z/FlClash/releases) 下载安装版 (`.exe`) 或便携版 (`.zip`)。

## 从源码构建

```bash
flutter pub get
dart run tool/package.dart windows
```

构建 Core 与 Rust helper 另需 Go、Rust 及上游仓库列出的平台工具链。

## 更新日志

- [CHANGELOG_ZMOTU.md](CHANGELOG_ZMOTU.md) 记录本修改版自身的改动，并在发布时通过 `dart run tool/changelog.dart fork-notes --tag <TAG>` 生成 Release 更新说明。
- [CHANGELOG.md](CHANGELOG.md) 与 `changelog.json` 保留上游 `chen08209/FlClash` 的历史更新记录。

## 开源协议

本项目继承并遵守上游 [chen08209/FlClash](https://github.com/chen08209/FlClash) 的 [GPL-3.0](LICENSE) 开源协议，非官方发布版本，所有官方版权与第三方声明均保持原样。
