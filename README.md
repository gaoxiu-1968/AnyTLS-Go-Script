# AnyTLS-Go 一键安装管理脚本

## 主要功能

* **一键安装/更新**：自动从 [anytls/anytls-go](https://github.com/anytls/anytls-go) 检测并部署最新版本的 `anytls-go` 服务端（也支持通过环境变量 `ANYTLS_VERSION` 指定版本）。
* **自动化依赖处理**：自动检测并安装 `wget`, `unzip`, `curl` 等必要工具。
* **Systemd 服务管理**：
    * 开机自启
    * 通过 `systemctl` 控制服务的启动、停止、重启
    * 方便地查看服务状态和日志
* **交互式配置**：引导用户设置监听端口和连接密码（密码留空回车可自动生成 24 位随机强密码）。
* **轻松卸载**：提供完整的卸载选项，移除程序和服务文件。
* **架构自动识别**：支持 `amd64 (x86_64)` 和 `arm64 (aarch64)` 架构的 Linux VPS。

## 先决条件

* 一台 Linux VPS（建议使用 Debian, Ubuntu, CentOS 等常见发行版）。
* 拥有 `sudo` 或 `root` 用户权限。
* VPS 已连接到互联网，以便下载所需文件。

## 如何使用

### 1. 下载脚本

你可以通过以下任一命令下载脚本：

```bash
wget -O anytls_manager.sh https://raw.githubusercontent.com/gaoxiu-1968/AnyTLS-Go-Script/refs/heads/main/anytls_manager.sh
```

或者

```bash
curl -o anytls_manager.sh -L https://raw.githubusercontent.com/gaoxiu-1968/AnyTLS-Go-Script/refs/heads/main/anytls_manager.sh
```

### 2\. 赋予执行权限

```bash
chmod +x anytls_manager.sh
```

### 3\. 运行脚本

通过以下命令与脚本交互：

  * **显示帮助菜单**:

    ```bash
    ./anytls_manager.sh help
    ```

    或者直接运行 `./anytls_manager.sh`，输出示例：

    ```text
    AnyTLS-Go 服务端管理脚本
    用法: ./anytls_manager.sh [命令]

    可用命令:
      install      安装或重新配置 AnyTLS-Go 服务 (需要sudo)
      update       更新 AnyTLS-Go 服务端程序并保留现有配置 (需要sudo)
      uninstall    卸载 AnyTLS-Go 服务 (需要sudo)
      start        启动 AnyTLS-Go 服务 (需要sudo)
      stop         停止 AnyTLS-Go 服务 (需要sudo)
      restart      重启 AnyTLS-Go 服务 (需要sudo)
      status       查看服务当前状态
      log          实时查看服务日志 (例如: ./anytls_manager.sh log -n 100)
      config       查看当前 mihomo 客户端配置
      help         显示此帮助菜单

    示例: sudo ./anytls_manager.sh install
    ```


  * **安装或重新配置 AnyTLS-Go 服务**:

    ```bash
    sudo ./anytls_manager.sh install
    ```

    脚本会引导你完成端口和密码的设置，安装完成后自动输出 mihomo 配置与端口放行提示。

  * **更新 AnyTLS-Go 服务端（保留现有配置）**:

    ```bash
    sudo ./anytls_manager.sh update
    ```

    自动检测最新版本并替换服务端程序，无需重新输入端口和密码。

  * **卸载 AnyTLS-Go 服务**:

    ```bash
    sudo ./anytls_manager.sh uninstall
    ```

  * **启动服务**:

    ```bash
    sudo ./anytls_manager.sh start
    ```

  * **停止服务**:

    ```bash
    sudo ./anytls_manager.sh stop
    ```

  * **重启服务**:

    ```bash
    sudo ./anytls_manager.sh restart
    ```

  * **查看服务状态**:

    ```bash
    ./anytls_manager.sh status
    ```

  * **查看服务日志**:

    ```bash
    ./anytls_manager.sh log
    ```

    你还可以附加 `journalctl` 的参数，例如查看最新的100行日志：`./anytls_manager.sh log -n 100`

  * **查看客户端配置**:

    ```bash
    ./anytls_manager.sh config
    ```

    从当前服务配置读取端口和密码，输出可直接复制的 mihomo YAML 节点配置。

## 支持的客户端

以下是一些已知支持 AnyTLS 协议并可与本脚本搭建的 `anytls-go` 服务端配合使用的客户端软件：

* **Shadowrocket** (iOS):
    * 版本 `2.2.65` 及更高版本。
* **NekoBox For Android** (Android):
    * 版本 `1.3.8` 及更高版本。
* **sing-box** (多平台):
    * 内核及基于 sing-box 的客户端通常支持 AnyTLS。可手动配置。
    * GitHub: [SagerNet/sing-box](https://github.com/SagerNet/sing-box)
* **mihomo (Clash Meta 内核)** (多平台):
    * 内核及基于 mihomo (Clash Meta) 的客户端通常支持 AnyTLS。安装完成后脚本会自动输出可直接复制的 mihomo YAML 节点配置。
    * GitHub: [MetaCubeX/mihomo](https://github.com/MetaCubeX/mihomo)
* 其他基于上述内核并实现了 AnyTLS 协议的客户端。

**请注意**：使用 `anytls-go` 搭建的服务端采用自签名证书，因此在客户端配置时，通常需要启用“允许不安全连接”或“跳过证书验证”等选项。


## 免责声明

  * 本脚本仅供学习和技术研究使用，请勿用于任何非法用途。
  * 用户在使用本脚本搭建代理服务时，应自行承担一切风险，并确保遵守当地的法律法规。
  * 对于因使用本脚本而可能产生的任何问题或纠纷，脚本作者概不负责。


