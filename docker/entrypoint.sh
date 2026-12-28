#!/bin/bash
# =============================================================================
# dsh container entrypoint
#   - TLS 证书管理: 数据卷无证书则自动生成; 有则复用(支持导入旧证书)
#   - 启动 dsh web + TLS relay 双进程, 任一挂掉自动重启
#   - HTTPS 端口/受信权威可经环境变量配置 (避免端口冲突)
# =============================================================================
set -euo pipefail

DSH_HOME="${DSH_HOME:-/dsh-home}"
DSH_WEB_PORT="${DSH_WEB_PORT:-3080}"
DSH_HTTPS_PORT="${DSH_HTTPS_PORT:-8443}"
# 运行模式: web(默认, 双进程 web+relay) | headless(单任务, 免 TLS/relay)
# headless 模式用于自动化测试(如 B70 更新后端后的 agent 测试): entrypoint 会确保
# 测试 profile + 插件就绪, 然后 exec 透传 dsh --profile headless 跑一个任务后退出。
#   headless CLI **不经过 web 访问层 → 完全不需要 access token** (见 README 自动化测试节)。
DSH_MODE="${DSH_MODE:-web}"
# 自动化测试要自带的第三方插件打成的 tgz, 位于镜像 /plugs/ (Dockerfile 打包)
DSH_PLUGS_DIR="${DSH_PLUGS_DIR:-/plugs}"
# headless 模式跑的 profile 名(首次启动若该 profile 缺插件, 会自动 seed + pnpm 安装)
DSH_TEST_PROFILE="${DSH_TEST_PROFILE:-}"
# relay 绑定范围。安全默认 = loopback(仅本机可达); 开放全网需显式设 0.0.0.0(见下方校验)
DSH_RELAY_BIND="${DSH_RELAY_BIND:-127.0.0.1}"
# DSH_LAN_IP: 绑全网时必填(证书 SAN + 权威来源); 绑 loopback 时留空即自动回落 127.0.0.1
DSH_LAN_IP="${DSH_LAN_IP:-}"
# 受信权威默认绑定 web 端口(而非硬编码 3080)——改 DSH_WEB_PORT 时默认权威自动跟随(见 review P1)
#   实际默认值在下方绑定范围校验段按 loopback/全网两分支确定。
DSH_TRUSTED_AUTHORITY="${DSH_TRUSTED_AUTHORITY:-}"

# dsh-command-context-trim 容器级默认(环境变量优先于 profile 配置, 见插件 lib/config.js)。
#   DSH_TRIM_AUTO_TUNE=true  首次 idle 时按各路由真实窗口自动调优 compaction, 结果持久化到 profile patch。
#   DSH_TRIM_PRUNER=auto     工具结果 pruner 阈值按路由推导(max(8192, min(32768, (window-maxTokens)×2))),
#                            而非 dsh stock 的固定 8192——小窗口下避免整文件读被剪成头尾。
#   两者都可用同名 env 覆盖; 这里只是给一个开箱即用的默认。
export DSH_TRIM_AUTO_TUNE="${DSH_TRIM_AUTO_TUNE:-true}"
export DSH_TRIM_PRUNER="${DSH_TRIM_PRUNER:-auto}"

log()  { echo "[entrypoint] $*"; }   # 定义在最先, 供下方 S1 校验使用

# ---------------------------------------------------------------------------
# DSH_VERSION 未设置即失败(v7): 该值在构建期由 build-arg 注入, 镜像内恒有值。
#   此处校验用于捕获"镜像被错误重建/被篡改 ENV"的情况, 保证版本可追溯。
# ---------------------------------------------------------------------------
if [ -z "${DSH_VERSION:-}" ]; then
  echo "[entrypoint] ❌ 镜像内 DSH_VERSION 为空。该镜像构建时未指定上游版本, 拒绝启动。" >&2
  echo "   请重新构建: docker build --build-arg DSH_VERSION=<version> ." >&2
  exit 1
fi
log "dsh 版本: ${DSH_VERSION}"

