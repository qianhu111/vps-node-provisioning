#!/usr/bin/env bash
# =============================================================================
# provision-node.sh —— 新 VPS 节点栈一键部署（交互 / 参数双模式）
#
#   komari 探针 + sing-box(Reality/WS-TLS/Hysteria2/SOCKS5) + nginx + Argo 隧道
#
# 两种用法
#   1) 交互模式：直接运行，一路问下来
#        bash provision-node.sh
#   2) 参数模式：适合重复部署 / 自动化
#        bash provision-node.sh --panel https://p.example.com --name jp \
#             --host jp.example.com --tunnel named --yes
#
# 设计原则
#   · 幂等：重复执行不重复装，已有配置先备份
#   · secret 不进命令行：token 只从 600 文件读；交互模式下用 read -s 输入
#   · 可演练：--dry-run 只打印不动手
#   · 唯一无法自动的一步是 Argo 授权——脚本会打印 URL 并等待你点击
# =============================================================================
set -uo pipefail

# ---------- 默认值 ----------
PANEL=""
TOKEN_FILE="/root/komari.token"
NODE_NAME=""
HOST=""
TUNNEL=""
P_REALITY=31501
P_WSTLS=31502
P_HY2=31503
P_NGINX=31518
P_SOCKS=31519
P_CLASH=22160
SOCKS_USER="qianhu"
SOCKS_PASS=""
SB_VERSION="${SB_VERSION:-1.15.0-alpha.12}"
DRY=0
SKIP=""
INTERACTIVE=0
ASSUME_YES=0

SB_DIR="/etc/sing-box"
SB_BIN="$SB_DIR/sing-box"
CF_BIN="$SB_DIR/cloudflared"
CF_DIR="/etc/cloudflared"
KOMARI_DIR="/etc/komari"

# ---------- 输出 ----------
if [ -t 1 ]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_D=$'\033[2m'; C_0=$'\033[0m'
else
  C_R=''; C_G=''; C_Y=''; C_B=''; C_D=''; C_0=''
fi
STEP_N=0
step() { STEP_N=$((STEP_N+1)); printf '\n%s==> [%d] %s%s\n' "$C_B" "$STEP_N" "$*" "$C_0"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s✓%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '    %s!%s %s\n' "$C_Y" "$C_0" "$*"; }
die()  { printf '\n%s✗ %s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }

run() {
  if [ "$DRY" = 1 ]; then printf '    %s[dry]%s %s\n' "$C_D" "$C_0" "$*"; return 0; fi
  "$@"
}
sh_run() {
  if [ "$DRY" = 1 ]; then printf '    %s[dry]%s %s\n' "$C_D" "$C_0" "$1"; return 0; fi
  bash -c "$1"
}

# 交互问答
ask() {
  local prompt="$1" def="$2" __var="$3" input
  if [ -n "$def" ]; then printf '  %s [%s]: ' "$prompt" "$def" >&2
  else printf '  %s: ' "$prompt" >&2; fi
  read -r input || true
  [ -n "$input" ] || input="$def"
  printf -v "$__var" '%s' "$input"
}
ask_secret() {
  local prompt="$1" __var="$2" input
  printf '  %s（输入不显示）: ' "$prompt" >&2
  read -rs input || true
  echo >&2
  printf -v "$__var" '%s' "$input"
}
confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  local ans
  printf '  %s [y/N]: ' "$1"
  read -r ans || true
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

usage() {
  if [ -f "$0" ] && [ -r "$0" ]; then
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
  else
    cat <<'U'
provision-node.sh —— 新 VPS 节点栈一键部署（交互 / 参数双模式）

  交互：  bash provision-node.sh
  演练：  bash provision-node.sh -i --dry-run
  参数：  bash provision-node.sh --panel <URL> --name <名字> \
                                 --host <域名> --tunnel named --yes

  --panel URL      komari 面板地址
  --token-file P   token 文件（默认 /root/komari.token）
  --name NAME      节点/隧道名
  --host HOST      隧道域名（--tunnel named 时必需）
  --tunnel MODE    named | quick | none
  --ports A,B,C,D,E reality,ws-tls,hy2,nginx,socks
  --socks-pass P   SOCKS5 密码
  --skip LIST      跳过 deps,komari,singbox,nginx,tunnel,services,verify
  --dry-run        只打印不执行
  -y / --yes       跳过确认

  完整说明：https://github.com/qianhu111/vps-node-provisioning
U
  fi
  exit 0
}
has_skip() { case ",$SKIP," in *",$1,"*) return 0;; *) return 1;; esac; }

