#!/usr/bin/env bash
#
# proxy-server 一键部署脚本
#
# 用法：
#   curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh | sudo bash
#   curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh | sudo bash -s -- --rust
#   curl -fsSL https://raw.githubusercontent.com/skyzgh-cn/proxy_server/master/install.sh | sudo env IMPL=go bash
#
# 可选参数 / 环境变量：
#   --rust | --go   指定版本，不指定则交互选择
#   IMPL            同 --rust / --go
#   VERSION         指定版本（如 v0.1.0），默认 latest
#   PORT            监听端口（如 :8080），默认 :61055
#   USERNAME        代理用户名，默认 user
#   PASSWORD        代理密码，默认随机生成
#   REPO            GitHub 仓库，默认 skyzgh-cn/proxy_server
#
set -euo pipefail

REPO="${REPO:-skyzgh-cn/proxy_server}"
APP_NAME="proxy-server"
SERVICE_NAME="proxy-server"
WORK_DIR="/opt/proxy-server"
CONFIG_FILE="$WORK_DIR/proxy_config.json"
BIN_NAME="proxy-server"
VERSION="${VERSION:-latest}"
PORT="${PORT:-:61055}"
USERNAME="${USERNAME:-user}"
IMPL="${IMPL:-}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info() { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die() {
    error "$*"
    exit 1
}

usage() {
    cat <<'EOF'
用法: install.sh [--rust|--go]

  --rust   部署 Rust 版本（推荐）
  --go     部署 Go 版本

不带参数时交互选择。也可以使用环境变量 IMPL=rust|go。
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --rust) IMPL="rust" ;;
        --go) IMPL="go" ;;
        -h | --help)
            usage
            exit 0
            ;;
        *) die "未知参数: $1（-h 查看用法）" ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    die "请使用 root 权限运行：curl -fsSL <脚本地址> | sudo bash"
fi

select_impl() {
    if [ -n "$IMPL" ]; then
        case "$IMPL" in
            go | rust) return ;;
            *) die "IMPL 只能是 go 或 rust" ;;
        esac
    fi

    if [ -r /dev/tty ]; then
        echo "请选择要部署的版本："
        echo "  1) Rust（推荐）"
        echo "  2) Go"
        printf "输入 1 或 2 [默认 1]: "
        read -r choice < /dev/tty || choice="1"
        case "${choice:-1}" in
            1 | rust | Rust | RUST) IMPL="rust" ;;
            2 | go | Go | GO) IMPL="go" ;;
            *) die "无效选择: $choice" ;;
        esac
    else
        die "非交互环境请指定版本：--rust / --go 或 IMPL=rust|go"
    fi
}

detect_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) echo "x86_64" ;;
        aarch64 | arm64) echo "aarch64" ;;
        armv7l | armv6l) echo "armv7" ;;
        *) die "不支持的系统架构: $(uname -m)" ;;
    esac
}

download() {
    local url="$1"
    local output="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --connect-timeout 15 -o "$output" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$output" "$url"
    else
        return 1
    fi
}

gen_password() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 10
    else
        date +%s%N | sha256sum | cut -c1-20
    fi
}

clone_repo() {
    command -v git >/dev/null 2>&1 || die "源码编译需要 git，请先安装 git"
    local dest="$1"
    git clone --depth 1 "https://github.com/$REPO.git" "$dest" >/dev/null 2>&1 \
        || die "克隆仓库失败: https://github.com/$REPO.git"
}

ensure_build_tools() {
    if command -v cc >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1; then
        return 0
    fi

    warn "未检测到 C 编译器，尝试自动安装构建依赖..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq build-essential pkg-config >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y gcc make >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y gcc make >/dev/null 2>&1 || true
    fi
}

build_rust() {
    local output="$1"

    if ! command -v cargo >/dev/null 2>&1; then
        warn "未检测到 Rust 工具链，开始安装 rustup（仅需一次）..."
        command -v curl >/dev/null 2>&1 || die "安装 Rust 需要 curl"
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
        # shellcheck disable=SC1091
        . "$HOME/.cargo/env"
    fi

    ensure_build_tools

    info "克隆仓库并编译 Rust 版本（首次编译需要几分钟）..."
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    clone_repo "$tmp_dir/repo"
    (cd "$tmp_dir/repo/rust" && cargo build --release) || die "Rust 编译失败，请检查构建输出"
    install -m 0755 "$tmp_dir/repo/rust/target/release/$APP_NAME" "$output"
    rm -rf "$tmp_dir"
}

