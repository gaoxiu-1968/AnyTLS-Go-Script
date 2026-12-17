#!/bin/bash

# AnyTLS-Go 服务端一键管理脚本
# 基于 anytls/anytls-go (自动检测最新版本)

# --- 全局配置参数 ---
GITHUB_REPO="anytls/anytls-go"
ANYTLS_VERSION="${ANYTLS_VERSION:-}" # 留空则自动从 GitHub 检测最新版本，也可通过环境变量手动指定
BASE_URL="https://github.com/${GITHUB_REPO}/releases/download"
INSTALL_DIR_TEMP="/tmp/anytls_install_$$" # 使用 $$ 增加随机性
BIN_DIR="/usr/local/bin"
SERVER_BINARY_NAME="anytls-server"
SERVER_BINARY_PATH="${BIN_DIR}/${SERVER_BINARY_NAME}"
SERVICE_FILE_BASENAME="anytls-server.service"
SERVICE_FILE="/etc/systemd/system/${SERVICE_FILE_BASENAME}"

# --- 工具函数 ---

# 检查命令是否存在
check_command() {
  command -v "$1" >/dev/null 2>&1
}

# 安装必要的软件包
install_packages() {
  local packages_to_install=("$@")
  if [ ${#packages_to_install[@]} -eq 0 ]; then
    return 0
  fi
  echo "正在尝试安装必要的软件包: ${packages_to_install[*]}"
  if check_command apt-get; then
    apt-get update -qq && apt-get install -y -qq "${packages_to_install[@]}"
  elif check_command yum; then
    yum install -y -q "${packages_to_install[@]}"
  elif check_command dnf; then
    dnf install -y -q "${packages_to_install[@]}"
  else
    echo "错误：无法确定系统的包管理器。请手动安装: ${packages_to_install[*]}"
    return 1
  fi
  for pkg in "${packages_to_install[@]}"; do
    if ! check_command "$pkg"; then
      echo "错误：软件包 $pkg 安装失败。"
      return 1
    fi
  done
  echo "软件包 ${packages_to_install[*]} 安装成功。"
  return 0
}

# 从 GitHub 获取最新版本标签
get_latest_version() {
  echo "正在从 GitHub (${GITHUB_REPO}) 检测最新版本..." >&2
  local latest_tag=""

  # 方式 1: 通过 GitHub API 获取最新 Release
  latest_tag=$(curl -fsSL --max-time 10 "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" 2>/dev/null \
    | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' \
    | head -n 1 \
    | cut -d'"' -f4)

  # 方式 2: 兜底通过 releases/latest 重定向头获取（避免 API 速率限制）
  if [ -z "$latest_tag" ]; then
    local redirect_url
    redirect_url=$(curl -fsSI --max-time 10 "https://github.com/${GITHUB_REPO}/releases/latest" 2>/dev/null \
      | grep -i '^location:' \
      | head -n 1 \
      | tr -d '\r' \
      | awk '{print $2}')
    if [[ "$redirect_url" == *"/releases/tag/"* ]]; then
      latest_tag="${redirect_url##*/releases/tag/}"
    fi
  fi

  if [[ "$latest_tag" =~ ^v?[0-9]+\.[0-9]+(\.[0-9]+)?([-._a-zA-Z0-9]+)?$ ]]; then
    echo "$latest_tag"
    return 0
  fi

  return 1
}

# 获取公网 IP 地址 (命中即返回)
get_public_ip() {
  echo "正在尝试获取服务器公网IP地址..." >&2
  local urls=(
    "https://api.ipify.org"
    "https://ipinfo.io/ip"
    "https://checkip.amazonaws.com"
    "https://icanhazip.com"
  )
  local url ip_candidate
  for url in "${urls[@]}"; do
    ip_candidate=$(curl -fsS --max-time 6 --ipv4 "$url" 2>/dev/null | tr -d '[:space:]')
    if [[ "$ip_candidate" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
      if ! [[ "$ip_candidate" =~ ^10\. ]] && \
         ! [[ "$ip_candidate" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && \
         ! [[ "$ip_candidate" =~ ^192\.168\. ]] && \
         ! [[ "$ip_candidate" =~ ^127\. ]]; then
        echo "$ip_candidate"
        return 0
      fi
    fi
  done

  local local_ips
  local_ips=$(hostname -I 2>/dev/null)
  if [ -n "$local_ips" ]; then
    for ip_candidate in $local_ips; do
      if [[ "$ip_candidate" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then
        if ! [[ "$ip_candidate" =~ ^10\. ]] && \
           ! [[ "$ip_candidate" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && \
           ! [[ "$ip_candidate" =~ ^192\.168\. ]] && \
           ! [[ "$ip_candidate" =~ ^127\. ]]; then
          echo "$ip_candidate"
          echo "警告: 上述IP地址通过 'hostname -I' 获取，请确认其为公网IP。" >&2
          return 0
        fi
      fi
    done
  fi
  echo ""
  return 1
}

# 优化系统内核网络参数 (开启 BBR、TFO、关闭空闲慢启动并调大 16MB 网络缓冲区)
optimize_network_sysctl() {
  local sysctl_file="/etc/sysctl.d/99-proxy-opt.conf"
  cat > "${sysctl_file}" << 'EOF'
# Proxy extreme low-latency & high-throughput tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 4096
# 限制未发送数据在 socket 中的积压量，降低 TCP 交互延迟 (配合 BBR)
net.ipv4.tcp_notsent_lowat = 16384
EOF
  sysctl --system >/dev/null 2>&1 || sysctl -p "${sysctl_file}" >/dev/null 2>&1 || true
  echo "已应用极致网络内核参数 (BBR + TFO + 关闭空闲慢启动 + 16MB 网络缓冲区)。"
}

# 清理临时文件
cleanup_temp() {
  if [ -d "$INSTALL_DIR_TEMP" ]; then
    echo "正在清理临时安装目录: $INSTALL_DIR_TEMP..." >&2
    rm -rf "$INSTALL_DIR_TEMP"
  fi
}
trap cleanup_temp EXIT SIGINT SIGTERM # Ensure cleanup on exit

# 生成 24 位随机强密码 (仅包含字母和数字)
generate_random_password() {
  local pwd=""
  if [ -r /dev/urandom ]; then
    pwd=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24)
  fi
  if [ ${#pwd} -lt 24 ] && check_command openssl; then
    pwd=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24)
  fi
  echo "$pwd"
}

# 检查root权限
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "错误：此操作 '$1' 需要 root 权限。请使用 'sudo $0 $1' 再次尝试。"
        exit 1
    fi
}

# --- 服务管理与安装卸载函数 ---

ensure_install_deps() {
    local deps_to_install=()
    if ! check_command wget; then deps_to_install+=("wget"); fi
    if ! check_command unzip; then deps_to_install+=("unzip"); fi
    if ! check_command curl; then deps_to_install+=("curl"); fi
    if ! install_packages "${deps_to_install[@]}"; then
        echo "依赖安装失败，无法继续。"
        exit 1
    fi
}

resolve_target_version() {
    if [ -z "${ANYTLS_VERSION}" ]; then
        if ! ANYTLS_VERSION=$(get_latest_version); then
            echo "错误：无法从 GitHub (${GITHUB_REPO}) 获取最新版本，请检查网络连接，或通过环境变量 ANYTLS_VERSION 手动指定版本。"
            exit 1
        fi
    fi
}

download_and_install_binary() {
    local ARCH_RAW ANYTLS_ARCH
    ARCH_RAW=$(uname -m)
    case $ARCH_RAW in
      x86_64 | amd64) ANYTLS_ARCH="amd64" ;;
      aarch64 | arm64) ANYTLS_ARCH="arm64" ;;
      *) echo "错误: 不支持的系统架构 ($ARCH_RAW)。"; exit 1 ;;
    esac
    echo "检测到系统架构: $ANYTLS_ARCH"

    local VERSION_FOR_FILENAME FILENAME DOWNLOAD_URL
    VERSION_FOR_FILENAME=${ANYTLS_VERSION#v}
    FILENAME="anytls_${VERSION_FOR_FILENAME}_linux_${ANYTLS_ARCH}.zip"
    DOWNLOAD_URL="${BASE_URL}/${ANYTLS_VERSION}/${FILENAME}"

    mkdir -p "$INSTALL_DIR_TEMP"
    echo "正在从 $DOWNLOAD_URL 下载 AnyTLS-Go..."
    if ! wget -q -O "${INSTALL_DIR_TEMP}/${FILENAME}" "$DOWNLOAD_URL"; then
      echo "错误: 下载 AnyTLS-Go 失败。"; exit 1
    fi

    echo "正在解压文件到 $INSTALL_DIR_TEMP ..."
    if ! unzip -q -o "${INSTALL_DIR_TEMP}/${FILENAME}" -d "$INSTALL_DIR_TEMP"; then
      echo "错误: 解压 AnyTLS-Go 失败。"; exit 1
    fi
    if [ ! -f "${INSTALL_DIR_TEMP}/${SERVER_BINARY_NAME}" ]; then
        echo "错误: 解压后未找到 ${SERVER_BINARY_NAME}。"; exit 1
    fi

    echo "正在安装服务端程序到 ${SERVER_BINARY_PATH} ..."
    if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then # Stop service before replacing binary
        systemctl stop "${SERVICE_FILE_BASENAME}"
    fi
    if ! mv "${INSTALL_DIR_TEMP}/${SERVER_BINARY_NAME}" "${SERVER_BINARY_PATH}"; then
      echo "错误: 移动 ${SERVER_BINARY_NAME} 失败。"; exit 1
    fi
    chmod +x "${SERVER_BINARY_PATH}"
}

do_install() {
    require_root "install"
    ensure_install_deps
    resolve_target_version

    echo "开始安装/重新配置 AnyTLS-Go 服务 (目标版本: ${ANYTLS_VERSION})..."
    echo "=================================================="

    read -r -p "请输入 AnyTLS 服务端监听端口 (默认 8443): " ANYTLS_PORT
    ANYTLS_PORT=${ANYTLS_PORT:-8443}
    if ! [[ "$ANYTLS_PORT" =~ ^[0-9]+$ ]] || [ "$ANYTLS_PORT" -lt 1 ] || [ "$ANYTLS_PORT" -gt 65535 ]; then
        echo "错误：端口号 \"$ANYTLS_PORT\" 无效。"
        exit 1
    fi

    local ANYTLS_PASSWORD ANYTLS_PASSWORD_CONFIRM
    while true; do
      read -r -s -p "请输入 AnyTLS 服务端密码 (直接回车自动生成随机强密码): " ANYTLS_PASSWORD
      echo
      if [ -z "$ANYTLS_PASSWORD" ]; then
        ANYTLS_PASSWORD=$(generate_random_password)
        if [ -z "$ANYTLS_PASSWORD" ]; then
          echo "错误：自动生成随机密码失败，请手动输入密码。"
          continue
        fi
        echo "已自动生成 24 位随机强密码。"
        break
      fi
      read -r -s -p "请再次输入密码以确认: " ANYTLS_PASSWORD_CONFIRM
      echo
      if [ "$ANYTLS_PASSWORD" == "$ANYTLS_PASSWORD_CONFIRM" ]; then break; else echo "两次输入的密码不一致，请重新输入。"; fi
    done

    download_and_install_binary
    optimize_network_sysctl

    echo "正在创建/更新 systemd 服务文件: ${SERVICE_FILE} ..."
    cat > "$SERVICE_FILE" << EOF
[Unit]
Description=AnyTLS Server Service (Version ${ANYTLS_VERSION})
Documentation=https://github.com/anytls/anytls-go
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${SERVER_BINARY_PATH} -l 0.0.0.0:${ANYTLS_PORT} -p "${ANYTLS_PASSWORD}"
Restart=on-failure
RestartSec=10s
LimitNOFILE=65535
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

    echo "正在重载 systemd 配置并启动 AnyTLS 服务..."
    systemctl daemon-reload
    if ! systemctl enable "${SERVICE_FILE_BASENAME}"; then echo "错误：设置开机自启失败。"; exit 1; fi
    if ! systemctl restart "${SERVICE_FILE_BASENAME}"; then # Use restart to ensure it starts fresh
        echo "错误：启动/重启 AnyTLS 服务失败。请检查日志。"; status_service; journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager; exit 1;
    fi

    sleep 2
    if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then
        echo ""
        echo "🎉 AnyTLS 服务已成功安装并启动！🎉"
        local SERVER_IP
        SERVER_IP=$(get_public_ip)
        display_connection_info "${SERVER_IP}" "${ANYTLS_PORT}" "${ANYTLS_PASSWORD}"
        display_firewall_hint "${ANYTLS_PORT}"
        if [ -x "/usr/local/bin/proxy-sub" ]; then
            /usr/local/bin/proxy-sub sync || true
        fi
        display_manage_commands
    else
        echo "错误: AnyTLS 服务未能成功启动。"; status_service; journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager; exit 1;
    fi
}

do_update() {
    require_root "update"

    if [ ! -f "${SERVER_BINARY_PATH}" ] || [ ! -f "${SERVICE_FILE}" ]; then
        echo "错误：尚未检测到已安装的 AnyTLS-Go 服务，请先运行 'sudo $0 install'。"
        exit 1
    fi

    ensure_install_deps

    local CURRENT_VERSION
    CURRENT_VERSION=$(grep -oE 'Version [^)]+' "${SERVICE_FILE}" 2>/dev/null | head -n 1 | awk '{print $2}')

    resolve_target_version

    if [ -n "${CURRENT_VERSION}" ] && [ "${CURRENT_VERSION}" == "${ANYTLS_VERSION}" ]; then
        echo "当前已安装版本 (${CURRENT_VERSION}) 已是目标版本，无需更新。"
        return 0
    fi

    echo "开始更新 AnyTLS-Go 服务端 (${CURRENT_VERSION:-未知版本} -> ${ANYTLS_VERSION})，保留现有配置..."
    echo "=================================================="

    download_and_install_binary
    optimize_network_sysctl

    if grep -q '^Description=' "${SERVICE_FILE}"; then
        sed -i "s|^Description=.*|Description=AnyTLS Server Service (Version ${ANYTLS_VERSION})|" "${SERVICE_FILE}"
    fi

    echo "正在重载 systemd 配置并重启 AnyTLS 服务..."
    systemctl daemon-reload
    if ! systemctl restart "${SERVICE_FILE_BASENAME}"; then
        echo "错误：重启 AnyTLS 服务失败。请检查日志。"; status_service; journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager; exit 1;
    fi

    sleep 2
    if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then
        echo "🎉 AnyTLS 服务端已成功更新至 ${ANYTLS_VERSION} 并重新启动！🎉"
    else
        echo "错误: AnyTLS 服务未能成功启动。"; status_service; journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager; exit 1;
    fi
}

do_uninstall() {
    require_root "uninstall"
    echo "正在卸载 AnyTLS-Go 服务..."
    if systemctl list-unit-files | grep -q "${SERVICE_FILE_BASENAME}"; then
        systemctl stop "${SERVICE_FILE_BASENAME}"
        systemctl disable "${SERVICE_FILE_BASENAME}"
        rm -f "${SERVICE_FILE}"
        echo "Systemd 服务文件 ${SERVICE_FILE} 已移除。"
        systemctl daemon-reload
        systemctl reset-failed # Important for cleaning up failed state
        echo "Systemd 配置已重载。"
    else
        echo "未找到 AnyTLS-Go Systemd 服务。"
    fi

    if [ -f "${SERVER_BINARY_PATH}" ]; then
        rm -f "${SERVER_BINARY_PATH}"
        echo "服务端程序 ${SERVER_BINARY_PATH} 已移除。"
    else
        echo "未找到服务端程序 ${SERVER_BINARY_PATH}。"
    fi
    if [ -x "/usr/local/bin/proxy-sub" ]; then
        /usr/local/bin/proxy-sub sync || true
    fi
    echo "AnyTLS-Go 服务卸载完成。"
}

start_service() { require_root "start"; echo "正在启动 AnyTLS 服务..."; systemctl start "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
stop_service() { require_root "stop"; echo "正在停止 AnyTLS 服务..."; systemctl stop "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
restart_service() { require_root "restart"; echo "正在重启 AnyTLS 服务..."; systemctl restart "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
status_service() { echo "AnyTLS 服务状态:"; systemctl status "${SERVICE_FILE_BASENAME}" --no-pager; }
log_service() { echo "显示 AnyTLS 服务日志 (按 Ctrl+C 退出):"; journalctl -u "${SERVICE_FILE_BASENAME}" -f "$@"; }

display_connection_info() {
    local server_ip="$1"
    local server_port="$2"
    local server_password="$3"

    if [ -z "$server_ip" ]; then
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        echo "!! 警告: 未能自动获取到服务器的公网 IP 地址，请手动替换。  !!"
        echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
        server_ip="YOUR_SERVER_IP"
    fi

    local yaml_password="${server_password//\\/\\\\}"
    yaml_password="${yaml_password//\"/\\\"}"

    echo "-----------------------------------------------"
    echo "【mihomo (Clash Meta) 客户端配置】"
    echo "proxies:"
    echo "  - name: \"AnyTLS-${server_port}\""
    echo "    type: anytls"
    echo "    server: ${server_ip}"
    echo "    port: ${server_port}"
    echo "    password: \"${yaml_password}\""
    echo "    client-fingerprint: chrome"
    echo "    udp: true"
    echo "    skip-cert-verify: true"
    echo "    idle-session-check-interval: 30"
    echo "    idle-session-timeout: 30"
    echo "    min-idle-session: 2 # 预建空闲会话，新连接免握手，降低首包延迟"
    echo "-----------------------------------------------"
}

display_firewall_hint() {
    local server_port="$1"
    echo "【端口放行提醒】"
    echo "  1. 请在云服务商控制台（安全组/防火墙）放行入站端口: TCP ${server_port}"
    if check_command ufw && ufw status 2>/dev/null | grep -qi "Status: active"; then
        local allow_fw
        read -r -p "  2. 检测到本机 ufw 防火墙已启用，是否立即自动放行 TCP ${server_port}？[Y/n] (默认 Y): " allow_fw
        allow_fw=${allow_fw:-Y}
        if [[ "$allow_fw" =~ ^[Yy]$ ]]; then
            if ufw allow "${server_port}/tcp" >/dev/null 2>&1; then
                echo "     已自动放行 ufw: TCP ${server_port}"
            else
                echo "     自动放行失败，请手动执行: sudo ufw allow ${server_port}/tcp"
            fi
        else
            echo "     请手动执行: sudo ufw allow ${server_port}/tcp"
        fi
    elif check_command firewall-cmd && systemctl is-active --quiet firewalld 2>/dev/null; then
        local allow_fw
        read -r -p "  2. 检测到本机 firewalld 防火墙已启用，是否立即自动放行 TCP ${server_port}？[Y/n] (默认 Y): " allow_fw
        allow_fw=${allow_fw:-Y}
        if [[ "$allow_fw" =~ ^[Yy]$ ]]; then
            if firewall-cmd --permanent --add-port="${server_port}/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
                echo "     已自动放行 firewalld: TCP ${server_port}"
            else
                echo "     自动放行失败，请手动执行: sudo firewall-cmd --permanent --add-port=${server_port}/tcp && sudo firewall-cmd --reload"
            fi
        else
            echo "     请手动执行: sudo firewall-cmd --permanent --add-port=${server_port}/tcp && sudo firewall-cmd --reload"
        fi
    else
        echo "  2. 如本机启用了 ufw / firewalld / iptables，请同步放行 TCP ${server_port} 端口。"
    fi
    echo "-----------------------------------------------"
}

show_config() {
    if [ ! -f "${SERVICE_FILE}" ]; then
        echo "错误：AnyTLS 服务似乎尚未安装 (未找到 ${SERVICE_FILE})。"
        echo "请先运行 'sudo $0 install'。"
        exit 1
    fi

    if [ ! -r "${SERVICE_FILE}" ]; then
        echo "错误：无权限读取 ${SERVICE_FILE}，请使用 'sudo $0 config' 再次尝试。"
        exit 1
    fi

    local exec_line saved_port saved_password server_ip
    exec_line=$(grep -m 1 '^ExecStart=' "${SERVICE_FILE}")

    saved_port=$(echo "${exec_line}" | sed -nE 's/.*-l[[:space:]]+[^[:space:]]+:([0-9]+).*/\1/p')
    if [ -z "${saved_port}" ]; then
        echo "警告：无法从服务文件中自动读取端口号。"
        read -r -p "请输入 AnyTLS 服务端当前配置的端口: " saved_port
        if ! [[ "${saved_port}" =~ ^[0-9]+$ ]] || [ "${saved_port}" -lt 1 ] || [ "${saved_port}" -gt 65535 ]; then
            echo "错误：端口号无效。"
            exit 1
        fi
    fi

    if [[ "${exec_line}" =~ -p[[:space:]]+\"(.*)\"$ ]]; then
        saved_password="${BASH_REMATCH[1]}"
    elif [[ "${exec_line}" =~ -p[[:space:]]+([^[:space:]]+) ]]; then
        saved_password="${BASH_REMATCH[1]}"
    fi

    if [ -z "${saved_password}" ]; then
        echo "警告：无法从服务文件中自动读取密码。"
        read -r -s -p "请输入您为 AnyTLS 服务设置的密码: " saved_password
        echo
        if [ -z "${saved_password}" ]; then
            echo "错误：密码不能为空。"
            exit 1
        fi
    fi

    server_ip=$(get_public_ip)
    display_connection_info "${server_ip}" "${saved_port}" "${saved_password}"
}

display_manage_commands() {
    echo "【常用管理命令】"
    echo "  安装/重配 : sudo $0 install"
    echo "  更新程序  : sudo $0 update"
    echo "  卸载服务  : sudo $0 uninstall"
    echo "  启动服务  : sudo $0 start"
    echo "  停止服务  : sudo $0 stop"
    echo "  重启服务  : sudo $0 restart"
    echo "  服务状态  : $0 status"
    echo "  查看日志  : $0 log (可加参数如 -n 50)"
    echo "  查看配置  : $0 config"
    echo "  查看帮助  : $0 help"
    echo "-----------------------------------------------"
}

show_help_menu() {
    echo "AnyTLS-Go 服务端管理脚本"
    echo "用法: $0 [命令]"
    echo ""
    echo "可用命令:"
    printf "  %-12s %s\n" "install" "安装或重新配置 AnyTLS-Go 服务 (需要sudo)"
    printf "  %-12s %s\n" "update" "更新 AnyTLS-Go 服务端程序并保留现有配置 (需要sudo)"
    printf "  %-12s %s\n" "uninstall" "卸载 AnyTLS-Go 服务 (需要sudo)"
    printf "  %-12s %s\n" "start" "启动 AnyTLS-Go 服务 (需要sudo)"
    printf "  %-12s %s\n" "stop" "停止 AnyTLS-Go 服务 (需要sudo)"
    printf "  %-12s %s\n" "restart" "重启 AnyTLS-Go 服务 (需要sudo)"
    printf "  %-12s %s\n" "status" "查看服务当前状态"
    printf "  %-12s %s\n" "log" "实时查看服务日志 (例如: $0 log -n 100)"
    printf "  %-12s %s\n" "config" "查看当前 mihomo 客户端配置"
    printf "  %-12s %s\n" "help" "显示此帮助菜单"
    echo ""
    echo "示例: sudo $0 install"
}


# --- 主程序入口 ---
main() {
    ACTION="$1"
    shift # Remove the first argument, so log can take its own args like -n 50

    case "$ACTION" in
        install) do_install ;;
        update) do_update ;;
        uninstall) do_uninstall ;;
        start) start_service ;;
        stop) stop_service ;;
        restart) restart_service ;;
        status) status_service ;;
        log) log_service "$@" ;; # Pass remaining arguments to log_service
        config) show_config ;;
        "" | "-h" | "--help" | "help") show_help_menu ;;
        *)
            echo "错误: 无效的命令 '$ACTION'" >&2
            show_help_menu
            exit 1
            ;;
    esac
}

# 执行主函数，并传递所有命令行参数
main "$@"