# ---------- 参数解析 ----------
[ $# -eq 0 ] && INTERACTIVE=1
while [ $# -gt 0 ]; do
  case "$1" in
    -i|--interactive) INTERACTIVE=1; shift;;
    -y|--yes)         ASSUME_YES=1; shift;;
    --panel)       PANEL="${2:-}"; shift 2;;
    --token-file)  TOKEN_FILE="${2:-}"; shift 2;;
    --name)        NODE_NAME="${2:-}"; shift 2;;
    --host)        HOST="${2:-}"; shift 2;;
    --tunnel)      TUNNEL="${2:-}"; shift 2;;
    --ports)       IFS=',' read -r P_REALITY P_WSTLS P_HY2 P_NGINX P_SOCKS <<<"${2:-}"; shift 2;;
    --socks-pass)  SOCKS_PASS="${2:-}"; shift 2;;
    --sb-version)  SB_VERSION="${2:-}"; shift 2;;
    --skip)        SKIP="${2:-}"; shift 2;;
    --dry-run)     DRY=1; shift;;
    -h|--help)     usage;;
    *) die "未知参数: $1（用 --help 看用法）";;
  esac
done

# ---------- 0. 预检 ----------
step "预检"
[ "$(id -u)" = 0 ] || die "需要 root"
[ "$DRY" = 1 ] && warn "DRY-RUN 模式：只打印，不执行"

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64)        ARCH=amd64;;
  aarch64|arm64) ARCH=arm64;;
  *)             die "不支持的架构: $ARCH_RAW";;
esac
ok "架构 $ARCH_RAW → $ARCH"

if [ -f /etc/alpine-release ]; then
  OS=alpine; PKG=apk; INIT=openrc
  info "Alpine $(cat /etc/alpine-release) / musl"
elif command -v apt-get >/dev/null 2>&1; then
  OS=debian; PKG=apt; INIT=systemd
  info "$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Debian}")"
else
  OS=other; PKG=""; INIT=""
  warn "未识别的发行版，包安装需手动处理"
fi

MEM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
CGROUP_MAX=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo "max")
info "内存 ${MEM_MB}MB（cgroup: ${CGROUP_MAX}）"
[ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 200 ] && warn "小内存机器：注意别再加多余进程"

