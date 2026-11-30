# 三篇论文 × OpenViking 实现对照

这个目录收录了三篇论文的精读文章，它们都来自**同一批人**（字节跳动 Volcano Engine + 浙江大学 + 中国人民大学）的协作，并且**核心机制都已不同程度地集成进开源项目 [OpenViking](https://github.com/volcengine/OpenViking)**。

本 README 的作用：**用一张架构图，把三篇论文钉在 OpenViking 的模块上**——读任何一篇之前，先知道它落在系统的哪一层。

---

<a id="toc"></a>
## 目录

- [一、三篇文章](#articles)
- [二、OpenViking 是什么](#what)
- [三、OpenViking 整体架构图](#arch)
- [四、三篇论文对应的模块](#mapping)
  - [4.1 对照总表](#mapping-table)
  - [4.2 每篇论文覆盖的管线](#mapping-pipeline)
- [五、三个"缝合点"](#seams)
- [六、一次查询里三篇论文如何协作](#together)
- [七、论文信息与代码锚点](#refs)
- [八、阅读建议](#reading)

---

<a id="articles"></a>
## 一、三篇文章

| # | 文章 | 论文 | 解决的问题 | 一句话 |
|---|---|---|---|---|
| 1 | [`vikingmem-memory-base-openviking.md`](./vikingmem-memory-base-openviking.md) | **VikingMem: A Memory Base Management System for Stateful LLM-based Applications**<br>PVLDB 2026 | 有状态 LLM 应用的**记忆**管理 | 把记忆拆成"流水账（Event）+ 档案卡（Entity）"，一套引擎服务陪伴/教育/Agent |
| 2 | [`directory-aware-vector-db-triehi-openviking.md`](./directory-aware-vector-db-triehi-openviking.md) | **Directory-Aware Query and Maintenance in Vector Databases**<br>ICDE 2026 | 目录范围的**向量查询与维护** | 把 `uri` 当作一等公民，用 TrieHI 索引让"在某目录内搜索"变成一次位图操作 |
| 3 | [`vikingrag-token-efficient-structured-docs-openviking.md`](./vikingrag-token-efficient-structured-docs-openviking.md) | **VikingRAG: Accurate and Token-efficient RAG over Structured Documents**<br>arXiv 2609.11390 | 结构化文档的**省 token RAG** | 别把目录塞进 prompt，把它变成可寻址的外部状态，按需暴露片段 |

**三者的关系不是并列，而是分层**：

```
VikingRAG       ← 怎么"用"结构（检索方法论：该看哪段、什么时候停）
     ↓ 依赖
TrieHI          ← 怎么"查"结构（索引内核：目录范围怎么高效解析）
     ↓ 承载
VikingMem       ← 怎么"存"结构（数据模型：结构化的内容怎么持续演化）
```

---

<a id="what"></a>
## 二、OpenViking 是什么

> 一个面向 AI Agent 的**上下文数据库**——一个文件系统，装下 Agent 知道的一切：**知识、记忆、技能**。

三类上下文统一组织在 `viking://` 虚拟文件系统下：

| 类型 | 路径 | 内容 | 谁写入 |
|---|---|---|---|
| **Resource** | `viking://resources/` | 文档、代码、网页 | 用户导入 |
| **Memory** | `viking://user/{id}/memories/` | 画像、偏好、事件、实体、经验 | 会话提取 / 显式记录 |
| **Skill** | `viking://user/{id}/skills/` | 任务说明 + 支撑资源 | 用户或系统 |

**一个决定性的设计选择**：在 OpenViking 里，**上下文就是 Markdown 文件**。所以：

1. 可见、可改、可 diff、可 `grep`；
2. 和"目录感知检索"天然融合——因为一切都是路径，路径就是索引。

---

<a id="arch"></a>
## 三、OpenViking 整体架构图

五层结构，从接入到索引内核。**注意最底下两层是分开的**：内容存 RAGFS，索引存向量库。

```mermaid
flowchart TB
    subgraph ACCESS["① 接入层 Access"]
        direction LR
        C1["CLI<br/>ov"]
        C2["SDK<br/>Python / TS / Go"]
        C3["MCP Server<br/>Agent 工具协议"]
        C4["HTTP Server<br/>REST API"]
    end

    subgraph SERVICE["② 业务层 Service"]
        direction LR
        S1["FSService<br/>ls / tree / read / write<br/>mv / rm / grep / glob<br/>abstract / overview"]
        S2["SearchService<br/>search / find"]
        S3["SessionService<br/>commit / archive"]
        S4["ResourceService<br/>add_resource / add_skill"]
    end

    subgraph CAP["③ 能力层 Capability"]
        direction TB
        R1["**Retrieve**<br/>IntentAnalyzer → HierarchicalRetriever<br/>Rerank → ContextAssembler"]
        M1["**Memory**<br/>SessionCompressorV3 → ExtractLoop<br/>SchemaModelGenerator → MemoryUpdater<br/>merge_op 算子库 / ov compile 巩固"]
        P1["**Parse**<br/>Parser（PDF/MD/HTML/DOCX）<br/>Markdown 结构感知切分<br/>TreeBuilder"]
        Q1["**Semantic Queue**<br/>L0/L1 自底向上生成<br/>+ 向量入队"]
    end

    subgraph STORE["④ 存储层 Storage"]
        direction TB
        V1["**VikingFS**<br/>viking:// URI 虚拟文件系统<br/>（统一抽象，隐藏后端）"]
        V2["**RAGFS**（原 AGFS，Rust）<br/>正文 L0/L1/L2 + 多后端<br/>localfs / s3fs"]
        V3["**Vector Index**<br/>uri / vector / sparse_vector<br/>level / abstract / context_type"]
        V4["**TTL 与回收**<br/>过期调度 / 归档"]
    end

    subgraph ENGINE["⑤ 索引内核 Index Engine"]
        direction LR
        E1["**TrieHI 目录索引**<br/>uri 声明为 path 类型<br/>前缀 → Roaring Bitmap"]
        E2["**稠密向量索引**<br/>ANN"]
        E3["**稀疏 / BM25 索引**<br/>词法精确匹配"]
    end

    ACCESS --> SERVICE --> CAP
    CAP --> STORE
    V1 --> V2
    V3 --> ENGINE
    V4 --> V2

    style ACCESS fill:#f3e5f5
    style SERVICE fill:#e3f2fd
    style CAP fill:#e8f5e9
    style STORE fill:#fff4e1
    style ENGINE fill:#fce4ec
```

**两条独立的数据通路**（这是理解整个系统的关键）：

| 通路 | 走向 | 特点 |
|---|---|---|
| **写通路** | 输入 → Parser → TreeBuilder → ResourceProcessor → RAGFS → SemanticQueue → 向量索引 | 异步、可慢 |
| **读通路** | Query → IntentAnalyzer → 全局召回 → Rerank → ContextAssembler → 结果 | 必须快，影响首 token 时间 |

> **价格模型决定架构**：写入一次，读取百万次。所以写通路可以异步、可以调 LLM、可以跑队列；读通路必须压到百毫秒级。

---

<a id="mapping"></a>
## 四、三篇论文对应的模块

<a id="mapping-table"></a>
### 4.1 对照总表

状态：✅ 完整落地且语义一致 · ⚠️ 实现方式不同 · ➕ 开源版额外扩展 · ❌ 未实现

| 架构图中的模块 | **VikingMem**<br>（记忆） | **TrieHI**<br>（目录索引） | **VikingRAG**<br>（省 token RAG） |
|---|:---:|:---:|:---:|
| **① 接入层 — MCP Server** | — | — | ✅ 四工具暴露为 `find`/`list`/`grep`/`read`，另有 `tree`/`glob` ➕ |
| **② FSService** | — | ✅ `ls`/`tree`/`mv`/`rm` 走目录范围 | ✅ `grep`/`glob`/`abstract`/`overview` |
| **② SearchService** | — | ✅ `target_uri` → PathScope | ✅ `find`/`search` 两档 |
| **② SessionService** | ✅ `commit_async` 两阶段归档 | — | — |
| **③ Retrieve** | ✅ `DEFAULT_QUOTAS` 按类配额 | ✅ 召回前置目录范围解析 | ✅ `Tier` 四档 + `max_tokens` 硬预算 ➕ |
| **③ Memory** | ✅ **核心**：ExtractLoop / 算子库 / EUA | — | — |
| **③ Parse** | — | — | ✅ **核心**：结构感知切分 + TreeBuilder |
| **③ Semantic Queue** | ⚠️ 记忆侧用 memory 模板渲染 | — | ✅ **核心**：L0/L1 自底向上生成 |
| **④ VikingFS** | ✅ `memories/` 命名空间 | ✅ URI 即路径 | ✅ URI 物化（`φ_D`） |
| **④ RAGFS** | ✅ Markdown 即记忆 | — | ✅ 正文 L2 |
| **④ Vector Index** | ✅ `abstract` 存记忆正文 | ✅ **`uri` 的 `FieldType: "path"`** | ✅ `level` 字段区分 L0/L1/L2 |
| **⑤ TrieHI 索引** | — | ✅ **核心**：`dir_index.cpp` | ✅ 借它实现"作用域隔离" |
| **⑤ 稠密 + BM25** | ✅ 混合检索 | — | ✅ Search / Grep 分别用 |
| **④ TTL 与回收** | ✅ 替代 `TIME_COMPRESS` | — | — |

**一眼看出分工**：

- **VikingMem** 几乎全在 ③ Memory + ② SessionService + ④ Vector Index；
- **TrieHI** 集中在 ⑤ 索引内核 + ④ Vector Index 的 schema + ② FSService 的维护操作；
- **VikingRAG** 横跨 ③ Parse / Semantic Queue / Retrieve + ① MCP 工具层。

<a id="mapping-pipeline"></a>
### 4.2 每篇论文覆盖的管线

换一个视角：不看模块，看**数据流经的路径**。三条管线几乎不重叠——这正是它们能共存的原因。

```mermaid
flowchart LR
    subgraph P1["VikingMem — 记忆管线"]
        direction TB
        A1["Session 消息流"] --> A2["commit<br/>Phase1 归档"]
        A2 --> A3["Phase2 提取<br/>ExtractLoop"]
        A3 --> A4["merge_op 算子<br/>immutable/patch/replace/sum"]
        A4 --> A5["memories/*.md<br/>profile / events / experiences"]
        A5 --> A6["ov compile 巩固<br/>TTL 遗忘"]
    end

    subgraph P2["TrieHI — 索引管线"]
        direction TB
        B1["schema 声明<br/>uri = path 类型"] --> B2["PathScope<br/>field/path/depth"]
        B2 --> B3["build_scope_filter"]
        B3 --> B4["引擎 DSL<br/>must + conds + para"]
        B4 --> B5["TrieHI<br/>前缀 → bitmap"]
        B5 --> B6["位图与<br/>限定候选集"]
    end

    subgraph P3["VikingRAG — 文档 RAG 管线"]
        direction TB
        C1["PDF / MD / DOCX"] --> C2["结构感知切分<br/>按标题/段落/句子降级"]
        C2 --> C3["多粒度摘要<br/>L0 摘要 + L1 概览"]
        C3 --> C4["URI 物化<br/>viking://.../.abstract.md"]
        C4 --> C5["四工具<br/>Search/List/Grep/Read"]
        C5 --> C6["ContextAssembler<br/>四档 + 预算装配"]
    end

    P1 -.->|"记忆也存成文件<br/>所以也能被目录检索"| P2
    P2 -.->|"目录范围解析<br/>让工具的作用域生效"| P3

    style P1 fill:#e8f5e9
    style P2 fill:#fce4ec
    style P3 fill:#e3f2fd
```

---

<a id="seams"></a>
## 五、三个"缝合点"

三篇论文不是简单叠加——它们在**具体的代码位置上焊接**。下面三个位置最关键，也是读源码时最值得先看的。

```mermaid
flowchart TB
    subgraph SEAM1["缝合点 ①：uri 的类型声明"]
        direction TB
        S1A["论文3 的需求<br/>目录 URI 能限定搜索范围"]
        S1B["论文2 的方案<br/>把 uri 声明为 path 类型"]
        S1C["引擎行为<br/>为 uri 建路径前缀 Trie<br/>检索时展开成 Roaring Bitmap"]
        S1D["代码落点<br/>collection_schemas.py 第 90 行"]
        S1A -->|"需要"| S1B
        S1B -->|"启用"| S1C
        S1C -->|"定义在"| S1D
    end

    subgraph SEAM2["缝合点 ②：viking:// 这一套 URI"]
        direction TB
        S2A["VikingFS 统一抽象"]
        S2B["论文2：URI 是路径<br/>前缀 = 子树"]
        S2C["论文3：URI 是地址<br/>φ_D 物化对象"]
        S2D["论文1：URI 是记忆命名空间<br/>memories/ 下按类型分目录"]
        S2B --> S2A
        S2C --> S2A
        S2D --> S2A
    end

    subgraph SEAM3["缝合点 ③：ContextAssembler"]
        direction TB
        S3A["论文1 贡献<br/>按类型配额<br/>events 10 / preferences 3"]
        S3B["论文3 贡献<br/>按档位装配<br/>uri/abstract/overview/full"]
        S3C["合成结果<br/>配额决定'要几类'<br/>档位决定'每类多细'<br/>预算决定'总共多少'"]
        S3A --> S3C
        S3B --> S3C
    end

    SEAM1 --> SEAM2 --> SEAM3
```

逐个说清：

### 缝合点 ①：`FieldType: "path"`

`openviking/storage/collection_schemas.py`：

```python
{"FieldName": "uri", "FieldType": "path"}
```

- **VikingRAG** 在方法论上说"给一个目录 URI 就能限定搜索范围"（论文 §2.3 性质⑤ Scope isolation）；
- 但它没讲**怎么高效实现**；
- **TrieHI 论文** 提供了实现：把 `uri` 声明为 `path` 类型，引擎就会为它建**路径前缀 Trie**，检索时展开成 Roaring Bitmap 做位图与。

**这一行代码就是两篇论文的焊点。** 如果 `uri` 只是普通 `string`，VikingRAG 的"作用域隔离"就得退化成字符串 `LIKE` 前缀匹配。

### 缝合点 ②：`viking://` 这一套 URI

三篇论文都在用 URI，但**用法完全不同**——而 OpenViking 让它们共用同一套：

| 论文 | URI 的角色 | 代码位置 |
|---|---|---|
| **TrieHI** | URI 是**路径**：前缀关系 = 子树包含 | `expr.py` / `scope_filter.py` / `dir_index.cpp` |
| **VikingRAG** | URI 是**地址**：`φ_D` 把结构节点/摘要/正文都物化 | `viking_fs/` / `abstract_overview.py` |
| **VikingMem** | URI 是**命名空间**：`memories/` 下按类型分目录 | `memory_templates/builtin/*.yaml` 的 `directory` + `filename_template` |

**共用一套 URI 的收益**：记忆是文件，所以记忆也能被目录检索；文档是文件，所以文档也能被记忆算子改写。**一个地址系统支撑三种语义。**

### 缝合点 ③：`ContextAssembler`

这里最能体现"三篇论文是叠加而非替代"。装配一个上下文，同时受三个机制约束：

```python
# openviking/retrieve/context_assembler/params.py

# 论文1（VikingMem）：按记忆类型分配配额
DEFAULT_QUOTAS = {"events": 10, "entities": 10, "preferences": 3, "experiences": 0}

# 论文3（VikingRAG）：按详细程度分档
Tier = Literal["uri", "abstract", "overview", "full"]
DEFAULT_TIER: Tier = "abstract"

# 论文3：硬 token 预算
DEFAULT_MAX_TOKENS = 1600
```

组合起来是三层决策：

```
配额决定"要几类" → 档位决定"每类多细" → 预算决定"总共多少"
```

`budget.py` 的 `plan_entries` 用两阶段贪心背包实现：

1. **保底**：每个候选从期望档位逐级降级（`full → overview → abstract → uri`），直到放得下；
2. **升级**：剩余预算用来把高分候选从 `abstract` 升到 `overview`、再升到 `full`。

---

<a id="together"></a>
## 六、一次查询里三篇论文如何协作

把三个缝合点串起来，看一次真实查询发生了什么。这是全文档最值得反复读的一张图。

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户 / Agent
    participant MCP as MCP Server
    participant RET as Retrieve
    participant TRIE as TrieHI
    participant CA as ContextAssembler
    participant LLM as LLM

    U->>MCP: find("报销流程", target_uri="viking://resources/hr/")
    MCP->>RET: SearchService.find()

    Note over RET: ① 论文3：先读目录摘要作为查询规划上下文
    RET->>RET: abstract("viking://resources/hr/")

    Note over RET,TRIE: ② 论文2：解析目录范围
    RET->>TRIE: PathScope(uri, "viking://resources/hr/", depth=-1)
    TRIE-->>RET: bitmap（hr/ 子树内所有对象）

    Note over RET: ③ 论文3：稠密 + 稀疏混合召回<br/>并在 bitmap 内做位图与
    RET->>RET: 向量检索 + BM25，结果 ∩ bitmap

    Note over RET: ④ 论文1+3：rerank 后交给装配器
    RET->>CA: 候选列表 + 配额 + 预算
    CA->>CA: 配额：events 10 / preferences 3<br/>档位：默认 abstract<br/>预算：1600 token
    CA-->>RET: 装配结果（每条带档位）

    RET-->>LLM: URI + abstract 预览 + 分数

    Note over LLM: ⑤ 论文3：Agent 判断证据是否足够
    alt 证据不足
        LLM->>MCP: list("viking://resources/hr/") 只看一层
        MCP-->>LLM: 子节点列表
        LLM->>MCP: grep("报销|reimburse", uri="viking://resources/hr/")
        MCP-->>LLM: 精确匹配行 + 上下文
        LLM->>MCP: read(uri=.../reimburse.md, offset=40, limit=30)
        MCP-->>LLM: 命中附近的行
    else 证据足够
        LLM-->>U: 直接作答
    end

    Note over U,LLM: 全程未把完整目录塞进 prompt
```

**标注说明**：

| 步骤 | 谁在起作用 | 省了什么 |
|---|---|---|
| ① 读目录摘要做规划 | VikingRAG（摘要导航） | 不用加载正文就能知道范围对不对 |
| ② 目录范围 → bitmap | TrieHI | 范围过滤是位图与，不是字符串扫描 |
| ③ 混合召回 ∩ bitmap | TrieHI + VikingRAG | 不相关区域完全不进候选集 |
| ④ 配额 + 档位 + 预算 | VikingMem（配额）+ VikingRAG（档位/预算） | 默认只给摘要，按预算动态升降 |
| ⑤ 按需钻取 | VikingRAG（四工具） | 目录按层暴露，读文件可分页 |

---

<a id="refs"></a>
## 七、论文信息与代码锚点

### 7.1 三篇论文

| # | 论文 | 会议/状态 | arXiv |
|---|---|---|---|
| 1 | **VikingMem: A Memory Base Management System for Stateful LLM-based Applications**<br>Jiajie Fu, Junwen Chen, Mengzhao Wang, Aoxiang He, Maojia Sheng, Xiangyu Ke, Yifan Zhu, Yunjun Gao | PVLDB 2026（VLDB 2026 九月） | [2605.29640](https://arxiv.org/abs/2605.29640) |
| 2 | **Directory-Aware Query and Maintenance in Vector Databases**<br>Mengzhao Wang, Zheng Gong, Jingpei Hu, Jiajie Fu, Maojia Sheng, Junwen Chen, Yifan Zhu | ICDE 2026（已接收） | [2606.16903](https://arxiv.org/abs/2606.16903) |
| 3 | **VikingRAG: Accurate and Token-efficient Retrieval-augmented Generation over Structured Documents**<br>Peiyuan Gao, Gaoyuan Zhang, Haojie Qin, Yahui Sun, Qianyi Zhang, Yunhao Zhang, Zeyu Wang, Wei Lu | arXiv，已投稿 | [2609.11390](https://arxiv.org/abs/2609.11390) |

**开源与论文的关系**（官方措辞很重要）：

- `README.md` Research 章节：VikingMem 和 VikingRAG 都写 **"core mechanisms are integrated into OpenViking"**；VikingMem 另注明 **"open-sources a subset of these core capabilities"**。
- `docs/en/about/01-about-us.md`：**"Parts of their core mechanisms are integrated into OpenViking."**

所以对照的基调永远是：**部分机制集成，实现细节可能不同**。三篇文章里都专门标注了"未开源/机制不同"的地方。

**一个人事细节**：VikingRAG 的作者 **Haojie Qin (@qin-ctx)** 同时是 OpenViking 治理委员会成员——这些不是"第三方复现"，是**同一批人把论文做进了产品**。

### 7.2 按论文整理的关键源码锚点

#### VikingMem（记忆）

| 路径 | 内容 |
|---|---|
| `openviking/system_assets/memory/memory_templates/builtin/*.yaml` | Event/Entity schema 与算子声明（profile / events / preferences / entities / experiences / tools / skills / trajectories / cases） |
| `openviking/session/memory/merge_op/{base,patch,patch_handler,sum,replace,immutable}.py` | 算子库与 EUA 实现（Levenshtein + 0.8 阈值 + middle-out） |
| `openviking/session/memory/merge_op/link_merge.py` | 记忆间链接的合并与去重 |
| `openviking/session/memory/schema_model_generator.py` | YAML → Pydantic → 判别联合输出模型（单遍提取） |
| `openviking/session/memory/extract_loop.py` | 单遍提取 + 校验 + 修补重试 |
| `openviking/session/memory/memory_updater.py` | `read_message_ranges` / `MessageRange.pretty_print` / merge_op 应用 |
| `openviking/session/memory/session_extract_context_provider.py` | prefetch（top-k 候选实体） |
| `openviking/session/memory/consolidation_context_provider.py` | `ov compile` 巩固的上下文提供者 |
| `openviking/session/compressor_v3.py` | `SessionCompressorV3` 提取编排 |
| `openviking/session/auto_commit_policy.py` | 批次阈值策略（默认 150k token / 100 消息 / 86400s 空闲） |
| `openviking/session/working_memory.py` | Working Memory v2（7 段结构化文档） |
| `openviking/service/memory_compile.py` | `ov compile` 巩固入口 |
| `openviking/retrieve/context_assembler/params.py` | `DEFAULT_QUOTAS` / peer 惩罚系数 |
| `openviking/utils/time_decay.py` | 时间衰减编译为引擎 `score_fusion` |
| `openviking/ttl/` | TTL 过期与回收调度（替代论文的 `TIME_COMPRESS`） |

#### TrieHI（目录索引）

| 路径 | 内容 |
|---|---|
| `src/index/detail/scalar/bitmap_holder/dir_index.{h,cpp}` | **TrieHI 核心**：`TrieNode{path_segment_, parent_, children_, leaf_bitmap_, is_leaf_}`、`add_key`、`get_merged_bitmaps(prefix, depth, bitmaps)`、`collect_bitmaps_recursive`、`serialize_to_stream` |
| `src/index/detail/scalar/bitmap_holder/bitmap_field_group.{h,cpp}` | `make_path_field_copy(field, keys, depth)`、`is_path_field_name`、`normalize_path_key`、`get_dir_index()` |
| `src/index/detail/scalar/filter/filter_ops.cpp` | `MustOp` 走 `make_path_field_copy`；`MustNotOp` 走 `make_path_field_exclude_copy`（全集减子树） |
| `src/index/detail/scalar/bitmap_holder/bitmap.h` | `croaring/roaring.hh`（Roaring Bitmap） |
| `openviking/storage/collection_schemas.py` | `{"FieldName": "uri", "FieldType": "path"}` |
| `openviking/storage/expr.py` | `PathScope(field, path, depth=-1)` |
| `openviking/storage/scope_filter.py` | `build_scope_filter()` |
| `openviking/storage/vectordb_adapters/base.py` | `PathScope → {"op":"must","field":...,"conds":[path],"para":"-d=N"}`（约 line 407） |
| `openviking/storage/viking_fs/_ops.py` | `mv`（= cp + rm，pathlock 租约）、`_remove_descendants`（`PathScope(uri, parent, depth=1)` 递归） |

#### VikingRAG（省 token RAG）

| 路径 | 内容 |
|---|---|
| `openviking/parse/parsers/markdown.py` | 结构感知切分：`_find_headings`、`_build_structure`、`_process_sections_with_merge`、`_smart_split_content`、`_gh_slug` |
| `openviking/parse/tree_builder.py` | `TreeBuilder`：解析目标 URI、保留临时产物引用 |
| `openviking_cli/utils/config/parser_config.py` | `max_section_chars=2000`、`section_size_flexibility=0.3`、`abstract_max_chars=256`、`overview_max_chars=4000` |
| `openviking/storage/abstract_overview.py` | `.abstract.md` / `.overview.md` 的 OKF 格式、解析、写回 |
| `openviking/storage/queuefs/semantic_ops/directory_generation.py` | 目录摘要生成：自底向上聚合子项 summary、L0 截断、map-reduce |
| `openviking/utils/embedding_utils.py` | L0/L1/L2 分别入向量库（`ContextLevel` → `level` 字段） |
| `openviking/core/context.py` | `ContextLevel` 枚举（L0=0 / L1=1 / L2=2） |
| `openviking/storage/viking_fs/_semantic.py` | `search()` / `find()` / `abstract()` / `overview()` |
| `openviking/storage/viking_fs/_grep.py` | `grep()`：作用域校验、BM25 召回 + 本地精匹配、`level_limit` |
| `openviking/storage/viking_fs/_access.py` | 读写访问与权限 |
| `openviking/storage/viking_fs/_ops.py` | `ls` / `tree` / `glob` / `mv` / `rm` |
| `openviking/server/mcp_endpoint.py` | **全部 MCP 工具注册**：`find`/`search`/`read`/`list`/`tree`/`grep`/`glob`/`write`/`edit`/`remember`/`rule_search` |
| `openviking/retrieve/hierarchical_retriever.py` | 全局召回 + rerank；`RERANK_CANDIDATE_MULTIPLIER=2`；`LEVEL_URI_SUFFIX` |
| `openviking/retrieve/context_assembler/params.py` | `Tier` 四档、`DEFAULT_MAX_TOKENS=1600` |
| `openviking/retrieve/context_assembler/budget.py` | 两阶段背包：保底降级 + 剩余预算升级 |
| `agent-plugins/skills/ov-resources/SKILL.md` | **Agent 侧的"人类版 Algorithm 1"**：pick tool / drill down / stop |

### 7.3 官方文档

| 文档 | 路径 |
|---|---|
| 架构总览 | `docs/en/concepts/01-architecture.md` |
| 上下文类型 | `docs/en/concepts/02-context-types.md` |
| 上下文分层（L0/L1/L2） | `docs/en/concepts/03-context-layers.md` |
| 存储架构（双存储） | `docs/en/concepts/05-storage.md` |
| 提取 | `docs/en/concepts/06-extraction.md` |
| 检索 | `docs/en/concepts/07-retrieval.md` |
| 会话 | `docs/en/concepts/08-session.md` |
| 记忆 API | `docs/en/api/16-memory.md` |
| 记忆使用指南 | `docs/en/getting-started/09-memory.md` |
| 三篇论文的定位 | `README.md` 的 `## Research` |
| 论文与集成关系 | `docs/en/about/01-about-us.md` |

### 7.4 仓库目录速查

```
OpenViking-main/
├── openviking/              # Python 主体
│   ├── server/              # HTTP + MCP 接入
│   ├── service/             # 业务层（fs / search / session / resource / compile）
│   ├── retrieve/            # 检索：hierarchical_retriever / context_assembler
│   ├── session/             # 会话 + 记忆提取（memory/ 是 VikingMem 的主场）
│   ├── parse/               # 解析与结构切分（VikingRAG 的入口）
│   ├── storage/             # VikingFS + 向量库适配 + 摘要生成
│   ├── system_assets/       # 内置记忆模板 YAML
│   └── ttl/                 # TTL 与回收
├── src/                     # C++ 索引内核（TrieHI 在这里）
│   └── index/detail/scalar/bitmap_holder/dir_index.cpp
├── crates/                  # Rust：ragfs（内容存储）、ov_cli
├── agent-plugins/skills/    # Agent 侧技能提示词
├── docs/                    # 官方文档
└── benchmark/               # 评测
```

---

<a id="reading"></a>
## 八、阅读建议

### 按目的选入口

| 你想搞清楚什么 | 先读哪篇 | 重点看 |
|---|---|---|
| 记忆怎么存、怎么演化、怎么遗忘 | **文章 1** VikingMem | §2 流水账+档案卡 · §9 YAML 就是算子声明 · §10 EUA |
| 目录范围检索为什么快 | **文章 2** TrieHI | §5 不变量手算 · §12 七层调用链 |
| 怎么让 RAG 省 90% token | **文章 3** VikingRAG | §3 URI 物化 · §5 多轮检索 · §9 开源对照 |
| 三篇怎么拼成一个系统 | **本 README** | §五 缝合点 · §六 协作时序图 |

### 三篇文章的共同结构

三篇都采用"**生活化类比 → 精确表述 → 源码锚点**"的双层讲法，都带：

- 置顶目录 + 全部锚点可跳转；
- 十几到二十几张 mermaid 图（架构图 + 流程图 + 时序图）；
- 章节末尾的 `[↑ 返回目录]`；
- **诚实标注开源版与论文原型的差异**（不假装能力都在）；
- 术语速查表 + FAQ。

### 建议的阅读顺序

```mermaid
flowchart LR
    A["先读本 README<br/>建立架构地图"] --> B["文章 2 TrieHI<br/>（最底层，最容易独立读懂）"]
    B --> C["文章 3 VikingRAG<br/>（在 TrieHI 之上讲检索方法论）"]
    C --> D["文章 1 VikingMem<br/>（最上层，数据模型最复杂）"]
    D --> E["回来重读<br/>§五 缝合点"]

    style A fill:#e1f5ff
    style E fill:#e1f5ff
```

**为什么这个顺序**：TrieHI 是纯索引问题，不依赖 LLM 语义，最容易建立确定性直觉；VikingRAG 建立在"目录范围可查"这个前提上；VikingMem 的数据模型（Event/Entity/算子）最抽象，放最后。

---

**许可**：OpenViking 采用 AGPL-3.0。本文档中的代码引用仅用于技术分析。

[↑ 返回目录](#toc)