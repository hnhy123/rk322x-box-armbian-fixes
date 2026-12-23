#!/usr/bin/env bash
#
# rk322x-box Armbian 一键修复脚本
#   RK3228/RK3229 电视盒子 (rk322x-box) Armbian mainline 内核:
#   1) 修复 OTG/烧录口 (usb@30040000, usb1) 重启后停在 Device 模式、端口不供电/
#      插鼠标不亮灯不识别的问题 (强制 Host 模式 + 关闭 root hub 自动休眠)
#   2) 关闭并持久化 WiFi 省电 (NetworkManager wifi.powersave = 2)
#
# 用法:
#   sudo bash fix-rk322x-box.sh            # 一键修复 (立即生效 + 持久化, 重启后仍有效)
#   sudo bash fix-rk322x-box.sh --restore  # 回滚所有修改
#   sudo bash fix-rk322x-box.sh --no-live  # 只写持久化配置, 不改运行中内核寄存器
#   sudo bash fix-rk322x-box.sh --force    # 跳过板型检查
#
# 说明:
#   - 所有修改都是幂等的; 第一次运行会备份 /boot/boot.cmd 和 /boot/boot.scr 到
#     /boot/rk322x-box-fix-backup/ , 再次运行不会覆盖原始备份.
#   - Armbian 升级内核/重新生成 boot.scr 后, 重新运行本脚本即可恢复 OTG 修复.
#
set -euo pipefail

BOOT_DIR="/boot"
BOOT_CMD="$BOOT_DIR/boot.cmd"
BOOT_SCR="$BOOT_DIR/boot.scr"
BACKUP_DIR="$BOOT_DIR/rk322x-box-fix-backup"
UDEV_RULE="/etc/udev/rules.d/60-usb1-otg-host.rules"
NM_CONF="/etc/NetworkManager/conf.d/zz-20-override-wifi-powersave-disable.conf"
OTG_SYSFS="/sys/bus/platform/devices/30040000.usb"
MARKER="# rk322x-box-usb-host-fix"

RESTORE=0
LIVE=1
FORCE=0

info() { printf '[*] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die()  { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<'EOF'
rk322x-box Armbian 一键修复脚本

用法: sudo bash fix-rk322x-box.sh [选项]

选项:
  --restore   回滚修复: 恢复 /boot/boot.cmd + boot.scr 备份, 删除本次添加的
              udev 规则与 NetworkManager 配置. 回滚后需重启.
  --no-live   只写持久化配置(供下次启动生效), 不立即改运行中的 dwc2 寄存器
  --force     跳过 rk322x-box 板型检查
  -h, --help  显示帮助

无参数运行: 立即修复当前运行状态 + 持久化配置, 完成后手动重启验证.
EOF
}

for arg in "$@"; do
	case "$arg" in
		--restore) RESTORE=1 ;;
		--no-live) LIVE=0 ;;
		--force)   FORCE=1 ;;
		-h|--help) usage; exit 0 ;;
		*) usage >&2; die "未知参数: $arg" ;;
	esac
done

[ "$(id -u)" -eq 0 ] || die "请用 root 运行: sudo bash $0"

check_board() {
	[ "$FORCE" -eq 1 ] && return 0
	local compat=""
	if [ -r /proc/device-tree/compatible ]; then
		compat="$(tr '\0' ' ' < /proc/device-tree/compatible)"
	fi
	case "$compat" in
		*rk322*) : ;;
		*) die "未检测到 rk322x 板型 (compatible: ${compat:-未知}). 如确认要继续请加 --force" ;;
	esac
}

do_restore() {
	info "回滚 rk322x-box 修复..."
	if [ -d "$BACKUP_DIR" ] && [ -f "$BACKUP_DIR/boot.cmd" ]; then
		cp -a "$BACKUP_DIR/boot.cmd" "$BOOT_CMD"
		if [ -f "$BACKUP_DIR/boot.scr" ]; then
			cp -a "$BACKUP_DIR/boot.scr" "$BOOT_SCR"
		else
			rebuild_boot_scr
		fi
		info "已恢复 /boot/boot.cmd 和 /boot/boot.scr"
	else
		warn "未找到备份目录 $BACKUP_DIR, 跳过 /boot 恢复"
	fi

	rm -f "$UDEV_RULE"
	if command -v udevadm >/dev/null 2>&1; then
		udevadm control --reload-rules >/dev/null 2>&1 || true
	fi

	if [ -f "$NM_CONF" ]; then
		rm -f "$NM_CONF"
		info "已删除 $NM_CONF"
	fi
	if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
		nmcli general reload >/dev/null 2>&1 || systemctl reload NetworkManager >/dev/null 2>&1 || true
	fi

	info "回滚完成, 请执行: sudo reboot"
}

