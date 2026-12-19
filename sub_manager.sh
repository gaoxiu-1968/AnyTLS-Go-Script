#!/bin/bash

# Mihomo 订阅聚合与托管脚本 (极简 Python + Systemd)
# 自动采集本机 AnyTLS 与 Hysteria2 节点，生成含完整分流规则的 mihomo 订阅配置

# --- 全局配置参数 ---
BIN_DIR="/usr/local/bin"
MANAGER_INSTALL_PATH="${BIN_DIR}/proxy-sub"
SERVER_SCRIPT_PATH="${BIN_DIR}/proxy-sub-server.py"
SUB_DIR="/etc/proxy-sub"
ENV_FILE="${SUB_DIR}/sub.env"
TEMPLATE_FILE="${SUB_DIR}/template.yaml"
CUSTOM_RULES_FILE="${SUB_DIR}/custom_rules.yaml"
FULL_CONFIG_FILE="${SUB_DIR}/mihomo.yaml"
NODES_CONFIG_FILE="${SUB_DIR}/nodes.yaml"
SERVICE_FILE_BASENAME="proxy-sub.service"
SERVICE_FILE="/etc/systemd/system/${SERVICE_FILE_BASENAME}"

# 已安装的代理服务路径 (用于自动采集节点)
ANYTLS_SERVICE_FILE="/etc/systemd/system/anytls-server.service"
HY2_CONFIG_FILE="/etc/hysteria/config.yaml"

# --- 工具函数 ---

check_command() {
  command -v "$1" >/dev/null 2>&1
}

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
  return 0
}

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "错误：此操作 '$1' 需要 root 权限。请使用 'sudo $0 $1' 再次尝试。"
    exit 1
  fi
}

