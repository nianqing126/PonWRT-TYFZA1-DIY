#!/usr/bin/env bash
# ============================================================================
# PonWRT-TYFZA1 DIY 集成脚本（适配上游 main / 0.9.x，基于 1.0.0 重写）
#
# 本脚本做的事（全部为构建期注入，不改上游源码逻辑）：
#   1. 写 .config：锁定 target/设备，force 需要的包
#   2. UPnP：miniupnpd + luci-app-upnp（官方 feeds）
#   3. TurboACC：chenmozhijin/turboacc 官方 add_turboacc.sh，--no-sfe
#      （BBR + flow offload + fullcone），并给 sync-overlay.sh 注入幂等 guard
#   4. 开机默认开启无线：往 overlay 注入 uci-defaults 脚本，把 2.4G/5G radio
#      的 disabled 显式设为 0（同时保证无线包编入镜像）
#
# 运行位置：仓库根目录（workflow 里在 sources/openwrt 备好之后调用）
# 调用时机：feeds update 之后、port/scripts/build.sh 之前
#   - TurboACC / UPnP 需要 feeds 里有包定义
#   - build.sh 内部会跑 sync-overlay.sh，故 guard 必须先注入
#
# 开关（workflow env 或本地 export）：
#   DIY_TURBOACC=1   装载 TurboACC（默认 1）
#   DIY_UPNP=1       装载 UPnP（默认 1）
#   DIY_WIFI_ON=1    开机默认开启无线（默认 1）
#   DIY_FORCE_KERNEL_PATCH=0  排障用：强制保留官方老 952 内核补丁（默认 0=无条件清除，见第 3 段）
#   DIY_LAN_IP       默认 LAN IP（默认 192.168.1.1，留空不改）
#   DIY_CONFIG       可选：仓库内的自定义 .config 相对路径
# ============================================================================
set -eu

TREE="${TREE:-sources/openwrt}"
REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

DIY_TURBOACC="${DIY_TURBOACC:-1}"
DIY_UPNP="${DIY_UPNP:-1}"
DIY_WIFI_ON="${DIY_WIFI_ON:-1}"
DIY_FORCE_KERNEL_PATCH="${DIY_FORCE_KERNEL_PATCH:-0}"  # 排障用：=1 强制保留老补丁，默认 0 无条件清除
DIY_LAN_IP="${DIY_LAN_IP:-192.168.1.1}"
DIY_CONFIG="${DIY_CONFIG:-}"

