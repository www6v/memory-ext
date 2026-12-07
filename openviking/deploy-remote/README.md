# OpenViking 远程部署(docker)

在**远端服务器**上用 Docker 跑 OpenViking Server，提供 REST API / Web Studio / MCP 三个入口，
模型使用 MiniMax（VLM + Embedding）。本目录包含全部部署脚本与配置，不依赖源码仓库。

## 目录

| 路径 | 用途 |
| --- | --- |
| `deploy.sh` | **入口**：首次部署 / 按当前配置重建（幂等） |
| `common.sh` | 共享变量与函数（读 `config/deploy.env`），其余脚本 source 它 |
| `bootstrap.py` | 幂等创建默认账号 + 管理员用户，写 `data/ovcli.conf` |
| `start.sh` / `stop.sh` | 启动 / 停止容器 |
| `status.sh` | 容器状态、端口、`/health` |
| `logs.sh [N]` | 跟踪容器日志（默认 100 行） |
| `doctor.sh` | 容器内 `openviking-server doctor`（会真实调用模型） |
| `smoke-test.sh` | 端到端冒烟：写入文档 → 等处理完成 → 语义检索命中 |
| `uninstall.sh` | 删容器（`--purge-image` / `--purge-data` 可选） |
| `config/deploy.env` | **真实参数与密钥**（600，已在 `.gitignore`） |
| `config/deploy.env.example` | 参数模板（提交用） |
| `config/ov.conf.example` | `ov.conf` 模板，`deploy.sh` 渲染到 `data/ov.conf` |
| `data/` | 挂载进容器的 `/app/.openviking`（配置、账号库、向量库、文档），**备份只需拷它** |

## 前置条件

- 已装 Docker（`docker info` 可用）；`curl`、`python3`、`openssl`
- 服务器能访问 `api.minimaxi.com` / `api.minimax.chat`（模型）与镜像仓库
- 磁盘建议预留 ≥ 5 GB（镜像 2.46 GB + 数据）

## 快速开始

```bash
cd /home/wei/memory-ext/openviking/deploy-remote

cp config/deploy.env.example config/deploy.env
chmod 600 config/deploy.env
vi config/deploy.env          # 至少填 MINIMAX_API_KEY,必要时改 PUBLIC_BASE_URL / HOST_PORT

./deploy.sh                   # 首次加 --pull 拉取镜像
./status.sh                   # 确认 healthy
./smoke-test.sh               # 端到端验证(消耗约 2k token)
```

`deploy.sh` 依次做：检查环境 → 生成/读取 `ROOT_API_KEY` →（`--pull` 时）拉镜像 →
准备数据目录（为空则从 `LEGACY_HOME` 迁移）→ 渲染 `data/ov.conf` →
停止并重建容器 → 等待 `/health` → 创建账号/管理员 → 写 `data/ovcli.conf` → 打印摘要。

常用参数：`--pull` 更新镜像；`--keep-conf` 不覆盖手工改过的 `data/ov.conf`。

## 访问入口

| 入口 | 地址 |
| --- | --- |
| REST API | `http://<PUBLIC_BASE_URL 的主机>:1933` |
| Web Studio | `http://<host>:1933/studio` |
| MCP（Streamable HTTP） | `http://<host>:1933/mcp` |

认证为 API Key 模式，两层密钥：

- **Root 密钥**：`config/deploy.env` 里的 `ROOT_API_KEY`，仅用于 Admin API（建账号/用户）
- **用户密钥**：首次部署时 `bootstrap.py` 打印，写入 `data/ovcli.conf`；日常读写、Studio 登录用它

想重建/轮换用户密钥：

```bash
curl -X POST http://127.0.0.1:1933/api/v1/admin/accounts/<账号>/users \
  -H "X-API-Key: <ROOT_API_KEY>" -H 'Content-Type: application/json' \
  -d '{"user_id":"<用户>","role":"admin"}'
```

## 远程访问：还差安全组

容器端口已发布到 `0.0.0.0:1933`，服务器本机防火墙默认放行；**云厂商安全组默认不放行 1933**，
需要在控制台加入方向规则：

- 协议端口：`TCP:1933`
- 来源：`0.0.0.0/0`，或更安全的「仅你自己的出口 IP」
- 长期对外开放建议加一层 Caddy/Nginx + HTTPS（仓库自带 `Caddyfile`，compose 里 caddy 占 1934）

验证（在**你的本地电脑**上执行，不要在服务器上测）：

