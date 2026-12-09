# VeloxDoze

> **Zero-compromise foreground fluidity & deep screen-off power saving for Qualcomm WALT / KernelSU Android devices**, featuring temporary-root no-reboot support and a 5-layer anti-brick & instant rollback engine.

---

## 核心特性

1. **绝不牺牲前台流畅度（与 Scene 兼容）**
   - 不限大核/超大核最高频，不覆写 `walt` 调速器或 `top-app` 的前台调度参数，避免与 `scene_systemless` / Scene 冲突。
   - 仅约束 `background` / `system-background` 进程组的 `cpu.uclamp.max`（亮屏 35%/45%，息屏 20%/30%）与 `cpuset`（`0-3`），防止后台进程抢占性能核。
2. **内存回收去空转（抑制 `kswapd0`）**
   - 动态调整 `vm.swappiness=60`、`vm.watermark_scale_factor=20`、`vm.vfs_cache_pressure=80`、`vm.page-cluster=0`，减少 `kswapd0` 频繁唤醒与前台卡顿。
   - 内置 **ZRAM 安全防线**：检测到 `zram0` 已用空间超过 100MB 时严禁重置或 `swapoff`，防止系统崩溃。
3. **亮屏/息屏状态机与深度休眠**
   - **息屏防误触延迟（默认 20 秒）**后自动触发：
     - 加速 Light/Deep Doze 状态流转（`device_idle_constants` + 未充电时触发 `dumpsys deviceidle force-idle deep`）。
     - 启用 `wlan0` Wi-Fi 省电（`iw dev wlan0 set power_save on`）并关闭后台常驻扫描。
     - 启用独立防火墙链 `VELOX_DOZE_MCAST` 丢弃局域网 mDNS（5353）、SSDP（1900）、NetBIOS（137/138）与 IGMP 组播噪声包，显著减少 `qcom_rx_wakelock` / `wlan` 唤醒，同时不影响正常单播推送。
     - 通过内核 Cgroup v2 Freezer（`/sys/fs/cgroup/apps/uid_*/cgroup.freeze`）冻结非白名单、非音频播放、非系统关键进程的后台用户应用。
   - **亮屏零延迟自愈**：屏幕点亮瞬间解冻所有被冻结 UID、清空组播规则、退出强制 Doze 并恢复交互配置。
4. **临时 Root + 免重启双模式**
   - 不修改 `/system` 分区、无 systemless overlay，纯运行时动态调节。
   - 支持 KernelSU 管理器直接刷入（含 `action.sh` 一键启停），也支持临时 Root 下通过 `start.sh` / `stop.sh` / `status.sh` 免重启一键启动与回滚。

---

## 五重自动救砖与安全回滚防线

| 防线 | 机制 | 触发条件与行为 |
| :--- | :--- | :--- |
| **1. Bootloop Guard** | 持久化 `state/boot_count` 计数 | 启动前先 `+1`；仅在 `sys.boot_completed=1` 且稳定运行满 **90 秒**后清零。若启动时检测到 `boot_count >= 2`，立即创建 `disable` 禁用模块、记录 `logs/bootloop_guard.log` 并回滚退出。 |
| **2. 紧急物理熔断** | Safe Mode / 音量下键检测 | 启动阶段检测到 KernelSU/Android 安全模式或长按**音量下键**（`KEY_VOLUMEDOWN`），立即自动禁用并回滚退出。 |
| **3. 修改前快照与完整回滚** | `state/snapshot.env` | 首次调优前备份全部原始 VM、cgroup、Android Settings 与 Wi-Fi power_save 状态；`stop.sh`、信号捕获（`SIGTERM/SIGINT`）与 `uninstall.sh` 自动完整还原。 |
| **4. 亮屏强制自愈** | Deadman Switch | 每次检测到屏幕点亮，强制解冻全部受管及白名单 UID 并清理自定义防火墙链，杜绝亮屏后应用打不开或断网。 |
| **5. 防自杀与日志轮转** | 无 `set -e` + 512KB 轮转 | 所有节点写入前校验 `[ -w "$path" ]`，单个节点失败不中断整体回滚；日志超 512KB 自动轮转，避免写满 `/data`。 |

---

## 目录结构