# ---------- 交互收集 ----------
if [ "$INTERACTIVE" = 1 ]; then
  [ -t 0 ] || die "交互模式需要终端；无人值守请用参数模式"
  printf '\n%s──────────── 配置向导 ────────────%s\n' "$C_B" "$C_0"

  ask "跳过步骤（deps,komari,singbox,nginx,tunnel,services,verify；留空=全做）" "" SKIP

  if ! has_skip komari; then
    [ -n "$PANEL" ] || ask "komari 面板地址（如 https://ovo.example.com）" "" PANEL
    [ -n "$PANEL" ] || die "面板地址不能为空"

    if [ ! -f "$TOKEN_FILE" ]; then
      warn "找不到 token 文件：$TOKEN_FILE"
      info "在面板「节点管理 → 添加节点」生成 token 后粘贴进来"
      if confirm "现在写入 token（输入不回显）"; then
        TMP_T=""
        ask_secret "粘贴 token" TMP_T
        [ -n "$TMP_T" ] || die "token 为空"
        ( umask 077; printf '%s\n' "$TMP_T" > "$TOKEN_FILE" )
        unset TMP_T
        ok "已写入 $TOKEN_FILE（$(wc -c < "$TOKEN_FILE" | tr -d ' ') 字节）"
      else
        die "没有 token 装不了 komari；可用 --skip komari 先装别的"
      fi
    else
      info "使用已有 token 文件：$TOKEN_FILE"
    fi
  fi

  [ -n "$NODE_NAME" ] || ask "节点名（用于标识）" "$(hostname -s 2>/dev/null || echo node)" NODE_NAME

  if [ -z "$TUNNEL" ]; then
    printf '  隧道模式：\n'
    printf '    1) named  固定域名，需 Cloudflare 授权一次（推荐长期用）\n'
    printf '    2) quick  临时 *.trycloudflare.com，重启就变\n'
    printf '    3) none   不装隧道，只要 Reality/Hysteria2/SOCKS5\n'
    ask "选择 [1-3]" "1" T_MODE
    case "$T_MODE" in
      1|named)  TUNNEL=named;;
      2|quick)  TUNNEL=quick;;
      3|none)   TUNNEL=none;;
      *) die "无效选择: $T_MODE";;
    esac
  fi

  [ "$TUNNEL" = named ] && [ -z "$HOST" ] && ask "隧道域名（如 jp.example.com）" "" HOST
  [ "$TUNNEL" = named ] && [ -z "$HOST" ] && die "命名隧道需要域名"

  ask "端口 [reality,ws-tls,hy2,nginx,socks]" "$P_REALITY,$P_WSTLS,$P_HY2,$P_NGINX,$P_SOCKS" P_PORTS
  IFS=',' read -r P_REALITY P_WSTLS P_HY2 P_NGINX P_SOCKS <<<"$P_PORTS"

  ask "SOCKS5 用户名" "$SOCKS_USER" SOCKS_USER
  [ -z "$SOCKS_PASS" ] && ask "SOCKS5 密码（留空=随机生成）" "" SOCKS_PASS
fi

# 参数模式兜底
[ -n "$SOCKS_PASS" ] || SOCKS_PASS="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 12)"
[ -n "$NODE_NAME" ] || NODE_NAME="$(hostname -s 2>/dev/null || echo node)"
[ -n "$TUNNEL" ] || TUNNEL=named
[ "$TUNNEL" = named ] && [ -z "$HOST" ] && die "--tunnel named 需要 --host"
has_skip komari || { [ -n "$PANEL" ] || die "需要 --panel（或用 --skip komari）"; }

# ---------- 计划确认 ----------
printf '\n%s──────────── 执行计划 ────────────%s\n' "$C_B" "$C_0"
echo "  系统      : $OS / $INIT / $ARCH_RAW"
echo "  面板      : ${PANEL:-（跳过 komari）}"
echo "  节点名    : $NODE_NAME"
echo "  隧道模式  : $TUNNEL"
[ -n "$HOST" ] && echo "  隧道域名  : $HOST"
echo "  端口      : reality=$P_REALITY ws=$P_WSTLS hy2=$P_HY2 nginx=$P_NGINX socks=$P_SOCKS"
echo "  跳过步骤  : ${SKIP:-（无）}"
echo "  演练模式  : $([ "$DRY" = 1 ] && echo yes || echo no)"
echo
[ "$DRY" = 1 ] || confirm "确认开始执行" || die "已取消"

# ---------- 1. 依赖 ----------
if ! has_skip deps; then
  step "安装依赖"
  if [ "$OS" = alpine ]; then
    run apk add --no-cache curl tar nginx openssl gcompat libstdc++
  elif [ "$OS" = debian ]; then
    run apt-get update -qq
    run apt-get install -y -qq curl tar nginx openssl ca-certificates
  else
    warn "跳过依赖安装（未知发行版）"
  fi
  ok "依赖就绪"
fi