info() { printf '\033[1;32m[DIY]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[DIY-WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[DIY-ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 0. 环境自检
[ -f "$TREE/include/version.mk" ] && [ -d "$TREE/package" ] \
  || die "找不到 OpenWrt 源码树 $TREE（请先跑 port/scripts/prepare.sh）"
[ -f "$REPO_ROOT/port/scripts/sync-overlay.sh" ] \
  || die "找不到 port/scripts/sync-overlay.sh（上游结构变了？）"

info "源码树: $TREE"
info "仓库根: $REPO_ROOT"
info "开关: turboacc=$DIY_TURBOACC upnp=$DIY_UPNP wifi_on=$DIY_WIFI_ON force_kernel_patch=$DIY_FORCE_KERNEL_PATCH"

# ---------------------------------------------------------------- 1. 准备 .config
# sync-overlay.sh：TYFZA1_CONFIG 非空→覆盖；为空且 .config 非空→保留。
# 所以 workflow 的 config_file 必须留空，DIY 写入的 .config 才会被保留。
if [ -n "$DIY_CONFIG" ]; then
  [ -f "$REPO_ROOT/$DIY_CONFIG" ] || die "找不到指定配置 $REPO_ROOT/$DIY_CONFIG"
  cp "$REPO_ROOT/$DIY_CONFIG" "$TREE/.config"
  info "已写入自定义配置 $DIY_CONFIG"
fi
[ -s "$TREE/.config" ] || die ".config 为空。请用 DIY_CONFIG 提供基线，或在调用前生成 .config"

# 强制锁定 target / 设备（同步防重复）
sed -i -e '/^CONFIG_TARGET_rtl9617c=/d' \
       -e '/^CONFIG_TARGET_rtl9617c_generic=/d' \
       -e '/^#\? *CONFIG_TARGET_rtl9617c_generic_DEVICE_/d' "$TREE/.config"
printf '%s\n' \
  'CONFIG_TARGET_rtl9617c=y' \
  'CONFIG_TARGET_rtl9617c_generic=y' \
  'CONFIG_TARGET_rtl9617c_generic_DEVICE_tianyi_tyfza1=y' >> "$TREE/.config"
for sym in CONFIG_VERSION_FILENAMES CONFIG_VERSION_CODE_FILENAMES; do
  sed -i -e "/^${sym}=/d" -e "/^# ${sym} is not set$/d" "$TREE/.config"
  printf '# %s is not set\n' "$sym" >> "$TREE/.config"
done
info "已锁定 target/设备"

# 写 .config 的小工具（先删后写，避免自相矛盾）
force_pkg() {
  local sym
  for sym in "$@"; do
    sed -i -e "/^CONFIG_PACKAGE_${sym}=/d" \
           -e "/^# CONFIG_PACKAGE_${sym} is not set$/d" "$TREE/.config"
    printf 'CONFIG_PACKAGE_%s=y\n' "$sym" >> "$TREE/.config"
  done
}
disable_pkg() {
  local sym
  for sym in "$@"; do
    sed -i -e "/^CONFIG_PACKAGE_${sym}=/d" \
           -e "/^# CONFIG_PACKAGE_${sym} is not set$/d" "$TREE/.config"
    printf '# CONFIG_PACKAGE_%s is not set\n' "$sym" >> "$TREE/.config"
  done
}

# 可选：改默认 LAN IP
if [ -n "$DIY_LAN_IP" ] && [ "$DIY_LAN_IP" != "192.168.1.1" ]; then
  CFG_GEN="$TREE/package/base-files/files/bin/config_generate"
  if [ -f "$CFG_GEN" ]; then
    sed -i "s/192\.168\.1\.1/${DIY_LAN_IP}/g" "$CFG_GEN"
    info "默认 LAN IP -> $DIY_LAN_IP"
  else
    warn "未找到 config_generate，跳过改 LAN IP"
  fi
fi

# ---------------------------------------------------------------- 2. UPnP
# miniupnpd + luci-app-upnp 都在官方 packages / luci feed 中。
# prepare_luci_feeds.sh 会按 .config 里的 =[ym] 自动 feeds install，
# 但这里显式 install 一次更稳（幂等）。
if [ "$DIY_UPNP" = 1 ]; then
  ( cd "$TREE" && ./scripts/feeds install miniupnpd luci-app-upnp \
      luci-i18n-upnp-zh-cn 2>/dev/null ) || true
  force_pkg miniupnpd luci-app-upnp luci-i18n-upnp-zh-cn
  info "UPnP 已就位（miniupnpd + luci-app-upnp，默认 disabled=0，需在 LuCI 启用服务）"
else
  disable_pkg miniupnpd luci-app-upnp luci-i18n-upnp-zh-cn
  info "UPnP 已关闭"
fi

# ---------------------------------------------------------------- 3. TurboACC
# --no-sfe：上游已有原生 flowtable 硬件加速，再叠 SFE 抢同一条路径。
#
# 【内核补丁冲突说明 —— 编译失败根因】
# 官方 add_turboacc.sh 会向 target/linux/generic/hack-<内核版本>/ 注入 952 补丁，
# 该补丁是 2015 年针对老内核写的 conntrack 多注册者实现（nf_conntrack_chain）。
# 注意：官方脚本里 952 的 cp 在 `if NO_SFE=false` 判断之外，即使 --no-sfe 也会注入，
# 且给检测到的每个内核版本（这里 6.12 与 6.18）都注入。
# 本上游锁定内核 6.18.55，在 6.18 内核 prepare 阶段该补丁上下文对不上 →
# 编译在 target/linux 阶段失败（Hunk FAILED）。
# 现代内核（>= 5.x）已原生支持 conntrack 多注册者，无需该老补丁。
#
# 【重要：无条件清除】
# 本脚本在官方脚本跑完后【无条件】清除这些内核补丁，不再受任何外部开关影响。
# 原因：上一版用 DIY_KERNEL_PATCH 开关（默认 0），但 workflow 误传 1 时补丁被保留，
# 导致重复出现 target/linux 编译失败。为避免此类误操作，改成强制清除、脚本自治。
# 仅当明确设 DIY_FORCE_KERNEL_PATCH=1（排障）时才保留官方行为。
# fullcone 依赖的 CONFIG 由 nft-fullcone 的 KCONFIG 在编译期提供。
if [ "$DIY_TURBOACC" = 1 ]; then
  rm -rf "$TREE/package/turboacc"
  curl -fsSL --retry 3 --max-time 120 \
    https://raw.githubusercontent.com/chenmozhijin/turboacc/luci/add_turboacc.sh \
    -o /tmp/add_turboacc.sh || die "下载 add_turboacc.sh 失败"
  ( cd "$TREE" && bash /tmp/add_turboacc.sh --no-sfe )
  rm -f /tmp/add_turboacc.sh
  [ -d "$TREE/package/turboacc" ] || die "TurboACC 装载失败（package/turboacc 不存在）"

  # 无条件清除官方脚本注入的 952/613/953 内核补丁（老补丁，与 6.18 内核冲突）。
  # 官方脚本会给每个检测到的内核版本都放一份，所以按通配清理所有版本。
  # 只有显式 DIY_FORCE_KERNEL_PATCH=1（排障）才跳过清除、保留官方行为。
  if [ "$DIY_FORCE_KERNEL_PATCH" != 1 ]; then
    removed=0
    for p in "$TREE"/target/linux/generic/hack-*/952-*conntrack*.patch \
             "$TREE"/target/linux/generic/pending-*/613-*tcp_window*.patch \
             "$TREE"/target/linux/generic/hack-*/953-*shortcut-fe*.patch; do
      [ -f "$p" ] && { rm -f "$p"; removed=$((removed + 1)); }
    done
    # 官方脚本还会向 config-<ver> 追加 "# CONFIG_NF_CONNTRACK_CHAIN_EVENTS is not set"
    # 之类行；清掉避免与 nft-fullcone KCONFIG 的 =y 冲突。
    for cf in "$TREE"/target/linux/generic/config-[0-9]*; do
      [ -f "$cf" ] || continue
      sed -i -e '/^#\? *CONFIG_NF_CONNTRACK_CHAIN_EVENTS /d' \
             -e '/^#\? *CONFIG_SHORTCUT_FE /d' "$cf"
    done
    # nft-fullcone 的 KCONFIG 写着 CONFIG_NF_CONNTRACK_CHAIN_EVENTS=y，
    # 但该符号由 952 补丁引入；补丁移除后内核 Kconfig 无此符号，defconfig 会忽略。
    # 显式去掉这一行更干净，避免个别 OpenWrt 版本对未知 KCONFIG 符号报错。
    NFT_MK="$TREE/package/turboacc/nft-fullcone/Makefile"
    if [ -f "$NFT_MK" ]; then
      sed -i '/CONFIG_NF_CONNTRACK_CHAIN_EVENTS/d' "$NFT_MK"
    fi
    info "已无条件清除 $removed 个 TurboACC 老内核补丁（走内核原生 conntrack 多注册者，避免 6.18 Hunk FAILED）"
  else
    warn "DIY_FORCE_KERNEL_PATCH=1：保留官方 952 内核补丁——已知会导致 6.18 target/linux 编译失败，仅供排障"
  fi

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

  # ---- 补丁保护：sync-overlay.sh 会 cp 4 条 firewall4/netifd host-patch。
  # TurboACC 替换 firewall4 后上下文可能对不上，编译 firewall4 时才报 patch 失败。
  # 幂等 guard：用 .diy-turboacc-active 标记跳过那一块 cp。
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
# 块结束：120-netifd-interface-topology.patch 的目标行（cp 语句占两行，结束在第二条）
end = next((i for i, l in enumerate(lines[start:], start)
            if '120-netifd-interface-topology.patch' in l and 'cp ' not in l), None)
if end is None:
    print('NOEND'); sys.exit(0)
lines.insert(start, 'if [ ! -e "$TREE/.diy-turboacc-active" ]; then # DIY-TURBOACC-GUARD')
lines.insert(end + 2, 'fi # DIY-TURBOACC-GUARD')
open(path, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
print('GUARDED')
PYEOF
  grep -q 'DIY-TURBOACC-GUARD' "$REPO_ROOT/port/scripts/sync-overlay.sh" \
    && info "sync-overlay.sh 已加 TurboACC 补丁保护（跳过 4 条 firewall4/netifd patch cp）" \
    || warn "guard 注入失败（上游 sync-overlay.sh 结构变了？）编译 firewall4 时留意 patch 报错"
else
  disable_pkg luci-app-turboacc
  rm -f "$TREE/.diy-turboacc-active"
  info "TurboACC 已关闭"
fi

# ---------------------------------------------------------------- 4. 开机默认开启无线
# 上游 image/Makefile 的 DEVICE_PACKAGES 已含无线包，这里保证 .config 也显式选中。
# 关键：OpenWrt 首次启动时 /etc/config/wireless 由 mac80211.uc 生成，
# wifi-device 的 disabled 默认是 1（关闭）。用 uci-defaults 脚本在首次开机
# 把 2.4G/5G 的 disabled 显式设为 0，实现"开机默认开启无线"。
# 该脚本必须写进 overlay 源（不是源码树副本），否则会被 sync-overlay 的
# rsync --delete 冲掉。
WLAN_PKGS="kmod-rtl-ax-ap wpad-mbedtls wifi-scripts wireless-regdb iw iwinfo"
if [ "$DIY_WIFI_ON" = 1 ]; then
  force_pkg $WLAN_PKGS
  UAV_DIR="$REPO_ROOT/port/overlay/target/linux/rtl9617c/base-files/etc/uci-defaults"
  mkdir -p "$UAV_DIR"
  install -m 0755 "$REPO_ROOT/files/99-tyfza1-diy-wireless-on" \
                 "$UAV_DIR/99-tyfza1-diy-wireless-on"
  grep -q 'DIY-WIFI-ON' "$UAV_DIR/99-tyfza1-diy-wireless-on" \
    && info "已注入开机开启无线 uci-defaults（disabled=0），并确保无线包编入" \
    || die "无线 uci-defaults 注入失败"
else
  rm -f "$REPO_ROOT/port/overlay/target/linux/rtl9617c/base-files/etc/uci-defaults/99-tyfza1-diy-wireless-on"
  info "开机默认开启无线：已关闭（沿用上游默认，radio 默认 disabled=1）"
fi

# ---------------------------------------------------------------- 5. 收尾
info "DIY 注入完成。接下来 build.sh -> sync-overlay -> prepare_luci_feeds -> make defconfig"
cat <<'EOF'

自检清单（编译后可在固件里核对）：
  1) LuCI「网络 -> 无线」：2.4G / 5G 两个 SSID 默认为「启用」且无加密开放
     （TYFZA1-2.4G / TYFZA1-5G，encryption=none，无密码）
  2) LuCI「服务 -> TurboACC 网络加速」：BBR / flow offload / FULLCONE 可用
  3) LuCI「服务 -> UPnP」：miniupnpd 已安装（默认未启用，需在界面勾选开启）
  4) rootfs.squashfs 硬上限 33648640 字节；若超限，先关 UPnP 或 TurboACC fullcone
  5) 无线驱动是 overlay 私有驱动，刷机后无法用 apk add 补装，务必编译期编入
  6) 老 952/613/953 内核补丁已无条件清除（不受外部开关影响），避免 6.18 Hunk FAILED；
     若仍编译失败，用 verbose_build=true 重跑拿到 V=s 详细日志再定位
EOF
