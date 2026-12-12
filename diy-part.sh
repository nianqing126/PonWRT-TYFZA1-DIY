#!/usr/bin/env bash
# ============================================================================
# PonWRT-TYFZA1 · diy-part.sh —— 独立云编译版（只注入，不含源码）
#
# 本仓库只有两个文件：本脚本 + workflow。编译时 workflow 会 checkout 上游
# 仓库到 src/，本脚本被复制进 src/ 后执行，此时：
#   当前目录 TREE = src/sources/openwrt（OpenWrt 源码树根）
#   仓库根   REPO_ROOT = src（上游项目根，含 VERSION / port / configs）
#
# 本脚本只做三件事（全部构建期注入，不依赖上游源码内部实现）：
#   1) 改默认 LAN IP → 192.168.2.1
#   2) 以【上游 tyfza1-boot.config】为基线写 .config（自动继承上游新包/新版本）
#   3) 补齐上游漏掉的内核符号 + 注入 TurboACC(--no-sfe) + UPnP + guard
#
# 版本号说明：固件版本号来自 src/VERSION（sync-overlay.sh 强制写入），
# 不由本脚本或 .config 决定 —— 所以上游升到 0.9.2，这里无需任何改动。
# ============================================================================
set -eu

DIY_LAN_IP="${DIY_LAN_IP:-192.168.2.1}"
DIY_TURBOACC="${DIY_TURBOACC:-1}"
DIY_UPNP="${DIY_UPNP:-1}"

TREE="$(pwd)"
REPO_ROOT="$(cd "$TREE/../.." && pwd)"

info() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m警告:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m错误:\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------- 环境自检
[ -f include/version.mk ] && [ -d package ] \
  || die "当前目录不是 OpenWrt 源码树（$(pwd)）。本脚本须由 workflow 在 sources/openwrt 下执行"
info "源码树   : $TREE"
info "上游项目根: $REPO_ROOT"
info "上游版本  : $(cat "$REPO_ROOT/VERSION" 2>/dev/null || echo 未知)"
info "DIY 开关  : turboacc=$DIY_TURBOACC upnp=$DIY_UPNP lan_ip=$DIY_LAN_IP"

# ---------------------------------------------------------- 1. 改默认 LAN IP
CFG_GEN=package/base-files/files/bin/config_generate
if [ -f "$CFG_GEN" ]; then
  before="$(grep -c '192\.168\.1\.1' "$CFG_GEN" || true)"
  sed -i "s/192\.168\.1\.1/${DIY_LAN_IP}/g" "$CFG_GEN"
  after="$(grep -c "${DIY_LAN_IP}" "$CFG_GEN" || true)"
  info "默认 LAN IP: 192.168.1.1 -> ${DIY_LAN_IP}（命中 ${before} 处，现 ${after} 处）"
  [ "$after" -gt 0 ] || die "改 LAN IP 失败：config_generate 未写入 ${DIY_LAN_IP}"
else
  die "找不到 $CFG_GEN，无法改 LAN IP（OpenWrt 目录结构变了？）"
fi

# ------------------------------------------------------------- 2. 写入 .config
# 关键：基线来自【上游】的 port/configs/tyfza1-boot.config，而不是本仓库。
# 这样上游每次升级（新增包、改内核选项、改驱动）都会被自动继承，
# 本仓库永远不用同步任何配置文件。
BOOT_CONFIG="$REPO_ROOT/port/configs/tyfza1-boot.config"
[ -f "$BOOT_CONFIG" ] || die "找不到上游基线配置 $BOOT_CONFIG（上游目录结构变了？）"
cp "$BOOT_CONFIG" "$TREE/.config"
info "已用上游基线配置写入 .config: $BOOT_CONFIG"

# 锁定 target/设备（防止 defconfig 丢行导致选不到设备）
sed -i -e '/^CONFIG_TARGET_rtl9617c=/d' \
       -e '/^CONFIG_TARGET_rtl9617c_generic=/d' \
       -e '/^#\? *CONFIG_TARGET_rtl9617c_generic_DEVICE_/d' "$TREE/.config"
printf '%s\n' \
  'CONFIG_TARGET_rtl9617c=y' \
  'CONFIG_TARGET_rtl9617c_generic=y' \
  'CONFIG_TARGET_rtl9617c_generic_DEVICE_tianyi_tyfza1=y' >> "$TREE/.config"
info "已锁定 target/设备"

# 写 .config 的小工具：先删后写，避免自相矛盾的两条记录
force_pkg() {
  local sym
  for sym in "$@"; do
    sed -i -e "/^CONFIG_PACKAGE_${sym}=/d" \
           -e "/^# CONFIG_PACKAGE_${sym} is not set$/d" "$TREE/.config"
    printf 'CONFIG_PACKAGE_%s=y\n' "$sym" >> "$TREE/.config"
  done
}

# ---- 2b. 无线驱动保障（幂等：上游 boot.config 已含则无副作用）------------------
# 上游曾出现「配置默认开启 WiFi 但驱动没编进固件 → 无无线菜单」的问题。
# 这里强制编入整套无线栈，防止上游 boot.config 调整 DEVICE_PACKAGES 时重演。
force_pkg kmod-rtl-ax-ap wifi-scripts wpad-mbedtls iw iwinfo wireless-regdb
info "已保障无线驱动编入（kmod-rtl-ax-ap / wifi-scripts / wpad-mbedtls / iw / iwinfo / wireless-regdb）"