# ---------- 2. komari ----------
if ! has_skip komari; then
  step "komari 探针"
  [ -f "$TOKEN_FILE" ] || die "找不到 token 文件 $TOKEN_FILE\n  写入： ( umask 077; echo 'TOKEN' > $TOKEN_FILE )"
  TOKEN_LEN=$(wc -c < "$TOKEN_FILE" | tr -d ' ')
  info "token 文件就绪（${TOKEN_LEN} 字节），全程不回显内容"

  run mkdir -p "$KOMARI_DIR"
  if [ "$DRY" = 0 ]; then
    umask 077
    cat > "$KOMARI_DIR/agent.json" <<JSON
{"endpoint":"$PANEL","token":"$(cat "$TOKEN_FILE")","disable_web_ssh":true,"month_rotate":1,"prefer_ip_version":"4","interval":5}
JSON
    chmod 600 "$KOMARI_DIR/agent.json"
  else
    info "[dry] 写入 $KOMARI_DIR/agent.json（含 token，600）"
  fi

  INSTALL_URL="https://raw.githubusercontent.com/komari-monitor/komari-agent/refs/heads/main/install.sh"
  if [ "$DRY" = 1 ]; then
    info "[dry] curl -fsSL $INSTALL_URL | bash -s -- --config $KOMARI_DIR/agent.json"
  else
    if ! curl -fsSL "$INSTALL_URL" | bash -s -- --config "$KOMARI_DIR/agent.json" 2>&1 | tail -6; then
      warn "install.sh 失败，改用假 token 兜底（真 token 仍只走 config）"
      curl -fsSL "$INSTALL_URL" | bash -s -- -e "$PANEL" -t 0000000000000000 --disable-web-ssh || die "komari 安装失败"
      if [ "$INIT" = openrc ]; then
        sed -i 's#-e [^ ]* -t 0000000000000000 --disable-web-ssh#--config /etc/komari/agent.json#' /etc/init.d/komari-agent
        rc-service komari-agent restart
      else
        sed -i 's#-e [^ ]* -t 0000000000000000 --disable-web-ssh#--config /etc/komari/agent.json#' /etc/systemd/system/komari-agent.service
        systemctl daemon-reload && systemctl restart komari-agent
      fi
    fi
    rm -f "$TOKEN_FILE"
    ok "komari 已安装（token 文件已销毁）"
  fi
fi

# ---------- 3. sing-box ----------
if ! has_skip singbox; then
  step "sing-box $SB_VERSION"
  run mkdir -p "$SB_DIR/conf" "$SB_DIR/cert" "$SB_DIR/logs"

  if [ ! -x "$SB_BIN" ]; then
    TARBALL="sing-box-${SB_VERSION}-linux-${ARCH}.tar.gz"
    URL="https://github.com/SagerNet/sing-box/releases/download/v${SB_VERSION}/${TARBALL}"
    info "下载 $URL"
    run curl -fsSL -o "/tmp/$TARBALL" "$URL"
    sh_run "tar xzf /tmp/$TARBALL -C /tmp"
    sh_run "cp -f /tmp/sing-box-${SB_VERSION}-linux-${ARCH}/sing-box $SB_BIN && chmod +x $SB_BIN"
    if [ "$OS" = alpine ]; then
      sh_run "[ -f /tmp/sing-box-${SB_VERSION}-linux-${ARCH}/libcronet.so ] && cp -f /tmp/sing-box-${SB_VERSION}-linux-${ARCH}/libcronet.so $SB_DIR/ || true"
      export LD_LIBRARY_PATH="$SB_DIR"
    fi
  fi
  if [ "$DRY" = 0 ]; then
    LD_LIBRARY_PATH="$SB_DIR" "$SB_BIN" version >/dev/null 2>&1 || die "sing-box 无法执行（musl/glibc 兼容问题）"
    ok "$(LD_LIBRARY_PATH=$SB_DIR $SB_BIN version | head -1)"

    if [ ! -f "$SB_DIR/params.env" ]; then
      UUID=$(LD_LIBRARY_PATH=$SB_DIR "$SB_BIN" generate uuid)
      KP=$(LD_LIBRARY_PATH=$SB_DIR "$SB_BIN" generate reality-keypair)
      RK_PRIV=$(echo "$KP" | awk '/PrivateKey/{print $2}')
      RK_PUB=$(echo "$KP" | awk '/PublicKey/{print $2}')
      umask 077
      cat > "$SB_DIR/params.env" <<P