```bash
curl http://<公网IP>:1933/health
# {"status":"ok","healthy":true,"version":"v0.5.x","auth_mode":"api_key"}
```

> 在服务器自己上 `curl 公网IP:1933` 会超时，这是云上 NAT 不支持回环导致的，**不代表端口没开**。

## 日常运维

```bash
./status.sh            # 状态 + 健康
./logs.sh 200          # 跟踪日志
./stop.sh / ./start.sh # 停/启（数据保留）
./doctor.sh            # 配置、VLM、Embedding、认证自检
./smoke-test.sh        # 端到端链路验证
./deploy.sh            # 改完 config/ 后一键重建（数据保留）
./uninstall.sh [--purge-image|--purge-data]
```

容器内 CLI：

```bash
docker exec openviking-server ov health
docker exec openviking-server ov ls viking://resources/
docker exec openviking-server ov add-resource /path/in/container/file.md
```

## 配置说明（MiniMax）

`config/deploy.env` → `config/ov.conf.example` 渲染出 `data/ov.conf`：

```json
"vlm":       { "provider": "minimax", "model": "MiniMax-M3",  "api_base": "https://api.minimaxi.com/v1" }
"embedding": { "provider": "minimax", "model": "embo-01",     "api_base": "https://api.minimax.chat/v1/embeddings",
               "dimension": 1536, "query_param": "query", "document_param": "db" }
```

要点：

- `sk-cp-*` 这类国内 key **只能**用 `api.minimaxi.com` / `api.minimax.chat`；`api.minimax.io`（国际站）会返回 `invalid api key (2049)`
- `embo-01` 实测**不需要** `GroupId` 头（老文档要求，新接口已不需要）；仓库的 `MinimaxDenseEmbedder` 支持用 `extra_headers.GroupId` 兜底
- 换模型只改 `VLM_MODEL`（如 `MiniMax-M4`、`MiniMax-M2.7-highspeed`）后 `./deploy.sh`
- `embedding.dense.dimension` 必须与实际向量维度一致（`embo-01` = 1536）

## 常见问题

**1. 镜像拉不动 / 极慢**
默认先试火山引擎镜像源 `openviking-cn-beijing.cr.volces.com`，失败自动回退 `ghcr.io`。
跨境拉取常见 40 KB/s 级别，2.46 GB 会很慢，优先用国内源。

**2. `docker compose` 报 `No such container` / 容器卡在 `Dead`**
多数是容器重建时被中断（Ctrl-C）导致。处理：

```bash
sudo systemctl restart docker
./deploy.sh
```

本部署用 `docker run` 而非 compose，`deploy.sh` 已包含"先 stop 再 rm -f，失败即报错"的保护。
`docker ps -a` 里残留的无名 `Dead` 记录不占端口与资源，重启 dockerd 后会消失。

**3. `health` 正常但外部访问不了**
99% 是安全组/网络 ACL 未放行 `TCP:1933`；其次是云上 NAT 回环测试的误判（见上文）。

**4. 启动后第一句话是 `ov.conf not found` 的 503**
容器挂载目录里没有 `ov.conf`：跑 `./deploy.sh`（会渲染），或确认 `DATA_DIR` 路径正确。

**5. 磁盘吃紧**
`docker builder prune -af` 可回收构建缓存（本机曾一次性回收 32 GB）；
`./uninstall.sh --purge-image` 删除旧镜像；`data/` 里主要是向量与文档，按需归档。

**6. 内存**
OpenViking 常驻约 0.6–1 GB。机器较小时可在 `run_container` 里加 `--memory=2g` 并降低并发导入。

## 本次实际部署记录（2026-12-07）

| 项 | 值 |
| --- | --- |
| 主机 | `111.229.26.170`（VM-0-6-ubuntu, Ubuntu 24.04, 4C/3G） |
| 端口 | 1933（API / Studio / MCP） |
| 版本 | OpenViking v0.5.8，镜像 `openviking-cn-beijing.cr.volces.com/volcengine/openviking:latest`（2.46 GB） |
| 模型 | VLM `MiniMax-M3` + Embedding `embo-01`(1536) |
| 数据 | `deploy-remote/data`（从旧目录 `/root/.openviking` 迁移） |
| 验证 | `doctor` 全 PASS；`add-resource` → 语义处理 2207 tokens；`find` 命中；`deploy.sh` / `smoke-test.sh` 复跑通过 |