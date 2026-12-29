# Tailscale Rust 路由器版 · OpenWrt

这是一个面向 256 MB / 512 MB 内存 OpenWrt 路由器的非官方项目，以 [GeiserX/tailscaled-rs](https://github.com/GeiserX/tailscaled-rs) 为守护进程基础，使用 [GeiserX/tailscale-rs](https://github.com/GeiserX/tailscale-rs) 引擎。在 Redmi AX6 上，原有 Go 版 `tailscaled` 约占 27 MB 存储，空闲时仍占用约 22.6 MiB 的 RSS 与 Swap。本项目针对路由器的常驻内存、闪存空间和子网转发做了优化。

## Redmi AX6 实测

| 指标 | 原 Go 版 | Rust 路由器版 |
| --- | ---: | ---: |
| 守护进程二进制 | 约 27.4 MB | 约 8.15 MB（缩小约 70%） |
| VmRSS | 15,892 KiB（约 15.5 MiB） | 约 8.8 MiB |
| RssAnon | 未记录 | 约 2.45 MiB |
| VmSwap | 7,296 KiB（约 7.1 MiB） | 0 KiB |
| 空闲线程数 | 未记录 | 1 |
| IPv6 直连 | 支持 | 支持，已验证低延迟直连 |

内存是单台设备的空闲采样，会随对端数、流量和系统压力变化。阻塞任务可能临时增加线程数。直连取决于两端 IPv6 连通性与防火墙。

## 实现与补丁

- **常驻内存与体积。** `TAILNETD_NO_MLOCK=1` 跳过进程内存锁定，`TAILNETD_RUNTIME=current_thread` 启用单线程 Tokio，限制阻塞池并快速回收空闲线程。[zstd 补丁](patches/engine-release-zstd-context.patch) 按帧释放解压上下文。路由器构建采用静态 musl 和体积优化，链接时裁剪约 2.08 MB 的 `.eh_frame` 等展开段，不使用 UPX。
- **子网路由。** [本地路由排除补丁](patches/engine-exclude-local-routes.patch) 防止 table 52 接管本机发布的 LAN 或与直连网段重叠的路由。[入站子网补丁](patches/engine-tun-inbound-subnets.patch) 将发往已批准子网的流量交给内核 TUN。
- **双栈与端点。** `TAILNETD_ENABLE_IPV6=1` 启用 IPv6 underlay。[端点补丁](patches/engine-seed-control-endpoints.patch) 让新控制会话带上已发现的端点，[诊断补丁](patches/engine-trace-endpoint-updates.patch) 记录端点更新。
- **透明代理兼容。** 以 `tailscaled` 为实际可执行文件名，并设置 `TAILNETD_THREAD_NAME=tailscaled`，以匹配 dae / Honk 中已有的 `pname(tailscaled)` 直连规则。
- **OpenWrt 集成。** `procd` 管理服务，UCI 保存配置，LuCI 显示运行状态并支持开关。保留 `tailscaled` / `tailscale` 命令入口，自动同步 fw4 zone、转发和 LAN 到 Tailnet 的源地址转换规则。

## 安装发布包

从 [GitHub Releases](https://github.com/acgq/tailscale-openwrt/releases) 下载本机软件包管理器对应的包及 `SHA256SUMS`，在可信的电脑或路由器上核对校验值。支持 ARM64（`aarch64_cortex-a53`、`aarch64_generic`）及 `x86_64`，以 `opkg print-architecture` 或 `apk --print-arch` 为准。必须匹配实际固件的软件包架构，而非仅凭 CPU 型号判断。建议从 LAN SSH 操作，先阅读下方迁移说明。

- **opkg（例如 OpenWrt 24.10）**：下载 `tailscale-openwrt_<version>_<arch>.ipk`，可选同版本 `luci-app-tailscale-openwrt_<version>_all.ipk`。使用 `opkg install ./tailscale-openwrt_...ipk`，需要 LuCI 时再安装对应的 LuCI IPK。
- **apk（OpenWrt 25.12+）**：下载 `tailscale-openwrt_<version>_<arch>.apk`，可选同版本 `luci-app-tailscale-openwrt_<version>_noarch.apk`。本项目独立发布包未由固件仓库签名，核对发布页的 SHA256 后，对这些明确指定的本地文件执行 `apk add --allow-untrusted ./tailscale-openwrt_...apk`，需要 LuCI 时一并指定同版本 LuCI APK。不要关闭全局签名校验或强制覆盖文件。IPK 与 APK 不能混装。

APK 元数据使用 OpenWrt 兼容的版本号，例如发布标签 `v0.72.0-openwrt.5` 对应 APK 版本 `0.72.0-r5`。不再提供直接解包到系统的 tar 安装方式。

### 迁移与启动

先在设备外私密备份 `/etc/config/tailscale`、`/etc/config/firewall`、`/etc/tailscale` 和 `/etc/tailnetd`（存在时），记录原包版本、服务状态及路由批准情况。Go 与 Rust 的认证状态不通用，勿互相覆盖。之前手动解包安装的用户须按操作手册停服务、移走原来未被包管理器拥有的程序/服务文件后再安装本地 IPK/APK；已有 Go 或其他 LuCI 包应通过原包管理器卸载冲突包，不要强制覆盖。升级 Rust 包前从 LAN 停止现有 daemon，LuCI 与核心包同时升级为相同版本。

首次安装默认关闭；包安装不自动改变转发规则。核对 LAN/WAN 区域和 UCI 配置后手动启用并启动，具体见 [操作手册](openwrt/README-openwrt.md#general-installation-and-migration)。升级后按事先记录的状态恢复启用和运行状态。通过 `tailscale up` 登录（已认证的 Rust 状态无需重新登录）。

## 构建、部署与回滚

在装有 Docker 的构建机运行 [`openwrt/build-router.sh`](openwrt/build-router.sh)，生成 ARM64 静态 musl 二进制到 `openwrt/dist/`。在 x86-64 Linux 构建机上用 `openwrt/fetch-apk-host.sh` 下载并校验固定版本的 OpenWrt ImageBuilder 工具，设置 `APK_HOST` 指向其 `staging_dir/host` 后运行 `openwrt/package-release.sh` 同时生成 IPK 和 APK。构建脚本在独立的工作目录应用引擎补丁，根目录 Cargo 清单和锁文件沿用上游。

按 [OpenWrt 操作手册](openwrt/README-openwrt.md) 备份、试运行、安装和验证。上游同步使用 `git fetch upstream && git rebase upstream/main`，更新引擎固定版本时需检查补丁能否重放并重新构建。恢复使用实际设备保存的备份或原软件包，不依赖某台 AX6 的固定恢复脚本。

## 许可证与致谢

项目主体采用 [BSD-3-Clause](LICENSE)。感谢 GeiserX、两个 Rust 上游项目的贡献者和 Tailscale Inc.。LuCI 集成参考 [GuNanOvO/openwrt-tailscale](https://github.com/GuNanOvO/openwrt-tailscale)，其许可见 [MIT 许可证](openwrt/LICENSE.luci)。上游使用说明见 [README.upstream.md](README.upstream.md)。