# ---------------------------------------------------------------------------
# 通用: profile 插件依赖检查 + pnpm install
#   从 profile package.json dependencies 提取包名(排除 @deepseek-ai/dsh-*),
#   检查 node_modules/.pnpm 是否齐全; 缺则 pnpm install。
#   返回 0=就绪, 1=安装失败(仍尝试启动)。
# ---------------------------------------------------------------------------
ensure_profile_plugins() { # $1=profile目录
  local profile_dir="$1"
  [ -f "$profile_dir/package.json" ] || return 0
  # 从 package.json dependencies 提取包名(排除 dsh-base/dsh-headless 等框架包)
  local deps
  deps=$(python3 -c "
import json,sys
try:
  d=json.load(open('$profile_dir/package.json'))
  for k in d.get('dependencies',{}):
    if not k.startswith('@deepseek-ai/dsh-'): print(k)
except: pass" 2>/dev/null) || deps=""
  [ -z "$deps" ] && return 0
  # 检查是否全部已装 (scoped 包 @scope/name → pnpm 目录名用 + 替代 /)
  local missing=0
  for pkg in $deps; do
    local search="$pkg"
    case "$pkg" in
      @*) search="${pkg%%/*}+${pkg#*/}" ;;   # @anweat/dsh-browser → @anweat+dsh-browser
    esac
    if ! ls "$profile_dir"/node_modules/.pnpm 2>/dev/null | grep -q "$search"; then
      missing=1; break
    fi
  done
  [ "$missing" = "0" ] && return 0
  # 缺依赖 → pnpm install (以 node 用户执行, headless/web 统一)
  #   file: 依赖从镜像内 /plugs/ vendor tgz 离线安装; 非 file: 依赖走 registry。
  log "  pnpm install 插件 (vendor tgz 离线安装)..."
  runuser -u node -- env DSH_HOME="$DSH_HOME" HOME=/home/node \
    sh -c "cd '$profile_dir' && command -v pnpm >/dev/null 2>&1 && pnpm install --no-frozen-lockfile" 2>&1 || true
  # 复查(直接用当前用户, scoped 包同样处理)
  local recheck=0
  for pkg in $deps; do
    local search="$pkg"
    case "$pkg" in
      @*) search="${pkg%%/*}+${pkg#*/}" ;;
    esac
    if ! ls "$profile_dir"/node_modules/.pnpm 2>/dev/null | grep -q "$search"; then
      recheck=1; break
    fi
  done
  if [ "$recheck" = "0" ]; then
    log "  ✓ 插件依赖已就绪"
    return 0
  else
    echo "[entrypoint] ⚠ 插件依赖未确认装齐, 但仍尝试启动。" >&2
    return 1
  fi
}

