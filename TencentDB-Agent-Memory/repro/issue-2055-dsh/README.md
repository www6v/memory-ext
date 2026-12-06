# issue #2055 端到端复现（dsh 0.2.2-rc.5）

对应分析文档：`../../issue/issue-2055-dsh-time-sampled-l0.md` 附录 A。

## 组成

| 文件 | 作用 |
|---|---|
| `driver.mts` | 用真实 deepseek-harness（tag `dsh-v0.2.2-rc.5`）的 headless 生产 profile 跑两个用户 turn，真实 `llm-deepseek` 请求打到本地抓包服务器，结果写 `/tmp/repro-2055/capture.json` |
| `repro.patch.yml` | 配置 overlay：启用 `@deepseek-ai/dsh-time-context` 且 `refreshIntervalMs: 0`（每个 step 都注入） |
| `proxy-extract.mts` | 把抓到的 body 交给真实 MemoryProxy `dshAdapter.classifyRequest` / `extractLatestUserMessage` / `recordTdaiTurn` 回放 |
| `capture-every-step.json.gz` | `refreshIntervalMs: 0` 的 4 条原始请求（gzip） |
| `capture-default.json.gz` | 默认 `refreshIntervalMs: 600000` 的 4 条原始请求（gzip） |
| `out-every-step.txt` / `out-default.txt` | 两组回放输出 |

抓包顺序固定为：#1 turn1 step1（返回 bash tool_use）、#2 并发 session-title、#3 turn1 step2（tool_result 后）、#4 turn2 step1。

## 前置

```bash
cd /home/wangwei/wei/workspacePy/harness/deepseek-harness
pnpm install --frozen-lockfile
(cd native/system && node --import tsx scripts/build.ts --host-addon-only)
```

`repro.patch.yml` 禁用了 `typert-loader` / `typert`：这两个包指向未构建的 `lib/`，与本链路无关。

## 运行

```bash
cd /home/wangwei/wei/workspacePy/harness/deepseek-harness

# 1) 真实 harness 跑 turn + 抓包
TSX_TSCONFIG_PATH=$PWD/tsconfig.json node_modules/.bin/tsx \
  /home/wangwei/wei/workspacePy/memory/memory-ext/TencentDB-Agent-Memory/repro/issue-2055-dsh/driver.mts

# 2) 真实 Proxy 记录函数回放
node_modules/.bin/tsx \
  /home/wangwei/wei/workspacePy/memory/memory-ext/TencentDB-Agent-Memory/repro/issue-2055-dsh/proxy-extract.mts \
  /tmp/repro-2055/capture.json
```

切换默认注入频率：把 `repro.patch.yml` 里 `refreshIntervalMs: 0` 改成 `600000`，重跑第 1、2 步。

`proxy-extract.mts` 默认读取
`/home/wangwei/wei/workspacePy/memory/TencentDB-Agent-Memory-feat-server_team/MemoryProxy/src`，
可用 `PROXY_SRC=<MemoryProxy/src 绝对路径>` 覆盖。

## 复现结果速览

`refreshIntervalMs: 0`：

| 请求 | 分类 | L0 的 user content | userLen |
|---|---|---|---|
| #1 turn1 step1 | main | 真实输入 + `Time sampled`（合并块） | 275 |
| #2 title | **main（误判）** | `Generate the session title…` | 100 |
| #3 turn1 step2 | main | 仅 `Time sampled` | 243 |
| #4 turn2 step1 | main | 真实输入 + `Time sampled` | 262 |

- 2 个用户 turn → 4 次 L0 写入；
- rc.5 的 Messages 序列化器会合并相邻同角色消息，`Time sampled` **不是**独立的 `role=user` 消息（修正 issue 原文）；
- `userLen` 随内容变化，未复现报告中的恒定 262；
- title-gen 请求因 `system` 移到顶层、`max_tokens: 4096` 被 `isDshTitleGen` 漏判，title 指令写进 L0。

默认 `600000`：step 2 不注入，但 `extractLatestUserMessage` 向前回退，重复写入 turn 1 的「真实输入 + 前言」；turn 2 的输入则是干净的。
