# rk322x-box (RK3228/RK3229 电视盒子) Armbian 一键修复

修复 RK322x 盒子（`rk322x-box`）在 Armbian mainline 内核下的两个问题：

1. **OTG/烧录 USB 口重启后不供电**（鼠标不亮灯、插入无反应、不识别设备）
2. **WiFi 省电自动恢复开启**（导致延迟抖动/断流）

一条命令完成所有配置，并支持 `--restore` 回滚：

```bash
sudo bash fix-rk322x-box.sh
```

实测环境：`rk322x-box`（RK3228/RK3229），Armbian mainline，内核 `6.18.30-current-rockchip`（`/boot/boot.cmd` + `boot.scr` 启动方式）。
日期：2026-12-23 ~ 2026-12-24。

---

## 问题一：OTG/烧录口重启后不供电

### 现象

- 板子上的 OTG 口（也是刷机口，`usb@30040000`，Linux 下总线 `usb1`，`dwc2_hsotg:usb1`）
  启动后插鼠标**灯不亮**、无任何 USB 枚举事件。
- 一开始怀疑 GPIO 供电绑错，实测**并非如此**：
  - `vcc-host-regulator`（`gpio3_20` = sysfs gpio 116）与 `vcc-otg-regulator`
    （`gpio3_22` = gpio 118）均为 `out hi`；
  - 两个固定 regulator `vcc_host`、`vcc_otg_vbus` 都是 `enabled`，`num_users = 3`。
  - 硬件 5V 开关已经打开，问题在 USB 控制器本身。

### 根因

DWC2 控制器（`snps,dwc2`，`dr_mode = "host"`）开机后卡在 **Device 模式**：

| 寄存器（`0x30040000` 基址） | 故障值 | 含义 |
|---|---|---|
| `GINTSTS` (0x14) | `0x04000020` | `CURMOD`(bit0)=0 → 当前是 Device 模式；`MODEMIS`(bit1)=1 |
| `GUSBCFG` (0x0c) | `0x20001408` | `FORCEHOSTMODE`(bit29)=1 却没生效 |
| `GOTGCTL` (0x00) | `0x000d000c` | 控制器按 ID 判定为 B-device |
| `HPRT0` (0x440) | `0x00000c00` | **`PWR`(bit12)=0 → 端口 VBUS 未供电** |

- 内核 `dwc2` 的 `Mode Mismatch Interrupt` 中断持续触发，日志不断刷
  `Mode Mismatch Interrupt: currently in Device mode`（约 1000 次/秒）。
- 根因是 **IDDIG 去抖滤波器（debounce filter）卡住了模式判定**：控制器上电后
  检测 ID 引脚并做去抖，一直认为接的是 B-device，因此即使内核往 `GUSBCFG`
  写了 `FORCEHOSTMODE` 也无法切到 Host 模式，`HPRT0.PWR` 自然没有被置位。
- 验证：通过 `/dev/mem` 手动把 `HPRT0.PWR` 置 1，鼠标**立刻亮灯并枚举**；
  把 `GOTGCTL` 的 `DBNCE_FLTR_BYPASS`(bit15) 置 1 后，控制器立刻切到 Host 模式
  （`GINTSTS.CURMOD=1`），端口自动上电并识别鼠标。这证明供电链路正常，
  问题只在控制器模式选择。

### 修复

由于 dwc2 驱动 probe 早期就会根据 ID/模式初始化，只在 Linux 启动后改寄存器
不可靠（也试过 systemd 服务运行时写 `GUSBCFG`/`HPRT0`，无法把控制器从
Device 切回 Host）。因此把初始化提前到 **U-Boot 的 `boot.cmd`** 中，在
`bootz` 之前直接写寄存器，内核启动时控制器就已经处于 Host 模式：

```bash
# 在 /boot/boot.cmd 的 bootz 行之前插入：
mw.l 0x30040000 0x002c8000   # GOTGCTL: DBNCE_FLTR_BYPASS(bit15)=1 + ID 覆盖位
mw.l 0x3004000c 0x20001408   # GUSBCFG: FORCEHOSTMODE(bit29)=1, FORCEDEVMODE(bit30)=0
```

对应原始位含义：
- `GOTGCTL` (0x00)：写 `0x002c8000` 置位 bit15 `DBNCE_FLTR_BYPASS`（旁路 IDDIG
  去抖滤波器；其余 bit 为 ID 覆盖/会话有效位，与 U-Boot 预设一致）。
