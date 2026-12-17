# Mihomo 订阅聚合与托管脚本（Python + Systemd）

用于替代裸奔的 `nohup python3 -m http.server`，自动采集本机通过 `anytls_manager.sh` 和 `hysteria2_manager.sh` 安装的代理节点，生成**含完整分流规则的 mihomo 订阅配置**，并通过带随机 Token 保护的极简 Python + Systemd 服务安全托管。

## 主要功能

* **自动与代理脚本打通**：
  * 自动读取 `/etc/systemd/system/anytls-server.service`（AnyTLS 节点）与 `/etc/hysteria/config.yaml`（Hysteria2 节点）。
  * 在 `anytls_manager.sh` / `hysteria2_manager.sh` 执行 `install` 或 `uninstall` 后，会自动触发 `proxy-sub sync` 刷新订阅，mihomo 直接更新订阅即可生效。
* **完整分流规则与自定义模板**：
  * 默认内置完整 `mihomo.yaml`（`mixed-port: 7897`、`allow-lan: true`、`external-controller: :9090`，含 `dns`、`proxy-groups` 与 `GEOSITE/GEOIP` 分流规则）。
  * **支持自定义规则模板**：将你自己的 `client.yaml` 放到 `/etc/proxy-sub/template.yaml` 后运行 `sudo ./sub_manager.sh sync`，脚本会**只自动替换 `proxies:` 和 `🚀 节点选择` / `♻️ 自动选择` 中的节点**（同时存在两个代理时自动注入 `⚡ 故障转移` 组），完整保留你的其它策略组与全部自定义 `rules`。
  * 同时提供纯节点池地址 `nodes.yaml`（供 `proxy-providers` 按需使用）。
* **低延迟与高可用优化**：
  * Hysteria2 默认启用 Brutal 拥塞控制（`up: 20 Mbps` / `down: 35 Mbps`，略低于 5 MB/s 限速避免队列拥塞；可在 `/etc/proxy-sub/sub.env` 修改 `HY2_UP`/`HY2_DOWN`，填 `bbr` 则切换 BBR）。
  * AnyTLS 节点启用 `min-idle-session: 2` 预建空闲会话，新连接免重新握手，显著降低首包延迟。
  * 自动生成 `⚡ 故障转移`（`fallback`）策略组：优先使用 Hysteria2（QUIC 抗丢包），UDP 被限速或阻断时自动无缝切换到 AnyTLS；自动启用 `tcp-concurrent: true`。
* **安全加固（对比 `python3 -m http.server`）**：
  * **禁用目录列表**：除精确匹配的 `/sub/<32位随机Token>/mihomo.yaml` 和 `nodes.yaml` 外，所有路径均返回 `404`。
  * **日志脱敏**：`journalctl` 访问日志自动隐藏 Token。
  * **可选 HTTPS**：自动检测本机 Hysteria2 ACME 证书并支持一键复用，告别明文 HTTP。
  * **Systemd 守护**：开机自启、异常自动重启，无需 `nohup`。

## 如何使用

### 1. 下载并赋权

```bash
wget -O sub_manager.sh https://raw.githubusercontent.com/gaoxiu-1968/AnyTLS-Go-Script/refs/heads/main/sub_manager.sh
# 可选：同时下载仓库内置的分流模板，install 时会自动复制到 /etc/proxy-sub/template.yaml
wget -O template.yaml https://raw.githubusercontent.com/gaoxiu-1968/AnyTLS-Go-Script/refs/heads/main/template.yaml
chmod +x sub_manager.sh
```

### 2. 安装并启动订阅服务

```bash
sudo ./sub_manager.sh install
```

按提示确认监听端口（默认 `8843`，避免与 AnyTLS 默认端口 `8443` 冲突）、访问域名/IP、随机 Token 以及是否启用 HTTPS。完成后会输出类似如下的订阅链接，直接填入 mihomo 即可：

```text
https://your.domain.com:8843/sub/<32位随机Token>/mihomo.yaml
```

### 3. 常用命令

| 命令 | 说明 |
| :--- | :--- |
| `sudo ./sub_manager.sh install` | 安装或重新配置订阅托管服务 |
| `sudo ./sub_manager.sh sync` | 手动重新采集本机节点并刷新订阅 |
| `sudo ./sub_manager.sh url` | 查看当前订阅链接 |
| `sudo ./sub_manager.sh start / stop / restart` | 启动 / 停止 / 重启订阅服务 |
| `./sub_manager.sh status` | 查看服务运行状态 |
| `./sub_manager.sh log` | 实时查看访问日志（Token 已脱敏） |
| `sudo ./sub_manager.sh uninstall` | 卸载订阅服务及 `/etc/proxy-sub` 目录 |

## 目录说明

| 路径 | 用途 |
| :--- | :--- |
| `/usr/local/bin/proxy-sub` | 本脚本安装副本（供代理脚本自动调用 `sync`） |
| `/usr/local/bin/proxy-sub-server.py` | 极简 Python 订阅 HTTP/HTTPS 服务端 |
| `/etc/proxy-sub/sub.env` | 订阅端口、Token、证书路径及可选 Hysteria2 带宽 (`HY2_UP` / `HY2_DOWN`) 配置（权限 `600`） |
| `/etc/proxy-sub/template.yaml` | 可选自定义规则模板（存在时 `sync` 优先基于此文件注入最新节点） |
| `/etc/proxy-sub/mihomo.yaml` | 自动生成的完整 mihomo 订阅配置（权限 `600`） |
| `/etc/proxy-sub/nodes.yaml` | 自动生成的纯节点池配置（权限 `600`） |
| `/etc/systemd/system/proxy-sub.service` | Systemd 服务单元文件 |
