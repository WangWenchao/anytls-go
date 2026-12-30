#!/usr/bin/env bash
# AnyTLS 一键安装、配置与管理脚本 (Linux systemd, amd64/arm64)
# 支持:
#   - 从官方 GitHub Releases 下载预编译二进制 (默认: anytls/anytls-go)
#   - 或从源码编译安装 (支持自定义仓库/分支，例如带有安全修复的 fork)
#   - 交互式 / 非交互式一键部署 systemd 服务
#   - 自动生成 AnyTLS URI、sing-box JSON 与 mihomo YAML 客户端配置
#
# 用法示例:
#   sudo bash install-anytls.sh
#   sudo bash install-anytls.sh --port 8443 --password 'StrongPassword' --non-interactive
#   sudo bash install-anytls.sh --from-source --repo https://github.com/WangWenchao/anytls-go.git --branch main
#   sudo bash install-anytls.sh info | status | update | uninstall

set -euo pipefail

# ---------------- 默认配置 ----------------
DEFAULT_REPO="anytls/anytls-go"
DEFAULT_PORT="8443"
DEFAULT_LISTEN_HOST="0.0.0.0"
DEFAULT_LOG_LEVEL="info"

INSTALL_DIR="/usr/local/bin"
CONFIG_DIR="/etc/anytls"
ENV_FILE="${CONFIG_DIR}/server.env"
META_FILE="${CONFIG_DIR}/meta.env"
PADDING_FILE="${CONFIG_DIR}/padding-scheme.txt"
SERVICE_NAME="anytls-server"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
SERVICE_USER="anytls"

# 运行时参数
ACTION="install"
PORT=""
LISTEN_HOST="${DEFAULT_LISTEN_HOST}"
PASSWORD=""
SNI=""
HOST_ADDR=""
TAG="AnyTLS"
LOG_LEVEL="${DEFAULT_LOG_LEVEL}"
VERSION="latest"
FROM_SOURCE=0
SOURCE_REPO="https://github.com/${DEFAULT_REPO}.git"
SOURCE_BRANCH="main"
RELEASE_REPO="${DEFAULT_REPO}"
USE_CUSTOM_PADDING=0
OPEN_FIREWALL=0
NON_INTERACTIVE=0

