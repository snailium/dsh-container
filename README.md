# DeepSeek Harness (dsh) 容器化部署

把 dsh（DeepSeek Harness agent）打包成 Docker 镜像。上游为 npm 包 `@deepseek-ai/dsh`；
默认运行 **web 模式**（浏览器 UI + TLS relay），也支持 **headless 模式**跑自动化测试/单任务。

> ⚠️ 本仓库不含真实内网 IP / 密钥（`.env.example` 与示例中的 `192.168.1.1` 是通用占位地址）。
> 部署时 `cp .env.example .env`，填**你自己的**版本号与路径。

## 🚀 快速开始

> **平台要求：仅 Linux**（`network_mode: host` 依赖 Linux 语义，macOS/Windows 会静默失效）。

```bash
cp .env.example .env
```

在 `.env` 里至少填这三项（都是必填，缺了 `docker compose` 会直接报错）：

```dotenv
DSH_VERSION=0.4.0-rc.2                    # 上游 dsh 版本；没有默认值
DSH_DATA_DIR=/home/user/dsh-home          # 宿主数据目录 → 容器 /dsh-home
DSH_WORKSPACE_DIR=/home/user/dsh-workspace  # 宿主工作区目录 → 容器 /workspace
```

然后启动：

```bash
docker compose up -d
```