ensure_go() {
    command -v go >/dev/null 2>&1 && return 0

    warn "未检测到 Go 工具链，尝试自动安装..."
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq golang-go >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y golang >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y golang >/dev/null 2>&1 || true
    fi

    command -v go >/dev/null 2>&1 || die "无法自动安装 Go，请手动安装后重试"
}

build_go() {
    local output="$1"

    ensure_go

    info "克隆仓库并编译 Go 版本..."
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    clone_repo "$tmp_dir/repo"
    (cd "$tmp_dir/repo/go" && CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o "$output" proxy_server.go) \
        || die "Go 编译失败，请检查构建输出"
    chmod 0755 "$output"
    rm -rf "$tmp_dir"
}

select_impl

ARCH="$(detect_arch)"
ASSET="$APP_NAME-$IMPL-$ARCH"

info "开始部署代理服务器（版本: $IMPL）"
info "系统架构: $(uname -m) -> $ARCH"

mkdir -p "$WORK_DIR"

# 1. 获取可执行文件：优先下载 Release，失败则从源码编译
TMP_BIN="$(mktemp)"
if [ "$VERSION" = "latest" ]; then
    DOWNLOAD_URL="https://github.com/$REPO/releases/latest/download/$ASSET"
else
    DOWNLOAD_URL="https://github.com/$REPO/releases/download/$VERSION/$ASSET"
fi

info "下载二进制: $DOWNLOAD_URL"
if download "$DOWNLOAD_URL" "$TMP_BIN" && [ -s "$TMP_BIN" ]; then
    info "下载完成"
else
    warn "未找到可用的 Release 二进制，回退到源码编译"
    if [ "$IMPL" = "rust" ]; then
        build_rust "$TMP_BIN"
    else
        build_go "$TMP_BIN"
    fi
fi

# 2. 停止已有服务并替换二进制
if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    info "停止已有服务..."
    systemctl stop "$SERVICE_NAME"
fi

install -m 0755 "$TMP_BIN" "$WORK_DIR/$BIN_NAME"
rm -f "$TMP_BIN"
info "已安装到 $WORK_DIR/$BIN_NAME"

# 3. 生成配置（已存在则保留）
if [ -f "$CONFIG_FILE" ]; then
    info "检测到已有配置，保持不变: $CONFIG_FILE"
else
    if [ -z "${PASSWORD:-}" ]; then
        PASSWORD="$(gen_password)"
        warn "未指定 PASSWORD，已生成随机密码"
    fi
    cat > "$CONFIG_FILE" <<EOF
{
  "port": "$PORT",
  "username": "$USERNAME",
  "password": "$PASSWORD",
  "timeout_seconds": 30
}
EOF
    chmod 600 "$CONFIG_FILE"
    info "已创建配置文件: $CONFIG_FILE"
fi

# 4. 写入 systemd 服务
cat > "/etc/systemd/system/$SERVICE_NAME.service" <<EOF
[Unit]
Description=$IMPL HTTP/HTTPS Proxy Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$WORK_DIR
ExecStart=$WORK_DIR/$BIN_NAME
Restart=always
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
systemctl restart "$SERVICE_NAME"

sleep 2
if ! systemctl is-active --quiet "$SERVICE_NAME"; then
    error "服务启动失败，最近日志："
    journalctl -u "$SERVICE_NAME" -n 30 --no-pager || true
    exit 1
fi

# 5. 输出部署结果
PUBLIC_IP="$(curl -fsS --connect-timeout 5 https://api.ipify.org 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || true)"
CONFIG_PORT="$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_FILE" | head -n 1)"
CONFIG_USER="$(sed -n 's/.*"username"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_FILE" | head -n 1)"
CONFIG_PASS="$(sed -n 's/.*"password"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_FILE" | head -n 1)"
CONFIG_PORT="${CONFIG_PORT#:}"

info "代理服务器部署成功（$IMPL）"
echo "----------------------------------------"
echo "版本:     $IMPL"
echo "服务名称: $SERVICE_NAME"
echo "监听端口: ${CONFIG_PORT}"
echo "代理地址: http://${PUBLIC_IP}:${CONFIG_PORT}"
echo "用户名:   ${CONFIG_USER}"
echo "密码:     ${CONFIG_PASS}"
echo "配置文件: $CONFIG_FILE"
echo "----------------------------------------"
echo "查看状态: systemctl status $SERVICE_NAME"
echo "查看日志: journalctl -u $SERVICE_NAME -f"
echo "重启服务: systemctl restart $SERVICE_NAME"
echo "修改配置: nano $CONFIG_FILE && systemctl restart $SERVICE_NAME"
echo ""
echo "测试: curl -x http://${CONFIG_USER}:${CONFIG_PASS}@${PUBLIC_IP}:${CONFIG_PORT} https://api.ipify.org"
