#!/usr/bin/env bash
# ============================================================================
#  PonWRT-TYFZA1 · diy-part.sh  （基于上游 0.9.1-beta，精简 DIY 层）
#
#  只做四件事：
#    1) 默认 LAN IP 改为 192.168.2.1
#    2) 写入自定义 .config（原版 boot.config + UPnP）
#    3) 补齐上游漏掉的内核符号 CONFIG_LEDS_TRIGGER_TYFZA1_USB=m（编译保障）
#    4) 注入 TurboACC（--no-sfe，含 fullcone）+ UPnP，并给 sync-overlay 打补丁保护
#
#  执行时机（见 .github/workflows/build-release.yml）：
#      Obtain locked OpenWrt source → Update Feeds (DIY) → 本脚本 → build.sh
#  本脚本运行时：当前目录 = sources/openwrt（源码树根），仓库根 = ../..
#
#  ⚠ 必须放在 feeds update 之后、build.sh 之前：TurboACC 注入脚本要 clone 仓库，
#    UPnP 包来自已更新的 feeds。
# ============================================================================
set -eu

DIY_LAN_IP="${DIY_LAN_IP:-192.168.2.1}"
DIY_TURBOACC="${DIY_TURBOACC:-1}"
DIY_UPNP="${DIY_UPNP:-1}"
DIY_CONFIG="${DIY_CONFIG:-configs/tyfza1-diy.config}"

TREE="$(pwd)"
REPO_ROOT="$(cd "$TREE/../.." && pwd)"

info() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m警告:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m错误:\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------- 环境自检
[ -f include/version.mk ] && [ -d package ] ||
    die "当前目录不是 OpenWrt 源码树（$(pwd)）。本脚本须由 workflow 在 sources/openwrt 下执行"
info "源码树 $TREE"
info "仓库根 $REPO_ROOT"
info "DIY 开关: turboacc=$DIY_TURBOACC upnp=$DIY_UPNP lan_ip=$DIY_LAN_IP"

# ---------------------------------------------------------- 1. 改默认 LAN IP
# 该机型 board.d/02_network 只写接口不写 IP，192.168.1.1 来自 config_generate。
# 改这一个文件即可（此文件不在 sync-overlay 的 rsync 范围内，不会被冲掉）。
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
# sync-overlay.sh：TYFZA1_CONFIG 非空 -> 覆盖 .config；为空且 .config 非空 -> 保留。
# 因此 workflow 的 config_file 必须留空，否则本步写入的 .config 会被覆盖。
if [ -n "$DIY_CONFIG" ]; then
    [ -f "$REPO_ROOT/$DIY_CONFIG" ] || die "找不到配置 $REPO_ROOT/$DIY_CONFIG"
    cp "$REPO_ROOT/$DIY_CONFIG" "$TREE/.config"
    info "已写入配置 $DIY_CONFIG"
fi
[ -s "$TREE/.config" ] || die ".config 为空，无法继续"

# ---- 锁定 target/设备（防止 defconfig 丢行导致选不到设备）-------------------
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

# ---- 3. 补齐上游漏掉的内核符号（编译保障，非新功能）--------------------------
# 209-native-leds.patch 引入 tristate LEDS_TRIGGER_TYFZA1_USB，但 config-6.18
# 没写 -> 非交互 syncconfig 撞 (NEW) 失败；且 image/Makefile 的 DEVICE_PACKAGES
# 显式含 kmod-tyfza1-usb-led，填 n 会导致 .ko 不生成却选中该包而打包失败。
# 必须改【仓库根的 overlay 源】：build.sh 里 sync-overlay.sh 用 rsync --delete
# 会把 port/overlay/... 整目录同步进源码树，只改源码树副本会被冲掉。
add_kconfig_m() {
    local cfg="$1"
    [ -f "$cfg" ] || return 1
    grep -q '^CONFIG_LEDS_TRIGGER_TYFZA1_USB=' "$cfg" && return 0
    printf 'CONFIG_LEDS_TRIGGER_TYFZA1_USB=m\n' >> "$cfg"
    info "  已补齐 $cfg"
}
KC_REL=target/linux/rtl9617c/config-6.18
KC_OVERLAY="$REPO_ROOT/port/overlay/$KC_REL"     # 决定性的一处
KC_TREE="$TREE/$KC_REL"                          # 顺带写，便于本地直接编
add_kconfig_m "$KC_OVERLAY" || warn "没找到 $KC_OVERLAY，overlay 结构可能变了"
add_kconfig_m "$KC_TREE" || true
grep -q '^CONFIG_LEDS_TRIGGER_TYFZA1_USB=' "$KC_OVERLAY" 2>/dev/null \
    && info "已补齐内核符号 CONFIG_LEDS_TRIGGER_TYFZA1_USB=m" \
    || die "内核符号补齐未生效——sync-overlay 后仍会撞 NEW 符号"

# ------------------------------------------------------------- 4. TurboACC
# --no-sfe：0.9.1 已有原生 flowtable 硬件加速，再叠 SFE 会抢同一条路径。
if [ "$DIY_TURBOACC" = 1 ]; then
    rm -rf package/turboacc
    # 上游 add_turboacc.sh 偶发 502，重试几次
    ok=0
    for i in 1 2 3; do
        if curl -fsSL --retry 2 https://raw.githubusercontent.com/chenmozhijin/turboacc/luci/add_turboacc.sh \
            -o /tmp/add_turboacc.sh; then ok=1; break; fi
        warn "下载 add_turboacc.sh 第 $i 次失败，重试"; sleep 2
    done
    [ "$ok" = 1 ] || die "无法下载 add_turboacc.sh"
    # 注入脚本内部会 git clone GitHub，偶发 502；整体重试直到 package/turboacc 出现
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

    # TurboACC 已把 package/network/config/firewall4 换成 chenmozhijin 版；
    # sync-overlay.sh 还会往 firewall4/netifd cp 4 个 host-patch，上下文可能
    # 对不上导致 patch 失败。用幂等 guard 按标记跳过这 4 条 cp。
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
lines.insert(start, 'if [ ! -e "$TREE/.diy-turboacc-active" ]; then  # DIY-TURBOACC-GUARD')
lines.insert(end + 2, 'fi  # DIY-TURBOACC-GUARD')
open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
print('GUARDED')
PYEOF
    info "已给 sync-overlay.sh 加 TurboACC 补丁保护"
fi

# ---------------------------------------------------------------- 5. UPnP
# 原版用 firewall4/nftables，故选 miniupnpd-nftables 变体（PROVIDES:=miniupnpd）。
if [ "$DIY_UPNP" = 1 ]; then
    force_pkg miniupnpd-nftables luci-app-upnp
    info "UPnP 已加入（miniupnpd-nftables + luci-app-upnp）"
fi

# ------------------------------------------------------------------- 收尾
info "DIY 注入完成，共 3 项功能：LAN IP=${DIY_LAN_IP}、TurboACC=${DIY_TURBOACC}、UPnP=${DIY_UPNP}"
info "自检清单（编译后可核对）："
info "  1) 登录地址 http://${DIY_LAN_IP}"
info "  2) 服务 -> TurboACC 网络加速：BBR / flow offload / FULLCONE 可用"
info "  3) 服务 -> UPnP：miniupnpd 已装（默认未启用，需在界面勾选开启）"
info "  4) LuCI -> 网络 -> 无线菜单仍在（沿用上游 0.9.1-beta 默认配置）"