- `GUSBCFG` (0x0c)：写 `0x20001408`，即 `FORCEHOSTMODE=1`、`FORCEDEVMODE=0`
  （`0x1408` 为 `TRDT=8` 等默认值）。

然后用 `mkimage` 重新生成 `/boot/boot.scr`：

```bash
mkimage -C none -A arm -T script -d /boot/boot.cmd /boot/boot.scr
```

另外安装一条 udev 规则，把 `usb1` root hub 的 runtime autosuspend 关掉
（`power/control=on`），避免运行中休眠恢复后又回落到 Device 模式
（触发 `Mode Mismatch Interrupt` 并停止识别设备）：

```udev
# /etc/udev/rules.d/60-usb1-otg-host.rules
ACTION=="add", SUBSYSTEM=="usb", DEVPATH=="/devices/platform/30040000.usb/usb1", ATTR{power/control}="on"
```

### 验证结果

重启后读取寄存器（`/dev/mem` 或 `/sys/kernel/debug/usb/30040000.usb/regdump`）：

| 寄存器 | 修复后 | 说明 |
|---|---|---|
| `GOTGCTL` | `0x002c800c` | bit15 去抖旁路已置位 |
| `GUSBCFG` | `0x2000140f` | `FORCEHOSTMODE=1` |
| `GINTSTS` | `0x04000021` | `CURMOD=1` → Host 模式 |
| `HPRT0` | `0x00041805` | `PWR=1`，端口已上电并使能 |

- 插着的 USB 鼠标在**开机约 2.9 秒**自动枚举成功
  （`usb 1-1: New USB device found, idVendor=413c, idProduct=301a`，Dell MS116）。
- `dmesg | grep -c "Mode Mismatch"` 为 **0**，原先每秒刷屏的日志随之消失。

---

## 问题二：WiFi 省电重启后自动恢复

### 现象

关闭 WiFi 省电后重启又变回开启，无线延迟抖动、吞吐不稳定。

### 修复

1. NetworkManager 全局配置关闭省电（`2 = disable`）：

```ini
# /etc/NetworkManager/conf.d/zz-20-override-wifi-powersave-disable.conf
[connection]
wifi.powersave = 2
```

2. 对已有 WiFi 连接档案用 `nmcli connection modify <name> wifi.powersave 2`
   覆盖（脚本自动遍历执行）。
3. 如果某连接由 **netplan** 管理且设置了 `passthrough`（如
   `networkmanager.passthrough.wifi.powersave`），需要同时在该 netplan YAML
   的对应连接下设置 `wifi.powersave: "2"`，否则该连接的显式值会覆盖全局配置。

验证：`iw dev <无线网卡名> get power_save` 应显示 `Power save: off`。

---

## 使用方法

### 一键修复

```bash
git clone https://github.com/hnhy123/rk322x-box-armbian-fixes.git
cd rk322x-box-armbian-fixes
sudo bash fix-rk322x-box.sh
sudo reboot
```

脚本会：

1. 检查板型（`/proc/device-tree/compatible` 含 `rk322`，否则需 `--force`）；
2. 首次运行时把原始 `/boot/boot.cmd`、`/boot/boot.scr` 备份到
   `/boot/rk322x-box-fix-backup/`（重复运行不会覆盖原始备份）；
3. 在 `/boot/boot.cmd` 的 `bootz` 之前插入 OTG 寄存器初始化块（幂等），
   并重建 `/boot/boot.scr`（保留原属主和权限）；
4. 安装 `/etc/udev/rules.d/60-usb1-otg-host.rules`；
5. 立即向运行中的 dwc2 写寄存器并给端口上电（可用 `--no-live` 跳过，仅下次
   启动生效）；
6. 写入 NetworkManager 省电配置并刷新已有 WiFi 连接。

### 选项

| 参数 | 作用 |
|---|---|
| （无） | 立即修复 + 持久化，完成后提示重启验证 |
| `--no-live` | 只写持久化配置，不改当前运行的寄存器 |
| `--restore` | 回滚：恢复 `/boot` 备份、删除 udev 规则和 NM 配置 |
| `--force` | 跳过板型检查 |
| `-h`, `--help` | 帮助 |

### 重启后检查