# ---------------- 彩色输出 ----------------
if [[ -t 1 ]]; then
  C_RED='\033[0;31m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_CYAN='\033[0;36m'
  C_BOLD='\033[1m'
  C_RESET='\033[0m'
else
  C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_BOLD='' C_RESET=''
fi

info()  { printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$*"; }
ok()    { printf "${C_GREEN}[ OK ]${C_RESET} %s\n" "$*"; }
warn()  { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"; }
err()   { printf "${C_RED}[ERR ]${C_RESET} %s\n" "$*" >&2; }
die()   { err "$*"; exit 1; }

usage() {
  cat <<'EOF'
AnyTLS 一键安装与管理脚本

用法:
  install-anytls.sh [命令] [选项]

命令:
  install             安装并配置 AnyTLS 服务端 (默认)
  info                查看当前已部署的节点 URI 与客户端配置
  status              查看 systemd 服务状态与最近日志
  update              升级 AnyTLS 二进制并重启服务 (保留原配置)
  uninstall           停止服务并彻底卸载 AnyTLS

选项:
  -p, --port PORT             监听端口 (默认: 8443)
  -l, --listen HOST           监听地址 (默认: 0.0.0.0，可设为 :: 监听双栈)
  -w, --password PASS         认证密码 (留空则自动生成高强度随机密码)
      --host ADDR             对外连接 IP 或域名 (留空则自动探测公网 IP)
      --sni DOMAIN            客户端 URI 中的 SNI (可选，留空不指定)
      --tag NAME              节点名称 (默认: AnyTLS)
      --log-level LEVEL       日志级别: debug/info/warn/error (默认: info)
      --version VER           Release 版本号，如 v0.0.13 或 latest (默认: latest)
      --release-repo O/R      Release 所在 GitHub 仓库 (默认: anytls/anytls-go)
      --from-source           从 Git 源码编译安装 (需 Go >= 1.24)
      --repo URL              源码仓库地址 (配合 --from-source)
      --branch BRANCH         源码分支或标签 (默认: main)
      --custom-padding        生成并启用可编辑的 /etc/anytls/padding-scheme.txt
      --open-firewall         自动通过 ufw/firewalld 放行监听端口
  -y, --non-interactive       非交互模式 (全部未传项使用默认值)
  -h, --help                  显示帮助信息
EOF
}

parse_args() {
  if [[ $# -gt 0 ]]; then
    case "$1" in
      install|info|status|update|uninstall)
        ACTION="$1"
        shift
        ;;
    esac
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--port)            PORT="${2:?missing port}"; shift 2 ;;
      -l|--listen)          LISTEN_HOST="${2:?missing listen host}"; shift 2 ;;
      -w|--password)        PASSWORD="${2:?missing password}"; shift 2 ;;
      --host)               HOST_ADDR="${2:?missing host}"; shift 2 ;;
      --sni)                SNI="${2:?missing sni}"; shift 2 ;;
      --tag)                TAG="${2:?missing tag}"; shift 2 ;;
      --log-level)          LOG_LEVEL="${2:?missing log level}"; shift 2 ;;
      --version)            VERSION="${2:?missing version}"; shift 2 ;;
      --release-repo)       RELEASE_REPO="${2:?missing release repo}"; shift 2 ;;
      --from-source)        FROM_SOURCE=1; shift ;;
      --repo)               SOURCE_REPO="${2:?missing repo url}"; shift 2 ;;
      --branch)             SOURCE_BRANCH="${2:?missing branch}"; shift 2 ;;
      --custom-padding)     USE_CUSTOM_PADDING=1; shift ;;
      --open-firewall)      OPEN_FIREWALL=1; shift ;;
      -y|--non-interactive) NON_INTERACTIVE=1; shift ;;
      -h|--help)            usage; exit 0 ;;
      *)                    die "未知参数: $1 (使用 --help 查看帮助)" ;;
    esac
  done
}

# ---------------- 基础检查 ----------------
require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "请使用 root 权限运行 (例如: sudo bash $0)"
  fi
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "${machine}" in
    x86_64|amd64)   echo "amd64" ;;
    aarch64|arm64)  echo "arm64" ;;
    *)              die "不支持的 CPU 架构: ${machine} (仅支持 amd64/arm64)" ;;
  esac
}

ensure_deps() {
  local missing=()
  local cmd
  for cmd in curl unzip; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done
  if [[ "${FROM_SOURCE}" -eq 1 ]]; then
    for cmd in git go; do
      command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
    done
  fi

  if [[ ${#missing[@]} -eq 0 ]]; then
    return
  fi

  info "检测到缺少依赖: ${missing[*]}，尝试自动安装..."
  if command -v apt-get >/dev/null 2>&1; then
    local pkgs=()
    for cmd in "${missing[@]}"; do
      case "${cmd}" in
        go) pkgs+=(golang-go) ;;
        *)  pkgs+=("${cmd}") ;;
      esac
    done
    apt-get update -qq && apt-get install -y -qq "${pkgs[@]}"
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q "${missing[@]/go/golang}"
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q "${missing[@]/go/golang}"
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache "${missing[@]}"
  else
    die "请手动安装依赖后重试: ${missing[*]}"
  fi
}

# RFC 3986 百分号编码 (纯 bash 实现，不依赖 python/jq)
urlencode() {
  local raw="$1"
  local i ch hex out=""
  local LC_ALL=C
  for ((i = 0; i < ${#raw}; i++)); do
    ch="${raw:i:1}"
    case "${ch}" in
      [a-zA-Z0-9.~_-]) out+="${ch}" ;;
      *)
        printf -v hex '%%%02X' "'${ch}"
        out+="${hex}"
        ;;
    esac
  done
  printf '%s' "${out}"
}

generate_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 24 | tr -d '/+=' | head -c 24
  else
    tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24
  fi
}

detect_public_ip() {
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
    ip="$(curl -fsSL --max-time 5 "${url}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "${ip}" ]]; then
      printf '%s' "${ip}"
      return 0
    fi
  done
  return 1
}