# ---------------------------------------------------------------------------
# FAIL-CLOSED 启动校验 (review S1, v7 收紧默认):
#   安全默认: relay 只绑 loopback(仅本机可达)。此时 loopback 权威是安全的
#   —— dsh 的 loopback-only 特权方法(fence)本就只对本机放行, 语义自洽。
#   开放全网(DSH_RELAY_BIND=0.0.0.0) 时, relay 会把外部 Host 重写成受信权威,
#   若权威是 loopback → 特权方法对全网放行(fail-open) → 必须拒绝。
#   即: 绑全网 + loopback 权威 = 拒绝启动; 想绑全网必须给真实 IP 权威,
#   且应外挂认证/安全插件(如 dsh-mobile) —— dsh 自身零认证。
#   (注意: 证书 SAN 需要 DSH_LAN_IP 为真实 IP, loopback 会生成非法 IP SAN)
# ---------------------------------------------------------------------------
is_loopback() { # 检测 host 部分是否 loopback (含 IPv6 [::1] 方括号形式, review L1)
  case "${1%%:*}" in
    localhost|127.*|::1|"["*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# HEADLESS 模式 (DSH_MODE=headless): 自动化测试单任务
#   entrypoint 确保测试 profile + 自带的第三方插件就绪, 然后 exec 透传
#   `dsh --profile <DSH_TEST_PROFILE> <任务...>` 跑完退出。
#   headless 不做 TLS/relay/网络访问→不需要 DSH_LAN_IP, 故在 S1 校验之前返回。
#   首次启动(数据卷空)自动 seed 测试 profile 源码 + 用 /plugs 修复版 tgz pnpm 安装。
#   headless CLI 不经过 web 访问层 → 完全不需要 access token。
# ---------------------------------------------------------------------------
if [ "$DSH_MODE" = "headless" ]; then
  export OLLAMA_API_KEY="${OLLAMA_API_KEY:-ollama-local}"
  export B70_API_KEY="${B70_API_KEY:-local-b70}"
  # dsh 的凭据层只检查 key "是否存在", 不校验其真伪。headless 测试不访问云端,
  # 故给一个占位值即可越过 MISSING_CREDENTIAL, 让 dsh 走完 provider 路由构建。
  # (凭据层之后的失败才是真实诊断: 自定义 provider → TRANSPORT; 官方路由 → AUTH)
  export DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY:-test-dummy}"
  # compaction 自动调优: DSH_TRIM_AUTO_TUNE 已在 entrypoint 顶部统一设默认(true),
  # headless/web 共用, 环境变量优先于 profile 配置。
  mkdir -p "$DSH_HOME"
  if [ -z "$DSH_TEST_PROFILE" ]; then
    echo "[entrypoint] ❌ DSH_MODE=headless 但未指定 DSH_TEST_PROFILE(要跑的 profile 名)。" >&2
    exit 1
  fi
  PROFILE_DIR="$DSH_HOME/profiles/$DSH_TEST_PROFILE"
  # 整个 headless 生命周期(seed/install/run)统一以 node 用户执行, 避免 root/node 属主混乱
  ensure_node_home() { mkdir -p /home/node 2>/dev/null; chown -R 1000:1000 /home/node 2>/dev/null || true; }
  # 可写数据目录: 插件的 SQLite DB/web-search-pro 等默认写到 $DSH_HOME/data/(见其 defaultDbPath)。
  #   bind-mount 卷根通常是 root 属主, node 用户建不了 data → 提前建并给 node。
  ensure_data_dir() { mkdir -p "$DSH_HOME/data" 2>/dev/null; chown -R 1000:1000 "$DSH_HOME/data" 2>/dev/null || true; }
  if [ ! -f "$PROFILE_DIR/package.json" ]; then
    # seed: 以 node 用户建 profile + 拷模板(避免 root 属主)
    if [ -d "/opt/dsh-headless-profile" ]; then
      log "headless: 初始化测试 profile '$DSH_TEST_PROFILE' (首次启动? 卷空 or 缺插件)..."
      ensure_node_home
      ensure_data_dir
      runuser -u node -- sh -c "mkdir -p '$PROFILE_DIR' && cp -r /opt/dsh-headless-profile/. '$PROFILE_DIR/'" 2>&1
      log "  seeded profile 源码 → $PROFILE_DIR (node 用户)"
    else
      echo "[entrypoint] ❌ headless: 测试 profile '$DSH_TEST_PROFILE' 缺 package.json(且无 /opt/dsh-headless-profile 模板可 seed)。" >&2
      exit 1
    fi
  fi
  # 检查 + 安装插件依赖(通用函数)
  ensure_profile_plugins "$PROFILE_DIR" || true
  log "headless: exec dsh --profile '$DSH_TEST_PROFILE' $*"
  exec runuser -u node -- env DSH_HOME="$DSH_HOME" HOME=/home/node \
    dsh --profile "$DSH_TEST_PROFILE" "$@"
fi

# relay 绑定范围: 默认 loopback(安全默认, v7)。要开放全网需显式 DSH_RELAY_BIND=0.0.0.0。
RELAY_BIND="${DSH_RELAY_BIND:-127.0.0.1}"
if is_loopback "$RELAY_BIND"; then
  # 仅本机可达: loopback 权威语义自洽, 不需要 DSH_LAN_IP
  DSH_LAN_IP="${DSH_LAN_IP:-127.0.0.1}"
  DSH_TRUSTED_AUTHORITY="${DSH_TRUSTED_AUTHORITY:-127.0.0.1:${DSH_WEB_PORT}}"
  log "relay 绑 loopback($RELAY_BIND): 仅本机可达, 权威=$DSH_TRUSTED_AUTHORITY"
