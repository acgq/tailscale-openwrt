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

在 OpenWrt 上以 root 执行。路由器需要 fw4、`kmod-tun` 和 `curl`。

```sh
curl -fsSL https://raw.githubusercontent.com/acgq/tailscale-openwrt/main/openwrt/install.sh | sh
```

默认安装最新发布版。可用 `VERSION` 固定版本，用 `GITHUB_PROXY` 为发布资源下载添加代理前缀。代理地址请换成实际可信的服务地址。

```sh
curl -fsSL https://raw.githubusercontent.com/acgq/tailscale-openwrt/main/openwrt/install.sh |
  VERSION=v0.72.0-openwrt.1 GITHUB_PROXY=https://proxy.example.com sh
```

也可从 [GitHub Releases](https://github.com/acgq/tailscale-openwrt/releases) 下载对应架构的 `.ipk` 或 `.tar.gz`，并用同一发布页的 `SHA256SUMS` 校验。支持 `aarch64_cortex-a53`、`aarch64_generic` 和 `x86_64`。使用 opkg 的系统可在备份并卸载冲突的 Go 软件包后运行 `opkg install ./tailscale-openwrt_<version>_<arch>.ipk`。使用 apk 的系统可通过上述脚本安装 tar.gz。脚本仅在已安装 `luci-app-tailscale` 时更新 LuCI 文件。

升级可重新运行脚本。脚本保留现有 UCI 配置以及 Rust 认证状态，并将替换前的文件备份到 `/tmp`。重启会清空该临时备份，正式迁移前请参照下文制作离机备份。Go 状态无法直接供 Rust 使用，首次迁移可能需要运行 `tailscale up` 登录。

## 构建、部署与回滚

在装有 Docker 的构建机运行 [`openwrt/build-router.sh`](openwrt/build-router.sh)，生成 ARM64 静态 musl 二进制到 `openwrt/dist/`。构建脚本在独立的工作目录应用引擎补丁，根目录 Cargo 清单和锁文件沿用上游。

按 [OpenWrt 操作手册](openwrt/README-openwrt.md) 备份、试运行、安装和验证。上游同步使用 `git fetch upstream && git rebase upstream/main`，更新引擎固定版本时需检查补丁能否重放并重新构建。已有校验通过的原机备份时，运行 [`openwrt/rollback-go.sh`](openwrt/rollback-go.sh) 并传入 `root@<router-ip>` 可恢复 Go 服务和备份中的防火墙配置。

## 许可证与致谢

项目主体采用 [BSD-3-Clause](LICENSE)。感谢 GeiserX、两个 Rust 上游项目的贡献者和 Tailscale Inc.。LuCI 集成参考 [GuNanOvO/openwrt-tailscale](https://github.com/GuNanOvO/openwrt-tailscale)，其许可见 [MIT 许可证](openwrt/LICENSE.luci)。上游使用说明见 [README.upstream.md](README.upstream.md)。
