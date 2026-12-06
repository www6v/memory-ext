# TencentDB-Agent-Memory 本地源码部署

不依赖 Docker，直接用仓库源码（`tsx` 直跑 TypeScript）在本机拉起四个服务：

| 服务 | 端口 | 目录 | 作用 |
|---|---|---|---|
| memory-core | 8420 | `MemoryCore` | 内核 gateway：L0→L3 记忆流水线、鉴权、skill/RAG 数据面 |
| knowledge   | 8424 | `MemoryKnowledge` | 知识服务 `/v3`，wiki ingest、LLM binding |
| panel       | 8125 | `MemoryPanel` | 管理面板 UI + API |
| proxy       | 8096 | `MemoryProxy` | LLM 转发代理，coding agent 的 API 入口 |

与 `deploy/global-images`（Docker 镜像版）的区别：这里跑的是**当前工作区源码**，
改完 `MemoryProxy/` 等目录的代码后 `./stop.sh proxy && ./start.sh` 立即生效，
适合调试 / 复现 issue。

## 目录结构

```
deploy-local/
├── start.sh              # 启动（--install 装依赖，--build 重建 Panel 前端）
├── stop.sh               # 停止（可只停某个服务）
├── status.sh             # 进程 / 端口 / 健康状态
├── logs.sh               # 看日志（-f 跟随）
├── lib.sh                # 公共函数
├── config.env.example    # 配置模板（可提交）
├── config.env            # 实际配置（首次启动自动复制，600 权限，已 gitignore）
├── .admin-key.example    # admin key 占位模板（可提交）
├── .admin-key            # init-admin 生成的 admin user_key（600，已 gitignore）
├── conf/                 # 自动生成的 tdai-gateway.yaml / proxy.yaml / metadata-instances.json（含密钥，已 gitignore）
│                         # 同名 *.example 为结构模板（可提交）
├── data/                 # SQLite、记忆、wiki、ssh key 等持久化数据
├── logs/                 # 各服务日志 + install/build 日志
└── run/                  # pid 文件
```

## 快速开始

```bash
cd deploy-local
./start.sh --install      # 首次：装依赖 + 构建 Panel 前端 + 启动
```

之后：

```bash
./status.sh
./logs.sh core -f
./stop.sh
```

依赖（首次会被检查）：Node **22.x**（`MemoryProxy/src/index.ts` 启动时硬性校验 v22）、
pnpm、npm、curl。

> 脚本默认自动寻找 `~/node/node-v22*/bin/node`，可用 `config.env` 里的 `TDAI_NODE` 指定。
> Node 22 下 `better-sqlite3` 有预编译包，无需本地编译；仅当强制用 Node 24 时才需要
> `make`/`gcc`/`g++`/`python3`。

## 配置

编辑 `config.env`（首次运行 `start.sh` 会自动从 `config.env.example` 复制）。
两组 LLM 互相独立：

```ini
# memory-core + knowledge 使用（记忆抽取 / wiki ingest）
MEMORY_LLM_BASE_URL=https://api.deepseek.com/v1
MEMORY_LLM_API_KEY=sk-xxxx
MEMORY_LLM_MODEL=deepseek-chat
MEMORY_LLM_PROTOCOL=openai        # openai | anthropic

# proxy 转发上游（coding agent 实际对话的模型）
PROXY_UPSTREAM_URL=https://api.deepseek.com/v1
PROXY_UPSTREAM_API_KEY=sk-xxxx
PROXY_UPSTREAM_MODEL=deepseek-chat
```

> memory-core 的 LLM 只支持 OpenAI 兼容接口；`MEMORY_LLM_PROTOCOL` 目前只用于
> knowledge 的 `LLM_PROTOCOL`。
>
> 未填 LLM 时四个服务仍能启动，`memory-core` 的记忆抽取和 `knowledge` 的 ingest
> 会在调用时失败；proxy 也能启动，但转发请求会 401/连不上。

其它常用项：

| 变量 | 默认 | 说明 |
|---|---|---|
| `TDAI_SRC` | 自动探测 `../../../TencentDB-Agent-Memory` | 源码目录 |
| `MEMORY_CORE_PORT` / `KNOWLEDGE_PORT` / `PANEL_PORT` / `PROXY_PORT` | 8420/8424/8125/8096 | 端口 |
| `MEMORY_CORE_GATEWAY_API_KEY` | 空 | 非空时 gateway 需 `Authorization: Bearer`；**proxy 目前不发该 header，开了会导致 proxy→core 失败**，本地保持空 |
| `KNOWLEDGE_SERVICE_KEY` | 自动生成 `ks-svc-*` 并回写 | Panel↔Knowledge 服务间鉴权 |
| `MEMORY_PROMPT_MODE` | `code` | `code`（工程记忆）/ `chat`（个人画像） |
| `PROXY_ENABLE_AUTH` | 0 | 客户端用 `x-tdai-user-key` 走 core 鉴权 |
| `PROXY_ENABLE_TDAI` | 0 | L2/L3 注入 + L1 召回、knowledge 注入 |
| `PROXY_ENABLE_SESSION_INIT` | 0 | 首轮表单选 team/agent/task（自动要求 auth） |
| `PROXY_FULL_STACK` | 0 | 一键打开上面三个 |