else
  # 开放全网: 必须有真实 IP 权威(拒绝绑定全网却用 loopback 权威的组合)
  if [ -z "$DSH_LAN_IP" ] || is_loopback "$DSH_LAN_IP"; then
    echo "[entrypoint] ❌ DSH_RELAY_BIND=$RELAY_BIND(全网) 但 DSH_LAN_IP='${DSH_LAN_IP}' 未设置或为 loopback。" >&2
    echo "   绑全网必须提供真实的 DSH_LAN_IP 作为证书 SAN 与受信权威，拒绝启动。" >&2
    echo "   请在 .env 设置 DSH_LAN_IP=部署机实际局域网 IP;" >&2
    echo "   或改回安全默认 DSH_RELAY_BIND=127.0.0.1(仅本机访问)。" >&2
    exit 1
  fi
  # 直接 docker run / NAS GUI 不会像 compose 那样预填受信权威; 这里给与非 loopback 绑定一致的默认值
  DSH_TRUSTED_AUTHORITY="${DSH_TRUSTED_AUTHORITY:-${DSH_LAN_IP}:${DSH_WEB_PORT}}"
  if is_loopback "$DSH_TRUSTED_AUTHORITY"; then
    echo "[entrypoint] ❌ DSH_TRUSTED_AUTHORITY($DSH_TRUSTED_AUTHORITY) 是 loopback, 但 relay 绑全网。拒绝启动。" >&2
    exit 1
  fi
  echo "[entrypoint] ⚠ relay 绑全网($RELAY_BIND) —— 能连到 ${DSH_HTTPS_PORT} 的主机都可访问 dsh web 登录入口" >&2
  echo "   (dsh web 为单用户 token 认证。请务必外挂认证/安全插件(如 dsh-mobile), 并用防火墙限制来源, 见 README 安全节)。" >&2
fi

# 对外公布给浏览器的登录 URL(会携带 ?token=...)。dsh web 日志打印的入口链接使用它:
#   - relay 绑 loopback(本机或 SSH 转发访问) → https://localhost:<HTTPS_PORT>/
#   - relay 绑全网(局域网直连)              → https://<DSH_LAN_IP>:<HTTPS_PORT>/
#   - 可用 DSH_PUBLIC_URL 覆盖(如反向代理/域名/其它协议)，需与证书和受信主机匹配。
if is_loopback "$RELAY_BIND"; then
  _public_host="localhost"
else
  _public_host="$DSH_LAN_IP"
fi
DSH_PUBLIC_URL="${DSH_PUBLIC_URL:-https://${_public_host}:${DSH_HTTPS_PORT}/}"
log "对外登录 URL 前缀: ${DSH_PUBLIC_URL}"

# 默认 agent provider envs (llama.cpp/vLLM 端点不校验 key 值, 但 dsh 依此做凭据存在性检查)
export OLLAMA_API_KEY="${OLLAMA_API_KEY:-ollama-local}"
export B70_API_KEY="${B70_API_KEY:-local-b70}"
# 同上: 未传入时给占位值, 越过 dsh 的凭据存在性检查(值真伪不影响该检查)。
# 注意: 这让"忘记传 key"不再表现为 MISSING_CREDENTIAL, 而是更靠后的
#       AUTH(官方路由) / TRANSPORT(自定义 provider) —— 若要保留清晰诊断, 显式传空串。
export DEEPSEEK_API_KEY="${DEEPSEEK_API_KEY:-test-dummy}"

mkdir -p "$DSH_HOME"

TLS_DIR="$DSH_HOME/tls"
CERT_PEM="$TLS_DIR/cert.pem"
KEY_PEM="$TLS_DIR/key.pem"
SERVER_PEM="$TLS_DIR/server.pem"   # relay 需要 cert+key 合并

