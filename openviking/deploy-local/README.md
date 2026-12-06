# OpenViking 本地部署（deploy-local）

源码位于 `/home/wangwei/wei/workspacePy/memory/OpenViking`，本目录只存放本地部署所需的
配置、脚本、数据与构建工具链，不改动虚拟环境以外的系统路径。

## 目录

| 路径 | 用途 |
| --- | --- |
| `start.sh` | 后台启动 `openviking-server`，等待 `/health` 就绪 |
| `stop.sh` | 停止服务（含残留进程清理） |
| `status.sh` | 查看进程 / 健康状态 |
| `doctor.sh` | 运行 `openviking-server doctor` 自检 |
| `build.sh` | 重新构建 RagFS + C++ 向量引擎并安装 Python 包 |
| `common.sh` | 脚本共享变量（仓库路径、PID、日志等） |
| `config/ov.conf` | 实际配置（工作区在 `data/`），**含密钥占位/可能含真实密钥，不提交** |
| `config/ov.conf.example` | 配置示例，可作为提交到 GitHub 的模板（仅含占位符） |
| `data/` | OpenViking 工作区（向量库、文件存储等） |
| `logs/server.log` | 服务日志 |
| `run/openviking.pid` | 进程 PID |
| `tools/` | 无 root 构建工具链：GNU make、`ld`/`ranlib` shim、OpenSSL 3.0 头文件与链接库 |

## 敏感文件与提交规则

- `config/ov.conf` 会被仓库根目录的 `.gitignore`（`memory-ext/.gitignore`）忽略：它可能包含真实密钥（`vlm.api_key`），**不要提交**。
- 需要版本化/分享配置时，提交 `config/ov.conf.example`（密钥一律写成 `${ENV_VAR}` 占位符）。
- `data/`、`logs/`、`run/` 以及本地第三方工具链 `tools/` 同样被忽略，避免把运行数据和大体积构建产物推到 GitHub。
- `start.sh` 首次运行时会用 `config/ov.conf.example` 生成 `config/ov.conf`（`__WORKSPACE__` 替换为本地 `data/` 路径）。

## 模型配置

`config/ov.conf` 当前使用：

- **Embedding**：本地 llama.cpp + `bge-small-zh-v1.5-f16.gguf`（512 维，CPU 推理，无需 API Key）。
  模型缓存在 `~/.cache/openviking/models/`，缺失时 `start.sh` 会从 `hf-mirror.com` 下载
  （HuggingFace 直连不可用）。
- **VLM**：本机 cc-switch 代理 `http://127.0.0.1:15721` 的 Anthropic 兼容接口，
  模型为 `anthropic/claude-sonnet-5`，密钥通过环境变量 `${ANTHROPIC_AUTH_TOKEN}` 注入。
  如果代理不可用或想换云端模型，编辑 `config/ov.conf` 的 `vlm` 段即可
  （provider 可选 `openai` / `volcengine` / `litellm` / `openai-codex` 等）。

启动前请确保当前 shell 已导出 `ANTHROPIC_AUTH_TOKEN`（cc-switch 环境通常已设置）。
否则 `start.sh` 会直接报错，也可以把 `vlm.api_key` 改成字面量密钥。

## 使用

```bash
cd /home/wangwei/wei/workspacePy/memory/memory-ext/openviking/deploy-local

./start.sh      # 启动，默认监听 127.0.0.1:1933
./status.sh     # 查看状态
./doctor.sh     # 配置/依赖自检
./stop.sh       # 停止
```

启动后：

- 健康检查：`curl http://127.0.0.1:1933/health`
- 就绪检查：`curl http://127.0.0.1:1933/ready`（当前 embedding / vectordb 均 ok）
- Web Studio：`http://127.0.0.1:1933/studio/`
- MCP 端点：`http://127.0.0.1:1933/mcp`（28 个工具）
- 数据与索引：`data/`

## 重新构建

`build.sh` 会依次执行：

1. `cargo build --release` 构建 RagFS（`crates/ragfs-python`），
   产物复制为 `openviking/lib/ragfs_python.abi3.so`；
   通过 `OPENSSL_NO_VENDOR=1 OPENSSL_DIR=tools/openssl` 使用本目录内解包的
   libssl-dev 头文件/链接库，避免依赖系统 `-dev` 包。
2. `setup.py build_ext --inplace` 构建 C++ 向量引擎（SSE3 / AVX2 / AVX512 三个变体）。
   需要 `CFLAGS/CXXFLAGS=-mpopcnt` 才能通过 clang 对 croaring `popcnt` intrinsic 的检查；
   构建系统使用 `tools/bin` 里的 GNU make 与 `ld`/`ranlib` shim（转发到 zig）。
3. 以 editable 模式安装 Python 包，提供 `openviking-server` 命令。
4. 如缺少 `llama_cpp`，从源码构建 `llama-cpp-python`
   （`-DGGML_NATIVE=OFF -DGGML_OPENMP=OFF`，适配本机 zig/clang 工具链）。
5. 确保本地 GGUF 嵌入模型已下载。

依赖源统一使用清华镜像；本机无法直连 PyPI / HuggingFace。

## 备注

- 服务以单进程（`--workers 1` 默认）后台运行，日志追加写入 `logs/server.log`。
- `ov.conf` 中 `${VAR}` 会在加载时展开；缺失的变量会保留原文并给出告警。
- 修改 `ov.conf` 后需 `./stop.sh && ./start.sh` 使配置生效。
