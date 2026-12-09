# VeloxDoze Changelog

## v1.2.0
- **切页卡顿彻底根治**：`ui_api.sh` 引入 wakeup 路径与 `kswapd0` PID 缓存、极速 `dumpsys deviceidle get deep` 以及独立 `logs` 接口，WebUI 加入 5 秒内存缓存与异步切页，点击「仪表盘」与「救砖日志」秒开无卡顿。
- **事件驱动零轮询**：`power_daemon.sh` 升级为 `logcat -b events`（`screen_toggled`）阻塞事件监听 + 背光节点毫秒级判断，息屏进入深度休眠后 0 轮询、0 自身唤醒。
- **后台高速下载防误杀**：息屏冻结前采样网卡吞吐，检测到 ≥150 KB/s 活跃传输时自动豁免本轮冻结。
- **耗电内鬼排查 & 多日趋势图**：仪表盘新增按需「Top 5 定时唤醒排查」（支持图标/中文名及一键移出白名单）与纯 SVG 历史息屏耗电趋势图（保留最近 14 次）。
- **配置一键备份与还原**：支持在「救砖日志」页一键导出/导入 `settings.conf` 与白名单至 `/sdcard/Download/VeloxDoze_backup.json`。

## v1.1.0
- 白名单升级为原生应用图标 + 中文应用名 + 「建议保留」标签 + 中文搜索置顶。
- 仪表盘新增「上一次息屏省电战报」与调参 0.2s 即时热生效。
- 自动适配多机型 `policy0` 小核拓扑，新增热点/投屏组播豁免与高精度 GPS 导航豁免。
- 接入 `update.json` 在线更新。

## v1.0.0
- 首个正式版：不牺牲前台流畅度的高通 WALT/KernelSU 运行时省电引擎、KernelSU Next 原生 WebUI、五重自动救砖与完整回滚防线。