# ---------------------------------------------------------------------------
# 1) TLS 证书准备
#    规则:
#      - 三者齐全 (cert.pem + key.pem + server.pem)  -> 复用 (既有已导入的旧证书)
#      - 只有 cert.pem + key.pem, 无 server.pem       -> 由前两者合并生成 server.pem
#      - 全无                                     -> 自动生成新自签证书 (含 LAN IP + localhost SAN)
# ---------------------------------------------------------------------------
generate_cert_linux() {
  # 自签证书 SAN (dsh GUI 是 SecureContext: 需 HTTPS + 受信 SAN)
  #  loopback 权威时用 DNS:localhost(避免非法 IP:localhost SAN, review N2); 否则用真实 IP
  if is_loopback "$DSH_LAN_IP"; then
    local san="DNS:localhost"
  else
    local san="IP:${DSH_LAN_IP},DNS:localhost"
  fi
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$KEY_PEM" -out "$CERT_PEM" -days 825 \
    -subj "/CN=dsh-gui" \
    -addext "subjectAltName=${san}"
  # 合并为 relay 用的 server.pem (cert 在前 key 在后)
  cat "$CERT_PEM" "$KEY_PEM" > "$SERVER_PEM"
  log "🔐 已自动生成新自签证书 → $TLS_DIR (SAN: ${san})"
}

mkdir -p "$TLS_DIR"
if [ -f "$CERT_PEM" ] && [ -f "$KEY_PEM" ] && [ -f "$SERVER_PEM" ]; then
  log "✔ 复用现有证书 (cert/key/server.pem 齐全): $TLS_DIR"
elif [ -f "$CERT_PEM" ] && [ -f "$KEY_PEM" ]; then
  log "✔ 发现导入的 cert.pem+key.pem, 合并生成 server.pem ..."
  cat "$CERT_PEM" "$KEY_PEM" > "$SERVER_PEM"
  log "   server.pem 已生成"
else
  log "⚠ 无证书, 自动生成新自签证书 ..."
  generate_cert_linux
fi
# chown 需 root 权限(entrypoint 以 root 运行才有)。降权后的工作进程(node)才能读证书。
# ⚠️ DSH_RUN_UID/GID 只决定数据/证书 chown 目标, 不改运行时 uid(永远是镜像内 node 用户=1000)。
#   仅当你在 Dockerfile 改了 node 用户 uid 时才需要设它们; 否则保持默认 1000:1000(review K1)。
: "${DSH_RUN_UID:=1000}" "${DSH_RUN_GID:=1000}"   # set -u 安全默认
chmod 600 "$KEY_PEM" "$SERVER_PEM" 2>/dev/null || true
chown "$DSH_RUN_UID:$DSH_RUN_GID" "$CERT_PEM" "$KEY_PEM" "$SERVER_PEM" 2>/dev/null || true
# 降权(非root)工作进程需能写 dsh 运行时数据目录。既有 root 属主目录(旧部署产物)需归给运行用户。
#   ⚠️ 不无条件 chown(C1/T2 修复): **仅接管 root(0) 属主的遗留产物**——绝不碰其它 uid
#   的宿主用户数据目录(.credentials.yaml 等由宿主用户所有时不能改成 1000:1000)。
#   已属运行用户(或其它非 root uid)的一律不动, 也省下对大型 sessions/ 的无谓递归 chown。
ensure_owned_by_process() { # $1=路径; 仅当属主为 root 时 chown 给运行用户
  [ -z "$1" ] && return 0
  local owner
  owner=$(stat -c %u "$1" 2>/dev/null || echo "")
  if [ "$owner" = "0" ]; then
    chown -R "$DSH_RUN_UID:$DSH_RUN_GID" "$1" 2>/dev/null || true
  fi
}
for sub in sessions storages integrations profiles; do
  [ -e "$DSH_HOME/$sub" ] && ensure_owned_by_process "$DSH_HOME/$sub"
