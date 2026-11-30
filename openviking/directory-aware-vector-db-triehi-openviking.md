# 目录感知的向量数据库：TrieHI 论文精读与 OpenViking 源码对照

> **论文**：*Directory-Aware Query and Maintenance in Vector Databases*
> Mengzhao Wang, Zheng Gong, Jingpei Hu, Jiajie Fu, Maojia Sheng, Junwen Chen, Yifan Zhu
> 杭州电子科技大学 / 浙江大学 / 字节跳动 · arXiv:2606.16903 · 2026
>
> **代码**：`OpenViking-main/`（volcengine/OpenViking，AGPL-3.0，AI Agent 上下文数据库）
>
> **一句话总结**：向量数据库今天把 `path` 当成普通字符串字段，导致"按目录递归搜索"慢、"移动/合并目录"更慢。这篇论文主张把**目录树本身**存成索引（TrieHI），于是递归查询变成"走到节点读一个集合"，目录搬迁变成"改几个指针"。

---

<a id="toc"></a>
## 目录

**第一部分：先把问题说清楚**

- [0. 三分钟读懂全文](#s0)
- [1. 问题的起点：路径不是普通字符串](#s1)
  - [1.1 一个共享文件夹的故事](#s1-1)
  - [1.2 扁平元数据到底丢了什么](#s1-2)
  - [1.3 今天大家是怎么凑合的（以及为什么不行）](#s1-3)
- [2. 论文的解法：把目录做成一等公民](#s2)
  - [2.1 两个原语：DSQ 与 DSM](#s2-1)
  - [2.2 四种查询，一张图看懂](#s2-2)
  - [2.3 MOVE 和 MERGE 为什么特别难](#s2-3)
  - [2.4 四条设计要求（以及 ANN 无关性为什么重要）](#s2-4)

**第二部分：三个方案，从"最直觉"到"最原生"**

- [3. 方案一：PE-Online（查询时现算）](#s3)
  - [3.1 存什么](#s3-1)
  - [3.2 怎么查](#s3-2)
  - [3.3 怎么改](#s3-3)
  - [3.4 它为什么会在浅目录上崩掉](#s3-4)
- [4. 方案二：PE-Offline（写入时先算好）](#s4)
  - [4.1 存什么：祖先全物化](#s4-1)
  - [4.2 查询反转：非递归反而变贵](#s4-2)
  - [4.3 MOVE 的两段代价](#s4-3)
- [5. 方案三：TrieHI（把目录树存成索引）](#s5)
  - [5.1 数据结构：一个节点长什么样](#s5-1)
  - [5.2 核心不变量：动手算一遍](#s5-2)
  - [5.3 三种操作分别怎么做](#s5-3)
  - [5.4 为什么 MOVE 能便宜到 O(深度)](#s5-4)
- [6. 三方案总对比](#s6)
  - [6.1 权衡总表](#s6-1)
  - [6.2 复杂度总表](#s6-2)
  - [6.3 一句话选型建议](#s6-3)

**第三部分：实验数字背后的故事**

- [7. 实验怎么做的](#s7)
- [8. 关键数字解读](#s8)
  - [8.1 递归查询：365 ms vs 0.27 ms](#s8-1)
  - [8.2 非递归查询：完全反转](#s8-2)
  - [8.3 MOVE / MERGE：方差暴露了问题](#s8-3)
  - [8.4 存储与构建开销](#s8-4)
  - [8.5 为什么 PG 和 IVF 曲线不一样](#s8-5)
- [9. 端到端：在真实 Agent 场景里值多少](#s9)

**第四部分：OpenViking 源码对照**

- [10. OpenViking 是什么](#s10)
  - [10.1 一句话与一棵树](#s10-1)
  - [10.2 架构总览](#s10-2)
  - [10.3 论文 Table III 的三项能力](#s10-3)
- [11. TrieHI 在代码里的样子](#s11)
  - [11.1 C++ 结构逐个看](#s11-1)
  - [11.2 与论文原型的关键差异（重点）](#s11-2)
  - [11.3 depth 参数：开源版的"意外收获"](#s11-3)
- [12. 一次递归查询的完整链路](#s12)
  - [12.1 从 Python 到 C++ 的七层](#s12-1)
  - [12.2 时序图](#s12-2)
  - [12.3 代码地图](#s12-3)
- [13. DSM 在 OpenViking 里怎么落地](#s13)
- [14. L0/L1/L2：目录范围 + 分层摘要](#s14)

**第五部分：结论与附录**

- [15. 五条可迁移的经验](#s15)
- [16. 术语速查表](#s16)
- [17. 常见疑问 FAQ](#s17)
- [18. 参考](#s18)

---

<a id="s0"></a>
## 0. 三分钟读懂全文

如果你只有三分钟，读这一节就够了。

**痛点**：向量数据库会把你的 PDF、代码、笔记切成一堆"条目"，每条配一个向量。你搜"架构设计"，它按余弦相似度返回最像的几条——**但它不知道 `/archive/v1.0/` 里的旧文档已经作废了**，也不知道 `/logs/` 下的日志其实跟你毫无关系。

**为什么不知道**：因为绝大多数向量数据库只把路径当普通字符串存（`path = "/docs/v2.0/a.md"`），能做的只有"等于"和"前缀匹配"。而"搜索 `/docs/` 下面**所有层级**的文件"这件事，DB 不会做，只能应用层自己算。

**应用层怎么凑合**：先查目录服务，把 `/docs/` 下所有子目录路径列出来（可能几万个），再拼成 `path IN ('/a', '/b', '/c', ...)` 一个巨长的 OR 条件丢给向量库。结果是：
- 查询慢（每次都要枚举一遍目录树）；
- 改结构更慢（移动一个目录，得把所有子路径字符串全部改写）。

**论文主张**：别把目录摊平成字符串，**把目录树本身存进索引**。这样：
- 查"整个子树" = 走到那个节点，读它上面挂的成员集合（一次读取，与子树大小无关）；
- 移动整个子树 = 改一个父指针（与子树大小无关）。

**三个方案对比**（WIKI-Dir 数据集，194 万条目）：

| 方案 | 递归查询目录解析耗时 | 移动子树代价 |
|---|---|---|
| PE-Online（查询时现算） | 平均 **365 ms**，P99.9 **2654 秒** | 与子树目录数成正比 |
| PE-Offline（写入时先算好） | 平均 **0.235 ms** | 与子树目录数成正比 + 祖先更新 |
| **TrieHI（原生前缀树）** | 平均 **0.273 ms** | **只与路径深度成正比** |

**在 OpenViking 里的效果**（LOCOMO 长对话记忆问答）：

- OpenClaw 原生记忆 24.2% → 接入 OpenViking 后 **82.1%**
- 平均查询时间 95.1s → **38.8s**，总输入 token 3.9 亿 → **3742 万**

---

<a id="s1"></a>
## 1. 问题的起点：路径不是普通字符串

<a id="s1-1"></a>
### 1.1 一个共享文件夹的故事

假设你在一家公司，服务器上有个共享盘：

```
/公司/
├── HR/
│   ├── 员工手册.pdf
│   └── 政策/
│       └── 福利政策.pdf
├── 法务/
│   └── 法务报告.pdf
├── A部门/
│   ├── 周报.pdf
│   └── OKR/
│       └── A部门目标.pdf
├── B部门/
│   ├── 周报.pdf
│   └── OKR/
│       └── B部门目标.pdf
└── 归档/
    └── HR/
        └── 旧政策.pdf      ← 2018 年的，早就作废
```

现在有人问："**福利政策**是怎么说的？"

一个"只懂向量相似度"的系统会把 `福利政策.pdf` 和 `旧政策.pdf` 都召回来——它们标题相似、内容相似、向量距离很近。但 `旧政策.pdf` 是归档区的作废文件，返回它就会误导用户。

**这不是排序算法的问题，是"资格"的问题**：`/归档/` 这个子树根本不应该是候选。

再换一个查询："**A部门 OKR 里写了什么？**"

- 如果按消息/文件粒度检索，可能召回 `/A部门/OKR/A部门目标.pdf`（对）和 `/B部门/OKR/B部门目标.pdf`（错，B 部门的）；
- 如果按"整个公司"检索，B 部门那份会因为"OKR""目标"这些词而排得很高。

**人是怎么解决这个问题的？** 靠目录：先点进 `/A部门/OKR/`，然后只看这个文件夹里的东西。目录就是**范围（scope）**，范围决定什么有资格参与排序。

<a id="s1-2"></a>
### 1.2 扁平元数据到底丢了什么

向量数据库传统上把元数据当"扁平标量属性"，也就是一堆键值对：

```
id: doc_8
vector: [0.12, -0.34, ...]        ← 1024 维
path: "/A部门/OKR/A部门目标.pdf"    ← 就是一个字符串
```

能做的是标量过滤：`path = "..."`、`path LIKE "/A部门/%"`、`category = "finance"`。

这套机制对**扁平属性**很好用（颜色、价格、分类）。但目录有一样东西是扁平属性没有的：**拓扑（topology）**。

```mermaid
flowchart TB
    subgraph L["目录：有拓扑"]
        direction TB
        R["/公司/"] --> H["HR/"]
        R --> D["A部门/"]
        R --> AR["归档/"]
        H --> HP["政策/"]
        HP --> HPF["福利政策.pdf"]
        AR --> AHR["HR/"]
        AHR --> OLD["旧政策.pdf"]
        D --> DOKR["OKR/"]
        DOKR --> TGT["A部门目标.pdf"]
    end

    subgraph F["扁平元数据：没有拓扑"]
        direction LR
        S1["path = '/公司/HR/政策/福利政策.pdf'"]
        S2["path = '/公司/归档/HR/旧政策.pdf'"]
        S3["path = '/公司/A部门/OKR/A部门目标.pdf'"]
    end

    L -->|"拍平成字符串<br/>丢失父子和兄弟关系"| F
```

拍平之后，下面这三个问题都**无法用一次查询表达**：

| 问题 | 本质 | 扁平元数据能做吗 |
|---|---|---|
| `/公司/HR/` 下面**所有层级**的文件 | 子树包含关系 | ❌ 只能前缀匹配，要么漏要么错 |
| `/公司/HR/` **只算直接挂在它下面的**文件 | 排除子树 | ❌ 前缀匹配做不到 |
| `/公司/HR/` 但**排除** `/公司/归档/HR/` | 子树差集 | ❌ 得应用层算 |

> **类比**：扁平元数据像在每张文件卡片上手写**完整路径**。你想知道"HR 部门下所有文件"时，只能靠"卡片上有没有以 HR 开头"来猜——一旦归档区里也有个 HR，就猜错了。而目录树像真实的档案柜：HR 抽屉里的东西就是 HR 的，归档柜里那个 HR 跟它没关系。

<a id="s1-3"></a>
### 1.3 今天大家是怎么凑合的（以及为什么不行）

工程上最常见的绕行方案是：**把目录结构放在向量数据库外面**，用一个单独的目录服务（或者一张 SQL 表）维护。

```mermaid
sequenceDiagram
    participant App as 应用层
    participant Dir as 外部目录服务<br/>(SQL / 元数据表)
    participant VDB as 向量数据库

    App->>Dir: "给我 /HR/ 下所有子目录路径"
    Dir-->>App: ['/HR/', '/HR/政策/', ...]  （可能几万个）
    App->>App: 拼一个巨大的 OR 谓词<br/>path IN ('/HR/', '/HR/政策/', ...)
    App->>VDB: search(vector, filter=那个巨长的 OR)
    VDB->>VDB: 逐条路径求并集
    VDB-->>App: 候选集
    Note over App,VDB: 问题 1：这一步对 DB 是不透明的，<br/>没法跟向量搜索协同优化
```

这个方案有两个致命代价：

**读路径的问题（读放大）**

- 目录枚举这一步发生在 DB 外面，DB 不知道你在干什么，**无法把"结构剪枝"和"向量搜索"放在一起优化**；
- 每次查询都要重新枚举一遍子树。子树越大，这一步越贵；
- 论文实测：WIKI-Dir 上平均 **365 ms**，最坏（P99.9）**2654 秒**——因为有些浅层目录下面挂着几十万个后代路径键。

**写路径的问题（写放大 + 一致性风险）**

移动 `/A部门/` 到 `/B部门/` 下面，逻辑上是**一个动作**，但物理上要：

1. 在外部目录服务里改树；
2. 在向量数据库里把该子树下**每一个文件**的 `path` 字段改掉（或者把每个路径键重映射）；
3. 这两步之间如果崩了，两份数据就不一致了。

> **类比**：把"HR 部门"整个搬到"分公司/HR"，结果要求你把**每一份文件卡片上手写的完整路径**都改一遍。文件有 10 万份，你就得改 10 万次。而如果你用的是真实档案柜，你只需要把那个抽屉拎到新柜子里。

论文对此的判断很直接：**这些问题的根源，是把目录结构放在了向量数据库外面。**

---

<a id="s2"></a>
## 2. 论文的解法：把目录做成一等公民

<a id="s2-1"></a>
### 2.1 两个原语：DSQ 与 DSM

论文形式化了两个基本操作，用词很讲究——不是"DSP（处理器）"也不是"函数"，而是**语义（semantic）**：

| 原语 | 全称 | 管什么 | 具体是什么 |
|---|---|---|---|
| **DSQ** | Directory-Semantic Query | **读**路径 | 把"目录约束"翻译成"哪些条目有资格参与向量排序" |
| **DSM** | Directory-Semantic Maintenance | **写**路径 | 改目录拓扑，同时保证金后序 DSQ 的语义正确 |

关键理念：**目录语义是"资格判定层"，不是"排序层"。**

```mermaid
flowchart LR
    Q["查询：<br/>'福利政策怎么说的'<br/>scope = /公司/HR/"] --> D["DSQ 范围解析<br/>（目录语义层）"]
    D --> C["候选条目 ID 集合<br/>{doc_1, doc_2}"]
    C --> V["向量排序<br/>（ANN 执行器）"]
    V --> R["最终 top-k"]
    subgraph Note["论文不碰这里"]
        V
    end
```

这个分层非常重要，后面会反复用到：**DSQ 决定"谁有资格"，ANN 决定"谁在前"**。所以目录语义层可以套在任何 ANN 索引（图索引、IVF、甚至暴力搜索）上面，不需要改 ANN 算法。

<a id="s2-2"></a>
### 2.2 四种查询，一张图看懂

论文只定义了**两个基础原语**（递归 / 非递归），其余都是组合出来的。用第 1 节那棵公司目录树举例：

```mermaid
flowchart TB
    subgraph R1["① 递归查询（recursive）"]
        direction TB
        A1["scope = /公司/HR/"] --> A2["包含：/HR/员工手册.pdf<br/>/HR/政策/福利政策.pdf"]
        A3["不包含：/归档/HR/旧政策.pdf<br/>（虽然也叫 HR，但在别的子树）"]
    end

    subgraph R2["② 非递归查询（non-recursive）"]
        direction TB
        B1["scope = /公司/HR/"] --> B2["只含：/HR/员工手册.pdf"]
        B3["不含：/HR/政策/福利政策.pdf<br/>（它在子目录里）"]
    end

    subgraph R3["③ 排除查询（derived）"]
        direction TB
        C1["递归(/公司/) 减去 递归(/公司/归档/)<br/>= 递归查 + 非(子树)"]
    end

    subgraph R4["④ 兄弟/祖先（derived）"]
        direction TB
        D1["父 = 递归(/) 减去 递归(兄弟们)<br/>兄弟 = 递归(父) 减去 递归(自己)"]
        D2["都可由 ① ② 组合得到"]
    end
```

用**一句话记住区别**：

> **递归** = "这个部门**以及下面所有层级**的东西"
> **非递归** = "**只算**直接放在这个部门这一层的东西，子部门的不算"

这个区别在 SQL 里恰好对应"含子目录的前缀匹配"和"精确等于"，但在向量库里两者都不是免费操作——下面会看到，为什么选了哪一个，直接决定你的系统在哪个方向被卡住。

<a id="s2-3"></a>
### 2.3 MOVE 和 MERGE 为什么特别难

论文只挑了两个结构性变更作为代表，因为它们最能暴露问题：

```mermaid
flowchart LR
    subgraph MOVE["MOVE：整棵子树换父节点"]
        direction TB
        M1["/A部门/  →  /B部门/A部门/"]
        M2["内部结构不变<br/>但所有后代的**完整路径**都变了"]
        M1 --> M2
    end

    subgraph MERGE["MERGE：源子树并入目标子树"]
        direction TB
        G1["/A部门/  并入  /B部门/"]
        G2["A部门/周报.pdf  →  B部门/周报.pdf"]
        G3["A部门/OKR/ 与 B部门/OKR/<br/>同名 → 递归合并，成员取并集"]
        G1 --> G2 --> G3
    end
```

为什么难？因为**一次逻辑操作影响了大量后代**。

- 论文实测：动的是**一个**目录；
- 实际要改的是**该子树下所有目录键**（论文记作 `m_u`）；
- 在 WIKI-Dir 那种平均深度 11.95、36 万目录的数据集上，`m_u` 可以非常大。

MERGE 还额外多一层：同名目录要递归合并，成员集合要求并集，所以 **MERGE 永远不比 MOVE 便宜**。

<a id="s2-4"></a>
### 2.4 四条设计要求（以及 ANN 无关性为什么重要）

论文列了四条硬性要求，这是评判三个方案的标尺：

| # | 要求 | 通俗解释 | 为什么必须有 |
|---|---|---|---|
| ① | **范围正确性** | 说查 `/HR/` 递归，就一条不能漏、一条不能多 | 基础正确性 |
| ② | **查询效率** | 解析范围不能"每次都扫一遍大子树" | 搜索在关键路径上，用户能感觉到 |
| ③ | **维护效率** | 改结构时不要重写子树里每个条目 | 组织结构是**经常**变的（尤其 Agent 场景） |
| ④ | **ANN 索引无关性** | 目录层只负责"算出候选集"，不改向量索引本身 | 见下 |

第 ④ 条值得多说两句，因为它是**架构决策**而不是性能优化：

> **类比**：目录语义层像一个"门卫"，负责筛出"今天允许进楼的人"；ANN 索引是"楼里的排队系统"，负责决定谁先办业务。门卫可以换（不同的目录方案），排队系统也可以换（HNSW / IVF / 暴力），两者互不干扰。

好处是实打实的：
- 同一套目录语义可以同时服务**图索引（PG）和分区索引（IVF）**——论文正是这么做的；
- 目录层天然能和**混合检索（dense + sparse）**、**Rerank** 叠加，因为它只改候选集，不碰打分；
- 换成更好的 ANN 算法时，目录层不用重写。


[↑ 返回目录](#toc)

---

<a id="s3"></a>
## 3. 方案一：PE-Online（查询时现算）

**Path Expansion - Online**。这是最直觉的做法：**只存精确父路径，递归在查询时现场算。**

> **类比**：你手上没有"HR 部门总清单"，只有每个小抽屉的清单。老板问"HR 下面都有什么"，你就得跑遍 HR 下每一个子抽屉，把清单抄到一起。

<a id="s3-1"></a>
### 3.1 存什么

只维护三个结构，都很轻：

```mermaid
flowchart TB
    subgraph S["PE-Online 的元数据（三个结构）"]
        direction TB
        E1["① 条目→目录 映射<br/>doc_2 → /HR/Policies/"]
        E2["② 父路径倒排索引<br/>/HR/Policies/ → {doc_2}<br/>（posting list：某个目录下直接挂的条目集合）"]
        E3["③ 辅助目录索引<br/>所有路径键的集合<br/>（支持前缀枚举、查直接子目录）"]
    end
```

写入 `doc_2` 到 `/HR/Policies/` 时，**只做三件小事**：
1. 记下它的父目录是 `/HR/Policies/`；
2. 往 `/HR/Policies/` 的 posting list 里加一个 `doc_2`；
3. 如果 `/HR/Policies/` 这个键还不存在，在辅助目录索引里注册一下。

**注意：完全不碰 `/` 和 `/HR/` 的 posting list。** 这就是它"省空间"的原因。

<a id="s3-2"></a>
### 3.2 怎么查

| 查询类型 | 步骤 | 代价 |
|---|---|---|
| **非递归** `/HR/` | 直接取 `/HR/` 的 posting list | **1 次查找**，很便宜 ✓ |
| **递归** `/HR/` | ① 辅助索引枚举子树所有路径键 `K = {/HR/, /HR/Policies/}`<br/>② 逐键取 posting list<br/>③ 求并集 | **枚举 + m_q 次查找 + 并集** ✗ |

设 `m_q` = 查询子树里的目录键数量，则递归查询的元数据开销**线性于 `m_q`**。

这就埋下了雷：**如果一个目录很浅但子树巨大**（比如 `/公司/` 或者维基百科的 `/Science/`），`m_q` 会非常恐怖。

<a id="s3-3"></a>
### 3.3 怎么改

**MOVE `/A部门/` → `/B部门/A部门/`**：

1. 从辅助目录索引枚举源侧所有键：`/A部门/`、`/A部门/OKR/`；
2. 前缀替换算出目标键：`/B部门/A部门/`、`/B部门/A部门/OKR/`；
3. 每个源键的 posting list 重挂到目标键；
4. 辅助索引删旧键、插新键。

代价 **O(m_u)**，`m_u` = 被移动子树里的目录键数。

注意论文这里有个精确之处：**代价是跟"目录键数量"成正比，而不是跟"条目数量"成正比。** 因为条目本身不用动，只是它所属的路径键改名了。这比"改每个文件的 path 字段"好，但仍然是**子树规模相关**的。

**MERGE** 更贵：每个源目标键对都要做"取源 posting + 取目标 posting + 求并集 + 写目标 + 删源"，所以 **≥ MOVE**，冲突多时明显更贵。

<a id="s3-4"></a>
### 3.4 它为什么会在浅目录上崩掉

论文的 Fig 10 揭示了 WIKI-Dir 的结构特征：**浅层路径包含着巨大的后代子树，而直接扇出（immediate fan-out）相对有限。**

这正好击中 PE-Online 的软肋：

```mermaid
flowchart TB
    A["查询锚点在浅层<br/>例如 /Science/"] --> B["枚举出巨量后代路径键<br/>m_q 非常大"]
    B --> C["对每个键查一次 posting list"]
    C --> D["求并集：Bitmap 运算量爆炸"]
    D --> E["延迟随 m_q 线性增长<br/>实测平均 365 ms<br/>P99.9 达 2654 秒"]
    A2["查询锚点在深层<br/>例如 /Science/Physics/Optics/"] --> B2["m_q 小"]
    B2 --> C2["开销小"]
```

于是出现一个反直觉现象：**查询范围越"大"（越靠近根），它越慢；越"小"（越具体），它越快。** 而人类最常见的查询恰恰是从比较大的范围开始探索。

---

<a id="s4"></a>
## 4. 方案二：PE-Offline（写入时先算好）

**Path Expansion - Offline**。反过来做：**写入时就把祖先全部物化好，查询时一次搞定。**

> **类比**：这次你不等老板问，提前给每份文件在**每一级父目录**都登记一份副本。老板问"HR 下面有什么"，你直接抽出 HR 那本册子——一次搞定。代价是文件入库时你要抄很多遍，而且组织结构一改，所有副本都要重抄。

<a id="s4-1"></a>
### 4.1 存什么：祖先全物化

```mermaid
flowchart TB
    subgraph W["写入 doc_2 → /HR/Policies/"]
        direction TB
        A["① 路径展开器<br/>生成祖先序列：<br/>['/', '/HR/', '/HR/Policies/']"]
        A --> B["② doc_2 写进**每一层**的 posting list"]
        B --> C["/         → {doc_2}<br/>/HR/      → {doc_2}<br/>/HR/Policies/ → {doc_2}"]
        C --> D["深度为 t 的条目<br/>产生 **t 份** posting"]
    end
```

除了父路径倒排索引，还多了两个结构：
- **路径展开器（path expander）**：把精确父路径映射成祖先序列；
- **祖先物化倒排索引（ancestor-materialized inverted index）**：每个目录键 → 该目录**及以下**所有条目。

这带来一个副作用：**高层目录键（尤其 `/`）会物化出巨大的后代集合。** 根键的 posting list 等于全库条目数。

<a id="s4-2"></a>
### 4.2 查询反转：非递归反而变贵

| 查询类型 | 步骤 | 代价 |
|---|---|---|
| **递归** `/HR/` | 直接查祖先 posting list | **1 次查找**，极便宜 ✓✓ |
| **非递归** `/HR/` | ① 取 `SetTotal = Inc(/HR/)`（含后代）<br/>② 枚举直接子目录，取它们 posting 求并集得 `SetChildren`<br/>③ `SetTotal \ SetChildren` | **1 + c 次查找 + 集合并 + 集合差** ✗ |

用第 1 节的例子算：

```
/HR/ 的祖先 posting = {员工手册, 福利政策}     ← 含子目录里的
子目录 /HR/政策/ 的 posting = {福利政策}
差集 = {员工手册, 福利政策} \ {福利政策} = {员工手册}   ✓ 正确
```

所以**递归查询从"最贵"变成"最便宜"，非递归从"最便宜"变成"较贵"**——这是教科书式的"空间换时间"。

论文的实测（WIKI-Dir）：递归 235 µs（vs PE-Online 的 365 ms，**快 1500 倍**）；非递归 1.04 ms（vs PE-Online 的 29 µs，**慢了 36 倍**）。

<a id="s4-3"></a>
### 4.3 MOVE 的两段代价

PE-Offline 的 MOVE 分**两步**，这是它比 PE-Online 多出来的部分：

```mermaid
flowchart TB
    subgraph Step1["第一步：子树内部路径键重映射"]
        A1["枚举 /A部门/ 子树里的 m_u 个目录键"] --> A2["前缀替换算新键"]
        A2 --> A3["posting list 重挂 + 辅助索引更新"]
        A3 --> A4["代价 O(m_u)"]
    end

    subgraph Step2["第二步：子树**外部**的祖先聚合修正"]
        B1["令 S = 被移动子树根的聚合集合"]
        B1 --> B2["算出 A⁻（旧路径独有祖先）<br/>和 A⁺（新路径独有祖先）"]
        B2 --> B3["从 A⁻ 里删掉 S<br/>往 A⁺ 里加上 S"]
        B3 --> B4["共同祖先不动<br/>（迁移前后都包含它）"]
        B4 --> B5["代价 O(t)"]
    end

    Step1 --> Total["总代价 O(m_u + t)"]
    Step2 --> Total
```

> **关键理解**：为什么共同祖先不用动？因为 `/` 在迁移前后**都**包含 `/A部门/`，它的集合没有变化。只有那些"迁移前有、迁移后没有"（`A⁻`）和"迁移前没有、迁移后才有"（`A⁺`）的祖先需要修正。
>
> 这就是为什么"把 `/A部门/` 搬到 `/B部门/` 下面"看起来很复杂，但祖先修正其实很便宜——**瓶颈仍然是第一步的 O(m_u)**。

**MERGE** 同理，代价 `O(m_u + t)` 再加冲突集合的并集运算，**≥ MOVE**。

---

<a id="s5"></a>
## 5. 方案三：TrieHI（把目录树存成索引）

**Trie-based Hierarchical Index**。这是论文的主张：**不要在扁平字符串上做文章，直接把目录树存下来。**

> **类比**：前两个方案都是在"纸卡片上手写完整路径"这个前提下的优化——一个选择现场拼、一个选择提前抄。TrieHI 换了介质：**用真实的档案柜**。柜子有层级、有标签、每个抽屉上贴着"我这个抽屉及以下所有东西的清单"。找"HR 下面的所有东西"？走到 HR 抽屉，读那张清单。搬 HR 部门？把抽屉拎走。

<a id="s5-1"></a>
### 5.1 数据结构：一个节点长什么样

```mermaid
classDiagram
    class TrieNode {
        +string segment
        +TrieNode parent
        +Map~string, TrieNode~ children
        +Bitmap inclusive_ids
    }
    note for TrieNode "segment：本层目录名<br/>parent：父指针<br/>children：子名→子节点<br/>inclusive_ids：本节点及以下所有条目ID"
```

四个字段：
- `segment`：这一层的名字（`Policies`）；
- `parent`：父指针（**这是 MOVE 便宜的关键**）；
- `children`：子节点哈希表（`Policies` → `Policies` 节点）；
- `inclusive_ids`：**本节点及其所有后代**的条目 ID 集合，用 Roaring Bitmap 存。

另外还有一个独立的 **entry→node catalog**，记录每个条目当前挂在哪个节点下——所有方案都需要它，所以论文在比较 DSM 延迟时把它排除掉了（附录 A 的口径说明）。

<a id="s5-2"></a>
### 5.2 核心不变量：动手算一遍

整个方案只靠一条不变量撑着：

```
Inc(v) = Local(v)  ∪  ⋃ Inc(w)        w ∈ Child(v)
```

翻译成人话：**一个节点的清单 = 直接挂在它这里的条目 + 所有子节点的清单的并集。**

用第 1 节的例子，把论文 Fig 5 那棵树画出来（doc 编号沿用论文）：

```mermaid
flowchart TB
    ROOT["/ <br/>Inc={1,2,3,4,5,6,7,8,9}"]
    ROOT --> HR["HR/ <br/>Inc={1,2}"]
    ROOT --> FIN["Finance/ <br/>Inc={3}"]
    ROOT --> LEG["Legal/ <br/>Inc={4}"]
    ROOT --> DA["Dept_A/ <br/>Inc={5,8}"]
    ROOT --> DB["Dept_B/ <br/>Inc={6,9}"]
    ROOT --> ARC["Archive/ <br/>Inc={7}"]

    HR --> POL["Policies/ <br/>Inc={2}"]
    DA --> OKRA["OKR/ <br/>Inc={8}"]
    DB --> OKRB["OKR/ <br/>Inc={9}"]
    ARC --> HR2["HR/ <br/>Inc={7}"]

    POL -.-> D2["doc_2"]
    HR -.-> D1["doc_1"]
    OKRA -.-> D8["doc_8"]
    OKRB -.-> D9["doc_9"]
    HR2 -.-> D7["doc_7"]
```

**验证不变量**（拿 `Dept_A` 举例）：

```
Inc(Dept_A) = Local(Dept_A) ∪ Inc(OKR)
            = {doc_5}       ∪ {doc_8}
            = {doc_5, doc_8}     ✓ 与图中一致
```

再验证根节点：

```
Inc(/) = Local(/) ∪ Inc(HR) ∪ Inc(Finance) ∪ Inc(Legal)
                   ∪ Inc(Dept_A) ∪ Inc(Dept_B) ∪ Inc(Archive)
       = {} ∪ {1,2} ∪ {3} ∪ {4} ∪ {5,8} ∪ {6,9} ∪ {7}
       = {1,2,3,4,5,6,7,8,9}     ✓
```

**这就是"每个节点都是可复用的物化范围"的含义**——你不需要为每种查询重新算一遍子树，节点上那张清单就是答案。

<a id="s5-3"></a>
### 5.3 三种操作分别怎么做

**① 递归查询 `/Dept_A/`**

```mermaid
flowchart LR
    A["从根遍历<br/>/ → Dept_A/"] --> B["读 Inc(Dept_A) = {doc_5, doc_8}"]
    B --> C["交给 ANN 排序"]
```

代价：**O(t) 遍历 + 1 次集合读取**。不需要枚举后代路径键（对比 PE-Online），也不需要物化祖先（对比 PE-Offline）。

**② 非递归查询 `/Dept_A/`**

```
Inc(Dept_A) = {doc_5, doc_8}
Inc(children) = Inc(OKR) = {doc_8}
结果 = {doc_5, doc_8} \ {doc_8} = {doc_5}     ✓
```

代价：**O(t + c)**，`c` = 直接子节点数。和 PE-Offline 一样是集合差，但因为它是**从树上取**子节点集合（不是查一堆路径键），常数更小。

**③ MOVE `/Dept_A/` → `/Dept_B/` 下面**

```mermaid
flowchart TB
    subgraph Before["迁移前"]
        direction TB
        R1["/ Inc={1..9}"] --> DB1["Dept_B/ Inc={6,9}"]
        R1 --> DA1["Dept_A/ Inc={5,8}"]
        DA1 --> OKR1["OKR/ Inc={8}"]
    end

    subgraph After["迁移后"]
        direction TB
        R2["/ Inc={1..9}   ← 不变（共同祖先）"]
        R2 --> DB2["Dept_B/ Inc={5,6,8,9}<br/>← 加上了 S={5,8}"]
        DB2 --> DA2["Dept_A/ Inc={5,8}<br/>← 子树自己不变"]
        DA2 --> OKR2["OKR/ Inc={8}   ← 不变"]
    end

    Before -->|"1. 摘下 Dept_A<br/>2. 挂到 Dept_B 下<br/>3. 修正受影响祖先"| After
```

算一遍：
```
S = Inc(Dept_A) = {5, 8}
共同祖先 = {/}                     → 不动
A⁻（旧独有祖先）= {}               → 无需删除
A⁺（新独有祖先）= {Dept_B}         → 加上 S

Inc(Dept_B): {6,9} ∪ {5,8} = {5,6,8,9}    ✓
Inc(/):                不变（迁移前后都含 Dept_A）  ✓
```

**代价：O(t)。与子树里有多少目录键完全无关。**

**④ MERGE `/Dept_A/` 并入 `/Dept_B/`**

```mermaid
flowchart TB
    A["s = Dept_A（Inc={5,8}）<br/>d = Dept_B（Inc={6,9}）"] --> B["① 祖先聚合修正<br/>S 从旧独有祖先删掉<br/>加到 d 和新独有祖先上"]
    B --> C{"② 递归比对子树"}
    C -->|"名称不冲突"| D["整个子节点**整体重链接**<br/>改一个 parent 指针 + 两个 children map"]
    C -->|"名称冲突<br/>两边都有 OKR/"| E["递归 MERGE 那一对<br/>成员集合求并集"]
    E --> F["OKR/ Inc={8} ∪ {9} = {8,9}"]
    D --> G["结果：Dept_B/ Inc={5,6,8,9}"]
    F --> G
```

代价：**O(t + r)**，`r` = 递归调和中访问到的源节点数。**最坏情况 `r` 接近源子树节点数，但常见情况下大量非冲突子树是整体搬过去的。**

这就是论文说的："**非冲突子树作为一个单位重链接，只有冲突分支在 trie 节点上递归调和**"——注意对比：展开式方案是"每个后代路径键都要重映射"。

<a id="s5-4"></a>
### 5.4 为什么 MOVE 能便宜到 O(深度)

这是全文最值得记住的一个洞察，值得单独讲清楚。

```mermaid
flowchart TB
    subgraph Exp["展开式：子树 = 一堆路径字符串"]
        direction TB
        E1["路径键集合：<br/>/Dept_A/、/Dept_A/OKR/、<br/>/Dept_A/X/、/Dept_A/X/Y/ ..."]
        E1 --> E2["迁移 = 每个字符串都要<br/>重新计算 + 重新插入索引"]
        E2 --> E3["代价 O(m_u)<br/>m_u 可以是几万"]
    end

    subgraph Trie["TrieHI：子树 = 一个有身份的节点"]
        direction TB
        T1["Dept_A 这个 TrieNode 对象"]
        T1 --> T2["迁移 = 改 parent 指针<br/>+ 两个 children map 的一增一删"]
        T2 --> T3["代价 O(t)<br/>t 是路径深度，通常个位数"]
    end
```

**本质区别**：在展开式设计里，子树**没有身份**——它只是"一批恰好共享前缀的字符串"。你没法"移动一批字符串"，只能逐个改写。

在 TrieHI 里，子树**有稳定的身份**——它就是一个节点对象，有一堆后代指针指着它。你可以"移动这个对象"。

> **一句话**：`O(m_u) → O(t)` 的降阶，来源是**从"操作数据"变成"操作指针"**。

代价当然是有的：每个节点要多存一个 `inclusive_ids` 位图，所以 TrieHI **存储开销最大**（论文实测 WIKI-Dir 上 +401 MB，ARXIV-Dir 上 +292 MB）。这是"用空间换可复用范围 + 树局部维护"。

---

<a id="s6"></a>
## 6. 三方案总对比

<a id="s6-1"></a>
### 6.1 权衡总表（论文 Table I + II）

| 维度 | PE-Online<br/>查询时展开 | PE-Offline<br/>写入时展开 | **TrieHI**<br/>原生前缀树 |
|---|---|---|---|
| **索引存储** | 低<br/>每条目 1 份父路径 posting | 高<br/>每条目 t 份祖先 posting | **最高**<br/>树拓扑 + 每节点位图 |
| **写入开销** | 低<br/>1 次 posting 更新 + 1 次键注册 | 高<br/>t 次 posting 更新 | 中<br/>O(t) 节点访问 + 聚合更新 |
| **递归 DSQ** | ❌ **高**<br/>枚举 + m_q 次查找 + 并集 | ✅ 低<br/>1 次查找 | ✅ 低<br/>O(t) 遍历 + 1 次读取 |
| **非递归 DSQ** | ✅ **低**<br/>1 次查找 | ⚠️ 高<br/>1 + c 次查找 + 集合差 | ⚠️ 中<br/>O(t+c) 集合差 |
| **MOVE** | ❌ O(m_u) | ❌ O(m_u) + O(t) | ✅ **O(t)** |
| **MERGE** | ❌ O(m_u) + 冲突并集 | ❌ O(m_u + t) + 冲突并集 | ✅ O(t+r) |
| **本质** | 时间换空间 | 空间换时间 | **空间换"可复用范围 + 局部维护"** |

其中 `m_q` = 查询子树里的目录键数，`m_u` = 被变更子树里的目录键数，`t` = 路径深度，`c` = 直接子目录数，`r` = MERGE 中递归调和的源节点数。

<a id="s6-2"></a>
### 6.2 复杂度总表

```mermaid
flowchart LR
    subgraph Key["关键降阶（这是全文的核心贡献）"]
        direction TB
        K1["递归查询：<br/>O(m_q) → O(t)"]
        K2["MOVE：<br/>O(m_u) → O(t)"]
        K3["MERGE：<br/>O(m_u) → O(t + r)"]
    end
    Key --> Why["共同原因：<br/>子树从『一批字符串』<br/>变成『一个节点』"]
```

三条降阶的共同点：**把"与子树规模成正比"变成了"与路径深度成正比"**。

在 WIKI-Dir（平均深度 11.95、36.3 万目录）这种数据上，`m_u` 和 `t` 可以差四五个数量级——这就是为什么实测延迟能差上千倍。

<a id="s6-3"></a>
### 6.3 一句话选型建议

| 你的负载特征 | 建议 |
|---|---|
| 目录树很浅、几乎不变、查询全是"精确某一层" | PE-Online 就够，最省空间 |
| 目录树很深、几乎不变、查询大量是"整个子树" | PE-Offline 划算 |
| **目录树深、且结构经常变（Agent 记忆、协作工作区）** | **TrieHI** |
| 不确定，或者想一套方案通吃 | **TrieHI**（唯一没有"某一维度会崩"的） |

论文的立场很明确：**前两个方案"能表达"目录语义，但维护代价永远绑在被变更子树的大小上**。而 Agent 场景恰恰是"结构频繁变 + 需要递归检索"——两个条件同时成立，所以只能选 TrieHI。


[↑ 返回目录](#toc)

---

<a id="s7"></a>
## 7. 实验怎么做的

原有数据集都不暴露"目录语义操作"，所以论文自建了两个（已开源）：

| | **WIKI-Dir** | **ARXIV-Dir** |
|---|---|---|
| 来源 | Wikipedia 语料 + DBpedia 查询/标注 | arXiv 论文摘要 |
| 规模 | **194 万**向量化条目 | **276 万**摘要 |
| 目录数 | **363,467** 个目录 | 168 学科目录 + 432 时间目录 |
| 平均深度 | **11.95**（很深！） | 2.19（学科）/ 1.92（时间） |
| 命名空间 | 单层（Wikipedia 分类树） | **双层**：`/cs/AI/` 与 `/2024/05/` |
| 向量 | bge-m3，1024 维 | mxb-ai-embed-large-v1，1024 维 |
| 查询 | 456 条（带不同深度目录约束） | 1000 条（人工生成目录约束） |
| DSM 负载 | 1000 MOVE + 1000 MERGE | — |

**WIKI-Dir 的关键结构特征**（决定了实验结论）：分类树**很深**，但**浅层节点下面挂着巨量后代**。这正是 PE-Online 的死穴——它被迫在查询时展开这些巨量后代。

**ARXIV-Dir 的对照价值**：层级**很浅**，所以"查询时展开"的绝对代价小得多。这组数据用来验证结论不是只在一种拓扑上成立。

硬件与实现：Linux，48 核 Xeon Silver 4310 @2.10GHz，125GB RAM，C++ 实现，集成进字节 Viking 引擎，同时配 **PG（图索引）** 与 **IVF（分区索引）** 两种 ANN 执行器。

**度量口径**：
- **DSQ**：nDCG@k / Recall@k（检索质量）+ 端到端延迟 + **directory-only 延迟**（只算"把目录约束解析成候选 ID 集"这一步，不含向量排序）；
- **DSM**：MOVE / MERGE 的墙钟延迟；
- **开销**：构建时间 + 索引大小。

条目 ID 集合统一用 **Roaring Bitmap**（`croaring` 库），支持压缩的并/交/差。

---

<a id="s8"></a>
## 8. 关键数字解读

<a id="s8-1"></a>
### 8.1 递归查询：365 ms vs 0.27 ms

先看**只算目录解析**的延迟（论文 Table IV，单位 µs）：

| WIKI-Dir 递归查询 | Mean | P90 | P99 | **P99.9** |
|---|---|---|---|---|
| PE-Online | 365,000.80 | 669,527.67 | 913,704.33 | **2,654,322.00** |
| PE-Offline | **235.23** | 628.8 | 1,332.00 | 4,233.83 |
| TrieHI | 273.10 | 667.13 | 1,526.20 | **4,004.53** |

换算一下：

- PE-Online 平均 **365 毫秒**，P99.9 **2654 秒 ≈ 44 分钟**；
- PE-Offline / TrieHI 平均 **0.24 / 0.27 毫秒**。

**均值差 1300 倍，P99.9 差 66 万倍。**

这不是"优化了一点"，而是**一个能用、一个不能用**的差别。44 分钟的 P99.9 意味着：每 1000 次查询就有一次让用户等到崩溃。

为什么差这么多？因为 PE-Online 在浅层锚点上要枚举几十万个后代路径键，然后做几十万次 posting list 查找和 Bitmap 并集。而 TrieHI 只是"走 12 步到节点，读一个位图指针"。

ARXIV-Dir（层级浅）上差距小得多：PE-Online 平均 1.09 ms vs PE-Offline 0.00012 ms——**说明瓶颈确实来自"层级浅但子树巨大"这个结构，验证了分析。**

<a id="s8-2"></a>
### 8.2 非递归查询：完全反转

| WIKI-Dir 非递归 | Mean | 相对 PE-Online |
|---|---|---|
| PE-Online | **29.07 µs** | 1×（最快） |
| PE-Offline | 1,037.07 µs | 慢 36× |
| TrieHI | 945.17 µs | 慢 33× |

PE-Online 在这里最快，因为它只需要查一个精确父路径。

**但论文说这个代价其实无关紧要**，理由是：

> 非递归查询的元数据开销（约 1 ms）**相对于端到端向量搜索仍然很小**。

图 8 显示三种方案的端到端"质量-延迟"曲线在这个场景下差别不大——因为向量排序本身就要几十到几百毫秒，1 ms 的集合差被淹没了。

这就是论文诚实的取舍表述：

> "TrieHI **不是**为了最小化最简单的非递归查找；它的目标是提供高效的递归范围，同时让非递归开销**有界**。"

<a id="s8-3"></a>
### 8.3 MOVE / MERGE：方差暴露了问题

图 9 的墙钟延迟图，最有信息量的不是均值而是**方差**：

```mermaid
flowchart TB
    subgraph Bad["展开式方案（PE-Online / PE-Offline）"]
        direction TB
        B1["移动浅层大子树 → 极慢"]
        B2["移动深层小子树 → 还行"]
        B1 --> B3["延迟分布**长尾、方差极大**"]
        B2 --> B3
        B3 --> B4["工程上没法做容量规划"]
    end

    subgraph Good["TrieHI"]
        direction TB
        G1["O(t) 重链接 + 祖先聚合更新"]
        G2["与子树规模**解耦**"]
        G1 --> G3["延迟低且**稳定**"]
        G2 --> G3
    end
```

论文的措辞是"as the subtree grows, these updates become increasingly expensive and **produce high latency variance**"。

**这才是生产环境里真正致命的**：不是平均慢，而是不可预测。你没法给"整理一下目录"这种操作设超时。

<a id="s8-4"></a>
### 8.4 存储与构建开销

论文 Table V（注意：**WIKI-Dir 和 ARXIV-Dir 的索引大小列不要看反**）：

| | WIKI-Dir 构建(s) PG | WIKI-Dir 大小(MB) PG | ARXIV-Dir 构建(s) PG | ARXIV-Dir 大小(MB) PG |
|---|---|---|---|---|
| 基线（纯向量） | 1491.27 | 7,925 | 720.13 | 11,227 |
| PE-Online | 1502.49 | 8,143 | 729.07 | 11,239 |
| PE-Offline | 1515.25 | 8,213 | 733.62 | 11,241 |
| **TrieHI** | 1502.21 | **8,326** | 729.60 | **11,519** |

两个结论：

1. **构建时间几乎没变**：相对基线增加 **< 1.7%**。说明目录语义层的引入不会拖慢建索引。
2. **TrieHI 存储最大**：WIKI-Dir +401 MB（+5.1%），ARXIV-Dir +292 MB（+2.6%）。

论文对此的态度很坦率：**"这些结果没有指出一个普遍占优的表示"**——TrieHI 是用额外元数据空间换"可复用的目录范围 + 树局部维护"。

> **工程视角**：5% 的索引体积换掉"P99.9 = 44 分钟"，这个交易在任何生产系统里都是划算的。

<a id="s8-5"></a>
### 8.5 为什么 PG 和 IVF 曲线不一样

这是实验里一个容易被忽略但很有价值的观察。

两个现象：

**现象一：查询路径越深，检索质量越好。**

论文原话："retrieval quality generally improves as the query path becomes more specific"。这验证了"**目录范围本身就是有用的检索上下文**"——你越明确告诉系统"我要看哪个范围"，它越准。

**现象二：PE-Offline / TrieHI 在 PG 上"越深越慢"，在 IVF 上却"基本平坦"。**

```mermaid
flowchart TB
    subgraph PG["PG（邻近图索引）"]
        direction TB
        P1["深目录约束 → 候选掩码很稀疏"]
        P1 --> P2["图里有效节点密度下降<br/>连通性被削弱"]
        P2 --> P3["为了凑够 k 个有效结果<br/>需要遍历更多节点"]
        P3 --> P4["延迟随深度**上升**"]
    end

    subgraph IVF["IVF（倒排分区索引）"]
        direction TB
        I1["代价由**分区探测**主导"]
        I1 --> I2["目录范围解析只加一点点"]
        I2 --> I3["延迟曲线**平坦**"]
    end
```

**这个观察的实践意义很大**：

- 目录过滤**不是**对 ANN 免费的。在**图索引**上，稀疏候选掩码会破坏图连通性，导致"过滤得越狠，找得越慢"——这是过滤向量检索的经典难题；
- 在**分区索引**上，过滤只是缩小要探测的分区范围，代价可控。

所以论文第 ④ 条设计要求（ANN 无关性）不只是"架构优雅"，它还让你能**根据过滤特征选 ANN 类型**。OpenViking 里同时支持 dense+sparse 混合检索和多种后端适配器（`vectordb_adapters/`），正是这个思路的工程延续。

---

<a id="s9"></a>
## 9. 端到端：在真实 Agent 场景里值多少

这一节回答 RQ4：**把 TrieHI 装进 OpenViking 之后，真实负载上到底好多少。**

### 9.1 用户记忆问答（LOCOMO）

| 集成方式 | 准确率 | 平均查询时间 | 总输入 Token |
|---|---|---|---|
| OpenClaw 原生记忆 | 24.20% | 95.14 s | 392,559,404 |
| **OpenClaw + OpenViking** | **82.08%** | **38.8 s** | **37,423,456** |
| Hermes 原生记忆 | 33.38% | 82.4 s | 79,228,398 |
| **Hermes + OpenViking** | **82.86%** | **27.9 s** | 52,026,755 |
| Claude Code auto-memory | 57.21% | 49.1 s | 353,306,422 |
| **Claude Code + OpenViking** | **80.32%** | **20.4 s** | 129,968,899 |

三个维度同时改善：

- 准确率 **24% → 82%**（3.4 倍）；
- 查询时间 **95s → 39s**（2.5 倍）；
- 输入 token **3.9 亿 → 3742 万**（**减少 90%**）。

TrieHI 在这里的角色是：**查询先用 DSQ 解析出"这个用户/这个会话"的范围，向量排序只在该范围内做。** 配合 L0/L1/L2 分层，就不再需要把大段对话历史反复灌进 prompt。

### 9.2 多跳知识库问答（HotpotQA）

| 方法 | 准确率 | Tokens/题 | 延迟/题 |
|---|---|---|---|
| Naive RAG | 62.50% | 1,290 | 0.11 s |
| HippoRAG 2 | 61.00% | 726 | 20 s |
| LightRAG | 89.00% | 28,443 | 75 s |
| OpenViking (top-5) | 72.75% | 3,154 | 0.22 s |
| **OpenViking (top-20)** | **91.00%** | 12,533 | **0.23 s** |

对比 LightRAG：**准确率更高（91% vs 89%）、token 少 56%、延迟低 326 倍**（0.23s vs 75s）。

论文解释为什么 top-5 → top-20 能涨 18 个点：

> "TrieHI 在向量排序**之前**就解析出一个连贯的目录范围，所以扩大 top-k 预算主要是增加**范围内**的相关证据，而不是全库范围的无关段落。"

这就是 DSQ 的**覆盖效应**：范围一旦正确，加大召回量是在"对的地方捞更多"，而不是"往池子里多撒网"。

> **对比**：Naive RAG 的 token 消耗看起来最低（1,290），但准确率只有 62.5%——它省的是"该看的没看"。LightRAG 准确率高但 token 爆到 28,443、延迟 75 秒，因为图构建和图遍历都重。


[↑ 返回目录](#toc)

---

<a id="s10"></a>
## 10. OpenViking 是什么

<a id="s10-1"></a>
### 10.1 一句话与一棵树

> **OpenViking 是一个面向 AI Agent 的上下文数据库**——"一个文件系统，装下 Agent 知道的一切"。

它把三类上下文统一组织在 `viking://` 虚拟文件系统下：

- **resources**：知识（文档、代码、网页）；
- **memories**：记忆（用户画像、偏好、事件）；
- **skills**：技能（怎么做事的程序性知识）。

Agent 可以像操作文件一样操作它：`ls`、`tree`、`read`、`write`、`grep`。**每个目录都带生成的摘要**，所以 Agent 可以"先扫摘要，再决定读什么"。

```
viking://
├── resources/                     # 知识
│   └── my_project/
│       ├── docs/
│       │   ├── api/
│       │   └── tutorials/
│       └── src/
└── user/
    └── {user_id}/
        ├── memories/              # 记忆
        │   └── preferences/
        │       ├── writing_style
        │       └── coding_habits
        ├── skills/                # 技能
        │   ├── search_code
        │   └── analyze_data
        └── peers/
            └── web-visitor-alice/
```

三层加载粒度：

| 层 | 文件 | 内容 | 用途 |
|---|---|---|---|
| **L0** | `.abstract.md` | 一句话摘要 | 快速判断"相关吗" |
| **L1** | `.overview.md` | 核心信息与使用场景 | 规划"要读哪些" |
| **L2** | 原文 | 完整内容 | 真正生成答案 |

<a id="s10-2"></a>
### 10.2 架构总览

```mermaid
flowchart TB
    subgraph Client["客户端"]
        CLI["ov CLI"]
        SDK["Python / TS SDK"]
        MCP["MCP / Agent 插件"]
    end

    subgraph Server["OpenViking Server"]
        HTTP["HTTP Server (:1933)"]
        subgraph SVC["Service 层"]
            FSS["FSService<br/>ls / mkdir / rm / mv / tree / read / grep / glob"]
            SS["SearchService<br/>search / find / find_skills"]
            SES["SessionService<br/>commit / 归档 / 记忆抽取"]
            RES["ResourceService<br/>add_resource / add_skill"]
        end
        subgraph RET["Retrieve 层"]
            IA["IntentAnalyzer<br/>会话上下文 → 0~5 个类型化查询"]
            HR["HierarchicalRetriever<br/>全局向量召回 + 可选 Rerank"]
            CA["ContextAssembler<br/>L0/L1/L2 分层预算装配"]
        end
        subgraph VFS["VikingFS 虚拟文件系统（viking://）"]
            OPS["_ops<br/>mkdir / mv / cp / rm / tree<br/>（pathlock 事务锁）"]
            SEM["_semantic<br/>find / search / abstract / overview"]
        end
    end

    subgraph Store["双层存储"]
        RAGFS["RAGFS<br/>L0/L1/L2 全文、多媒体"]
        subgraph VI["Vector Index（VikingVectorIndex）"]
            COLL["Collection 层<br/>三表存储 C表 / D表 / T表"]
            subgraph ENGINE["C++ Engine（abi3 绑定）"]
                ANN["ANN 执行器<br/>dense + sparse 混合检索"]
                BM["Bitmap 标量过滤<br/>Roaring Bitmap"]
                DIR["DirIndex（TrieHI）<br/>src/index/detail/scalar/<br/>bitmap_holder/dir_index.*"]
            end
        end
    end

    CLI & SDK & MCP --> HTTP --> SVC
    SS --> IA --> HR
    HR --> CA
    FSS & SES & RES --> VFS
    HR --> VI
    VFS --> RAGFS
    VFS --> COLL
    COLL --> ANN & BM
    BM --> DIR
```

<a id="s10-3"></a>
### 10.3 论文 Table III 的三项能力

论文明确列出 TrieHI 在 OpenViking 里支撑的三件事：

| OpenViking 能力 | TrieHI 承担的角色 |
|---|---|
| **文件系统式组织** | `viking://` URI 的每个路径段 → 目录树节点；命名空间变更 → DSM |
| **分层上下文加载** | L0/L1/L2 挂在**同一目录范围**下；递归 DSQ 选出"摘要或全文"条目 |
| **目录递归检索** | 递归 DSQ 先解析出目录范围与后代候选，再由向量排序 |

第二项特别值得注意：**三层条目共享同一个目录范围**。这意味着"范围解析"只需做**一次**，层级只是 `level` 字段的过滤。这是 token 能省 90% 的机制之一。

---

<a id="s11"></a>
## 11. TrieHI 在代码里的样子

<a id="s11-1"></a>
### 11.1 C++ 结构逐个看

开源版实现在 `src/index/detail/scalar/bitmap_holder/dir_index.h`：

```cpp
struct TrieNode {
  std::string path_segment_;                    // 本层目录名，如 "Policies"
  TrieNode* parent_ = nullptr;                  // 父指针 ← MOVE 便宜的关键
  std::unordered_map<std::string,
      std::unique_ptr<TrieNode>> children_;     // 子名 → 子节点
  // 非拥有指针，指向 BitmapGroupBase::bitmap_group_ 里的 Bitmap
  const Bitmap* leaf_bitmap_ = nullptr;         // ← 注意：绑在叶节点
  bool is_leaf_ = false;
};

class DirIndex {
 public:
  // 沿路径建节点，并把 bitmap 绑定到终止节点
  void add_key(const std::string& key, const Bitmap* bitmap);

  // 从 path_prefix 起，收集深度受限于 depth 的所有叶 bitmap
  void get_merged_bitmaps(const std::string& path_prefix, int depth,
                          std::vector<const Bitmap*>& bitmaps) const;

  // 随索引一起持久化
  virtual void serialize_to_stream(std::ofstream& output);
  virtual void parse_from_stream(std::ifstream& input);

 private:
  std::unique_ptr<TrieNode> root_ = std::make_unique<TrieNode>("", nullptr);
  // 规范化后等价的不同拼写可能落到同一个 trie 叶：额外 bitmap 放在节点外，
  // 让常规"一叶一位图"的场景不付 per-node vector 的额外开销
  std::unordered_map<const TrieNode*, std::vector<const Bitmap*>>
      leaf_bitmap_collisions_;
  // ...find_node / split_path / collect_bitmaps_recursive ...
};
```

有两个设计细节值得注意：

1. **`leaf_bitmap_` 是"非拥有指针"**，指向 `BitmapGroupBase::bitmap_group_` 里的对象。注释解释了安全性来源：

   > "Bitmap objects are updated in place and remain stable during every live directory-index access under **IndexManager's reader/writer lock**."

   也就是说：**位图对象原地更新、地址稳定**，靠读写锁保护。这是一个典型的"用所有权约定换零拷贝"的工程选择。

2. **`leaf_bitmap_collisions_`**：同一个 trie 叶可能对应多个"规范化后等价但拼写不同"的路径键。为了不让**常规情况**（一叶一位图）多付一个 `vector` 的每节点开销，把冲突的额外位图放在节点外的哈希表里。这是很克制的内存优化。

<a id="s11-2"></a>
### 11.2 与论文原型的关键差异（重点）

这是整篇文章最值得注意的一处——**开源实现和论文原型的物理设计不一样**。

```mermaid
flowchart TB
    subgraph Paper["论文 TrieHI：每节点聚合"]
        direction TB
        P1["每个 TrieNode 维护 Inc(v)<br/>= 本节点 + 所有后代的位图"]
        P1 --> P2["写入：O(t) 次祖先位图更新"]
        P2 --> P3["查询：走到节点，**读一次**位图<br/>O(t) + 1"]
        P3 --> P4["写入有祖先放大<br/>读取极快"]
    end

    subgraph OSS["开源 DirIndex：叶节点绑定位图"]
        direction TB
        O1["只有叶子（精确路径键）绑 Bitmap<br/>中间节点只做导航"]
        O1 --> O2["写入：建 O(t) 个节点 + 绑 1 个位图<br/>**零祖先放大**"]
        O2 --> O3["查询：find_node 后<br/>collect_bitmaps_recursive 遍历子树<br/>收集叶位图 → FastUnion"]
        O3 --> O4["读取要做子树遍历+合并<br/>但写入极轻"]
    end

    Paper -.->|"取舍"| OSS
```

对照代码：

```cpp
void DirIndex::get_merged_bitmaps(
    const std::string& path_prefix, int depth,
    std::vector<const Bitmap*>& bitmaps) const {
  TrieNode* start_node = find_node(path_prefix);   // O(t) 路径遍历
  if (!start_node) return;
  collect_bitmaps_recursive(start_node, 0, depth, bitmaps);  // 子树遍历收集
}

void DirIndex::collect_bitmaps_recursive(
    const TrieNode* node, int current_depth, int max_depth,
    std::vector<const Bitmap*>& bitmaps) const {
  if (node->is_leaf_) {
    if (node->leaf_bitmap_) bitmaps.push_back(node->leaf_bitmap_);
    auto it = leaf_bitmap_collisions_.find(node);
    if (it != leaf_bitmap_collisions_.end())
      bitmaps.insert(bitmaps.end(), it->second.begin(), it->second.end());
  }
  // max_depth == -1 表示不限深度（全递归）
  if (max_depth != -1 && current_depth >= max_depth) return;
  for (const auto& child : node->children_)
    collect_bitmaps_recursive(child.second.get(), current_depth + 1, max_depth, bitmaps);
}
```

最后由调用方合并：

```cpp
// src/index/detail/scalar/bitmap_holder/bitmap_field_group.cpp
BitmapPtr FieldBitmapGroupSet::make_path_field_copy(
    const std::string& field, const std::vector<std::string>& keys, int depth) {
  // ...
  std::vector<const Bitmap*> bitmaps_to_union;
  for (const auto& path_prefix : keys)
    dip->get_merged_bitmaps(path_prefix, depth, bitmaps_to_union);

  auto final_bitmap = std::make_shared<Bitmap>();
  if (!bitmaps_to_union.empty()) final_bitmap->FastUnion(bitmaps_to_union);
  return final_bitmap;
}
```

**为什么开源版可以这么改？** 因为它还是保留了论文的核心论点：

- 目录结构仍然是**原生前缀树**，不是标量路径键的扁平枚举；
- 子树定位、深度受限遍历、序列化**都是树局部操作**；
- MOVE 仍然只需要操作节点指针（树一旦建立，拓扑维护与论文同阶）。

它换到的是两个实打实的工程收益（见下节）。**代价**是：递归查询从"读一次位图"变成"遍历子树 + 合并位图"——所以在**极宽的浅层目录**上，开源版会比论文原型慢一些；但在大多数真实目录树上，子树内的叶子数量有限，`FastUnion` 是高度优化的位图运算，实际影响小。

> **这是一次很典型的工程折中**：论文追求"读取最优"，开源版追求"写入零放大 + 深度语义原生化"。两者都合理，取决于你是读多写少还是读写混合。

<a id="s11-3"></a>
### 11.3 depth 参数：开源版的"意外收获"

论文的 DSQ 只有两个基础原语（递归 / 非递归）。开源版通过 `depth` 参数把这件事**连续化**了：

| `depth` | 语义 | 对应 |
|---|---|---|
| `-1` | 不限深度，整个子树 | 递归 DSQ |
| `0` | 只算这一层，精确匹配 | 非递归 DSQ |
| `1` | 目标节点 + 直接子级 | "只看下一层"（论文没有，但很常用） |
| `N` | 向下 N 层 | 受限下钻 |

这个参数一路从 Python API 传到 C++ 引擎：

```
PathScope(field="uri", path="viking://...", depth=-1)
    ↓  base.py 翻译
{"op": "must", "field": "uri", "conds": [path], "para": "-d=-1"}
    ↓  filter_ops.cpp 解析
MustOp::load_json_doc → depth_ = parse_dir_semantic_para(json_doc)
    ↓
make_path_field_copy(field, keys, depth) → DirIndex::get_merged_bitmaps(prefix, depth, ...)
```

**这个设计的价值**：`depth` 让"范围"变成一个连续可调的量，而不只是"递归/非递归"二选一。实践中最常见的"只看一层子目录"在论文模型里需要额外组合，在开源版里就是一个参数。

---

<a id="s12"></a>
## 12. 一次递归查询的完整链路

<a id="s12-1"></a>
### 12.1 从 Python 到 C++ 的七层

发起这样一次调用：

```python
result = await client.find(
    query="我的写作风格偏好",
    target_uri="viking://user/alice/memories",
)
```

它要穿过这些层：

```mermaid
flowchart TB
    L1["① Agent / SDK<br/>find(query, target_uri)"] --> L2
    L2["② FSService / SearchService<br/>参数校验、resolve_retrieval_targets"] --> L3
    L3["③ VikingFS._semantic<br/>authorize_read + 拼 TypedQuery"] --> L4
    L4["④ HierarchicalRetriever<br/>embed 出 dense/sparse 向量"] --> L5
    L5["⑤ VikingVectorIndexBackend<br/>build_scope_filter 组装 FilterExpr"] --> L6
    L6["⑥ Adapter（base.py）<br/>FilterExpr → 引擎 DSL 字符串"] --> L7
    L7["⑦ C++ Engine<br/>MustOp → DirIndex → 候选位图 → ANN 排序"]
```

每一层的职责很清晰：

| 层 | 做什么 | 关键代码 |
|---|---|---|
| ① | 用户入口 | SDK / MCP / CLI |
| ② | 确定"允许搜哪些目录"（含 ACL） | `resolve_retrieval_targets`、`authorize_read` |
| ③ | 组装检索查询对象 | `TypedQuery(... target_directories=...)` |
| ④ | 查询向量化 + 召回 + 可选 Rerank | `embed_compat`、`search_in_tenant` |
| ⑤ | 把"目录范围 + 类型 + level"合成过滤表达式 | `build_scope_filter` |
| ⑥ | 翻译成引擎能吃的 DSL | `vectordb_adapters/base.py` |
| ⑦ | 目录解析 + 位图运算 + 向量排序 | `filter_ops.cpp`、`dir_index.cpp` |

<a id="s12-2"></a>
### 12.2 时序图

```mermaid
sequenceDiagram
    autonumber
    participant A as Agent / SDK
    participant S as SearchService
    participant V as VikingFS._semantic
    participant H as HierarchicalRetriever
    participant B as Adapter(base.py)
    participant C as C++ Engine
    participant T as DirIndex(TrieHI)

    A->>S: find(query, target_uri="viking://user/alice/memories")
    S->>V: find(...)
    V->>V: resolve_retrieval_targets + authorize_read<br/>（PathScope 限定可见根）
    V->>H: retrieve(TypedQuery, scope_dsl, level)
    H->>H: embed_compat(query) → dense + sparse 向量

    H->>B: search_in_tenant(target_directories=[...], level=[...])
    B->>B: build_scope_filter:<br/>And(Eq(context_type), Or(PathScope(uri, dir, depth=-1)), In(level))
    B->>C: DSL {"op":"must","field":"uri","conds":[path],"para":"-d=-1"}

    C->>C: MustOp::load_json_doc → 解析出 depth_ = -1
    C->>T: is_path_field_name("uri") → make_path_field_copy
    T->>T: find_node(path)：O(t) 沿路径遍历
    T->>T: collect_bitmaps_recursive(depth=-1)：收集子树叶位图
    T-->>C: FastUnion → 候选 Roaring Bitmap

    C->>C: ANN 在候选掩码内排序（dense + sparse）
    C-->>H: top-k × 2 候选
    H->>H: 可选 Rerank（THINKING 模式；候选放大 2 倍）
    H-->>V: QueryResult（按 memory / resource / skill 分组）
    V-->>A: FindResult
```

几个值得注意的点：

- **`level` 与 `PathScope` 是并行的两个过滤维度**：一个管"在哪个目录范围"，一个管"要摘要还是全文"；
- **候选放大 2 倍**（`RERANK_CANDIDATE_MULTIPLIER = 2`）是因为 Rerank 后要重新排序，需要更多候选；
- **DSQ 与 ANN 完全解耦**：C++ 引擎先用位图算出候选集，再让 ANN 在里面排序——论文第 ④ 条要求在这里落地。

<a id="s12-3"></a>
### 12.3 代码地图

| 层 | 文件 | 作用 |
|---|---|---|
| 表达式 AST | `openviking/storage/expr.py` | `PathScope(field, path, depth)` — DSQ 的表达式形态 |
| 范围组装 | `openviking/storage/scope_filter.py` | `build_scope_filter`：context_type + 多目录 `Or(PathScope)` + level |
| DSL 翻译 | `openviking/storage/vectordb_adapters/base.py` | `PathScope → {"op":"must", ..., "para":"-d=N"}` |
| 过滤算子 | `src/index/detail/scalar/filter/filter_ops.cpp` | `MustOp` 走 `make_path_field_copy`；`MustNotOp` 走 `make_path_field_exclude_copy`（全集减子树 = **排除查询**） |
| 位图组 | `src/index/detail/scalar/bitmap_holder/bitmap_field_group.{h,cpp}` | `uri` 声明为 path 类型时创建 `DirIndex`；写入时 `normalize_path_key` + `add_key` |
| 目录树 | `src/index/detail/scalar/bitmap_holder/dir_index.{h,cpp}` | TrieNode / 子树位图收集 / 序列化 |
| 集合表示 | `src/index/detail/scalar/bitmap_holder/bitmap.h` | `croaring/roaring.hh` — 与论文实现细节一致 |
| 检索器 | `openviking/retrieve/hierarchical_retriever.py` | 全局召回 + Rerank；`LEVEL_URI_SUFFIX = {0: ".abstract.md", 1: ".overview.md"}` |
| Schema | `openviking/storage/collection_schemas.py` | `{"FieldName": "uri", "FieldType": "path"}` 触发目录索引 |

**一个容易忽略的细节**：`MustNotOp` 走 `make_path_field_exclude_copy`，实现是"全集减去子树位图"：

```cpp
BitmapPtr FieldBitmapGroupSet::make_path_field_exclude_copy(
    const std::string& field, const std::vector<std::string>& keys, int depth) {
  BitmapPtr pres = make_full_temp();
  pres->Exclude(make_path_field_copy(field, keys, depth).get());
  return pres;
}
```

这正是论文说的"**排除查询可由减去某分支的递归范围表示**"——一个 `MustNot` + `PathScope` 就够了，不需要专门的原语。

---

<a id="s13"></a>
## 13. DSM 在 OpenViking 里怎么落地

论文里 MOVE/MERGE 是 TrieHI 的树局部操作。开源 OpenViking 在 **VikingFS 层**实现（`openviking/storage/viking_fs/_ops.py` 的 `mv`），策略不同但动机一致。

```mermaid
flowchart TB
    A["mv(old_uri, new_uri)"] --> B{"ACL 检查<br/>源/目标都要 MANAGE + WRITE"}
    B --> C{"子树重叠检查<br/>new 不能是 old 的后代或祖先"}
    C --> D["获取 pathlock 租约<br/>（跨进程分布式锁）"]
    D --> E["cp：逐文件复制内容 + 向量记录"]
    E --> F{"向量库更新失败?"}
    F -->|是| G["清理副本<br/>源保持完整"]
    F -->|否| H["rm：删除源"]
    H --> I["释放租约"]
```

几个设计选择值得注意：

1. **`mv` = cp + rm**，而不是原地重链接。文档注释说明了理由：

   > "Implemented as cp + rm to avoid lock files being carried by FS mv. On VectorDB update failure the copy is cleaned up so the source stays intact."

   即：**用"复制 + 删除"换取"失败可回滚"**。代价是 O(文件数) 而不是 O(1)，但保证了崩溃安全。

2. **pathlock 租约**：`pathlock_transfer.py` / `pathlock_recovery.py` 处理跨进程/跨 worker 的锁转移与恢复，支持嵌套传输（`lease_ref`）。

3. **目录删除按层递归**：用 `PathScope(uri, parent, depth=1)` 取直接子级，对 L0/L1 目录节点递归下钻：

   ```python
   async def _remove_descendants(self, parent_uri: str) -> int:
       children = await self.filter(
           PathScope("uri", parent_uri, depth=1),   # ← 只取一层
           limit=100000, output_fields=LOOKUP_OUTPUT_FIELDS,
       )
       for child in children:
           level = child.get("level", 2)
           if level in [0, 1] and child_uri:
               total_deleted += await self._remove_descendants(parent_uri=child_uri)
   ```

   这里 `depth=1` 就是"只看直接子级"——**正好是论文没有、但开源版 `depth` 参数带来的能力**（见 §11.3）。

**为什么这不违背论文的论点？** 因为**目录树基底仍然是原生的**。开源版在 `mv` 上选择了"内容层用 cp+rm 保崩溃安全"（这是文件系统语义的要求），但**向量索引侧的目录拓扑**仍由 `DirIndex` 的树结构承载。记忆的生命周期（创建、巩固、归档、挂接到项目/技能）就是论文说的"频繁命名空间维护"负载——**这正是选择树形基底的动机**。

---

<a id="s14"></a>
## 14. L0/L1/L2：目录范围 + 分层摘要

```mermaid
flowchart LR
    Q["Agent 查询"] --> D["目录范围解析<br/>DirIndex 递归 DSQ"]
    D --> L0["L0 .abstract.md<br/>一句话摘要<br/>→ 快速判相关性"]
    L0 -->|需要更多证据| L1["L1 .overview.md<br/>结构与要点<br/>→ 规划要读什么"]
    L1 -->|确认相关| L2["L2 原文<br/>完整内容<br/>→ 生成答案"]

    subgraph BUD["ContextAssembler 预算装配"]
        direction TB
        B1["budget / tiers<br/>按 token 预算<br/>决定升级还是降级"]
    end
    L0 & L1 & L2 --> BUD
```

机制上有两个关键点：

1. **范围解析只做一次**。三层条目挂在**同一个目录范围**下，所以 `PathScope` 算一次位图就能覆盖所有层级；层级只是 `In("level", [0,1,2])` 这个额外过滤条件。

2. **装配阶段按预算动态升降**。`context_assembler/budget.py` 里能看到逻辑：如果某个候选的 abstract 太长超预算，会尝试升级到 overview 或降级到裸 URI；如果是"abstract 就是全文"的特殊类型，会插入一次 overview 尝试。

这带来一个反直觉的收益：**L0/L1 让"范围很大但 token 很少"成为可能**。你可以递归搜一整个子系统目录，只读 20 个摘要（每个一句话），判断完再精确下钻——而不是把 200 篇文档塞进 prompt。

这就是 LOCOMO 上 token 从 3.9 亿降到 3742 万的主要机制之一。


[↑ 返回目录](#toc)

---

<a id="s15"></a>
## 15. 五条可迁移的经验

这一节是"如果我要在自己的系统里用这些思想，该记住什么"。

### ① 层级范围是**拓扑谓词**，不是标量谓词

`path IN [...]` 式的应用层展开在"浅目录 + 大子树"场景下会产生**秒级到分钟级**的解析延迟（PE-Online P99.9 = 2654 秒）。这不是调优能解决的，必须把拓扑下沉为原语。

**自检问题**：你的系统里有没有"应用层先查目录服务、再拼长 OR 条件"这类代码？如果有，它的延迟分布是什么样的（看 P99，不是看均值）？

### ② 节点身份 > 字符串前缀

`O(m_u) → O(t)` 的降阶来源只有一个：**子树从"一批共享前缀的字符串"变成"一个有身份的节点"**。

这个洞察可以迁移到任何"层级结构 + 频繁变更"的场景：组织架构、标签树、菜单、权限域、K8s 资源树。

**自检问题**：你的层级实体有稳定 ID 吗？还是永远靠路径字符串指代？

### ③ 范围解析层与排序层要解耦

论文把架构切成"DSQ 算资格 + ANN 算顺序"，带来三个好处：可换 ANN、可叠加混合检索/Rerank、可为不同过滤特征选不同索引。

但要注意 §8.5 的警示：**过滤和图索引会互相伤害**（稀疏掩码削弱连通性）。所以"解耦"不等于"免费"，还要看过滤选择性与索引类型的匹配。

### ④ 关注方差，不只是均值

MOVE/MERGE 的实验最有价值的信息是**长尾方差**。生产系统里"操作有时 10ms、有时 10 分钟"比"恒定 100ms"难处理得多——前者没法设超时、没法做容量规划、没法给用户 SLA。

**自检问题**：你的 DDL 类操作（移动/重命名/归档）的延迟分布是双峰的吗？

### ⑤ 论文原型 ≠ 开源实现，落差本身是信息

OpenViking 的 `DirIndex` 用"叶位图 + 深度受限子树遍历合并"替代论文的"每节点 inclusive 聚合"，把**读取最优**换成了**写入零放大 + depth 原生化**。

理解这个落差比假装两者一致有价值得多：它告诉你**开源版在什么负载下会偏离论文的最优曲线**（极宽的浅层目录），也告诉你**生产系统的真实优先级是什么**（写入吞吐 + 崩溃安全 + 失败可回滚）。

---

<a id="s16"></a>
## 16. 术语速查表

| 术语 | 全称 / 含义 | 一句话解释 |
|---|---|---|
| **DSQ** | Directory-Semantic Query | 把目录约束解析成"哪些条目有资格"的读操作 |
| **DSM** | Directory-Semantic Maintenance | 改目录结构且不破坏语义的写操作 |
| **PE-Online** | Path Expansion, Online | 只存精确父路径，查询时现场展开子树 |
| **PE-Offline** | Path Expansion, Offline | 写入时物化所有祖先路径，查询时一次命中 |
| **TrieHI** | Trie-based Hierarchical Index | 把目录树本身存成索引，节点即范围 |
| **ANN** | Approximate Nearest Neighbor | 近似最近邻搜索，向量库的召回核心 |
| **PG** | Proximity Graph | 邻近图索引（如 HNSW 家族），靠图遍历找近邻 |
| **IVF** | Inverted File | 倒排分区索引，先找最近的簇再在簇内搜 |
| **posting list** | — | 倒排表：某个键 → 包含该键的条目 ID 集合 |
| **Roaring Bitmap** | — | 压缩位图结构，支持高效的并/交/差 |
| **m_q** | — | 查询子树里的目录键数量 |
| **m_u** | — | 被变更子树里的目录键数量 |
| **t** | — | 路径深度 |
| **c** | — | 直接子目录/子节点数量（fan-out） |
| **r** | — | MERGE 中递归调和的源节点数 |
| **L0/L1/L2** | — | OpenViking 的三层加载粒度：摘要 / 概览 / 全文 |
| **pathlock** | — | OpenViking 的路径级分布式锁租约 |

---

<a id="s17"></a>
## 17. 常见疑问 FAQ

**Q1：既然 TrieHI 存储最大，为什么不干脆用 PE-Online 省空间？**

因为省下的空间（WIKI-Dir 上 183 MB，约 2.3%）换来的是"递归查询 P99.9 从 44 分钟变成 4 毫秒"。在任何有交互延迟要求的系统里，这个交易都不成立。

**Q2：为什么不能"混合"——热目录用离线物化，冷目录用在线展开？**

理论上可以，但那是在用**缓存策略**掩盖**架构缺陷**：你要额外维护"哪些目录热"的判定、预热逻辑、淘汰逻辑，而且冷目录一旦变热就要付出一次巨大的展开成本（正是那个 365 ms）。论文的立场是：**问题不在缓存策略，在于没有原语。**

**Q3：TrieHI 在非递归查询上变慢了 33 倍，会不会成为新的瓶颈？**

不会成为瓶颈，但要知道边界：1 ms 的集合差**相对于端到端向量搜索（几十到几百毫秒）很小**。真正需要担心的是"大量小查询"场景——如果你的负载是每秒上万次非递归查询、每次只要 top-3，那 1 ms 就成了主导。这时应该看 `c`（直接子节点数）：`c` 越大，集合差越贵。

**Q4：这个思路能用在文件系统之外吗？**

能。"层级结构 + 频繁变更 + 需要按子树检索"是通用模式：组织架构、权限域、商品类目、菜单树、K8s 资源树、代码符号树。关键条件有三条——① 层级是主要检索范围；② 子树经常整体搬迁；③ 查询要覆盖整个子树。三条都满足时，把树存成索引就比存路径字符串划算。

**Q5：OpenViking 的 `DirIndex` 没有每节点聚合，那"宽而浅"的目录会不会退化成 PE-Online？**

会退化，但退化程度不同。PE-Online 是**枚举路径键 + 逐键 hash 查找 posting list**（m_q 次哈希 + m_q 次位图并集）；开源 DirIndex 是**遍历 trie 子树 + 收集叶指针 + 一次 FastUnion**（无哈希查找，指针局部性好，位图合并是批量的）。所以在同样宽的子树上，后者仍然显著快于前者——但确实不如论文原型的"读一次位图"。

**Q6：论文说的"排除查询"在代码里怎么表达？**

`MustNotOp` + `PathScope`。实现是"全集位图减去子树位图"：

```
排除(/archive/) = 全集合 \ make_path_field_copy(uri, "/archive/", depth=-1)
```

正好对应论文 §II-C 的"排除查询可由减去某分支的递归范围表示"。

**Q7：`depth` 参数的 `0`、`-1` 为什么这么设计？**

`-1` 表示"不限深度"是常见约定（负数 = 无限制）；`0` 表示"只算当前层"是因为深度计数从 0 开始（当前节点 = 第 0 层）。这个约定把"递归/非递归"统一成一个连续量，`depth=1` 就成了论文模型里需要组合才能表达的"只看下一层"。

---

<a id="s18"></a>
## 18. 参考

**论文与数据**

- 论文：*Directory-Aware Query and Maintenance in Vector Databases*，arXiv:2606.16903
- 数据集（WIKI-Dir / ARXIV-Dir）：https://github.com/KurtPatrickHere/dir-vector-dataset

**OpenViking**

- 仓库：https://github.com/volcengine/OpenViking
- 架构文档：`docs/en/concepts/01-architecture.md`
- 存储文档：`docs/en/concepts/05-storage.md`
- 检索文档：`docs/en/concepts/07-retrieval.md`
- 基准测试：`OpenViking-main/benchmark/`

**关键源码**

| 路径 | 内容 |
|---|---|
| `src/index/detail/scalar/bitmap_holder/dir_index.{h,cpp}` | TrieHI 的 C++ 实现（TrieNode / 子树收集 / 序列化） |
| `src/index/detail/scalar/bitmap_holder/bitmap_field_group.{h,cpp}` | path 字段的位图组、`make_path_field_copy` / `make_path_field_exclude_copy` |
| `src/index/detail/scalar/bitmap_holder/bitmap.h` | Roaring Bitmap 封装 |
| `src/index/detail/scalar/filter/filter_ops.cpp` | `MustOp` / `MustNotOp` 的目录过滤分支 |
| `openviking/storage/expr.py` | `PathScope` 过滤表达式 AST |
| `openviking/storage/scope_filter.py` | `build_scope_filter` 范围组装 |
| `openviking/storage/vectordb_adapters/base.py` | `PathScope → engin DSL (para: -d=N)` |
| `openviking/storage/collection_schemas.py` | `FieldType: "path"` 声明 |
| `openviking/retrieve/hierarchical_retriever.py` | 全局召回 + Rerank |
| `openviking/retrieve/context_assembler/` | L0/L1/L2 预算装配 |
| `openviking/storage/viking_fs/_ops.py` | `mv` / `_remove_descendants`（DSM 落地） |
| `openviking/storage/pathlock_{transfer,recovery}.py` | 路径锁租约转移与恢复 |

[↑ 返回目录](#toc)