validate_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 65535 ))
}

format_host_port() {
  local host="$1" port="$2"
  if [[ "${host}" == *:* && "${host}" != \[*\] ]]; then
    printf '[%s]:%s' "${host}" "${port}"
  else
    printf '%s:%s' "${host}" "${port}"
  fi
}

# ---------------- 下载 / 编译二进制 ----------------
resolve_latest_tag() {
  local api_url="https://api.github.com/repos/${RELEASE_REPO}/releases/latest"
  local tag
  tag="$(curl -fsSL --max-time 15 "${api_url}" \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -n 1)"
  [[ -n "${tag}" ]] || die "无法获取 ${RELEASE_REPO} 最新版本号，请手动通过 --version 指定 (例如 v0.0.13)"
  printf '%s' "${tag}"
}

install_from_release() {
  local arch tag ver zip_name url tmp_dir
  arch="$(detect_arch)"
  if [[ "${VERSION}" == "latest" ]]; then
    info "正在查询 ${RELEASE_REPO} 最新版本..."
    tag="$(resolve_latest_tag)"
  else
    tag="${VERSION}"
    [[ "${tag}" == v* ]] || tag="v${tag}"
  fi
  ver="${tag#v}"
  zip_name="anytls_${ver}_linux_${arch}.zip"
  url="https://github.com/${RELEASE_REPO}/releases/download/${tag}/${zip_name}"

  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir}"' RETURN

  info "正在下载 ${url} ..."
  curl -fL --retry 3 --connect-timeout 15 -o "${tmp_dir}/${zip_name}" "${url}" \
    || die "下载失败: ${url}"

  unzip -qo "${tmp_dir}/${zip_name}" -d "${tmp_dir}/extract"
  [[ -f "${tmp_dir}/extract/anytls-server" ]] || die "压缩包中未找到 anytls-server"

  install -m 0755 "${tmp_dir}/extract/anytls-server" "${INSTALL_DIR}/anytls-server"
  if [[ -f "${tmp_dir}/extract/anytls-client" ]]; then
    install -m 0755 "${tmp_dir}/extract/anytls-client" "${INSTALL_DIR}/anytls-client"
  fi
  ok "已安装 AnyTLS ${tag} (${arch}) 至 ${INSTALL_DIR}"
}

install_from_source() {
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir}"' RETURN

  info "正在克隆源码 ${SOURCE_REPO} (分支: ${SOURCE_BRANCH})..."
  git clone --depth=1 --branch "${SOURCE_BRANCH}" "${SOURCE_REPO}" "${tmp_dir}/src"

  info "正在编译 anytls-server 与 anytls-client..."
  (
    cd "${tmp_dir}/src"
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${tmp_dir}/anytls-server" ./cmd/server
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "${tmp_dir}/anytls-client" ./cmd/client
  )

  install -m 0755 "${tmp_dir}/anytls-server" "${INSTALL_DIR}/anytls-server"
  install -m 0755 "${tmp_dir}/anytls-client" "${INSTALL_DIR}/anytls-client"
  ok "已从源码编译安装至 ${INSTALL_DIR}"
}

# 兼容 `curl ... | sudo bash` 管道执行：stdin 非终端时改从 /dev/tty 读取交互输入
prompt_read() {
  local prompt="$1" var_name="$2" value=""
  if [[ -t 0 ]]; then
    read -r -p "${prompt}" value || true
  elif [[ -r /dev/tty ]]; then
    read -r -p "${prompt}" value </dev/tty || true
  fi
  printf -v "${var_name}" '%s' "${value}"
}