UUID=$UUID
REALITY_PRIV=$RK_PRIV
REALITY_PUB=$RK_PUB
NODE_NAME=$NODE_NAME
HOST=$HOST
SOCKS_USER=$SOCKS_USER
SOCKS_PASS=$SOCKS_PASS
P
      chmod 600 "$SB_DIR/params.env"
      ok "生成 UUID / Reality 密钥对 → params.env"
    else
      info "复用已有 params.env"
    fi
    . "$SB_DIR/params.env"
    # 历史版本的 params.env 可能没有 SOCKS 字段：补齐并固化，避免每次重算换密码
    if ! grep -q '^SOCKS_PASS=' "$SB_DIR/params.env"; then
      SOCKS_USER="${SOCKS_USER:-qianhu}"
      [ -n "$SOCKS_PASS" ] || SOCKS_PASS="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 12)"
      printf 'SOCKS_USER=%s\nSOCKS_PASS=%s\n' "$SOCKS_USER" "$SOCKS_PASS" >> "$SB_DIR/params.env"
      ok "params.env 缺 SOCKS 字段 → 已补齐并固化"
    fi
    . "$SB_DIR/params.env"

    if [ ! -f "$SB_DIR/cert/cert.pem" ]; then
      ( cd "$SB_DIR/cert" &&
        openssl ecparam -genkey -name prime256v1 -out private.key 2>/dev/null &&
        openssl req -new -x509 -days 36500 -key private.key -out cert.pem -subj "/CN=www.bing.com" 2>/dev/null &&
        chmod 600 private.key )
      ok "自签证书已生成"
    fi

    cat > "$SB_DIR/conf/00_log.json" <<'J'
{"log":{"level":"error","output":"/etc/sing-box/logs/box.log","timestamp":true}}
J
    cat > "$SB_DIR/conf/01_outbounds.json" <<'J'
{"outbounds":[{"type":"direct","tag":"direct"}]}
J
    cat > "$SB_DIR/conf/03_route.json" <<'J'
{"route":{"rules":[{"action":"sniff"}],"final":"direct"}}
J
    cat > "$SB_DIR/conf/04_experimental.json" <<J
{"experimental":{"clash_api":{"external_controller":"127.0.0.1:$P_CLASH"}}}
J
    cat > "$SB_DIR/conf/10_reality.json" <<J
{"inbounds":[{"type":"vless","tag":"reality","listen":"::","listen_port":$P_REALITY,
"users":[{"uuid":"$UUID","flow":"xtls-rprx-vision"}],
"tls":{"enabled":true,"server_name":"www.bing.com",
"reality":{"enabled":true,"handshake":{"server":"www.bing.com","server_port":443},
"private_key":"$REALITY_PRIV","short_id":[""]}},"multiplex":{"enabled":false}}]}
J
    cat > "$SB_DIR/conf/11_ws-tls.json" <<J
{"inbounds":[{"type":"vless","tag":"ws-tls","listen":"::","listen_port":$P_WSTLS,
"users":[{"name":"sing-box","uuid":"$UUID"}],
"transport":{"type":"ws","path":"/$UUID-vless","max_early_data":2560,"early_data_header_name":"Sec-WebSocket-Protocol"},
"tls":{"enabled":true,"server_name":"www.bing.com","min_version":"1.3","max_version":"1.3",
"certificate_path":"/etc/sing-box/cert/cert.pem","key_path":"/etc/sing-box/cert/private.key"},
"multiplex":{"enabled":true,"padding":true}}]}
J
    cat > "$SB_DIR/conf/12_hysteria2.json" <<J
{"inbounds":[{"type":"hysteria2","tag":"hy2","listen":"::","listen_port":$P_HY2,
"users":[{"password":"$UUID"}],
"tls":{"enabled":true,"alpn":["h3"],"min_version":"1.3","max_version":"1.3",
"certificate_path":"/etc/sing-box/cert/cert.pem","key_path":"/etc/sing-box/cert/private.key"}}]}
J
    cat > "$SB_DIR/conf/13_socks.json" <<J
{"inbounds":[{"type":"socks","tag":"socks","listen":"::","listen_port":$P_SOCKS,
"users":[{"username":"$SOCKS_USER","password":"$SOCKS_PASS"}]}]}
J
    LD_LIBRARY_PATH=$SB_DIR "$SB_BIN" check -C "$SB_DIR/conf" >/dev/null 2>&1 || die "sing-box 配置校验失败"
    ok "配置已写入并通过 check"
  fi
