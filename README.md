# PonWRT-TYFZA1 DIY 云编译项目

基于上游 [LeoooChen/PonWRT-TYFZA1](https://github.com/LeoooChen/PonWRT-TYFZA1)（`main` / 0.9.x）的云编译改造层，只做**构建期注入**，不改上游源码逻辑。集成三个上游没有的功能：

| 功能 | 实现方式 | 开关 |
| :--- | :--- | :--- |
| **TurboACC 网络加速** | `chenmozhijin/turboacc` 官方 `add_turboacc.sh --no-sfe`，BBR + flow offload + fullcone；给 `sync-overlay.sh` 打幂等 guard 跳过 firewall4/netifd 补丁冲突 | `DIY_TURBOACC=1` |
| **UPnP** | 官方 feeds 的 `miniupnpd` + `luci-app-upnp` + 中文包 | `DIY_UPNP=1` |
| **开机默认开启无线** | 往 overlay 注入 uci-defaults，首次开机把 2.4G/5G 的 `disabled` 显式置 0 | `DIY_WIFI_ON=1` |

> 上游原本已把 SSID（`TYFZA1-2.4G` / `TYFZA1-5G`，密码 `88888888`）和 country=CN 写进 `board.d/03_wireless`，但无线 radio 的 `disabled` 默认仍是 1（关闭）。本项目补的正是"开机自动把 disabled 改成 0"这一步。

## 一、文件结构

```text
.
├── .github/workflows/build-release.yml   # 云编译工作流（在原版基础上加 DIY 步骤）
├── diy-part.sh                           # 核心注入脚本（TurboACC / UPnP / WiFi）
├── configs/
│   ├── feeds.conf                        # 需从上游复制过来（见下）
│   └── tyfza1-diy.config                 # DIY 基线 .config
└── files/
    └── 99-tyfza1-diy-wireless-on         # 开机开启无线的 uci-defaults 脚本
```

## 二、搭建步骤

### 1. 准备仓库

本项目是**增量层**，不含上游源码。两种用法：

**方式 A（推荐）：直接用修改版仓库**
基于 `papatuoni/PonWRT-TYFZA1` 的 `diy` 分支，它已经是原版的 fork，并把 DIY 文件放好了。本项目的文件可直接替换该分支对应文件。

**方式 B：自己 Fork 原版**
1. Fork <https://github.com/LeoooChen/PonWRT-TYFZA1>。
2. 把本项目的 4 个文件覆盖/复制进 fork：
   - `.github/workflows/build-release.yml`
   - `diy-part.sh`（放仓库根，`chmod +x`）
   - `configs/tyfza1-diy.config`
   - `files/99-tyfza1-diy-wireless-on`
3. 从上游复制 `configs/feeds.conf` 到你的 fork（本项目未内置，因为跟随上游锁定版本）：
   ```sh
   curl -fsSL https://raw.githubusercontent.com/LeoooChen/PonWRT-TYFZA1/main/configs/feeds.conf \
     -o configs/feeds.conf
   ```
4. 在仓库 **Actions** 页启用工作流，跑 **Run workflow**，按需切换三个 DIY 开关。

### 2. 触发编译

- 手动：Actions → Build TYFZA1 firmware (DIY) → Run workflow，可勾选 `diy_turboacc` / `diy_upnp` / `diy_wifi_on`。
- 标签：`git tag v0.9.1-diy1 && git push origin v0.9.1-diy1`（tag 须指向本次构建的 commit）。

编译产物在 Releases 和 Artifacts → `firmware-and-build-log`。

## 三、三个功能是怎么集成进去的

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

标记文件 `.diy-turboacc-active` 存在即跳过，避免冲突。

### UPnP

第 2 段：`feeds install miniupnpd luci-app-upnp luci-i18n-upnp-zh-cn` + `force_pkg` 写进 `.config`。`prepare_luci_feeds.sh` 会按 `.config` 的 `=y` 自动 install，这里显式装一次更稳。miniupnpd 默认 `enabled=0`，刷机后在 LuCI「服务 → UPnP」勾选启用即可（未默认开启 UPnP 服务是为了安全）。

### 开机默认开启无线

第 4 段：`install` Scripts 到 overlay 源目录：

```text
port/overlay/target/linux/rtl9617c/base-files/etc/uci-defaults/99-tyfza1-diy-wireless-on
```

必须写进 **overlay 源**，不能只改 `sources/openwrt` 里的副本——`sync-overlay.sh` 用 `rsync --delete` 会把副本改动冲掉。该脚本在首次开机时把所有 `wifi-device` 和 `default_radio*` 的 `disabled` 设为 0，再 `wifi up`。uci-defaults 执行完会自删，所以用户之后手动关无线不会被覆盖。

## 四、上游版本更新后如何跟进

上游从 0.9.0-beta 更新到 0.9.1-beta 时，DIY 层仍能工作，因为三个功能都是**构建期注入**，不依赖上游源码内部实现。跟进步骤：

1. **同步基础文件**：从上游 main 重新拉取 `configs/feeds.conf`、`port/scripts/sync-overlay.sh`、各 `scripts/test_*.py`（若上游新增了校验脚本，workflow 的 Verify 段相应补齐）。
2. **更新基线 config**：`configs/tyfza1-diy.config` 的 target / 内核 / 设备包段对齐上游新的 `tyfza1-boot.config`。
3. **核对三个适配点**（这是重新集成的关键）：
   - **TurboACC guard 的定位字符串**：脚本靠 `mkdir -p "$TREE/package/network/config/firewall4/patches"` 和 `120-netifd-interface-topology.patch` 定位插入点。若上游 `sync-overlay.sh` 改了这两处，guard 会打印 `NOBLOCK`/`NOEND` 并跳过 → 编译 firewall4 可能报 patch 失败。届时按新文本更新 Python 段的两个匹配串。
   - **ip-tiny/ip-full 冲突**：上游 compat 现已自带 `CONFIG_PACKAGE_ip-full=y`，本项目不含 OpenClash，不会触发该冲突；若你额外加 OpenClash 需自行处理。
   - **uci-defaults 路径**：无线脚本依赖 `port/overlay/.../base-files/etc/uci-defaults/` 目录，若上游改目录结构需同步。
4. **重新打 tag 触发编译**，按下方清单自检。

> 最省事的做法：直接 fork `papatuoni/PonWRT-TYFZA1`，上游更新后在该 fork 上 `git fetch upstream && git rebase upstream/main diy`，冲突通常只在 workflow 文件；三个 DIY 文件基本不用改。

## 五、编译后自检清单

1. **无线**：LuCI → 网络 → 无线，2.4G / 5G 两个 SSID 状态为"启用"（首次开机自动开启）。
2. **TurboACC**：LuCI → 服务 → TurboACC 网络加速，BBR / 软件 flow offload / FULLCONE 可用；SFE 未启用。
3. **UPnP**：LuCI → 服务 → UPnP，miniupnpd 已安装（默认未启用，勾选开启）。
4. **体积**：`rootfs.squashfs` ≤ 33648640 字节；超限先关 UPnP 或 TurboACC fullcone，或裁剪 tcpdump。
5. **驱动**：无线驱动是 overlay 私有驱动，刷机后无法 `apk add` 补装，务必编译期编入（workflow 的 Verify DIY packages 已拦截）。

## 六、注意事项

- **TurboACC + UPnP 的 firewall4**：两者都改 firewall 相关配置。guard 跳过了上游 firewall4 host patch，若你用到依赖这些 patch 的 VLAN/拓扑功能，需要评估取舍。
- **rootfs 硬上限**：这台机器 rootfs 上限约 32 MiB，塞满插件容易超。DIY 三件套加起来有一定体积，超了按开关逐个关。
- **内存**：512M 颗粒 / 可见约 442 MiB / 无 swap。TurboACC 与 UPnP 常驻占用都很小，不构成压力。
- **语言/许可**：遵循上游 GPL-2.0。