# ---------------- 交互配置 ----------------
prompt_config() {
  # 无可用终端时自动切入非交互默认模式，避免管道执行卡死或误读脚本内容
  if [[ "${NON_INTERACTIVE}" -eq 0 && ! -t 0 && ! -r /dev/tty ]]; then
    NON_INTERACTIVE=1
  fi

  if [[ -z "${PORT}" ]]; then
    if [[ "${NON_INTERACTIVE}" -eq 1 ]]; then
      PORT="${DEFAULT_PORT}"
    else
      prompt_read "请输入监听端口 [默认 ${DEFAULT_PORT}]: " PORT
      PORT="${PORT:-${DEFAULT_PORT}}"
    fi
  fi
  validate_port "${PORT}" || die "无效端口号: ${PORT} (范围 1-65535)"

  if [[ -z "${PASSWORD}" ]]; then
    local auto_pass
    auto_pass="$(generate_password)"
    if [[ "${NON_INTERACTIVE}" -eq 1 ]]; then
      PASSWORD="${auto_pass}"
    else
      prompt_read "请输入连接密码 [回车自动生成随机强密码]: " PASSWORD
      PASSWORD="${PASSWORD:-${auto_pass}}"
    fi
  fi
  [[ "${PASSWORD}" != *$'\n'* && "${PASSWORD}" != *$'\r'* ]] || die "密码不能包含换行符"

  if [[ -z "${HOST_ADDR}" ]]; then
    local detected_ip=""
    detected_ip="$(detect_public_ip || true)"
    if [[ "${NON_INTERACTIVE}" -eq 1 ]]; then
      HOST_ADDR="${detected_ip:-YOUR_SERVER_IP}"
    else
      prompt_read "请输入服务器公网 IP 或域名 [默认 ${detected_ip:-手动填写}]: " HOST_ADDR
      HOST_ADDR="${HOST_ADDR:-${detected_ip:-YOUR_SERVER_IP}}"
    fi
  fi

  if [[ -z "${SNI}" && "${NON_INTERACTIVE}" -eq 0 ]]; then
    prompt_read "请输入客户端 SNI (可选，回车留空): " SNI
  fi

  if [[ "${NON_INTERACTIVE}" -eq 0 && "${OPEN_FIREWALL}" -eq 0 ]]; then
    local ans=""
    prompt_read "是否自动放行防火墙 TCP/${PORT} 端口? [y/N]: " ans
    [[ "${ans}" =~ ^[Yy]$ ]] && OPEN_FIREWALL=1
  fi
}

# ---------------- 系统配置与 systemd ----------------
setup_user_and_config() {
  if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "${SERVICE_USER}" 2>/dev/null \
      || useradd --system --no-create-home --shell /sbin/nologin "${SERVICE_USER}"
  fi

  install -d -m 0750 -o root -g "${SERVICE_USER}" "${CONFIG_DIR}"

  local listen_addr padding_args=""
  listen_addr="$(format_host_port "${LISTEN_HOST}" "${PORT}")"

  if [[ "${USE_CUSTOM_PADDING}" -eq 1 ]]; then
    if [[ ! -f "${PADDING_FILE}" ]]; then
      cat > "${PADDING_FILE}" <<'EOF'
stop=8
0=30-30
1=100-400
2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000
3=9-9,500-1000
4=500-1000
5=500-1000
6=500-1000
7=500-1000
EOF
    fi
    chown root:"${SERVICE_USER}" "${PADDING_FILE}"
    chmod 0640 "${PADDING_FILE}"
    padding_args="-padding-scheme ${PADDING_FILE}"
  fi

  # 写入权限受限的环境变量文件 (systemd EnvironmentFile 读取)
  umask 0077
  cat > "${ENV_FILE}" <<EOF
ANYTLS_LISTEN=${listen_addr}
ANYTLS_PASSWORD=${PASSWORD}
ANYTLS_EXTRA_ARGS=${padding_args}
LOG_LEVEL=${LOG_LEVEL}
EOF
  chown root:"${SERVICE_USER}" "${ENV_FILE}"
  chmod 0640 "${ENV_FILE}"

  # 保存节点展示元数据 (供 info/update 子命令使用)
  cat > "${META_FILE}" <<EOF
PORT=${PORT}
LISTEN_HOST=${LISTEN_HOST}
HOST_ADDR=${HOST_ADDR}
SNI=${SNI}
TAG=${TAG}
LOG_LEVEL=${LOG_LEVEL}
FROM_SOURCE=${FROM_SOURCE}
SOURCE_REPO=${SOURCE_REPO}
SOURCE_BRANCH=${SOURCE_BRANCH}
RELEASE_REPO=${RELEASE_REPO}
EOF
  chown root:root "${META_FILE}"
  chmod 0600 "${META_FILE}"
}