## 密钥文件与模板（提交前必看）

凡是含密钥的文件都在本地生成、已被 `.gitignore` 忽略；仓库里只提交对应的
`*.example` 模板：

| 真实文件（含密钥，不提交） | 模板文件（可提交） |
|---|---|
| `config.env`（LLM API key、`KNOWLEDGE_SERVICE_KEY`） | `config.env.example` |
| `.admin-key`（admin 的 `sk-mem-*`） | `.admin-key.example` |
| `conf/tdai-gateway.yaml`（LLM apiKey） | `conf/tdai-gateway.yaml.example` |
| `conf/proxy.yaml`（上游 apiKey、内部 token） | `conf/proxy.yaml.example` |
| `conf/metadata-instances.json`（gateway api_key） | `conf/metadata-instances.json.example` |

规则集中在仓库根目录 `memory-ext/.gitignore` 的
“TencentDB-Agent-Memory local deployment”段：忽略 `config.env`、`.admin-key`、
`data/`、`logs/`、`run/`、`conf/*`，但放行 `conf/*.example`；模板本身不得填写真实密钥。

> 从模板复制出的真实文件也不要提交：`git status` 里看不到它们说明规则生效。
> 生成的真实文件含明文密钥，权限已收紧为 600（仅本人可读）。

## 首次启动做了什么

1. 缺依赖则 `npm/pnpm install`，`web/dist` 不存在则 `npm run build`
2. 生成 `conf/tdai-gateway.yaml`（standalone + sqlite，数据落在 `data/memory-core`）
3. 生成 `conf/metadata-instances.json`（instance `default`）
4. 生成 `conf/proxy.yaml`（sqlite 存储，数据落在 `data/proxy/proxy.db`）
5. 按 knowledge → core → panel → proxy 顺序启动，逐个等 `/health`
6. 调 `POST /v3/internal/meta/user/init-admin` 建 admin（200 新建 / 409 已存在），
   user_key 存到 `.admin-key`，再用 `/v3/meta/auth/verify` 校验

## 访问

- Panel UI：<http://127.0.0.1:8125/>（用 `.admin-key` 里的 key 登录）
- Knowledge API：<http://127.0.0.1:8424/v3/>，Swagger <http://127.0.0.1:8424/docs>
- Memory Gateway：<http://127.0.0.1:8420/>
- Proxy：<http://127.0.0.1:8096/>

把 coding agent 指向 proxy：

```bash
export ANTHROPIC_BASE_URL=http://127.0.0.1:8096
export ANTHROPIC_API_KEY=any-string        # auth 关闭时随意
# OpenAI 协议客户端：export OPENAI_BASE_URL=http://127.0.0.1:8096/v1
```

## 数据与重置

- 全量数据在 `data/`：`memory-core/`（L0-L3、sqlite）、`knowledge/`（knowledge.db、
  ssh-keys、wiki）、`proxy/proxy.db`
- 重置某一服务：`./stop.sh core && rm -rf data/memory-core && ./start.sh`
- 重置 admin：删除 `data/memory-core` 和 `.admin-key` 后重启（admin 存在库里，
  key 找不到就只能重建）

## 排障

**`better-sqlite3` 编译失败 / `not found: make`**
系统没装构建工具。Debian/Ubuntu：

```bash
sudo apt install -y build-essential python3
```

无 sudo 时可只补 `make`（无需 root）：

```bash
apt-get download make && dpkg -x make_*.deb /tmp/make && install -m755 /tmp/make/usr/bin/make ~/.local/bin/
cd ../../../TencentDB-Agent-Memory/MemoryKnowledge && pnpm install
```

**端口被占用**：改 `config.env` 里对应 `*_PORT`。`start.sh` 会拒绝启动在别人的端口上。

**Panel 打开是空白 / 404**：`MemoryPanel/web/dist` 没构建，跑 `./start.sh --build`。

**panel 启动报 knowledge fetch failed**：knowledge 没起来。看 `./logs.sh knowledge`。

**core 日志出现 `TDAI_GATEWAY_API_KEY is empty`**：本地预期行为（鉴权关闭）。
