# Hysteria2 一键安装管理脚本

## 主要功能

* **一键安装/重配**：自动从 [apernet/hysteria](https://github.com/apernet/hysteria) 检测并部署最新版本的 `hysteria` 服务端（也支持通过环境变量 `HYSTERIA_VERSION` 指定版本）。
* **无损更新**：通过 `update` 命令一键升级服务端程序，保留原有配置与 ACME 证书。
* **多端口跳跃**：原生采用 Linux 多端口跳跃监听（如 `20000-50000`），自动检测 `nftables` / `iptables` 依赖。
* **ACME 域名证书**：仅支持真实域名自动申请与续期证书（无需自签证书），支持：
  * **Cloudflare DNS-01 验证**（推荐，无需占用 80/443 端口，支持泛域名）
  * **HTTP/TLS 自动验证**（无需 API Token，需确保 80/443 端口可从公网访问）
* **交互式配置**：引导设置跳跃端口范围、域名、邮箱与连接密码（密码留空回车自动生成 24 位随机强密码）。
* **mihomo 配置输出**：安装完成后及通过 `config` 命令直接输出可复制的 mihomo (Clash Meta) YAML 节点配置与 UDP 端口放行提示。
* **Systemd 服务管理**：开机自启、启停、重启、状态检查、实时日志查看与完整卸载。
* **架构自动识别**：支持 `amd64 (x86_64)` 和 `arm64 (aarch64)` 架构的 Linux VPS。

## 先决条件

* 一台 Linux VPS（建议使用 Debian、Ubuntu、CentOS 等常见发行版，支持 `systemd`）。
* 拥有 `sudo` 或 `root` 用户权限。
* 已准备一个可解析到本机公网 IP 的域名（若使用 Cloudflare DNS-01 验证，还需具备 `Zone:DNS:Edit` 权限的 Cloudflare API Token）。

## 目录与文件说明

| 路径 | 用途 |
| :--- | :--- |
| `/usr/local/bin/hysteria` | Hysteria2 服务端可执行程序 |
| `/etc/hysteria/config.yaml` | 服务端配置文件（权限 `600`，仅 root 可读） |
| `/etc/hysteria/` | 服务工作目录及 ACME 证书缓存目录（权限 `700`） |
| `/etc/systemd/system/hysteria2.service` | Systemd 服务单元文件 |

## 如何使用

### 1. 下载脚本

```bash
wget -O hysteria2_manager.sh https://raw.githubusercontent.com/gaoxiu-1968/AnyTLS-Go-Script/refs/heads/main/hysteria2_manager.sh
```

或者

```bash
curl -fLo hysteria2_manager.sh https://raw.githubusercontent.com/gaoxiu-1968/AnyTLS-Go-Script/refs/heads/main/hysteria2_manager.sh
```

### 2. 赋予执行权限

```bash
chmod +x hysteria2_manager.sh
```

### 3. 运行脚本

* **显示帮助菜单**：

  ```bash
  ./hysteria2_manager.sh help
  ```

  或者直接运行 `./hysteria2_manager.sh`，输出示例：

  ```text
  Hysteria2 服务端管理脚本
  用法: ./hysteria2_manager.sh [命令]

  可用命令:
    install      安装或重新配置 Hysteria2 服务 (需要sudo)
    update       更新 Hysteria2 服务端程序并保留现有配置 (需要sudo)
    uninstall    卸载 Hysteria2 服务及配置文件 (需要sudo)
    start        启动 Hysteria2 服务 (需要sudo)
    stop         停止 Hysteria2 服务 (需要sudo)
    restart      重启 Hysteria2 服务 (需要sudo)
    status       查看服务当前状态
    log          实时查看服务日志 (例如: ./hysteria2_manager.sh log -n 100)
    config       查看当前 mihomo 客户端配置 (需要sudo)
    help         显示此帮助菜单

  示例: sudo ./hysteria2_manager.sh install
  ```

* **安装或重新配置 Hysteria2 服务**：

  ```bash
  sudo ./hysteria2_manager.sh install
  ```

  按提示依次输入跳跃端口范围（默认 `20000-50000`）、域名、ACME 邮箱、验证方式与连接密码。安装完成后会自动输出 mihomo YAML 配置与 UDP 端口放行提示。

* **更新 Hysteria2 服务端（保留现有配置与证书）**：

  ```bash
  sudo ./hysteria2_manager.sh update
  ```

* **卸载 Hysteria2 服务**：

  ```bash
  sudo ./hysteria2_manager.sh uninstall
  ```

* **启动 / 停止 / 重启服务**：

  ```bash
  sudo ./hysteria2_manager.sh start
  sudo ./hysteria2_manager.sh stop
  sudo ./hysteria2_manager.sh restart
  ```

* **查看服务状态**：

  ```bash
  ./hysteria2_manager.sh status
  ```

* **查看服务日志**：

  ```bash
  ./hysteria2_manager.sh log
  ```

  支持附加 `journalctl` 参数，例如查看最新 100 行日志：`./hysteria2_manager.sh log -n 100`

* **查看客户端配置**：

  ```bash
  sudo ./hysteria2_manager.sh config
  ```

  从 `/etc/hysteria/config.yaml` 读取当前配置并输出可直接复制的 mihomo YAML 节点配置。

## 防火墙放行说明

Hysteria2 基于 QUIC（**UDP**）协议，使用多端口跳跃（例如 `20000-50000`）时，请务必放行对应的 **UDP 端口范围**：

* **云服务商控制台（安全组 / 防火墙）**：放行入站 `UDP 20000-50000`
* **Ubuntu / Debian (`ufw`)**：
  ```bash
  sudo ufw allow 20000:50000/udp
  ```
* **CentOS / RHEL (`firewalld`)**：
  ```bash
  sudo firewall-cmd --permanent --add-port=20000-50000/udp && sudo firewall-cmd --reload
  ```

> 若选择 HTTP/TLS 方式申请 ACME 证书，还需确保 `TCP 80` 和 `TCP 443` 可从公网访问；若使用 Cloudflare DNS-01 验证则无需开放 80/443 端口。

## 支持的客户端

* **mihomo (Clash Meta 内核)**（多平台）：安装完成后及 `config` 命令均直接输出可直接复制的 YAML 节点配置。
* **sing-box**（多平台）、**Shadowrocket**（iOS）、**NekoBox / Hiddify**（多平台）等支持 Hysteria2 协议及多端口跳跃的客户端。

由于本脚本使用真实域名并通过 ACME 自动签发受信任证书，客户端无需开启跳过证书验证（`skip-cert-verify: false`）。

## 常见问题

* **首次连接超时 / 需要重试几次**：Hysteria2 基于 UDP 的 QUIC 协议，客户端（如 FlClash / mihomo）冷启动首次建连时，本地 NAT/防火墙建立 UDP 会话映射可能存在短暂丢包或延迟，重试 2~3 次即可正常连通，后续使用会很稳定。
* **Cloudflare API Token 校验失败**：使用 DNS-01 模式时，脚本会在启动前自动校验 Token 是否 `active` 以及是否具备目标域名 Zone 的 `Zone:DNS:Edit` 权限，避免带着无效权限消耗 Let's Encrypt 频控额度。
* **Let's Encrypt `HTTP 429` 频控保护**：服务已配置 `StartLimitBurst=3`（5 分钟内最多自动重启 3 次）并在安装后检测 429 日志自动止损，防止反复重试顺延冷却时间。
* **无 IPv6 路由时 DNS 传播报错**：若本机无 IPv6 路由但 `/etc/resolv.conf` 含 IPv6 DNS，安装脚本会自动检测并询问是否备份后注释 IPv6 DNS。

## 免责声明

* 本脚本仅供学习和技术研究使用，请勿用于任何非法用途。
* 用户在使用本脚本搭建代理服务时，应自行承担一切风险，并确保遵守当地的法律法规。
* 对于因使用本脚本而可能产生的任何问题或纠纷，脚本作者概不负责。
