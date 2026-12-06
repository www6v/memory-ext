# OpenViking Peer Mode 分析

> 分析对象：本地源码 `OpenViking`（即 volcengine/OpenViking）
> 说明：Peer 相关实现分散在 server / session / retrieve / storage / gateway / CLI / SDK 多层，本文引用的行号以分析时的本地快照为准。
> 结论先行：OpenViking 里没有一个名为 `peer_mode` 的开关。"Peer Mode" 是对**以 Peer（稳定交互对象）为一等公民的一整套上下文组织机制**的统称，由四个可独立开启的机制组成：写入归属、读取视图、召回范围、客户端 peer 派生。

---

## 0. TL;DR

| 问题 | 答案 |
| --- | --- |
| Peer 是什么 | 当前 **User** 之下的一个**稳定交互对象**的命名空间，例如某个人、某个 agent、某个客户、某个项目 |
| 存在哪里 | `viking://user/{user_id}/peers/{peer_id}/memories/...` 与 `viking://user/{user_id}/peers/{peer_id}/resources/...` |
| 是不是租户 | **不是**。租户边界是 `account_id`，用户边界是 `user_id`，Peer 只是 user 内部的内容分区 |
| 是不是权限 | **不是硬权限**。`actor_peer_id` 只是请求级视图过滤器；持有同一 user key 的人可以任意指定或省略 peer |
| 怎么写进去 | 消息的 `peer_id`（记忆归属）+ `memory_policy.peer.enabled`（是否提取 peer 记忆） |
| 怎么读出来 | 请求头 `X-OpenViking-Actor-Peer`（视图）+ `peer_scope: actor/all`（召回范围） |
| 典型用途 | 多 agent 各自记忆、客服按对话方分记忆、编码 agent 按 git 仓库分记忆、多模型/多工具对比 |
| 真正的隔离 | 用**独立 User 身份/Key**；不要用 Peer 当租户或权限边界 |

一句话：**Peer 是"记忆归属于谁 / 这次请求只看谁"的软分区维度，不是账号体系。**

---

## 1. 概念定位：Account → User → Peer

```mermaid
flowchart LR
    A["Account: acme<br/>租户/计费/成员边界"] --> U["User: alice<br/>数据所有者 + 服务访问身份"]
    U --> M["user/alice/memories<br/>Alice 自己的长期记忆"]
    U --> R["user/alice/resources<br/>Alice 私有资源"]
    U --> S["user/alice/sessions<br/>会话归档（仍归 Alice）"]
    U --> P["user/alice/peers<br/>Peer 集合"]
    P --> P1["peers/review-agent<br/>memory + resources"]
    P --> P2["peers/research-agent<br/>memory + resources"]
    P --> P3["peers/customer-42<br/>memory + resources"]
```

官方文档给的例子（`docs/en/getting-started/20-peers.md`）：

| 概念 | 本例中的含义 |
| --- | --- |
| Account `acme` | Alice 的团队 |
| User `alice` | 数据所有者与服务访问身份 |
| Peer `review-agent` | Alice 的稳定交互对象 |
| Session | 与某个对象的一次对话 |

关键点：

1. **Peer 不创建新的 User，也不签发凭证。** 即使 Peer 叫 `bob`，它也只是 Alice 空间里的一个对象，和真实用户 Bob 的个人空间是两回事。
2. **Peer 内容属于当前 User。** 生命周期跟随 user，不会变成跨用户共享资源。
3. **Session 仍归 User 所有。** `session_service` 在构造 Session 时会显式 `replace(ctx, actor_peer_id=None)`，即 actor peer 不影响会话归属（`openviking/service/session_service.py:243`）。
4. **ACL 不适用于 Peer 私有路径。** ACL 只作用于 `viking://resources/...` 共享资源；`viking://user/{user_id}/...` 是私有的，不接受 ACL（`docs/en/concepts/15-acl.md`）。

### 1.1 Peer ID 的命名约束

`peer_id` 必须是**单个安全路径段**（`openviking/core/peer_id.py:10` → `openviking/core/identifiers.py:12`）：

