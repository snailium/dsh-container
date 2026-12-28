# DeepSeek Harness (dsh) 容器化
# 上游源: npm registry 的 @deepseek-ai/dsh (自包含包, 无需 GitHub 源码/asset)
# 版本: DSH_VERSION build-arg 显式指定 npm version; CI 的权威版本源是仓库根 DSH_VERSION 文件
# 数据: DSH_HOME(/dsh-home) 必须挂载, 含 settings/profiles/sessions/集成 + TLS 证书
# 构建: docker build --build-arg DSH_VERSION=<npm-version> .
#
# ⚠️ 单阶段: dsh 是全局 npm 包, bin 依赖同顶层 node_modules 下的兄弟包
#    (@deepseek-ai/dsh-app-boot 等), 分阶段 COPY 会破坏 ESM 解析。直接在最终
#    node:24 镜像里安装, 全局包+bin+symlink 原位保留最稳。
#    dsh >=0.2.2-alpha 要求 node >=24.9.0 (engines 字段), 故基础镜像从 22 升到 24。
#    dsh >=0.3.0-rc.2 要求 node ^24.22.3 || >=26.13.1, 故钉到 node:24.22.3
#    (node:24 浮动标签当时仍指 24.20.0, 不满足 engines)。

FROM node:24.22.3
# DSH_VERSION 必须由构建者显式提供 —— 不设默认值。
#   理由: 默认值会静默过期(Dockerfile/compose/.env 三处漂移), 构建出与预期不符的镜像。
#   未提供时 entrypoint 与 compose 都会 fail-closed 报错(见 docker-compose.yml args 与 entrypoint.sh)。
ARG DSH_VERSION
# 默认 relay 绑 loopback(DSH_LAN_IP 留空即可); 绑全网(DSH_RELAY_BIND=0.0.0.0)时
# 必须由 compose/.env 显式提供非 loopback 的 DSH_LAN_IP, 否则 entrypoint fail-closed 拒绝启动
ENV NODE_ENV=production \
    DSH_VERSION=${DSH_VERSION} \
    DSH_HOME=/dsh-home \
    DSH_WEB_PORT=3080 \
    DSH_HTTPS_PORT=8443 \
    DSH_LAN_IP= \
    DSH_TRUSTED_AUTHORITY=