- `DSH_VERSION`：必须显式指定（见[镜像构建与上游绑定](#-镜像构建与上游绑定)）；缺省直接报错，不会静默构建过期版本。
- 要强制用当前 Dockerfile 本地构建（而不是拉 `ghcr` 镜像）：`docker compose up -d --build`。
- 数据卷和工作区目录不存在时会自动创建；entrypoint 会把 root 属主目录接管给运行用户。
- 默认 relay 只绑 `127.0.0.1`（仅本机可访问）。要开放给局域网见[开放局域网访问](#-开放局域网访问可选)。
- **如果是没有本地浏览器的 headless 服务器、要给局域网其他机器提供 Web 服务**：首次启动前先在 `.env` 设
  `DSH_RELAY_BIND=0.0.0.0` 和 `DSH_LAN_IP=<服务器局域网 IP>`，然后从局域网机器的浏览器打开日志里的
  `https://<DSH_LAN_IP>:8443/?token=...`（见[首次设置 Web 第 0 步](#-首次设置-web登录--配模型--建工作区)）。
- **不用 compose，而是在 DSM Container Manager / Portainer 等 GUI 平台直接拉取镜像运行**：见
  [在 DSM Container Manager 等 GUI 平台部署](#-在-dsm-container-manager-等-gui-平台部署直接运行镜像)。
- 启动后按下一节做首次 Web 设置。

## 🖥️ 首次设置 Web（登录 → 配模型 → 建工作区）

> 适用于默认的 `DSH_MODE=web`。下面的 `dsh` 是 `docker-compose.yml` 里的服务名。

### 0. 选择访问方式（是否给局域网用）

dsh web 自身只监听容器内的 `127.0.0.1:3080`；对外访问统一走镜像内置的 **TLS relay**
（`docker/dsh-tls-relay.js` → 容器内 `/usr/local/bin/dsh-tls-relay.js`，由 entrypoint 启动），
入口是 `DSH_HTTPS_PORT`（默认 8443）。

| 场景 | `.env` 设置 | 首次登录地址（日志直接打印） |
|---|---|---|
| 本机浏览器，或从其它机器经 SSH 端口转发 | 默认 `DSH_RELAY_BIND=127.0.0.1` | `https://localhost:8443/?token=...` |
| **headless 服务器，局域网其他机器直接访问 Web** | `DSH_RELAY_BIND=0.0.0.0`、`DSH_LAN_IP=<服务器局域网 IP>` | `https://<DSH_LAN_IP>:8443/?token=...` |

局域网场景必须在启动前设好这两项（若之前已按默认启动过，改完 `.env` 后 `docker compose up -d`
重建容器即可；重启后 token 会变，取新日志里的）。同时用防火墙限制 `8443` 的来源（建议仅放行可信网段/管理机）。
多网卡、域名或反向代理等需要不同访问地址时，用 `DSH_PUBLIC_URL` 覆盖日志中的链接（证书需覆盖该地址）。
按[开放局域网访问](#-开放局域网访问可选)的说明，对外提供服务时应外挂认证/安全网关插件（如 `dsh-mobile`）。

### 1. 取得一次性登录链接

```bash
docker compose logs dsh | grep 'dsh web:' | tail -1
```

entrypoint 已通过 `--public-url` 把对外地址设为 relay 的 HTTPS 入口，所以日志会直接打印可用的登录链接：

```
dsh web: https://<host>:8443/?token=xxxxxxxx
```

- `<host>` 自动选择：默认 loopback 模式为 `localhost`（在本机浏览器打开，或经 SSH 转发后在本地浏览器打开）；
  局域网模式为 `DSH_LAN_IP`（局域网内任意机器直接打开）。
- 需要域名/反向代理等自定义入口时设 `DSH_PUBLIC_URL`（如 `https://dsh.example.lan:8443/`）；
  证书和受信主机需与该地址匹配。
- token 是**启动凭证**：每次 `dsh web` 进程启动都会生成新 token（容器重启/看护自愈后旧链接失效，
  重新从日志取最新一条）。不要把它发给别人。

### 2. 打开页面，接受自签证书

- 用日志里的完整链接打开页面；浏览器会提示证书不受信任（自签证书）→ 按提示继续访问
  （或事先导入自己的证书，见 [TLS 证书](#-tls-证书-数据卷内自动管理)）。
- token 校验通过后，dsh 会种下 `dsh-auth-*` Cookie（HttpOnly，有效期 30 天）。
  之后直接打开同一地址的根路径 `https://<host>:8443/` 即可，**不用再带 token**。
- Cookie 的签名密钥存放在数据卷 `$DSH_HOME/.credentials.yaml`，所以重启容器/镜像后已登录浏览器不会掉线；
  换浏览器或清 Cookie 后，用**最新** token 再登录一次即可。

> **token 和已登录浏览器等同于管理员凭证**，不要外传（详见[安全](#-安全)）。

### 3. 完成欢迎引导与登录（按需）

首次打开会进入欢迎/引导界面（"欢迎使用" → "开始设置" → 可选步骤 → "进入应用"），可以按需选择或跳过。

随后可能出现"开始使用"登录弹窗：

- 使用 **DeepSeek 官方模型**：登录 DeepSeek 账号，或点"添加 API Key"填 DeepSeek API Key；
- 使用**本地/自建模型端点**：可以关闭这个弹窗，到下一步在"设置 → 模型"里配置。

### 4. 配置模型（设置 → 模型）

在 **设置 → 模型**（Settings → Models）里配置至少一个可用模型：

- **内置目录的提供商**（OpenAI / Anthropic / Kimi 等）：
  "添加模型提供商" → "第三方模型提供商" → 选提供商 → 填 API Key → 保存。
- **自建 / 中转端点**（llama.cpp、vLLM、兼容 OpenAI / Anthropic / Gemini 协议的服务）：
  "添加模型提供商" → "自定义模型 API" → 填 API 地址、协议、API Key → "添加模型"，
  并填写模型 ID、**上下文窗口**、**最大输出 token 数**。

说明：

- 模型配置保存在数据卷 `$DSH_HOME` 中，重启容器或升级镜像不丢。
  在 UI 里填写的 API 密钥保存在 `$DSH_HOME/.credentials.yaml`（优先级高于环境变量）。
- **上下文窗口 / 最大输出 token 要如实填写**：compaction 触发点、工具结果裁剪阈值都依赖它们
  （见 [Compaction 自动调优](#compaction-自动调优)）。
- 也可以把凭据放进 `.env`（compose 已透传 `DEEPSEEK_API_KEY` / `OLLAMA_API_KEY` / `B70_API_KEY`，
  留空则用占位值），或用 `docker run -e` 传入。**在 Web UI 里填写是最省事、也是推荐的方式。**

### 5. 添加工作区

- 左侧栏点 **添加工作区**，选择/填写容器内的目录。
- 宿主 `DSH_WORKSPACE_DIR` 挂载在容器内的 `/workspace`：
  - 可以直接把 `/workspace` 作为工作区，或
  - 先在宿主机 `$DSH_WORKSPACE_DIR/` 下建好子目录（如 `project-a`），再选 `/workspace/project-a`。
- 目录必须**已存在**（dsh 不会自动创建）；在宿主机上 `mkdir` 即可。
- dsh 没有"默认工作区 = 当前目录"的机制，工作区需要在 UI 里显式添加；会话建在工作区之内。

### 6. 开始会话

点左侧 **新建会话**，在输入框的**模型选择器**里选中刚配置好的模型（或先设置默认模型），发送任务即可。

> 建议第一次先用一句简单任务验证模型连通性。模型没配对时通常会看到
> `MISSING_CREDENTIAL` / `AUTH` / `TRANSPORT` 类错误，见[排查提示](#排查提示)。

### 7. （可选）安装镜像自带的插件

镜像 `/plugs/` 里烘焙了 web 常用的插件（浏览器、web 搜索、重复工具调用防护、context trim、
session header、手机访问）。新数据卷的 `web` profile 默认只有基础 bundle，不会自动加载它们。
需要时在容器内把对应 tgz 加进 `web` profile，然后重启：

```bash
docker compose exec -u node -e HOME=/home/node dsh \
  dsh plugin --profile web add \
  file:/plugs/dsh-browser-0.3.2-dsh-0.4.0-rc.1.tgz \
  file:/plugs/dsh-web-search-pro-0.4.0.tgz \
  file:/plugs/dsh-repeat-tool-breaker-0.13.1.tgz \
  file:/plugs/dsh-command-context-trim-0.9.2.tgz \
  file:/plugs/dsh-llm-session-header-0.5.1.tgz \
  file:/plugs/dsh-mobile-0.9.21-dsh-0.4.0-rc.1.tgz
docker compose restart dsh
```

- 只装需要的几个就只列那几个。装好后重启 `dsh` 容器使新 bundle 生效。
- 装 `dsh-web-search-pro` 后，按[禁用内置 web search](#自带插件-vendor-tgz)把内置 `web-search-deepseek` 关掉。
- 这些 tgz 的版本/用途见[自带插件 (vendor tgz)](#自带插件-vendor-tgz)。
- 之后再次启动时 entrypoint 会检查 profile 依赖是否齐全，缺了自动 `pnpm install`。

## 🔑 远程访问（从另一台设备打开 Web）

默认只绑 loopback。已有部署的远程访问有两种做法；**headless 服务器首次部署直接给局域网用**见上面第 0 步。

**A. SSH 端口转发（推荐，不改变安全默认）**

```bash
ssh -L 8443:127.0.0.1:8443 <user>@<部署机>
```

然后在本地浏览器打开日志里的 `https://localhost:8443/?token=<最新token>`（登录后直接 `https://localhost:8443/`）。
token 在部署机上用 `docker compose logs dsh | grep 'dsh web:' | tail -1` 取。
本地 8443 被占用的话可换成 `-L 9443:127.0.0.1:8443`，但日志打印的仍是 8443，浏览器要手动把端口改成 9443。

**B. 开放局域网（见下节）**

```dotenv
DSH_RELAY_BIND=0.0.0.0
DSH_LAN_IP=192.168.1.10
```

重启后从局域网浏览器打开日志打印的 `https://192.168.1.10:8443/?token=<token>`。

## 🔓 开放局域网访问(可选)

**默认只绑 loopback（仅本机）。** 要让局域网/WARP 访问，需要显式打开，并理解以下风险：

1. **dsh 的登录是单用户 token 认证**：拿到启动 token 或已登录 Cookie 的人就是 owner，
   可以驱动 agent 读写文件/执行命令，也能改设置和凭据。它不是多用户权限系统。
2. **relay 会把外部 Host 重写成受信权威**：绑全网时必须给真实的非 loopback 权威；
   entrypoint 对「绑全网 + 缺少/loopback 的 `DSH_LAN_IP`（或 loopback 的 `DSH_TRUSTED_AUTHORITY`）」fail-closed 拒绝启动。
3. **对外（局域网）开放时，请务必外挂认证/安全网关插件（如 `dsh-mobile`），并用防火墙限制来源。**
   仅靠单用户 token 不适合暴露到不可信网络。

```dotenv
# .env
DSH_RELAY_BIND=0.0.0.0
DSH_LAN_IP=192.168.1.10        # 部署机实际局域网 IP（必须是非 loopback）
```

```bash
docker compose up -d
# 用防火墙限制来源（示例：只放行本网段到 8443）
sudo ufw allow proto tcp from 192.168.1.0/24 to any port 8443
```

> 不想开放全网又需要远程访问时，优先用上面的 SSH 端口转发，而不是绑全网。

## 🐳 在 DSM Container Manager 等 GUI 平台部署（直接运行镜像）

有源码时用仓库的 `docker-compose.yml` 最省事；如果只是在 DSM Container Manager、Portainer、Unraid
这类 GUI 里**直接拉取并运行已发布的镜像**，按下面填（不同平台字段名略有差异）。

### 1. 镜像

- `ghcr.io/snailium/dsh-container/dsh:latest`（建议固定到版本 tag，如 `0.4.0-rc.2`，
  或 revision tag `0.4.0-rc.2-<12位短SHA>`）。
- 若平台的 Registry 列表没有 `ghcr.io`，先添加 `ghcr.io`（公开镜像，无需登录），
  再拉取 `snailium/dsh-container/dsh:<tag>`；有些平台可直接在镜像名里填完整的 `ghcr.io/...`。

### 2. 关键设置

| 设置项 | 值 | 说明 |
|---|---|---|
| 网络（Network） | **host**（推荐；DSM 中为"使用与 Docker Host 相同的网络"） | 或 bridge + 发布 `8443/tcp`（见第 3 节） |
| 端口（仅 bridge 模式） | 宿主 `8443` → 容器 `8443/tcp` | host 网络不需要端口映射；**不要**发布 3080 |
| 卷 1 | `<NAS路径>/dsh-home` → `/dsh-home`（读写） | 数据根：配置/证书/会话/凭据 |
| 卷 2 | `<NAS路径>/dsh-workspace` → `/workspace`（读写） | 工作区根目录（可先留空） |
| 环境变量（必填） | `DSH_RELAY_BIND=0.0.0.0`、`DSH_LAN_IP=<NAS 的局域网 IP>` | 否则默认只监听 loopback，仅 NAS 本机可访问 |
| 环境变量（可选） | `DSH_HTTPS_PORT`（默认 `8443`）、`DSH_PUBLIC_URL`、`DEEPSEEK_API_KEY` 等 | 通常不用；模型 key 建议登录后在 Web UI 里填 |
| 重启策略 | 始终重启 / `unless-stopped` | 容器退出后自动拉起 |
| 入口点 / 命令 | **留默认/留空** | 不要覆盖 entrypoint：它还负责证书、chown、启动 relay 和看护 |
| 运行用户 | **默认 root** | entrypoint 先以 root 管理证书/属主，再降权到 uid 1000 跑工作进程；不要指定 run-as uid 1000 |
| 特权 / 能力 | 不需要 `privileged`，不需要额外 capabilities | |

- **不要设 `DSH_VERSION`**：现成镜像的 `DSH_VERSION` ENV 已烘焙在镜像里
  （compose 文件里的 `DSH_VERSION` 是本地构建时用的 build-arg）。
- **目录权限**：容器工作进程是 uid 1000（`node`）。entrypoint 只接管**属主为 root** 的目录；
  如果 NAS 上的目录属于其它 DSM 用户（例如 uid 1026 的 admin），先通过 SSH 改成 node 可写：
  ```bash
  sudo chown -R 1000:1000 /volume1/docker/dsh-home /volume1/docker/dsh-workspace
  ```
  并确认共享文件夹 ACL 允许该 uid 读写（或者让目录保持 root 属主，由 entrypoint 启动时接管）。
- 两个 NAS 目录需先在 File Station/控制面板里创建好，再在容器的"卷/文件夹"里分别挂到
  `/dsh-home` 和 `/workspace`。工作区可先留空，后续在 Web UI「添加工作区」里选 `/workspace` 或其子目录。

### 3. bridge 模式（平台不能选 host 网络时）

- 端口映射：宿主 `8443/tcp` → 容器 `8443/tcp`。
- **仍然要设** `DSH_RELAY_BIND=0.0.0.0` 和 `DSH_LAN_IP=<NAS 的局域网 IP>`。
- 不需要发布 3080（dsh web 只监听容器内的 `127.0.0.1:3080`，由 relay 转发）。

### 4. 防火墙与首次登录

- DSM → 控制面板 → 安全性 → 防火墙：放行 TCP `8443`，来源限制为可信局域网/管理网段。
- 启动后在 Container Manager 里查看容器**日志**，找到：
  ```
  dsh web: https://<NAS_IP>:8443/?token=<...>
  ```
  entrypoint 已把 `--public-url` 设为 `https://<DSH_LAN_IP>:8443/`，所以这条链接可以直接用。
- 在局域网机器浏览器打开该完整链接 → 接受自签证书 → dsh 设置登录 Cookie；
  之后去掉 token 打开 `https://<NAS_IP>:8443/` 即可。
- 模型、工作区、会话的设置与[首次设置 Web](#-首次设置-web登录--配模型--建工作区)第 3~7 步相同。
- 安全注意同[开放局域网访问](#-开放局域网访问可选)：单用户 token 不是多用户鉴权；
  按项目要求/建议外挂认证/安全插件（如 `dsh-mobile`），不要直接暴露公网。

### 5. 用 DSM「项目/Compose」部署（可选）

若用 Container Manager 的 Project（docker-compose）创建，且不想在 NAS 上放源码，可用下面最小
`docker-compose.yml`（只拉现成镜像，**没有 `build:`**）：

```yaml
services:
  dsh:
    image: ghcr.io/snailium/dsh-container/dsh:latest
    container_name: dsh
    restart: unless-stopped
    network_mode: host
    environment:
      DSH_RELAY_BIND: 0.0.0.0
      DSH_LAN_IP: 192.168.1.10        # 改成 NAS 的局域网 IP
      DSH_HTTPS_PORT: "8443"
      # DSH_PUBLIC_URL: https://dsh.example.lan:8443/   # 域名/反代时可选
      # DEEPSEEK_API_KEY: ""         # 建议在 Web UI 设置→模型 填写
    volumes:
      - /volume1/docker/dsh-home:/dsh-home
      - /volume1/docker/dsh-workspace:/workspace
```

- 仓库自带的 `docker-compose.yml` 含 `build:` 和 `DSH_VERSION` 构建参数，适合有源码/本地构建的场景；
  DSM Project 直接用它可能因缺构建上下文或参数而失败，用上面的纯镜像版本即可。
- 固定版本：把 `image:` 改成具体版本 tag 或 revision tag。
- 若用 bridge 网络：去掉 `network_mode: host`，加 `ports: ["8443:8443"]`。

## 🧱 镜像构建与上游绑定

- **上游源 = 唯一 npm 包** `@deepseek-ai/dsh`（自包含，无需 GitHub 源码/asset）。
- **版本必须显式指定**（`DSH_VERSION` build-arg，无默认值）：

  ```bash
  docker build --build-arg DSH_VERSION=0.4.0-rc.2 .
  ```

  不传该参数 → 构建期立刻报错（fail-fast），不会产出坏镜像。
- **CI 的版本权威来源是仓库根的 [`DSH_VERSION`](DSH_VERSION) 文件**；
  本地 `docker compose build` 用 `.env` 里的 `DSH_VERSION`。
- 镜像 tag：每次构建产出不可变 revision tag `<version>-<短SHA>`（如 `0.4.0-rc.2-<12位短SHA>`），
  同时更新浮动 tag `<version>` 和 `latest`。
- 发布到 repo-scoped `ghcr.io/snailium/dsh-container/dsh`（跟随仓库：公开仓库 → 镜像公开；也可在 Web UI 单独改成 private）。

### 自动更新 (GitHub Actions)

`.github/workflows/update.yml` 的版本来源是仓库根的 `DSH_VERSION` 文件（不再轮询 npm）：

- **push 到 master**：构建 → `bash -n` → relay 单测 → 冒烟测试 → 推送镜像（revision tag + 版本 tag + `latest`）。
- **schedule（每 6 小时）/ 手动触发**：如果当前 `DSH_VERSION` + 源码对应 revision tag 已存在则快速跳过，
  否则构建并推送。`workflow_dispatch` 的 `force=true` 可强制重建。
- 升级上游版本：改 `DSH_VERSION` 文件 → 提交 → CI 自动构建推送；
  部署机 `docker compose pull && docker compose up -d` 即升级。

## 🌐 环境变量

| 环境变量 | 默认 | 说明 |
|---|---|---|
| `DSH_VERSION` | **必填** | 上游 dsh npm 版本，无默认值；缺省报错 |
| `DSH_DATA_DIR` | **必填** | 宿主数据目录 → `/dsh-home`（`$DSH_HOME`） |
| `DSH_WORKSPACE_DIR` | **必填** | 宿主工作区目录 → `/workspace` |
| `DSH_WEB_PORT` | `3080` | dsh web 内部 HTTP 端口 |
| `DSH_HTTPS_PORT` | `8443` | TLS relay 对外 HTTPS 端口 |
| `DSH_RELAY_BIND` | `127.0.0.1` | relay 绑定地址；默认仅本机，`0.0.0.0` = 开放全网（需配 LAN_IP + 外挂安全插件） |
| `DSH_LAN_IP` | 绑全网时必填 | 部署机局域网 IP（证书 SAN + relay 受信权威）；绑 loopback 时可留空 |
| `DSH_TRUSTED_AUTHORITY` | `{LAN_IP 或 127.0.0.1}:{DSH_WEB_PORT}` | relay 把外部 Host 重写成的受信权威；须与 dsh `--trusted-host` 一致 |
| `DSH_PUBLIC_URL` | 自动推导 | 日志中登录 URL 的对外前缀；默认 `https://localhost:<HTTPS_PORT>/`（loopback）或 `https://<DSH_LAN_IP>:<HTTPS_PORT>/`（全网）。用于域名/反代时必须与证书、受信主机匹配 |
| `DSH_MODE` | `web` | `web`（双进程 web+relay）或 `headless`（单任务，见 headless 节） |
| `DSH_TEST_PROFILE` | 空 | headless 模式必填；测试 profile 名（首次自动 seed） |
| `DSH_TRIM_AUTO_TUNE` | `true` | context-trim 的 compaction 自动调优（仅 headless/tui 生效；见下文） |
| `DSH_TRIM_PRUNER` | `auto` | 工具结果 pruner 阈值：`auto` / `0` / 正整数 |
| `DSH_RUN_UID` / `DSH_RUN_GID` | `1000` / `1000` | 仅当你在 Dockerfile 改了 node 用户 uid 时才需要设置 |

> 注：`DSH_VERSION` / `DSH_DATA_DIR` / `DSH_WORKSPACE_DIR` 是给 `docker-compose.yml` / `.env` 用的构建参数和挂载路径。
> **直接运行现成镜像时**（如 DSM Container Manager / `docker run`）不需要在容器环境变量里设这三项：
> `DSH_VERSION` 已烘焙在镜像里，数据/工作区用卷挂载指定（见
> [在 DSM Container Manager 等 GUI 平台部署](#-在-dsm-container-manager-等-gui-平台部署直接运行镜像)）。

改 HTTPS 端口：

```bash
echo "DSH_HTTPS_PORT=8444" >> .env
docker compose up -d
```

对应访问地址变成 `https://localhost:8444/`（局域网模式则为 `https://<DSH_LAN_IP>:8444/`）。

## 🔐 TLS 证书 (数据卷内自动管理)

**TLS 由镜像内置的 relay 终结**：`docker/dsh-tls-relay.js` 在镜像内是 `/usr/local/bin/dsh-tls-relay.js`，
entrypoint 以 node 用户启动它（HTTPS `8443` → `http://127.0.0.1:3080`，逐请求重写 Host/Origin）；
dsh web 自身仍只监听 `127.0.0.1:3080`，不直接对外提供 TLS。

**证书放在数据卷 `$DSH_DATA_DIR/tls/`，不在镜像里。** 启动时 entrypoint 处理：

| 现状 | 行为 |
|---|---|
| `cert.pem` + `key.pem` + `server.pem` 齐全 | 直接复用 |
| 只有 `cert.pem` + `key.pem`（导入的旧证书） | 自动合并生成 `server.pem` |
| 全无 | 自动生成新自签证书 |

自签证书的 SAN：

- 默认 loopback 模式（`DSH_RELAY_BIND=127.0.0.1`、未设 `DSH_LAN_IP`）：`DNS:localhost`；
- 开放局域网（设置了 `DSH_LAN_IP`）：`IP:<DSH_LAN_IP>,DNS:localhost`。

### 导入现有证书

把已有 CA/自签证书拷进数据卷的 `tls/` 目录即可（重启容器生效）：

```bash
cp my-cert.pem <DSH_DATA_DIR>/tls/cert.pem
cp my-key.pem  <DSH_DATA_DIR>/tls/key.pem
rm -f <DSH_DATA_DIR>/tls/server.pem      # 让 entrypoint 重新合并
docker compose restart dsh
```

> 自签证书首次访问时需要在浏览器里点一次"继续访问"。

## 💾 数据卷映射

dsh 需要两个 bind mount（compose 已配好）：

| 数据 | 宿主路径（`.env` 填） | 容器内 | 说明 |
|---|---|---|---|
| 设置/数据根 | `$DSH_DATA_DIR` | `/dsh-home` | `$DSH_HOME`：settings、profiles、`.credentials.yaml`、sessions、storages、integrations、tls |
| **工作区** ⚠️ | `$DSH_WORKSPACE_DIR` | `/workspace` | 工作区根。dsh 核心的工作区由 UI 显式新建（指定目录），容器内从 `/workspace` 或其子目录新建即可 |

- TLS 证书在 `$DSH_DATA_DIR/tls`（见上节）。
- 升级只换镜像，数据卷原样复用，数据不丢。
- 首次启动时 entrypoint 只会接管**属主为 root** 的遗留目录（chown 给运行用户 node/1000），不会改动其它 uid 的宿主数据。
- 工作区挂载在容器内固定为 `/workspace`，宿主路径换掉不用改容器内路径。
- **会话与工作区**：dsh 按会话 header 固化的 `cwd`（经 `realpath`）派生工作区归属；改工作区路径会让旧会话落到
  Ungrouped（数据不丢、UI 分组错位）。迁移说明见 [session-migration.md](session-migration.md)；
  该文档写于 dsh 0.1.1 时代，当前版本（0.4.x）的会话文件格式已升级，执行前请先备份并按实际版本核对。

## 🤖 自动化测试 (headless 模式)

不启动 web 时可用 `DSH_MODE=headless` 跑单任务：entrypoint 确保测试 profile 和插件就绪后，
`exec dsh --profile <DSH_TEST_PROFILE> <参数...>` 执行任务后退出。headless 不经过 web 访问层，
**不需要 token、TLS 或 `DSH_LAN_IP`**。

```bash
mkdir -p /home/user/dsh-test-home
# 先放一个 provider 路由 patch（见下），例如 /home/user/dsh-test-home/route.patch.yml

docker run --rm --network host \
  -v /home/user/dsh-test-home:/dsh-home \
  -e DSH_MODE=headless -e DSH_TEST_PROFILE=headless_wsp \
  -e LOCAL_API_KEY=dummy \
  <image> --patch /dsh-home/route.patch.yml "你的测试任务"
```

- `DSH_TEST_PROFILE` **必填**（随便取个 profile 名，如 `headless_wsp`）；首次启动会从镜像内模板
  `/opt/dsh-headless-profile` seed 该 profile，并安装自带插件（之后复用数据卷跳过安装）。
- 宿主数据目录必须对 uid 1000（容器内 node 用户）可写；headless 路径不会接管 root 属主目录，
  如果由 Docker 新建为 `root:root` 会写不进去，请 `chown -R 1000:1000 /home/user/dsh-test-home`。
- **模型路由用 `--patch` 指定**（比旧的 settings.yaml 可靠）。示例 `route.patch.yml`：

  ```yaml
  - id: llm-pi-ai
    config:
      providers:
        local:
          apiKeyEnv: LOCAL_API_KEY     # 指向环境变量名（必须存在；本地端点不校验值）
          api: openai-completions
          baseURL: http://127.0.0.1:8000/v1
          models:
            - id: my-model
              input: [text]
              contextWindow: 131072
              maxTokens: 8192
  - id: agent-default-model
    config:
      provider: local
      model: my-model
  ```

  `contextWindow` / `maxTokens` 是 compaction 与裁剪的基准，尽量按后端真实值填。
- `--patch` 在若干层配置里最后应用（优先级最高）；`agent-default-model` 指定 headless 任务使用的默认路由。
- 任务文本放在最后；任何 dsh 参数都原样透传。
- headless 模式**不会**自动注入 `$DSH_HOME/AGENTS.md`（注入发生在 web 启动路径）；需要全局指令时请自行放进数据卷。

### Compaction 自动调优

dsh 0.4 的 compaction 触发点（`compaction-basic` 默认值）：

```
thresholdTokens = floor(min(contextWindow × 0.9, contextWindow − 32768))
```

`headroomTokens` 默认 **32768**、`thresholdRatio` 默认 **0.9**，因此 headroom 会把小窗口的触发点压低：
例如 `W=131072` → 98304（75%）；`W=40960` → 8192（20%）。

容器级默认开启 `dsh-command-context-trim` 的调优（entrypoint 顶部设置，环境变量优先于 profile 配置）：

| 环境变量 | 默认 | 说明 |
|---|---|---|
| `DSH_TRIM_AUTO_TUNE` | `true` | 自动重调 `compaction-basic` 阈值；**仅 profile 平面（headless/tui）有效**。web profile 里 compaction 在每个会话的 preset 中，自动路径会拒绝并只记录一次 |
| `DSH_TRIM_PRUNER` | `auto` | 工具结果 pruner 阈值：`auto` 按路由推导 `max(8192, min(32768, 2 × (W − maxTokens)))`（各路由取最小）；`0` 不动 dsh stock pruner；正整数 = 固定字符数 |

- **headless / tui**：`DSH_TRIM_AUTO_TUNE=true` 会在运行中按各路由真实窗口重调 `compaction-basic`，
  结果写回 profile patch（长期保留）。前提是路由声明了 `contextWindow`/`maxTokens`；
  也可用 `/context-tune tune` 手动触发、`/context-tune tune check` 只看差异。
- **web profile**：compaction 位于每个会话的 preset 里，host 平面改不动，自动调优不生效。
  需在会话里手动执行 `/context-tune preset inplace` 生成/更新调优 preset，**新会话**才会使用；
  新增模型路由后用 `/context-tune preset check` 检查是否过期。
  （这些命令需要把 `dsh-command-context-trim` 装进 web profile，见[首次设置 Web 第 7 步](#7-可选安装镜像自带的插件)。）
- 其余调优参数（如 `compactionTargetRatio`、`targetRatio` 等）走 profile 配置或插件设置卡，没有容器级 env 默认。
- 在 `docker compose` 下要覆盖 `DSH_TRIM_*`：它们已被 compose 透传（见 `docker-compose.yml` 的 `environment:`）；
  `docker run` 模式直接 `-e` 传入。

> **注意**：调优只改触发阈值，不改模型能力或后端速度；没有声明路由窗口时插件会跳过并说明原因，这是刻意的。

### 🔑 凭据占位 (provider 加载必读)

**dsh 的凭据层只检查 key「是否存在」，不校验其真伪。** 未传入时 entrypoint 为内置/常用提供方补占位值：

| 环境变量 | 未传入时的占位值 | 说明 |
|---|---|---|
| `DEEPSEEK_API_KEY` | `test-dummy` | 内置 `deepseek-official` 路由 |
| `B70_API_KEY` | `local-b70` | 本地 llama.cpp 端点 |
| `OLLAMA_API_KEY` | `ollama-local` | 本地 Ollama 端点 |

显式传入的值优先。注意 `${VAR:-default}` 的语义：**未设置或空串都会使用占位值**。

> **排查提示**：占位值会让「忘记传 key」不再报 `MISSING_CREDENTIAL`，而是表现得更靠后：
> - 内置官方路由 → `AUTH: ... api key ... is invalid`（请求真的发到了 DeepSeek 服务器）
> - 自定义 provider → `TRANSPORT: Connection error`（本地端点不校验 key）
>
> 看到这两类错误时，先确认是不是占位值在起作用。
> 在 Web 模式里，通过 **设置 → 模型** 保存的凭据存在 `$DSH_HOME/.credentials.yaml`，优先于环境变量。

### 自带插件 (vendor tgz)

插件以 vendor tgz 形式烘焙进镜像 `/plugs/`，由 profile 的 `package.json`（`file:` 依赖）引用。
插件本体是本地文件，但它们的 npm 传递依赖（如 playwright、zod 等）在首次 `pnpm install` 时仍需从 npm registry 解析
（除非已有 pnpm store 缓存）——首次安装需要能访问 registry。

**headless 模板**（`docker/headless-profile/`）首次启动自动安装以下 5 个：

| 插件 | 版本 | 来源 | 用途 |
|---|---|---|---|
| `@anweat/dsh-browser` | 0.3.2 | 本地兼容构建 | 浏览器服务（web-search-pro 的必需依赖；peer 适配 dsh 0.4.0） |
| `dsh-web-search-pro` | 0.4.0 | 本地兼容构建 | 多引擎 web 搜索 + CLI 适配层/平台后端链 |
| `dsh-repeat-tool-breaker` | 0.13.1 | 本地兼容构建 | 重复工具调用防护 + `web_fetch_file` 组件 |
| `dsh-command-context-trim` | 0.9.2 | npm 官方发布 | 命令上下文修剪 + compaction 调优（分词器校准、按路由 maxTokens 预留预算） |
| `dsh-llm-session-header` | 0.5.1 | npm 官方发布 | 按会话注入稳定路由头（`x-opencode-session` / `X-SMG-Routing-Key`） |

**web 模式**不会自动安装这些插件；按[首次设置 Web 第 7 步](#7-可选安装镜像自带的插件)用
`dsh plugin --profile web add file:/plugs/...` 加上即可。另外 `dsh-mobile` 是 **web 专用**（手机访问/认证网关，
依赖 `webServer`；headless 装了会启动崩溃），版本 0.9.21（本地兼容构建）。

> **自动安装机制**：entrypoint 启动时扫描 `$DSH_HOME/profiles/` 下所有含 `package.json` 的 profile，
> 从 `dependencies` 提取包名（排除 `@deepseek-ai/dsh-*` 框架包），缺则作为 node 用户执行 `pnpm install`。
> `file:` 依赖从 `/plugs/` 的 tgz 安装；非 `file:` 依赖走 npm registry。headless 和 web 共用同一套逻辑。

> **禁用内置 web search**：`dsh-base` 自带 `web-search-deepseek`（使用 `DEEPSEEK_API_KEY`）。
> 使用 `dsh-web-search-pro` 时，在对应 profile 的 `cordis.patch.yml` 中禁用它：

> ```yaml
> - id: web-search-deepseek
>   disabled: true
> ```

> **更新插件**：替换 `docker/plugs/` 中的 tgz 文件 + 修改 `docker/headless-profile/package.json` 的 `file:` 路径
> （以及 web profile 的安装、Dockerfile 注释和本文表格），重新构建镜像即可。
> 官方发布的包用 `npm pack <pkg>@<version>` 从 registry 取；本地兼容构建则从对应源码打包后放入 `docker/plugs/`。

## 🔄 升级

```bash
cd <dsh-container 工程>
docker compose pull        # 拉新版镜像（CI 已构建推送）
docker compose up -d       # 重建容器，数据卷原样复用
```

想固定到某次构建的镜像，可以把 compose 的 `image:` 改成 `<version>-<短SHA>` revision tag；
`latest` 跟随 master 的最新构建。

## 🛡️ 安全

### 认证与访问模型（务必读）

- **dsh web 需要登录**：首次用启动 token（容器日志里的 `?token=...`）换取一个 `dsh-auth-*` Cookie
  （30 天，HttpOnly）。没有有效 token/Cookie 的请求返回 401。
- **这是单用户认证，不是多用户权限系统**：浏览器登录后就是 owner 身份，可以读取全部会话、
  驱动 agent 读写工作区/执行命令、修改设置与凭据。任何拿到 token 或已登录 Cookie 的人等价于管理员，务必保密。
- **默认只绑 loopback**：`DSH_RELAY_BIND=127.0.0.1`，普通部署只有本机（或 SSH 转发）能访问。
  要开放局域网需显式配置（见[开放局域网访问](#-开放局域网访问可选)）。
- **Host/Origin 围栏**：dsh 只接受 loopback、监听地址和 `--trusted-host` 声明的权威
  （entrypoint 自动配置 `DSH_LAN_IP` 对应地址）；它防 DNS rebinding / 跨站请求，**不是身份认证**。
  不匹配的请求返回 403。

### 强制防护(本项目已内置)

- **安全默认：relay 只绑 loopback**；开放全网必须显式 opt-in + `DSH_LAN_IP` +（建议/要求）外挂安全插件。
- **fail-closed 启动校验**：绑全网 + 缺失/loopback 的权威 → 拒绝启动；
  `DSH_VERSION` 缺失同样直接报错（构建期 + 运行期双重校验）。
- **非 root 运行**：entrypoint（root）用 `runuser -u node` 降权启动 dsh/relay（uid 1000），
  管理证书/chown 后不再以 root 跑 agent 工作进程。
- **chown 只接管 root 属主**：不会改写其它 uid 的宿主数据目录。
- image 内不烘焙任何密钥/配置；模型凭据由用户在数据卷（`.credentials.yaml`）或环境变量提供。

### 全局指令文件 (AGENTS.md)

**web 模式**首次启动时，entrypoint 会向数据卷注入 `$DSH_HOME/AGENTS.md`（dsh 的用户级全局指令，
会注入每个会话）。开箱内容是一条工作区卫生规则：**临时文件只用相对路径**
（明确禁止 `/tmp` 与 `/workspace` 等绝对路径）。

> **已存在则不覆盖**：你自己维护 `$DSH_HOME/AGENTS.md` 时 entrypoint 不会动它。
> 想恢复出厂内容 → 删除该文件后重启容器。
> （headless 模式不自动注入，需要时请自行创建/拷贝该文件。）

### 建议的防火墙(ufw 示例)

```bash
sudo ufw default deny incoming
# 本机直接用
sudo ufw allow proto tcp from 127.0.0.1 to any port 3080
sudo ufw allow proto tcp from 127.0.0.1 to any port 8443
# 局域网/WARP 来源（按需开启，替换成你的网段）
sudo ufw allow proto tcp from 192.168.1.0/24 to any port 8443
```

> 更严格的做法：完全不开放 8443 到 LAN，仅通过 WARP/Mesh/SSH 转发访问；或保持默认的
> `DSH_RELAY_BIND=127.0.0.1` 只在本机使用（推荐）。

### 平台

- 仅 **Linux**（`network_mode: host` + relay 依赖 Linux 网络语义）。macOS/Windows 的 host 网络语义不同，会静默失效。

### 排查提示

- **401（无 token/Cookie）**：用最新 token 重新登录；容器重启/自愈后旧 token 会失效。
- **403（`/api` 被拒）**：访问用的主机名/IP 不在 dsh 的受信权威里——默认 loopback 请用
  `https://localhost:8443` 或 `http://127.0.0.1:3080`；局域网模式请确认用 `DSH_LAN_IP` 的地址且
  `DSH_TRUSTED_AUTHORITY` 与 entrypoint 的 `--trusted-host` 一致（默认值就是自动一致的，别手改成不一致）。
- **证书域名不匹配**：默认自签证书 SAN 只有 `DNS:localhost`，用 `https://localhost:8443`；
  或用 `https://<DSH_LAN_IP>:8443`（局域网模式，证书含该 IP）；或导入覆盖访问地址的证书。
- **容器启动即退出**：看 `docker compose logs dsh`——常见是缺 `DSH_VERSION`、绑全网但未设 `DSH_LAN_IP`、或
  绑全网且 `DSH_LAN_IP`/权威为 loopback（fail-closed 的正常行为）。
- **模型报错**：`MISSING_CREDENTIAL` → 路由的 `apiKeyEnv` 指向的变量不存在（或没配凭据）；
  `AUTH` → 请求真的发到了官方服务器且 key 无效（先确认是不是 `test-dummy` 占位在生效）；
  `TRANSPORT` → 自定义端点连不上。
- **headless 写不进去**：宿主数据目录属主不是 uid 1000（见 headless 节）。

## ⚠️ node 版本坑(已由镜像规避)

dsh 0.4.x 要求 Node `^24.22.3 || >=26.13.1`，因此镜像固定使用 **node:24.22.3**；
同时规避了旧 Node 版本上 `createZstdDecompress` 的问题。不要随意改基础镜像的 Node 版本。