setup_systemd() {
  command -v systemctl >/dev/null 2>&1 || die "当前系统未检测到 systemd，无法自动配置服务"

  cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=AnyTLS Proxy Server
Documentation=https://github.com/anytls/anytls-go
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
EnvironmentFile=${ENV_FILE}
ExecStart=${INSTALL_DIR}/anytls-server -l \${ANYTLS_LISTEN} -p \${ANYTLS_PASSWORD} \$ANYTLS_EXTRA_ARGS
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535

# 最小权限与沙箱加固
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadOnlyPaths=${CONFIG_DIR}

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now "${SERVICE_NAME}"
  sleep 1
  if systemctl is-active --quiet "${SERVICE_NAME}"; then
    ok "systemd 服务 ${SERVICE_NAME} 已启动并设为开机自启"
  else
    err "服务启动失败，最近日志如下:"
    journalctl -u "${SERVICE_NAME}" -n 20 --no-pager >&2 || true
    exit 1
  fi
}

configure_firewall() {
  [[ "${OPEN_FIREWALL}" -eq 1 ]] || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ufw allow "${PORT}/tcp" >/dev/null
    ok "已在 ufw 中放行 ${PORT}/tcp"
  elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port="${PORT}/tcp" >/dev/null
    firewall-cmd --reload >/dev/null
    ok "已在 firewalld 中放行 ${PORT}/tcp"
  else
    warn "未检测到启用的 ufw/firewalld；如云厂商有安全组，请手动放行 TCP/${PORT}"
  fi
}

# ---------------- 输出连接信息 ----------------
print_client_info() {
  [[ -f "${ENV_FILE}" && -f "${META_FILE}" ]] || die "未找到配置文件 (${CONFIG_DIR})，请先执行安装"

  # 仅解析键值对，不直接 source 不可信命令
  local pass port host sni tag
  pass="$(sed -n 's/^ANYTLS_PASSWORD=//p' "${ENV_FILE}" | head -n 1)"
  port="$(sed -n 's/^PORT=//p' "${META_FILE}" | head -n 1)"
  host="$(sed -n 's/^HOST_ADDR=//p' "${META_FILE}" | head -n 1)"
  sni="$(sed -n 's/^SNI=//p' "${META_FILE}" | head -n 1)"
  tag="$(sed -n 's/^TAG=//p' "${META_FILE}" | head -n 1)"
  tag="${tag:-AnyTLS}"

  local enc_pass enc_tag host_port query uri
  enc_pass="$(urlencode "${pass}")"
  enc_tag="$(urlencode "${tag}")"
  host_port="$(format_host_port "${host}" "${port}")"

  # 参考实现服务端自动生成自签名证书，因此客户端 URI 需带 insecure=1
  query="insecure=1"
  if [[ -n "${sni}" ]]; then
    query="sni=$(urlencode "${sni}")&${query}"
  fi
  uri="anytls://${enc_pass}@${host_port}/?${query}#${enc_tag}"

  printf "\n${C_BOLD}================ AnyTLS 部署完成 ================${C_RESET}\n"
  printf "服务器地址 : %s\n" "${host}"
  printf "监听端口   : %s (TCP)\n" "${port}"
  printf "连接密码   : %s\n" "${pass}"
  [[ -n "${sni}" ]] && printf "SNI        : %s\n" "${sni}"
  printf "配置目录   : %s\n" "${CONFIG_DIR}"

  printf "\n${C_BOLD}1) 通用分享链接 (Shadowrocket / Stash / Loon / v2rayN 等):${C_RESET}\n"
  printf "${C_GREEN}%s${C_RESET}\n" "${uri}"

  printf "\n${C_BOLD}2) sing-box outbound 示例 (JSON):${C_RESET}\n"
  cat <<EOF
{
  "type": "anytls",
  "tag": "${tag}",
  "server": "${host}",
  "server_port": ${port},
  "password": "${pass}",
  "tls": {
    "enabled": true,
    "server_name": "${sni}",
    "insecure": true
  }
}
EOF

  printf "\n${C_BOLD}3) mihomo (Clash Meta) 节点示例 (YAML):${C_RESET}\n"
  cat <<EOF
- name: "${tag}"
  type: anytls
  server: ${host}
  port: ${port}
  password: "${pass}"
  client-fingerprint: chrome
  sni: "${sni}"
  skip-cert-verify: true
  udp: true
EOF

  local self_cmd="install-anytls.sh"
  [[ -f "$0" ]] && self_cmd="$0"
  printf "\n${C_BOLD}4) 常用管理命令:${C_RESET}\n"
  printf "  查看状态 : systemctl status %s\n" "${SERVICE_NAME}"
  printf "  查看日志 : journalctl -u %s -f\n" "${SERVICE_NAME}"
  printf "  重启服务 : systemctl restart %s\n" "${SERVICE_NAME}"
  printf "  查看配置 : sudo bash %s info\n" "${self_cmd}"
  printf "  卸载服务 : sudo bash %s uninstall\n" "${self_cmd}"
  printf "${C_YELLOW}提示: anytls-server 使用内置自签名证书，上述客户端配置默认开启 insecure/skip-cert-verify。生产环境如防 MITM 建议配合 sing-box/mihomo 服务端并配置正规 CA 证书。${C_RESET}\n\n"
}