- 允许字符：`[a-zA-Z0-9_.@-]`
- 最多一个 `@`
- 不能是 `.` / `..`
- 最长 255 字符
- 不允许 `/`、`\`（HTTP 头里显式拒绝路径分隔符，`openviking/server/auth/__init__.py:67`）

---

## 2. "Peer Mode" 的四种形态

OpenViking 把 Peer 拆成了四条互相独立的能力线，可以单独使用，也可以组合：

| 形态 | 作用面 | 开启方式 | 默认 | 主要代码 |
| --- | --- | --- | --- | --- |
| **① Peer Memory Extraction（写入归属）** | 会话提交时，记忆写到 `peers/{peer_id}/` 还是用户根 | 消息 `peer_id` + `memory_policy.peer.enabled` | `peer.enabled=true`，但消息不带 peer 就写用户根 | `session/memory_policy.py`、`session/memory/memory_isolation_handler.py` |
| **② Actor Peer View（读取视图）** | 文件系统与检索只能看当前 user 的某一个 peer | `X-OpenViking-Actor-Peer` / `--actor-peer-id` / SDK `use_actor_peer()` | 关闭（无 actor peer 时看 user 全量） | `server/auth/__init__.py`、`core/namespace.py`、`core/retrieval_targets.py` |
| **③ Peer Recall Scope（召回范围）** | 语义召回是否扫其他 peer | `peer_scope: "actor" \| "all"` | `all`（跨 peer 扫描 + 降权） | `retrieve/context_assembler/gather.py` |
| **④ Peer Derivation（客户端派生）** | CLI/插件自动决定 peer 是谁 | 插件配置、`.openviking/config.json`、git origin | 编码插件按 git 派生；OpenClaw 默认 `none` | `examples/*-plugin/`、`openviking_gateway/` |

> 记忆口诀：**写用 `peer_id`，读用 `actor_peer_id`，召回广度用 `peer_scope`，客户端身份用 `peer_role` / workspace peer。** 这四个字段互不复用。

---

## 3. 总体架构

```mermaid
flowchart TB
    subgraph CALLERS["调用方"]
        CLI["ov CLI<br/>--actor-peer-id"]
        SDK["Python SDK<br/>use_actor_peer() contextvar"]
        GW["OpenViking Gateway<br/>X-OpenViking-Actor-Peer<br/>key.default_peer_id"]
        MCP["MCP / Agent Plugins<br/>peer_role / workspace peer"]
        HTTP["HTTP API<br/>X-OpenViking-Actor-Peer"]
    end

    subgraph ENTRY["请求入口"]
        AUTH["认证插件<br/>resolve_identity"]
        NORM["normalize_actor_peer_header<br/>单路径段校验"]
        CTX["RequestContext<br/>user + role + actor_peer_id<br/>+ group_ids + data_access"]
    end

    subgraph CAPS["四条 Peer 能力线"]
        W["① 写入归属<br/>message.peer_id<br/>memory_policy.self / peer"]
        V["② 读取视图<br/>actor_peer_id"]
        R["③ 召回范围<br/>peer_scope = all / actor<br/>other_peer_penalty"]
        D["④ 客户端派生<br/>peer_role / git workspace peer"]
    end

    subgraph SVC["服务层"]
        SES["Session Service<br/>add-message / commit"]
        EXT["记忆提取<br/>LLM structured output"]
        ISO["MemoryIsolationHandler<br/>self / peer 路由 + skip 诊断"]
        RET["Retrieval / Context Assembler<br/>target 解析 + 跨 peer 扫描"]
        FS["VikingFS / ACL 访问层<br/>is_hidden_by_actor_peer_view"]
    end

    subgraph STORE["viking:// 数据层"]
        U["user/{user_id}/memories<br/>user/{user_id}/resources"]
        P["user/{user_id}/peers/{peer_id}/<br/>memories + resources"]
        IX["内容索引 + 向量索引<br/>URI 前缀 & peer_id 标量过滤"]
    end

    CLI --> AUTH
    SDK --> AUTH
    GW --> AUTH
    MCP --> AUTH
    HTTP --> AUTH
    AUTH --> NORM --> CTX
    CTX --> W
    CTX --> V
    CTX --> R
    D --> W
    W --> SES --> EXT --> ISO
    ISO --> U
    ISO --> P
    V --> FS
    V --> RET
    R --> RET
    RET --> U
    RET --> P
    FS --> U
    FS --> P
    U --> IX
    P --> IX
```

### 3.1 核心数据结构

`RequestContext` 里只有两个与 Peer 有关的字段（`openviking/server/identity.py:295`）：

```python
@dataclass
class RequestContext:
    user: UserIdentifier
    role: Role
    group_ids: tuple[str, ...] = ()
    # Request-level view filter for the current user's peers collection.
    # This does not change tenant/user identity or session ownership.
    actor_peer_id: Optional[str] = None
    ...
```

`MemoryPolicy` 则控制"写不写、写什么类型"（`openviking/session/memory_policy.py:89`）：

```python
@dataclass
class MemoryPolicy:
    """Effective memory policy for one commit."""

    self_enabled: bool = True     # 是否提取"关于用户自己"的记忆
    peer_enabled: bool = True     # 是否提取"关于某个 peer"的记忆
    memory_types: Optional[set[str]] = None
    enable_working_memory: bool = False
```

---

## 4. 写入路径：一条消息如何变成 Peer 记忆

### 4.1 端到端流程

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant S as Session Service
    participant P as MemoryPolicy
    participant X as 记忆提取 LLM
    participant I as MemoryIsolationHandler
    participant F as VikingFS + 索引

    C->>S: POST /api/v1/sessions<br/>{memory_policy:{self:{enabled:false}, peer:{enabled:true}}}
    S-->>C: session_id

    C->>S: add-message<br/>{role:"user", peer_id:"review-agent", content:"我偏好三列表格..."}
    Note over S: 消息持久化时保留 peer_id

    C->>S: session commit
    S->>P: 解析 memory_policy
    P-->>S: self_enabled=false, peer_enabled=true

    S->>S: allowed_peer_ids =<br/>当前提交窗口内所有 user 消息的 peer_id 集合
    Note over S: 只认 role="user" 的消息<br/>assistant 消息的 peer_id 不参与归属

    S->>X: 会话 + 每种记忆类型的输出 schema
    Note over X: schema 中动态加入可选字段 peer_id<br/>枚举值 = allowed_peer_ids

    X-->>S: operations<br/>[{memory_type:"preferences", peer_id:"review-agent", fields:{...}}]

    S->>I: calculate_memory_uris(schema, operation, context)

    alt 未给 peer_id，且 self 记忆开启
        I->>F: viking://user/alice/memories/preferences/...
    else 未给 peer_id，但窗口内只有唯一 peer
        I->>F: viking://user/alice/peers/review-agent/memories/preferences/...
    else peer 不在 allowed_peer_ids
        I-->>S: skip: PEER_NOT_ALLOWED
    else peer 记忆被禁用
        I-->>S: skip: PEER_MEMORY_DISABLED
    end

    F-->>C: archive_uri + memory_diff.json
```

### 4.2 关键实现点

**（1）`allowed_peer_ids` 是从消息里推导的，不是客户端随便声明的。**

`openviking/session/session.py:258`：

```python
def _message_peer_ids(messages: List[Message]) -> set[str]:
    return {
        peer_id
        for message in messages
        if (peer_id := safe_peer_id(getattr(message, "peer_id", None)))
    }
```

`_resolve_memory_extraction_scope()` 用它构造提取作用域（`session.py:275`）。这意味着：

- LLM 只能把记忆写到**本次提交里真实出现过的 peer**；
- 即使模型幻觉出一个 `peer_id`，也会被 `MemoryIsolationHandler` 以 `PEER_NOT_ALLOWED` 跳过；
- 空 / 非法 peer 会得到 `INVALID_PEER_ID`，不会污染命名空间。
- 模型**不输出** `peer_id` 时也有确定行为：`self` 开启 → 写用户根；`self` 关闭且窗口内只有唯一 peer → 隐式写该 peer；有多个 peer → `AMBIGUOUS_TARGET`。这条"隐式归属"让 `self.enabled=false` + 单对象会话无需模型显式指定 peer。

**（2）LLM 的输出 schema 会动态加入 `peer_id` 字段。**

`openviking/session/memory/schema_model_generator.py:120`：

```python
has_peer_scope = bool(role_scope and role_scope.peer_ids)
...
if has_peer_scope and memory_type.peer_enabled and not has_ranges:
    field_definitions["peer_id"] = (
        Optional[str],
        Field(None, description=(
            "Stable peer identity to write peer memory for. "
            "Use only when the memory describes a peer instead of the current user. "
            f"Available peer_id values in this session: {peer_values}"
        )),
    )
```

所以模型看到的是一个**受约束的枚举**，而不是自由字符串。

**（3）不是所有记忆类型都支持 Peer。**

每个记忆类型模板有 `peer_enabled` 开关（`session/memory/dataclass.py:252`）。内置模板中：

- `preferences`、`entities`、`events`、`experiences`、`profile`、`skills`、`tools`、`trajectories`：默认 `peer_enabled: true`
- `cases`：显式 `peer_enabled: false`（`system_assets/memory/memory_templates/builtin/cases.yaml:18`）

`cases` 是 agent 训练/评测用的案例，属于用户级资产，因此不允许下沉到某个 peer。

**（4）`events` 走另一条路：从消息区间推导归属，而不是显式 `peer_id`。**

`events` 模板有 `ranges` 字段，`MemoryIsolationHandler._range_targets()`（`memory_isolation_handler.py:271`）不看显式 `peer_id`，而是读取区间内每条消息的 `peer_id` 推导目标：

1. 逐条消息解析目标，去重后非空 → 直接使用（区间跨多个 peer 时会得到多个目标，事件分别落到各自 peer）；
2. 没有目标时，只有"区间完整落在窗口内 + 至少一条消息 + 没有任何 **user** 消息"才允许回退到当前窗口的唯一目标；窗口里有多个 peer → `AMBIGUOUS_TARGET`；
3. 区间越界 → `INVALID_RANGES`；
4. 有 user 消息但无可用目标 → 按优先级选一个 skip code（如 `PEER_NOT_ALLOWED` / `PEER_MEMORY_DISABLED`）。

这避免了"一条事件横跨多个对话方"时的归属污染。

**（5）URI 重写规则。**

`MemoryIsolationHandler.calculate_memory_uris()`（`memory_isolation_handler.py:351`）把 schema 里的 `directory` 模板变量 `{{ user_space }}` 替换为：

- self → `alice`
- peer → `alice/peers/review-agent`

即同一个模板：

```yaml
directory: "viking://user/{{ user_space }}/memories/preferences"
```

在两种归属下分别渲染为：

```
viking://user/alice/memories/preferences/...
viking://user/alice/peers/review-agent/memories/preferences/...
```

`peer_user_space()` 就是这一行（`memory_isolation_handler.py:63`）：

```python
def peer_user_space(user_space: str, peer_id: str) -> str:
    """Return the user-space fragment for memory about a stable peer."""
    if peer_id == _SELF_PEER_ID:      # "__self"
        return user_space
    return f"{user_space}/peers/{peer_id}"
```

**（6）跳过原因是可观测的。**

每个被跳过的操作都会带 `MemoryOperationSkip`（`reason_code` + `reason`），包括：

| reason_code | 含义 |
| --- | --- |
| `MEMORY_TYPE_FILTERED` | 不在 `memory_policy.memory_types` 允许范围 |
| `SELF_MEMORY_DISABLED` | `self.enabled=false` 且无法落到 peer |
| `PEER_MEMORY_DISABLED` | `peer.enabled=false` |
| `INVALID_PEER_ID` | peer id 非法 |
| `PEER_NOT_ALLOWED` | peer 不在本次消息窗口 |
| `INVALID_RANGES` | 消息区间非法 |
| `AMBIGUOUS_TARGET` | 区间内多个 peer，无法唯一归属 |
| `NO_WRITABLE_TARGET` | 没有任何可写目标 |

这些会出现在 `memory_diff.json` 里，便于调试"为什么这条记忆没写进去"。

### 4.3 直接写 Peer 资源（绕过记忆提取）

Peer 的 `resources/` 是普通文件系统路径，可以直接写：

```bash
ov mkdir viking://~/peers/review-agent/resources
ov write viking://~/peers/review-agent/resources/brief.md \
  --mode create \
  --content "review-agent handles reviews. Use Issue / Impact / Recommendation columns." \
  --wait
```

`viking://~/peers/{peer_id}/resources` 也被 `add_targets.resource_uri` 接受（`openviking/server/config.py:79`），可以作为 ingest 的默认落点。

---

## 5. 读取路径：Actor Peer 如何收窄视图

### 5.1 请求进入

```mermaid
flowchart TD
    A["HTTP / MCP / CLI / SDK"] --> B["X-OpenViking-Actor-Peer: review-agent"]
    B --> C{"normalize_actor_peer_header"}
    C -- "含斜杠或反斜杠" --> C1["400 InvalidArgument"]
    C -- "非法字符" --> C1
    C -- "合法" --> D["RequestContext.actor_peer_id = review-agent"]
    C -- "缺失/空" --> D0["actor_peer_id = None<br/>（user 全量视图）"]

    D --> E{"操作类型"}
    E -- "fs: read / ls / tree / grep / stat" --> F["_is_accessible(uri, ctx)"]
    F --> G{"uri 在 user/{u}/peers/ 下?"}
    G -- "peers/review-agent/..." --> H["允许"]
    G -- "peers/other-agent/..." --> I["不可见 / 403"]
    G -- "非 peers 路径" --> J["按原有规则：<br/>user 自己的 memories/resources<br/>+ 共享 resources"]

    E -- "fs: write / move / delete" --> K["_ensure_access_many(..., WRITE/MANAGE)"]
    K --> L{"目标命中 hidden peer<br/>或递归覆盖 peers 根?"}
    L -- "是" --> M["403 Access denied"]
    L -- "否" --> N["按原有授权继续"]

    E -- "find / search / context assemble" --> O["resolve_retrieval_targets"]
    O --> P["默认目标目录<br/>见 5.2"]
    P --> Q{"peer_scope"}
    Q -- "actor" --> R["只查 user 自有 + 当前 peer"]
    Q -- "all（默认）" --> S["额外扫描 user/peers 全量<br/>其他 peer 命中降权"]
```

### 5.2 默认检索目标

`openviking/core/retrieval_targets.py:51`：

```python
def default_target_directories(
    ctx: Optional[RequestContext],
    *,
    context_type: Optional[ContextType] = None,
) -> List[str]:
    """Return default retrieval directories for a user context."""
    if not ctx or ctx.role == Role.ROOT:
        return []

    user_root = canonical_user_root(ctx)
    if context_type == ContextType.MEMORY:
        if ctx.actor_peer_id:
            return _dedupe(
                [
                    f"{user_root}/memories",
                    f"{user_root}/peers/{ctx.actor_peer_id}/memories",
                ]
            )
        return [user_root]
    if context_type == ContextType.RESOURCE:
        if ctx.actor_peer_id:
            return _dedupe(
                [
                    "viking://resources",
                    f"{user_root}/resources",
                    f"{user_root}/peers/{ctx.actor_peer_id}/resources",
                ]
            )
        return ["viking://resources", user_root]
    if context_type == ContextType.SKILL:
        return _dedupe([*_default_skill_targets(ctx), AGENT_SKILLS_ROOT])
    if ctx.actor_peer_id:
        return _dedupe(["viking://resources", *_default_user_root_targets(ctx)])
    return [user_root, "viking://resources"]
```

注意几个设计细节：

1. **Actor peer 视图下，用户级记忆仍然可见。** `{user_root}/memories` 永远在目标里；peer 视图只排除"其他 peer"，不排除"用户自己"。
2. **默认不扫 `peers` 根。** 只精确扫 `peers/{actor_peer_id}/memories|resources`，避免把别的 peer 带进来。
3. **共享资源仍然可见。** `viking://resources` 是账号级共享区，不受 peer 影响。
4. **显式指定 peer URI 时会被校验。** `_resolve_peer_target()`（`retrieval_targets.py:145`）会解析 `viking://user/{u}/peers/{target_peer}/{memories|resources}`，若 `target_peer != actor_peer_id` 则抛 `PermissionDeniedError`。

### 5.3 召回范围：`all` vs `actor`

`gather_candidates()`（`openviking/retrieve/context_assembler/gather.py:210`）的逻辑：

```python
peer_scope = "actor" if peer_scope == "actor" else "all"
user_root = canonical_user_root(ctx)
open_ctx = replace(ctx, actor_peer_id=None)
```

- 基础检索始终使用**带 actor peer 的 ctx**，目标目录是"用户自有 + 当前 peer"。
- 当 `peer_scope == "all"` 时，额外发起一次对 `{user_root}/peers` 的扫描，使用 `open_ctx`（去掉 actor peer），over-fetch 倍率 `OTHER_PEER_OVERFETCH = 4`（`params.py:39`）。
- 扫描结果只保留真正属于 `other_peer` 的命中，再打分类惩罚：

```python
penalty = penalties.get(category, 0.0) if origin == "other_peer" else 0.0
ranked_score = score - penalty
```

默认惩罚（`params.py:112`）：

| 类别 | 惩罚 |
| --- | --- |
| `events` / `entities` / 其他 memory | 0.1 |
| `preferences` / `experiences` / `resources` / `skills` | 0.02 |

排序时同分再按来源优先级：`actor_peer > self > other_peer`（`params.py:43`、`gather.py:645`）。

所以三种组合的语义是：

| 请求 | `peer_scope` | 召回内容 |
| --- | --- | --- |
| 无 actor peer | `all` | 用户全量内容（默认行为，等价于不用 Peer） |
| 有 actor peer | `all` | 用户自有 + 当前 peer 优先 + 其他 peer 降权兜底 |
| 有 actor peer | `actor` | 只有用户自有 + 当前 peer |
| 无 actor peer | `actor` | 没有可收窄的对象，行为等同 `all` |

### 5.4 文件系统层的可见性

`openviking/core/namespace.py:197`：

```python
def is_hidden_by_actor_peer_view(uri: str, ctx: RequestContext) -> bool:
    """Return whether uri points to another peer hidden by the actor peer view."""
    suffix = _actor_peer_view_user_suffix(uri, ctx)
    return bool(
        suffix and len(suffix) >= 2
        and suffix[0] == "peers"
        and suffix[1] != ctx.actor_peer_id
    )
```

配套的 `may_include_hidden_actor_peers()`（`namespace.py:205`）用于判断"这个 URI 的子树里是否可能包含被隐藏的 peer"，主要保护**递归/批量操作**：

- `_is_accessible()`：隐藏的 peer 直接不可见（`_access.py:1075`）；
- 写/移/删：命中隐藏 peer 或递归覆盖 `peers` 根 → 403（`_access.py:474`）；
- 复制：递归复制源若可能包含隐藏 peer → 403（`_ops.py:649`）；
- `stat.count` / 目录条目 `count`：不统计可能含隐藏 peer 的目录（`_ops.py:1243`、`_ops.py:2542`）；
- reindex：拒绝协调包含隐藏 actor peer 的 scope（`service/reindex_executor.py:463`）。

这套设计是为了防止"我看不到，但我能通过递归操作/计数/重建索引侧信道推断或影响它"。

### 5.5 会话与历史的边界（重要）

`actor_peer_id` **只过滤 `peers` 集合**，不过滤：

- `user/{user_id}/memories`
- `user/{user_id}/resources`
- `user/{user_id}/sessions`
- `viking://resources` 共享资源

因此：

- 会话归档仍是 user 级的，可能包含多个 peer 的消息；
- 带 actor peer 的 `openviking_read` / `openviking_grep` 仍可读这些会话；
- Gateway 文档明确说明："conversations saved to the user's OpenViking sessions hold every peer's messages, which OpenViking tools such as `openviking_grep` and `openviking_read` can still read."（`docs/en/gateway/03-connect-clients.md`）

**结论：Peer 是"软的上下文分区"，不是"硬的隐私边界"。** 需要真隔离时，用独立 User。

---

## 6. 访问控制与安全模型

### 6.1 Peer 视图做了什么、没做什么

| 能阻止 | 不能阻止 |
| --- | --- |
| 通过 FS 读/列/树/搜索另一个 peer | 持有同一 user key 的人更换/省略 `actor_peer_id` |
| 通过 FS 写/移/删另一个 peer | 读用户级 memories/resources/sessions |
| 通过检索把另一个 peer 作为默认目标 | 读共享 `viking://resources` |
| 递归复制/统计/重建索引隐藏 peer | 在会话历史中看到其他 peer 的内容 |
| 上传 token 中途换 peer | 读取账号级共享资源 |

### 6.2 几个具体的防护点

**（1）上传/下载 token 绑定 actor peer。**

MCP 的 `add_resource` 先签发临时上传 token，token 里固定了 `actor_peer_id`（`server/upload_token_store.py:103`，参数 `:113`）：

```python
def issue(...) -> Tuple[str, float]:
    """Mint a fresh token bound to the caller identity and ingestion parameters.

    ``actor_peer_id`` is captured from the minting request's context so server-side
    auto-ingest keeps the caller's peer scope (reason-memory routing) — it is NOT taken
    from the later upload request's headers, which could be spoofed. Returns
    (token, expires_at).
    """
```

消费 token 时用的是 token 里的 peer，而不是上传请求头里的 peer，防止"上传阶段换一个 peer"。

**（2）Gateway 的 key 可以有默认 peer。**

`openviking_gateway/proxy.py:258`：

```python
def request_peer(headers, credential):
    """The peer of an ``X-OpenViking-Actor-Peer`` header, else the key's default peer.

    A blank header falls back to the default, so a client cannot drop a key's peer.
    """
```

空头也回退到 key 默认 peer，客户端不能靠"发空值"绕过。

**（3）Gateway 的 recall 与 tool 调用。**

`openviking_gateway/client.py:78-90`：

```python
def peer_header(peer):
    return {PEER_HEADER: peer} if peer else {}

def peer_argument(peer):
    return {"peer": peer} if peer else {}
```

- recall 总是带 peer；
- `recall_peer_scope == "actor"` 时额外发送 `peer_scope: "actor"`；
- OpenViking 工具调用只在 `actor` 模式下携带 peer（`openviking_gateway/tool_executor.py:427`：`peer = self.request.peer if actor else None`），默认 `all` 下工具不被 peer 收窄；唯一例外是 `search` 的 `context` 模式，它会显式补上 `peer_scope=actor`（:430）。

**（4）Session 路由忽略 actor peer。**

Gateway client 注释："`peer` is the actor peer for recall; OpenViking's session routes ignore it."（`client.py:201`）。服务端也确实在构造 Session 时清空 `actor_peer_id`（`session_service.py:243`）。

---

## 7. 各接入方式怎么用

### 7.1 HTTP API

```http
POST /api/v1/sessions
X-API-Key: <alice-key>
Content-Type: application/json

{
  "session_id": "peer-review-a",
  "auto_commit_policy": null,
  "memory_policy": {
    "self":  { "enabled": false },
    "peer":  { "enabled": true },
    "memory_types": ["preferences"]
  }
}
```

```http
POST /api/v1/sessions/peer-review-a/messages
X-API-Key: <alice-key>
Content-Type: application/json

{
  "role": "user",
  "peer_id": "review-agent",
  "content": "I prefer review recommendations in a table with Issue, Impact, Recommendation columns."
}
```

读请求：

```http
GET /api/v1/fs/ls?uri=viking://~/peers
X-API-Key: <alice-key>
X-OpenViking-Actor-Peer: review-agent
```

### 7.2 CLI

Peer 视图：

```bash
ov --actor-peer-id review-agent ls viking://~/peers
ov --actor-peer-id review-agent find "review-agent's preferred review format" \
  --uri viking://~/peers/review-agent/memories
```

持久化到配置（隐藏参数）：

```bash
# --actor-peer-id 是全局隐藏参数，可加在任意命令前
ov --actor-peer-id review-agent ls viking://~/peers

# 也可以持久化到已保存的配置（ConfigEditArgs 的隐藏参数）
ov config edit <name> --actor-peer-id review-agent
ov config edit <name> --clear-actor-peer-id
```

底层就是往请求里加 `X-OpenViking-Actor-Peer`（`crates/ov_cli/src/base_client.rs:377`）。

### 7.3 Python SDK

```python
from openviking_sdk import SyncHTTPClient, use_actor_peer

client = SyncHTTPClient(url="http://localhost:1933")

# 只影响当前 context（线程/协程安全，基于 contextvars）
with use_actor_peer("review-agent"):
    hits = client.find(query="review format")
    print(hits)

# 离开 with 后恢复为无 actor peer
```

实现（`sdk/python/openviking_sdk/actor_peer.py`）：

```python
_actor_peer_id: ContextVar[str | None] = ContextVar(
    "openviking_actor_peer_id", default=None
)

@contextmanager
def use_actor_peer(actor_peer_id: str | None) -> Iterator[None]:
    token = _actor_peer_id.set(_normalize_actor_peer_id(actor_peer_id))
    try:
        yield
    finally:
        _actor_peer_id.reset(token)

def _request_actor_peer_headers() -> dict[str, str]:
    actor_peer_id = get_actor_peer_id()
    return {"X-OpenViking-Actor-Peer": actor_peer_id} if actor_peer_id else {}
```

注意：这是**请求级**头，不是会话级；并发请求各自隔离（SDK 自带测试 `sdk/python/tests/test_actor_peer.py` 覆盖了异步并发与线程池场景）。

### 7.4 Gateway

客户端每请求发送：

```http
X-OpenViking-Actor-Peer: review-agent
```

Gateway 行为：

1. 解析并校验 peer（非法 → 400 `peer_invalid`，在到达上游模型之前）；
2. recall 带上该 peer；
3. 把本次请求的 user 消息以该 `peer_id` 存入 OpenViking 会话；
4. assistant 回复不写 peer；
5. 空头回退到 key 的 `default_peer_id`；
6. `recall_peer_scope=actor` 时，recall 与 OpenViking 工具都只到当前 peer。

单个对话内可以出现多个 peer 的 user 消息（群聊场景），每条消息保留"首次发送它的请求"的 peer。

### 7.5 OpenClaw 插件：`peer_role`

| `peer_role` | 谁获得 `peer_id` | 记忆落点 |
| --- | --- | --- |
| `none`（默认） | 不写 peer | `viking://user/{user}/memories` 共享 |
| `assistant` | assistant 消息 | `viking://user/{user}/peers/{assistant_id}/memories` |
| `sender` | user 消息（宿主提供的发送者） | `viking://user/{user}/peers/{sender_id}/memories` |
| `person` | 旧值，等同 `sender` | 同上 |

`peer_prefix` 只在 `peer_role=assistant` 时使用，生成 `<peer_prefix>_<sessionAgent>`。

实现（`examples/openclaw-plugin/routing/identity-routing.ts:35`）：

```ts
export function resolveOpenVikingMessagePeerId(params: {
  peerRole: OpenVikingPeerRole;
  role?: string;
  senderPeerId?: string;
  assistantPeerId?: string;
}): string | undefined {
  if (params.peerRole === "sender" && params.role === "user") {
    return params.senderPeerId;
  }
  if (params.peerRole === "assistant" && params.role === "assistant") {
    return params.assistantPeerId;
  }
  return undefined;
}
```

数据面则用 `resolveOpenVikingActorPeerId()` 把同一个 peer 作为 `X-OpenViking-Actor-Peer` 发送。

> 代码注释明确写了："Peer scoping is soft isolation."（peer 是软隔离）

### 7.6 编码 Agent 插件：Workspace Peer

Claude Code / Codex / OpenCode / DSH 等插件默认按 **git 仓库** 派生 workspace peer：

- 有 `origin`：使用归一化后的 origin URL，例如 `github.com-volcengine-openviking`；
- 无 `origin`：使用仓库根路径；
- 不是 git 仓库：**不发送 peer**，记忆进入用户级空间。

配置优先级（`docs/en/configuration/02-client.md`）：

| 配置 | 作用 |
| --- | --- |
| `peer.id` | 显式指定 peer，优先级最高 |
| `peer.source` | `"git"`（默认）/ `"cwd"` / `"none"` / 模板 |
| `.openviking/config.json` | 工作区级配置 |
| `OPENVIKING_PEER_ID` | 单进程环境变量 |
| `recall.peer_scope` | 读回时是否跨 peer |

目的：让"同一个仓库的所有 clone/worktree/子目录"共享一份项目记忆，而不同仓库互不污染。

---

## 8. 使用场景

### 8.1 场景矩阵

| 场景 | Peer 用什么 | 写入方式 | 读取方式 | 收益 |
| --- | --- | --- | --- | --- |
| **多 Agent 协作**（Alice 的助手 + review-agent + research-agent） | 每个 agent 一个 peer | 消息 `peer_id` + `memory_policy.peer` | `--actor-peer-id review-agent` | 每个 agent 只带自己的偏好/经验，互不串味 |
| **客服 / IM Bot 多对话方** | 每个客户一个 peer，如 `customer-42` | `peer_role=sender`，user 消息自动归因 | Gateway 每请求带 peer | 一个 bot 服务多人，各自长期记忆独立 |
| **编码 Agent 多项目** | 每个 git 仓库一个 peer | 插件按 origin 派生 | `recall.peer_scope: actor` | 项目记忆隔离，换仓库不串项目经验 |
| **多模型 / 多工具对比** | 每个模型/工具一个 peer | `peer_role=assistant` | 按 peer 召回 | 分别积累每个模型的偏好与失败模式 |
| **群聊 / 多参与者会话** | 每个参与者一个 peer | 每条 user 消息带自己的 `peer_id` | 按当前请求的 peer 召回 | 同一会话内区分不同人的事实与偏好 |
| **对象专属资料** | 每个对象一个 peer | 直接写 `peers/{id}/resources/` | `find --uri .../peers/{id}/resources` | 资料与记忆同域，检索时一起命中 |
| **SaaS 的终端用户记忆** | 每个终端用户一个 peer | 服务端代写 | 服务端代读 | ⚠️ 仅"软分区"；真隔离请用独立 User/Key |

### 8.2 典型场景一：多 Agent 各自记忆

Alice 的 assistant 经常和 `review-agent`、`research-agent` 协作：

```bash
# review-agent 的领域资料
ov mkdir viking://~/peers/review-agent/resources
ov write viking://~/peers/review-agent/resources/brief.md \
  --content "review-agent handles code reviews. Output: Issue / Impact / Recommendation."

# research-agent 的领域资料
ov mkdir viking://~/peers/research-agent/resources
```

之后：

```bash
# 只看 review-agent 的 Peer 集合
ov --actor-peer-id review-agent ls viking://~/peers
# → 只返回 review-agent

# 试图看 research-agent → 拒绝
ov --actor-peer-id review-agent ls viking://~/peers/research-agent/resources
# → PermissionDenied

# 在 review-agent 的范围内检索
ov --actor-peer-id review-agent find "review format" \
  --uri viking://~/peers/review-agent/resources
```

记忆侧：提交一条带 `peer_id=review-agent` 的 user 消息，并在会话策略里只开启 peer 提取：

```json
{
  "memory_policy": {
    "self": { "enabled": false },
    "peer": { "enabled": true },
    "memory_types": ["preferences"]
  }
}
```

结果：偏好写入 `viking://user/alice/peers/review-agent/memories/preferences/...`，Alice 自己的偏好不受影响。

### 8.3 典型场景二：一个客服 Bot 服务多个客户

```mermaid
flowchart LR
    U1["客户 A<br/>customer-42"] -->|"X-OpenViking-Actor-Peer: customer-42"| GW["Gateway<br/>一个 user key"]
    U2["客户 B<br/>customer-77"] -->|"X-OpenViking-Actor-Peer: customer-77"| GW
    GW --> OV["OpenViking<br/>user/support-bot/peers/..."]
    OV --> P1["peers/customer-42/memories<br/>客户 A 的偏好/历史"]
    OV --> P2["peers/customer-77/memories<br/>客户 B 的偏好/历史"]
    OV --> S["user/support-bot/memories<br/>Bot 自己的通用经验"]
```

配置：

```bash
openclaw config set plugins.entries.openviking.config.peer_role sender
```

效果：

- 客户 A 的消息写 `peers/customer-42/memories`；
- 客户 B 的消息写 `peers/customer-77/memories`；
- Bot 自己的通用经验仍可写用户级；
- 召回默认 `all`：当前客户优先，其他客户降权兜底；设为 `actor` 则完全不看其他客户。

⚠️ 这里的前提是"宿主能提供可靠的 sender 身份"。如果宿主不提供（例如 cron/heartbeat 转），插件会退化为无 peer 请求并告警，而不是失败。

### 8.4 典型场景三：编码 Agent 按仓库记忆

```json
// .openviking/config.json
{
  "version": 1,
  "peer": { "source": "git" },
  "recall": { "peer_scope": "actor" }
}
```

效果：

- 在 `github.com-volcengine-openviking` 仓库里记下的偏好/经验，只属于这个 peer；
- 换到另一个仓库，默认不会召回上一个项目的记忆；
- 同一个仓库的 clone、worktree、子目录共享同一 peer；
- fork 因为 `origin` 不同，天然是另一个 peer；
- 想合并两个仓库的记忆：在两边写同一个 `peer.id`。

### 8.5 典型场景四：多模型 / 多工具对比

```bash
# 每个模型一个 assistant peer
peer_role=assistant
peer_prefix=model
# → peers/model_gpt/...、peers/model_claude/...
```

每个模型积累自己的"擅长什么/怎么被纠正/工具调用习惯"，召回时只带当前模型的 peer，避免把一个模型的偏好套到另一个模型上。

### 8.6 什么时候不该用 Peer

| 想要 | 应该用什么 | 为什么 Peer 不够 |
| --- | --- | --- |
| 真正的数据隔离/合规 | 独立 `account_id` + 独立 user key | Peer 只是 user 内的路径分区 |
| 按人授权读共享资源 | ACL（`viking://resources`） | Peer 私有路径不接受 ACL |
| 跨团队共享某份知识 | 共享 `viking://resources` + ACL | Peer 内容默认只对当前 user 可见 |
| 防止同一 key 的调用方互相窥探 | 每个调用方一个 user key | 持有 user key 的人可以任意指定 peer |

---

## 9. 常见误解与坑

1. **"Peer 就是租户"** —— 不是。租户是 account，peer 连 user 都不改变。文档专门有一节 `peer_id does not define the tenant`（`docs/en/concepts/11-multi-tenant.md`）。
2. **"设了 actor peer 就安全了"** —— 不是。actor peer 是视图过滤；同 key 调用方可以省略或改成别的 peer。真正的隔离靠独立身份。
3. **"peer 会自动迁移/合并"** —— 不会。切换 peer id 不会搬动已有记忆；`peer_scope: all` 仍可能召回旧 peer 的内容，`actor` 下则需要额外查询旧 id（编码插件会做一次兼容查询）。
4. **"assistant 消息也能决定记忆归属"** —— 不能。`_is_peer_owner_message()` 只认 `role == "user"`。assistant 消息的 peer 不参与提取归属。
5. **"任意 peer 都能写"** —— 不能。只能写本次提交消息窗口里出现过的 peer（`allowed_peer_ids`），否则 `PEER_NOT_ALLOWED`。
6. **"`peer.enabled=true` 就会产生 peer 记忆"** —— 不会。还需要消息带 `peer_id`，且记忆类型 `peer_enabled=true`。
7. **"`cases` 也会按 peer 存"** —— 不会。`cases.yaml` 显式 `peer_enabled: false`。
8. **"会话也被 peer 隔离"** —— 不会。Session 仍是 user 级，历史里可能含多个 peer 的消息。
9. **"peer 数量无所谓"** —— peer 目录是懒创建的，但每个 peer 都会带来额外的目录/索引/摘要开销；不要用"每次任务一个 peer"这种粒度过细的用法。
10. **"recall 默认只看当前 peer"** —— 不是。默认 `all`，会跨 peer 扫描并降权；要严格只看当前 peer 需显式 `actor`。

---

## 10. 源码索引

| 关注点 | 文件 | 关键位置 |
| --- | --- | --- |
| Peer ID 规范化 | `openviking/core/peer_id.py` | `normalize_peer_id` / `safe_peer_id` |
| 标识符字符规则 | `openviking/core/identifiers.py` | `validate_identifier_part`（:12） |
| Peer 视图判定 | `openviking/core/namespace.py` | `is_hidden_by_actor_peer_view`（:197）、`may_include_hidden_actor_peers`（:205） |
| 默认检索目标 | `openviking/core/retrieval_targets.py` | `default_target_directories`（:51）、`_resolve_peer_target`（:145） |
| 请求头解析 | `openviking/server/auth/__init__.py` | `normalize_actor_peer_header`（:67）、`get_request_context`（:193） |
| RequestContext | `openviking/server/identity.py` | `RequestContext.actor_peer_id`（:305 附近） |
| 记忆策略 | `openviking/session/memory_policy.py` | `MemoryPolicy`（:89） |
| 提取作用域 | `openviking/session/session.py` | `_message_peer_ids`（:258）、`_resolve_memory_extraction_scope`（:275） |
| 记忆归属路由 | `openviking/session/memory/memory_isolation_handler.py` | `peer_user_space`（:63）、`render_schema_directories`（:242）、`_range_targets`（:271）、`calculate_memory_uris`（:351） |
| LLM schema 注入 peer_id | `openviking/session/memory/schema_model_generator.py` | `create_flat_data_model`（:103，peer_id 字段 :139） |
| 记忆类型 peer 开关 | `openviking/session/memory/dataclass.py` | `MemoryTypeSchema.peer_enabled`（:252） |
| 内置模板 | `openviking/system_assets/memory/memory_templates/builtin/` | `cases.yaml` 为 `peer_enabled: false` |
| 召回与跨 peer 扫描 | `openviking/retrieve/context_assembler/gather.py` | `memory_target_roots`（:95）、`origin_for_uri`（:128）、`gather_candidates`（:210）、`peer_scope == "all"`（:391/:436） |
| 惩罚与来源排序 | `openviking/retrieve/context_assembler/params.py` | `ORIGIN_ORDER`（:43）、`DEFAULT_OTHER_PEER_PENALTIES`（:112） |
| FS 读可见性 | `openviking/storage/viking_fs/_access.py` | `_is_accessible`（:1066，peer 判断 :1075） |
| FS 写/删守卫 | `openviking/storage/viking_fs/_access.py` | `_ensure_access_many`（:474） |
| 复制守卫 | `openviking/storage/viking_fs/_ops.py` | `copy()` 内 `may_include_hidden_actor_peers` 检查（:649） |
| 上传 token 绑定 peer | `openviking/server/upload_token_store.py` | `issue`（:113 起） |
| Gateway peer 解析 | `openviking_gateway/proxy.py` | `request_peer`（:258）、`self.peer`（:498） |
| Gateway 向下游传 peer | `openviking_gateway/client.py` | `peer_header`（:78）、`peer_argument`（:88）、`recall`（:263） |
| SDK 上下文隔离 | `sdk/python/openviking_sdk/actor_peer.py` | `use_actor_peer` / `get_actor_peer_id` |
| CLI 头注入 | `crates/ov_cli/src/base_client.rs` | `X-OpenViking-Actor-Peer`（:377） |
| OpenClaw peer_role | `examples/openclaw-plugin/routing/identity-routing.ts` | `resolveOpenVikingMessagePeerId`（:35）、`resolveOpenVikingActorPeerId`（:50） |
| 文档 | `docs/en/getting-started/20-peers.md`、`docs/en/concepts/11-multi-tenant.md`、`docs/en/gateway/03-connect-clients.md`、`docs/en/configuration/02-client.md` | — |

---

## 11. 一页总结

```mermaid
flowchart LR
    subgraph IDENT["身份层次（硬边界）"]
        A["Account<br/>租户"] --> U["User<br/>数据所有者 + key"]
    end

    subgraph PEERSCOPE["Peer 层次（软分区）"]
        U --> M["user memories<br/>用户自身"]
        U --> P["peers/{peer_id}<br/>memories + resources"]
        P --> P1["review-agent"]
        P --> P2["customer-42"]
        P --> P3["repo: openviking"]
    end

    subgraph FIELDS["四个字段，各司其职"]
        W["message.peer_id<br/>写归属"]
        V["actor_peer_id<br/>读视图"]
        R["peer_scope<br/>召回广度"]
        D["peer_role / workspace<br/>客户端派生"]
    end

    W --> P
    V --> P
    R --> P
    D --> W
    D --> V
```

- **Peer = user 内的稳定交互对象命名空间。**
- **写入看 `message.peer_id` + `memory_policy.peer`；读取看 `actor_peer_id`；召回广度看 `peer_scope`。**
- **Peer 是软分区：适合"上下文隔离、记忆归因、按项目/按人/按 agent 分桶"；不适合"租户隔离、权限控制、合规隔离"。**
- **真隔离用独立 User/Key；真共享用 `viking://resources` + ACL。**