fi

# ---------- 4. nginx ----------
if ! has_skip nginx; then
  step "nginx 反代（$P_NGINX → $P_WSTLS）"
  NGX_CONF="$SB_DIR/nginx.conf"
  if [ "$DRY" = 0 ]; then
    . "$SB_DIR/params.env"
    cat > "$NGX_CONF" <<N
user  root;
worker_processes  1;
error_log  /dev/null;
pid        /var/run/nginx-sb.pid;
events { worker_connections 1024; }
http {
    access_log  /dev/null;
    sendfile        on;
    keepalive_timeout  65;
    server {
        listen $P_NGINX;
        listen [::]:$P_NGINX;
        server_name localhost;
        location /$UUID-vless {
            if (\$http_upgrade != websocket) { return 404; }
            proxy_http_version                  1.1;
            proxy_pass                          https://127.0.0.1:$P_WSTLS;
            proxy_ssl_protocols                 TLSv1.3;
            proxy_set_header Upgrade            \$http_upgrade;
            proxy_set_header Connection         upgrade;
            proxy_set_header X-Real-IP          \$remote_addr;
            proxy_set_header X-Forwarded-For    \$proxy_add_x_forwarded_for;
            proxy_set_header Host               \$host;
            proxy_redirect                      off;
        }
    }
}
N
    nginx -t -c "$NGX_CONF" >/dev/null 2>&1 || die "nginx 配置校验失败"
    ok "nginx 配置就绪"
  else
    info "[dry] 写入 $NGX_CONF"
  fi
fi

# ---------- 5. Argo 隧道 ----------
if ! has_skip tunnel && [ "$TUNNEL" != none ]; then
  step "Argo 隧道（$TUNNEL）"
  if [ ! -x "$CF_BIN" ]; then
    run curl -fsSL -o "$CF_BIN" "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}"
    run chmod +x "$CF_BIN"
  fi
  [ "$DRY" = 0 ] && ok "$($CF_BIN --version | head -1)"

  if [ "$TUNNEL" = quick ]; then
    if [ "$INIT" = openrc ]; then
      if [ "$DRY" = 1 ]; then
        info "[dry] 写 /etc/init.d/cloudflared-tunnel 并启动"
      else
        cat > /etc/init.d/cloudflared-tunnel <<S
#!/sbin/openrc-run
command="$CF_BIN"
command_args="tunnel --no-autoupdate --edge-ip-version 4 --url http://127.0.0.1:$P_NGINX"
command_background=true
pidfile="/run/cloudflared-tunnel.pid"
output_log="/var/log/cloudflared-tunnel.log"
error_log="/var/log/cloudflared-tunnel.log"
depend() { need net; after sing-box; }
S
        chmod +x /etc/init.d/cloudflared-tunnel
        rc-update add cloudflared-tunnel default
        rc-service cloudflared-tunnel restart
        sleep 8
        URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' /var/log/cloudflared-tunnel.log 2>/dev/null | tail -1)
        [ -n "$URL" ] && ok "临时域名: $URL" || warn "未取到域名，稍后看 /var/log/cloudflared-tunnel.log"
      fi
    else
      if [ "$DRY" = 1 ]; then
        info "[dry] 写 systemd unit 并启动 quick 隧道"
      else
        cat > /etc/systemd/system/cloudflared-tunnel.service <<S
