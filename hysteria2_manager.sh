#!/bin/bash

# Hysteria2 服务端一键管理脚本
# 基于 apernet/hysteria (自动检测最新版本，支持多端口跳跃与 ACME 域名证书)

# --- 全局配置参数 ---
GITHUB_REPO="apernet/hysteria"
HYSTERIA_VERSION="${HYSTERIA_VERSION:-}" # 留空则自动从 GitHub 检测最新版本，也可通过环境变量手动指定 (如 v2.13.0)
BASE_URL="https://github.com/${GITHUB_REPO}/releases/download"
INSTALL_DIR_TEMP="/tmp/hysteria2_install_$$"
BIN_DIR="/usr/local/bin"
SERVER_BINARY_NAME="hysteria"
SERVER_BINARY_PATH="${BIN_DIR}/${SERVER_BINARY_NAME}"
CONFIG_DIR="/etc/hysteria"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
SERVICE_FILE_BASENAME="hysteria2.service"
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

# 规范化版本号为 vX.Y.Z 格式 (去除 app/ 或 app%2F 前缀)
normalize_version() {
  local raw="$1"
  raw="${raw#app/}"
  raw="${raw#app%2F}"
  raw="${raw#app%2f}"
  if [[ "$raw" =~ ^[0-9]+\.[0-9]+ ]]; then
    raw="v${raw}"
  fi
  echo "$raw"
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

  latest_tag=$(normalize_version "$latest_tag")

  if [[ "$latest_tag" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?([-._a-zA-Z0-9]+)?$ ]]; then
    echo "$latest_tag"
    return 0
  fi

  return 1
}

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

# YAML 双引号字符串转义
yaml_escape() {
  local val="$1"
  val="${val//\\/\\\\}"
  val="${val//\"/\\\"}"
  echo "$val"
}

