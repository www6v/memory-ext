# Issue #2055：dsh 的「Time sampled」前言吃掉了用户输入，L0 从头到尾没记到真实提问

> 仓库：`TencentCloud/TencentDB-Agent-Memory`
> Issue：[#2055 [Bug] dsh 接入下 L0 只记入运行时「Time sampled」时间快照，用户真实输入从未写入 L0（user-query-extractor 未识别新版前言消息）](https://github.com/TencentCloud/TencentDB-Agent-Memory/issues/2055)
> 状态：**Open / Backlog**，截至 2026-12-04 无评论、无关联 PR、无 assignee
> 报告环境：dsh (DeepSeek Harness) **0.2.2-rc.5**，source tag **v2.0.4**（`feat/server_team` @ `083c64b1`），image `agentmemory/memory-proxy:1.0.4`
> 本地源码：`/home/wangwei/wei/workspacePy/memory/TencentDB-Agent-Memory-feat-server_team`（`git describe` = **v2.0.4-6-gb388ad7**，比报告版本多 6 个提交）
> 标注：**【源码已确认】** 已在本机快照逐行核对；**【Issue 描述】** 仅来自 issue 正文；**【本机复现】** 用本机真实源码运行得出；**【建议】/【推断】** 本文推导
> 行号基于上述快照，报告版本可能存在 ±几行偏移

---

## 0. 一分钟看懂

### 打个比方

你在前台跟接待员说话，说完之后，门口的闸机自动往你手里塞了一张小纸条：
**「打卡时间：11 月 25 日 19:27，第 1 轮第 2 步」**——纸条上写的是 *user*。

档案员只抄「你手里最后一张纸」上的字，而且他手上的《纸条识别手册》只登记了旧款纸条（印着 `Current runtime context.`）。新款「打卡纸条」不在手册里，于是它被当成你说的原话，一字不差抄进了档案。

你真正说的那句「请帮我把发布窗口改到周五」，从此没有进过档案。

更麻烦的是：**每一轮、每一步之后都会塞一张新纸条**，所以档案里全是打卡时间，一句人话都没有。

```mermaid
flowchart LR
    A["dsh 一轮对话"] --> B["真实输入<br/>role=user"]
    B --> C["每一步再追加<br/>role=user<br/>Time sampled…"]
    C --> D["proxy 从后往前取<br/>第一条非空 user 消息"]
    D --> E["extractUserQueryText<br/>只拦 Current runtime context."]
    E --> F["L0 写入<br/>= 打卡时间前言"]
    F --> G["L1 蒸馏缺少用户原话"]
    D --> H["L1 召回查询词<br/>= 打卡时间 → 0 命中"]
```

一句话：**把「role=user」当成了「人在说话」，而 harness 恰好也用 role=user 塞元数据；识别元数据靠的是一份永远慢半拍的黑名单。**

### 结论速览

| 问题 | 答案 |
| --- | --- |
| Bug 是否真实存在？ | **是**。本机 v2.0.4-6-gb388ad7 源码逐行确认，并用真实源码跑出了复现结果【源码已确认】【本机复现】 |
| 直接根因 | `MemoryProxy/src/common/user-query-extractor.ts:122` 只拦 `Current runtime context.`，不认 `Time sampled while preparing turn …` |
| 为什么 L0 会被「覆盖」 | `tdai/recorder.ts:21` 的 `extractLatestUserMessage` 从后往前扫，取第一条「抽取后非空」的 user 消息；打卡前言抽取后非空，于是胜出 |
| 为什么是 100% 复现 | dsh 0.2.2-rc.5 在**每一步**都追加该消息；L0 的主请求判定不区分 step（`requestKind === "main"`），每步都写 |
| 只补一条丢弃规则够不够 | **不够**。独立消息形态能修好；但合并进同一条消息、L1 召回、turnSeq、新会话判定、首轮注入、skill buffer 仍会坏 |
| 最危险的连带问题 | L1 召回注入器用「最后一条 user 消息」做查询；修复抽取后查询变空串，注入器直接 `return []`——**召回会从「查到垃圾」变成「彻底不查」**【源码已确认】 |
| issue 里说的「结构性根源」 | **不成立**。已发布代码的 session id 来自 header（`x-deepseek-harness-session-id`），不是首条 user 消息；PR #1339 未合并【源码已确认】 |
| 正确修法方向 | 把「harness 元数据判定」收敛成**一个分类器**，对「人类轮次」做**从后往前、跳过元数据**的统一抽取；再补 L0 每轮一次写入 |
| 工作量 | 最小可用修复 ≈ 1 个文件 + 40 行；完整修复 ≈ 8 个文件 + 测试 |
| 风险 | 中低。真正需要小心的是行为面：L1 召回、turnSeq/trace、会话初始化都会随之改变 |

---

## 1. Issue 速览

### 1.1 报告内容（【Issue 描述】）

报告者把 dsh 通过 proxy baseURL（`/dsh/<spaceId>/v1/...`）接入，观察到：

1. **L0 只存了客户端运行时前言**，用户真实输入从未落库；
2. `tdai-recorder:write-l0` 日志里的 `userLen` **恒为 262**，与用户输入长度无关；
3. 同一轮对话被写了 **4 次** L0（几个工具步骤就写几条）；
4. L0 里按用户原话检索 **0 命中**；即使粘贴了类密钥字符串也搜不到（因为根本没写进去）；
5. L1 蒸馏缺少用户原话，只能从 assistant 的复述里捡到部分事实。

报告者给出的三条叠加因素（判断准确）：

| # | 因素 | 位置 |
| --- | --- | --- |
| 1 | dsh 在真实输入后追加独立的 `role=user` 消息 `Time sampled while preparing turn N, step M: <timestamp>…`，且**每步都追加** | 客户端行为 |
| 2 | proxy 取「最后一条非空 user 消息」 | `tdai/recorder.ts` + `common/user-query-extractor.ts` |
| 3 | 剥离清单只覆盖 `Current runtime context.` | `user-query-extractor.ts:122` |

报告者的期望：

- 把 `Time sampled while preparing turn` 与 `Current runtime context.` 同等对待，整条丢弃；
- `userLen` 应等于真实输入长度；
- 讨论「L0 记录首条 user 消息」是否更合理；
- 系统性扩展剥离清单（同一区域的 #1786 `skill_content` 污染）。

### 1.2 与既有 issue 的关系（【Issue 描述】+【源码已确认】）

| Issue | 关系 | 本机快照状态 |
| --- | --- | --- |
| #2028 | 同一根因（剥离清单缺项）。#2028 报的是「只影响第一句」，rc.5 变成「每步都追加」 | 未修 |
| #1786 | 同一提取器、同一条「黑名单」路线：`<skill_content>` 进入 L0 / 召回 | 未修（无相关代码） |
| PR #1339 | 报告者称「session id 已由首条 user 消息派生」 | **未合并**；已发布代码无此逻辑 |

> 一句话：这是**同一个设计缺陷的第三次报警**，只是每次触发它的 harness 元数据换了个名字。

---

## 2. 缺陷链路：逐行源码验证

### 2.1 dsh 到底往 messages 里塞了什么

`MemoryProxy/src/agent-adapters/dsh.ts:36-41` 的注释已经把「首帧 4 条 role=user」写清楚了：

```ts
// dsh 主对话在 body.messages 里塞 4 条 role=user:真实用户输入 +
// <system-reminder> 工作区指令 + `runtime context` 快照 + <available_skills> 列表
// —— proxy 侧提取最后一条 user 的 str content 时,取"从后往前第一条"就够;
// 实际用户输入通常在 messages[1](第一条 user)
```

这段注释本身就是缺陷的注脚：它假设「从后往前第一条 user 就是用户输入」，而 0.2.2-rc.5 在**真实输入之后**又加了一条 `Time sampled…`，这个假设当场失效。

两种协议下的消息形态：

```mermaid
flowchart TB
    subgraph openai["dsh 0.1.x（OpenAI Chat）"]
      O1["system"] --> O2["user：真实输入"]
      O2 --> O3["user：<system-reminder>"]
      O3 --> O4["user：Current runtime context."]
      O4 --> O5["user：<available_skills>"]
      O5 --> O6["user：Time sampled … step 2"]
      O6 --> O7["… 每一步再来一条 step 3 / step 4"]
    end
    subgraph anthropic["dsh 0.2+（Anthropic Messages）"]
      A1["system"] --> A2["user blocks：<br/>真实输入 + 元数据 text blocks<br/>（最后一块是 Time sampled）"]
    end
```

关键点：

- **每一步 LLM 调用都会重新采样一次**，所以一条用户消息会对应 N 条 step 前言；
- 在 Anthropic block 形态下，前言会和真实输入在**同一条 user 消息的不同 text block** 里（本机 rc.5 实测确认，见附录 A）；
- `recorder.ts:40-53` 的 `extractContentText` 会把所有 `text` / `input_text` 块用 `"\n"` 拼起来——合并形态因此真实存在。

### 2.2 抓取点：`extractLatestUserMessage`

`MemoryProxy/src/tdai/recorder.ts:21-30`【源码已确认】：

```ts
export function extractLatestUserMessage(messages: unknown[]): TdaiMessage | null {
  for (let i = messages.length - 1; i >= 0; i--) {
    const msg = messages[i] as Record<string, unknown>;
    if (msg?.role !== "user") continue;
    // 只取真实 user_query，避免把 harness 上下文写进 L0
    const content = extractUserQueryText(extractContentText(msg.content));
    if (content.trim()) return { role: "user", content };
  }
  return null;
}
```

两个细节非常关键：

1. **它其实是「从后往前、跳过抽取后为空的消息」**。这意味着：只要 `extractUserQueryText` 把 `Time sampled` 判成噪声并返回 `""`，循环会**自动继续向前**，找到真实输入。**独立消息形态仅靠补一条规则就能完全修好。**
2. 但在**合并形态**下，整条消息 `"真实输入\nTime sampled…"` 抽取后仍然非空（真实输入还在），于是返回的 content **后半段仍带前言**；若真实输入在前、前言在后，L0 会写成「人话 + 打卡时间」的拼接。需要**块级剥离**，不能只做整条判定。

还有一个**前置条件**：向后回退时，中间几条元数据消息必须都能被抽取为空。`<system-reminder>` 与 `Current runtime context.` 已被现有规则覆盖；`<available_skills>` 是否带标准闭合标签无法在本快照验证——`store.ts:723` 专门为 `"<system-reminder>\nA skill is a reusable"` 加了特判，暗示它的形态并不完全标准。若它抽取后非空，只补 `Time sampled` 的规则会让 L0 改写成「技能列表」而不是真实输入。**上线前应拿一份真实 dsh 请求体验证这条链路**，或者直接采用 5.2 的统一分类器方案（不依赖中间消息恰好可剥离）。

### 2.3 过滤点：`extractUserQueryText`

`MemoryProxy/src/common/user-query-extractor.ts`【源码已确认】：

```ts
// :84
export const DSH_RUNTIME_CONTEXT_PREFIX = "Current runtime context.";

// :102-104
export function isDshRuntimeContextSnapshot(text: string): boolean {
  return text.trimStart().startsWith(DSH_RUNTIME_CONTEXT_PREFIX);
}

// :115 起
export function extractUserQueryText(raw: string): string {
  if (isClaudeCodeInternalPrompt(raw)) return "";
  // :122
  if (isDshRuntimeContextSnapshot(raw)) return "";
  // …<user_query> 优先、XML 标签剥离、行级丢弃、frontmatter 剥离…
}
```

`Time sampled` 既不以 `Current runtime context.` 开头，也不匹配任何 XML 标签 / 行级规则 / frontmatter 规则——它**完整地穿透**整个过滤器，以原文返回【本机复现】。

### 2.4 为什么 `userLen` 恒为 262（【推断】，可由源码解释）

`MemoryProxy/src/tdai/client.ts:141-154`：

```ts
log.info("tdai-recorder:write-l0", {
  ...
  userLen: (messages[0]?.content ?? "").length,
});
```

`userLen` 记录的就是**最终写进 L0 的第一条消息长度**。

- 独立消息形态下，抽到的内容是固定模板 `Time sampled while preparing turn N, step M: <ISO 时间戳>`（外加可能的固定尾巴），长度只随轮次/步数位数微调 → 观测值可近似恒定；
- 若是合并形态，`userLen` 必然随用户输入长度变化。**本机用真 dsh 0.2.2-rc.5 实测正是合并形态**（`serialize.ts` 合并相邻同角色消息，见附录 A），同一次会话的三个请求分别得到 275 / 243 / 262，不存在恒定值；
- 因此报告者的恒定 262 更像来自「`Time sampled` 是独立 user 消息」的部署形态（0.1.x 字符串消息，或未做同角色合并的客户端/协议），真实输入在**前一条** user 消息里；rc.5 的 Messages 协议本身不会再产生这个签名。

这也解释了为什么「粘贴类密钥字符串搜不到」：那段文本根本没进入 L0，不是检索的问题（前提是它出现在 step ≥ 2 的请求里，或前言被单独成条；rc.5 的 turn 首个 step 会把真实输入和前言一起写进去，见附录 A）。

### 2.5 本机复现（【本机复现】）

用本机快照真实源码运行（`node --experimental-strip-types`，工作目录 `MemoryProxy/`）。`extractUserQueryText` 直接 import 真实文件；`extractLatestUserMessage` 因源码里 `import "./user-query-extractor.js"` 的 `.js` 后缀无法被 Node 类型剥离解析，按 `recorder.ts:21-30` 原样复制了三行逻辑（其余未改）。

输入与输出：

```text
1) 整条为打卡前言
   in : "Time sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z\nCurrent workspace: /home/dev/proj"
   out: "Time sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z\nCurrent workspace: /home/dev/proj"
   ↑ 期望 ""，实际原样返回

2) 人话 + 换行 + 前言（合并形态）
   in : "请帮我把发布窗口改到周五\n\nTime sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z"
   out: "请帮我把发布窗口改到周五\n\nTime sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z"

3) 旧前缀（对照）
   in : "Current runtime context.\n…"
   out: ""                                  ← 已有规则生效

4) extractLatestUserMessage（真实输入 + 前言两条消息）
   out: {"role":"user","content":"Time sampled while preparing turn 1, step 2: …"}
   ↑ 真实输入被跳过

5) Anthropic block 形态（真实输入块 + 前言块）
   out: 同 4，仍是前言
```

turnSeq 侧同样跑过真实 `countHumanTurns`（`turnSeq.ts:50-62`）：

```text
messages = [user 真实输入, user Time sampled(step 2), user Time sampled(step 3)]
countHumanTurns(..., "openai")    => 3
countHumanTurns(..., "anthropic") => 3
```

一条人话被记成三轮；每一步还各算一轮。

结论：**issue 描述的现象在本机快照 100% 复现，且比报告描述的链路更宽**（见第 3 节）。

---

## 3. 影响面：远不止「L0 内容错了」

issue 描述的是 L0 现象，但同一条「取最后一条 role=user」假设散布在 6 条链路上。下面逐条给出源码位置与后果。

### 3.1 链路全景

```mermaid
flowchart TB
    R["dsh main 请求<br/>(每一步一次)"] --> S1["L0 提取<br/>recorder.ts:21"]
    R --> S2["L1 召回注入<br/>l1-recall-injector.ts:49"]
    R --> S3["turnSeq / Langfuse<br/>turnSeq.ts:50"]
    R --> S4["会话初始化判定<br/>store.ts:707 / init.ts:289"]
    R --> S5["首轮注入<br/>context.ts:73"]
    R --> S6["skill buffer<br/>normalize-conversation.ts:345"]
    S1 --> D1["L0 = Time sampled 前言"]
    S2 --> D2["查询词 = 前言 → 0 命中"]
    S3 --> D3["turnSeq 每步 +1 → 每步一个 trace"]
    S4 --> D4["首帧被判为『有历史』"]
    S5 --> D5["first_turn 注入永不触发"]
    S6 --> D6["技能记忆写入前言"]
```

### 3.2 L0：内容错 + 每步重复写

**内容错**已由第 2 节确认。

**重复写**的门控在协议 runner 里【源码已确认】：

- OpenAI Chat：`openai-chat.ts:1022` 对 auxiliary 请求把 `tdaiClient` 置空，main 请求每步都持有 client；非流式在 `:1641` 写、流式在 `:2084` 写；
- Anthropic：`anthropic.ts:549` 定义 `memoryTurn = requestKind === "main"`；非流式 `:1691`、流式 `:2037` 写。

dsh 的每个工具步骤都是一次独立 main 请求，所以一轮 3 个工具步骤 + 1 个终答 = **4 条 L0**，与报告者观测一致。中间步骤的 assistant 内容为空，`recordTdaiTurn` 只推入 user 消息（`recorder.ts:32-38`），于是 L0 里出现多条「只有 user」的记录。

Core 侧也不做内容去重【源码已确认】：

```ts
// MemoryCore/src/gateway/v2-router.ts:749-757
if (store.insertL0Batch && !embedding) {
  await store.insertL0Batch(acceptedRecords);
} else {
  for (const record of acceptedRecords) {
    // …embedding 计算省略…
    await store.upsertL0(record, emb);
  }
}
// :765
const rounds = messages.filter((m) => m.role === "user").length;
```

`rounds` 把元数据消息也计成对话轮次，进而驱动 L1 流水线通知。**每个工具步骤都会触发一次阈值增长**，L1 被反复唤醒。

```mermaid
sequenceDiagram
    participant U as 用户
    participant D as dsh
    participant P as MemoryProxy
    participant C as MemoryCore
    U->>D: 请帮我把发布窗口改到周五
    D->>P: step 1（真实输入）
    P->>C: L0 #1（真实输入）
    D->>P: step 2（+ Time sampled）
    P->>C: L0 #2（Time sampled）
    D->>P: step 3（+ Time sampled）
    P->>C: L0 #3（Time sampled）
    D->>P: step 4 终答
    P->>C: L0 #4（Time sampled + 回答）
```

### 3.3 L1 蒸馏：没有用户原话可抽

L1 抽取 prompt 把 L0 消息渲染成 `[id] [role] [timestamp]: content`（`MemoryCore/src/core/prompts/l1-extraction.ts:409-445`），并要求按 user 发言判断语言。当 user 侧只有「打卡时间」：

- 语言判断退化（元数据是英文，可能把中文会话判成英文）；
- persona / instruction / work_* 类事实缺少第一人称来源，只能从 assistant 的复述里反推；
- 与报告者观察一致：「只能恢复部分事实」。

### 3.4 L1 召回：**当前已经是 0 命中，naive 修复后会变成「完全不查」**

`MemoryProxy/src/injection/injectors/tdai-l1-recall-injector.ts:49-56`【源码已确认】：

```ts
const lastUser = getLastUserMessage(ctx);      // ← 返回最后一条 user 消息（打卡前言）
if (!lastUser) return [];
const query = extractUserQueryText(getMessageText(lastUser)).trim().slice(0, 2048);
if (!query) return [];                        // ← 修复抽取后，这里直接退出
```

`getLastUserMessage`（`injection/context.ts:63-68`）只按 role 找最后一条。

因此存在一个非常隐蔽的陷阱：

| 阶段 | 查询词 | 实际召回 |
| --- | --- | --- |
| 现状 | `Time sampled while preparing turn …` | FTS/向量都几乎 0 命中（**等于没召回**） |
| 只修 extractor | `""` | `return []`（**确定没召回**，且无日志） |
| 正确修法 | 向前回退到「最后一条人类消息」 | 恢复召回 |

也就是说：**如果只按 issue 建议补一条剥离规则上线，dsh 的 L1 召回会从「静默失效」变成「代码层面明确跳过」**。必须在同一批改动里把查询选取改成「从后往前扫，跳过抽取后为空的消息」。

### 3.5 turnSeq / Langfuse / ClickHouse：一轮被拆成 N 轮

`MemoryProxy/src/turnSeq.ts:28-62`【源码已确认】：

```ts
function isHumanUserContent(content: unknown): boolean {
  if (typeof content === "string") return !content.startsWith("<system-reminder>");
  // array 分支：任一块不以 <system-reminder> 开头即视为人类
}
export function countHumanTurns(messages, protocol): number {
  … if (isHumanUserContent(m.content)) count += 1;
}
```

`Time sampled` 不以 `<system-reminder>` 开头 → 每一步都 +1。本机实测：1 条真实输入 + 2 条 step 前言 → **3 轮**。

`resolveMonotonicTurnSeq`（`turnSeq.ts:95-119`、`:140-148`）把 `localTurnSeq` 当 marker：marker 一变就分配新序号。step 前言让 marker 每步都变 → **每个工具步骤拿到一个新的 turnSeq**。而 Langfuse traceId 由 `sessionKey + turnSeq` 派生（`langfuse.ts:121-130`）：

```ts
export function langfuseTurnTraceId(sessionKey: string, turnSeq: number): string {
  const seed = `${sessionKey}:${turnSeq}`;
  …
}
```

后果：一轮对话在 Langfuse 里显示成 N 个 turn / N 条 trace；ClickHouse 的 `turn_seq` 聚合（`clickhouse.ts:1003` 等）同样被放大。成本归因、轮次统计、调试链路全部失真。

### 3.6 会话初始化：dsh 首帧被误判为「有历史」

`MemoryProxy/src/session/store.ts:704-728` 的注释写得很清楚：

```ts
// 若原样计数 userCount>1 会把 dsh 首帧误判为"有历史",触发 markerless
// one-shot bypass,session-init form 永远不弹。这里跳过 dsh 元数据 user 消息,
// 只计"真用户输入"。
```

但跳过清单只有三条【源码已确认】：

```ts
if (
  c.startsWith("<system-reminder>") ||
  isDshRuntimeContextSnapshot(c) ||          // Current runtime context.
  c.startsWith("<system-reminder>\nA skill is a reusable")
) continue;
```

`Time sampled` 不在其中 → 首帧（真实输入 + 3~4 条元数据 + 1 条前言）`userCount ≥ 2` → `tryHistoryScan` 判定「有历史」→ markerless one-shot bypass / session-init 表单逻辑走错分支。

同一份跳过清单在 `MemoryProxy/src/session/codebuddy/init.ts:288-306` 的 `isFreshCBConversation` 里**又复制了一遍**，同样缺项。

`MemoryProxy/src/session/session-key.ts:90-103` 的 `isFreshConversation` 更彻底：**任何** user 消息都计数，没有任何 dsh 跳过逻辑。

### 3.7 首轮注入：`user.first_turn` 永不触发

`injection/context.ts:73-75`：

```ts
export function isFirstTurn(ctx: AgentContext): boolean {
  return ctx.messages.filter((m) => m.role === "user").length === 1;
}
```

dsh 首帧就有 4 条以上 user 消息 → 永远不为 1 → `injection/pipeline.ts:435-449` 的 `user.first_turn` 分支永不执行。凡是挂在首轮注入上的能力（首次场景说明、初始 L1 摘要等）对 dsh 全部失效。

### 3.8 skill buffer / asset-import：另一条没走 extractor 的旁路

skill 归一化没有走 `extractUserQueryText`，而是直接调用 adapter【源码已确认】：

```ts
// MemoryProxy/src/skill/normalize-conversation.ts:345（anthropic）/ :388（openai）
const userText = adapter.extractUserText(content);
```

dsh 适配器的实现（`agent-adapters/dsh.ts:109-111`）是 `extractLastUserText`（`common/user-text-extractor.ts:15`）：

- v0.1 字符串形态：直接返回整条 → 前言原样进入 skill buffer；
- v0.2 block 形态：返回**最后一个 text 块** → 恰好就是前言块。

`agents/asset-import.ts:220-232` 的 `isHarnessNoise` 同样只有 `Current runtime context` 一项，无法拦截新前言。

### 3.9 影响矩阵

| # | 链路 | 位置 | 现状 | 只加「整条丢弃」后 |
| --- | --- | --- | --- | --- |
| 1 | L0 用户内容（独立消息） | `tdai/recorder.ts:21` | 写成前言 | ✅ 自动恢复真实输入（循环继续向前扫；前提是中间元数据均可剥离为空，见 2.2） |
| 2 | L0 用户内容（合并消息） | 同上 + extractor | 人话+前言 | ❌ 仍带前言，需块级剥离 |
| 3 | L0 写入频次 | `openai-chat.ts:2084` / `anthropic.ts:2037` | 每步 1 条 | ❌ 仍每步 1 条 |
| 4 | L1 蒸馏输入 | `MemoryCore/.../v2-router.ts:765` | 无用户原话 | ⚠️ 有原话，但重复 N 次 |
| 5 | L1 召回查询 | `tdai-l1-recall-injector.ts:54-55` | 垃圾查询 ≈ 0 命中 | ❌ 查询为空 → `return []` |
| 6 | turnSeq / trace | `turnSeq.ts:50-62` | 每步 +1 | ❌ 不变 |
| 7 | 新会话判定 | `store.ts:707-728`、`init.ts:289-306` | 首帧被判有历史 | ❌ 不变 |
| 8 | `isFreshConversation` | `session-key.ts:90-103` | 计数含元数据 | ❌ 不变 |
| 9 | 首轮注入 | `context.ts:73-75` | 永不触发 | ❌ 不变 |
| 10 | skill buffer | `normalize-conversation.ts:345/388` | 前言进 buffer | ❌ 不变（不走 extractor） |
| 11 | asset-import 噪声表 | `agents/asset-import.ts:220-232` | 缺项 | ❌ 需补 |

> 结论：**issue 只看到了 1/11，最小修复只覆盖 1/11。** 这不是「加一行」的 bug。

---

## 4. 对 issue 中「结构性根源」的修正

报告者在期望里写了两条值得单独讨论的判断。第一条不成立，第二条方向是错的——但错得有价值，因为它指向了真正的设计问题。

### 4.1 「session id 已由首条 user 消息派生（PR #1339）」

**不成立**【源码已确认】。已发布代码的 session id 解析在 `MemoryProxy/src/session/session-key.ts:10-38`：

```ts
const SESSION_HEADER_PRIORITY = [
  "x-parent-conversation-id", "x-conversation-id", "x-session-id", "session-id",
  "x-claude-code-session-id",
  "x-deepseek-harness-session-id",   // ← dsh 在这里
  "x-chat-id", "x-thread-id",
] as const;

export function extractSessionId(headers, body?): string | null {
  for (const key of SESSION_HEADER_PRIORITY) { … return value; }
  const metadata = body?.client_metadata;
  … session_id …
  return null;
}
```

- dsh 每次请求都带 `x-deepseek-harness-session-id`（`agent-adapters/dsh.ts:11-14` 的抓包注释），session id **与 user 消息内容无关**；
- 仓库里也搜不到 `dsh-der-` / first-user-message 派生逻辑，PR #1339 未合并。

因此「L0 取首条 user 消息」与「session id 取首条 user 消息」**并不存在规则打架**。把 session id 的来源当成论据，会误导修复方向。

### 4.2 「L0 改记首条 user 消息」

**方向错误**【建议】。考虑多轮会话：

```text
第 1 轮：A（真实问题 1）
第 2 轮：A, B（真实问题 2）
第 3 轮：A, B, C（真实问题 3）
```

若 L0 永远取「首条 user 消息」，则每一轮都写入 A，B/C 永远进不了 L0——只是把「每轮都写前言」换成了「每轮都写第一句」，问题从「全空」变成「全旧」。

报告者真正想表达的应该是：**当前轮的「第一条人类消息」**（即最后一条 assistant 之后的第一条 human user 消息），而不是整个会话的第一条。dsh 的 agent 循环在一轮内会追加多条 user 消息（真实输入 + 元数据 + 工具回显），所以需要的是「本轮内向前扫到人类输入为止」，而不是「从头取第一条」。

> 正确语义：**最后一条「人类」user 消息** = 从后往前扫，跳过 `extractUserQueryText` 判空的元数据，取第一条非空。这正是 `extractLatestUserMessage` 现在的循环结构——它唯一缺的是分类器把新前言判空。

### 4.3 真正的结构性根因

不是「两条规则打架」，而是两件事：

1. **语义假设错误**：全仓多处把 `role === "user"` 当作「人类在说话」。而 harness（CC / CodeBuddy / dsh / workbuddy）都把元数据塞进 user role。这个假设在 `recorder.ts`、`context.ts`、`turnSeq.ts`、`store.ts`、`init.ts`、`session-key.ts`、`normalize-conversation.ts`、`asset-import.ts` 各自独立成立。
2. **例外用黑名单维护**：每出现一种新元数据，就要在 5~8 处跳过清单里各补一行。`Current runtime context.`（本次修复 90a3d37 引入）→ `skill_content`（#1786）→ `Time sampled`（#2055），同一条路已经走了三次。

所以修复不应再是「在 122 行再加一个 startsWith」，而是：

- 在 extractor 内定义**唯一的 harness 元数据分类器**；
- 所有「这是不是人类输入」的判断统一走该分类器；
- 对「最后一条人类消息 / 人类轮次数」提供共享 helper，禁止各模块自己数 role。

这样下一次 harness 加新前言时，只需改一个文件。

---

## 5. 修复设计

### 5.1 方案 A：只补一条「整条丢弃」规则（issue 建议）

改动最小，只需在 `user-query-extractor.ts` 增加前缀判定：

```ts
export const DSH_TIME_SAMPLED_PREFIX = "Time sampled while preparing turn";

const DSH_TIME_SAMPLED_RE =
  /^Time sampled while preparing turn \d+,\s*step \d+: \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/;

export function isDshTimeSampledSnapshot(text: string): boolean {
  return DSH_TIME_SAMPLED_RE.test(text.trimStart());
}

export function isDshHarnessMetadata(text: string): boolean {
  return isDshRuntimeContextSnapshot(text) || isDshTimeSampledSnapshot(text);
}

// extractUserQueryText 内，替换第 122 行
if (isDshHarnessMetadata(raw)) return "";
```

注意两点【本机复现】：

1. **必须要求冒号后紧跟 ISO 时间戳**（`\d{4}-\d{2}-\d{2}T…`）。只匹配 `startsWith("Time sampled while preparing turn")` 会误伤真实用户提问——本机测试过 `"Time sampled while preparing turn 1, step 2: 是什么意思？"`（没有时间戳），宽松规则会把它当噪声丢弃，收紧后原样保留。
2. `extractLatestUserMessage` 的循环会继续向前扫，**独立消息形态下真实输入会自动恢复**——这是最小方案的唯一亮点。

验证结果（真实源码）：

| 输入 | 方案 A 输出 | 评价 |
| --- | --- | --- |
| 整条前言 | `""` | ✅ |
| `真实输入\n\n前言`（合并） | `真实输入\n\n前言` | ❌ 仍带尾巴 |
| 真实输入 + 独立前言两条消息 | 真实输入 | ✅ |
| 形似提问但无时间戳 | 原样保留 | ✅ |
| 前言后空行再接真实文本 | 真实文本保留，前言删除 | ✅（块级实现时） |

结论：**A 只能作为 hotfix 的第一步，不能作为完整修复。**

### 5.2 方案 B：分层修复（推荐）

#### B1. 唯一分类器 + 块级剥离（已验证）

在 `MemoryProxy/src/common/user-query-extractor.ts` 中：

```ts
export const DSH_RUNTIME_CONTEXT_PREFIX = "Current runtime context.";
export const DSH_TIME_SAMPLED_PREFIX = "Time sampled while preparing turn";

/**
 * 只认「turn N, step M: <ISO 时间戳>」这个完整签名。
 * 不要求整条消息以它开头 —— 合并消息里它出现在中间/末尾。
 */
const DSH_TIME_SAMPLED_RE =
  /^Time sampled while preparing turn \d+,\s*step \d+: \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/;

export function isDshTimeSampledSnapshot(text: string): boolean {
  return DSH_TIME_SAMPLED_RE.test(text.trimStart());
}

/** 所有 dsh/harness 追加的 role=user 元数据统一入口。 */
export function isDshHarnessMetadata(text: string): boolean {
  return isDshRuntimeContextSnapshot(text) || isDshTimeSampledSnapshot(text);
}

/**
 * 块级剥离：从 Time sampled 行开始，丢弃整块，直到空行为止。
 * 用于「真实输入 + 前言」被拼进同一条消息的形态。
 */
export function stripDshTimeSampledBlocks(text: string): string {
  if (!text.includes(DSH_TIME_SAMPLED_PREFIX)) return text;
  const lines = text.split("\n");
  const out: string[] = [];
  let dropping = false;
  for (const line of lines) {
    if (!dropping && DSH_TIME_SAMPLED_RE.test(line.trimStart())) {
      dropping = true;
      continue;
    }
    if (dropping) {
      if (line.trim() === "") dropping = false; // 空行结束本块
      continue;
    }
    out.push(line);
  }
  return out.join("\n");
}
```

接入 `extractUserQueryText`：

```ts
export function extractUserQueryText(raw: string): string {
  if (isClaudeCodeInternalPrompt(raw)) return "";
  if (isDshRuntimeContextSnapshot(raw)) return "";   // 旧前言：整条丢弃

  // …<user_query> 优先分支保持原样…

  let text = stripDshTimeSampledBlocks(raw);         // ← 新增，取代 `let text = raw`
  if (!text.trim()) return "";                       // 整条都是打卡前言
  // …其余 2a/2b/2c 流程不变…
}
```

> 这里**不要**对 `isDshTimeSampledSnapshot` 直接 `return ""`：合并形态可能是「前言块 + 空行 + 用户后补的话」，先块级剥离再判空，才能保住后半段。`isDshHarnessMetadata` 保留给 store / init / turnSeq 这类只需要布尔判定的消费者。

已验证的边界行为：

```text
"Time sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z\nCurrent workspace: …"
  → ""

"请帮我把发布窗口改到周五\n\nTime sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z"
  → "请帮我把发布窗口改到周五"（块剥离残留的空行由后续折叠步骤清掉）

"Time sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z\n\n请继续"
  → "请继续"（前言在前也能保住后补的话）

"前一句\n\n请继续"（无前言）
  → 原样保留

"Time sampled while preparing turn 1, step 2: 是什么意思？"
  → 原样保留（无 ISO 时间戳，不误伤）
```

> 设计取舍：用「空行结束块」而不是「删到消息末尾」，是为了保留用户在前言之后继续输入的可能（issue 的独立消息形态其实不需要这段逻辑；它是为合并形态兜底）。

#### B2. 所有「人类输入」判定统一走分类器

| 位置 | 现状 | 改法 |
| --- | --- | --- |
| `tdai/recorder.ts:21` | 已按抽取结果判空 | 无需改（B1 后自动生效） |
| `session/store.ts:722` | `isDshRuntimeContextSnapshot(c)` | 换 `isDshHarnessMetadata(c)` |
| `session/codebuddy/init.ts:299` | 同上 | 换 `isDshHarnessMetadata(c)` |
| `turnSeq.ts:28-43` | 只看 `<system-reminder>` | 改为 `extractUserQueryText(...)` 判空 |
| `injection/context.ts:73` `isFirstTurn` | 数 role=user | 数「人类 user 消息」 |
| `session/session-key.ts:90` `isFreshConversation` | 数 role=user | 跳过元数据 |
| `skill/normalize-conversation.ts:345/388` | 直接用 adapter 文本 | 再过一遍 `extractUserQueryText` |
| `agents/asset-import.ts:220-232` | 黑名单缺项 | 补 `DSH_TIME_SAMPLED_PREFIX` |

其中 `turnSeq.isHumanUserContent` 需要注意 block 形态：数组 content 需要先按 text 块拼接（与 `recorder.ts:40-53` 的 `extractContentText` 同语义），再交给 extractor。建议把这段拼接抽成共享函数，避免三份实现漂移。**【建议】**

#### B3. L1 召回：只换「查询来源」，不换「注入落点」

这是最容易改错的一处。`pipeline.ts:448-462` 的 `user.before` 把召回块 prepend 到**最后一条 user 消息**（采样消息）上——这是对的，模型需要在上下文末尾看到记忆。不要为了取查询词而把 `getLastUserMessage` 全改掉，否则召回块会落到历史中间。

正确做法：注入器内部向前找「最后一条人类消息」作为查询，注入落点保持最后一条消息不变。

```ts
// injection/injectors/tdai-l1-recall-injector.ts
function getLastHumanQuery(ctx: AgentContext): string {
  for (let i = ctx.messages.length - 1; i >= 0; i--) {
    const m = ctx.messages[i];
    if (m.role !== "user") continue;
    const q = extractUserQueryText(getMessageText(m)).trim();
    if (q) return q.slice(0, 2048);
  }
  return "";
}

const query = getLastHumanQuery(ctx);
if (!query) return [];
```

#### B4. turnSeq / 新会话 / 首轮注入

- `countHumanTurns` 改用 extractor 判空后，同一轮内所有 step 的计数恒为 N，`localTurnSeq` marker 不变 → Redis 复用同一 turnSeq → **同一轮共享一个 Langfuse trace**（`turnSeq.ts:108-122` 的 marker 逻辑本来就是为此设计的）；
- `store.ts` / `init.ts` 换分类器后，dsh 首帧恢复「真·新会话」判定；
- `isFirstTurn` 改为「人类 user 消息数 == 1」，`user.first_turn` 注入恢复。

#### B5. L0 每轮一次写入 / 幂等去重

即使 B1-B4 全部修好，L0 仍有 N 条重复记录（内容相同、assistant 为空）。两种方案：

**方案 B5-1：只在终态步骤写 L0（推荐）**

- OpenAI Chat：无 tool_calls 的响应（流式看 `toolCallAccumulators.size === 0`，非流式看 `assistantMessage.tool_calls` 为空）；
- Anthropic：`stop_reason !== "tool_use"`；
- 效果：一轮一条，含真实提问 + 最终回答，语义最干净；
- 代价：用户中途打断/客户端断连时可能没有终态响应 → 本轮不写 L0。据 #2028 描述，dsh 客户端在 `[DONE]` 后立即断开，flush 窗口本来就紧张，这一点需要与 #2028 一起验证。

**方案 B5-2：按 `(sessionId, turnSeq, sha256(userContent))` 去重**

```text
Redis SET l0:dedup:<session>:<turnSeq>:<hash> 1 NX EX 600
命中 → 跳过本次 L0 写入
```

- 优点：不改变写入时机，多副本安全；
- 前提：turnSeq 必须先由 B4 修正（否则每步 turnSeq 不同，去重键失效）；
- 可作为 B5-1 的兜底。

**建议**：B5-1 先按 `agentSource === "dsh"` 灰度，B5-2 作为通用兜底。**【建议】**

### 5.3 落地顺序与 PR 切分

| PR | 内容 | 行为变更面 | 风险 |
| --- | --- | --- | --- |
| PR-1 | B1 分类器 + 块级剥离 + 单测（恢复被删测试） | 仅影响以该前缀开头的消息 | 低 |
| PR-2 | B2 消费者统一 + B3 召回查询回退 + B4 turnSeq/首轮/新会话 | dsh 的 L1 召回、trace、session-init 行为会变 | 中 |
| PR-3 | B5 L0 写入频次（dsh 灰度）+ 去重兜底 | 所有 dsh 会话的 L0 条数 | 中 |

**PR-1 与 PR-2 应同版本发布**：单独上 PR-1 会让 L1 召回从「垃圾查询 0 命中」变成「空查询直接 return」，虽然后果相同，但排障时少了一条日志线索。建议 PR-1 里顺手在 `query` 为空时打一条 debug 日志（`l1_recall.skip_empty_query`），便于灰度观察。

### 5.4 测试：仓库当前没有任何测试文件

【源码已确认】：

```text
$ find MemoryProxy/src -name "*.test.ts" | wc -l
0
```

而 `MemoryProxy/vitest.config.ts` 仍包含 `src/__tests__/**/*.test.ts`。这不是偶然：

- `90a3d37`（修 `Current runtime context.` 的先例）同时新增了 `src/common/__tests__/user-query-extractor.test.ts`（59 行）；
- 该文件在 `220af62`（`feat: release v2.0.2-beta.1`）中被删除；
- 此后所有 harness 噪声问题（#1786、#2028、#2055）都没有回归测试兜底。

建议随 PR-1 恢复该测试文件，并补以下用例：

| 用例 | 期望 |
| --- | --- |
| 整条 `Time sampled … <ISO>` | `""` |
| `真实输入\n\nTime sampled … <ISO>` | 只剩真实输入 |
| 真实输入 + 独立前言两条消息 → `extractLatestUserMessage` | 取真实输入 |
| `Time sampled while preparing turn 1, step 2: 是什么意思？` | 原样保留 |
| 前言块后空行再接真实文本 | 真实文本保留 |
| `Current runtime context.` | `""`（回归） |
| `<system-reminder>` / `<skill_content>` | 现有行为不变（回归） |
| 1 真实 + 2 前言 → `countHumanTurns` | `1` |
| 同上 → `isFirstTurn` | `true` |
| 注入器：最后一条是前言 | 查询为真实输入 |

---

## 6. 复现方法（可复制）

在本机快照上，把下面脚本放到 `MemoryProxy/`（与 `src/` 同级）执行：

```bash
cd TencentDB-Agent-Memory-feat-server_team/MemoryProxy
cat > /tmp/repro-2055.mts <<'TS'
import { extractUserQueryText } from "./src/common/user-query-extractor.ts";

const SAMPLED = "Time sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z";
const cases = [
  SAMPLED + "\nCurrent workspace: /home/dev/proj",
  "请帮我把发布窗口改到周五\n\n" + SAMPLED,
  "Current runtime context.\nfoo",
  "Time sampled while preparing turn 1, step 2: 是什么意思？",
];
for (const c of cases) {
  console.log(JSON.stringify(extractUserQueryText(c)));
}
TS
node --experimental-strip-types /tmp/repro-2055.mts
```

实测输出：

```text
"Time sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z\nCurrent workspace: /home/dev/proj"
"请帮我把发布窗口改到周五\n\nTime sampled while preparing turn 1, step 2: 2026-11-25T19:27:00.000Z"
""
"Time sampled while preparing turn 1, step 2: 是什么意思？"
```

第 1、2 条即缺陷；第 3 条是已修复的旧前言对照组；第 4 条是收紧正则后的误伤对照组。

`extractLatestUserMessage` / `countHumanTurns` 的复现同理：前者从 `src/tdai/recorder.ts` 复制 3 行循环（`.js` import 后缀无法被 Node 类型剥离解析），后者直接 import `src/turnSeq.ts`。

---

## 7. 可直接贴到 issue 的补充评论

> 已在本地 v2.0.4-6-gb388ad7 上独立复现，确认报告的现象和三条叠加因素都成立。补充几点，供修复时参考：
>
> **1. 最小修复（只把 `Time sampled` 判成整条噪声）能修好「独立消息」形态，但修不好「合并消息」形态。**
> `extractLatestUserMessage` 是从后往前扫、跳过抽取为空的消息，所以独立消息会自然回退到真实输入。但 dsh 0.2+ 的 Anthropic block 形态会把真实输入和元数据拼进同一条消息（`extractContentText` 用 `\n` 拼接），这时需要**块级剥离**（从 `Time sampled` 行删到下一个空行），否则 L0 会写成「人话 + 打卡时间」。
>
> **2. 只改 extractor 会连带打掉 L1 召回。**
> `tdai-l1-recall-injector.ts:54-55` 用「最后一条 user 消息」做检索词；修复后该消息抽取为空，注入器直接 `return []`。需要在注入器里向前回退到「最后一条人类消息」。建议与 extractor 改动同批发布。
>
> **3. 同一条假设还影响另外几处，建议一起收敛：**
> - `turnSeq.ts:50` `countHumanTurns` 把每条前言算一轮 → 每个工具步骤一个 Langfuse trace（本机实测 1 真实 + 2 前言 = 3 轮）；
> - `session/store.ts:707` 和 `session/codebuddy/init.ts:289` 的新会话判定跳过清单缺这一项 → dsh 首帧被误判为「有历史」；
> - `injection/context.ts:73` `isFirstTurn` 数 role=user → `user.first_turn` 注入永不触发；
> - `skill/normalize-conversation.ts:345/388` 直接走 adapter 的 `extractUserText`，完全绕开 extractor → skill buffer 直接写入前言；
> - `agents/asset-import.ts:220` 的 `isHarnessNoise` 同样缺这一项。
>
> **4. 关于「结构性根源」的两点修正：**
> - 已发布代码的 session id 来自 header 优先级列表（含 `x-deepseek-harness-session-id`）和 `client_metadata.session_id`（`session-key.ts:10-38`），并非首条 user 消息；PR #1339 也未合并，因此不存在「两条规则打架」。
> - 「L0 改记首条 user 消息」在多轮场景会把第一轮提问重复写 N 次，建议语义改为「最后一条人类消息」（跳过 harness 元数据后从后往前扫），而不是固定取首条。
>
> **5. L0 重复写与内容抽取是两个独立问题。** 修好抽取后，一轮仍会写 N 条相同记录（每个 main 请求都写，核心侧不去重）。建议只在无 tool_calls 的终态响应写 L0，或按 `(session, turnSeq, content hash)` 做幂等去重。
>
> **6. 顺带一提：仓库当前没有任何测试文件。** `90a3d37` 加的 `user-query-extractor.test.ts` 在 `220af62` 被删了，`vitest.config.ts` 的 include 仍指向不存在的目录。建议本次恢复并补充上表用例。

---

## 8. 相关 issue 与仓库观察

| 项 | 结论 |
| --- | --- |
| #2028 | 同根因（同一 extractor、同一「最后一条 user」假设），但报告只影响首句；rc.5 变成每步追加，影响整段会话。**建议与 #2055 合并修** |
| #1786 | `<skill_content>` 污染同一提取器，本机快照**仍未修**（全仓无相关处理）。如果这次做成统一分类器，可以顺手一起收掉 |
| PR #1339 | 未合并；已发布代码无 first-user-message 派生逻辑（`session-key.ts:10-38`） |
| `90a3d37` | 先例修复：同时改 extractor、recorder、store、init，并加了 59 行测试。**本次应沿用同一形态**，但需多覆盖 6 个消费者 |
| 测试现状 | `find MemoryProxy/src -name "*.test.ts"` = 0；测试文件在 `220af62`（v2.0.2-beta.1）被删 |
| 版本号 | 仓库 tag v2.0.4，`MemoryProxy/package.json` 仍是 0.1.0，镜像 tag 1.0.4（issue 也提到三者不一致）。排障时以 git tag 为准 |
| issue 质量 | 报告者定位准确、给了两个复现方法和期望行为，是一份高质量 bug report；唯一需要修正的是「session id 来源」与「首条 user 消息」这两处推断 |

---

## 9. 附录：证据清单

| 结论 | 证据 |
| --- | --- |
| 新前言未被过滤 | `common/user-query-extractor.ts:115-122`（只有 `isDshRuntimeContextSnapshot`） |
| 旧前言判定 | `common/user-query-extractor.ts:84,102-104` |
| L0 取最后一条非空 user 消息 | `tdai/recorder.ts:21-30`；数组 content 拼接 `:40-53` |
| 块形态下前言是最后一个 text 块 | `agent-adapters/dsh.ts:99-111`；`common/user-text-extractor.ts:15` |
| `userLen` 来源 | `tdai/client.ts:141-154` |
| 每个 main 请求写 L0 | `openai-chat.ts:1022,1641,2084`；`anthropic.ts:549,1691,2037` |
| Core 不按内容去重 | `MemoryCore/src/gateway/v2-router.ts:749-757` |
| 元数据被算作对话轮次 | `MemoryCore/src/gateway/v2-router.ts:765` |
| L1 prompt 需要 user 发言 | `MemoryCore/src/core/prompts/l1-extraction.ts:409-445` |
| L1 召回查询取最后一条 user 消息 | `injection/injectors/tdai-l1-recall-injector.ts:49-56` |
| `getLastUserMessage` 只按 role | `injection/context.ts:63-68` |
| turnSeq 计数含元数据 | `turnSeq.ts:28-43,50-62` |
| marker 变化 → 新 turnSeq | `turnSeq.ts:108-122,137-160` |
| traceId = hash(sessionKey+turnSeq) | `langfuse.ts:121-130` |
| 新会话判定跳过清单缺项 | `session/store.ts:704-728`；`session/codebuddy/init.ts:288-306` |
| `isFreshConversation` 无跳过 | `session/session-key.ts:90-103` |
| 首轮判定数 role=user | `injection/context.ts:73-75`；`injection/pipeline.ts:435-449` |
| skill buffer 绕开 extractor | `skill/normalize-conversation.ts:345,388` |
| asset-import 噪声表缺项 | `agents/asset-import.ts:220-232` |
| 先例修复与测试 | `git show --stat 90a3d37` |
| 测试被删 | `git log --diff-filter=D -- MemoryProxy/src/common/__tests__/user-query-extractor.test.ts` → `220af62` |
| 当前无测试 | `find MemoryProxy/src -name "*.test.ts"` = 0 |

---

## 10. 一句话总结

**这不是「某个前缀忘了加」，而是「用黑名单维护 role=user 语义」的老账在 dsh rc.5 上集中爆了。**
最小修复能救 L0 的独立消息形态，但会顺手把 L1 召回从「静默 0 命中」变成「显式跳过」；完整修复必须同时收敛「人类消息判定」的 6 个消费者，并解决每步重复写 L0。建议按 PR-1（分类器 + 块级剥离 + 测试）→ PR-2（消费者统一 + 召回回退）→ PR-3（L0 写入频次）推进，且 PR-1/PR-2 同版本发布。

---

## 附录 A（2026-12-04 补充）：端到端复现 dsh 0.2.2-rc.5

第 2.5 节是「静态函数级」复现。本附录用**真实 deepseek-harness 源码**（`/home/wangwei/wei/workspacePy/harness/deepseek-harness`，checkout 即 tag `dsh-v0.2.2-rc.5`）跑完整 agent turn，把真实发出的 Anthropic Messages 请求喂给 MemoryProxy 的真实记录函数，确认 issue 描述在 rc.5 上的**实际报文形态与偏差**。复现资产在 `repro/issue-2055-dsh/`。

### A.1 方法

- **真实侧**：`bootProductionProfile` 启动仓库自带的 `headless` 生产 profile；`agent-loop` 配 `deepseek-official / deepseek-flash`；`llm-deepseek` 的 Messages adapter 原样发出 `POST /messages`；`DEEPSEEK_BASE_URL` 指向本地抓包服务器（SSE 返回 Anthropic 事件）。第一轮先回一个 `bash` `tool_use`，于是同一 turn 产生 step 1 / step 2 两个主请求；再跑第二个用户 turn。
- **注入配置**：overlay 插入 `@deepseek-ai/dsh-time-context`，`refreshIntervalMs: 0`（每个 eligible step 都注入）——这是复现 issue「每一步都追加」所必需的 shipped 配置项；另跑一组默认值 `600000` 作对照。
- **Proxy 侧**：把抓到的每个 body 原样传给真实 `dshAdapter.classifyRequest`、`extractLatestUserMessage`、`recordTdaiTurn`（`MemoryProxy/src/...`，未改一行），用 fake client 捕获最终 `addConversation` 载荷。
- 环境细节：node 24.21、`pnpm install --frozen-lockfile`；`native/system` 需先构建 `system.node`；overlay 里禁用了 `typert-loader` / `typert`（未构建 `lib/`，与本次链路无关）。本轮 `bash` 工具因缺 sandbox backend 返回了错误 tool_result，但报文结构与成功执行完全一致（`tool_result` + 下一步注入）。

### A.2 抓到的报文形态（关键修正）

rc.5 的 `packages/llm/llm-deepseek/src/serialize.ts` 会**合并相邻同角色消息**：

```ts
if (previous?.role === wireRole) previous.content.push(...content)
```

所以 `time-context` 插件虽然往 `decision.messages` 里 append 了一条独立的 `createUserMessage`，到了线上**并不是独立的 `role=user` 消息**，而是被并进前一条 user 消息的最后一个 text block：

| 请求 | 触发 | 末条 user 消息的 blocks | `Time sampled` 文本长度 |
|---|---|---|---|
| #1 | turn 1 / step 1 | `[text 真实输入, text <system-reminder>, text Time sampled]` | 261 |
| #2 | session title（并发） | `[text "Generate the session title…"]` | — |
| #3 | turn 1 / step 2 | `[tool_result, text Time sampled]`（**没有真实文本**） | 243 |
| #4 | turn 2 / step 1 | `[text 真实输入, text Time sampled]` | 252 |

这与 issue 原文「独立的 role=user 消息」**不符**：至少 rc.5 + Messages 协议下不存在独立消息。后果是两种缺陷形态并存——step 1 的 L0 是「真实输入 + 时间前言」，step ≥ 2 的 L0 才是「只剩时间前言」。

### A.3 Proxy 真实输出（`refreshIntervalMs: 0`）

| 请求 | `classifyRequest` | `extractLatestUserMessage().content` | `userLen` | L0 写入 |
|---|---|---|---|---|
| #1 | main | `请帮我把发布窗口改到周五\n\nTime sampled … step 1 …` | 275 | ✅ |
| #2 | **main（应为 auxiliary）** | `Generate the session title from this JSON array…` | 100 | ✅（污染） |
| #3 | main | `Time sampled … step 2 …`（真实输入丢失） | 243 | ✅ |
| #4 | main | `再帮我确认一下周报\nTime sampled … step 1 …` | 262 | ✅ |

**两个用户 turn、共 4 个 main 请求 → 4 次 L0 写入**。`userLen` 实测 275 / 243 / 262，随内容变化，**没有复现报告中的恒定 262**（原因见 2.4 的修正）；但核心症状成立：#3 这条记录里没有任何用户原话，粘贴的密钥/需求在该步之后不可检索。

### A.4 默认配置对照（`refreshIntervalMs: 600000`）

| 请求 | 注入 | `extractLatestUserMessage().content` | `userLen` |
|---|---|---|---|
| #1 | 有（本 turn 首次） | 真实输入 + 前言 | 275 |
| #2 | — | title 指令 | 100 |
| #3 | **无**（10 分钟内节流） | 回退到 turn 1 的消息：真实输入 + 前言 | 275 |
| #4 | 无 | `再帮我确认一下周报`（干净） | 9 |

结论：issue 的「**每一个 step 都追加**」只在 `refreshIntervalMs: 0`（或单步耗时超过 10 分钟）时成立；默认 10 分钟节流下，step 2 不注入，但 `extractLatestUserMessage` 会**向前回退**到上一条非空 user 消息，于是把上一 turn 的「真实输入 + 前言」**重复写一遍**——重复写 L0 的问题与注入频率无关。

### A.5 顺带发现：rc.5 的 title-gen 请求被误判为 main

抓包 #2 的 body：

```json
{
  "system": "Create a concise title for an AI coding-assistant session …",
  "max_tokens": 4096,
  "thinking": { "type": "disabled" },
  "messages": [{ "role": "user", "content": "Generate the session title from this JSON array of human messages: …" }]
}
```

而 `MemoryProxy/src/agent-adapters/dsh.ts` 的 `isDshTitleGen` 仍按 2026-08-14 的 **OpenAI Chat** 抓包判：

- 要求 `messages[0].role === "system"` 且以固定前缀开头——但 Messages 协议里 `system` 是顶层字段，`messages[0]` 永远是 user；
- 要求 `max_tokens <= 128`——rc.5 实际是 4096。

两个条件都不满足 → `classifyRequest` 返回 `main`（本机用真实函数验证），title 指令被当成用户输入写进 L0。这是与 #2055 同源的「adapter 判据落后于协议」问题，建议一并修：标题判据改为「顶层 `system` 以固定前缀开头 + `tools` 缺失 + `thinking.disabled`」，去掉 `max_tokens` 上限，并补 Messages 形态的回归用例。

### A.6 复现入口

```bash
# 一次性准备
cd /home/wangwei/wei/workspacePy/harness/deepseek-harness
pnpm install --frozen-lockfile
(cd native/system && node --import tsx scripts/build.ts --host-addon-only)

# 跑真实 turn，抓包写到 /tmp/repro-2055/capture.json
TSX_TSCONFIG_PATH=$PWD/tsconfig.json node_modules/.bin/tsx \
  /home/wangwei/wei/workspacePy/memory/memory-ext/TencentDB-Agent-Memory/repro/issue-2055-dsh/driver.mts

# 用真实 Proxy 函数回放
node_modules/.bin/tsx \
  /home/wangwei/wei/workspacePy/memory/memory-ext/TencentDB-Agent-Memory/repro/issue-2055-dsh/proxy-extract.mts \
  /tmp/repro-2055/capture.json
```

目录内容：`driver.mts`（真实 harness 启动 + 抓包）、`repro.patch.yml`（overlay，`refreshIntervalMs: 0`）、`proxy-extract.mts`（真实 recorder 回放）、`capture-every-step.json.gz` / `capture-default.json.gz`（两组原始报文）、`out-every-step.txt` / `out-default.txt`（回放输出）。
