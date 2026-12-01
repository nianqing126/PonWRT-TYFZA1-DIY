# PonWRT-TYFZA1 DIY 云编译项目

基于上游 [LeoooChen/PonWRT-TYFZA1](https://github.com/LeoooChen/PonWRT-TYFZA1)（`main` / 0.9.1-beta）的云编译改造层，只做**构建期注入**，不改上游源码逻辑。集成两个上游没有的功能：

| 功能 | 实现方式 | 开关 |
| :--- | :--- | :--- |
| **TurboACC 网络加速** | `chenmozhijin/turboacc` 官方 `add_turboacc.sh --no-sfe`，BBR + flow offload + fullcone（保留官方 952 内核补丁）；给 `sync-overlay.sh` 打幂等 guard 跳过 firewall4/netifd 补丁冲突 | `DIY_TURBOACC=1` |
| **UPnP** | 官方 feeds 的 `miniupnpd` + `luci-app-upnp` + 中文包 | `DIY_UPNP=1` |

> **WiFi 无需 DIY**：上游 0.9.1-beta 更新日志已明确「双频 Wi-Fi 默认开启」——全新安装或恢复出厂后，`PonWRT-2.4G` / `PonWRT-5G` 均默认启用，WPA2，初始密码 `88888888`。因此本项目**不再**注入任何开机开启/改加密的 uci-defaults，无线行为完全沿用上游默认。保留配置升级会沿用已有无线设置。

另有一项**编译修复**（非可选功能）：补齐上游 `config-6.18` 漏写的 `CONFIG_LEDS_TRIGGER_TYFZA1_USB=m`，这是之前 `target/linux` 阶段编译失败的根因（详见第三节）。

## 一、文件结构

```text
.
├── .github/workflows/build-release.yml   # 云编译工作流（在原版基础上加 DIY 步骤）
├── diy-part.sh                           # 核心注入脚本（补内核符号 / TurboACC / UPnP）
└── configs/
    ├── feeds.conf                        # 需从上游复制过来（见下）
    └── tyfza1-diy.config                 # DIY 基线 .config
```

> 相比早期版本已移除 `files/99-tyfza1-diy-wireless-on`（开机开启无线脚本）及所有相关开关——上游已原生默认开启 WiFi，无需再改。

## 二、搭建步骤

### 1. 准备仓库

本项目是**增量层**，不含上游源码。两种用法：

**方式 A（推荐）：直接用修改版仓库**
基于 `papatuoni/PonWRT-TYFZA1` 的 `diy` 分支，它已是原版的 fork、把 DIY 文件放好了，且其脚本已验证能编译成功。本项目的文件可直接替换该分支对应文件。

**方式 B：自己 Fork 原版**
1. Fork <https://github.com/LeoooChen/PonWRT-TYFZA1>。
2. 把本项目的文件覆盖/复制进 fork：
   - `.github/workflows/build-release.yml`（替换同名文件）
   - `diy-part.sh`（放仓库根，`chmod +x`）
   - `configs/tyfza1-diy.config`
3. 从上游复制 `configs/feeds.conf` 到你的 fork（本项目未内置，因为跟随上游锁定版本）：
   ```sh
   curl -fsSL https://raw.githubusercontent.com/LeoooChen/PonWRT-TYFZA1/main/configs/feeds.conf \
     -o configs/feeds.conf
   ```
4. 在仓库 **Actions** 页启用工作流，跑 **Run workflow**，按需切换 TurboACC / UPnP 开关。

### 2. 触发编译

- 手动：Actions → Build TYFZA1 firmware (DIY) → Run workflow，可勾选 `diy_turboacc` / `diy_upnp` / `verbose_build`。
- 标签：`git tag v0.9.1-diy1 && git push origin v0.9.1-diy1`（tag 须指向本次构建的 commit）。

**排障专用开关**：
- `verbose_build=true`：编译时通过 `MAKEFLAGS=V=s` 把详细模式传给**每一层** make（早先的 `export V=s` 会被 OpenWrt 的递归 make 丢掉，所以诊断抓不到细节），日志会非常大。**只在排障时开**。
- 每次构建会自动清理上一次的 DIY 残留（旧 TurboACC 包、guard 注入、补写的 LED 符号、标记文件），并用 `git checkout` 还原 overlay config，防止重复注入/替换错误。

编译产物在 Releases 和 Artifacts → `firmware-and-build-log`。

## 三、编译失败根因与修复（重要）

### 1）`target/linux` 阶段编译失败 —— 内核符号缺失（已修正）

之前两次在 `target/linux` 阶段编译失败，我一度归因于 TurboACC 的 952 conntrack 老补丁，并做了"无条件清除内核补丁"的处理——**这是误判**。对比 `papatuoni/PonWRT-TYFZA1` 的成功构建（它保留 952 补丁、发布了带 `sysupgrade.bin` 的固件，且两边 `sources.lock.json` 完全相同，均为 6.18.55）证明：**952 补丁不是根因**。

真正的根因是**上游 `config-6.18` 漏了一个内核符号**：

- `port/overlay/target/linux/rtl9617c/patches-6.18/209-native-leds.patch` 引入 tristate 符号 `LEDS_TRIGGER_TYFZA1_USB`；
- 但 `config-6.18` 里没写这个符号 → 非交互 `make defconfig/syncconfig` 撞 `(LEDS_TRIGGER_TYFZA1_USB) [N/m/?] (NEW)` → `make[7]: syncconfig Error 1`；
- 表现为：工具链编译几十分钟全部成功后，进入 `target/linux` 阶段约 20 秒快速失败——和两次日志现象完全吻合。

**修复**（`diy-part.sh` 第 1b 段）：用幂等的 `add_kconfig_m()` 把 `CONFIG_LEDS_TRIGGER_TYFZA1_USB=m` 写进【仓库根的 overlay 源】`port/overlay/target/linux/rtl9617c/config-6.18`（同时写源码树副本以便本地直接 make）。

- **必须写 overlay 源**：`sync-overlay.sh` 用 `rsync -a --delete port/overlay/.../rtl9617c/ $TREE/target/linux/rtl9617c/`，只改源码树副本会被冲掉。
- **填 `=m` 而非 `=n`**：`kmod-tyfza1-usb-led` 的 `FILES` 指向 `ledtrig-tyfza1-usb.ko`，填 `n` 不生成 `.ko`、但包又被选中 → 打包失败。

同时**回退**了上一版"无条件清除 952/613/953 内核补丁"的逻辑，改为与已验证成功的 papatuoni 配置一致：保留官方脚本原样注入。

### 2）编译成功却被自检误报（已修正）

一次构建里 `build.sh` 已完整跑完（`sysupgrade.bin` 落盘、`rtl_ax_ap.ko` 与 `miniupnpd-nftables-2.3.11-r1.apk` 均生成），但 `Verify DIY packages` 步骤判失败，根因是自检把符号写死了：

- `kmod-*` 内核模块在 `.config` 里是 `=m`，自检却查 `=y`；
- `miniupnpd` 采用 variant 机制，实际符号是 `CONFIG_PACKAGE_miniupnpd-nftables=y`，没有裸的 `CONFIG_PACKAGE_miniupnpd=y`。

修复：自检改用「符号前缀 + 变体后缀」正则 `^CONFIG_PACKAGE_<sym>(-...)?=[ym]$`，只认选中形式、排除 `is not set`，并接受模块 `=m`。判据以"符号是否选中"为主，apk 产物仅作提示（内建/合并变体时可能没有独立 apk）。

> 本次改动移除了无线相关自检（`kmod-rtl-ax-ap` / `wifi-scripts` / 无线脚本）——这些已由上游默认开启 WiFi 保证，不再属于 DIY 注入范围。

## 四、两个功能是怎么集成进去的

### TurboACC

`diy-part.sh` 第 3 段：下载官方一键脚本并 `--no-sfe`（上游 0.9.x 已有原生 flowtable，叠 SFE 会抢同一条路径），然后写入：

```sh
CONFIG_PACKAGE_luci-app-turboacc=y
CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_BBR_CCA=y
CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_OFFLOADING=y
CONFIG_PACKAGE_luci-app-turboacc_INCLUDE_NFT_FULLCONE=y
# SHORTCUT_FE 三项显式关闭
```

关键点：TurboACC 会**替换** `package/network/config/firewall4`，而上游 `sync-overlay.sh` 会往 firewall4/netifd 塞 4 条 host-patch，替换后上下文对不上会在编译 firewall4 时报 patch 失败。脚本用 Python 给 `sync-overlay.sh` 注入一个幂等 guard：

```sh
if [ ! -e "$TREE/.diy-turboacc-active" ]; then
  ... 原来的 4 条 patch cp ...
fi # DIY-TURBOACC-GUARD
```

标记文件 `.diy-turboacc-active` 存在即跳过，避免冲突。fullcone（FULLCONE NAT）随之编入，在 LuCI 勾选开启即可生效；`--no-sfe` 不影响 fullcone。

### UPnP

第 2 段：`feeds install miniupnpd luci-app-upnp luci-i18n-upnp-zh-cn` + `force_pkg` 写进 `.config`。`prepare_luci_feeds.sh` 会按 `.config` 的 `=y` 自动 install，这里显式装一次更稳。miniupnpd 默认 `enabled=0`，刷机后在 LuCI「服务 → UPnP」勾选启用即可（未默认开启服务是出于安全）。

## 五、上游版本更新后如何跟进

上游从 0.9.0-beta 更新到 0.9.1-beta 时，DIY 层仍能工作，因为两个功能都是**构建期注入**，不依赖上游源码内部实现。跟进步骤：

1. **同步基础文件**：从上游 main 重新拉取 `configs/feeds.conf`、`port/scripts/sync-overlay.sh`、各 `scripts/test_*.py`（若上游新增了校验脚本，workflow 的 Verify 段相应补齐）。
2. **更新基线 config**：`configs/tyfza1-diy.config` 的 target / 内核 / 设备包段对齐上游新的 `tyfza1-boot.config`。
3. **核对适配点**（重新集成的关键）：
   - **内核符号**：检查上游 `config-6.18` 是否已补 `CONFIG_LEDS_TRIGGER_TYFZA1_USB`。若已补，脚本里的 `add_kconfig_m()` 会幂等跳过；若上游改用其它内核版本文件名（如 `config-6.19`），需同步更新 `KC_REL`。
   - **TurboACC guard 定位串**：脚本靠 `mkdir -p "$TREE/package/network/config/firewall4/patches"` 和 `120-netifd-interface-topology.patch` 定位插入点。若上游 `sync-overlay.sh` 改了这两处，guard 会打印 `NOBLOCK`/`NOEND` 并跳过 → 编译 firewall4 可能报 patch 失败。届时按新文本更新 Python 段的两个匹配串。
4. **重新打 tag 触发编译**，按下方清单自检。

> WiFi 由上游负责，无需跟进——只要上游保持"默认开启 WiFi"这一行为（0.9.1-beta 更新日志已确认），DIY 层无需任何无线相关改动。

> 最省事的做法：直接 fork `papatuoni/PonWRT-TYFZA1`，上游更新后在该 fork 上 `git fetch upstream && git rebase upstream/main diy`，冲突通常只在 workflow 文件；DIY 文件基本不用改。

## 六、编译后自检清单

1. **无线**：LuCI → 网络 → 无线，`PonWRT-2.4G` / `PonWRT-5G` 默认启用（上游 0.9.1-beta 行为，WPA2 密码 `88888888`）。
2. **TurboACC**：LuCI → 服务 → TurboACC 网络加速，BBR / 软件 flow offload / FULLCONE 可用；SFE 未启用。
3. **UPnP**：LuCI → 服务 → UPnP，miniupnpd 已安装（默认未启用，勾选开启）。
4. **内核符号**：`port/overlay/target/linux/rtl9617c/config-6.18` 末行有 `CONFIG_LEDS_TRIGGER_TYFZA1_USB=m`（workflow 的 Verify 已拦截）。
5. **体积**：`rootfs.squashfs` ≤ 33648640 字节；超限先关 UPnP 或 TurboACC fullcone，或裁剪 tcpdump。

## 七、注意事项

- **TurboACC + UPnP 的 firewall4**：两者都改 firewall 相关配置。guard 跳过了上游 firewall4 host patch，若你用到依赖这些 patch 的 VLAN/拓扑功能，需要评估取舍。
- **rootfs 硬上限**：这台机器 rootfs 上限约 32 MiB，塞满插件容易超。DIY 两件套加起来有一定体积，超了按开关逐个关。
- **内存**：512M 颗粒 / 可见约 442 MiB / 无 swap。TurboACC 与 UPnP 常驻占用都很小，不构成压力。
- **语言/许可**：遵循上游 GPL-2.0。