rebuild_boot_scr() {
	command -v mkimage >/dev/null 2>&1 || die "找不到 mkimage, 请先安装: sudo apt install u-boot-tools"
	local owner mode
	if [ -f "$BOOT_SCR" ]; then
		owner="$(stat -c '%u:%g' "$BOOT_SCR")"
		mode="$(stat -c '%a' "$BOOT_SCR")"
	else
		owner="0:0"
		mode="644"
	fi
	mkimage -C none -A arm -T script -d "$BOOT_CMD" "$BOOT_SCR" >/dev/null
	chown "$owner" "$BOOT_SCR"
	chmod "$mode" "$BOOT_SCR"
}

backup_boot() {
	[ -f "$BOOT_CMD" ] || die "找不到 $BOOT_CMD (不是 Armbian 启动环境?)"
	[ -d "$BACKUP_DIR" ] && [ -f "$BACKUP_DIR/boot.cmd" ] && {
		info "已有原始备份 $BACKUP_DIR, 保持不动"
		return 0
	}
	mkdir -p "$BACKUP_DIR"
	cp -a "$BOOT_CMD" "$BACKUP_DIR/boot.cmd"
	[ -f "$BOOT_SCR" ] && cp -a "$BOOT_SCR" "$BACKUP_DIR/boot.scr"
	info "已备份原始 boot.cmd/boot.scr 到 $BACKUP_DIR"
}

patch_boot_cmd() {
	local changed=0
	command -v python3 >/dev/null 2>&1 || die "找不到 python3"

	if ! grep -qF "$MARKER" "$BOOT_CMD" \
		&& ! { grep -qF 'mw.l 0x30040000 0x002c8000' "$BOOT_CMD" \
			&& grep -qF 'mw.l 0x3004000c 0x20001408' "$BOOT_CMD"; }; then
		python3 - "$BOOT_CMD" <<'PY'
import sys
p = sys.argv[1]
with open(p, 'r', encoding='utf-8') as f:
    lines = f.readlines()
block = [
    "# rk322x-box-usb-host-fix: bypass IDDIG debounce filter and force host mode.\n",
    "# Without this dwc2 (usb@30040000) stays in Device mode after boot and the\n",
    "# OTG/flashing USB port gets no VBUS (mouse/keyboard/USB disk not powered).\n",
    "mw.l 0x30040000 0x002c8000\n",
    "mw.l 0x3004000c 0x20001408\n",
]
idx = None
for i, line in enumerate(lines):
    if line.strip().startswith('bootz '):
        idx = i
if idx is None:
    sys.exit('boot.cmd 中找不到 bootz 启动行')
lines[idx:idx] = block
with open(p, 'w', encoding='utf-8') as f:
    f.writelines(lines)
PY
		changed=1
		info "已在 $BOOT_CMD 的 bootz 之前插入 OTG Host 模式寄存器初始化"
	else
		info "$BOOT_CMD 已包含 OTG 修复块, 跳过"
	fi

	if [ "$changed" -eq 1 ]; then
		rebuild_boot_scr
		info "已重新生成 $BOOT_SCR"
	elif [ ! -f "$BOOT_SCR" ] || [ "$BOOT_CMD" -nt "$BOOT_SCR" ]; then
		rebuild_boot_scr
		info "$BOOT_SCR 不存在或旧于 boot.cmd, 已重建"
	else
		# boot.cmd 已有 OTG 修复块, 确认 boot.scr 中也包含 (防止只更新了一半)
		if ! grep -aqF '0x002c8000' "$BOOT_SCR"; then
			rebuild_boot_scr
			info "boot.scr 缺少 OTG 修复块, 已重新生成"
		else
			info "$BOOT_SCR 已是最新, 跳过重建"
		fi
	fi
}

install_udev_rule() {
	mkdir -p /etc/udev/rules.d
	cat > "$UDEV_RULE" <<'EOF'
# rk322x-box: keep the dwc2 OTG port (flashing USB port, usb@30040000) in host mode
# Disable runtime autosuspend of its root hub (usb1), otherwise it resumes in
# device mode ("Mode Mismatch Interrupt") and stops recognizing USB devices.
ACTION=="add", SUBSYSTEM=="usb", DEVPATH=="/devices/platform/30040000.usb/usb1", ATTR{power/control}="on"
EOF
	chmod 644 "$UDEV_RULE"
	udevadm control --reload-rules >/dev/null 2>&1 || true
	info "已安装 udev 规则 $UDEV_RULE (usb1 禁止 runtime autosuspend)"
}