done
ensure_owned_by_process "$DSH_HOME/settings.yaml"
ensure_owned_by_process "$DSH_HOME/.credentials.yaml"
# 工作区卷(容器内 /workspace): 全新部署时 docker 自动创建 root:root 0755,
# 降权的 node(uid 1000) 对 /workspace 建工作区/写数据会失败, 故一并接管(仅当 root 属主)
# 注: 写死 /workspace(compose 挂载点即硬编码 /workspace, 无 DSH_WORKSPACE_ROOT 旋钮; review E1)
ensure_owned_by_process /workspace
# $DSH_HOME 根本身: 也仅当属主为 root 时接管(与子路径一致, review T2)
owner=$(stat -c %u "$DSH_HOME" 2>/dev/null || echo "")
if [ "$owner" = "0" ]; then
  chown "$DSH_RUN_UID:$DSH_RUN_GID" "$DSH_HOME" 2>/dev/null || true
fi
log "运行数据所有权检查完成 (仅接管 root 属主的遗留产物, 不改动其它 uid 宿主数据)"

# ---------------------------------------------------------------------------
# 1.5) Web 模式: 扫描所有 profile, 自动补装缺失的插件依赖
#   用户自建的 profile(如含 dsh-browser/web-search-pro)首次启动时
#   node_modules 不存在 → 自动 pnpm install。之后复用卷跳过。
#   注意: 只对能在镜像 /plugs/ 里找到的 file: 依赖离线可用; 其余走 registry。
# ---------------------------------------------------------------------------
if [ -d "$DSH_HOME/profiles" ]; then
  for pf in "$DSH_HOME/profiles"/*/; do
    [ -f "$pf/package.json" ] || continue
    pname=$(basename "$pf")
    log "web: 检查 profile '$pname' 插件依赖..."
    ensure_profile_plugins "${pf%/}" || true
  done
fi

# ---------------------------------------------------------------------------
# 1.6) 首次启动注入全局 AGENTS.md(v7): 容器内所有 dsh 会话自动带上这些规则。
#   dsh 原生读取 $DSH_HOME/AGENTS.md 作为用户全局指令(注入每个会话), 故写在这里
#   即"开箱即生效", 用户无需自行配置。
#   语义: **仅在文件不存在时写入** —— 已存在则完全不动, 用户可自由改写/追加;
#         想恢复出厂规则就删除该文件再重启容器。
# ---------------------------------------------------------------------------
AGENTS_MD="$DSH_HOME/AGENTS.md"
if [ ! -f "$AGENTS_MD" ]; then
  log "首次启动: 注入全局 AGENTS.md → $AGENTS_MD"
  cat > "$AGENTS_MD" <<'AGENTS_EOF'
# User-global instructions

This is `$DSH_HOME/AGENTS.md` — the user-global instruction file that dsh injects into
every session. It is seeded by the container entrypoint on first start; edit it freely.

## Temporary files: relative paths only

Temporary files MUST be written to a **relative path inside the session workspace**.

Absolute paths are **forbidden** — this explicitly includes `/tmp` and `/workspace`.
Scratch output, intermediate artifacts, downloaded evidence, and anything a later step
must read belong in a relative directory under the current working directory:

```bash
mkdir -p .tmp && cmd > .tmp/intermediate.json
```

Use a directory the project already gitignores (`.tmp/`, `.work/`, or similar).
`/tmp` is not durable: it is not shared between tool calls, is invisible to processes
started later, and does not survive the container. If an artifact must outlive the
command that produced it, write it under the workspace by relative path.
AGENTS_EOF
  chown "$DSH_RUN_UID:$DSH_RUN_GID" "$AGENTS_MD" 2>/dev/null || true
  log '  ✓ 已注入(含"临时文件只用相对路径"规则)'
else
  log "AGENTS.md 已存在, 保留用户版本(不覆盖): $AGENTS_MD"
fi

# ---------------------------------------------------------------------------
# 2) 启动 TLS relay + dsh web 双进程, 互相看护
# ---------------------------------------------------------------------------
# RELAY_BIND 已在启动校验段决定(默认 127.0.0.1, 安全默认 v7)
log "启动 TLS relay  https://${RELAY_BIND}:${DSH_HTTPS_PORT} -> http://127.0.0.1:${DSH_WEB_PORT} (trusted-as ${DSH_TRUSTED_AUTHORITY})"
runuser -u node -- node /usr/local/bin/dsh-tls-relay.js \
  "$RELAY_BIND" "$DSH_HTTPS_PORT" "$SERVER_PEM" \
  127.0.0.1 "$DSH_WEB_PORT" "$DSH_TRUSTED_AUTHORITY" &
RELAY_PID=$!

log "启动 dsh web  http://127.0.0.1:${DSH_WEB_PORT}  (provider 默认经 DSH_HOME settings)"
runuser -u node -- env DSH_HOME="$DSH_HOME" dsh web \
  --no-open \
  --host 127.0.0.1 \
  --port "$DSH_WEB_PORT" \
  --public-url "$DSH_PUBLIC_URL" \
  --trusted-host "${DSH_LAN_IP}:${DSH_HTTPS_PORT}" \
  --trusted-host "${DSH_LAN_IP}:${DSH_WEB_PORT}" \
  --trusted-host "127.0.0.1:${DSH_WEB_PORT}" &
DSH_PID=$!

# 信号处理: 任一挂掉重启 (看护循环)
trap 'log "收到信号, 退出"; kill $RELAY_PID $DSH_PID 2>/dev/null; exit 0' TERM INT

# 看护循环 (review W1 修复): 带连续失败计数。进程秒崩时(如配置错误)停止自动重启,
#   交由 compose restart policy 重建, 避免无限刷日志。
#   注意: 重启路径必须用内联 &+$! 捕获 PID——不能用 `$(start_dsh)` 命令替换,
#   (后台子进程继承命令替换管道的写端, 常驻进程永不关闭 stdout → 永久阻塞)。
declare -a FAIL_COUNT=()
DECAY_LIMIT=20        # 连续失败达此数 → 判定"持久性崩溃", 停止自动重启

while true; do
  if ! kill -0 $DSH_PID 2>/dev/null; then
    log "⚠ dsh web 挂了, 重启 ..."
    runuser -u node -- env DSH_HOME="$DSH_HOME" dsh web \
      --no-open --host 127.0.0.1 --port "$DSH_WEB_PORT" \
      --public-url "$DSH_PUBLIC_URL" \
      --trusted-host "${DSH_LAN_IP}:${DSH_HTTPS_PORT}" \
      --trusted-host "${DSH_LAN_IP}:${DSH_WEB_PORT}" \
      --trusted-host "127.0.0.1:${DSH_WEB_PORT}" &
    DSH_PID=$!
    FAIL_COUNT[0]=$(( ${FAIL_COUNT[0]:-0} + 1 ))
  else
    FAIL_COUNT[0]=0   # 健康时清零
  fi
  if ! kill -0 $RELAY_PID 2>/dev/null; then
    log "⚠ TLS relay 挂了, 重启 ..."
    runuser -u node -- node /usr/local/bin/dsh-tls-relay.js \
      "$RELAY_BIND" "$DSH_HTTPS_PORT" "$SERVER_PEM" \
      127.0.0.1 "$DSH_WEB_PORT" "$DSH_TRUSTED_AUTHORITY" &
    RELAY_PID=$!
    FAIL_COUNT[1]=$(( ${FAIL_COUNT[1]:-0} + 1 ))
  else
    FAIL_COUNT[1]=0
  fi
  # 任一侧持续秒崩 → 判定持久性故障, 停止内部重启(交 restart policy / 人工)
  if [ "${FAIL_COUNT[0]:-0}" -ge "$DECAY_LIMIT" ] || [ "${FAIL_COUNT[1]:-0}" -ge "$DECAY_LIMIT" ]; then
    log "❌ 检测到持久性崩溃(连续 ${DECAY_LIMIT}+ 次)。停止自动重启工作集。"
    log "   保留容器 alive; 请检查日志找根因, 或由 compose restart policy 重建。" >&2
    # 等闲置, 不无限刷
    sleep 60
    FAIL_COUNT=(0 0)   # 重置, 给外部重启机会
    continue
  fi
  sleep 5
done