# ---------------- 子命令实现 ----------------
cmd_install() {
  require_root
  ensure_deps
  prompt_config
  if [[ "${FROM_SOURCE}" -eq 1 ]]; then
    install_from_source
  else
    install_from_release
  fi
  setup_user_and_config
  setup_systemd
  configure_firewall
  print_client_info
}

cmd_update() {
  require_root
  if [[ -f "${META_FILE}" && "${FROM_SOURCE}" -eq 0 ]]; then
    local saved_from_source
    saved_from_source="$(sed -n 's/^FROM_SOURCE=//p' "${META_FILE}" | head -n 1)"
    if [[ "${saved_from_source}" == "1" ]]; then
      FROM_SOURCE=1
      SOURCE_REPO="$(sed -n 's/^SOURCE_REPO=//p' "${META_FILE}" | head -n 1)"
      SOURCE_BRANCH="$(sed -n 's/^SOURCE_BRANCH=//p' "${META_FILE}" | head -n 1)"
    fi
  fi
  ensure_deps
  if [[ "${FROM_SOURCE}" -eq 1 ]]; then
    install_from_source
  else
    install_from_release
  fi
  if systemctl list-unit-files | grep -q "^${SERVICE_NAME}\.service"; then
    systemctl restart "${SERVICE_NAME}"
    ok "已重启 ${SERVICE_NAME}"
  fi
}

cmd_status() {
  systemctl status "${SERVICE_NAME}" --no-pager || true
  printf "\n--- 最近 20 条日志 ---\n"
  journalctl -u "${SERVICE_NAME}" -n 20 --no-pager || true
}

cmd_uninstall() {
  require_root
  info "正在停止并移除 ${SERVICE_NAME}..."
  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now "${SERVICE_NAME}" 2>/dev/null || true
  fi
  rm -f "${SERVICE_FILE}"
  command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload || true
  rm -f "${INSTALL_DIR}/anytls-server" "${INSTALL_DIR}/anytls-client"
  rm -rf "${CONFIG_DIR}"
  if id -u "${SERVICE_USER}" >/dev/null 2>&1; then
    userdel "${SERVICE_USER}" 2>/dev/null || true
  fi
  ok "AnyTLS 已彻底卸载"
}

main() {
  parse_args "$@"
  case "${ACTION}" in
    install)   cmd_install ;;
    info)      print_client_info ;;
    status)    cmd_status ;;
    update)    cmd_update ;;
    uninstall) cmd_uninstall ;;
    *)         die "未知命令: ${ACTION}" ;;
  esac
}

main "$@"