# 健康检查 + TLS 工具 + 软件开发套件
#   git            — VCS, npm/pnpm 原生依赖构建
#   build-essential— gcc/g++/make (node-gyp 编译原生模块)
#   python3        — node-gyp 构建脚本依赖
#   ripgrep        — 高速全文搜索 (agent 工具链)
#   jq             — JSON 处理 (API/日志调试)
#   procps         — ps/top/free (进程与资源诊断)
#   less/vim-tiny  — 文本查看/编辑
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      curl openssl git build-essential python3 \
      ripgrep jq procps less vim-tiny \
 && rm -rf /var/lib/apt/lists/*

# 唯一上游依赖: npm 包 (node:24.22.3 镜像锁定 node24, 永不踩 createZstdDecompress 坑)
# --prefer-offline + 长超时: npm 求解 rc 版全家桶的 peer 图较慢, 但不应无限回溯
# 构建期 fail-fast: DSH_VERSION 未提供时立刻报错, 不产出"看似成功"的坏镜像
# 注意: 必须以 RUN sh -c 显式调用 —— 以 `[` 开头的 RUN 会被 Docker 当作 exec form(JSON 数组)
RUN sh -c '[ -n "$DSH_VERSION" ] || { \
      echo "❌ 构建失败: 未设置 DSH_VERSION。必须显式指定上游 dsh npm 版本。" >&2; \
      echo "   docker build --build-arg DSH_VERSION=<version> ." >&2; \
      echo "   docker compose: 在 .env 里设 DSH_VERSION=<version>" >&2; \
      exit 1; \
    }' \
 && npm i -g @deepseek-ai/dsh@${DSH_VERSION} --no-audit --no-fund

# headless 自动化测试: entrypoint 首次启动用 pnpm 安装测试 profile 插件。
#   pnpm 在镜像构建期 `npm i -g pnpm` 装好(避免运行时 corepack 首次下载挂起)。
#   插件 tgz 烘焙进镜像 /plugs/ (file: 依赖本地安装; 其 npm 传递依赖首次仍需 pnpm 从 registry 解析):
#   - @anweat/dsh-browser@0.3.2 (本地兼容构建; peer 范围含 >=0.4.0-rc.1 <0.4.1-0, 适配 dsh 0.4.0-rc.x)
#   - dsh-web-search-pro@0.4.0 (本地兼容构建; CLI 适配层 + 平台后端链; peer 含 >=0.4.0-rc.1 <0.4.1-0)
#   - dsh-repeat-tool-breaker@0.13.1 (本地兼容构建; web_fetch_file 独立组件, curl 默认后端; peer 含 >=0.4.0-rc.1 <0.4.1-0)
#   - dsh-command-context-trim@0.9.2 (官方发布; 分词器校准 + 按路由 maxTokens 预留输出预算)
#   - dsh-llm-session-header@0.5.1 (官方发布; 按会话注入稳定路由头: x-opencode-session / X-SMG-Routing-Key)
#   - dsh-mobile@0.9.21 (本地兼容构建; 手机访问 webServer, 仅 web 模式自建 profile 使用——headless 不装,
#     无 webServer 服务会启动崩溃。react ^19.3.0 peer)
RUN npm i -g pnpm

# 工程内置代码层: TLS relay + entrypoint
COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/dsh-tls-relay.js /usr/local/bin/dsh-tls-relay.js
# 宿主 umask 077 时 COPY 会保留 600/700 权限 → node(非root) 读不了 relay 脚本(EACCES)。
# 显式归一: entrypoint(root 执行, 可 750), relay(node 需可读, 644)。
RUN chmod 750 /usr/local/bin/entrypoint.sh && chmod 644 /usr/local/bin/dsh-tls-relay.js

# headless 自动化测试用的 profile 模板:
#   entrypoint DSH_MODE=headless 首次启动会 seed 模板到数据卷, 然后 pnpm install
#   安装 file:/plugs/ 指向的本地 tgz 插件(其 npm 依赖仍需 registry 或已有 pnpm store 缓存)。
COPY docker/headless-profile/ /opt/dsh-headless-profile/

# vendor 插件 tgz 包(烘焙进镜像 /plugs/, 由 profile 以 file: 依赖本地安装):
#   4 个本地兼容构建 + 2 个 npm 官方发布; 传递依赖由 pnpm 解析(首次通常需 registry 可达)。
COPY docker/plugs/ /plugs/

# 安全: dsh/relay 工作进程以非 root(node/uid1000) 运行。
#   注意: 不在 Dockerfile 设 `USER node`——entrypoint 需要 root 权限生成/chown 证书
#   (已有 root 属主证书时 node 无法接管)。由 entrypoint 用 `runuser -u node` 降权
#   启动两个工作进程, 达成与 `USER node` 相同的"进程非 root"(review H1)而不破坏证书管理。
#   runuser 为非交互降权(无需 gosu)。node uid=1000 与宿主 gwang 同 uid → 能读写 bind-mount。

# 数据/证书卷(必须挂载, entrypoint 会建 tls)
# ⚠️ 裸 `docker run` 不挂卷时, 此匿名卷会"悄悄吞掉"数据(数据存进匿名卷而非宿主路径)。
#    必须用 docker compose(docker-compose.yml 显式 bind-mount) 或 docker run -v 挂载。
#    /workspace 卷同理: 不挂载时工作区数据也进匿名卷, 不会落在宿主期望路径。
VOLUME ["/dsh-home"]

# 工作区卷: 宿主 $DSH_WORKSPACE_DIR 挂载到容器内固定 /workspace。
# dsh 核心的工作区由 UI 显式 "新建工作区"(workspace.create<path>) 指定目录——没有一个
# "默认工作区=process.cwd()" 机制。统一挂 /workspace 的意义:
#   ① WORKDIR=/workspace → dsh web 启动后进程 cwd 确定且可预期(默认运行目录);
#   ② 宿主工作区目录与容器内路径解耦, 换宿主路径不用改容器。
# 在 UI 新建工作区时选容器内 /workspace(或其子目录) 即可。旧版"(dsh-im 默认工作区=
# process.cwd())"的提法不成立——dsh-im 是独立插件, 项目不带, 见 README "工作区挂载"节。
WORKDIR /workspace
VOLUME ["/workspace"]

EXPOSE 3080 8443

# 健康检查: 同时验证 web(3080) 和 TLS relay(8443)。relay 挂了直接 unhealthy (review M4)
HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD curl -fsS http://127.0.0.1:${DSH_WEB_PORT}/ -o /dev/null \
    && curl -kfsS https://127.0.0.1:${DSH_HTTPS_PORT}/ -o /dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