# ---- 3. 补齐上游漏掉的内核符号（编译保障，非新功能）--------------------------
# 幂等：若上游哪天补上了这个符号，add_kconfig_m 会直接跳过。
add_kconfig_m() {
  local cfg="$1"
  [ -f "$cfg" ] || return 1
  grep -q '^CONFIG_LEDS_TRIGGER_TYFZA1_USB=' "$cfg" && return 0
  printf 'CONFIG_LEDS_TRIGGER_TYFZA1_USB=m\n' >> "$cfg"
  info " 已补齐 $cfg"
}
KC_REL=target/linux/rtl9617c/config-6.18
KC_UPSTREAM="$REPO_ROOT/port/overlay/$KC_REL"   # 决定性的一处（sync-overlay 源）
KC_TREE="$TREE/$KC_REL"                          # 顺带写，便于本地直接编
add_kconfig_m "$KC_UPSTREAM" || warn "没找到 $KC_UPSTREAM，overlay 结构可能变了"
add_kconfig_m "$KC_TREE" || true
grep -q '^CONFIG_LEDS_TRIGGER_TYFZA1_USB=' "$KC_UPSTREAM" 2>/dev/null \
  && info "已补齐内核符号 CONFIG_LEDS_TRIGGER_TYFZA1_USB=m" \
  || die "内核符号补齐未生效——sync-overlay 后仍会撞 NEW 符号"

# ---------------------------------------------------------------- 4. TurboACC
if [ "$DIY_TURBOACC" = 1 ]; then
  rm -rf package/turboacc
  ok=0
  for i in 1 2 3; do
    if curl -fsSL --retry 2 https://raw.githubusercontent.com/chenmozhijin/turboacc/luci/add_turboacc.sh \
         -o /tmp/add_turboacc.sh; then ok=1; break; fi
    warn "下载 add_turboacc.sh 第 $i 次失败，重试"; sleep 2
  done
  [ "$ok" = 1 ] || die "无法下载 add_turboacc.sh"

  inj=0
  for i in 1 2 3; do
    rm -rf package/turboacc
    if ( cd "$TREE" && bash /tmp/add_turboacc.sh --no-sfe ); then
      [ -d package/turboacc ] && { inj=1; break; }
    fi
    warn "TurboACC 注入第 $i 次失败，重试"; sleep 3
  done
  rm -f /tmp/add_turboacc.sh
  [ "$inj" = 1 ] || die "TurboACC 装载失败（package/turboacc 不存在）"

  force_pkg luci-app-turboacc
  printf '%s\n' \
    'CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_BBR_CCA=y' \
    'CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_OFFLOADING=y' \
    'CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_NFT_FULLCONE=y' \
    '# CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_SHORTCUT_FE is not set' \
    '# CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_SHORTCUT_FE_CM is not set' \
    '# CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_SHORTCUT_FE_DRV is not set' \
    >> "$TREE/.config"
  info "TurboACC 已装载（BBR + flow offload + fullcone，不带 SFE）"

  # TurboACC 替换了 firewall4，sync-overlay 还会往 firewall4/netifd 塞 host-patch，
  # 上下文对不上会 patch 失败。用幂等 guard 跳过这 4 条 cp。
  touch "$TREE/.diy-turboacc-active"
  python3 - "$REPO_ROOT/port/scripts/sync-overlay.sh" <<'PYEOF'
import sys
path = sys.argv[1]
s = open(path, encoding='utf-8').read()
if 'DIY-TURBOACC-GUARD' in s:
    print('ALREADY'); sys.exit(0)
lines = s.splitlines()
start = next((i for i, l in enumerate(lines)
              if 'mkdir -p "$TREE/package/network/config/firewall4/patches"' in l), None)
if start is None:
    print('NOBLOCK'); sys.exit(0)
end = next((i for i, l in enumerate(lines[start:], start)
            if '120-netifd-interface-topology.patch' in l and 'cp ' not in l), None)
if end is None:
    print('NOEND'); sys.exit(0)
lines.insert(start, 'if [ ! -e "$TREE/.diy-turboacc-active" ]; then # DIY-TURBOACC-GUARD')
lines.insert(end + 2, 'fi # DIY-TURBOACC-GUARD')
open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
print('GUARDED')
PYEOF
  info "已给 sync-overlay.sh 加 TurboACC 补丁保护"
fi

# ---------------------------------------------------------------- 5. UPnP
if [ "$DIY_UPNP" = 1 ]; then
  force_pkg miniupnpd-nftables luci-app-upnp
  info "UPnP 已加入（miniupnpd-nftables + luci-app-upnp）"
fi

# ------------------------------------------------------------------- 收尾
info "DIY 注入完成：LAN IP=${DIY_LAN_IP}、TurboACC=${DIY_TURBOACC}、UPnP=${DIY_UPNP}"
info "版本号由上游 VERSION 决定：$(cat "$REPO_ROOT/VERSION" 2>/dev/null || echo 未知)"
