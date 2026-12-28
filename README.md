# DeepSeek Harness (dsh) 容器化部署

把 dsh(DeepSeek Harness agent)打包成 Docker 镜像，上游为官方 npm 包。

> ⚠️ 本仓库不含真实内网 IP/密钥（`.env.example` 与代码示例中的 `192.168.1.1` 是通用占位地址）。
> 部署时 `cp .env.example .env`，填**你自己的**版本号与路径。

## 🚀 快速开始

> **平台要求：仅 Linux**（`network_mode: host` 依赖 Linux 语义，macOS/Windows 会静默失效，见安全章）。

```bash
cp .env.example .env     # 必填: DSH_VERSION + DSH_DATA_DIR + DSH_WORKSPACE_DIR
docker compose up -d     # 启动(默认仅本机可访问)
```

> `DSH_VERSION` 为强制项: 不填则 compose 直接报错。**刻意不设默认值**——默认值会静默过期，
> 构建出与预期不符的镜像（曾出现 Dockerfile/compose/.env 三处版本漂移）。
>
> relay 默认只绑 `127.0.0.1`（仅本机）。要开放给局域网/全网**必须**显式 `DSH_RELAY_BIND=0.0.0.0`
> 并外挂安全插件，见[开放局域网访问](#-开放局域网访问可选)。

## 🧱 镜像构建与上游绑定

- **上游源 = 唯一 npm 包** `@deepseek-ai/dsh`(自包含, 无需 GitHub 源码/asset)
- **版本必须显式指定**（`DSH_VERSION` build-arg，无默认值）:
  ```bash
  docker build --build-arg DSH_VERSION=0.2.1-rc.2 .
  ```
  不传该参数 → 构建期立刻报错（fail-fast），不会产出坏镜像。
- 版本号的**唯一权威来源 = `.env` 的 `DSH_VERSION`**；CI 从 Dockerfile 读取该参数作为镜像 tag。
- 镜像 tag 直接用 npm 版本号 (如 `0.2.1-rc.2`, `latest`)
- 发布到 repo-scoped `ghcr.io/snailium/dsh-container/dsh` (跟随仓库: 公开仓库→镜像公开; 也可 Web UI 单独改成 private)

### 自动更新 (GitHub Actions)
`.github/workflows/update.yml` 的版本来源是 **Dockerfile 里的 `ARG DSH_VERSION`**（不再轮询 npm）:
- 升级 = 手动 bump `ARG DSH_VERSION` → 提交 → CI 重建镜像并推 ghcr
- `push` 到 master 只跑测试不推镜像；`schedule`(6h)/手动触发才构建并推送
- 部署机 `docker compose pull && docker compose up -d` 即升级

## 🌐 HTTPS 端口通用 env 化 (避免端口冲突)

| 环境变量 | 默认 | 说明 |
|---|---|---|
| `DSH_VERSION` | **必填** | 上游 dsh npm 版本。**无默认，缺失即报错** |
| `DSH_WEB_PORT` | 3080 | dsh web HTTP 监听端口 |
| `DSH_HTTPS_PORT` | 8443 | HTTPS(TLS relay)访问端口 |
| `DSH_RELAY_BIND` | `127.0.0.1` | relay 绑定地址。默认仅本机；`0.0.0.0` = 开放全网（须配 LAN_IP + 外挂安全插件） |
| `DSH_LAN_IP` | 绑全网时必填 | 部署机局域网 IP (证书 SAN + 受信权威)。绑 loopback 时可留空 |
| `DSH_TRUSTED_AUTHORITY` | `{LAN_IP 或 127.0.0.1}:{WEB_PORT}` | relay 把外部 Host 重写成的受信权威。独立可配 |

改 HTTPS 端口(避开冲突): 编辑 `.env`
```bash
echo "DSH_HTTPS_PORT=8444" >> .env
docker compose up -d
```
访问地址相应变成 `https://<你的DSH_LAN_IP>:8444`。

## 🔓 开放局域网访问(可选)

**默认只绑 loopback（仅本机）。** 想让局域网/WARP 访问，需要理解三层风险：

1. **dsh 自身零认证**——任何能连到 `DSH_HTTPS_PORT` 的主机都能驱动 agent（读写文件、执行命令）。
   dsh ≥0.1.2 的 access token 只防"随手访问"，不是多用户认证。
2. **relay 会把外部 Host 重写成受信权威**——这是让 GUI 与 dsh 特权方法正常协作的机制，
   也因此**绑全网 + loopback 权威 = 特权方法对全网放行**。entrypoint 对此 fail-closed 拒绝启动。
3. **必须外挂安全插件**。`network_mode: host` + 全网 bind 时，请同时部署认证网关类插件，
   例如 **`dsh-mobile`**（webServer 网关）；仅靠防火墙不够。

```bash
# .env
DSH_RELAY_BIND=0.0.0.0
DSH_LAN_IP=192.168.1.10        # 你的实际局域网 IP(必填)
DSH_WORKSPACE_DIR=/srv/dsh-ws
```
```bash
# 同时用防火墙限制来源(示例: 只放行本网段到 8443)
sudo ufw allow proto tcp from 192.168.1.0/24 to any port 8443
```

> 安全默认的代价：绑 loopback 时**远程浏览器无法直接访问**。需要远程访问又不想开放全网时，
> 优先考虑 SSH 端口转发（`ssh -L 8443:127.0.0.1:8443 <host>`）而不是绑全网。

## 🔐 TLS 证书 (数据卷内自动管理)

**证书放在数据卷 `/dsh-home/tls/`, 不属于镜像。** 启动时 entrypoint 处理:

| 现状 | 行为 |
|---|---|
| `cert.pem`+`key.pem`+`server.pem` 齐全 | 直接复用 |
| 只有 `cert.pem`+`key.pem` (导入的旧证书) | 自动合并生成 `server.pem` |
| 全无 | 自动生成新自签证书 (含 `DSH_LAN_IP` + localhost SAN) |

### 导入现有证书
把已有 CA/自签证书拷进数据卷 tls 目录即可(重启容器生效):
```bash
cp my-cert.pem <数据卷>/tls/cert.pem
cp my-key.pem  <数据卷>/tls/key.pem
rm -f <数据卷>/tls/server.pem      # 让 entrypoint 重新合并
docker compose restart dsh
```
> 自签证书需要浏览器「继续前往」例外一次(CN+SAN=IP, Chrome 会记住)。

## 💾 数据卷映射

dsh 有三个东西要挂，缺一不可（尤其工作区）：

| 数据 | 宿主路径(.env 填) | 容器内 | 说明 |
|---|---|---|---|
| 设置/数据根 | `$DSH_DATA_DIR` | `/dsh-home` | `$DSH_HOME`: settings.yaml、profiles/cordis.patch.yml、.credentials.yaml、sessions、storages、integrations、tls |
| **工作区** ⚠️ | `$DSH_WORKSPACE_DIR` | `/workspace` | 宿主工作区目录挂到容器内固定 `/workspace`。dsh 核心的工作区由 UI 显式新建（`create<path>` 指定目录），容器内从 `/workspace` 建工作区即可。挂载解耦：换宿主路径不改容器 |
| TLS 证书 | `<$DSH_DATA_DIR>/tls` | `/dsh-home/tls` | 见上节, entrypoint 自动管理 |

> ⚠️ **工作区挂载**：本镜像固定把 `$DSH_WORKSPACE_DIR` 挂到容器内 `/workspace`，`WORKDIR=/workspace`。要用工作区就在 UI 里新建工作区、目录选容器内的 `/workspace`（或其子目录）。统一挂载的好处是宿主路径与容器内路径解耦——换宿主目录时只需改 `.env` 的 `DSH_WORKSPACE_DIR`，容器和会话路径都不用动。
>
> **关于会话与工作区**：dsh 核心会按会话 header 固化的 `cwd`(+ `realpath`) 派生工作区归属；换工作区路径会**让旧会话落到 Ungrouped**（数据不丢、UI 分组错位）。若需把旧工作区上的会话迁移到新路径，见仓库内 [session-migration.md](session-migration.md)。

配置 = bind-mount 整块 `harness-home` → 升级只换镜像, 数据永不丢。

## 🤖 自动化测试 (headless) — 推荐形态

> **这个容器化 dsh 的主要用途是自动化测试**（如 B70 每次更新后端后的 agent 测试）。生产使用建议裸机部署；容器作为**隔离测试 harness**最方便。

**核心结论：headless CLI 完全不受 dsh 0.1.2 的 access-token 影响**——headless 模式跑单任务走 CLI 独立通道，不经 web 访问层，**零 token、零认证**，天然适合自动化测试。

### 用法: DSH_MODE=headless

```bash
# 创建一个测试 DSH_HOME 卷(首次会自动 seed headless profile + 装 web 搜索插件)
mkdir -p /home/user/dsh-test-home
# settings.yaml: 声明被测 provider + 默认模型(按你的后端填)
#   例: llm-pi-ai.providers.<name> + agent-default-model 指到它(或用 --patch 覆盖)

# 跑一个 headless 单任务 (用默认 entrypoint, 非 docker run --entrypoint dsh)
docker run --rm --network host \
  -v /home/user/dsh-test-home:/dsh-home \
  -e DSH_MODE=headless -e DSH_TEST_PROFILE=headless_wsp \
  -e DSH_HOME=/dsh-home -e HOME=/root \
  <image> --patch /dsh-home/patch.yml "你的测试任务"
# 首次启动: 自动 seed profile + pnpm 装插件 → 跑任务。之后复用卷每次跳过安装直接跑。
# headless 不需要 DSH_LAN_IP(不做网络访问), 也不起 relay/TLS。
```

- `DSH_MODE=headless` + `DSH_TEST_PROFILE`(默认模板建于 `headless_wsp`) → entrypoint 自动确保 profile + 插件就绪后 `exec dsh --profile <p> <任务>`
- 首次启动自动安装自带插件; 数据卷复用后跳过
- `--patch` 覆盖默认模型/provider(或写 DSH_HOME/settings.yaml)

### 🎛️ Compaction 自动调优 (headless 默认开启)

**问题**: dsh 的压缩触发点是

```
threshold = floor(min(W × ratio, (W − R) − headroom))
```

`headroom` 默认 **65536**, 而它在 `W < ~370k` 时总是比 `W × ratio` 小 → `min()` 选中
headroom 项, **触发点被压低**。实测 `W=131072, R=16384`:

```
min(131072×0.8 = 104857, 49152) = 49152   →  37.5%   (期望 80%)
```

**做法**: `dsh-command-context-trim` 自带调优能力 —— 首次 idle 时读出各路由的**真实窗口**,
把 `headroomTokens` 归零(让 ratio 说了算)并写入每路由 `modelPolicy`, 结果**持久化到
profile 的 `cordis.patch.yml`**, 后续启动直接复用。entrypoint 在容器级默认设
`DSH_TRIM_AUTO_TUNE=true`(headless/web 共用, 环境变量优先于 profile 配置)。

```
context-trim: auto compaction tune: Retuned compaction-basic (headroomTokens, maxTokens,
modelPolicies, thresholdRatio). ... the value is persisted in the profile patch for later boots.
```

| 环境变量 | 默认 | 说明 |
|---|---|---|
| `DSH_TRIM_AUTO_TUNE` | `true`(容器级) | `0` 关闭。接受 `1/true/yes/on` 与 `0/false/no/off`。entrypoint 顶部统一设默认, headless/web 共用 |
| `DSH_TRIM_PRUNER` | `auto`(容器级) | 工具结果 pruner 阈值: `auto`=按路由推导(`max(8192, min(32768, (window−maxTokens)×2))`), `0`=不动 dsh stock pruner, 正整数=固定字符数。小窗口下避免整文件读被剪成头尾 |

> 目标比例等其余调优参数没有 env 入口, 只能走 profile 配置(插件 `config` 里的
> `compactionTargetRatio`, 默认 `0.8`)。

> ℹ️ **调优需要 profile 声明后端路由**(能读到 `contextWindow`/`maxTokens`)。没声明时
> 插件跳过并说明原因 —— 这是刻意的: 一个偷偷依赖"假设窗口"的阈值比不调优更糟。

> ⚠️ **调优只修正阈值, 不改模型能力**。压缩仍跑在会话自己的卡上, 冷 prefill 的耗时特性
> 不变(见 `llm-session-routing` 的 209–372s 实测)。

### 🔑 凭据占位 (provider 加载必读)

**dsh 的凭据层只检查 key「是否存在」, 不校验其真伪。** 未传入时 entrypoint 会补占位值,
让 provider 路由能构建完成:

| 环境变量 | 未传入时的占位值 | 说明 |
|---|---|---|
| `DEEPSEEK_API_KEY` | `test-dummy` | 内置 `deepseek-official` 路由 |
| `B70_API_KEY` | `local-b70` | 本地 llama.cpp 端点 |
| `OLLAMA_API_KEY` | `ollama-local` | 本地 Ollama 端点 |

**显式传入的值 always 优先** —— 占位只在变量为空/未设时生效(`:-` 语义), 不会覆盖真实 key。

> ⚠️ **排查提示**: 占位值让「忘记传 key」不再表现为 `MISSING_CREDENTIAL`, 而是表现得更靠后的:
> - 内置官方路由 → `AUTH: ... api key ... is invalid`(请求真的发到了 DeepSeek 服务器)
> - 自定义 provider → `TRANSPORT: Connection error`(本地端点不校验 key)
>
> 看到这两类错误时, 先确认是不是占位值在起作用。**想要保留清晰的 `MISSING_CREDENTIAL` 诊断,
> 显式传空串** (`-e DEEPSEEK_API_KEY=`) 即可跳过占位。

### 自带插件 (vendor tgz 离线安装)

插件以 vendor tgz 形式烘焙进镜像 `/plugs/`，运行时离线安装（不依赖网络）。
全部来自 npm registry pack（官方发布），构建期不再需要本地打包。

**headless 测试 profile**（模板: `docker/headless-profile/`）首次启动自动安装:

| 插件 | 版本 | 来源 | 作用 |
|---|---|---|---|
| `@anweat/dsh-browser` | 0.3.2 | 本地兼容构建 | 浏览器服务(web-search-pro 的必需依赖; peer 含 >=0.4.0-rc.1 <0.4.1-0) |
| `dsh-web-search-pro` | 0.4.0 | 本地兼容构建 | 多引擎 web 搜索 + CLI 适配层/平台后端链(peer 含 >=0.4.0-rc.1 <0.4.1-0) |
| `dsh-repeat-tool-breaker` | 0.13.1 | 本地兼容构建 | 重复工具调用防护 + web_fetch_file 独立组件(curl 默认后端; peer 含 >=0.4.0-rc.1 <0.4.1-0) |
| `dsh-command-context-trim` | 0.9.2 | npm 官方发布 | 命令上下文修剪 + compaction 调优(分词器校准, 按路由 maxTokens 预留预算) |
| `dsh-llm-session-header` | 0.5.1 | npm 官方发布 | 按会话注入稳定路由头(x-opencode-session / X-SMG-Routing-Key) |

> **容器自带的 TLS relay 与 `dsh-relay` 插件是两回事**：容器用的是自己那份独立脚本
> （`dsh-tls-relay.js`），由 entrypoint 直接启动，**不依赖也不安装** `dsh-relay` 插件。
> 该插件需要 `webServer` 服务做注入点，且本仓库已不再内置它——如需在自建 web profile
> 里使用，请自行从 npm 安装。

**web 模式 profile**（用户自建）首次启动自动安装:
镜像 `/plugs/` 内可离线安装的 tgz（`dsh-mobile` 为 web 专用；另三个与 headless 表相同版本）:

| 插件 | 版本 | 来源 | 作用 |
|---|---|---|---|
| `@anweat/dsh-browser` | 0.3.2 | 本地兼容构建 | 浏览器服务（与 headless 同一份 tgz） |
| `dsh-web-search-pro` | 0.4.0 | 本地兼容构建 | 多引擎 web 搜索工具（与 headless 同一份 tgz） |
| `dsh-mobile` | 0.9.21 | 本地兼容构建 | 手机访问 harness(webServer 网关; **headless 不可用**, 无 webServer 会启动崩溃) |

> ⚠️ **dsh-mobile 是 web 模式专用**：它的 bundle 注入 `webServer` + `connection`，
> headless CLI 模式没有这两个服务 → 激活失败 → 启动崩溃。tgz 已烘焙进 `/plugs/`，
> 自建 web profile 时加一行依赖即可离线安装；headless 模板不装它。
> 它同时是[开放局域网访问](#-开放局域网访问可选)时推荐外挂的认证网关插件。

> **自动安装机制**：entrypoint 启动时扫描 `$DSH_HOME/profiles/` 下所有含 `package.json` 的 profile，
> 从 dependencies 提取包名（排除 `@deepseek-ai/dsh-*` 框架包），缺则自动 `pnpm install`。
> `file:` 依赖从镜像内 `/plugs/` vendor tgz 离线安装；非 `file:` 依赖走 npm registry。
> headless 和 web 模式共用同一套逻辑。

> **禁用内置 web search**：dsh-base 自带 `web-search-deepseek`（需要 DEEPSEEK_API_KEY）。
> 本镜像使用 `dsh-web-search-pro` 替代，因此 headless 模板的 `cordis.patch.yml` 已将其禁用。
> **web 模式自建 profile 时**，同样在 profile 目录下加 `cordis.patch.yml`：
> ```yaml
> - id: web-search-deepseek
>   disabled: true
> ```

> **更新插件**：修改 `docker/plugs/` 中的 tgz 文件 + `package.json` 的 `file:` 路径，重新构建镜像即可。
> tgz 用 `npm pack <pkg>@<version>` 从 registry 取（离线安装用 `--offline` 或先缓存）。

## 🔄 升级

```bash
cd <dsh-container 工程>
docker compose pull        # 拉新版镜像(CI 已构建推送)
docker compose up -d       # 重建容器, 数据卷原样复用
```

## 🛡️ 安全

### ⚠️ 先说清楚：全链路零认证（务必读）
**dsh 的 Web UI 和 relay 都没有登录认证。** 上游 fence 明确声明 "this fence is not an auth layer"。这意味着:
- **任何能连到 8443 的主机** 都能读取全部会话/对话内容, 并通过非特权方法**驱动 agent 执行**(agent 能读写工作区!)
- 本项目因此**默认只绑 loopback**（v7）：不配置就只在本机可达，远程连不上。
- 一旦你 `DSH_RELAY_BIND=0.0.0.0` 开放全网，防火墙、WARP/Mesh 访问隔离、IP 白名单
  以及**外挂认证插件**就是**唯一**的真实防线——不是摆设, 是必需的
- **禁止**把 8443 直接暴露到公网/不可信网络

### 强制防护(本项目已内置)
- **安全默认: relay 只绑 loopback** (v7): 默认 `DSH_RELAY_BIND=127.0.0.1`，仅本机可达。
  要开放全网必须显式 opt-in **且**配 `DSH_LAN_IP` **且**应外挂安全插件——见[开放局域网访问](#-开放局域网访问可选)
- **fail-closed 启动校验** (审查 S1): 绑全网 + 缺失/loopback 权威 = 拒绝启动，
  绝不把特权面对全网放行(fail-open)；`DSH_VERSION` 缺失同样直接报错
- **非 root 运行** (审查 H1): entrypoint(以 root 启动以管理证书/chown) 用 `runuser -u node` 降权启动 dsh/relay 工作进程, 进程属主为 node(uid 1000), 无 root 权限
- **chown 只接管 root 属主** (审查 T2/C1): 绝不改写其它 uid 的宿主数据目录
- **特权方法隔离**: dsh 的 `settings.*`/`credentials.*`/`host.pickDirectory`/`llm.discoverModels` 只认 loopback Host, 远程始终 403(改 Models 走配置驱动)
- image 内不烘焙任何密钥/配置; 全运行时挂卷

### 全局指令文件 (AGENTS.md)
首次启动时 entrypoint 会向数据卷注入 `$DSH_HOME/AGENTS.md`（dsh 的用户级全局指令，
会注入**每一个**会话）。开箱内容是一条工作区卫生规则：**临时文件只用相对路径**
（明确禁止 `/tmp` 与 `/workspace` 等绝对路径）。dsh 的 `/tmp` 不跨工具调用保留，
绝对路径产物会对后续步骤不可见。

> **已存在则不覆盖**：如果你自己维护 `$DSH_HOME/AGENTS.md`（或想改这条规则），
> entrypoint 完全不动它。想恢复出厂内容 → 删除该文件后重启容器。

### 建议的防火墙(ufw 示例, 默认拒绝入向)
```bash
# 只允许本机 web 端口 + 你实际需要访问的来源
sudo ufw default deny incoming
# 本机直接用
sudo ufw allow proto tcp from 127.0.0.1 to any port 3080,8443
# 局域网/WARP 来源(按需开启, 替换成你的网段/来源)
sudo ufw allow proto tcp from 192.168.1.0/24 to any port 8443
```
> 更严格的做法: 完全不开放 8443 到 LAN, 仅通过 WARP/Mesh(Cloudflare) 访问;
> 或保持默认的 `DSH_RELAY_BIND=127.0.0.1` 只在本机用（推荐）。

### 平台
- 仅 **Linux** (`network_mode: host` + relay 依赖 Linux 网络语义)。macOS/Windows Docker 的 host 网络语义不同, 会静默失效。

### 排查提示
- `settings.*` 远程 403 是**预期行为**(设计如此), 不是 bug——远程改 provider 走配置文件
- `DSH_TRUSTED_AUTHORITY` 若被你改成 entrypoint `--trusted-host` 列表外的值, 所有 LAN 流量会 403(fail-closed); 排查时先确认两者一致

## ⚠️ node 版本坑(已由镜像规避)

dsh 全局包绑定 node 版本, node20 会崩 `createZstdDecompress`。
本镜像锁定 **node:22**, 永不再踩——这是容器化的核心收益之一。