[Unit]
Description=cloudflared quick tunnel
After=network-online.target
[Service]
ExecStart=$CF_BIN tunnel --no-autoupdate --url http://127.0.0.1:$P_NGINX
Restart=always
RestartSec=5
StandardOutput=append:/var/log/cloudflared-tunnel.log
StandardError=append:/var/log/cloudflared-tunnel.log
[Install]
WantedBy=multi-user.target
S
        systemctl daemon-reload && systemctl enable --now cloudflared-tunnel
        sleep 8
        URL=$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' /var/log/cloudflared-tunnel.log 2>/dev/null | tail -1)
        [ -n "$URL" ] && ok "临时域名: $URL" || warn "未取到域名，稍后看日志"
      fi
    fi
  else
    if [ ! -f "$HOME/.cloudflared/cert.pem" ]; then
      warn "需要 Cloudflare 授权：脚本会打印 URL，打开后点 Authorize"
      if [ "$DRY" = 1 ]; then
        info "[dry] $CF_BIN tunnel login"
      else
        [ "$ASSUME_YES" = 1 ] || confirm "现在开始授权？" || die "已取消"
        "$CF_BIN" tunnel login || die "授权失败"
      fi
      [ -f "$HOME/.cloudflared/cert.pem" ] || die "未获得 cert.pem"
      ok "授权完成"
    fi
    run mkdir -p "$CF_DIR"
    TUNNEL_ID_FILE="$CF_DIR/tunnel-id"
    if [ ! -f "$TUNNEL_ID_FILE" ]; then
      if [ "$DRY" = 1 ]; then
        info "[dry] tunnel create $NODE_NAME && route dns $NODE_NAME $HOST"
      else
        OUT=$("$CF_BIN" tunnel create "$NODE_NAME" 2>&1) || die "tunnel create 失败: $OUT"
        echo "$OUT" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 > "$TUNNEL_ID_FILE"
        "$CF_BIN" tunnel route dns "$NODE_NAME" "$HOST" || warn "DNS 绑定失败（可能已存在）"
        ok "隧道 $NODE_NAME 已创建，绑定 $HOST"
      fi
    else
      info "复用已有隧道 ID"
    fi
    if [ "$DRY" = 0 ]; then
      TID=$(cat "$TUNNEL_ID_FILE")
      cat > "$CF_DIR/config.yml" <<Y
tunnel: $TID
credentials-file: $HOME/.cloudflared/$TID.json
ingress:
  - hostname: $HOST
    service: http://127.0.0.1:$P_NGINX
  - service: http_status:404
Y
      "$CF_BIN" tunnel ingress validate --config "$CF_DIR/config.yml" >/dev/null 2>&1 || warn "ingress 校验有警告"
      if [ "$INIT" = openrc ]; then
        cat > /etc/init.d/cloudflared-node <<S
#!/sbin/openrc-run
command="$CF_BIN"
command_args="tunnel --no-autoupdate --config $CF_DIR/config.yml run"
command_background=true
pidfile="/run/cloudflared-node.pid"
output_log="/var/log/cloudflared-node.log"
error_log="/var/log/cloudflared-node.log"
depend() { need net; after sing-box; }
S
        chmod +x /etc/init.d/cloudflared-node
        rc-update add cloudflared-node default
        rc-service cloudflared-node restart
      else
        cat > /etc/systemd/system/cloudflared-node.service <<S
[Unit]
Description=cloudflared tunnel $NODE_NAME
After=network-online.target sing-box.service
[Service]
ExecStart=$CF_BIN tunnel --no-autoupdate --config $CF_DIR/config.yml run
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
S
        systemctl daemon-reload && systemctl enable --now cloudflared-node
      fi
      ok "命名隧道服务已启动"
    fi
  fi
fi

# ---------- 6. sing-box 服务 ----------
if ! has_skip services; then
  step "注册 sing-box 服务"
  if [ "$INIT" = openrc ]; then
    if [ "$DRY" = 1 ]; then
      info "[dry] 写 /etc/init.d/sing-box 并启动"
    else
      cat > /etc/init.d/sing-box <<S