apply_live_otg() {
	[ "$LIVE" -eq 1 ] || { info "--no-live: 跳过立即写入 dwc2 寄存器"; return 0; }
	[ -e "$OTG_SYSFS" ] || { warn "未找到 $OTG_SYSFS, 跳过立即修复 OTG (重启后由 boot.scr 生效)"; return 0; }
	[ -e /dev/mem ] || { warn "无 /dev/mem, 跳过立即修复 OTG"; return 0; }
	command -v python3 >/dev/null 2>&1 || { warn "无 python3, 跳过立即修复 OTG"; return 0; }
	python3 - <<'PY' || warn "立即修复 OTG 寄存器失败 (不影响持久化配置, 重启后生效)"
import mmap, os, struct, sys, time

fd = os.open('/dev/mem', os.O_RDWR | os.O_SYNC)
m = mmap.mmap(fd, 0x1000, offset=0x30040000)
def rd(o): return struct.unpack_from('<I', m, o)[0]
def wr(o, v): struct.pack_into('<I', m, o, v)

# 1) GOTGCTL.DBNCE_FLTR_BYPASS (bit15): 旁路 IDDIG 去抖滤波器
gotg = rd(0x00)
if not (gotg & (1 << 15)):
    wr(0x00, gotg | (1 << 15))
# 2) GUSBCFG.FORCEHOSTMODE (bit29)=1, FORCEDEVMODE (bit30)=0
cfg = rd(0x0c)
wr(0x0c, (cfg | (1 << 29)) & ~(1 << 30))
host = False
for _ in range(60):
    time.sleep(0.01)
    if rd(0x14) & 1:  # GINTSTS.CURMOD
        host = True
        break
# 3) HPRT0.PWR (bit12)=1, 清 RW1C 中断位 (CONNDET/ENACHG/OVRCURRCHG)
hp = rd(0x440)
if not (hp & (1 << 12)):
    wr(0x440, (hp & ~((1 << 1) | (1 << 3) | (1 << 5))) | (1 << 12))
m.close()
os.close(fd)

if host:
    print('[*] dwc2 已切到 Host 模式, HPRT0.PWR=1, OTG 口已上电')
else:
    print('[!] 已写入强制 Host 位, 但当前 CURMOD 仍为 Device; 重启后由 boot.scr 生效', file=sys.stderr)
PY
	if [ -w /sys/bus/usb/devices/usb1/power/control ]; then
		echo on > /sys/bus/usb/devices/usb1/power/control 2>/dev/null || true
	fi
}

install_wifi_powersave() {
	if [ ! -d /etc/NetworkManager/conf.d ]; then
		warn "未安装 NetworkManager (无 /etc/NetworkManager/conf.d), 跳过 WiFi 省电配置"
		return 0
	fi
	cat > "$NM_CONF" <<'EOF'
# Disable WiFi power saving globally (2 = disable); created by rk322x-box fix script
[connection]
wifi.powersave = 2
EOF
	chmod 644 "$NM_CONF"
	info "已写入 $NM_CONF (wifi.powersave = 2, 全局关闭 WiFi 省电)"

	# 对已有 WiFi 连接档案也写入 powersave=2, 覆盖可能存在的单连接配置
	if command -v nmcli >/dev/null 2>&1; then
		nmcli -t -f NAME,TYPE connection show 2>/dev/null \
			| awk -F: '$2 == "802-11-wireless" {print $1}' \
			| while IFS= read -r name; do
				[ -n "$name" ] || continue
				nmcli connection modify "$name" wifi.powersave 2 >/dev/null 2>&1 \
					|| warn "无法修改连接 '$name' 的 wifi.powersave (可能由 netplan 管理, 可忽略)"
			done
		nmcli general reload >/dev/null 2>&1 || true
	elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
		systemctl reload NetworkManager >/dev/null 2>&1 || true
	fi
	info "WiFi 省电已关闭; 当前生效状态可用 'iw dev <无线网卡> get power_save' 查看 (应为 off)"
}

print_summary() {
	cat <<'EOF'

============================================================
 修复完成 (持久化配置已写入)。

 建议执行一次重启验证:
     sudo reboot

 重启后检查:
   1) OTG/烧录口:
        cat /sys/bus/usb/devices/usb1/power/control        # 应为 on
        # 插上鼠标/U盘/键盘应立刻亮灯并被识别 (lsusb)
   2) WiFi 省电:
        iw dev <无线网卡名> get power_save                 # 应为 Power save: off

 注意:
   - 本脚本修改了 /boot/boot.cmd 并重建 /boot/boot.scr, 原始文件备份在
     /boot/rk322x-box-fix-backup/ ; 回滚请运行: sudo bash <本脚本> --restore
   - Armbian 升级内核/重新生成 boot.scr 后, 重新运行本脚本即可恢复 OTG 修复。
   - 第一次改 boot.scr 后请确保能通过串口或 SSH 恢复, 见 README 风险说明。
============================================================
EOF
}

main() {
	check_board
	if [ "$RESTORE" -eq 1 ]; then
		do_restore
		return 0
	fi

	info "开始 rk322x-box Armbian 一键修复..."
	backup_boot
	patch_boot_cmd
	install_udev_rule
	apply_live_otg
	install_wifi_powersave
	print_summary
}

main "$@"