```text
VeloxDoze/
├── module.prop            # 模块元数据 (id=velox_doze)
├── customize.sh           # KernelSU/Magisk 安装权限与白名单保留脚本
├── service.sh             # 开机自启与 Bootloop Guard 入口
├── action.sh              # KernelSU 管理器一键启停
├── start.sh               # 临时 Root 免重启一键启动
├── stop.sh                # 随时一键停止并完整回滚
├── status.sh              # 实时状态与参数诊断输出
├── uninstall.sh           # 彻底卸载并还原全部系统状态
├── bin/
│   ├── watchdog.sh        # 五重救砖、快照备份、完整回滚与日志轮转核心
│   ├── power_daemon.sh    # 亮/息屏状态机与功耗调优守护进程
│   └── ui_api.sh          # WebUI 后端 JSON 状态接口与防变砖双层钳位校验
├── config/
│   ├── settings.conf      # 安全可调运行时参数（支持热生效）
│   └── whitelist.conf     # 用户可自定义的白名单应用列表
└── webroot/               # KernelSU / KernelSU Next 原生可视化 WebUI
    ├── index.html
    ├── style.css
    └── app.js
```

---

## 可视化 GUI（KernelSU / KernelSU Next 原生 WebUI）

无需额外安装 APK：在 **KernelSU / KernelSU Next** 模块列表中直接点击 **VeloxDoze** 卡片上的 **打开 / WebUI** 按钮即可进入纯黑 AMOLED 可视化控制台：

- **仪表盘**：实时查看运行状态、救砖计数、`top-app` 只读锁死状态、后台 `uclamp`、VM 参数、ZRAM 占用条、Doze/组播/冻结数以及 `kswapd0` / `IPA_WS` / `qcom_rx_wakelock` / `alarmtimer` 唤醒计数。
- **安全调参（防变砖双层钳位）**：提供「均衡默认 / 极致省电 / 保守兼容」一键预设与安全区间滑块，前端与后端均强制钳位并支持免重启热生效（`SIGUSR1`）：
  - `vm.swappiness`：`20 ~ 90`（默认 `60`）
  - `watermark_scale_factor`：`10 ~ 50`（默认 `20`）
  - `vfs_cache_pressure`：`50 ~ 120`（默认 `80`）
  - `background / system-background uclamp.max`：亮屏 `20~60% / 25~70%`，息屏 `10~40% / 15~50%`
  - 息屏防误触延迟：`10 ~ 120 秒`（默认 `20 秒`）
  - 四项独立开关：Cgroup 冻结、组播唤醒过滤、深度 Doze、息屏 Wi-Fi 省电
- **可视化白名单**：一键扫描已安装第三方应用、搜索添加或移除白名单。
- **救砖与日志**：查看五重防线状态、实时运行日志与熔断日志，一键停止并完整回滚。

---

## 安装与使用

### 方式一：KernelSU / Magisk 刷入
1. 在本仓库 GitHub Releases 页面下载 `VeloxDoze-v1.0.0.zip`。
2. 在 KernelSU 管理器中安装模块。
3. **临时 Root 用户无需重启**：刷入后直接点击模块卡片上的 **Action** 按钮，或在终端执行：
   ```sh
   su -c "sh /data/adb/modules/velox_doze/start.sh"
   ```

### 方式二：免重启日常控制（临时 Root 推荐）
```sh
# 启动（重获临时 Root 后一键恢复）
su -c "sh /data/adb/modules/velox_doze/start.sh"

# 查看运行状态与当前参数
su -c "sh /data/adb/modules/velox_doze/status.sh"

# 一键停止并完整回滚所有参数
su -c "sh /data/adb/modules/velox_doze/stop.sh"
```

### 自定义白名单
编辑 `/data/adb/modules/velox_doze/config/whitelist.conf`，每行添加一个包名（默认已保留微信、QQ、Telegram、系统推送、闹钟、输入法及常见音乐/Root 工具）。修改后无需重启，下次亮/息屏切换自动生效。

---

## 手动救砖与应急恢复命令

如果因极端环境需要手动介入，可通过 `adb shell` 或终端执行：

```sh
# 1. 一键停止并完整回滚所有内核、cgroup、Doze 与防火墙规则
su -c "sh /data/adb/modules/velox_doze/stop.sh"

# 2. 强制禁用模块（阻止下次开机自启）
su -c "touch /data/adb/modules/velox_doze/disable"

# 3. 紧急解冻所有应用并清理组播防火墙规则（极端情况）
su -c "sh /data/adb/modules/velox_doze/bin/watchdog.sh rollback manual_rescue"
```

若模块因触发 Bootloop Guard 自动禁用，可查看崩溃日志并在排查后删除 `disable` 文件重新启用：
```sh
su -c "cat /data/adb/modules/velox_doze/logs/bootloop_guard.log"
su -c "rm -f /data/adb/modules/velox_doze/disable /data/adb/modules/velox_doze/state/boot_count"
```