```bash
# OTG 口: 应输出 on
cat /sys/bus/usb/devices/usb1/power/control

# 插入鼠标/U盘应立刻亮灯, 并出现在 lsusb 中
lsusb

# 可选: 查看 dwc2 寄存器 (需要 root, debugfs 已挂载)
sudo cat /sys/kernel/debug/usb/30040000.usb/regdump | grep -E 'GOTGCTL|GUSBCFG|GINTSTS|HPRT0'
# 期望: CURMOD=1(Host), HPRT0 含 PWR bit (0x0004xxxx)

# WiFi 省电: 应为 off
iw dev <无线网卡名> get power_save
```

---

## 注意事项 / 风险

- **首次修改 `boot.scr` 前请保留恢复手段**：确保串口（115200）可用，或确认
  能从 U-Boot 命令行 / 其他启动介质恢复。脚本会自动备份原始文件到
  `/boot/rk322x-box-fix-backup/`，可用 `--restore` 还原。
- `/boot/boot.cmd` 头部虽写着 "DO NOT EDIT"，但 Armbian 正是通过编辑它再
  `mkimage` 重建 `boot.scr` 来定制启动参数的；脚本采用备份 + 幂等插入的方式。
- **Armbian 升级内核或重新生成 `boot.scr` 后，OTG 修复会丢失**（`boot.cmd`
  可能被覆盖），重新运行本脚本即可恢复。
- 本修复依赖具体 SoC 寄存器地址（`0x30040000` DWC2，`rk322x` 系列），
  **仅适用于 rk322x-box / RK3228 / RK3229**，不要用于其他芯片的盒子。
- `--restore` 恢复的是**首次运行前的 boot.cmd/boot.scr 备份**；若回滚前已经
  升级过内核，请确认恢复后的启动配置仍匹配当前内核。

## 文件清单

| 文件 | 说明 |
|---|---|
| `fix-rk322x-box.sh` | 一键修复/回滚脚本 |
| `README.md` | 本说明 |

## 未包含的内容

- RTL8723CS 蓝牙（该板子为 SDIO WiFi + UART1 蓝牙二合一模块）：本项目排查过
  供电/唤醒 GPIO、UART1 pinctrl、32.768kHz LPO 时钟、旧版 `rfkill-bt` 与新版
  `hci_h5` serdev 等方向，均未打通（UART1 本身通信正常，WiFi 走 SDIO 正常），
  怀疑模块蓝牙部分或 LPO 硬件问题，**不在本脚本范围内**。本脚本不会改动蓝牙
  相关配置（`/boot/armbianEnv.txt` 中请保持无蓝牙实验 overlay）。
- 日志静默类补丁：修复 OTG 后 `Mode Mismatch` 中断已不再出现，无需再屏蔽。

---

## English summary

One-click fix for **rk322x-box** (RK3228/RK3229 TV boxes) running Armbian
mainline (tested on kernel `6.18.30-current-rockchip`):

1. **OTG/flashing USB port has no power after boot** — the DWC2 controller
   (`usb@30040000`, `usb1`, `dr_mode=host`) stays stuck in **Device mode**
   (`GINTSTS.CURMOD=0`, `HPRT0.PWR=0`) because the IDDIG debounce filter keeps
   classifying the port as a B-device, spamming `Mode Mismatch Interrupt`
   (~1000/s). GPIO VBUS enable (`gpio3_20`, `gpio3_22`) and regulators are fine.
   Fix: in U-Boot `/boot/boot.cmd` before `bootz`, write
   `mw.l 0x30040000 0x002c8000` (`GOTGCTL.DBNCE_FLTR_BYPASS`) and
   `mw.l 0x3004000c 0x20001408` (`GUSBCFG.FORCEHOSTMODE`), rebuild
   `/boot/boot.scr` with `mkimage`, and add a udev rule keeping `usb1`
   `power/control=on`. Verified: after reboot `GINTSTS=0x04000021` (Host),
   `HPRT0=0x00041805` (powered), a USB mouse enumerates ~2.9 s after boot and
   zero `Mode Mismatch` messages.
2. **WiFi power saving comes back after reboot** — disable it persistently via
   NetworkManager (`wifi.powersave = 2`) and per-connection `nmcli` settings.

Usage: `sudo bash fix-rk322x-box.sh` (add `--restore` to roll back,
`--no-live` to skip immediate register writes, `--force` to skip board check).
The script backs up the original `boot.cmd`/`boot.scr` to
`/boot/rk322x-box-fix-backup/`. Re-run after kernel/boot-script updates.
Bluetooth (RTL8723CS UART) is **not** covered.
