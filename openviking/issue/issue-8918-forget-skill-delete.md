# Issue #8918：`forget()` 删掉了 Skill，却没留下任何删除记录

> 仓库：`volcengine/OpenViking`
> Issue：[#8918 [Bug] forget() deletes a Skill package without recording a delete event, and the package can no longer be removed through the Skill API](https://github.com/volcengine/OpenViking/issues/8918)
> 状态：Open / `bug` / Backlog，截至 2026-12-04 **无修复 PR**
> 本地源码：`/home/wangwei/wei/workspacePy/memory/OpenViking`（2026-11-28 快照，空 Git 历史，PR 信息取自 GitHub）
> 报告环境：OpenViking v0.5.7（Docker，Python 3.13，Linux，OpenAI backend），`ov` CLI 0.5.4
> 标注：**【源码已确认】** 已在本地源码逐行核对；**【Issue 描述】** 仅来自 issue 正文；**【建议】** 本文推导
> 行号基于上述快照，仅供参考

---

## 0. 一分钟看懂

### 打个比方

员工离职了，但 HR 系统没记“离职”——档案还写着“在职”。
第二天你想在 HR 系统里给他办离职手续，系统说：**“查无此人”**。

于是这个人的档案永远停在“在职”，谁也修不了。

Issue #8918 就是这个场景，只不过离职的是 **Skill 包**，HR 系统是 **`.skill-history` 审计记录**：

```mermaid
flowchart LR
    A["Agent 想删一个 Skill"] --> B["调用了通用工具<br/>MCP forget()"]
    B --> C["service.fs.rm<br/>递归删目录"]
    C --> D["✅ 包目录没了"]
    C --> E["❌ 没写 delete 事件<br/>.skill-history 还说它在职"]
    C --> F["❌ privacy 配置残留"]
    E --> G["之后 DELETE /skills/{name}<br/>→ 404 查无此人"]
    G --> H["审计记录永久卡在<br/>deleted:false"]
```

一句话：**删除动作绕过了唯一会记账的入口，事后官方接口又拒绝处理“没有包的历史记录”。**

### 结论速览

| 问题 | 答案 |
| --- | --- |
| 是 Skill 模型设计错了吗？ | 不是。是**守卫放错了层**：写路径的守卫在服务层，删路径的守卫只在 HTTP 路由层 |
| 直接根因 | `mcp_endpoint.py:2815` 的 `forget` 没调 `reject_generic_skill_mutation()`，而 `DELETE /api/v1/fs` 调了（`filesystem.py:285`） |
| 为什么修不回来 | `DELETE /skills/{name}` 要求包目录存在（`skills.py:280`），包没了就 404，永远走不到写 `delete` 事件那一步 |
| 为什么没人发现 | `GET /skills/{name}/audit` 只读历史页、不检查包（`skills.py:700`），返回 `200 + deleted:false`，看起来一切正常 |
| 官方怎么修 | ① `forget` 加守卫；② audit 增加真实状态；③ `DELETE` 支持对孤儿记录做 reconcile |
| 工作量 | 核心 2 行；完整修复约 4 个文件 + 测试 |

---

## 1. 这个 Bug 长什么样

### 1.1 复现路径（【Issue 描述】）

报告者装了一个一次性 Skill `rea-probe-20261204`，然后用 `forget(uri, recursive=true)` 删除它：

```bash
ov skills add ./rea-probe-20261204 --wait          # 装
# ... 然后通过 MCP 调用 forget(viking://user/<uid>/skills/rea-probe-20261204, recursive=true)
curl localhost:1933/api/v1/skills/rea-probe-20261204/audit -H "X-API-Key: $KEY"
```

对照两条删除路径，差异一目了然：

| 观测点 | 走 `forget`（有 Bug） | 走 `ov skills remove`（正常） |
| --- | --- | --- |
| 包目录 | 没了 | 没了 |
| `GET /skills/<name>` | 404 | 404 |
| `audit.deleted` | **`false`** ❌ | `true` ✅ |
| `audit.events` | 只有 `create` | `create` + `delete` |
| `current_revision` | 仍指向不存在的 hash | `null` |
| `DELETE /skills/<name>` | **404 查无此人** ❌ | 200 |
| `.skill-history/<name>.json` | 孤儿文件 | 保留并标记 `deleted:true` |
| privacy 配置 | 残留 | 已清理 |

### 1.2 三个决定性症状

```mermaid
flowchart TB
    S1["症状 1：审计说谎<br/>包已经删了，记录还写 deleted:false"]
    S2["症状 2：接口拒绝服务<br/>DELETE /skills/{name} 返回 404"]
    S3["症状 3：垃圾残留<br/>孤儿历史页 + 残留 privacy 配置"]
    S1 --> S2 --> S3
    S2 -.->|"因为 API 要求包存在<br/>才能进入删除流程"| S2
```

**关键在于症状 2**：如果只是审计没记，用户还能用 `DELETE /skills/{name}` 补删一次、把记录修正。但 API 的第一道门是“包必须在”，包已经没了，这条路直接堵死，用户无从下手，只能手工改 JSON。

---

## 2. 背景：Skill 审计本该怎么工作

### 2.1 存储布局：审计页在包的外面

PR #7762（`feat(skills): track ownership and change history`，2026-11-17 合入，v0.5.6 发布）引入的设计里，历史记录**不是**放在包内部，而是放在 Skill 根目录下的 `.skill-history/`：

```mermaid
flowchart TB
    ROOT["viking://user/alice/skills/"]
    PKG["rea-probe-20261204/<br/>SKILL.md + 资源文件"]
    HIS[".skill-history/"]
    HF["rea-probe-20261204.json<br/>{deleted, current_revision, events[]}"]
    ROOT --> PKG
    ROOT --> HIS
    HIS --> HF
```

```python
# openviking/server/skill_history.py:17-35
SKILL_HISTORY_DIRECTORY = ".skill-history"

def _history_uri(root_uri: str) -> str:
    skills_root, skill_name = root_uri.rstrip("/").rsplit("/", 1)
    return f"{skills_root}/{SKILL_HISTORY_DIRECTORY}/{skill_name}.json"
```

这个布局本身是**合理的**：删包（`rm -r <name>/`）不会误删审计。但也埋下了本 issue 的前提——**包和审计是两条独立的生命周期，删除时没人保证它们同步**。

### 2.2 正常生命周期：三种操作，两个写入点

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端 / Agent
    participant API as Skill API<br/>/api/v1/skills
    participant SP as SkillProcessor
    participant FS as VikingFS
    participant H as .skill-history

    C->>API: POST /skills {name, package}
    API->>SP: install()
    SP->>FS: 写包文件
    SP->>H: record_skill_change(operation="create")
    API-->>C: 200 + history

    C->>API: PUT /skills/{name}
    API->>SP: update()
    SP->>FS: 覆盖包
    SP->>H: record_skill_change(operation="update",<br/>before_hash, after_hash)

    C->>API: DELETE /skills/{name}
    API->>API: _require_skill()  ← 先 stat 包目录
    API->>FS: rm(package, recursive=True)
    API->>H: record_skill_change(operation="delete")
    API->>API: privacy.delete()
    API-->>C: 200 + deleted:true
```

写事件的就两个地方：

- **安装/更新**：`openviking/utils/skill_processor.py:245-247, 307-316`，`operation = "update" if skill_exists else "create"`；
- **删除**：`openviking/server/routers/skills.py:973-1006`。

事件记录的核心只有三行（`skill_history.py:108-155`）：

```python
record["current_revision"] = after_hash              # 删除时给 None
record["deleted"] = operation == "delete"            # 删除时给 True
record["events"].append({... "operation": operation,
                          "before_hash": ..., "after_hash": ...})
```

**结论**：只要走 Skill API，三件事一定同步发生——删包、写 delete 事件、清 privacy。Bug 就是这三件事被拆开了。

---

## 3. 根因：守卫只守了 HTTP 的门

### 3.1 全景：所有能改 Skill 的入口

OpenViking 对外暴露的写/删入口有十来条。PR #7762 加了一个守卫 `reject_generic_skill_mutation()`，规则很简单：

> 只要 URI 落在 Skill 目录下，就用 `InvalidArgumentError` 拒绝，并提示“请改用 Skill API”。

但**守卫是手工复制到各个 HTTP 路由里的**，于是入口地图变成了这样：

```mermaid
flowchart TB
    subgraph CLIENTS["调用方"]
        CLIENT["ov CLI / SDK"]
        AGENT["Agent（MCP 客户端）"]
        DAV["WebDAV 客户端"]
    end

    subgraph HTTP["HTTP 路由层"]
        FS["/api/v1/fs<br/>mkdir · rm · cp · mv<br/>🛡 有守卫"]
        CWRITE["/api/v1/content/write<br/>🛡 有守卫"]
        SNAP["/api/v1/snapshot/restore<br/>🛡 有守卫"]
        SKILLS["/api/v1/skills<br/>✅ 正规入口<br/>（写审计）"]
        WDAV["/api/v1/webdav<br/>范围仅 resources<br/>（碰不到 Skill）"]
    end

    subgraph MCP["MCP 工具层"]
        MFORGET["forget<br/>❌ 无守卫"]
        MWRITE["write / edit<br/>（守卫在下层）"]
        MADD["add_skill<br/>✅ 正规入口"]
    end

    subgraph SVC["服务层"]
        FSRM["service.fs.rm<br/>（不知道什么是 Skill）"]
        CW["ContentWriteCoordinator<br/>🛡 有守卫"]
        SP["SkillProcessor<br/>✅ 写审计"]
    end

    CLIENT --> FS
    CLIENT --> SKILLS
    DAV --> WDAV
    AGENT --> MFORGET
    AGENT --> MWRITE
    AGENT --> MADD

    FS --> FSRM
    MFORGET --> FSRM
    MWRITE --> CW
    MADD --> SP
    CWRITE --> CW
    SKILLS --> SP
```

每个入口的实际防护状态：

| 入口 | 是否拦 Skill | 拦截位置 |
| --- | --- | --- |
| HTTP `DELETE /api/v1/fs` | ✅ | `routers/filesystem.py:285` |
| HTTP `POST /fs/mkdir` `/cp` `/mv` | ✅ | `filesystem.py:252, 344, 387-388` |
| HTTP `POST /content/write` | ✅ | `storage/content_write.py:2822-2826`；用户区 `skills/` 走 `_USER_MANAGED_SUBTREES`（`content_write.py:139, 2866-2875`） |
| HTTP `POST /snapshot/restore` | ✅ | `routers/snapshot.py:184-188` |
| MCP `write` / `edit` | ✅（间接） | 走 `ContentWriteCoordinator`，被上面的守卫拦下 |
| WebDAV `DELETE` | 不涉及 | `routers/webdav.py:72-73` 只映射 `viking://resources` |
| `ov fs rm` | ✅ | CLI 调 HTTP `DELETE /api/v1/fs`（`client.rs:795`） |
| **MCP `forget`** | **❌** | **无** |
| `ov skills remove` | — | 走正规 Skill API（`client.rs:1537-1548`） |

### 3.2 为什么 `write` 活下来了，`forget` 死了

这是整份分析里最值得记住的一张图——**守卫在调用栈里的高度不一样**：

```mermaid
flowchart TB
    subgraph WRITE["写路径：守卫在深水区（服务层）"]
        W1["MCP write<br/>HTTP content/write"] --> W2["ContentWriteCoordinator<br/>🛡 守卫在这一层"]
        W2 --> W3["VikingFS.write"]
    end
    subgraph DELETE["删路径：守卫在浅水区（路由层）"]
        D1["HTTP DELETE /fs<br/>🛡 守卫在这一层"] --> D3["service.fs.rm"]
        D2["MCP forget<br/>❌ 从这层直接跳过去"] -.-> D3
        D3 --> D4["VikingFS.rm"]
    end
```

- **写路径**：守卫在 `ContentWriteCoordinator`（服务层），所有调用方都会经过它——MCP 也不例外，所以自动安全。
- **删路径**：守卫只写在 HTTP handler 里，`forget` 直接调 `service.fs.rm`，从入口层跳到服务层，**中间没有关卡**。

### 3.3 缺陷代码

```python
# openviking/server/mcp_endpoint.py:2813-2824
@_mcp_error_results()
@mcp.tool(annotations=_RETRY_SAFE_DESTRUCTIVE_TOOL_ANNOTATIONS)
async def forget(uri: str, recursive: bool = False) -> str:
    """Permanently delete a viking:// URI from OpenViking. Irreversible — confirm with user before calling.

    Deleting a skill directory this way leaves the skill's stored privacy values behind:
    remove a skill with ``ov skills remove <name>`` or ``DELETE /api/v1/skills/{name}``."""
    service = get_service()
    ctx = _get_ctx()
    resolved_uri = _resolve_mcp_workspace_uri(uri, ctx)
    await service.fs.rm(resolved_uri, ctx=ctx, recursive=recursive)   # ← 直接进服务层
    return f"Deleted: {resolved_uri}"
```

注意 docstring：**开发者已经意识到这个风险**（“会残留 privacy 值”），但只写了一句提示，没有硬拦截。对 LLM Agent 来说，prompt 里的提示不是约束——它看到“删掉这个 skill”，选 `forget` 是非常自然的行为。

对比守卫的完整逻辑（`skill_history.py:157-172`）：

```python
def reject_generic_skill_mutation(uri: Optional[str], operation: str) -> None:
    """Keep public generic mutation APIs from bypassing Skill history recording."""
    normalized = uri.rstrip("/")
    parts = normalized.removeprefix("viking://").split("/")
    is_skill = normalized == "viking://agent/skills" or normalized.startswith("viking://agent/skills/")
    if len(parts) >= 3 and parts[0] == "user":
        is_skill = is_skill or parts[2] == "skills"
    if is_skill:
        raise InvalidArgumentError(
            f"Generic {operation} cannot modify Skills; use the Skill API instead",
            details={"uri": uri, "skill_api": "/api/v1/skills"},
        )
```

守卫本身是对的，只是 `forget` 没调它。

### 3.4 完整调用链（为什么没有任何一层能补救）

```mermaid
sequenceDiagram
    autonumber
    participant A as Agent
    participant M as MCP forget
    participant F as FsService.rm
    participant V as VikingFS.rm
    participant FS as 存储
    participant H as .skill-history

    A->>M: forget(uri, recursive=true)
    M->>M: _resolve_mcp_workspace_uri()
    Note over M: ❌ 没有 reject_generic_skill_mutation
    M->>F: rm(uri, recursive=True)
    F->>F: ACL 检查 + 语义刷新<br/>（不识别 Skill）
    F->>V: rm(uri)
    V->>V: 命名空间根保护 / 锁 / 向量清理<br/>（不识别 Skill）
    V->>FS: 删除目录
    Note over H: 无人触达<br/>delete 事件：无<br/>deleted 标记：无<br/>privacy 清理：无
    M-->>A: "Deleted: viking://..."
```

**这三层（MCP 层、FsService、VikingFS）都没有“Skill”这个概念**。这是分层设计的正常结果——存储层不该懂业务语义——所以补救责任只能在入口或审计侧，而入口漏了。

### 3.5 为什么测试没抓到

PR #7762 的防绕过测试（`tests/server/test_api_skills.py:282-310`）覆盖了三个入口：

```python
# test_generic_mutation_apis_cannot_bypass_skill_history
# 1. POST /api/v1/content/write
# 2. DELETE /api/v1/fs
# 3. POST /api/v1/snapshot/restore
```

**唯独没有 MCP 工具层**。这是“入口枚举式测试”的经典盲区：测试跟着实现写，实现漏了哪个入口，测试也漏了哪个入口。`tests/server/test_mcp_endpoint.py:2180-2260` 里有一批 `forget` 测试，但全部是“非 Skill 路径能正常删除”，没有反向用例。

---

## 4. 连锁反应：删完之后为什么修不回来

### 4.1 恢复路径全部被堵死

```mermaid
flowchart TB
    START["包已被 forget 删除"]
    START --> Q1{"DELETE /skills/{name}"}
    Q1 -->|"_require_skill 先 stat 包目录"| Q2["包不存在"]
    Q2 --> NOTFOUND["404 NOT_FOUND<br/>❌ 走不到写 delete 事件"]
    NOTFOUND --> ALT1["ov skills remove<br/>同样 404"]
    NOTFOUND --> ALT2["重新 add_skill 再删？"]
    ALT2 --> BAD["会覆盖历史页<br/>丢失原审计"]

    Q1 -->|"设计上的正常分支"| Q3["包存在"]
    Q3 --> OK["删包 + 写 delete 事件 + 清 privacy"]

    START -.-> DEAD["唯一出路：手工改 JSON<br/>或直接删 .skill-history 文件"]
```

致命点在 `_require_skill`（`skills.py:280-314`）——它是 `delete_skill` 的第一行：

```python
async def _require_skill(service, ctx, skill_name, target_uri=None) -> str:
    # 依次 stat user root、agent root，目录不存在 → NotFoundError
    ...
    raise NotFoundError(_skill_root_uri(ctx, skill_name), "skill")
```

这个设计对“正常删除”是正确的（防止误删不存在的名字），但它把**“包不存在”和“这个 Skill 从未存在”混为一谈**，于是“包被外部删掉但历史还在”这个状态无解。

### 4.2 audit 端点：只读历史，不验现实

```python
# openviking/server/routers/skills.py:700-725
for root_uri in candidate_roots:
    history = await read_skill_history(service.fs, _ctx, root_uri)
    if history is not None:
        result = dict(history)
        result["events"] = history["events"][-limit:]
        return Response(status="ok", result=result)   # 没有 stat 包
```

`deleted` 是**写入历史时记下的值**，不是当前真实状态。于是系统里出现了三种现实，却只有两种表达能力：

```mermaid
stateDiagram-v2
    [*] --> Active: add_skill（create 事件）
    Active --> Active: update（update 事件）
    Active --> Deleted: DELETE /skills/{name}（delete 事件）
    Active --> Missing: forget() 或其他绕过守卫的删除

    note right of Active
        deleted = false
        package_present = true
    end note
    note right of Deleted
        deleted = true
        package_present = false
    end note
    note right of Missing
        deleted = false
        package_present = false
    end note

    Missing --> Deleted: 修复后：DELETE 自动 reconcile
    Missing --> Missing: 现状：API 404，永久卡死
    Deleted --> [*]
```

第三种状态 `Missing` 在现有 API 里**无法自描述**：

| 真实状态 | `GET /skills/<name>` | `audit.deleted` | 能否区分 |
| --- | --- | --- | --- |
| 正常存在 | 200 | false | — |
| 正常删除 | 404 | true | — |
| **外部删除（本 Bug）** | 404 | **false** | ❌ 和“正常存在”的审计字段一模一样 |

**修复后**引入一个派生布尔值 `package_present`（包目录此刻是否还在），三种状态就都能自描述了：

| 真实状态 | `deleted` | `package_present` |
| --- | --- | --- |
| active | false | true |
| deleted | true | false |
| missing（本 Bug） | false | **false** |

### 4.3 删完留下的垃圾

```mermaid
flowchart LR
    subgraph BEFORE["删除前"]
        P1["skills/rea-probe/<br/>SKILL.md ..."]
        H1[".skill-history/rea-probe.json<br/>deleted:false"]
        V1["privacy 配置<br/>skill:rea-probe"]
    end
    subgraph AFTER["forget 删除后"]
        P2["（已删除）"]
        H2[".skill-history/rea-probe.json<br/>❌ 孤儿：deleted:false<br/>current_revision 指向已消失内容"]
        V2["❌ privacy 残留"]
    end
    BEFORE -->|"forget"| AFTER
```

孤儿历史页还有两个“隐身”特性（【源码已确认】）：

- **不被 Skill 列表列出**：`_list_skills_from_root`（`skills.py:132`）用 `_entry_looks_like_skill` 过滤，没有 abstract/SKILL.md 的条目不算 Skill；
- **不进索引、不随 ovpack 迁移**：`is_skill_history_uri()`（`skill_history.py:21-26`）在 `index_consistency.py:93`、`ovpack/index.py:124`、`ovpack/vectors.py:310` 被显式跳过。

所以它既搜不到、也导不走，只有 `ls`/`read` 能看见。运维很难发现，工具也难自动清理。

> 顺带一个正面证据：检索层其实**已经处理过“包是否存在”**这个问题——`SkillResultResolver._root_readable()`（`retrieve/skill_results.py:104-116`）返回结果前会 `stat(..., skip_count=True)` 检查 `isDir`，包没了就丢弃。也就是说这套做法在代码里已有先例，只是 audit 端点还没用上。

### 4.4 更糟的情况：删 Skill 根会连审计一起删

```python
forget("viking://user/<uid>/skills", recursive=True)   # 守卫缺失 → 直接执行
```

这会删掉：

- 所有 Skill 包；
- **整个 `.skill-history/` 目录** —— 全量审计记录不可恢复。

HTTP 路径 `DELETE /api/v1/fs` 对同样请求会拒绝（`filesystem.py:285`），MCP 不会。单独删 `.skill-history/<name>.json` 同样没有守卫，可以定向抹掉某个 Skill 的审计页。

---

## 5. 解决方案

### 5.1 修复思路：三步，各管一段

```mermaid
flowchart LR
    subgraph NOW["现状"]
        N1["forget 无守卫"] --> N2["删包不记账"]
        N2 --> N3["API 404 无法补救"]
        N3 --> N4["audit 说谎"]
    end
    subgraph FIX["修复后"]
        F1["① forget 加守卫<br/>（防未来）"] --> F2["② audit 暴露真实状态<br/>（可观测）"]
        F2 --> F3["③ DELETE 支持 reconcile<br/>（修存量）"]
    end
    N1 -.->|"P0"| F1
    N3 -.->|"P1"| F3
    N4 -.->|"P1"| F2
```

原则：

1. **与既有设计一致**：PR #7762 的策略就是“通用变更一律拒绝，Skill 只走 Skill API”。删除不该是例外。
2. **不要再让入口决定安全**：守卫至少要能覆盖 MCP；长期应下沉到服务层。
3. **审计要能表达现实**：`deleted` 是历史事实，还需要一个派生的当前状态。
4. **存量数据要有出口**：guard 只防未来，已经坏掉的记录必须能通过官方接口收尾。

### 5.2 为什么不选“让 forget 自己写 delete 事件”

最直觉的方案是 B：`forget` 识别到 Skill 后，计算 hash、写 delete 事件、清 privacy——用户操作照常完成。

看起来更友好，但**不推荐**：

| 代价 | 说明 |
| --- | --- |
| 语义耦合 | 通用文件删除工具要懂 Skill 包、hash（排除 `.abstract.md`）、privacy 配置 |
| 逻辑复制 | 和 `delete_skill` 两份实现，以后必然不同步 |
| 行为分裂 | HTTP `DELETE /api/v1/fs` 拒绝，MCP `forget` 却允许——同一件事两种规则 |
| 债务累积 | 以后每新增一个通用删除入口，都要再实现一遍记账 |

正确的对称关系是：**HTTP 怎么拒，MCP 就怎么拒。** 用户想删 Skill，就去用 Skill API。

### 5.3 修复 1（P0）：`forget` 复用现有守卫

```mermaid
flowchart TB
    IN["forget(uri, recursive)"]
    IN --> RES["_resolve_mcp_workspace_uri()<br/>（必须在前：展开 viking://~ 别名）"]
    RES --> G{"reject_generic_skill_mutation(uri, 'forget')"}
    G -->|"Skill 路径"| ERR["INVALID_ARGUMENT<br/>details.skill_api = /api/v1/skills<br/>包原封不动"]
    G -->|"普通路径"| RM["service.fs.rm()<br/>行为不变"]
```

**改动**：`openviking/server/mcp_endpoint.py`

```python
# 顶部 import 区
from openviking.server.skill_history import reject_generic_skill_mutation
```

```python
@_mcp_error_results()
@mcp.tool(annotations=_RETRY_SAFE_DESTRUCTIVE_TOOL_ANNOTATIONS)
async def forget(uri: str, recursive: bool = False) -> str:
    """Permanently delete a viking:// URI from OpenViking. Irreversible — confirm with user before calling.

    Skill packages cannot be deleted with this tool. Use ``ov skills remove <name>``
    or ``DELETE /api/v1/skills/{name}`` so ownership history and privacy settings
    are handled by the Skill API."""
    service = get_service()
    ctx = _get_ctx()
    resolved_uri = _resolve_mcp_workspace_uri(uri, ctx)
    reject_generic_skill_mutation(resolved_uri, "forget")   # ← 新增
    await service.fs.rm(resolved_uri, ctx=ctx, recursive=recursive)
    return f"Deleted: {resolved_uri}"
```

Agent 侧会收到结构化错误（`_mcp_error_results` 已把 `OpenVikingError` 转成 `CallToolResult(isError=True)`）：

```json
{"code": "INVALID_ARGUMENT",
 "message": "Generic forget cannot modify Skills; use the Skill API instead",
 "details": {"uri": "viking://user/<uid>/skills/foo",
             "skill_api": "/api/v1/skills"}}
```

模型看到 `skill_api` 就能自动改道，不需要额外 prompt。

覆盖范围由现有守卫决定，正好是全套 Skill 路径：

- `viking://user/<uid>/skills` 及其下任意路径（含 `.skill-history`、`SKILL.md`、子目录）；
- `viking://agent/skills` 及其下任意路径；
- `viking://~/skills/...` —— 因为守卫在 `_resolve_mcp_workspace_uri` **之后**调用，会先展开再判断。

非 Skill 路径零影响，现有 `forget` 测试全部保持通过。

**顺带建议（同一处，P2）**：把守卫的路径判定从手写改为仓库已有的 `classify_uri(uri).is_skill`（`core/namespace.py:110-155`），与全局语义统一，也能覆盖 `viking://system/compile/...` 下的 Skill 资产：

```python
# 建议版本（skill_history.py）
def reject_generic_skill_mutation(uri: Optional[str], operation: str) -> None:
    if not uri:
        return
    try:
        is_skill = classify_uri(uri.rstrip("/")).is_skill
    except (TypeError, ValueError):
        is_skill = False
    if is_skill:
        raise InvalidArgumentError(
            f"Generic {operation} cannot modify Skills; use the Skill API instead",
            details={"uri": uri, "skill_api": "/api/v1/skills"},
        )
```

### 5.4 修复 2（P1）：让 audit 说出真相

**改动**：`openviking/server/routers/skills.py`

新增一个和检索层同款的存在性检查（`SkillResultResolver._root_readable` 已经这么做了）：

```python
async def _skill_package_present(service, ctx: RequestContext, root_uri: str) -> bool:
    """Whether the Skill package directory still exists (history pages live beside it)."""
    try:
        stat = await service.fs.stat(root_uri, ctx=ctx, skip_count=True)
    except Exception:
        return False
    return bool(stat and stat.get("isDir", False))
```

修改 `get_skill_audit` 的返回：

```python
result = dict(history)
result["events"] = history["events"][-limit:]
# 历史页放在包旁边；记录未删除但包不在，说明 Skill 在 API 之外被删掉了。
result["package_present"] = await _skill_package_present(service, _ctx, root_uri)
return Response(status="ok", result=result)
```

修复后的状态机：

```mermaid
stateDiagram-v2
    [*] --> Active: create
    Active --> Active: update
    Active --> Deleted: delete（正常）
    Active --> Missing: 外部删除（历史遗留）
    Missing --> Deleted: DELETE /skills/{name}<br/>→ reconcile（新增）
    Deleted --> [*]

    note right of Active
        deleted = false
        package_present = true
    end note
    note right of Deleted
        deleted = true
        package_present = false
    end note
    note right of Missing
        deleted = false
        package_present = false
    end note
```

兼容性：

- 保持 `200` 和所有旧字段不变，**只加一个派生布尔值**——仓库约定“不新增冗余 state 字段”，组合已足够表达；
- `deleted` 仍是历史语义，`package_present` 是当前事实，两者不冲突；
- 客户端判断是否需要修复：`deleted == false && package_present == false`；
- `GET /skills/{name}` 仍然 404（包确实没了），REST 语义正确。

### 5.5 修复 3（P1）：`DELETE` 支持 reconcile，给存量数据一条出口

目标：`deleted:false` 且 `package_present:false` 的记录，通过官方 API 就能收尾，不用手工改 JSON。

```mermaid
flowchart TB
    REQ["DELETE /api/v1/skills/{name}"]
    REQ --> TRY{"_require_skill()<br/>包存在？"}
    TRY -->|"存在"| NORMAL["原逻辑：删包 + delete 事件 + 清 privacy"]
    TRY -->|"NotFound"| RECON["_reconcile_orphaned_skill()"]
    RECON --> H1{"有历史页？"}
    H1 -->|"没有"| R404["404（真正的未知 Skill）"]
    H1 -->|"有，且 deleted:true"| R404
    H1 -->|"有，且 deleted:false"| DO["补写 delete 事件<br/>before_hash = 旧 current_revision<br/>after_hash = null<br/>reconciled = true"]
    DO --> PD["清理 privacy"]
    PD --> OK["200 + reconciled:true"]
```

**改动 A**：`skill_history.py` 的 `record_skill_change` 增加一个参数，把“补偿写入”记进事件，保证审计诚实：

```python
async def record_skill_change(
    ...,
    reconciled: bool = False,
) -> Dict[str, Any]:
    ...
    record["events"].append({
        ...
        "operation": operation,
        "before_hash": before_hash,
        "after_hash": after_hash,
        "reconciled": reconciled,      # True 表示由一致性修复补记，非原始删除动作
    })
```

**改动 B**：`skills.py` 新增 reconcile：

```python
async def _reconcile_orphaned_skill(http_request, service, ctx, skill_name, target_uri):
    """Close an undeleted history record whose package was removed outside the Skill API."""
    candidate_roots = (
        [_skill_root_uri(ctx, skill_name, target_uri)] if target_uri
        else [_skill_root_uri(ctx, skill_name),
              _skill_root_uri(ctx, skill_name, "viking://agent/skills")]
    )
    for root_uri in candidate_roots:
        history = await read_skill_history(service.fs, ctx, root_uri)
        if history is None or history.get("deleted"):
            continue
        record = await record_skill_change(
            service.fs, ctx, root_uri,
            operation="delete",
            request_id=getattr(http_request.state, "request_id", None),
            before_hash=history.get("current_revision"),   # 消失的内容就是最后已知版本
            after_hash=None,
            reconciled=True,
        )
        privacy_deleted = False
        if service.privacy_configs is not None:
            privacy_deleted = await service.privacy_configs.delete(ctx, "skill", skill_name)
        return {"name": skill_name, "uri": root_uri, "root_uri": root_uri,
                "reconciled": True, "privacy_deleted": privacy_deleted,
                **skill_history_summary(record)}
    return None
```

**改动 C**：`delete_skill` 入口接住 `NotFoundError`：

```python
@router.delete("/{skill_name}")
async def delete_skill(...):
    service = get_service()
    try:
        root_uri = await _require_skill(service, _ctx, skill_name, target_uri)
    except NotFoundError:
        reconciled = await _reconcile_orphaned_skill(
            http_request, service, _ctx, skill_name, target_uri)
        if reconciled is None:
            raise                      # 真·未知 Skill，保持 404
        return Response(status="ok", result=reconciled)
    # ... 原有正常删除逻辑不变
```

行为矩阵：

| 场景 | `DELETE /skills/{name}` |
| --- | --- |
| 包存在 | 200，原逻辑，`deleted:true` |
| 包不存在 + 无历史 | 404（不变） |
| 包不存在 + `deleted:true` | 404（不变；已删是幂等事实） |
| **包不存在 + `deleted:false`（本 Bug）** | **200，`reconciled:true`，补 `delete` 事件，清 privacy** |

于是 `ov skills remove <name>` **不用改任何 CLI 代码**就能修复卡死记录。

> **更保守的替代**：把 reconcile 放到显式参数/端点（`DELETE /skills/{name}?reconcile=true`）。代价是 CLI 要加 flag 并透传。由于该状态只可能由“包在 API 外消失”产生，自动 reconcile 的误伤面几乎为零，推荐自动 + `reconciled` 标记。

### 5.6 修复 4（P2）：加固，避免下一个 `forget`

本次 Bug 的元问题是“守卫按入口复制”。三种加固手段，按成本排序：

```mermaid
flowchart TB
    subgraph L1["方案 1：MCP 统一 helper（小）"]
        A1["所有破坏性 MCP 工具<br/>解析 URI 后统一调守卫"]
    end
    subgraph L2["方案 2：服务层关卡（中）"]
        B1["FsService.rm(..., allow_skill_mutation=False)"]
        B2["delete_skill 显式传 True"]
        B1 --> B2
    end
    subgraph L3["方案 3：测试约束（必做）"]
        C1["参数化遍历 MCP 破坏性工具<br/>对 Skill 路径逐一断言被拒"]
    end
    L1 --> L2
    L1 --> L3
```

1. **MCP 统一 helper**：改动小，但仍依赖开发者记得调用；
2. **服务层关卡**：`FsService.rm` 增加 `allow_skill_mutation` 显式开关，`delete_skill` 传 `True`，MCP/HTTP/未来 SDK 全部自动受保护。需要审计所有内部 `service.fs.rm` 调用点（`filesystem.py:287`、`webdav.py:367,442`、`mcp_service.py` 等）确认目标范围；
3. **测试约束**：新增测试枚举 MCP 破坏性工具，对 Skill 路径逐一断言。把“漏入口”变成 CI 失败，是最便宜的长效手段。

建议本次先做 1 + 3，服务层关卡作为后续重构。

---

## 6. 改动清单

| # | 文件 | 改动 | 优先级 |
| --- | --- | --- | --- |
| 1 | `openviking/server/mcp_endpoint.py` | import 守卫；`forget` 解析 URI 后调用；更新 docstring | **P0** |
| 2 | `openviking/server/routers/skills.py` | 新增 `_skill_package_present`；audit 返回 `package_present` | P1 |
| 3 | `openviking/server/routers/skills.py` | 新增 `_reconcile_orphaned_skill`；`delete_skill` 接住 `NotFoundError` | P1 |
| 4 | `openviking/server/skill_history.py` | `record_skill_change(..., reconciled=False)`，事件写入 `reconciled` | P1 |
| 5 | `openviking/server/skill_history.py` | 守卫改用 `classify_uri(...).is_skill` | P2 |
| 6 | `tests/server/test_mcp_endpoint.py` | `forget` 拒绝 Skill 路径的参数化测试 | **P0** |
| 7 | `tests/server/test_api_skills.py` | audit `package_present`、reconcile、404 保持的测试 | P1 |
| 8 | `docs/*/api/03-filesystem.md` | 说明 `DELETE /api/v1/fs` 与 MCP `forget` 拒绝 Skill 路径 | P2 |
| 9 | `docs/*/api/04-skills.md` | 补充 `package_present` / `reconciled` 字段 | P2 |

---

## 7. 测试计划

### 7.1 MCP 守卫（P0）

```python
@pytest.mark.parametrize("uri", [
    "viking://user/test_user/skills/demo",
    "viking://user/test_user/skills/demo/SKILL.md",
    "viking://user/test_user/skills",
    "viking://user/test_user/skills/.skill-history/demo.json",
    "viking://agent/skills/demo",
    "viking://agent/skills",
])
async def test_forget_rejects_skill_paths(service, uri):
    sentinel = "viking://user/test_user/skills/demo/SKILL.md"
    await service.viking_fs.mkdir("viking://user/test_user/skills/demo", ctx=DEFAULT_CTX, exist_ok=True)
    await service.viking_fs.write(sentinel, "must survive", ctx=DEFAULT_CTX)

    token = _mcp_ctx.set(RequestContext(DEFAULT_CTX.user, Role.USER))
    try:
        with pytest.raises(InvalidArgumentError, match="use the Skill API"):
            await forget(uri=uri, recursive=True)
    finally:
        _mcp_ctx.reset(token)

    assert await service.viking_fs.exists(sentinel, ctx=DEFAULT_CTX)
```

再加一条别名用例（`viking://~/skills/demo`），确保守卫在 `_resolve_mcp_workspace_uri` 之后生效。

### 7.2 audit 状态（P1）

```python
async def test_skill_audit_reports_missing_package(client, service):
    await _add_skill(client, "orphan-audit", "desc")
    # 模拟 forget：绕过 Skill API 直接删包
    await service.viking_fs.rm("viking://user/<uid>/skills/orphan-audit",
                               recursive=True, ctx=ctx)

    record = (await client.get("/api/v1/skills/orphan-audit/audit")).json()["result"]
    assert record["deleted"] is False
    assert record["package_present"] is False
```

配套：正常 Skill 断言 `package_present is True`；API 删除后断言 `deleted is True` 且 `package_present is False`。

### 7.3 reconcile（P1）

```python
async def test_skills_delete_reconciles_orphaned_history(client, service):
    await _add_skill(client, "orphan-delete", "desc")
    before = (await client.get("/api/v1/skills/orphan-delete")).json()["result"]["current_revision"]
    await service.viking_fs.rm("viking://user/<uid>/skills/orphan-delete",
                               recursive=True, ctx=ctx)

    result = (await client.delete("/api/v1/skills/orphan-delete")).json()["result"]
    assert result["reconciled"] is True
    assert result["deleted"] is True

    audit = (await client.get("/api/v1/skills/orphan-delete/audit")).json()["result"]
    assert audit["deleted"] is True
    assert audit["package_present"] is False
    assert [e["operation"] for e in audit["events"]] == ["create", "delete"]
    assert audit["events"][-1]["before_hash"] == before
    assert audit["events"][-1]["reconciled"] is True
```

反向用例：`DELETE /skills/never-existed` 仍然是 404。

### 7.4 回归范围

```bash
pytest tests/server/test_mcp_endpoint.py -q     # forget / write / edit
pytest tests/server/test_api_skills.py -q        # #7762 的所有权与历史测试
pytest tests/cli/test_cli_skills.py -q           # CLI 外部行为
```

---

## 8. 兼容性与迁移

| 变更 | 影响 |
| --- | --- |
| `forget` 拒绝 Skill 路径 | **有意变更**：依赖它删 Skill 的脚本会收到 `INVALID_ARGUMENT`。与 HTTP `DELETE /api/v1/fs` 早已存在的行为一致；错误里带 `details.skill_api`，Agent 可自动改道 |
| audit 新增 `package_present` | additive，旧客户端忽略即可 |
| `DELETE` 自动 reconcile | 只影响异常状态；正常删除/未知名称不变；新增 `reconciled` 字段 |
| `record_skill_change` 新增参数 | 默认 `False`，现有调用不用改；旧历史文件无该字段，读取方用 `.get()` |
| 存量孤儿记录 | 升级后逐个 `ov skills remove <name>` 即可收尾 |

可选的运维动作：audit 里筛 `deleted == false && package_present == false` → 对该名称执行 `DELETE /api/v1/skills/<name>` → 确认变成 `deleted:true` 且带 `reconciled:true` 事件。

---

## 9. 端到端验证

### 9.1 修复前（复现）

```bash
ov skills add ./rea-probe-20261204 --wait

# deleted:false，只有 create 事件
curl -s localhost:1933/api/v1/skills/rea-probe-20261204/audit -H "X-API-Key: $KEY" | jq

# 通过 MCP 调 forget → 成功删除
# 之后：
curl -s localhost:1933/api/v1/skills/rea-probe-20261204 -H "X-API-Key: $KEY"        # 404
curl -s localhost:1933/api/v1/skills/rea-probe-20261204/audit -H "X-API-Key: $KEY" \
  | jq '.result | {deleted, current_revision}'                                       # false, 旧 hash
curl -s -X DELETE localhost:1933/api/v1/skills/rea-probe-20261204 -H "X-API-Key: $KEY"  # NOT_FOUND
```

### 9.2 修复后

| 步骤 | 期望 |
| --- | --- |
| MCP `forget(viking://.../skills/x)` | `INVALID_ARGUMENT`，`details.skill_api == "/api/v1/skills"`，包完好 |
| `ov skills remove x` | 200；audit `deleted:true`、`package_present:false`、`current_revision:null`、事件 `["create","delete"]` |
| 手工删包后再 `DELETE /skills/x`（模拟存量） | 200，`reconciled:true`；audit 出现 `reconciled:true` 的 `delete` 事件 |
| `DELETE /skills/never-existed` | 404（行为不变） |

---

## 10. 代码索引

| 主题 | 位置 |
| --- | --- |
| 历史目录常量 / 路径 | `openviking/server/skill_history.py:17-35` |
| 历史子树判定（索引、ovpack 跳过） | `openviking/server/skill_history.py:21-26`、`storage/index_consistency.py:93`、`storage/ovpack/index.py:124` |
| 读取历史 | `openviking/server/skill_history.py:53-67` |
| 包 hash | `openviking/server/skill_history.py:83-106` |
| 写变更事件 | `openviking/server/skill_history.py:108-155` |
| 通用变更守卫 | `openviking/server/skill_history.py:157-172` |
| **MCP `forget`（缺陷点）** | `openviking/server/mcp_endpoint.py:2815-2824` |
| MCP `write` / `edit` | `openviking/server/mcp_endpoint.py:1770-1885` |
| MCP 错误封装 | `openviking/server/mcp_endpoint.py:316-372` |
| HTTP fs 路由与守卫 | `openviking/server/routers/filesystem.py:252, 285, 344, 387-388` |
| 快照恢复守卫 | `openviking/server/routers/snapshot.py:184-188` |
| `_require_skill` | `openviking/server/routers/skills.py:280-314` |
| Skill 列表过滤 | `openviking/server/routers/skills.py:132-168` |
| audit 端点 | `openviking/server/routers/skills.py:700-725` |
| delete 端点 | `openviking/server/routers/skills.py:973-1006` |
| 安装/更新写历史 | `openviking/utils/skill_processor.py:245-247, 307-316` |
| 内容写守卫 | `openviking/storage/content_write.py:139, 2822-2826, 2866-2875` |
| `FsService.rm` | `openviking/service/fs_service.py:682-760` |
| `VikingFS.rm` | `openviking/storage/viking_fs/_ops.py:254-340` |
| 命名空间根删除保护 | `openviking/storage/viking_fs/_access.py:479-489` |
| Skill 分类器 | `openviking/core/namespace.py:20-24, 110-155` |
| 检索层包存在性检查 | `openviking/retrieve/skill_results.py:104-116` |
| #7762 守卫测试 | `tests/server/test_api_skills.py:282-310` |
| 现有 forget 测试 | `tests/server/test_mcp_endpoint.py:2180-2260` |
| CLI `skills remove` | `crates/ov_cli/src/commands/skills.rs:226-300` |
| CLI → HTTP 映射 | `crates/ov_cli/src/client.rs:795, 1537-1548` |

---

## 11. 最终判断

- **不是设计取舍，是守卫放置层次不一致**：写路径守卫在服务层，删路径守卫在路由层，MCP 从服务层直连，必然漏。
- **最小正确修复是对称**：`forget` 拒绝 Skill 路径，和 `DELETE /api/v1/fs` 保持一致；不要让通用工具学会 Skill 语义。
- **只加 guard 不够**：v0.5.7 已产生的孤儿记录需要 reconcile 才能收尾；audit 用 `deleted + package_present` 区分 `active/deleted/missing`，否则客户端永远不知道“这个 Skill 到底怎么了”。
- **长期**：把“公共变更不得碰 Skill”下沉为服务层关卡或 MCP 统一 helper，并用参数化测试枚举所有破坏性入口——让下一个 `forget` 类工具无法悄悄绕过。