#!/sbin/openrc-run
description="sing-box"
command="$SB_BIN"
command_args="run -C $SB_DIR/conf"
command_background=true
pidfile="/run/sing-box.pid"
directory="$SB_DIR"
export LD_LIBRARY_PATH="$SB_DIR"
start_pre() {
    checkpath --directory --mode 0755 $SB_DIR/logs
    nginx -c $SB_DIR/nginx.conf -s reload 2>/dev/null || nginx -c $SB_DIR/nginx.conf
}
stop_post() { nginx -c $SB_DIR/nginx.conf -s stop 2>/dev/null; }
depend() { need net; after firewall; }
S
      chmod +x /etc/init.d/sing-box
      rc-update add sing-box default
      rc-service sing-box restart
      ok "openrc 服务已注册并启动"
    fi
  else
    if [ "$DRY" = 1 ]; then
      info "[dry] 写 /etc/systemd/system/sing-box.service 并启动"
    else
      cat > /etc/systemd/system/sing-box.service <<S
[Unit]
Description=sing-box ($NODE_NAME)
After=network.target nss-lookup.target
[Service]
Type=simple
WorkingDirectory=$SB_DIR
Environment=LD_LIBRARY_PATH=$SB_DIR
ExecStartPre=/bin/bash -c 'nginx -c $SB_DIR/nginx.conf -s reload 2>/dev/null || nginx -c $SB_DIR/nginx.conf'
ExecStart=$SB_BIN run -C $SB_DIR/conf
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10
LimitNOFILE=infinity
[Install]
WantedBy=multi-user.target
S
      systemctl daemon-reload
      systemctl enable --now sing-box
      ok "systemd 服务已注册并启动"
    fi
  fi
fi

# ---------- 7. 验收 ----------
if ! has_skip verify; then
  step "端到端验收"
  if [ "$DRY" = 1 ]; then
    info "[dry] 跳过验收"
  else
    sleep 3
    for p in "$P_REALITY" "$P_WSTLS" "$P_NGINX" "$P_SOCKS"; do
      ss -tln 2>/dev/null | grep -q ":$p " && ok "tcp $p 在听" || warn "tcp $p 未监听"
    done
    ss -uln 2>/dev/null | grep -q ":$P_HY2 " && ok "udp $P_HY2 在听" || warn "udp $P_HY2 未监听"

    if [ "$TUNNEL" = named ] && [ -n "$HOST" ]; then
      sleep 5
      CODE=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "https://$HOST/" 2>/dev/null || echo 000)
      [ "$CODE" != "000" ] && ok "https://$HOST → $CODE" || warn "隧道域名暂未响应（DNS 传播或隧道未就绪）"
      WS=$(curl -s -i -m 15 --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
            -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: x3JJHMbDL1EzLkh9GBhXDw==' \
            "https://$HOST/$UUID-vless" 2>/dev/null | head -1)
      echo "$WS" | grep -q 101 && ok "WS 握手 101 ✓" || warn "WS 握手非 101：$WS"
    fi

    . "$SB_DIR/params.env"
    printf '\n%s──────────── 交付信息 ────────────%s\n' "$C_B" "$C_0"
    echo "UUID        : $UUID"
    echo "Reality 公钥: $REALITY_PUB"
    echo "节点名      : $NODE_NAME"
    echo "端口        : reality=$P_REALITY ws=$P_WSTLS hy2=$P_HY2 socks=$P_SOCKS"
    echo
    echo "vless://$UUID@<IP>:$P_REALITY?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.bing.com&fp=chrome&pbk=$REALITY_PUB&sid=&type=tcp#${NODE_NAME}-reality"
    [ -n "$HOST" ] && echo "vless://$UUID@$HOST:443?encryption=none&security=tls&sni=$HOST&type=ws&path=%2F$UUID-vless&host=$HOST&fp=chrome#${NODE_NAME}-Argo"
    echo "hysteria2://$UUID@<IP>:$P_HY2?sni=www.bing.com&insecure=1#${NODE_NAME}-Hysteria2"
    echo "socks5://$SOCKS_USER:$SOCKS_PASS@<IP>:$P_SOCKS"
    echo
    echo "把 <IP> 换成本机公网 IP 即可导入客户端。"
  fi
fi

printf '\n%s✔ 部署流程结束%s（dry-run: %s）\n' "$C_G" "$C_0" "$([ "$DRY" = 1 ] && echo yes || echo no)"