generate_random_token() {
  local token=""
  if [ -r /dev/urandom ]; then
    token=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32)
  fi
  if [ ${#token} -lt 32 ] && check_command openssl; then
    token=$(openssl rand -base64 40 | tr -dc 'A-Za-z0-9' | head -c 32)
  fi
  echo "$token"
}

yaml_escape() {
  local val="$1"
  val="${val//\\/\\\\}"
  val="${val//\"/\\\"}"
  echo "$val"
}

get_public_ip() {
  local urls=(
    "https://api.ipify.org"
    "https://ipinfo.io/ip"
    "https://checkip.amazonaws.com"
    "https://icanhazip.com"
  )
  local ip_candidate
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

# 从 Hysteria2 配置提取主域名 (优先非泛域名)
detect_hy2_domain() {
  if [ ! -r "${HY2_CONFIG_FILE}" ]; then
    return 1
  fi
  local in_domains=0 line trimmed first=""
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
        [ -z "$first" ] && first="$trimmed"
        if [[ "$trimmed" != \*.* ]]; then
          echo "$trimmed"
          return 0
        fi
      else
        in_domains=0
      fi
    fi
  done < "${HY2_CONFIG_FILE}"

  if [ -n "$first" ]; then
    echo "${first#\*.}"
    return 0
  fi
  return 1
}

# 仅在 /etc/hysteria 的 certificates 目录下查找匹配域名的 ACME 证书 (兼容精确域名与泛域名 wildcard_.*)
detect_acme_cert_pairs() {
  local domain="$1"
  local cert_root="/etc/hysteria"
  [ -z "$domain" ] || [ ! -d "$cert_root" ] && return 1

  local wildcard_name=""
  if [[ "$domain" == *.*.* ]]; then
    wildcard_name="wildcard_.${domain#*.}.crt"
  fi

  local crt key found=0
  while IFS= read -r crt; do
    [ -z "$crt" ] && continue
    key="${crt%.crt}.key"
    if [ -f "$key" ]; then
      echo "${crt}|${key}"
      found=1
    fi
  done < <(
    if [ -n "$wildcard_name" ]; then
      find "$cert_root" -type f -path "*/certificates/*" \( -name "${domain}.crt" -o -name "${wildcard_name}" \) 2>/dev/null | sort
    else
      find "$cert_root" -type f -path "*/certificates/*" -name "${domain}.crt" 2>/dev/null | sort
    fi
  )

  [ "$found" -eq 1 ]
}

# 基于自定义模板 (/etc/proxy-sub/template.yaml) 注入最新节点与策略组
render_from_template() {
  local template_path="$1"
  local nodes_path="$2"
  local output_path="$3"
  shift 3

  # 故障转移组通过环境变量 FAILOVER_GROUP 传入 (格式: 组名|成员1|成员2...)
  python3 - "$template_path" "$nodes_path" "$output_path" "$@" << 'PYEOF'
import os
import re
import sys

template_path, nodes_path, output_path = sys.argv[1:4]
proxy_names = sys.argv[4:]

failover_groups = []
for raw in os.environ.get("FAILOVER_GROUP", "").splitlines():
    parts = [p for p in raw.split("|") if p]
    if len(parts) >= 2:
        failover_groups.append((parts[0], parts[1:]))
failover_group_names = [g[0] for g in failover_groups]

# 客户端低延迟全局选项 (模板中未显式配置时自动补充)
perf_defaults = [
    ("tcp-concurrent", "tcp-concurrent: true # 域名解析出多个 IP 时并发连接，取最快的"),
]


def render_failover_groups(item_indent="  "):
    res = []
    for gname, members in failover_groups:
        res.append(f'{item_indent}- name: "{gname}"')
        res.append(f"{item_indent}  type: fallback")
        res.append(f"{item_indent}  url: https://www.gstatic.com/generate_204")
        res.append(f"{item_indent}  interval: 120")
        res.append(f"{item_indent}  timeout: 3000")
        res.append(f"{item_indent}  proxies:")
        for m in members:
            res.append(f'{item_indent}    - "{m}"')
    return res

with open(nodes_path, "r", encoding="utf-8") as f:
    nodes_lines = [line for line in f.read().splitlines() if not line.lstrip().startswith("#")]
while nodes_lines and not nodes_lines[0].strip():
    nodes_lines.pop(0)
while nodes_lines and not nodes_lines[-1].strip():
    nodes_lines.pop()

with open(template_path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()

top_key_re = re.compile(r"^[A-Za-z0-9_-]+\s*:")
proxies_top_re = re.compile(r"^proxies\s*:")
groups_top_re = re.compile(r"^proxy-groups\s*:")
group_name_re = re.compile(r"^\s*-\s*name\s*:\s*(.+?)\s*$")
group_proxies_re = re.compile(r"^(\s+)proxies\s*:")

def clean_yaml_scalar(val: str) -> str:
    val = re.sub(r"\s+#.*$", "", val).strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        return val[1:-1]
    return val

existing_top_keys = {m.group(1) for m in (re.match(r"^([A-Za-z0-9_-]+)\s*:", l) for l in lines) if m}
out = [text for key, text in perf_defaults if key not in existing_top_keys]
i = 0
n = len(lines)
in_proxy_groups = False
current_group = None

while i < n:
    line = lines[i]

    # Top-level key transition
    if top_key_re.match(line):
        if proxies_top_re.match(line):
            in_proxy_groups = False
            current_group = None
            out.extend(nodes_lines if nodes_lines else ["proxies: []"])
            i += 1
            while i < n and not top_key_re.match(lines[i]):
                i += 1
            continue
        elif groups_top_re.match(line):
            in_proxy_groups = True
            current_group = None
            out.append(line)
            out.extend(render_failover_groups())
            i += 1
            continue
        else:
            in_proxy_groups = False
            current_group = None
            out.append(line)
            i += 1
            continue

    if in_proxy_groups:
        m_name = group_name_re.match(line)
        if m_name:
            current_group = clean_yaml_scalar(m_name.group(1))
            out.append(line)
            i += 1
            continue

        m_gp = group_proxies_re.match(line)
        if m_gp and current_group in ("🚀 节点选择", "♻️ 自动选择"):
            indent = m_gp.group(1)
            item_indent = indent + "  "
            out.append(f"{indent}proxies:")
            if current_group == "🚀 节点选择":
                for gname in failover_group_names:
                    out.append(f'{item_indent}- "{gname}"')
                if proxy_names:
                    out.append(f'{item_indent}- "♻️ 自动选择"')
                    for pname in proxy_names:
                        out.append(f'{item_indent}- "{pname}"')
                out.append(f"{item_indent}- DIRECT")
            else:  # ♻️ 自动选择
                if proxy_names:
                    for pname in proxy_names:
                        out.append(f'{item_indent}- "{pname}"')
                else:
                    out.append(f"{item_indent}- DIRECT")
            i += 1
            # Skip old list items under this proxies: key
            while i < n:
                nxt = lines[i]
                if not nxt.strip():
                    i += 1
                    continue
                if nxt.startswith(indent + " ") and nxt.lstrip().startswith("-"):
                    i += 1
                    continue
                break
            continue

    out.append(line)
    i += 1

with open(output_path, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
PYEOF
}

# --- 节点采集与 mihomo 订阅生成 ---

sync_subscription() {
  require_root "sync"

  # 若当前从下载的脚本运行 sync，自动同步更新 /usr/local/bin/proxy-sub 副本
  if [ -f "$0" ] && [ -f "${MANAGER_INSTALL_PATH}" ]; then
    local self_path
    self_path=$(realpath "$0" 2>/dev/null || echo "$0")
    if [ "${self_path}" != "${MANAGER_INSTALL_PATH}" ]; then
      cp -f "$0" "${MANAGER_INSTALL_PATH}"
      chmod 755 "${MANAGER_INSTALL_PATH}"
    fi
  fi

  mkdir -p "${SUB_DIR}"
  chmod 700 "${SUB_DIR}"

  # Hysteria2 Brutal 带宽 (默认 20/35 Mbps，略低于 5 MB/s 限速避免队列积压；填 bbr 则使用 BBR 自适应)
  local HY2_UP HY2_DOWN
  if [ -r "${ENV_FILE}" ]; then
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
  fi
  HY2_UP="${HY2_UP:-20 Mbps}"
  HY2_DOWN="${HY2_DOWN:-35 Mbps}"

  local proxy_blocks=""
  local proxy_names=()
  local server_ip=""
  local anytls_node="" hy2_node=""

  # 1. 采集本机 AnyTLS 节点
  if [ -r "${ANYTLS_SERVICE_FILE}" ]; then
    local exec_line anytls_port anytls_password escaped_pwd
    exec_line=$(grep -m 1 '^ExecStart=' "${ANYTLS_SERVICE_FILE}")
    anytls_port=$(echo "${exec_line}" | sed -nE 's/.*-l[[:space:]]+[^[:space:]]+:([0-9]+).*/\1/p')
    if [[ "${exec_line}" =~ -p[[:space:]]+\"(.*)\"$ ]]; then
      anytls_password="${BASH_REMATCH[1]}"
    elif [[ "${exec_line}" =~ -p[[:space:]]+([^[:space:]]+) ]]; then
      anytls_password="${BASH_REMATCH[1]}"
    fi

    if [ -n "${anytls_port}" ] && [ -n "${anytls_password}" ]; then
      server_ip=$(get_public_ip)
      if [ -z "${server_ip}" ]; then
        server_ip="${SUB_HOST:-YOUR_SERVER_IP}"
      fi
      escaped_pwd=$(yaml_escape "${anytls_password}")
      anytls_node="AnyTLS-${anytls_port}"
      proxy_blocks+="  - name: \"${anytls_node}\"
    type: anytls
    server: ${server_ip}
    port: ${anytls_port}
    password: \"${escaped_pwd}\"
    client-fingerprint: chrome
    udp: true
    skip-cert-verify: true
"
    fi
  fi

  # 2. 采集本机 Hysteria2 节点
  if [ -r "${HY2_CONFIG_FILE}" ]; then
    local hy2_range hy2_start hy2_domain hy2_password escaped_hy2_pwd
    hy2_range=$(sed -nE 's/^listen:[[:space:]]*[^[:space:]]*:([0-9]+-[0-9]+)[[:space:]]*$/\1/p' "${HY2_CONFIG_FILE}" | head -n 1)
    hy2_domain=$(detect_hy2_domain)
    hy2_password=$(awk '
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
    ' "${HY2_CONFIG_FILE}")

    if [ -n "${hy2_range}" ] && [ -n "${hy2_domain}" ] && [ -n "${hy2_password}" ]; then
      hy2_start="${hy2_range%%-*}"
      escaped_hy2_pwd=$(yaml_escape "${hy2_password}")
      hy2_node="Hysteria2-${hy2_range}"
      proxy_blocks+="  - name: \"${hy2_node}\"
    type: hysteria2
    server: ${hy2_domain}
    port: ${hy2_start}
    ports: ${hy2_range}
    hop-interval: \"20-60\"
    password: \"${escaped_hy2_pwd}\"
    sni: ${hy2_domain}
    skip-cert-verify: false
"
      if [ -n "${HY2_UP}" ] && [ -n "${HY2_DOWN}" ] && \
         [[ ! "${HY2_UP}" =~ ^[Bb][Bb][Rr]$ ]] && [[ ! "${HY2_DOWN}" =~ ^[Bb][Bb][Rr]$ ]]; then
        proxy_blocks+="    up: \"$(yaml_escape "${HY2_UP}")\"
    down: \"$(yaml_escape "${HY2_DOWN}")\"
"
      fi
    fi
  fi

  # 节点顺序: Hysteria2 (抗丢包) 优先，AnyTLS (TCP 预建会话) 作为 UDP 受限或大带宽时的补充
  [ -n "${hy2_node}" ] && proxy_names+=("${hy2_node}")
  [ -n "${anytls_node}" ] && proxy_names+=("${anytls_node}")

  # 故障转移组: 同时存在两个节点时，优先 Hysteria2，UDP 被限速/阻断时自动切 AnyTLS
  local failover_group=""
  local failover_group_name=""
  if [ -n "${hy2_node}" ] && [ -n "${anytls_node}" ]; then
    failover_group_name="⚡ 故障转移"
    failover_group="${failover_group_name}|${hy2_node}|${anytls_node}"
  fi

  # 3. 写入纯节点池文件 (nodes.yaml)
  {
    echo "# 自动生成的 mihomo 纯节点池 (由 proxy-sub sync 维护)"
    if [ ${#proxy_names[@]} -eq 0 ]; then
      echo "proxies: []"
    else
      echo "proxies:"
      printf "%s" "${proxy_blocks}"
    fi
  } > "${NODES_CONFIG_FILE}"
  chmod 600 "${NODES_CONFIG_FILE}"

  # 4. 写入含完整分流规则的 mihomo.yaml (优先使用自定义模板 /etc/proxy-sub/template.yaml)
  if [ -f "${TEMPLATE_FILE}" ]; then
    FAILOVER_GROUP="${failover_group}" render_from_template "${TEMPLATE_FILE}" "${NODES_CONFIG_FILE}" "${FULL_CONFIG_FILE}" "${proxy_names[@]}"
    chmod 600 "${FULL_CONFIG_FILE}"
    echo "订阅配置已基于自定义模板 (${TEMPLATE_FILE}) 同步完成，当前包含 ${#proxy_names[@]} 个节点：${proxy_names[*]:-无}"
    return 0
  fi

  local name_lines=""
  local n
  for n in "${proxy_names[@]}"; do
    name_lines+="      - \"${n}\"\n"
  done

  {
    cat << 'EOF'
# Mihomo (Clash Meta) 完整订阅配置
# 由 sub_manager.sh 自动生成，请勿手动修改 proxies 段落

mixed-port: 7897
allow-lan: false
mode: rule
log-level: error
ipv6: false
tcp-concurrent: true

profile:
  store-selected: true
  store-fake-ip: false

geodata-mode: true
geo-auto-update: false
geox-url:
  geoip: "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat"
  geosite: "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat"

dns:
  enable: true
  ipv6: false
  cache-algorithm: arc
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "+.uama.cc"
    - "+.lcfw.co"
    - "localhost.ptlogin2.qq.com"
    - "+.msftconnecttest.com"
    - "+.msftncsi.com"
    - "+.stun.*.*"
    - "+.stun.*.*.*"
    - "time.*.com"
    - "ntp.*.com"
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  nameserver-policy:
    "+.uama.cc": system
    "+.lcfw.co": system
  nameserver:
    - system
    - 223.5.5.5
    - 119.29.29.29
  proxy-server-nameserver:
    - 223.5.5.5
    - 119.29.29.29

EOF

    if [ ${#proxy_names[@]} -eq 0 ]; then
      echo "proxies: []"
    else
      echo "proxies:"
      printf "%s" "${proxy_blocks}"
    fi

    echo ""
    echo "proxy-groups:"
    if [ -n "${failover_group}" ]; then
      echo "  - name: \"${failover_group_name}\""
      echo "    type: fallback"
      echo "    url: http://www.gstatic.com/generate_204"
      echo "    interval: 120"
      echo "    timeout: 3000"
      echo "    proxies:"
      echo "      - \"${hy2_node}\""
      echo "      - \"${anytls_node}\""
      echo ""
    fi
    echo "  - name: \"🚀 节点选择\""
    echo "    type: select"
    echo "    proxies:"
    if [ -n "${failover_group_name}" ]; then
      echo "      - \"${failover_group_name}\""
    fi
    if [ ${#proxy_names[@]} -gt 0 ]; then
      echo "      - \"♻️ 自动选择\""
      printf "%b" "${name_lines}"
    fi
    echo "      - DIRECT"
    echo ""
    echo "  - name: \"♻️ 自动选择\""
    echo "    type: url-test"
    echo "    url: http://www.gstatic.com/generate_204"
    echo "    interval: 180"
    echo "    tolerance: 30"
    echo "    lazy: true"
    echo "    proxies:"
    if [ ${#proxy_names[@]} -gt 0 ]; then
      printf "%b" "${name_lines}"
    else
      echo "      - DIRECT"
    fi
    echo ""
    echo "  - name: \"🤖 AI 服务\""
    echo "    type: select"
    echo "    proxies:"
    echo "      - \"🚀 节点选择\""
    if [ ${#proxy_names[@]} -gt 0 ]; then
      printf "%b" "${name_lines}"
    fi
    echo ""
    echo "  - name: \"🛑 广告拦截\""
    echo "    type: select"
    echo "    proxies:"
    echo "      - REJECT"
    echo "      - DIRECT"
    echo ""
    echo "  - name: \"🐟 漏网之鱼\""
    echo "    type: select"
    echo "    proxies:"
    echo "      - \"🚀 节点选择\""
    echo "      - DIRECT"

    echo ""
    echo "rules:"
    if [ -r "${CUSTOM_RULES_FILE}" ]; then
      echo "  # 自定义优先规则 (${CUSTOM_RULES_FILE})"
      grep -E '^[[:space:]]*-[[:space:]]+' "${CUSTOM_RULES_FILE}" | sed -E 's/^[[:space:]]*/  /'
    fi
    cat << 'EOF'
  # 1. 内网与连通性检测直连
  - DOMAIN-SUFFIX,uama.cc,DIRECT
  - DOMAIN-SUFFIX,lcfw.co,DIRECT
  - GEOSITE,private,DIRECT
  - GEOIP,private,DIRECT,no-resolve
  - GEOSITE,connectivity-check,DIRECT

  # 2. 广告与 HTTPDNS 拦截
  - GEOSITE,category-httpdns-cn,🛑 广告拦截
  - GEOSITE,category-ads-all,🛑 广告拦截

  # 3. BT 与游戏平台大文件下载直连
  - GEOSITE,category-public-tracker,DIRECT
  - GEOSITE,category-game-platforms-download,DIRECT

  # 4. 海外细分服务（必须在 cn / geolocation-!cn 之前）
  - GEOSITE,category-ai-!cn,🤖 AI 服务
  - GEOSITE,telegram,🚀 节点选择

  # 5. 核心大包分流（先 cn 后 !cn）
  - GEOSITE,cn,DIRECT
  - AND,((NETWORK,UDP),(DST-PORT,443)),REJECT
  - GEOSITE,geolocation-!cn,🚀 节点选择

  # 6. 纯 IP 流量兜底（全部带 no-resolve，避免本地 DNS 泄露与污染误判）
  - GEOIP,telegram,🚀 节点选择,no-resolve
  - GEOIP,google,🚀 节点选择,no-resolve
  - GEOIP,CN,DIRECT,no-resolve

  # 7. 漏网之鱼（默认选 🚀 节点选择 防泄露）
  - MATCH,🐟 漏网之鱼
EOF
  } > "${FULL_CONFIG_FILE}"
  chmod 600 "${FULL_CONFIG_FILE}"

  echo "订阅配置已同步完成 (${FULL_CONFIG_FILE})，当前包含 ${#proxy_names[@]} 个节点：${proxy_names[*]:-无}"
}

# --- 部署 Python 安全订阅服务 ---

write_python_server() {
  cat > "${SERVER_SCRIPT_PATH}" << 'EOF'
#!/usr/bin/env python3
"""Minimal token-protected HTTP/HTTPS subscription server for mihomo."""

import hmac
import http.server
import os
import ssl
import sys
import threading
import urllib.parse


SUB_PORT = int(os.environ.get("SUB_PORT", "8843"))
SUB_TOKEN = os.environ.get("SUB_TOKEN", "").strip()
SUB_NAME = os.environ.get("SUB_NAME", "知识就是力量📚").strip()
FULL_CONFIG_FILE = os.environ.get("FULL_CONFIG_FILE", "/etc/proxy-sub/mihomo.yaml")
NODES_CONFIG_FILE = os.environ.get("NODES_CONFIG_FILE", "/etc/proxy-sub/nodes.yaml")
TLS_CERT = os.environ.get("TLS_CERT", "").strip()
TLS_KEY = os.environ.get("TLS_KEY", "").strip()
CONN_TIMEOUT = 10


class ReloadableTLSServer(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, server_address, handler_class, certfile="", keyfile=""):
        super().__init__(server_address, handler_class)
        self.certfile = certfile
        self.keyfile = keyfile
        self._tls_lock = threading.Lock()
        self._ssl_ctx = None
        self._cert_mtime = None
        if self.certfile and self.keyfile:
            self._load_ssl_context(force=True)

    def _get_mtime(self):
        return (os.path.getmtime(self.certfile), os.path.getmtime(self.keyfile))

    def _load_ssl_context(self, force=False):
        try:
            mtime = self._get_mtime()
        except OSError:
            return
        if not force and mtime == self._cert_mtime and self._ssl_ctx is not None:
            return
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=self.certfile, keyfile=self.keyfile)
        self._ssl_ctx = ctx
        self._cert_mtime = mtime
        if not force:
            sys.stdout.write("Reloaded updated TLS certificate.\n")
            sys.stdout.flush()

    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(CONN_TIMEOUT)
        if self.certfile and self.keyfile:
            with self._tls_lock:
                self._load_ssl_context()
                ctx = self._ssl_ctx
            if ctx is not None:
                sock = ctx.wrap_socket(sock, server_side=True)
        return sock, addr

    def handle_error(self, request, client_address):
        _, exc, _ = sys.exc_info()
        if isinstance(exc, (ssl.SSLError, TimeoutError, ConnectionResetError, BrokenPipeError)):
            return
        super().handle_error(request, client_address)


class SubscriptionHandler(http.server.BaseHTTPRequestHandler):
    server_version = "nginx"
    sys_version = ""
    timeout = CONN_TIMEOUT

    def _send_404(self):
        self.send_response(404)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write(b"404 Not Found\n")

    def _content_disposition(self, name):
        encoded = urllib.parse.quote(name, safe="")
        return f"attachment; filename*=UTF-8''{encoded}"

    def _serve_file(self, filepath, profile_name=""):
        try:
            with open(filepath, "rb") as f:
                data = f.read()
        except OSError:
            self._send_404()
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/yaml; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Profile-Update-Interval", "6")
        if profile_name:
            self.send_header("Content-Disposition", self._content_disposition(profile_name))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        full_path = f"/sub/{SUB_TOKEN}/mihomo.yaml"
        nodes_path = f"/sub/{SUB_TOKEN}/nodes.yaml"

        if SUB_TOKEN and hmac.compare_digest(path, full_path):
            self._serve_file(FULL_CONFIG_FILE, SUB_NAME)
        elif SUB_TOKEN and hmac.compare_digest(path, nodes_path):
            self._serve_file(NODES_CONFIG_FILE, f"{SUB_NAME}-nodes" if SUB_NAME else "")
        else:
            self._send_404()

    def do_HEAD(self):
        path = self.path.split("?", 1)[0]
        full_path = f"/sub/{SUB_TOKEN}/mihomo.yaml"
        nodes_path = f"/sub/{SUB_TOKEN}/nodes.yaml"

        if SUB_TOKEN and hmac.compare_digest(path, full_path):
            self.send_response(200)
            self.send_header("Content-Type", "text/yaml; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            if SUB_NAME:
                self.send_header("Content-Disposition", self._content_disposition(SUB_NAME))
            self.end_headers()
        elif SUB_TOKEN and hmac.compare_digest(path, nodes_path):
            self.send_response(200)
            self.send_header("Content-Type", "text/yaml; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            if SUB_NAME:
                self.send_header("Content-Disposition", self._content_disposition(f"{SUB_NAME}-nodes"))
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, fmt, *args):
        # Hide token in journal logs
        msg = fmt % args
        if SUB_TOKEN:
            msg = msg.replace(SUB_TOKEN, "***")
        sys.stdout.write(f"{self.address_string()} - {msg}\n")
        sys.stdout.flush()


def main():
    if not SUB_TOKEN:
        sys.stderr.write("Error: SUB_TOKEN is empty.\n")
        sys.exit(1)

    httpd = ReloadableTLSServer(
        ("0.0.0.0", SUB_PORT),
        SubscriptionHandler,
        certfile=TLS_CERT,
        keyfile=TLS_KEY,
    )
    scheme = "https" if (TLS_CERT and TLS_KEY) else "http"
    sys.stdout.write(f"Subscription server listening on {scheme}://0.0.0.0:{SUB_PORT}\n")
    sys.stdout.flush()
    httpd.serve_forever()


if __name__ == "__main__":
    main()
EOF
  chmod 755 "${SERVER_SCRIPT_PATH}"
}

do_install() {
  require_root "install"

  local deps_to_install=()
  if ! check_command python3; then deps_to_install+=("python3"); fi
  if ! check_command curl; then deps_to_install+=("curl"); fi
  if ! install_packages "${deps_to_install[@]}"; then
    echo "错误：依赖安装失败。"
    exit 1
  fi

  echo "开始安装/配置 Mihomo 订阅托管服务 (Python + Systemd)..."
  echo "=================================================="

  # 1. 监听端口 (默认 8843)
  local SUB_PORT
  while true; do
    read -r -p "请输入订阅服务监听端口 (默认 8843): " SUB_PORT
    SUB_PORT=${SUB_PORT:-8843}
    if [[ "$SUB_PORT" =~ ^[0-9]+$ ]] && [ "$SUB_PORT" -ge 1 ] && [ "$SUB_PORT" -le 65535 ]; then
      break
    fi
    echo "错误：端口号 \"$SUB_PORT\" 无效。"
  done

  # 2. 订阅访问地址 (优先自动探测 Hysteria2 域名，否则公网 IP)
  local default_host detected_domain detected_ip SUB_HOST
  detected_domain=$(detect_hy2_domain)
  if [ -n "$detected_domain" ]; then
    default_host="$detected_domain"
  else
    detected_ip=$(get_public_ip)
    default_host="${detected_ip:-YOUR_SERVER_IP}"
  fi
  read -r -p "请输入订阅链接使用的域名或公网 IP (默认 ${default_host}): " SUB_HOST
  SUB_HOST=${SUB_HOST:-$default_host}

  # 3. 订阅 Token (仅允许字母、数字、下划线和短横线)
  local SUB_TOKEN
  while true; do
    read -r -p "请输入订阅访问 Token (直接回车自动生成 32 位随机 Token): " SUB_TOKEN
    if [ -z "$SUB_TOKEN" ]; then
      SUB_TOKEN=$(generate_random_token)
      echo "已自动生成 32 位随机 Token。"
      break
    elif [[ "$SUB_TOKEN" =~ ^[A-Za-z0-9_-]{8,128}$ ]]; then
      break
    else
      echo "错误：Token 仅支持 8-128 位字母、数字、下划线(_)或短横线(-)，请重新输入。"
    fi
  done

  # 4. 可选 HTTPS 证书 (仅从 /etc/hysteria 检测匹配的 Hysteria2 ACME 证书)
  local TLS_CERT="" TLS_KEY="" SUB_SCHEME="http"
  local detected_pairs=() pair_line
  while IFS= read -r pair_line; do
    [ -n "$pair_line" ] && detected_pairs+=("$pair_line")
  done < <(detect_acme_cert_pairs "${SUB_HOST}")

  if [ ${#detected_pairs[@]} -eq 1 ]; then
    local auto_crt="${detected_pairs[0]%%|*}"
    local auto_key="${detected_pairs[0]##*|}"
    echo "检测到 /etc/hysteria 中匹配域名 ${SUB_HOST} 的 ACME 证书:"
    echo "  证书: ${auto_crt}"
    echo "  私钥: ${auto_key}"
    local use_auto_tls
    read -r -p "是否复用该证书为订阅链接启用 HTTPS？[Y/n] (默认 Y): " use_auto_tls
    use_auto_tls=${use_auto_tls:-Y}
    if [[ "$use_auto_tls" =~ ^[Yy]$ ]]; then
      TLS_CERT="$auto_crt"
      TLS_KEY="$auto_key"
      SUB_SCHEME="https"
    fi
  elif [ ${#detected_pairs[@]} -gt 1 ]; then
    echo "检测到 /etc/hysteria 中存在多个匹配域名 ${SUB_HOST} 的 ACME 证书:"
    local idx=1 p
    for p in "${detected_pairs[@]}"; do
      echo "  ${idx}) ${p%%|*}"
      idx=$((idx + 1))
    done
    echo "  0) 不启用 HTTPS (使用 HTTP)"
    local cert_choice
    while true; do
      read -r -p "请选择要复用的证书编号 [0-${#detected_pairs[@]}] (默认 1): " cert_choice
      cert_choice=${cert_choice:-1}
      if [[ "$cert_choice" =~ ^[0-9]+$ ]] && [ "$cert_choice" -ge 0 ] && [ "$cert_choice" -le ${#detected_pairs[@]} ]; then
        if [ "$cert_choice" -gt 0 ]; then
          local picked="${detected_pairs[$((cert_choice - 1))]}"
          TLS_CERT="${picked%%|*}"
          TLS_KEY="${picked##*|}"
          SUB_SCHEME="https"
        fi
        break
      fi
      echo "错误：无效选项，请重新输入。"
    done
  else
    local enable_manual_tls
    read -r -p "是否手动指定 TLS 证书以启用 HTTPS？[y/N] (默认 N，使用 HTTP): " enable_manual_tls
    if [[ "$enable_manual_tls" =~ ^[Yy]$ ]]; then
      read -r -p "请输入证书文件路径 (.crt/.pem): " TLS_CERT
      read -r -p "请输入私钥文件路径 (.key): " TLS_KEY
      if [ -f "$TLS_CERT" ] && [ -f "$TLS_KEY" ]; then
        SUB_SCHEME="https"
      else
        echo "警告：指定的证书或私钥不存在，将回退使用 HTTP。"
        TLS_CERT=""
        TLS_KEY=""
      fi
    fi
  fi

  mkdir -p "${SUB_DIR}"
  chmod 700 "${SUB_DIR}"

  cat > "${ENV_FILE}" << EOF
SUB_PORT=${SUB_PORT}
SUB_TOKEN=${SUB_TOKEN}
SUB_HOST=${SUB_HOST}
SUB_SCHEME=${SUB_SCHEME}
SUB_NAME="知识就是力量📚"
FULL_CONFIG_FILE=${FULL_CONFIG_FILE}
NODES_CONFIG_FILE=${NODES_CONFIG_FILE}
TLS_CERT=${TLS_CERT}
TLS_KEY=${TLS_KEY}
# Hysteria2 Brutal 带宽 (默认 20/35 Mbps，略低于 5 MB/s 限速避免队列积压；填 bbr 则使用 BBR 自适应)
HY2_UP="20 Mbps"
HY2_DOWN="35 Mbps"
EOF
  chmod 600 "${ENV_FILE}"

  # 若当前脚本同目录存在 template.yaml 且尚未配置自定义模板，则自动复制到 /etc/proxy-sub/template.yaml
  local script_dir
  script_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
  if [ ! -f "${TEMPLATE_FILE}" ] && [ -f "${script_dir}/template.yaml" ]; then
    cp -f "${script_dir}/template.yaml" "${TEMPLATE_FILE}"
    chmod 600 "${TEMPLATE_FILE}"
    echo "检测到同目录 template.yaml，已自动复制到 ${TEMPLATE_FILE}。"
  fi

  # 安装自身到 /usr/local/bin/proxy-sub 供其他代理脚本自动调用 sync
  if [ "$(realpath "$0" 2>/dev/null || echo "$0")" != "${MANAGER_INSTALL_PATH}" ]; then
    cp -f "$0" "${MANAGER_INSTALL_PATH}"
    chmod 755 "${MANAGER_INSTALL_PATH}"
  fi

  write_python_server
  sync_subscription

  local PYTHON_BIN
  PYTHON_BIN=$(command -v python3)
  PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"

  echo "正在创建/更新 systemd 服务文件: ${SERVICE_FILE} ..."
  cat > "${SERVICE_FILE}" << EOF
[Unit]
Description=Mihomo Subscription Server
After=network.target network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=${ENV_FILE}
ExecStart=${PYTHON_BIN} ${SERVER_SCRIPT_PATH}
Restart=on-failure
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

  echo "正在重载 systemd 配置并启动订阅服务..."
  systemctl daemon-reload
  if ! systemctl enable "${SERVICE_FILE_BASENAME}"; then
    echo "错误：设置开机自启失败。"
    exit 1
  fi
  if ! systemctl restart "${SERVICE_FILE_BASENAME}"; then
    echo "错误：启动订阅服务失败，请检查日志。"
    status_service
    journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager
    exit 1
  fi

  sleep 1
  if systemctl is-active --quiet "${SERVICE_FILE_BASENAME}"; then
    echo ""
    echo "🎉 Mihomo 订阅服务已成功启动！🎉"
    show_url
    display_firewall_hint "${SUB_PORT}"
    display_manage_commands
  else
    echo "错误：订阅服务未能成功启动。"
    status_service
    journalctl -u "${SERVICE_FILE_BASENAME}" -n 20 --no-pager
    exit 1
  fi
}

do_uninstall() {
  require_root "uninstall"
  echo "正在卸载 Mihomo 订阅服务..."
  if systemctl list-unit-files | grep -q "${SERVICE_FILE_BASENAME}"; then
    systemctl stop "${SERVICE_FILE_BASENAME}"
    systemctl disable "${SERVICE_FILE_BASENAME}"
    rm -f "${SERVICE_FILE}"
    systemctl daemon-reload
    systemctl reset-failed
    echo "Systemd 服务已移除。"
  fi
  rm -f "${SERVER_SCRIPT_PATH}" "${MANAGER_INSTALL_PATH}"
  rm -rf "${SUB_DIR}"
  echo "Mihomo 订阅服务及配置已全部移除。"
}

start_service() { require_root "start"; systemctl start "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
stop_service() { require_root "stop"; systemctl stop "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
restart_service() { require_root "restart"; systemctl restart "${SERVICE_FILE_BASENAME}"; sleep 1; status_service; }
status_service() { echo "订阅服务状态:"; systemctl status "${SERVICE_FILE_BASENAME}" --no-pager; }
log_service() { echo "显示订阅服务日志 (按 Ctrl+C 退出):"; journalctl -u "${SERVICE_FILE_BASENAME}" -f "$@"; }

show_url() {
  if [ ! -r "${ENV_FILE}" ]; then
    echo "错误：未找到订阅配置 (${ENV_FILE})，请先运行 'sudo $0 install' 或使用 'sudo $0 url'。"
    exit 1
  fi
  # shellcheck disable=SC1090
  source "${ENV_FILE}"

  echo "-----------------------------------------------"
  echo "【Mihomo 订阅链接】"
  echo "  完整配置订阅 (含分流规则):"
  echo "    ${SUB_SCHEME}://${SUB_HOST}:${SUB_PORT}/sub/${SUB_TOKEN}/mihomo.yaml"
  echo ""
  echo "  纯节点池订阅 (可选，供 proxy-providers 使用):"
  echo "    ${SUB_SCHEME}://${SUB_HOST}:${SUB_PORT}/sub/${SUB_TOKEN}/nodes.yaml"
  echo "-----------------------------------------------"
  echo "提示：后续使用 anytls_manager.sh 或 hysteria2_manager.sh 修改配置后，订阅会自动同步。"
  echo "-----------------------------------------------"
}

display_firewall_hint() {
  local sub_port="$1"
  echo "【端口放行提醒】"
  echo "  1. 请在云服务商控制台（安全组/防火墙）放行入站端口: TCP ${sub_port}"
  if check_command ufw && ufw status 2>/dev/null | grep -qi "Status: active"; then
    local allow_fw
    read -r -p "  2. 检测到本机 ufw 防火墙已启用，是否立即自动放行 TCP ${sub_port}？[Y/n] (默认 Y): " allow_fw
    allow_fw=${allow_fw:-Y}
    if [[ "$allow_fw" =~ ^[Yy]$ ]]; then
      if ufw allow "${sub_port}/tcp" >/dev/null 2>&1; then
        echo "     已自动放行 ufw: TCP ${sub_port}"
      else
        echo "     自动放行失败，请手动执行: sudo ufw allow ${sub_port}/tcp"
      fi
    else
      echo "     请手动执行: sudo ufw allow ${sub_port}/tcp"
    fi
  elif check_command firewall-cmd && systemctl is-active --quiet firewalld 2>/dev/null; then
    local allow_fw
    read -r -p "  2. 检测到本机 firewalld 防火墙已启用，是否立即自动放行 TCP ${sub_port}？[Y/n] (默认 Y): " allow_fw
    allow_fw=${allow_fw:-Y}
    if [[ "$allow_fw" =~ ^[Yy]$ ]]; then
      if firewall-cmd --permanent --add-port="${sub_port}/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
        echo "     已自动放行 firewalld: TCP ${sub_port}"
      else
        echo "     自动放行失败，请手动执行: sudo firewall-cmd --permanent --add-port=${sub_port}/tcp && sudo firewall-cmd --reload"
      fi
    else
      echo "     请手动执行: sudo firewall-cmd --permanent --add-port=${sub_port}/tcp && sudo firewall-cmd --reload"
    fi
  else
    echo "  2. 如本机启用了 ufw / firewalld / iptables，请同步放行 TCP ${sub_port} 端口。"
  fi
  echo "-----------------------------------------------"
}

display_manage_commands() {
  echo "【常用管理命令】"
  echo "  安装/重配 : sudo $0 install"
  echo "  同步节点  : sudo $0 sync"
  echo "  查看链接  : sudo $0 url"
  echo "  卸载服务  : sudo $0 uninstall"
  echo "  启动服务  : sudo $0 start"
  echo "  停止服务  : sudo $0 stop"
  echo "  重启服务  : sudo $0 restart"
  echo "  服务状态  : $0 status"
  echo "  查看日志  : $0 log (可加参数如 -n 50)"
  echo "  查看帮助  : $0 help"
  echo "-----------------------------------------------"
}

show_help_menu() {
  echo "Mihomo 订阅聚合与托管脚本 (Python + Systemd)"
  echo "用法: $0 [命令]"
  echo ""
  echo "可用命令:"
  printf "  %-12s %s\n" "install" "安装或重新配置订阅托管服务 (需要sudo)"
  printf "  %-12s %s\n" "sync" "重新采集本机 AnyTLS/Hysteria2 节点并刷新订阅 (需要sudo)"
  printf "  %-12s %s\n" "url" "查看当前 mihomo 订阅链接 (需要sudo)"
  printf "  %-12s %s\n" "uninstall" "卸载订阅服务及配置 (需要sudo)"
  printf "  %-12s %s\n" "start" "启动订阅服务 (需要sudo)"
  printf "  %-12s %s\n" "stop" "停止订阅服务 (需要sudo)"
  printf "  %-12s %s\n" "restart" "重启订阅服务 (需要sudo)"
  printf "  %-12s %s\n" "status" "查看订阅服务状态"
  printf "  %-12s %s\n" "log" "实时查看订阅服务日志 (例如: $0 log -n 100)"
  printf "  %-12s %s\n" "help" "显示此帮助菜单"
  echo ""
  echo "示例: sudo $0 install"
}

main() {
  ACTION="$1"
  shift

  case "$ACTION" in
    install) do_install ;;
    sync) sync_subscription ;;
    url | config) show_url ;;
    uninstall) do_uninstall ;;
    start) start_service ;;
    stop) stop_service ;;
    restart) restart_service ;;
    status) status_service ;;
    log) log_service "$@" ;;
    "" | "-h" | "--help" | "help") show_help_menu ;;
    *)
      echo "错误：无效的命令 '$ACTION'" >&2
      show_help_menu
      exit 1
      ;;
  esac
}

main "$@"