# 校验跳跃端口范围 (格式: START-END, 1 <= START < END <= 65535)
validate_port_range() {
  local range="$1"
  if ! [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    return 1
  fi
  local start_port="${BASH_REMATCH[1]}"
  local end_port="${BASH_REMATCH[2]}"
  if [ "$start_port" -lt 1 ] || [ "$end_port" -gt 65535 ] || [ "$start_port" -ge "$end_port" ]; then
    return 1
  fi
  return 0
}

# 校验域名格式 (支持普通域名与 *.example.com 泛域名，拒绝纯 IP)
validate_domain() {
  local domain="$1"
  if [[ "$domain" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || [[ "$domain" == *:* ]]; then
    return 1
  fi
  if [[ "$domain" =~ ^(\*\.)?([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; then
    return 0
  fi
  return 1
}

# 获取本机公网 IPv4 地址 (命中即返回)
get_public_ip() {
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
  return 1
}

# 可选自动在 Cloudflare 创建/更新灰云 A 记录 (仅 DNS，指向本机公网 IP)
ensure_cloudflare_a_record() {
  local token="$1"
  shift
  local domains=("$@")
  local target_domain="" d
  for d in "${domains[@]}"; do
    if [[ "$d" != \*.* ]]; then
      target_domain="$d"
      break
    fi
  done
  [ -z "$target_domain" ] && return 0

  local public_ip
  public_ip=$(get_public_ip)
  if [ -z "$public_ip" ]; then
    echo "警告：未能自动获取本机公网 IP，跳过 Cloudflare A 记录自动配置。"
    return 0
  fi

  local candidate="$target_domain" zone_resp zone_id=""
  while [[ "$candidate" == *.* ]]; do
    zone_resp=$(curl -sS --max-time 10 \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json" \
      "https://api.cloudflare.com/client/v4/zones?name=${candidate}" 2>/dev/null)
    zone_id=$(echo "$zone_resp" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[a-f0-9]{32}"' | head -n 1 | cut -d'"' -f4)
    [ -n "$zone_id" ] && break
    candidate="${candidate#*.}"
    [[ "$candidate" != *.* ]] && break
  done
  [ -z "$zone_id" ] && return 0

  local rec_resp rec_id rec_ip rec_proxied
  rec_resp=$(curl -sS --max-time 10 \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/zones/${zone_id}/dns_records?type=A&name=${target_domain}" 2>/dev/null)
  rec_id=$(echo "$rec_resp" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[a-f0-9]{32}"' | head -n 1 | cut -d'"' -f4)
  rec_ip=$(echo "$rec_resp" | grep -oE '"content"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 | cut -d'"' -f4)
  rec_proxied=$(echo "$rec_resp" | grep -oE '"proxied"[[:space:]]*:[[:space:]]*(true|false)' | head -n 1 | awk -F':' '{gsub(/[[:space:]]/,"",$2); print $2}')

  if [ -n "$rec_id" ] && [ "$rec_ip" == "$public_ip" ] && [ "$rec_proxied" == "false" ]; then
    echo "Cloudflare 灰云 A 记录已就绪: ${target_domain} -> ${public_ip} (仅 DNS)。"
    return 0
  fi

  local action_desc="创建"
  [ -n "$rec_id" ] && action_desc="更新"
  local confirm_dns
  read -r -p "是否自动在 Cloudflare ${action_desc}灰云 A 记录 (${target_domain} -> ${public_ip}，关闭小黄云)？[Y/n] (默认 Y): " confirm_dns
  confirm_dns=${confirm_dns:-Y}
  if [[ ! "$confirm_dns" =~ ^[Yy]$ ]]; then
    return 0
  fi

  local payload="{\"type\":\"A\",\"name\":\"${target_domain}\",\"content\":\"${public_ip}\",\"ttl\":1,\"proxied\":false}"
  local write_resp
  if [ -n "$rec_id" ]; then
    write_resp=$(curl -sS --max-time 10 -X PUT \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json" \
      --data "${payload}" \
      "https://api.cloudflare.com/client/v4/zones/${zone_id}/dns_records/${rec_id}" 2>/dev/null)
  else
    write_resp=$(curl -sS --max-time 10 -X POST \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json" \
      --data "${payload}" \
      "https://api.cloudflare.com/client/v4/zones/${zone_id}/dns_records" 2>/dev/null)
  fi

  if echo "$write_resp" | grep -Eq '"success"[[:space:]]*:[[:space:]]*true'; then
    echo "Cloudflare 灰云 A 记录已${action_desc}成功: ${target_domain} -> ${public_ip} (仅 DNS)。"
  else
    echo "警告：Cloudflare A 记录自动${action_desc}失败，请稍后在 Cloudflare 面板手动添加。"
  fi
}

# 校验 Cloudflare API Token 状态及目标域名对应 Zone 的 DNS 权限
verify_cloudflare_token_and_zones() {
  local token="$1"
  shift
  local domains=("$@")

  echo "正在通过 Cloudflare API 预检 Token 状态与域名 Zone 权限..."
  local verify_resp
  verify_resp=$(curl -sS --max-time 10 \
    -H "Authorization: Bearer ${token}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/user/tokens/verify" 2>/dev/null)

  if [ -z "$verify_resp" ]; then
    echo "警告：无法连接到 Cloudflare API，跳过权限预检。"
    return 0
  fi

  if ! echo "$verify_resp" | grep -Eq '"status"[[:space:]]*:[[:space:]]*"active"'; then
    echo "错误：Cloudflare API Token 无效或未处于 active 状态，请检查后重新输入。"
    return 1
  fi

  local d clean_domain candidate zone_resp zone_id dns_resp
  for d in "${domains[@]}"; do
    clean_domain="${d#\*.}"
    candidate="$clean_domain"
    zone_id=""

    while [[ "$candidate" == *.* ]]; do
      zone_resp=$(curl -sS --max-time 10 \
        -H "Authorization: Bearer ${token}" \
        -H "Content-Type: application/json" \
        "https://api.cloudflare.com/client/v4/zones?name=${candidate}" 2>/dev/null)
      zone_id=$(echo "$zone_resp" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[a-f0-9]{32}"' | head -n 1 | cut -d'"' -f4)
      if [ -n "$zone_id" ]; then
        break
      fi
      candidate="${candidate#*.}"
      if [[ "$candidate" != *.* ]]; then
        break
      fi
    done

    if [ -z "$zone_id" ]; then
      echo "错误：Cloudflare API Token 无法访问域名 \"${d}\" 所属的 Zone，请检查 Token 绑定的区域范围。"
      return 1
    fi

    dns_resp=$(curl -sS --max-time 10 \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json" \
      "https://api.cloudflare.com/client/v4/zones/${zone_id}/dns_records?per_page=1" 2>/dev/null)
    if ! echo "$dns_resp" | grep -Eq '"success"[[:space:]]*:[[:space:]]*true'; then
      echo "错误：Cloudflare API Token 缺少域名 \"${d}\" 对应 Zone 的 DNS 权限 (需包含 Zone:DNS:Edit)。"
      return 1
    fi
  done

  echo "Cloudflare API Token 及目标域名 Zone 权限校验通过。"
  return 0
}

# 检测无 IPv6 路由但 /etc/resolv.conf 含 IPv6 DNS 的情况 (避免 ACME DNS 校验报 network is unreachable)
check_ipv6_resolv_conf() {
  if [ ! -r /etc/resolv.conf ]; then
    return 0
  fi
  if ! grep -Eq '^[[:space:]]*nameserver[[:space:]]+.*:' /etc/resolv.conf; then
    return 0
  fi

  local ipv6_ok=0
  if check_command ip; then
    if ip -6 route get 2001:4860:4860::8888 >/dev/null 2>&1; then
      ipv6_ok=1
    fi
  elif curl -6 -fsS --max-time 3 https://api64.ipify.org >/dev/null 2>&1; then
    ipv6_ok=1
  fi

  if [ "$ipv6_ok" -eq 0 ]; then
    echo "警告：检测到本机无可用 IPv6 路由，但 /etc/resolv.conf 包含 IPv6 DNS，可能导致 ACME DNS-01 验证报 network is unreachable。"
    local fix_resolv
    read -r -p "是否自动备份 /etc/resolv.conf 并注释其中的 IPv6 DNS (确保保留 IPv4 DNS)？[Y/n] (默认 Y): " fix_resolv
    fix_resolv=${fix_resolv:-Y}
    if [[ "$fix_resolv" =~ ^[Yy]$ ]]; then
      local backup_file="/etc/resolv.conf.bak.$(date +%Y%m%d%H%M%S)"
      cp -f /etc/resolv.conf "$backup_file"
      sed -i -E 's/^([[:space:]]*nameserver[[:space:]]+.*:.*)/# \1/' /etc/resolv.conf
      if ! grep -Eq '^[[:space:]]*nameserver[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' /etc/resolv.conf; then
        {
          echo "nameserver 1.1.1.1"
          echo "nameserver 8.8.8.8"
        } >> /etc/resolv.conf
      fi
      echo "已注释 /etc/resolv.conf 中的 IPv6 DNS (原文件备份至 ${backup_file})。"
    fi
  fi
}

# 检查最近日志是否命中 Let's Encrypt HTTP 429 频控，命中则主动停止服务止损
check_acme_rate_limit() {
  local since_ts="$1"
  local recent_logs
  recent_logs=$(journalctl -u "${SERVICE_FILE_BASENAME}" --since "${since_ts}" --no-pager 2>/dev/null)
  if echo "$recent_logs" | grep -Eqi 'HTTP 429|rateLimited|too many failed authorizations'; then
    systemctl stop "${SERVICE_FILE_BASENAME}" >/dev/null 2>&1 || true
    local retry_hint
    retry_hint=$(echo "$recent_logs" | grep -oE 'retry after [^"]+' | head -n 1)
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "!! 错误：检测到 Let's Encrypt 触发 HTTP 429 频控限制！       !!"
    echo "!! 已自动停止 hysteria2.service 防止继续重试顺延冷却时间。   !!"
    if [ -n "$retry_hint" ]; then
      echo "!! 限制恢复时间: ${retry_hint}"
    fi
    echo "!! 建议：等待冷却结束再运行 sudo $0 start，或换用其他子域名。!!"
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    return 1
  fi
  return 0
}

# 优化系统内核网络参数 (开启 BBR、TFO、关闭空闲慢启动并调大 16MB UDP/TCP 缓冲区)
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
  echo "已应用极致网络内核参数 (BBR + TFO + 关闭空闲慢启动 + 16MB UDP/TCP 缓冲区)。"
}

# 清理临时文件
cleanup_temp() {
  if [ -d "$INSTALL_DIR_TEMP" ]; then
    echo "正在清理临时安装目录: $INSTALL_DIR_TEMP..." >&2
    rm -rf "$INSTALL_DIR_TEMP"
  fi
}
trap cleanup_temp EXIT SIGINT SIGTERM

# 检查 root 权限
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
  if ! check_command curl; then deps_to_install+=("curl"); fi
  # Hysteria2 服务端多端口跳跃依赖 nftables 或 iptables
  if ! check_command nft && ! check_command iptables; then
    deps_to_install+=("iptables")
  fi
  if ! install_packages "${deps_to_install[@]}"; then
    echo "依赖安装失败，无法继续。"
    exit 1
  fi
}

resolve_target_version() {
  if [ -n "${HYSTERIA_VERSION}" ]; then
    HYSTERIA_VERSION=$(normalize_version "${HYSTERIA_VERSION}")
  else
    if ! HYSTERIA_VERSION=$(get_latest_version); then
      echo "错误：无法从 GitHub (${GITHUB_REPO}) 获取最新版本，请检查网络连接，或通过环境变量 HYSTERIA_VERSION 手动指定版本。"
      exit 1
    fi
  fi
}

download_and_install_binary() {
  local ARCH_RAW HYSTERIA_ARCH
  ARCH_RAW=$(uname -m)
  case "$ARCH_RAW" in
    x86_64 | amd64) HYSTERIA_ARCH="amd64" ;;
    aarch64 | arm64) HYSTERIA_ARCH="arm64" ;;
    *) echo "错误：不支持的系统架构 ($ARCH_RAW)。"; exit 1 ;;
  esac
  echo "检测到系统架构: $HYSTERIA_ARCH"

  local FILENAME DOWNLOAD_URL
  FILENAME="hysteria-linux-${HYSTERIA_ARCH}"
  DOWNLOAD_URL="${BASE_URL}/app%2F${HYSTERIA_VERSION}/${FILENAME}"

  mkdir -p "$INSTALL_DIR_TEMP"
  echo "正在从 $DOWNLOAD_URL 下载 Hysteria2..."
  if ! wget -q -O "${INSTALL_DIR_TEMP}/${SERVER_BINARY_NAME}" "$DOWNLOAD_URL"; then
    echo "错误：下载 Hysteria2 失败。"
    exit 1
  fi

  echo "正在安装服务端程序到 ${SERVER_BINARY_PATH} ..."
  if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then
    systemctl stop "${SERVICE_FILE_BASENAME}"
  fi
  if ! mv "${INSTALL_DIR_TEMP}/${SERVER_BINARY_NAME}" "${SERVER_BINARY_PATH}"; then
    echo "错误：移动 ${SERVER_BINARY_NAME} 失败。"
    exit 1
  fi
  chmod +x "${SERVER_BINARY_PATH}"
}

do_install() {
  require_root "install"
  ensure_install_deps
  resolve_target_version

  echo "开始安装/重新配置 Hysteria2 服务 (目标版本: ${HYSTERIA_VERSION})..."
  echo "=================================================="

  # 1. 多端口跳跃范围
  local PORT_RANGE
  while true; do
    read -r -p "请输入多端口跳跃范围 (默认 20000-50000): " PORT_RANGE
    PORT_RANGE=${PORT_RANGE:-20000-50000}
    if validate_port_range "$PORT_RANGE"; then
      break
    else
      echo "错误：端口范围 \"$PORT_RANGE\" 无效，格式应为 起始端口-结束端口 (例如 20000-50000，且 1 <= 起始 < 结束 <= 65535)。"
    fi
  done

  # 2. 域名配置 (仅支持域名 + ACME 证书)
  local DOMAINS_RAW DOMAIN_LIST=()
  while true; do
    read -r -p "请输入绑定域名 (支持多个，用逗号分隔，例如 hy2.example.com): " DOMAINS_RAW
    DOMAINS_RAW="${DOMAINS_RAW// /}"
    if [ -z "$DOMAINS_RAW" ]; then
      echo "错误：域名不能为空。"
      continue
    fi
    IFS=',' read -r -a DOMAIN_LIST <<< "$DOMAINS_RAW"
    local all_valid=1
    for d in "${DOMAIN_LIST[@]}"; do
      if ! validate_domain "$d"; then
        echo "错误：域名 \"$d\" 格式无效（本脚本仅支持域名配置，不支持 IP）。"
        all_valid=0
        break
      fi
    done
    if [ "$all_valid" -eq 1 ]; then
      break
    fi
  done

  # 3. ACME 邮箱
  local ACME_EMAIL
  while true; do
    read -r -p "请输入 ACME 证书申请邮箱 (用于接收证书到期通知): " ACME_EMAIL
    if [[ "$ACME_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
      break
    else
      echo "错误：邮箱格式无效，请重新输入。"
    fi
  done

  # 4. ACME 验证方式
  echo "请选择 ACME 证书验证方式:"
  echo "  1) Cloudflare DNS-01 验证 (推荐，无需占用 80/443 端口，支持泛域名)"
  echo "  2) HTTP/TLS 自动验证 (无需 API Token，需确保 80/443 端口可从公网访问，不支持泛域名)"
  local ACME_MODE CF_API_TOKEN=""
  while true; do
    read -r -p "请输入选项 [1-2] (默认 1): " ACME_MODE
    ACME_MODE=${ACME_MODE:-1}
    if [ "$ACME_MODE" == "1" ]; then
      while true; do
        read -r -s -p "请输入 Cloudflare API Token (需具备目标域名的 Zone:DNS:Edit 权限): " CF_API_TOKEN
        echo
        if [ -z "$CF_API_TOKEN" ]; then
          echo "错误：Cloudflare API Token 不能为空。"
          continue
        fi
        if verify_cloudflare_token_and_zones "$CF_API_TOKEN" "${DOMAIN_LIST[@]}"; then
          break
        fi
        local retry_cf
        read -r -p "是否重新输入 Cloudflare API Token？[Y/n] (默认 Y，输入 n 忽略并继续): " retry_cf
        retry_cf=${retry_cf:-Y}
        if [[ ! "$retry_cf" =~ ^[Yy]$ ]]; then
          break
        fi
      done
      check_ipv6_resolv_conf
      ensure_cloudflare_a_record "$CF_API_TOKEN" "${DOMAIN_LIST[@]}"
      break
    elif [ "$ACME_MODE" == "2" ]; then
      local has_wildcard=0
      for d in "${DOMAIN_LIST[@]}"; do
        if [[ "$d" == \*.* ]]; then
          has_wildcard=1
          break
        fi
      done
      if [ "$has_wildcard" -eq 1 ]; then
        echo "错误：HTTP/TLS 验证不支持泛域名 (*.example.com)，请选择方式 1 (Cloudflare DNS-01)。"
        continue
      fi
      break
    else
      echo "错误：无效选项，请输入 1 或 2。"
    fi
  done

  # 5. 连接密码
  local HY2_PASSWORD HY2_PASSWORD_CONFIRM
  while true; do
    read -r -s -p "请输入 Hysteria2 连接密码 (直接回车自动生成随机强密码): " HY2_PASSWORD
    echo
    if [ -z "$HY2_PASSWORD" ]; then
      HY2_PASSWORD=$(generate_random_password)
      if [ -z "$HY2_PASSWORD" ]; then
        echo "错误：自动生成随机密码失败，请手动输入密码。"
        continue
      fi
      echo "已自动生成 24 位随机强密码。"
      break
    fi
    read -r -s -p "请再次输入密码以确认: " HY2_PASSWORD_CONFIRM
    echo
    if [ "$HY2_PASSWORD" == "$HY2_PASSWORD_CONFIRM" ]; then
      break
    else
      echo "两次输入的密码不一致，请重新输入。"
    fi
  done

  download_and_install_binary
  optimize_network_sysctl

  echo "正在生成配置文件: ${CONFIG_FILE} ..."
  mkdir -p "${CONFIG_DIR}"
  chmod 700 "${CONFIG_DIR}"

  local escaped_email escaped_password escaped_token
  escaped_email=$(yaml_escape "${ACME_EMAIL}")
  escaped_password=$(yaml_escape "${HY2_PASSWORD}")

  {
    echo "# Hysteria2 服务端配置 (由 hysteria2_manager.sh 自动生成)"
    echo "listen: :${PORT_RANGE}"
    echo ""
    echo "acme:"
    echo "  domains:"
    for d in "${DOMAIN_LIST[@]}"; do
      echo "    - \"${d}\""
    done
    echo "  email: \"${escaped_email}\""
    if [ "$ACME_MODE" == "1" ]; then
      escaped_token=$(yaml_escape "${CF_API_TOKEN}")
      echo "  type: dns"
      echo "  dns:"
      echo "    name: cloudflare"
      echo "    config:"
      echo "      cloudflare_api_token: \"${escaped_token}\""
    fi
    cat << 'EOF'

# QUIC 参数
quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
  maxIdleTimeout: 30s
  maxIncomingStreams: 1024
  disablePathMTUDiscovery: false

# UDP 转发
disableUDP: false
udpIdleTimeout: 60s
EOF
    echo ""
    echo "# 身份验证"
    echo "auth:"
    echo "  type: password"
    echo "  password: \"${escaped_password}\""
    cat << 'EOF'

# 伪装返回固定字符串
masquerade:
  type: string
  string:
    content: "Hello, World!"
    statusCode: 200
    headers:
      content-type: text/plain
EOF
  } > "${CONFIG_FILE}"
  chmod 600 "${CONFIG_FILE}"

  echo "正在创建/更新 systemd 服务文件: ${SERVICE_FILE} ..."
  cat > "$SERVICE_FILE" << EOF
[Unit]
Description=Hysteria2 Server (Version ${HYSTERIA_VERSION})
Documentation=https://v2.hysteria.network/
After=network.target network-online.target
Wants=network-online.target
StartLimitIntervalSec=300
StartLimitBurst=3

[Service]
Type=simple
WorkingDirectory=${CONFIG_DIR}
ExecStart=${SERVER_BINARY_PATH} server -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=15
LimitNOFILE=1048576
User=root
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  echo "正在重载 systemd 配置并启动 Hysteria2 服务..."
  systemctl daemon-reload
  if ! systemctl enable "${SERVICE_FILE_BASENAME}"; then
    echo "错误：设置开机自启失败。"
    exit 1
  fi
  local start_ts
  start_ts=$(date "+%Y-%m-%d %H:%M:%S")
  if ! systemctl restart "${SERVICE_FILE_BASENAME}"; then
    echo "错误：启动/重启 Hysteria2 服务失败。请检查日志。"
    status_service
    journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager
    exit 1
  fi

  sleep 3
  if ! check_acme_rate_limit "${start_ts}"; then
    exit 1
  fi
  if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then
    echo ""
    echo "🎉 Hysteria2 服务已成功安装并启动！🎉"
    local primary_domain
    primary_domain=$(pick_client_domain "${DOMAIN_LIST[@]}")
    display_connection_info "${primary_domain}" "${PORT_RANGE}" "${HY2_PASSWORD}"
    display_firewall_hint "${PORT_RANGE}" "${ACME_MODE}"
    if [ -x "/usr/local/bin/proxy-sub" ]; then
      /usr/local/bin/proxy-sub sync || true
    fi
    display_manage_commands
  else
    echo "错误：Hysteria2 服务未能成功启动。"
    status_service
    journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager
    exit 1
  fi
}

do_update() {
  require_root "update"

  if [ ! -f "${SERVER_BINARY_PATH}" ] || [ ! -f "${SERVICE_FILE}" ]; then
    echo "错误：尚未检测到已安装的 Hysteria2 服务，请先运行 'sudo $0 install'。"
    exit 1
  fi

  ensure_install_deps

  local CURRENT_VERSION
  CURRENT_VERSION=$(grep -oE 'Version [^)]+' "${SERVICE_FILE}" 2>/dev/null | head -n 1 | awk '{print $2}')
  if [ -z "${CURRENT_VERSION}" ]; then
    CURRENT_VERSION=$("${SERVER_BINARY_PATH}" version 2>/dev/null | awk '/^Version:/ {print $2}' | head -n 1)
  fi
  CURRENT_VERSION=$(normalize_version "${CURRENT_VERSION}")

  resolve_target_version

  if [ -n "${CURRENT_VERSION}" ] && [ "${CURRENT_VERSION}" == "${HYSTERIA_VERSION}" ]; then
    echo "当前已安装版本 (${CURRENT_VERSION}) 已是目标版本，无需更新。"
    return 0
  fi

  echo "开始更新 Hysteria2 服务端 (${CURRENT_VERSION:-未知版本} -> ${HYSTERIA_VERSION})，保留现有配置与证书..."
  echo "=================================================="

  download_and_install_binary
  optimize_network_sysctl

  if grep -q '^Description=' "${SERVICE_FILE}"; then
    sed -i "s|^Description=.*|Description=Hysteria2 Server (Version ${HYSTERIA_VERSION})|" "${SERVICE_FILE}"
  fi

  echo "正在重载 systemd 配置并重启 Hysteria2 服务..."
  systemctl daemon-reload
  if ! systemctl restart "${SERVICE_FILE_BASENAME}"; then
    echo "错误：重启 Hysteria2 服务失败。请检查日志。"
    status_service
    journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager
    exit 1
  fi

  sleep 2
  if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then
    echo "🎉 Hysteria2 服务端已成功更新至 ${HYSTERIA_VERSION} 并重新启动！🎉"
  else
    echo "错误：Hysteria2 服务未能成功启动。"
    status_service
    journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager
    exit 1
  fi
}

do_uninstall() {
  require_root "uninstall"
  echo "正在卸载 Hysteria2 服务..."
  if systemctl list-unit-files | grep -q "${SERVICE_FILE_BASENAME}"; then
    systemctl stop "${SERVICE_FILE_BASENAME}"
    systemctl disable "${SERVICE_FILE_BASENAME}"
    rm -f "${SERVICE_FILE}"
    echo "Systemd 服务文件 ${SERVICE_FILE} 已移除。"
    systemctl daemon-reload
    systemctl reset-failed
    echo "Systemd 配置已重载。"
  else
    echo "未找到 Hysteria2 Systemd 服务。"
  fi

  if [ -f "${SERVER_BINARY_PATH}" ]; then
    rm -f "${SERVER_BINARY_PATH}"
    echo "服务端程序 ${SERVER_BINARY_PATH} 已移除。"
  else
    echo "未找到服务端程序 ${SERVER_BINARY_PATH}。"
  fi

  if [ -d "${CONFIG_DIR}" ]; then
    rm -rf "${CONFIG_DIR}"
    echo "配置与证书目录 ${CONFIG_DIR} 已移除。"
  fi

  if [ -x "/usr/local/bin/proxy-sub" ]; then
    /usr/local/bin/proxy-sub sync || true
  fi

  echo "Hysteria2 服务卸载完成。"
}

start_service() { require_root "start"; echo "正在启动 Hysteria2 服务..."; systemctl start "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
stop_service() { require_root "stop"; echo "正在停止 Hysteria2 服务..."; systemctl stop "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
restart_service() { require_root "restart"; echo "正在重启 Hysteria2 服务..."; systemctl restart "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
status_service() { echo "Hysteria2 服务状态:"; systemctl status "${SERVICE_FILE_BASENAME}" --no-pager; }
log_service() { echo "显示 Hysteria2 服务日志 (按 Ctrl+C 退出):"; journalctl -u "${SERVICE_FILE_BASENAME}" -f "$@"; }

# 优先选择非泛域名作为客户端连接域名；若只有泛域名则去掉 *. 前缀
pick_client_domain() {
  local first=""
  for d in "$@"; do
    if [ -z "$first" ]; then
      first="$d"
    fi
    if [[ "$d" != \*.* ]]; then
      echo "$d"
      return 0
    fi
  done
  echo "${first#\*.}"
}

display_connection_info() {
  local server_domain="$1"
  local port_range="$2"
  local server_password="$3"
  local start_port="${port_range%%-*}"
  local yaml_password
  yaml_password=$(yaml_escape "${server_password}")

  echo "-----------------------------------------------"
  echo "【mihomo (Clash Meta) 客户端配置】"
  echo "proxies:"
  echo "  - name: \"Hysteria2-${port_range}\""
  echo "    type: hysteria2"
  echo "    server: ${server_domain}"
  echo "    port: ${start_port}"
  echo "    ports: ${port_range}"
  echo "    hop-interval: 30"
  echo "    password: \"${yaml_password}\""
  echo "    sni: ${server_domain}"
  echo "    skip-cert-verify: false"
  echo "    fast-open: true"
  echo "    up: \"20 Mbps\""
  echo "    down: \"35 Mbps\""
  echo "-----------------------------------------------"
  echo "提示：请确保域名 ${server_domain} 的 DNS 解析已指向本机公网 IP。"
  echo "-----------------------------------------------"
}

display_firewall_hint() {
  local port_range="$1"
  local acme_mode="$2"
  local ufw_range="${port_range//-/:}"

  echo "【端口放行提醒】"
  echo "  1. 请在云服务商控制台（安全组/防火墙）放行入站端口: UDP ${port_range}"
  if check_command ufw && ufw status 2>/dev/null | grep -qi "Status: active"; then
    local allow_fw
    read -r -p "  2. 检测到本机 ufw 防火墙已启用，是否立即自动放行 UDP ${port_range}？[Y/n] (默认 Y): " allow_fw
    allow_fw=${allow_fw:-Y}
    if [[ "$allow_fw" =~ ^[Yy]$ ]]; then
      if ufw allow "${ufw_range}/udp" >/dev/null 2>&1; then
        echo "     已自动放行 ufw: UDP ${port_range}"
      else
        echo "     自动放行失败，请手动执行: sudo ufw allow ${ufw_range}/udp"
      fi
    else
      echo "     请手动执行: sudo ufw allow ${ufw_range}/udp"
    fi
  elif check_command firewall-cmd && systemctl is-active --quiet firewalld 2>/dev/null; then
    local allow_fw
    read -r -p "  2. 检测到本机 firewalld 防火墙已启用，是否立即自动放行 UDP ${port_range}？[Y/n] (默认 Y): " allow_fw
    allow_fw=${allow_fw:-Y}
    if [[ "$allow_fw" =~ ^[Yy]$ ]]; then
      if firewall-cmd --permanent --add-port="${port_range}/udp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
        echo "     已自动放行 firewalld: UDP ${port_range}"
      else
        echo "     自动放行失败，请手动执行: sudo firewall-cmd --permanent --add-port=${port_range}/udp && sudo firewall-cmd --reload"
      fi
    else
      echo "     请手动执行: sudo firewall-cmd --permanent --add-port=${port_range}/udp && sudo firewall-cmd --reload"
    fi
  else
    echo "  2. 如本机启用了 ufw / firewalld / iptables，请同步放行 UDP ${port_range} 端口。"
  fi
  if [ "$acme_mode" == "2" ]; then
    echo "  3. 你选择了 HTTP/TLS 方式申请 ACME 证书，请同时确保 TCP 80 / 443 端口可从公网访问。"
  fi
  echo "-----------------------------------------------"
}

show_config() {
  if [ ! -f "${CONFIG_FILE}" ]; then
    echo "错误：Hysteria2 服务似乎尚未安装 (未找到 ${CONFIG_FILE})。"
    echo "请先运行 'sudo $0 install'。"
    exit 1
  fi

  if [ ! -r "${CONFIG_FILE}" ]; then
    echo "错误：无权限读取 ${CONFIG_FILE}，请使用 'sudo $0 config' 再次尝试。"
    exit 1
  fi

  local port_range saved_password domain_entries=()
  port_range=$(sed -nE 's/^listen:[[:space:]]*[^[:space:]]*:([0-9]+-[0-9]+)[[:space:]]*$/\1/p' "${CONFIG_FILE}" | head -n 1)

  local in_domains=0 line trimmed
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*domains:[[:space:]]*$ ]]; then
      in_domains=1
      continue
    fi
    if [ "$in_domains" -eq 1 ]; then
      if [[ "$line" =~ ^[[:space:]]*-[[:space:]]*\"?([^\"]+)\"?[[:space:]]*$ ]]; then
        trimmed="${BASH_REMATCH[1]}"
        trimmed="${trimmed%\"}"
        trimmed="${trimmed#\"}"
        domain_entries+=("$trimmed")
      else
        in_domains=0
      fi
    fi
  done < "${CONFIG_FILE}"

  saved_password=$(awk '
    /^auth:/ { in_auth=1; next }
    /^[^[:space:]]/ { in_auth=0 }
    in_auth && /^[[:space:]]+password:/ {
      sub(/^[[:space:]]+password:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      if (substr($0, 1, 1) == "\"" && substr($0, length($0), 1) == "\"") {
        $0 = substr($0, 2, length($0) - 2)
        gsub(/\\"/, "\"")
        gsub(/\\\\/, "\\")
      }
      print
      exit
    }
  ' "${CONFIG_FILE}")

  if [ -z "${port_range}" ] || [ ${#domain_entries[@]} -eq 0 ] || [ -z "${saved_password}" ]; then
    echo "错误：无法完整解析 ${CONFIG_FILE}，请手动检查该配置文件。"
    exit 1
  fi

  local primary_domain
  primary_domain=$(pick_client_domain "${domain_entries[@]}")
  display_connection_info "${primary_domain}" "${port_range}" "${saved_password}"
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
  echo "  查看配置  : sudo $0 config"
  echo "  查看帮助  : $0 help"
  echo "-----------------------------------------------"
}

show_help_menu() {
  echo "Hysteria2 服务端管理脚本"
  echo "用法: $0 [命令]"
  echo ""
  echo "可用命令:"
  printf "  %-12s %s\n" "install" "安装或重新配置 Hysteria2 服务 (需要sudo)"
  printf "  %-12s %s\n" "update" "更新 Hysteria2 服务端程序并保留现有配置 (需要sudo)"
  printf "  %-12s %s\n" "uninstall" "卸载 Hysteria2 服务及配置文件 (需要sudo)"
  printf "  %-12s %s\n" "start" "启动 Hysteria2 服务 (需要sudo)"
  printf "  %-12s %s\n" "stop" "停止 Hysteria2 服务 (需要sudo)"
  printf "  %-12s %s\n" "restart" "重启 Hysteria2 服务 (需要sudo)"
  printf "  %-12s %s\n" "status" "查看服务当前状态"
  printf "  %-12s %s\n" "log" "实时查看服务日志 (例如: $0 log -n 100)"
  printf "  %-12s %s\n" "config" "查看当前 mihomo 客户端配置 (需要sudo)"
  printf "  %-12s %s\n" "help" "显示此帮助菜单"
  echo ""
  echo "示例: sudo $0 install"
}

# --- 主程序入口 ---
main() {
  ACTION="$1"
  shift

  case "$ACTION" in
    install) do_install ;;
    update) do_update ;;
    uninstall) do_uninstall ;;
    start) start_service ;;
    stop) stop_service ;;
    restart) restart_service ;;
    status) status_service ;;
    log) log_service "$@" ;;
    config) show_config ;;
    "" | "-h" | "--help" | "help") show_help_menu ;;
    *)
      echo "错误：无效的命令 '$ACTION'" >&2
      show_help_menu
      exit 1
      ;;
  esac
}

main "$@"
