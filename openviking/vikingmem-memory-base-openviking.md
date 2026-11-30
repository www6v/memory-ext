# VikingMem：给有状态的 LLM 应用造一个"内存基"——论文精读与 OpenViking 源码对照

> **论文**：*VikingMem: A Memory Base Management System for Stateful LLM-based Applications*
> Jiajie Fu†, Junwen Chen†, Mengzhao Wang, Aoxiang He, Maojia Sheng, Xiangyu Ke, Yifan Zhu, Yunjun Gao
> 浙江大学 / 字节跳动（† 共同一作）· PVLDB 2026
>
> **代码**：`OpenViking-main/`（volcengine/OpenViking，AGPL-3.0）
> 论文明确说明：VikingMem 已在字节内部商业化部署，**开源的是核心能力的子集**
>
> **一句话总结**：把记忆拆成两样东西——**流水账**（Event）和**档案卡**（Entity）。流水账只追加不改写，档案卡由流水账按"算子"自动更新。这样一套引擎就能同时服务陪伴聊天、教育辅导、Agent 技能库，而且比"把历史全塞进 prompt"省 83% 存储、准确率还更高。

---

<a id="toc"></a>
## 目录

**第一部分：问题与核心思想**

- [0. 三分钟读懂](#s0)
- [1. 问题：为什么"记住"这么难](#s1)
  - [1.1 一个写作辅导老师的故事](#s1-1)
  - [1.2 四种"假记忆"](#s1-2)
  - [1.3 论文的答案：Memory Base](#s1-3)
  - [1.4 三条工业观察 → 三条设计原则](#s1-4)
  - [1.5 两个目标与量化收益](#s1-5)
- [2. 核心思想：流水账 + 档案卡](#s2)
  - [2.1 一个类比讲透 Event-Entity](#s2-1)
  - [2.2 一行 SQL 说清整个模型](#s2-2)
  - [2.3 为什么这个抽象厉害](#s2-3)
  - [2.4 Schema 三元组](#s2-4)
  - [2.5 AggregateExpression 到底是什么](#s2-5)

**第二部分：三大模块**

- [3. 系统全景](#s3)
  - [3.1 架构图](#s3-1)
  - [3.2 什么时候触发提取](#s3-2)
- [4. 提取：怎么把废话变成记忆](#s4)
  - [4.1 单遍 vs 多遍：省 (k−1) 倍](#s4-1)
  - [4.2 前缀缓存：让固定部分白嫖](#s4-2)
  - [4.3 IMSM：话题交错怎么办](#s4-3)
  - [4.4 EUA：不用 LLM 也能更新档案卡](#s4-4)
- [5. 管理：记忆的生命周期](#s5)
  - [5.1 状态机](#s5-1)
  - [5.2 算子库：统计类与 LLM 类](#s5-2)
  - [5.3 TIME_COMPRESS：像人一样遗忘](#s5-3)
  - [5.4 关键词图：解决"你还记得我昵称吗"](#s5-4)
- [6. 检索：怎么把记忆找回来](#s6)
  - [6.1 两路召回 + 配额](#s6-1)
  - [6.2 三合一打分](#s6-2)
  - [6.3 为什么不用 cross-encoder](#s6-3)

**第三部分：OpenViking 源码对照**

- [7. OpenViking 是什么](#s7)
- [8. 论文概念落到代码哪一行](#s8)
  - [8.1 总览映射表](#s8-1)
  - [8.2 架构分层](#s8-2)
- [9. YAML 就是算子声明](#s9)
  - [9.1 profile.yaml：一个字段就是一个算子](#s9-1)
  - [9.2 四种 merge_op 与论文算子的对应](#s9-2)
- [10. EUA 的代码实现](#s10)
  - [10.1 编辑距离近似定位](#s10-1)
  - [10.2 补丁结构与纠错](#s10-2)
- [11. 单遍提取：判别联合](#s11)
- [12. IMSM：ranges 字段](#s12)
- [13. 检索：配额与时间衰减](#s13)
- [14. 时序压缩：没有 TIME_COMPRESS 怎么办](#s14)
- [15. 哪些能力没开源](#s15)

**第四部分：实验与结论**

- [16. 实验数字解读](#s16)
  - [16.1 端到端效果](#s16-1)
  - [16.2 单遍提取与 EUA](#s16-2)
  - [16.3 存储效率](#s16-3)
  - [16.4 消融：谁最重要](#s16-4)
  - [16.5 算子使用频率：场景差异有多真](#s16-5)
- [17. 六条可迁移的经验](#s17)
- [18. 术语速查表](#s18)
- [19. 常见疑问 FAQ](#s19)
- [20. 参考](#s20)

---

<a id="s0"></a>
## 0. 三分钟读懂

如果你只有三分钟，读这一节。

**问题**：LLM 的上下文窗口是"临时记忆"——关掉就没了，而且塞得越多越贵越慢。想让它记住你三个月，就得有个**外部记忆**。今天的做法很土：把历史对话切块、存进向量库、每次搜几条塞回去。但这有三个毛病：

1. **只会堆，不会改**——你上个月说"我住北京"，这个月搬到上海，向量库里两条都在，模型可能引用旧的那条；
2. **垃圾也存**——"你好""好的""哈哈"占了 80% 的空间，真正有用的信息被稀释；
3. **换个场景就不灵**——陪伴机器人要记的是"性格和说话风格"，Agent 要记的是"哪个工具好用、什么情况会失败"，硬编码的 prompt 只能服务一种。

**论文的答案**：把记忆分成两样东西。

| | **流水账（Event）** | **档案卡（Entity）** |
|---|---|---|
| 是什么 | 一条条"某天发生了某事"的记录 | "这个人/这个工具现在什么样"的持久状态 |
| 会变吗 | **只追加，永不改写** | **持续被更新、精炼** |
| 谁更新它 | —— | 由流水账按规则自动更新 |
| 例子 | "3月5日，小李说想学 Rust" | "小李：编程初学者，偏好动手实践（截至 3-05）" |

然后，**更新规则不写在 prompt 里，写在配置里**。就像给数据库建物化视图：

```sql
-- 大意：从流水账里，按某人分组，用某个算子算出档案卡
entity := SELECT OP(事件内容) FROM 流水账
          WHERE 筛选条件  GROUP BY 分组键
```

**三个技术亮点**：

| 亮点 | 土办法 | VikingMem | 收益 |
|---|---|---|---|
| **单遍提取** | 要抽 5 种类型就调 5 次 LLM，同一份对话读 5 遍 | 把 5 种类型的 schema 编译成**一个**输出模板，1 次调用全抽完 | 成本降到 1/3.2 |
| **EUA 更新** | 把旧档案卡 + 新事件丢给 LLM，让它重写整张卡 | 让 LLM 只说"把第 2 段改成 X"，**程序自己**用编辑距离找到那句话并替换 | 时间 12.3s → 7.4s，零额外 LLM |
| **IMSM 分段** | 按消息切（话题被切成两半）或按整场切（噪声混进来） | 输出**行号区间**（如 `0-3, 15-20`），把被 B 打断的 A 拼回一条 | 准确率 +5.32 分 |

**实测效果**（LOCOMO 长对话记忆问答）：

| | 准确率 | 单次查询时间 | 总输入 token |
|---|---|---|---|
| OpenClaw 自带记忆 | 24.2% | 95 秒 | 3.9 亿 |
| **接入 VikingMem** | **82.1%** | **39 秒** | **3742 万** |

准确率 3.4 倍，token 减 90%。

---

<a id="s1"></a>
## 1. 问题：为什么"记住"这么难

<a id="s1-1"></a>
### 1.1 一个写作辅导老师的故事

论文开篇举了个特别具体的例子，值得原样复述：

> 一个个性化写作辅导老师，陪一个学生**好几个月**。它保留学生的历次草稿、跟踪反复犯的错误、主动建议针对性练习。
>
> 但长期陪跑中途，它开始**重复几周前问过的问题**，或者**推翻自己之前的纠正**。

用户的直觉反应是"这 AI 变笨了"。论文的判断完全不同：

> "这些问题**主要不是**源于 LLM 推理能力的局限。它们源于长期状态在应用层被临时地、碎片化地处理。"

也就是说：

- LLM 的上下文窗口是**短暂的、有界的**（关掉就没了）；
- 但"这个学生学得怎么样"这个**持久状态**，被摊在日志文件、浅层缓存、任务特定启发式规则里；
- 于是出现：连续性断裂、状态陈旧或自相矛盾、用户信任下降、开发者要为每个场景手写对账逻辑。

论文由此给出一个有意思的定义转向：

> 我们借鉴认知科学，把"记忆"不定义为易失的内存存储，而是**塑造未来行为的、持久的、演化的经验记录**。

这就是 **Memory Base（内存基）** 的由来——注意它刻意对标 **Data Base**。数据库解决的是"数据怎么持久、怎么演化、怎么查"，内存基要解决"记忆怎么持久、怎么演化、怎么查"。

<a id="s1-2"></a>
### 1.2 四种"假记忆"

论文点名了此前四类做法，以及它们各自为什么不够：

```mermaid
flowchart TB
    subgraph A["① 原始会话存储 / 朴素话题切分"]
        A1["把整场对话或粗切的话题块存起来"]
        A1 --> A2["存储膨胀 + 检索噪声稀释"]
    end

    subgraph B["② 动态知识图谱（Zep / Mem0-graph）"]
        B1["抽取实体关系，实时构建 KG"]
        B1 --> B2["构建延迟高<br/>十亿 token/日 的写入负载撑不住"]
    end

    subgraph C["③ 单垂直硬编码（Memobase）"]
        C1["为「对话用户画像」定制的 schema"]
        C1 --> C2["换个场景就废<br/>（Agent 要的是 SOP 不是画像）"]
    end

    subgraph D["④ 只做「事件级」记忆"]
        D1["所谓「多种记忆类型」其实只是<br/>换 prompt 或硬编码任务逻辑"]
        D1 --> D2["每个新场景 = 又一轮 prompt 工程<br/>记忆系统本身没有稳定复用接口"]
    end

    A2 & B2 & C2 & D2 --> Gap["结论：业界缺少<br/>统一、可配置的记忆基础设施"]
```

第 ④ 条是论文最尖锐的批评，值得单独强调：

> 传统架构本质上只围绕**一种**记忆（短命的事件级记忆）。它们引入的"额外记忆类型"通常不是新抽象：要么 (i) 换事件提取的 prompt，要么 (ii) 把任务逻辑硬编码进 prompt。结果每个新工作流都在 prompt 里编码自己的事件选择、摘要、更新规则。

**这解释了为什么"记忆系统"这个赛道看起来很热闹，但没有一个能当基础设施用。**

<a id="s1-3"></a>
### 1.3 论文的答案：Memory Base

一口气说了这么多问题，论文的解法其实一句话：

> **事件库是通用日志，实体库是日志上的一族物化视图。**

如果你熟悉数据库，这个类比非常精准：

| 数据库概念 | VikingMem 对应 |
|---|---|
| 只追加的日志 / WAL | Event Store |
| 物化视图（materialized view） | Entity Store |
| `GROUP BY` 分组键 | `keys`（按 user / user-assistant 对 / topic） |
| `WHERE` 过滤 | `filters`（时间窗、类型等） |
| 聚合函数 `SUM/AVG/MAX` | 算子 `SUM/COUNT/AVG/MAX/LLM_MERGE/TIME_COMPRESS` |

如果你不熟悉数据库，用**记账**来理解更直观：

> 一个家庭记账 App。你每天记流水（买菜 50、工资 8000、房租 3000）。App 自动算出"这个月总支出""餐饮占比""账户余额"——**你从来不用手动改汇总数字**，它由流水按规则自动算出来。
>
> 流水 = Event，汇总 = Entity，算规则 = Aggregation Operator。
> 你换一个汇总维度（按人 / 按月 / 按类别），同一份流水就能算出完全不同的报表。

<a id="s1-4"></a>
### 1.4 三条工业观察 → 三条设计原则

论文的三条原则不是拍脑袋想的，是从字节的真实客户负载里"倒推"出来的。这个对应关系很重要，因为它解释了每个设计为什么长这样。

```mermaid
flowchart LR
    subgraph O["工业观察"]
        direction TB
        O1["O1 原始流信噪比极低<br/>会议转写、调试日志里<br/>有用信息稀疏、话题交错"]
        O2["O2 状态本质是动态的<br/>静态存储只累积不更新<br/>→ 矛盾与过期"]
        O3["O3 记忆架构碎片化<br/>陪伴要人格，Agent 要 SOP<br/>各自造轮子"]
    end

    subgraph P["设计原则"]
        direction TB
        P1["P1 选择性提取<br/>细粒度事件 + 语义分段<br/>剪噪声、精确定位起止"]
        P2["P2 内生的有状态性与演化<br/>事件驱动实体持续精炼<br/>+ 时间/业务权重"]
        P3["P3 可泛化的抽象范式<br/>schema 解耦存储逻辑与业务规则"]
    end

    subgraph I["系统落点"]
        direction TB
        I1["IMSM 智能分段<br/>+ 单遍提取"]
        I2["Event-Entity 模型<br/>+ 算子库<br/>+ TIME_COMPRESS"]
        I3["YAML schema<br/>驱动的提取与更新"]
    end

    O1 --> P1 --> I1
    O2 --> P2 --> I2
    O3 --> P3 --> I3
```

用大白话把三原则翻译一遍：

| 原则 | 大白话 | 反面教材 |
|---|---|---|
| **P1 选择性提取** | **宁可不记，也别记垃圾**。见面打招呼、"哈哈"、"好的收到"这些不该进记忆库 | 把整场对话切块全存 |
| **P2 有状态与演化** | **记忆要会变**。不是"又存了一条新事实"，而是"把档案卡上那条旧的改掉" | 只做 insert，不做 update |
| **P3 可泛化** | **规则写在配置里，不写在 prompt 里**。这样换业务只改 YAML | 每个客户一套定制 prompt |

P1 里还有个容易被忽略的工程约束：**提取必须便宜**。因为原始流 token 极贵，所以不能"抽 5 种类型就读 5 遍"——这直接引出了单遍提取。

<a id="s1-5"></a>
### 1.5 两个目标与量化收益

论文把设计目标收敛成两个互相拉扯的指标：

| 目标 | 定义 | 具体是什么 |
|---|---|---|
| **➀ 记忆有效性** | 让 `L(Q, M)` 的下游表现最大化 | 回答准确率、连续性、相关性 |
| **➁ 运营效率** | 全链路成本最小化 | **提取成本**（处理低密度流）+ **检索延迟**（影响首 token 时间） |

这两个是**对立**的，整个系统设计就是在这条线上找平衡点。后面每个技术选择，本质都是"往哪边偏一点"。

量化收益（相对朴素 RAG / 原始日志）：

- 存储成本降 **83.2%**
- P95 检索延迟降 **900 ms**
- 提取 *k* 种类型时 token 消耗降约 **(k−1)×**
- 生产规模：**单租户日增 10 亿+ token**

最后这个数字很关键——它解释了为什么"知识图谱方案不可用"：不是不好，是**来不及**。

---

<a id="s2"></a>
## 2. 核心思想：流水账 + 档案卡

<a id="s2-1"></a>
### 2.1 一个类比讲透 Event-Entity

这是全文最重要的抽象。我用一个生活场景讲透它。

> **场景**：你是一个班主任，管 40 个学生。
>
> 你有两样东西：
> 1. **班级日志**——每天记"今天谁做了什么"。只往后加，从不涂改。（这就是 **Event**）
> 2. **每个学生一张档案卡**——写着"该生目前数学水平：中上；薄弱点：立体几何；总课时：36"。（这就是 **Entity**）
>
> 关键规则：**你从不手写档案卡**。每次日志新增一条"今天数学小测 85 分"，档案卡就按预设规则自动更新：平均分重算、总课时 +1、如果低于 60 就把"薄弱点"里补一条。
>
> 而这些"规则"不是写在你的脑子里（prompt 里），而是写在一张**规则表**上（schema 里）。

把这个映射到系统：

```mermaid
flowchart TB
    subgraph S["原始交互流（低密度、话题交错）"]
        S1["Session：N 条消息<br/>含问候、闲聊、跑题、工具输出"]
    end

    subgraph EV["Event Store：班级日志<br/>只追加、带时间戳、不可变"]
        E1["Event #1<br/>event_type + timestamp<br/>+ schema 约束的 properties"]
        E2["Event #2"]
        E3["Event #3"]
    end

    subgraph EN["Entity Store：档案卡<br/>持久、持续演化"]
        EN1["Entity: user_profile<br/>每个字段 ← 一条聚合规则<br/>(取哪类事件 + 取哪个字段 + 哪个算子)"]
        EN2["Entity: tool_experience"]
    end

    S1 -->|"选择性提取<br/>IMSM 分段 + 剪噪声"| E1
    S1 --> E2
    S1 --> E3
    E1 -->|"算子：SUM / AVG / MAX<br/>LLM_MERGE / TIME_COMPRESS"| EN1
    E2 --> EN1
    E3 --> EN2
    EN1 -.->|"新事件不断精炼它"| EN1
```

两个词要说准：

- **Event（事件）**：不是一个"上下文窗口"，而是**从可能交错的原始流里，选择性抽取出来的、schema 约束的、语义连贯的记忆单元**。论文特别强调这一点，因为很多系统直接把"最近 N 轮对话"当事件。
- **Entity（实体）**：不是一个"压缩后的状态便签"，而是**通过显式聚合表达式、由事件逐步物化出来的持久状态表示**。

<a id="s2-2"></a>
### 2.2 一行 SQL 说清整个模型

论文把它写成一个参数化查询（这是全文的"题眼"）：

```
entity := SELECT OP(event.content)
          FROM   Events
          WHERE  filters(event)
          GROUP BY keys(event)
```

三个参数各管一件事：

| 参数 | 管什么 | 举例 |
|---|---|---|
| **keys** | 事件怎么**分组**成实体 | 按 user（一个用户一张卡）<br/>按 user-assistant 对（每段关系一张卡）<br/>按 topic（每个话题一张卡） |
| **filters** | 哪些事件**有资格**参与 | 最近 30 天<br/>只要 `event_type = preference` 的 |
| **OP** | 怎么**更新** | `SUM` / `AVG` / `MAX` / `COUNT` / `LLM_MERGE` / `TIME_COMPRESS` |

论文有一句非常关键的话：

> 应用相关的 prompt 只出现在**管线的边缘**：事件提取处，以及必要时的 LLM 类算子内部。

翻译：**"事件怎么变成实体"这件事，用参数化查询表达，而不是手写 prompt。** 这是从"prompt 工程"走向"配置工程"的分水岭。

<a id="s2-3"></a>
### 2.3 为什么这个抽象厉害

论文给了一个很有说服力的论证：**只改三个参数，同一份事件日志能物化出完全不同的东西。**

```mermaid
flowchart TB
    LOG["同一份事件日志<br/>（用户说的、做的、看到的）"]

    LOG -->|"keys=user<br/>OP=LLM_MERGE"| A["用户画像<br/>持久的偏好与状态"]
    LOG -->|"keys=user,day<br/>OP=LLM_MERGE"| B["每日快照<br/>周期性摘要"]
    LOG -->|"keys=tool<br/>OP=LLM_MERGE"| C["工具使用经验<br/>什么时候好用、什么情况失败"]
    LOG -->|"keys=task_type<br/>OP=LLM_MERGE"| D["SOP 库<br/>可复用的标准流程"]
    LOG -->|"keys=subject<br/>OP=AVG + COUNT"| E["学科掌握度<br/>细粒度学习进度"]
    LOG -->|"keys=query<br/>OP=COUNT + MAX"| F["搜索/推荐轨迹<br/>行为模式统计"]
```

注意这里有个很漂亮的复用：**同一个 `LLM_MERGE` 算子，换个 `keys` 就是完全不同的产品功能。**

- `keys = user-day` → 周期性快照（"这周你怎么样"）
- `keys = user` → 终身增量精炼（"你这个人是什么样"）

论文的定位很准确：

> VikingMem 把记忆设计从 **prompt-by-prompt 工程**，提升为**事件与实体上的一个小型、可复用的代数**。

这就回答了 §1.2 的第 ④ 个问题：为什么以前的"多记忆类型"是假的——因为它们的"多"是靠复制 prompt 实现的，而这里的"多"是靠换参数实现的。

<a id="s2-4"></a>
### 2.4 Schema 三元组

具体到数据结构，一共三样东西：**Event 定义、Entity 定义、算子**。

```mermaid
classDiagram
    class EventDef {
        +EventType
        +Description
    }
    class Property {
        +PropertyName
        +PropertyType
        +Description
    }
    class EntitySchema {
        +EntityType
        +Description
    }
    class AggregateExpression {
        +EventType
        +PropertyName
        +Op
    }
    class Operator {
        <<interface>>
    }
    class StatOp {
        +SUM
        +COUNT
        +AVG
        +MAX
    }
    class LlmOp {
        +LLM_MERGE
        +TIME_COMPRESS
    }

    EventDef "1" *-- "many" Property : 事件有哪些字段
    EntitySchema "1" *-- "many" AggregateExpression : 每个属性怎么更新
    AggregateExpression --> Operator : Op 引用算子
    Operator <|-- StatOp : 不调 LLM，避免算术幻觉
    Operator <|-- LlmOp : 语义合并 / 渐进巩固
```

三样东西各自的角色：

- **Event Definition Schema（事件定义）**：一个可定制模板，声明 `EventType`、`Description`、一组 `Properties`，每个 property 声明 `PropertyName/PropertyType/Description`。
  **这个严格 schema 是双刃的**：既**约束**也**赋能**提取——它阻止噪声进入记忆库，同时引导 LLM 结构化、一致地抽取。
- **Entity Schema（实体定义）**：声明 `EntityType`、`Description`、一组 `Properties`。核心在**每个 property 的 `AggregateExpression`**。
- **Operator（算子）**：应用定义的函数，决定实体的状态如何被关联事件更新。

<a id="s2-5"></a>
### 2.5 AggregateExpression 到底是什么

这是最容易看漏的地方，但它是"有状态演化"的全部机制。

> **大白话**：`AggregateExpression` 就是在回答"**这个字段，该由哪类事件、取它的哪个属性、用哪个算子来更新？**"

举例，假设实体是"工具使用经验"，有这些字段：

```
Entity: tool_experience
├── tool_name    ← 身份键，不改
├── call_count   ← AggregateExpression {
│                     EventType: tool_invocation
│                     PropertyName: 1            （每次调用算 1）
│                     Op: SUM                  ← 累加
│                   }
├── success_rate ← AggregateExpression {
│                     EventType: tool_invocation
│                     PropertyName: success_flag
│                     Op: AVG                  ← 求平均
│                   }
└── lessons      ← AggregateExpression {
                      EventType: tool_invocation
                      PropertyName: lesson
                      Op: LLM_MERGE            ← LLM 增量合并成文字
                    }
```

有了这个，系统就完全知道"来了一条 tool_invocation 事件，该动哪张卡的哪个字段、怎么动"。

**对比一下没有它的情况**：你得为每种实体写一段 prompt，说"请阅读以下历史调用记录，更新经验总结……"。一旦字段变了、业务变了，prompt 全要重写。而且 LLM 每次都重写整段文字，容易漏掉旧信息。

**有它的情况**：`call_count` 用 `SUM` 一行代码搞定，**不经过 LLM**（顺便避免了 LLM 的算术幻觉）；`lessons` 走 `LLM_MERGE` 增量合并。**各字段用最合适的工具。**


[↑ 返回目录](#toc)

---

<a id="s3"></a>
## 3. 系统全景

<a id="s3-1"></a>
### 3.1 架构图

VikingMem 是架在 **VikingDB 向量引擎**之上的**记忆管理层**。分工很清楚：

- **VikingDB**：负责持久化存储 + 向量检索的基座（事件是"可搜索记录"，实体是"独立更新的状态记录"，关键词图是"辅助关联索引"）；
- **VikingMem**：负责记忆专属的逻辑（schema 驱动提取、去重、算子式事件→实体更新）。

```mermaid
flowchart TB
    subgraph In["输入"]
        DS["原始数据流<br/>Session（N 条消息）<br/>攒够阈值才触发"]
    end

    subgraph Extract["① 提取 Memory Extract"]
        direction TB
        OP1["单遍提取<br/>schema 编译成一个输出模板<br/>1 次 LLM 抽全部类型"]
        OP2["前缀缓存<br/>固定的 instruction + schema 复用"]
        OP3["IMSM 智能分段<br/>阶段1 过滤噪声段<br/>阶段2 输出行号区间"]
    end

    subgraph Manage["② 管理 Memory Management"]
        direction TB
        M1["事件去重<br/>同 session 内 LLM 解析相似项"]
        M2["实体更新：算子库<br/>SUM/COUNT/AVG/MAX<br/>LLM_MERGE / TIME_COMPRESS"]
        M3["EUA 无 LLM 更新<br/>SEARCH/REPLACE 补丁<br/>+ 编辑距离定位"]
        M4["关键词图<br/>关键词向量 = 含它的记忆均值"]
    end

    subgraph Store["存储（VikingDB）"]
        direction LR
        ST1["Event Store<br/>文本 + 元数据<br/>混合检索"]
        ST2["Entity Store<br/>独立更新的状态记录"]
        ST3["Keyword Graph<br/>辅助关联索引"]
    end

    subgraph Retrieve["③ 检索 Memory Retrieve"]
        direction TB
        R1["主路径：稠密+稀疏混合召回"]
        R2["叠加时间衰减 + 业务权重"]
        R3["辅助路径：关键词图"]
        R4["各路独立排序<br/>按配额取舍后合并"]
        R5["多向量 Rerank<br/>ColBERT late-interaction<br/>量化 + token merge"]
    end

    Out["有状态回复<br/>Prompt = 短期记忆 + 检索到的记忆 + 画像"]

    DS --> Extract
    Extract --> Manage
    Manage --> Store
    Store --> Retrieve
    Retrieve --> Out
    Out -.->|"下一轮交互"| DS
```

注意这张图里有两处**双向**的地方，它们是"有状态"的体现：

1. `Manage → Store`：不是只 insert，还有 update（实体被改写）；
2. `Out → DS`：回复本身成为下一轮的输入。

<a id="s3-2"></a>
### 3.2 什么时候触发提取

一个工程细节但很关键：**不是每来一条消息就提取**。

> 提取在"一个逻辑批次的数据攒够"时触发（即一个完成的 session）。虽然这个批次可以动态触发，但论文发现**一个明确的阈值（≥20 条消息）往往产出最一致、最高质量的记忆**。

为什么要有这个阈值？因为它同时服务"短期/长期记忆的分界"：

```mermaid
flowchart LR
    subgraph Short["短期记忆"]
        S["当前 session 里最近的 N 条消息<br/>保留在 LLM 活跃上下文中<br/>保证即时相关性"]
    end
    subgraph Long["长期记忆"]
        L["攒够阈值后，整批转成持久记忆<br/>事件 + 实体"]
    end

    Short -->|"攒够 ≥20 条<br/>做一次转换"| Long
    Long -->|"释放上下文<br/>避免上下文过载"| Short2["下一批"]
```

论文说明得很直白：这个转换**防止 LLM 的活跃上下文过载**——过载会导致幻觉和计算复杂度上升（引用 [21,32]）。同时保留了两个好处：上下文丰富度不丢（都存进持久层了），实时更新也能做。

---

<a id="s4"></a>
## 4. 提取：怎么把废话变成记忆

<a id="s4-1"></a>
### 4.1 单遍 vs 多遍：省 (k−1) 倍

先说问题。假设你要抽 5 种记忆：事件、用户画像、偏好、实体、工具经验。

**老办法（多遍）**：为每种类型写一个专门的 prompt，然后把**同一份输入**喂给 LLM **5 次**。

> **类比**：一份会议录音，你让 5 个人各听一遍——第 1 个写会议纪要，第 2 个填参会人员表，第 3 个整理待办，第 4 个做决策清单，第 5 个记风险项。**同一段录音听了 5 遍。**

**VikingMem（单遍）**：把 5 种类型的 schema **程序化编译成一个综合 prompt**，LLM 读一遍输入，一次性同时输出所有类型——既有新事件，也有实体更新所需的精确内容。

> **类比**：给 1 个人一份**多栏表格模板**，他听一遍录音，把纪要、人员、待办、决策、风险同时填好。

```mermaid
flowchart LR
    subgraph Multi["多遍（Memobase / Mirix 式）"]
        direction TB
        I1["原始输入"] --> P1["prompt_1：事件"]
        I1 --> P2["prompt_2：画像"]
        I1 --> P3["prompt_N：其它类型"]
        P1 --> C1["N 次 LLM 调用<br/>同一输入读 N 遍<br/>token ≈ N×"]
        P2 --> C1
        P3 --> C1
    end

    subgraph OnePass["单遍（VikingMem）"]
        direction TB
        I2["原始输入"] --> SC["Event + Entity schema<br/>编译成一个综合输出模板"]
        SC --> C2["1 次 LLM 调用<br/>同时输出所有事件<br/>+ 实体更新内容"]
    end

    Multi -.->|"成本对比"| OnePass
```

实测（Table 2，LOCOMO）：

| 技术 | 成本 | 时间 | 分数 |
|---|---|---|---|
| 多遍（多 prompt） | $0.35 | 11.02 s | 88.86 |
| **单遍** | **$0.11** | 12.32 s | 88.83 |
| **单遍 + EUA** | **$0.07** | **7.42 s** | 88.77 |

注意：多遍基线是**并行调用**做的（为了公平比延迟），否则时间会差得更多。即使如此，单遍仍然把成本压到 **1/3.2**，分数只掉了 0.03。

<a id="s4-2"></a>
### 4.2 前缀缓存：让固定部分白嫖

单遍已经省了，还能再省一层：**把 prompt 里不变的部分缓存起来**。

> **类比**：你每次给新员工做入职培训，前 30 分钟的"公司介绍"是固定的。与其每人重讲一遍，不如录成视频——你只需要讲"你这个岗位具体做什么"那段。

VikingMem 的 prompt 结构是：

```
[ 固定前缀 ]  系统指令 + 记忆 schema（每次请求都一样）
[ 动态部分 ]  本次的会话内容 + 检索到的候选实体
```

固定前缀在多次请求间**复用已计算的表示**（论文引用 KVFlow 相关工作）。因为"怎么抽、抽什么"这些规则是不变的，只有"这次要处理哪段对话"在变。

这是 P1 里"提取必须计算高效"的直接落地——它是个**纯工程优化**，但省的是真金白银，因为原始流 token 极贵。

<a id="s4-3"></a>
### 4.3 IMSM：话题交错怎么办

这是论文里我认为**最容易被低估**的技术。先用一个具体例子说清痛点。

**假设一段真实对话**（这是论文举的例子变体）：

```
第 0-3 行：  用户和助手讨论"递归"——定义、基本情况警告
第 4-14 行： 突然插进来讨论"游戏算法"
第 15-20 行：又回到"递归"——归并排序应用、效率分析
```

现在用户问："递归的注意事项有哪些？"

三种存法，三种失败：

```mermaid
flowchart TB
    subgraph A["① 按消息存"]
        A1["记忆 A1 = 递归定义<br/>记忆 B = 游戏算法<br/>记忆 A2 = 递归效率"]
        A1 --> A2["检索到 A1，但 A2 没被召回<br/>→ 答案**不完整**"]
    end

    subgraph B["② 按整场会话存"]
        B1["一条大记忆 = A + B + A"]
        B1 --> B2["游戏算法的内容混进来<br/>→ 答案**含无关噪声**"]
    end

    subgraph C["③ 顺序话题切分"]
        C1["切出 A1、B、A2 三段<br/>但切分只能连续切"]
        C1 --> C2["**无法**把 A1 和 A2 合并<br/>→ 仍然不完整"]
    end

    subgraph D["④ IMSM（论文方案）"]
        D1["阶段1：语义显著性过滤<br/>剪掉问候等噪声段"]
        D2["阶段2：事件中心切分<br/>输出行号区间列表<br/>[(0,3), (15,20)]"]
        D3["把两段拼成一条完整记忆<br/>**排除** B"]
        D1 --> D2 --> D3 --> D4["答案完整且无噪声"]
    end
```

IMSM 的关键设计有两个：

1. **两阶段**：先做**语义显著性过滤**（只保留真正有意义的片段，剪掉"你好""哈哈"这类），再做**事件中心切分**（确定每个连贯话题的精确起止位置）。
2. **用"坐标"而不是"文本"来表达切分**：LLM 输出的是一串 `(start, end)` 元组，而**不是把内容重抄一遍**。

第 2 点为什么重要？论文说得很直接：

> 这种格式不仅精确，而且**token 效率极高**。

> **类比**：剪辑师不重新录制素材，只告诉你"保留 00:00-00:35 和 02:10-02:50，中间剪掉"。比起把保留的部分重新录音，给时间码便宜太多了。

因为输出是坐标，系统可以**把语义相关但不连续的片段合并**成一条完整记忆：A1 + A2 合并，B 排除。这就是"递归"这个话题得到完整答案的原因。

<a id="s4-4"></a>
### 4.4 EUA：不用 LLM 也能更新档案卡

**问题**：单遍提取虽然一次性抽完了所有内容，但当实体字段是**字符串类型**时，通常还要**再调一次 LLM**——把抽出的实体相关事件 + 旧实体一起喂回去，让它合成新实体。

这对离线处理可以接受，但对**延迟敏感**的在线场景（用户就在对话里等着看"我的档案更新了吗"），第二次 LLM 调用会显著增加响应时间和成本。

**论文的解法**：**Entity Update Algorithm（EUA）**，灵感来自 RooCode。

> **核心思路**：LLM 不负责"重写整张卡"，只负责说"**改哪里、改成什么**"。真正的替换由一个确定性的字符串算法完成。

> **类比**：
> - **老办法**：把旧简历给秘书，说"加上这段新经历"，秘书**重打整份简历**。慢，而且可能打错字、漏掉原来的内容。
> - **EUA**：让秘书只说"把第 3 段第 2 行'初级'改成'中级'"，然后**你自己**去简历里找到那句话、替换掉。又快又准。

具体机制：

```mermaid
flowchart TB
    A["单遍提取产出<br/>逐字段补丁：<br/>SEARCH 旧片段 ==== REPLACE 新片段"] --> B{"遍历 schema 里每个字段 f"}
    B --> C["(s, r) ← ParsePatch(补丁_f)"]
    C --> D{"s 是空的？"}
    D -->|"是（没有改动）"| B
    D -->|"否"| E["(i, j) ← BestApproxSpan(旧值_f, s)<br/>**编辑距离**近似查找<br/>容忍 LLM 微小改写"]
    E --> F["新值_f ← 旧值[0:i] + r + 旧值[j:]"]
    F --> B
    B -->|"遍历完"| G["返回新实体<br/>**零额外 LLM 调用**"]
```

算法里最精妙的是 `BestApproxSpan`：**为什么不用精确字符串匹配？**

因为 LLM 复述原文时会有细微出入——多一个空格、把中文引号写成英文引号、"（"写成"("。如果要求精确匹配，就会频繁失败。所以论文用**编辑距离**做近似查找：

> 用基于编辑距离的近似搜索定位最佳匹配片段，**容忍会破坏精确匹配的轻微 LLM 不准确**。

（这里还有一个工程细节值得注意，后面 §10 会讲：开源实现用了**归一化 + 相似度阈值 0.8 + middle-out 搜索**，而不是暴力全扫。）

还有一个关键的工程约束，避免 EUA 退化成"全库扫描"：

> **不做实体枚举。** 每次更新，VikingMem 先用 ANN 在实体表示上检索一个**小的候选集**（部署中取 **top-5**），只把这些候选放进 prompt 里生成补丁。

这样 prompt 长度有界，同时保留了足够的上下文。

**效果**（Table 2）：墙钟时间 12.32s → **7.42s**，成本 $0.11 → **$0.07**，分数几乎不变（88.83 → 88.77）。

**本质**：把一次 LLM 调用，换成了一次编辑距离搜索。LLM 做它擅长的（理解语义、决定改什么），算法做它擅长的（精确落位）。

---

<a id="s5"></a>
## 5. 管理：记忆的生命周期

<a id="s5-1"></a>
### 5.1 状态机

提取完之后，记忆要经历一条完整的生命周期。

```mermaid
stateDiagram-v2
    state "原始流" as Raw
    state "候选事件" as Cand
    state "事件库（通用日志）" as Events
    state "实体（物化视图）" as Entities
    state "主题时间线摘要" as Timeline

    [*] --> Raw
    Raw --> Cand : IMSM 分段 + 剪噪声
    Cand --> Events : 去重（同 session 内 LLM 解析）
    Events --> Entities : 统计算子 SUM / COUNT / AVG / MAX
    Events --> Entities : LLM_MERGE（增量合并、消解冲突）
    Events --> Timeline : TIME_COMPRESS 惰性合并为周/月摘要
    Timeline --> Events : 给底层细粒度事件打 TTL
    Timeline --> [*] : 过期低层事件被剪除
    Entities --> Entities : 新事件持续精炼
```

三个值得注意的地方：

1. **去重在入库前**：同一个 session 内高度相似的记忆会被识别并合并（用 LLM 解析）。这防止"用户说了三遍同一件事 → 三条记忆"。
2. **统计类算子和 LLM 类算子分工**（详见 §5.2）。
3. **TIME_COMPRESS 是个闭环**：摘要生成后给底层事件打 TTL，但"若后续召回强化了该时间线"，可以免于剪除——**被反复用到的记忆，值得留着**。

<a id="s5-2"></a>
### 5.2 算子库：统计类与 LLM 类

论文把算子分成两大类，分工非常清晰：

```mermaid
flowchart TB
    subgraph Stat["统计类算子（不调 LLM）"]
        direction TB
        S1["SUM / COUNT / AVG / MAX"]
        S2["用途：算正确率、跟踪行为模式、<br/>累计调用次数"]
        S3["为什么不调 LLM：<br/>避开 LLM 的算术短板<br/>+ 省 token + 更精确"]
        S1 --> S2 --> S3
    end

    subgraph Llm["LLM 类算子（负责复杂综合）"]
        direction TB
        L1["LLM_MERGE<br/>增量更新、去重、<br/>消解新旧信息的冲突"]
        L2["TIME_COMPRESS<br/>按主题聚成时间线<br/>惰性合并成周/月摘要"]
        L3["可靠性增强：<br/>chain-of-thought + one-shot"]
        L1 --> L3
        L2 --> L3
    end
```

论文对统计类算子的理由说得很实在：

> 这解决了 LLM 在算术任务上的已知局限，从而**减少 token 使用、同时保证更高的精确度**。

也就是说：**能用加减乘除就别用大模型**。这不只是省钱，更是**正确性**问题——LLM 数"一共调用了几次工具"是不靠谱的。

<a id="s5-3"></a>
### 5.3 TIME_COMPRESS：像人一样遗忘

这是"渐进巩固"（progressive consolidation）的实现，也是论文说"借鉴认知科学"最实的一处。

**问题**：如果不遗忘，记忆库会无限膨胀，而且**旧记忆会和新记忆竞争**，污染检索结果。

**TIME_COMPRESS 的做法**：

```mermaid
flowchart TB
    A["相关事件"] --> B["按主题聚成**主题时间线**<br/>并按时间排序"]
    B --> C{"这条时间线最近活跃吗？"}
    C -->|"活跃（近期有事件）"| D["保持**高保真**<br/>原始事件都留着"]
    C -->|"不活跃（变老了）"| E{"年龄进入预定义时间窗？<br/>（如周/月）"}
    E -->|"还没到"| F["继续等待<br/>不动"]
    E -->|"到了"| G["合成为一条**更高层的摘要**<br/>（周报 / 月报）"]
    G --> H["给底层细粒度事件打 **TTL**"]
    H --> I{"之后被召回强化过吗？"}
    I -->|"是"| J["**免于剪除**<br/>说明它还有用"]
    I -->|"否"| K["TTL 到期，安全剪除"]
```

三个设计要点：

1. **"惰性合并"（lazy merge）**：不是定时批处理，而是等它"老到"某个窗口才合并。近期保真、远期压缩。
2. **先摘要，后删除**：只有在摘要**已经保存了底层事件的关键信息**之后，才允许剪除底层事件。这个顺序保证信息不丢。
3. **召回可以"救命"**：如果某条老时间线后来又被检索到（说明还有价值），就不剪。这是个很聪明的**隐式反馈机制**——用检索行为本身给记忆投票。

> **类比**：你的手机相册。上个月的照片原图都留着（高保真）；三年前的照片被压缩成"那年今日"的精选（摘要）；如果你反复翻看某个年份的相册，系统就不会清理它（召回强化）。

<a id="s5-4"></a>
### 5.4 关键词图：解决"你还记得我昵称吗"

**问题**：默认的检索是"稠密 + 稀疏"混合。但有一类查询它搞不定：

> 用户问："**你还记得我的昵称吗？**"

这句话和"用户的昵称是某某"这条记忆，**语义相似度非常低**。字面上几乎没有重叠，语义上也不像——一个是疑问句，一个是陈述句。混合检索会漏掉它。

**解法**：建一个关键词图。

> 每个关键词的 embedding，由**包含它的那些记忆段的 embedding 取平均**得到，关键词与关联记忆相连。

```mermaid
flowchart LR
    subgraph Mem["记忆段"]
        M1["记忆1：用户的昵称是「小林」<br/>（提到：昵称、小林）"]
        M2["记忆2：他喜欢别人叫他「小林老师」<br/>（提到：小林、称呼）"]
    end

    subgraph KW["关键词节点（向量=含它的记忆的均值）"]
        K1["昵称"]
        K2["小林"]
        K3["称呼"]
    end

    K1 --- M1
    K2 --- M1
    K2 --- M2
    K3 --- M2

    Q["查询：你还记得我昵称吗"] -.->|"命中关键词"| K1
    K1 -.->|"跳到关联记忆"| M1
```

这样即使查询和记忆的**直接向量距离很远**，也能通过**共同的关键词**跳过去。它作为**辅助召回路径**，与主路径并行。

---

<a id="s6"></a>
## 6. 检索：怎么把记忆找回来

<a id="s6-1"></a>
### 6.1 两路召回 + 配额

VikingMem 的召回分两条路，但**合并方式很反直觉**。

```mermaid
flowchart TB
    Q["用户查询 Q"]

    Q --> P["主路径<br/>稠密 + 稀疏混合检索"]
    Q --> A["辅助路径<br/>关键词图"]

    P --> PS["按 S_final 排序"]
    A --> AS["按自身相关性排序"]

    PS --> PQ["分配**较大配额**<br/>（如 10 条）"]
    AS --> AQ["分配**较小配额**<br/>（如 3 条）"]

    PQ --> M["合并"]
    AQ --> M
    M --> RR["统一 rerank"]
    RR --> OUT["注入 prompt"]
```

> **关键结论**：论文实测发现，**简单合并两路结果，效果比"各自独立排序 + 分配不同配额（主路径更大）+ 合并 rerank 后的选择"更差**。

> **类比**：招聘。你不该把"内推的人"和"投简历的人"混在一个池子里按分数排序。正确做法是：内推名额 10 个、公开渠道名额 3 个，各自排完再合并终面。这样两种渠道的优质候选都能进来。

这个结论在产品化里非常有用——它把"多路召回"从"一个融合函数问题"变成了"**配额分配问题**"，而配额是可以按业务调参的。

<a id="s6-2"></a>
### 6.2 三合一打分

主路径的最终分数由三部分组成：

```
S_final = (1 − w_time − w_busi) · S_origin
        + w_time     · S_time
        + w_busi     · S_busi

约束：w_time + w_busi ≤ 1
```

| 分量 | 是什么 | 怎么算 |
|---|---|---|
| **S_origin** | 归一化的原始检索分 | 混合检索的打分，归一化到 [0,1] |
| **S_time** | 时效性分 | 有**新鲜度容忍窗**（如 1 天），窗内 = **1.0**；窗外按"**先快后慢**"的指数曲线衰减 |
| **S_busi** | 业务重要度分 | 两种定义，见下 |

**S_busi 的两种定义**（这是个很实用的设计）：

| 类型 | 含义 | 场景 |
|---|---|---|
| **类型级（type-level）** | 给不同**事件类型**不同权重 | "安全告警"类记忆永远比"闲聊"类权重高 |
| **实例级（instance-level）** | schema 里放一个 `weight` 字段，**随事件一起抽出来** | 同是"偏好"，"我绝对不能吃花生（过敏）"比"我喜欢蓝色"重要得多 |

`S_time` 的曲线也值得注意——**"先快后慢"**意味着：

- 一天内：几乎不衰减（容忍窗）；
- 一周内：快速衰减（刚发生的事最有价值）；
- 一个月后：衰减变慢（老记忆不会瞬间归零，仍然可被强相关查询召回）。

> **类比**：新闻热度。今天的头条权重 1.0；三天后掉到 0.3；一个月后掉到 0.05 但不再是 0——如果突然有相关大事，旧新闻还能被翻出来。

<a id="s6-3"></a>
### 6.3 为什么不用 cross-encoder

这是个纯粹的**延迟工程**问题，论文讲得很清楚。

**背景**：rerank 的作用是"召回 20 条，精排出最好的 5 条"。业界常用 cross-encoder（把 query 和 doc 拼起来过一遍模型），效果好但**慢**——因为它要对**每一对** (query, doc) 跑一次模型。

**论文的实测与判断**：

| Rerank 方案 | p99 延迟 | 能否用于记忆检索 |
|---|---|---|
| cross-encoder（如 mGTE） | **秒级**（尤其候选集大时） | ❌ 记忆检索要求"几百毫秒 p99" |
| **ColBERT 式 late interaction** | 可做到**百毫秒级** | ✅ |

**解法：ColBERT 式 late interaction**。

> **类比**：
> - **cross-encoder** = 每对 (简历, 岗位) 都请一位专家**面谈一次**。准，但 20 份简历就要面谈 20 次。
> - **late interaction** = 提前把每份简历和每个岗位都拆成"关键词向量集合"，匹配时**只算向量之间的最大相似度之和**，不做模型推理。快得多，且效果接近。

关键是**成本转移**：

```mermaid
flowchart LR
    subgraph Write["提取阶段（离线，可以慢）"]
        W1["预计算并存好<br/>每条记忆的 ColBERT 向量"]
        W2["压缩：量化 + token-merge"]
        W1 --> W2 --> W3["存储开销<br/>与稠密向量**相当**"]
    end
    subgraph Read["检索阶段（在线，必须快）"]
        R1["只做向量相似度计算<br/>不跑模型推理"]
        R1 --> R2["p99 百毫秒级"]
    end
    Write -.->|"把计算挪到离线"| Read
```

论文特别说明，靠**量化**与 **token-merge** 这类压缩技术，ColBERT 向量的存储开销能压到"与稠密向量相当"。这是它能用在生产的关键——否则 late interaction 的存储成本会让人望而却步。


[↑ 返回目录](#toc)

---

<a id="s7"></a>
## 7. OpenViking 是什么

论文结尾明确说了开源的事：

> 为了促进社区研究和知识共享，我们通过 **OpenViking**（一个面向 AI Agent 的开源上下文数据库）开源了 VikingMem 的**核心能力子集**。

所以 OpenViking 不是"VikingMem 的开源版"，而是"**装了一部分 VikingMem 能力的开源上下文数据库**"。这个定位决定了后面所有对照的基调。

**OpenViking 是什么**：

> 一个面向 AI Agent 的**上下文数据库**——一个文件系统，装下 Agent 知道的一切：**知识、记忆、技能**。

它把三类东西统一组织在 `viking://` 虚拟文件系统下，Agent 可以像操作文件一样 `ls`、`read`、`grep`：

```
viking://
├── resources/              # 知识：文档、代码、网页
│   └── my_project/
│       ├── docs/
│       └── src/
└── user/
    └── {user_id}/
        ├── memories/       # 记忆
        │   ├── profile.md              ← 画像：一个文件就是一张档案卡
        │   ├── preferences/            ← 偏好：按话题分目录
        │   ├── events/                 ← 事件：一条一个文件
        │   ├── entities/
        │   └── experiences/
        └── skills/         # 技能
```

**一个非常关键的设计选择**：在 OpenViking 里，**记忆就是 Markdown 文件**。

这带来两个直接好处：

1. **可见、可改**：你可以直接打开 `profile.md` 看 Agent 到底记住了你什么，也可以手动改；
2. **和目录检索天然融合**：因为记忆是文件，所以前一篇讲的 TrieHI 目录索引可以直接用来做"在这个用户的记忆范围内搜索"。

---

<a id="s8"></a>
## 8. 论文概念落到代码哪一行

<a id="s8-1"></a>
### 8.1 总览映射表

这张表是本文的"索引"。状态含义：✅ 已实现且语义一致；⚠️ 实现方式不同；❌ 未开源。

| 论文概念 | OpenViking 实现 | 状态 |
|---|---|---|
| Memory Base 范式 | `viking://` 下的 `memories/` 命名空间 | ✅ |
| Event Definition Schema | `memory_templates/builtin/events.yaml` 等 YAML | ✅ |
| Entity Schema + AggregateExpression | `MemoryTypeSchema.fields[].merge_op` + `directory` / `filename_template` | ✅ 语义等价 |
| `GROUP BY keys` | `directory` + `filename_template` 模板 | ✅ |
| `WHERE filters` | prefetch 阶段的 scoped `search` / `read` | ✅ |
| 算子 SUM / MAX / AVG / COUNT | `merge_op: sum` / `replace` / `immutable` | ⚠️ 只有 `sum` 是数值算子 |
| **LLM_MERGE** | `merge_op: patch`（补丁里隐含 LLM 合并） | ✅ 位置换了 |
| TIME_COMPRESS | 无同名算子，由 TTL + 归档 + `ov compile` 替代 | ⚠️ 语义近似 |
| **单遍提取** | `SchemaModelGenerator` 生成判别联合 → 1 次 LLM | ✅ 核心一致 |
| 前缀缓存 | 固定 system message + 动态消息；`cache_control` 透传 | ✅ |
| **IMSM** | `events.yaml` 的 `ranges` 字段 + `read_message_ranges()` | ✅ 能合并非连续片段 |
| **EUA（Algorithm 1）** | `merge_op/patch_handler.py`：Levenshtein + 阈值 0.8 + middle-out | ✅ 几乎逐行对应 |
| top-5 候选实体 | prefetch 里 `limit=max(5, topn)` 的 scoped search | ✅ |
| 时间衰减 S_time | `utils/time_decay.py` → 引擎 `score_fusion` | ✅ 但为**乘性** |
| 业务权重 S_busi | `search_tags`（过滤）+ peer 惩罚系数 | ⚠️ 无实例级 weight 字段 |
| 关键词图 | `links` 字段 + `graph_view.py` + BM25 | ⚠️ 机制不同 |
| 多路配额合并 | `context_assembler/params.py` 的 `DEFAULT_QUOTAS` | ✅ |
| 多向量 Rerank（ColBERT） | 外挂 rerank 模型，候选 ×2 | ❌ 非 late-interaction |
| 批处理阈值 ≥20 消息 | `auto_commit_policy.py`（默认 150k token / 100 消息） | ✅ 更通用 |

<a id="s8-2"></a>
### 8.2 架构分层

```mermaid
flowchart TB
    subgraph Input["输入"]
        MSG["Session 消息流<br/>（多 peer、含工具结果）"]
    end

    subgraph Commit["会话提交 SessionCompressorV3"]
        direction TB
        P1["Phase 1（path-lock 保护）<br/>切分 archive / retain<br/>落盘原文 + 标记 ready"]
        Q["QueueFS session_commit 队列<br/>可恢复、跨进程"]
        P2["Phase 2：记忆提取"]
        WM["Working Memory v2<br/>archive_NNN/.overview.md<br/>7 段结构化文档 + 分段 patch merge"]
        P1 --> Q --> P2
        P2 --> WM
    end

    subgraph Schemas["Schema 层（YAML 即配置）"]
        direction LR
        S1["profile.yaml<br/>merge_op: patch"]
        S2["events.yaml<br/>immutable + ranges"]
        S3["experiences.yaml<br/>immutable / replace / patch"]
        S4["tools.yaml / skills.yaml<br/>immutable + sum + patch"]
    end

    subgraph Engine["记忆引擎"]
        direction TB
        REG["MemoryTypeRegistry<br/>加载 / 覆盖 / 实验模板"]
        SMG["SchemaModelGenerator<br/>YAML → Pydantic<br/>→ 判别联合"]
        LOOP["ExtractLoop<br/>单次 LLM + 校验 + 修补重试"]
        MU["MemoryUpdater<br/>按字段应用 merge_op"]
    end

    subgraph Store["存储与索引"]
        direction LR
        VFS["VikingFS（viking://）<br/>Markdown 即记忆"]
        VI["VikingVectorIndex<br/>dense+sparse + DirIndex"]
        TTL["TTL 过期与回收"]
    end

    subgraph Ret["检索"]
        HR["HierarchicalRetriever"]
        CA["ContextAssembler<br/>按 bucket 配额装配"]
    end

    MSG --> Commit
    Schemas --> REG --> SMG --> LOOP
    LOOP --> MU
    P2 --> LOOP
    MU --> VFS --> VI
    VFS --> TTL
    VI --> HR --> CA
    CA -->|"L0/L1/L2 分层注入"| MSG
```

---

<a id="s9"></a>
## 9. YAML 就是算子声明

<a id="s9-1"></a>
### 9.1 profile.yaml：一个字段就是一个算子

论文的 `AggregateExpression` 在 OpenViking 里被拆成了**两处**，这点容易看漏：

1. **哪些事件触发我** → 写在该类型 `description` 的**路由规则**里（用自然语言约束 LLM）；
2. **怎么更新** → `fields[].merge_op`（结构化声明）。

看真实文件（`builtin/profile.yaml` 节选）：

```yaml
memory_type: profile
directory: "viking://user/{{ user_space }}/memories"
filename_template: "profile.md"          # ← GROUP BY keys 的落点：一个用户一张卡
fields:
  - name: content
    type: string
    description: |
      完整 Markdown 画像，只含**持久的当前状态**。
      每个条目形如：- <稳定事实> (as of YYYY-MM-DD)
      ...
    merge_op: patch                       # ← EUA：补丁式更新
```

而路由规则长这样（同样在 `description` 里，是给 LLM 的"分流指令"）：

```
# Route everything else away from profile
- 带日期的转变、已完成的事、旅行、购买、会议  → EVENTS
- 目标、计划、意图、承诺                      → EVENTS
- 喜好、价值观、习惯、沟通风格                → PREFERENCES
- 关于宠物/地点/组织/非参与者的事实           → ENTITIES
- 性格评价（善良、坚韧…）                     → 从 profile 省略，不要从行为推断性格
- 临时情绪、当前任务、猜测、角色扮演          → 丢弃
```

这段很值得看，因为它体现了论文说的"**严格 schema 阻止噪声入库**"：

> 注意 `- 性格评价 → 省略`。这是一条**防止 LLM 过度推断**的硬规则。没有它，LLM 会把"他今天很耐心地回答了问题"泛化成"他是个耐心的人"，然后写进永久画像。

<a id="s9-2"></a>
### 9.2 四种 merge_op 与论文算子的对应

OpenViking 的算子枚举只有四个（`merge_op/base.py`）：

```python
class MergeOp(str, Enum):
    PATCH = "patch"
    REPLACE = "replace"
    SUM = "sum"
    IMMUTABLE = "immutable"
```

它们和论文算子的映射：

| merge_op | 语义 | 对应论文算子 | 典型用法 |
|---|---|---|---|
| `immutable` | 首次写入后不可改 | 无（OpenViking 新增） | **身份键/分组键** |
| `replace` | 新值整体覆盖旧值 | 覆盖式更新 | 结论、理由等需要重写的字段 |
| `patch` | LLM 产出的 SEARCH/REPLACE/DELETE 补丁应用到旧值 | **EUA / LLM_MERGE** | 画像正文、经验正文 |
| `sum` | 数值累加 | **SUM** | 调用次数、成功次数 |

`immutable` 是 OpenViking 新增的，但非常关键——它是**分组键**的实现方式。看 `experiences.yaml`：

```yaml
fields:
  - name: experience_name
    merge_op: immutable    # ← 身份键：不许改（它决定了文件 URI）
  - name: reasoning
    merge_op: replace      # ← 每次整体替换
  - name: content
    merge_op: patch        # ← 增量补丁
```

**一个 schema 里三种算子并用**，这就是论文说的"算子是可复用的代数"的具体形态。

真实模板里的分布也印证了这点（统计 `builtin/*.yaml` 里的 `merge_op` 出现次数）：

| 模板 | immutable | replace | patch | sum |
|---|---|---|---|---|
| `events.yaml` | 3 | 0 | 0 | 0 |
| `profile.yaml` | 0 | 0 | 1 | 0 |
| `preferences.yaml` | 2 | 0 | 1 | 0 |
| `experiences.yaml` | 1 | 3 | 0 | 0 |
| `tools.yaml` | 1 | 0 | 5 | 2 |
| `skills.yaml` | 1 | 0 | 6 | 3 |
| `trajectories.yaml` | 5 | 0 | 1 | 0 |
| `cases.yaml` | 5 | 0 | 0 | 0 |

规律很清楚：**事件类全用 `immutable`（只追加），画像/经验类用 `patch`（增量演化），工具/技能类叠加 `sum`（统计调用次数）。** 这正是论文 P2（有状态与演化）落到配置上的样子。

代码里的应用循环（`memory_updater.py`）：

```python
# Use merge_op to process field value
merge_op = MergeOpFactory.from_field(field)
new_value = await merge_op.apply(current_value, patch_value)
```

---

<a id="s10"></a>
## 10. EUA 的代码实现

<a id="s10-1"></a>
### 10.1 编辑距离近似定位

论文 Algorithm 1 的 `BestApproxSpan`，在 `merge_op/patch_handler.py` 里：

```python
from rapidfuzz.distance import Levenshtein

def get_similarity(original: str, search: str) -> float:
    """计算两串相似度（0~1）。"""
    if search == "":
        return 0.0
    # 先归一化：智能引号、零宽字符、不换行空格都统一掉
    normalized_original = normalize_string(original)
    normalized_search = normalize_string(search)
    if normalized_original == normalized_search:
        return 1.0
    dist = Levenshtein.distance(normalized_original, normalized_search)
    max_length = max(len(normalized_original), len(normalized_search))
    return 1.0 - (dist / max_length) if max_length > 0 else 1.0
```

`normalize_string` 处理的是 LLM 最常出的错（这个细节很实在）：

```python
replacements = {
    "\u2018": "'",  "\u2019": "'",     # 中文/弯引号 → 直引号
    "\u201c": '"',  "\u201d": '"',
    "\u00a0": " ",                     # 不换行空格 → 普通空格
    "\u200b": "",   "\u200c": "",      # 零宽字符 → 删掉
    "\u200d": "",   "\u200e": "",  "\u200f": "",
    "\ufeff": "",                      # BOM → 删掉
}
```

然后是 `fuzzy_search`——**不是暴力全扫**，而是"middle-out"：

```python
def fuzzy_search(lines, search_chunk, start_index, end_index):
    """从区间中点向两侧扩展，找与 search_chunk 最相似的切片。"""
    best_score = 0.0
    best_match_index = -1
    ...
    mid_point = (start_index + end_index) // 2
    left_index = mid_point
    right_index = mid_point + 1

    while left_index >= start_index or right_index <= end_index - search_len:
        if left_index >= start_index:
            # 单行搜索时，额外开启"子串匹配"模式
            ...
        if right_index <= end_index - search_len:
            ...
```

**为什么从中间开始？** 因为 LLM 引用原文时通常会包含"大致正确的位置"，而错误往往是局部的（漏了首尾几行）。从中间向两侧扩，命中得更快。

关键参数：`fuzzy_threshold = 0.8`——低于 80% 相似度就拒绝，并回报结构化错误让 LLM 重试。

<a id="s10-2"></a>
### 10.2 补丁结构与纠错

补丁的数据结构（`merge_op/base.py`）：

```python
class SearchReplaceBlock(BaseModel):
    search: str    # 要替换的文本。用最小唯一片段（通常 2-4 行），必须全文唯一
    replace: str   # 替换后的文本（必须与 search 不同）

class DeleteBlock(BaseModel):
    delete: str    # 整行、连续、唯一的删除。删除 = replace 为空串

class StrPatch(BaseModel):
    blocks: List[Union[SearchReplaceBlock, DeleteBlock]]
```

这里有个很值得学的**工程细节**——`search` 字段的 description 写了大量约束：

> 用**最小唯一片段**——通常 2-4 行相邻文本就够。只包含真正需要改的行，**绝不要整段**。保留原文件的精确缩进。必须在文件中唯一。**SEARCH 必须从该 page_id 绑定的文件的读取结果中原样复制**，绝不能从别的记忆或页面拿。如果读结果带 `line_number<TAB>` 前缀，要**去掉前缀**。多行 SEARCH 必须连续；不连续的编辑要拆成多个 block。

这些约束不是废话，每一条都对应一类真实失败：

| 约束 | 防的是哪种失败 |
|---|---|
| 最小唯一片段 | LLM 抄了一大段，抄错一个字就整段失配 |
| 保留精确缩进 | Markdown 列表/代码块缩进错了，patch 落到错位置 |
| 必须唯一 | 画像里有 5 个 `- 喜欢：`，改错了那一条 |
| 从该页原样复制 | 跨文件串味（把 A 记忆的内容 patch 到 B） |
| 去掉行号前缀 | 读结果带行号，LLM 把 `12\t` 也抄进 search |
| 不连续要拆 block | 一个 block 里塞两段不相邻文本，永远匹配不上 |

`ExtractLoop` 在校验失败时会注入修补指令（`_build_patch_repair_instruction`）重试，形成"**LLM 产出 → 机械校验 → 带着错误信息重试**"的闭环。这就是论文说的"近乎完美的更新可靠性"的工程路径。

---

<a id="s11"></a>
## 11. 单遍提取：判别联合

这是 §4.1 那个"多遍 vs 单遍"在代码里的落点。

`SchemaModelGenerator` 把**所有**已启用的 `MemoryTypeSchema` 编译成**一个** Pydantic 模型，各类型作为带 discriminator 的联合分支：

```python
# openviking/session/memory/extract_loop.py
self.schema_model_generator = SchemaModelGenerator(schemas, ...)
self.schema_model_generator.generate_all_models()

# 生成"结构化操作"模型：所有记忆类型 + 所有操作类型 的组合
self._operations_model = (
    self.schema_model_generator.create_structured_operations_model(role_scope)
)
```

于是 LLM **一次**结构化输出里就能同时给出：

```
├─ add:        events 3 条
├─ update:     profile 补丁 1 个
└─ add:        preferences 2 条
```

**这就是 one-pass 的本质**，论文的措辞很准确：

> 不是把 N 个 prompt 拼起来，而是让 N 种类型**共享一个受 schema 约束的输出空间**。

> **类比**：多遍像让 5 个人各填一张单子；单遍像给 1 个人一张**带 5 个分区的表格**。后者不仅便宜，而且因为 5 个分区在同一份上下文里，**跨类型的判断更一致**（比如同一条消息不会被同时判成"事件"和"偏好"）。

`ExtractLoop` 本身是个精简 ReAct 循环：

```mermaid
flowchart TB
    A["组装 system message<br/>instruction + rules + output contract"] --> B["预取上下文（prefetch）<br/>相关已有记忆"]
    B --> C["一次 LLM 调用<br/>结构化输出 operations"]
    C --> D{"格式校验通过？"}
    D -->|"否"| E["注入格式错误提示<br/>重试（有次数上限）"]
    E --> C
    D -->|"是"| F{"patch 校验通过？<br/>SEARCH 能否定位"}
    F -->|"否"| G["注入修补指令<br/>+ 重新读取文件内容"]
    G --> C
    F -->|"是"| H["解析操作 → 应用到存储"]
    H --> I["写 memory_diff.json"]
```

**前缀缓存**的落点就在第一步：`system` message 由 `provider_instruction + reference_rules + context_rules + output_contract` 拼成后**保持不变**，动态的会话历史与 prefetch 结果只追加在其后。这样每次请求的前缀完全一致，可以命中 KV 缓存。

---

<a id="s12"></a>
## 12. IMSM：ranges 字段

§4.3 讲的"用行号区间合并被中断的话题"，在 OpenViking 里就是 `events.yaml` 的 `ranges` 字段：

```yaml
- name: ranges
  type: string
  description: |
    要抽取的会话消息下标范围。支持三种写法：
    - 范围："start-end"（如 "0-3" 表示第 0 到 3 条）
    - 单点："N"（如 "7" 表示只有第 7 条）
    - 混合："0-3,7,15-20"
    对于事件，ranges 必须至少包含一条陈述或支撑该事件的 user 消息。
    如果 assistant 消息确认、规范化或完成了该事件，把两者都包含进来。
    绝不能只输出 assistant-only 的范围。
  merge_op: immutable
```

注意最后那条约束："**绝不能只输出 assistant-only 的范围**"。这是个很实用的防错——否则 LLM 会把"助手说'我可以帮你订机票'"当成一个事件存下来，而那根本不是用户做过的事。

解析逻辑在 `memory_updater.py` 的 `read_message_ranges()`：

```python
def read_message_ranges(self, ranges_str: str) -> "MessageRange":
    """解析 "0-10,50-60" 或 "7,9,11,13" 这样的区间串。"""
    ranges = []
    for part in ranges_str.split(","):
        if "-" in part:
            start, end = part.split("-")
            ranges.append((int(start), int(end)))
        else:
            idx = int(part)
            ranges.append((idx, idx))

    ranges.sort(key=lambda x: x[0])

    # 合并连续/重叠的区间
    merged = [ranges[0]]
    for start, end in ranges[1:]:
        prev_start, prev_end = merged[-1]
        if start <= prev_end + 1:
            merged[-1] = (prev_start, max(prev_end, end))
        else:
            merged.append((start, end))

    # elements 是 List[List[Message]]：每段连续消息是一个 list
    elements: List[List[Message]] = []
    for start, end in merged:
        # 兼容 LLM 提取的 range 越界情况
        if start < 0: start = 0
        if end >= len(self.messages): end = len(self.messages) - 1
        if start > end: continue
        elements.append(self.messages[start : end + 1])

    return MessageRange(elements)
```

关键在 `pretty_print()`——**段与段之间插入 `...`**：

```python
def pretty_print(self) -> str:
    """非连续区间之间用 '...' 分隔。"""
    result = []
    for i, msg_group in enumerate(self.elements):
        result.extend(self._format_contiguous_group(msg_group))
        if i < len(self.elements) - 1:
            result.append("...")        # ← 这里就是 A1 ... A2 的分隔
    return "\n".join(result)
```

所以 `ranges = "0-3,15-20"` 最终呈现给下游的内容是：

```
**user**: 递归的定义是……（第 0-3 条）
...
**user**: 归并排序里递归怎么用……（第 15-20 条）
```

**被跳过的第 4-14 条（游戏算法）自然消失了**——这正是 IMSM 要的效果。

还有一层 token 控制，在 `get_event_content()`：

```python
def get_event_content(self, ranges_str: str, summary: str, ratio_threshold: float = 0.2):
    """按"原文长度"与"摘要长度"的比例，决定返回原文还是摘要。"""
    msg_range = self.read_message_ranges(ranges_str)
    original = msg_range.pretty_print()
    if not summary or not summary.strip():
        return original
    if len(summary) / len(original) >= ratio_threshold:
        return original       # 摘要够长，说明原文没被压缩多少 → 用原文
    return summary            # 摘要很短 → 说明原文啰嗦 → 用摘要
```

> 这个 `ratio_threshold=0.2` 是个很巧的启发式：**如果摘要长度还不到原文的 20%，说明原文里有大量冗余，那就用摘要；否则用原文（信息更全）。** 用一段代码同时实现了"信息完整"和"控制 token"。

**与论文的差异要说清**：论文的 IMSM 是**显式两阶段**（先显著性过滤，再事件中心切分）；开源版把这两件事**合并进一次 schema 驱动的提取**，靠 `events.yaml` 的 description 规则（"每个事件必须原子""不要把独立子事件合并""按话题拆分"等）来约束颗粒度。**能力等价，阶段划分不同。**

---

<a id="s13"></a>
## 13. 检索：配额与时间衰减

**配额合并**（对应论文"独立排序 + 不同配额 + 合并"）在 `context_assembler/params.py`：

```python
DEFAULT_QUOTAS: Dict[str, int] = {
    "events": 10,
    "entities": 10,
    "preferences": 3,
    "experiences": 0,
}

DEFAULT_OTHER_PEER_PENALTIES: Dict[str, float] = {
    "events": 0.1, "entities": 0.1,
    "preferences": 0.02, "experiences": 0.02,
    "resources": 0.02, "skills": 0.02,
    OTHER_MEMORY_CATEGORY: 0.1,
}
```

注意 `experiences: 0` —— 默认**不给配额**。这说明配额不只是"分配"，还是"**开关**"：不想让某类记忆参与召回就设 0。

`gather_bucket(bucket, quota, width)` 按 bucket 逐个召回、各自限配额，再统一 rerank 与回填。

**时间衰减**（对应 `S_time`）不是 Python 侧算的，而是编译成引擎的 `score_fusion` 算子：

```python
# openviking/utils/time_decay.py
EVENT_TIME_DECAY_SCALE = "7d"     # 尺度
EVENT_TIME_DECAY_DECAY = 0.5      # 衰减因子

def build_time_decay_post_process_ops(*, protection, origin=None, field="updated_at"):
    addition = {
        "factor": 1,
        "base_value_from": "decay_func",
        "field": field,
        "func": "exp",
        "origin": format_iso8601(origin or datetime.now(timezone.utc)),
        "scale": EVENT_TIME_DECAY_SCALE,   # "7d"
        "decay": EVENT_TIME_DECAY_DECAY,   # 0.5
    }
    if protection_ms > 0:
        addition["offset"] = protection    # 保护窗：偏移多久开始衰减

    return [{
        "op": "score_fusion",
        "fusion_by": "multiply",           # ← 注意：乘性
        "normalize_for_origin_score": {"enable": False},
        "normalize_for_addition_score": {"enable": False},
        "addition_score": [addition],
    }]
```

结果里同时回传三个分：

```python
record["_score"]        = 融合后的最终分
record["_origin_score"] = 原始检索分（对应 S_origin）
record["_time_score"]   = 时间衰减分（对应 S_time，来自 addition_score）
```

**这三个分量并存**，正好对应论文公式的三项，对审计和调参非常有价值——你能看出"这条记忆排第一，是因为它语义相关，还是因为它很新"。

**与论文的差异（要诚实标注）**：

| | 论文 | OpenViking |
|---|---|---|
| 融合方式 | **线性加权和** `(1−w_time−w_busi)·S_origin + w_time·S_time + w_busi·S_busi` | **乘性** `S_origin × exp_decay` |
| 可调性 | `w_time`、`w_busi` 显式可配 | 尺度/因子/保护窗可配，但形式固定 |
| 业务权重 | 类型级 + 实例级 | 只有 `search_tags`（过滤）与 peer 惩罚 |

乘性融合的含义其实很直觉：**"新"只是一个乘数，不能把一个语义不相关的记忆乘成相关的。** 而线性加权在 `w_time` 很大时，理论上能让一个语义完全不相关但很新的记忆排到前面——从产品角度这通常是**不想要的**。所以开源版的选择有它的道理，只是表达力比论文弱。

---

<a id="s14"></a>
## 14. 时序压缩：没有 TIME_COMPRESS 怎么办

开源版**没有** `TIME_COMPRESS` 算子。但论文 §5.3 说的"渐进巩固"目标，OpenViking 用三层机制覆盖了：

```mermaid
flowchart LR
    A["原始会话"] --> B["Working Memory v2<br/>archive_NNN/.overview.md<br/>7 段结构化文档"]
    B --> C["会话压缩 / 归档"]
    C --> D["TTL 过期与回收<br/>expiry scheduler"]
    C --> E["ov compile 巩固<br/>ConsolidationExtractContextProvider<br/>合并 / 拆分 / 去重 / 规范化"]
    E --> F["干净、无冗余、<br/>符合各自 schema 的记忆集合"]
```

三层的分工：

| 层 | 做什么 | 对应论文的哪一部分 |
|---|---|---|
| **Working Memory v2** | 把每次归档压成 7 段结构化文档，放在 `archive_NNN/.overview.md`；后续提交用**分段 patch merge** 更新 | 「渐进」这一面：分层压缩、增量合并 |
| **TTL** | 给记录设过期时间，后台调度器扫描回收 | 「遗忘」这一面 |
| **`ov compile`** | 显式的巩固入口，LLM 重组织已有记忆 | 「巩固」这一面 |

`ov compile` 的巩固 prompt 写得很明确，可以直接看出它对应论文的哪条原则：

> 你是一个记忆巩固 agent。**就地重组织**这些类型的已有记忆，使最终集合干净、无冗余、且符合各类型自己的 schema。
>
> - 只合并 schema 下**同一身份**的记忆
> - 把混了多个身份的文件**拆分**
> - 去重：重复或改写的表述要合并，但**保留每一个不同的事实**
> - 按各自的 schema **规范化字段**；不要发明新事实
> - 只能修改目标下选中的记忆类型，不能把记忆移到别的用户/peer 空间

注意最后两条：「不要发明新事实」「不能跨空间移动」——这是**巩固 ≠ 生成**的边界。巩固只做**重组织**，不做**扩充**。

还有个实现细节：`ov compile` 的探索工具只有 `ls/search/read`，**没有写工具**——所有改动都通过"最终操作列表"表达。这样保证了**原子性**：探索完再一次性提交。

---

<a id="s15"></a>
## 15. 哪些能力没开源

这一节很重要，因为它决定了"能不能直接上生产"。

| 论文能力 | 开源侧实况 | 影响 |
|---|---|---|
| **多向量 ColBERT late-interaction rerank** | 只有外挂 rerank 模型（Cohere / Jina / LiteLLM / Volcengine），候选放大 2 倍（`RERANK_CANDIDATE_MULTIPLIER = 2`） | ⚠️ 需要外部 rerank 服务；跨 encoder 的 p99 风险回来了 |
| **关键词图**（keyword embedding = 含它的记忆均值） | 用 `links` 字段建**记忆间**关联图（`from_uri`/`to_uri`/`match_text`/`weight`/`link_type`），`graph_view.py` 渲染力导向图；关键词召回走 **BM25** | ⚠️ 机制不同：论文是"关键词↔记忆"二分图，开源是"记忆↔记忆"图 |
| **实例级业务权重 `S_busi`** | 内置模板无 `weight` 字段；只有 `search_tags`（过滤，非加权）与 peer 惩罚系数 | ⚠️ 无法表达"过敏信息比喜欢蓝色重要" |

另外 `TIME_COMPRESS` 是"用替代方案覆盖"而不是"实现"（见 §14）。

不过有一个地方开源版**比论文更通用**：

| 论文 | 开源版 |
|---|---|
| 批次阈值"≥20 条消息" | `auto_commit_policy.py`：`pending_token_threshold`（默认 150k）、`message_count_threshold`（默认 100）、`idle_timeout_seconds`（默认 1 天）、`min_commit_interval_seconds`，全部可配且有上下界 |

**这个更通用是有道理的**：论文的 ≥20 条是针对对话场景的经验值，但 OpenViking 还要处理 Agent 的工具调用流——那里一条消息可能是一个 10 万 token 的工具结果，按"条数"算阈值毫无意义。


[↑ 返回目录](#toc)

---

<a id="s16"></a>
## 16. 实验数字解读

**数据集**：

| | LOCOMO | LongMemEval_s |
|---|---|---|
| 内容 | 10 段对话，每段平均 1000+ 条消息 | 500 段长对话，平均约 115,000 token |
| 规模 | — | **是 LOCOMO 的 346 倍** |
| 特点 | 标注了 single-hop / multi-hop / temporal / open-domain | 带时间戳，含多会话推理、记忆更新等能力维度 |

**判分**：LLM-as-a-Judge（LOCOMO 用 GPT-4.1-mini 和 GPT-4o-mini；LongMemEval 用 GPT-4o-mini 和 GPT-4o），每项跑三次取平均。

**公平性措施**（值得一提）：所有基线都用 API 调用真实系统；记忆**只导入一次**（因为摄入成本高）；给 24 小时总时限，超时的基线不报结果。

**一个重要的口径说明**：两个数据集都以事实型查询为主，**时间加权收益很小，所以实验中默认关闭了该特性**。这意味着 §6.2 的 `S_time` 在实验里没有发挥作用——评估的是其他组件的贡献。

<a id="s16-1"></a>
### 16.1 端到端效果

**LOCOMO（GPT-4o-mini 判分）**：

| 方法 | Single-Hop | Multi-Hop | Open-Domain | Temporal | **Overall** |
|---|---|---|---|---|---|
| Mem0 | 72.93 | 67.13 | 51.15 | 55.51 | 66.88 |
| Mem0-graph | 75.71 | 65.71 | 47.19 | 58.13 | 68.44 |
| Zep | 74.11 | 66.04 | 67.71 | 79.79 | 75.14 |
| RAG | 65.16 | 50.35 | 48.96 | 59.50 | 60.26 |
| Full-Context | 78.00 | 74.82 | 59.38 | 83.80 | 77.47 |
| Claude Native | 63.50 | 55.67 | 50.00 | 47.35 | 57.86 |
| OpenClaw | 17.60 | 13.48 | 30.21 | 13.40 | 16.75 |
| Mirix | 79.08 | 76.01 | 66.67 | 80.86 | 78.66 |
| **VikingMem** | **94.89** | **81.91** | **78.12** | **82.24** | **88.83** |

几个观察：

1. **VikingMem 全面第一**，而且在 Open-Domain（78.12）上领先第二名 Mirix（66.67）11 个点——这说明它的记忆**组织得好**，不只是"存了更多"。
2. **Full-Context（77.47）意外地强**。论文诚实地承认："当上下文还能装进模型可用窗口时，直接注入全部历史确实有效。"但它同时指出两个问题：**准确性仍然不如 VikingMem**（说明显式组织 > 暴力堆砌），以及**生产环境 token 成本高得多**。
3. **OpenClaw 只有 16.75**。论文解释：它的 Markdown 记忆是**粗粒度的对话记录**，不是紧凑的结构化记忆，检索精度差。
4. **Claude Native 57.86**。论文解释：它的记忆访问"很大程度上仍是推理时、agent 驱动的"，不总能可靠地浮现出所有相关记忆项。

**LongMemEval（GPT-4o 判分）**：

| 方法 | SSU | MS | SSP | TR | KU | SSA | **Overall** |
|---|---|---|---|---|---|---|---|
| Mem0 | 80.00 | 50.38 | 26.67 | 42.11 | 74.36 | 10.71 | 50.20 |
| Mem0-graph | 84.29 | 48.87 | 30.00 | 41.35 | 75.64 | 48.21 | 54.80 |
| Zep | 92.90 | 57.90 | 56.70 | 62.40 | **83.30** | 80.40 | 70.40 |
| Full-Context | 81.43 | 44.36 | 20.00 | 45.11 | 78.21 | 94.64 | 59.20 |
| **VikingMem** | 92.90 | **69.92** | 56.70 | **66.92** | 76.92 | **98.21** | **75.80** |

**这里要诚实**：在 `KU`（知识更新）这一项，**Zep 的 83.30 高于 VikingMem 的 76.92**。论文没有回避这一点。有意思的是 `SSA`（单会话助手）项 VikingMem 98.21 大幅领先。

**延迟**：

| | LOCOMO p50 / p95 | LongMemEval p50 / p95 |
|---|---|---|
| **VikingMem** | **0.20 / 0.39 s** | **0.25 / 0.89 s** |
| Mem0 | 0.15 / 0.20 s | 0.40 / 1.00 s |
| Zep | 0.42 / 0.63 s | 3.80 / 5.45 s |
| Mirix | 10.90 / 25.76 s | 超时（24h 内未完成） |

VikingMem 和 Mem0 在**同一量级**（都是亚秒），却拿到了高得多的准确率。这说明它的能力**不是靠牺牲速度换来的**。

<a id="s16-2"></a>
### 16.2 单遍提取与 EUA

（数据见 §4.1 表）

论文的结论分两句：

1. 相比多遍，**单遍在大幅提升成本效率的同时保持了记忆质量**：成本 $0.35 → $0.11（**3.2 倍**），判分几乎不变。
2. **EUA 进一步降低了端到端延迟和成本**：墙钟 12.32s → 7.42s，成本 $0.11 → $0.07，质量相当。

**注意第 2 点的方向**：EUA 不只是省钱，它还**更快**。因为省掉的那次 LLM 调用本来就在关键路径上。

<a id="s16-3"></a>
### 16.3 存储效率

| 方法 | 存储（token） | 判分 |
|---|---|---|
| Naive RAG | 100%（基线） | 63.81 |
| **VikingMem** | **16.82%（↓83.18%）** | **75.80** |

约 **6:1** 压缩，同时准确率**上升 12 个点**。

这个结果很值得琢磨，因为"压缩"通常要付质量代价。这里为什么反而更好？

> 论文的解释：段引擎成功地把**信号从噪声里分离出来了**。当保留的记忆"语义密集且结构良好"时，**"少即是多"**。

> **类比**：一份 100 页的会议录音逐字稿 vs 一份 3 页的会议决议。后者信息量小得多，但回答问题更准——因为前者 80% 是废话和重复，会稀释模型的注意力。

<a id="s16-4"></a>
### 16.4 消融：谁最重要

这是全文信息量最大的一张表（LOCOMO / GPT-4o-mini）：

| 移除的组件 | 判分 | 掉多少 | p95 延迟代价 | 性价比 |
|---|---|---|---|---|
| —（完整） | 88.83 | — | — | — |
| **IMSM 智能分段** | 83.51 | **−5.32** | **≈ 0** | 🏆 **最高** |
| **多向量 Rerank** | 85.19 | −3.64 | +6.8 ms | ✅ 很高 |
| 关键词图 | 86.92 | −1.91 | **+25.8 ms** | ⚠️ 中等 |
| 实体记忆 | 86.93 | −1.90 | ≈ 0 | ✅ 高 |

**这张表的排序本身就是结论**：

```mermaid
flowchart LR
    A["IMSM<br/>−5.32 分<br/>延迟代价 0"] --> A2["离线做的<br/>不占在线预算"]
    B["Rerank<br/>−3.64 分<br/>+6.8ms"] --> B2["在线做<br/>但很便宜"]
    C["关键词图<br/>−1.91 分<br/>+25.8ms"] --> C2["在线做<br/>最贵的模块"]
    D["实体记忆<br/>−1.90 分<br/>延迟 0"] --> D2["离线做<br/>免费"]
```

三个可以直接采纳的工程启示：

1. **离线阶段的 ROI 远高于在线优化**。IMSM 贡献 5.32 分、代价 0ms；关键词图贡献 1.91 分、代价 25.8ms。**前者是后者的 2.8 倍效果、零成本。**
2. **Rerank 是"便宜的高质量"**。3.64 分只花 6.8ms，这个交易在任何系统里都该做。
3. **最贵的模块未必最有用**。关键词图是唯一超过 10ms 的模块，却只贡献 1.91 分——**评估要不要上它，得看你的延迟预算**。

<a id="s16-5"></a>
### 16.5 算子使用频率：场景差异有多真

论文统计了 **100+ 客户应用**（人均 2.6 个 schema）在三个场景下的算子使用率：

| 场景 | SUM | MAX | AVG | COUNT | LLM_MERGE | TIME_COMPRESS |
|---|---|---|---|---|---|---|
| 教育 | 85% | 90% | 96% | 88% | 91% | 26% |
| Agent 记忆 | 73% | 96% | 98% | 64% | 98% | 42% |
| 社交陪伴 | 24% | 16% | 32% | 11% | **100%** | **72%** |

这张表用数据证明了"算子化设计"的必要性：

- **教育和 Agent 场景**：几乎全用数值聚合（MAX/AVG 都在 90% 以上），同时高度依赖 `LLM_MERGE`（91% / 98%）。它们要**算**（正确率、成功率）也要**总结**（经验、SOP）。
- **社交陪伴**：数值聚合几乎不用（MAX 只有 16%），但 `LLM_MERGE` 是 **100%**、`TIME_COMPRESS` 是 **72%**。它只需要**语义合并**和**时序压缩**。

**结论**：如果这些逻辑是硬编码在 prompt 里的，每加一个场景就要重写一遍完整管线。而算子是"积木"，场景只是不同的组合。

> 这也解释了为什么论文能声称"single infrastructure serves disparate downstream tasks"——它不是营销话术，是有 100+ 应用的统计数据支撑的。

---

<a id="s17"></a>
## 17. 六条可迁移的经验

### ① 「日志 + 物化视图」是比"记忆库"更好的心智模型

把记忆想成"一堆要检索的文本"，你就会不自觉地去优化**检索**（加 rerank、调 embedding）。把记忆想成"日志 + 物化视图"，你会去优化**更新规则**（算子、分组键、生命周期）。

后者才是长期可维护的方向。因为**记忆系统的主要 bug 不是"搜不到"，而是"搜到了旧的/矛盾的"**。

**自检问题**：你的系统里，"新事实进来"和"旧事实失效"是同一个动作吗？如果不是，你迟早会遇到矛盾。

### ② 单遍提取的关键不是"合并 prompt"，是"共享输出空间"

很多人理解的单遍是"把 N 个 prompt 拼成一个长的"。那不叫单遍，那叫"一次调用做了 N 件事但彼此看不见"。

真正的单遍是让 N 种类型**共享一个受 schema 约束的输出空间**（判别联合）。好处不只是省 token，更是**跨类型判断的一致性**——同一条消息不会被同时判成"事件"和"偏好"。

### ③ 能用确定性算法就别用 LLM（EUA 的启示）

让 LLM 只做它擅长的（理解语义、决定"改什么"），把"改在哪里"交给编辑距离。这一个换位，省了一次 LLM 调用、快了 40%、质量不变。

**这个模式可以泛化到任何"LLM 改文档"的场景**：LLM 产 patch，程序做 apply。这样还有额外好处——**patch 是可审计、可回放的**，而"让 LLM 重写整份文档"是不可复现的。

### ④ 离线阶段的投入回报率，远高于在线优化

消融表里最快的一条结论：IMSM 用 5.32 分换 0ms 延迟，关键词图用 1.91 分换 25.8ms。**同样的工程投入，放在提取侧的收益是在线侧的 2.8 倍。**

而且离线侧还有个隐藏好处：**它不占延迟预算，所以可以上更贵的模型/更复杂的逻辑**。

### ⑤ 多路召回的答案可能是"配额"，不是"融合函数"

直觉上我们会想找一个更好的融合公式（加权求和？RRF？学习排序？）。论文的实证结论是：**先各自排序、再按配额取舍、最后统一 rerank**——比直接融合原始结果集更好。

这是个"**用产品手段解决算法问题**"的例子：配额是可以按业务调的（`events: 10, preferences: 3`），而融合权重往往调不明白。

### ⑥ 开源子集的落差本身是最有价值的信息

ColBERT rerank、关键词图、TIME_COMPRESS、实例级权重都在开源版缺席或有替代。**理解这个落差，比假装它们都在更有价值**——它告诉你：

- 哪些能力需要自建（rerank 得自己接）
- 哪些设计被生产验证过但社区版省略了（late interaction）
- 哪些是"换了实现但效果等价"（TIME_COMPRESS → TTL + compile）

评估"能否直接上生产"时，这张落差表比任何 benchmark 分数都有用。

---

<a id="s18"></a>
## 18. 术语速查表

| 术语 | 全称 / 含义 | 一句话解释 |
|---|---|---|
| **LLM** | Large Language Model | 大语言模型，本系统里既做提取也做回答 |
| **Memory Base** | 内存基 | 论文提出的范式，对标 Data Base，管记忆的持久/演化/检索 |
| **Event** | 事件 | 只追加的、带时间戳的、schema 约束的记忆单元（流水账） |
| **Entity** | 实体 | 由事件按算子物化出来的持久状态（档案卡） |
| **AggregateExpression** | 聚合表达式 | 声明"哪个字段由哪类事件的哪个属性、用哪个算子更新" |
| **Operator** | 算子 | 更新规则：SUM/COUNT/AVG/MAX/LLM_MERGE/TIME_COMPRESS |
| **schema** | 模式 | 用 YAML/JSON 声明的结构定义，约束 LLM 输出 |
| **单遍提取** | One-pass Extraction | 一次 LLM 调用抽出所有记忆类型 |
| **EUA** | Entity Update Algorithm | 用 SEARCH/REPLACE 补丁 + 编辑距离更新实体，不调 LLM |
| **IMSM** | Intelligent Memory Segmentation | 两阶段分段：过滤噪声 + 用行号区间切分话题 |
| **TIME_COMPRESS** | 时序压缩 | 老记忆惰性合并成摘要，再给底层事件打 TTL |
| **token** | 词元 | LLM 计费和计长的单位，约等于 0.75 个英文词 / 1 个汉字 |
| **embedding** | 嵌入向量 | 把文本压成一串数字，用距离表示语义相似度 |
| **ANN** | Approximate Nearest Neighbor | 近似最近邻检索，向量库的召回核心 |
| **RAG** | Retrieval-Augmented Generation | 检索增强生成：先搜资料再让 LLM 回答 |
| **cross-encoder** | 交叉编码器 | 把 query 和 doc 拼一起过模型，准但慢 |
| **late interaction** | 延迟交互（ColBERT） | 预先算好词级向量，查询时只算向量相似度，快 |
| **rerank** | 重排序 | 召回一批后，用更贵的模型精排出 top-k |
| **TTL** | Time To Live | 生存时间，到期自动删除 |
| **prefetch** | 预取 | 提取前先检索相关已有记忆，作为上下文 |
| **patch** | 补丁 | 形如「SEARCH 旧片段 ==== REPLACE 新片段」的修改指令 |
| **discriminator** | 判别器（Pydantic） | 让一个联合类型按字段值区分具体子类型 |
| **prefix cache** | 前缀缓存 | 复用 prompt 固定前缀的 KV 计算，省钱省时 |

---

<a id="s19"></a>
## 19. 常见疑问 FAQ

**Q1：这套东西和"把历史对话塞进长上下文窗口"有什么区别？**

三个区别：

1. **成本**：论文实测 Full-Context 在 LOCOMO 上判分 77.47，VikingMem 88.83——**又便宜又准**。而且论文明确指出：即使未来模型能完全克服长上下文干扰问题，**在生产环境里直接注入全部历史仍然会带来高得多的 token 成本**。
2. **生命周期**：长上下文窗口是"临时的"，关掉就没了；Memory Base 能做**巩固、遗忘、溯源**。
3. **结构**：塞进窗口的是一堆文本；Memory Base 里有"当前状态"和"历史记录"的区分。

**Q2：为什么一定要区分 Event 和 Entity？全存事件不行吗？**

不行，因为**查询需要的是状态，不是历史**。

用户问"我的写作风格偏好是什么"，答案是一句**当前结论**（Entity），而不是"3月5日他说喜欢简洁、4月2日他说喜欢详细、4月20日他改口说……"这一串事件。你可以让 LLM 现场从事件推导，但**每次查询都推导一遍**既慢又可能前后不一致。

Entity 就是**预计算好的答案**——这正是"物化视图"的意义。

**Q3：Entity 会不会把信息压丢？**

有风险，但论文用两个机制对冲：

1. **Event 永远保留**（只追加不删，除了 TTL 过期）。所以压丢的细节还能回溯；
2. **`LLM_MERGE` 的 prompt 要求"合并去重但保留每一个不同的事实"**（`ov compile` 的巩固 prompt 里写得很明确）。

真正的取舍在 `TIME_COMPRESS`：老事件被打 TTL 后确实丢了。但论文的补偿是"**摘要必须已保存其关键信息**"才允许删，而且"**被召回强化过的时间线免于剪除**"。

**Q4：EUA 的编辑距离匹配失败了怎么办？**

会**拒绝并回报结构化错误**（相似度低于 0.8 阈值），然后 `ExtractLoop` 带着错误信息重试，并且**重新读取文件的最新内容**（`_add_refetch_results_to_messages`）——因为失败往往是因为 LLM 记错了原文。

如果重试次数用尽，这次提取返回 `None`，**宁可这条记忆不更新，也不写入错误的补丁**。这个取舍很重要：**错误的更新比不更新危害大**。

**Q5：为什么开源版用乘性时间衰减，论文用线性加权？**

乘性（`S_origin × decay`）有个性质：**"新"是乘数，不能把语义不相关的记忆乘成相关的**。而线性加权在 `w_time` 大时，理论上能让"完全不相关但很新"的记忆排到前面。

从产品角度，乘性更安全；从表达力角度，线性更灵活（能表达"我就是要看最新的，哪怕不相关"）。**这是安全性 vs 表达力的取舍**，不是谁对谁错。

**Q6：论文说 IMSM 贡献最大（−5.32 分），但它不影响延迟，那为什么不把它做得更复杂更好？**

因为 IMSM 是**离线**的，它的成本体现在**提取阶段的时间和 token**，而不是检索延迟。消融表里的 `≈ 0` 只是"不影响 p95 检索延迟"，不代表"免费"。

实际上 IMSM 的复杂度直接体现在 §16.2 的提取成本里（$0.07/次）。所以它是"**在提取预算内**尽可能精细"，而不是"无上限地精细"。

**Q7：这套设计适合什么规模？小项目用得上吗？**

论文的规模（单租户 10 亿 token/日）是生产级，但**设计思想对小项目同样适用**，而且可以分阶段采用：

| 阶段 | 建议 | 成本 |
|---|---|---|
| 最小可用 | 只用 Event + `profile.md` 单文件（`merge_op: patch`） | 一个 YAML + 一个 LLM 调用 |
| 加一致性 | 加 `immutable` 分组键 + `sum` 统计字段 | 改几行 YAML |
| 加质量 | 加 IMSM（`ranges` 字段） | 改 `events.yaml` |
| 加规模 | 加配额、时间衰减、TTL | 调配置 |
| 上生产 | 加 ColBERT rerank（论文）或外挂 rerank（开源） | 需要基础设施 |

**最值得先抄的是"EUA 的 patch 模式"**——它不需要任何额外基础设施，只要一个编辑距离库（`rapidfuzz`），就能把"让 LLM 重写整份文档"换成"让 LLM 产补丁"，立刻获得成本和可审计性的双重收益。

---

<a id="s20"></a>
## 20. 参考

**论文与数据**

- 论文：PVLDB 2026，*VikingMem: A Memory Base Management System for Stateful LLM-based Applications*
- 评测代码：https://github.com/BytedanceFu/VikingMem
- 用例集：https://github.com/FuJiaJie123/VikingMem
- 开源实现：https://github.com/volcengine/OpenViking
- 商业服务文档：https://docs.byteplus.com/en/docs/VikingDB/Integrating_LLM_with_Memory

**OpenViking 文档**

| 文档 | 路径 |
|---|---|
| 架构总览 | `docs/en/concepts/01-architecture.md` |
| 上下文类型 | `docs/en/concepts/02-context-types.md` |
| 上下文分层 | `docs/en/concepts/03-context-layers.md` |
| 提取 | `docs/en/concepts/06-extraction.md` |
| 检索 | `docs/en/concepts/07-retrieval.md` |
| 会话 | `docs/en/concepts/08-session.md` |
| 记忆 API | `docs/en/api/16-memory.md` |
| 记忆使用指南 | `docs/en/getting-started/09-memory.md` |

**关键源码锚点**

| 路径 | 内容 |
|---|---|
| `openviking/system_assets/memory/memory_templates/builtin/*.yaml` | Event/Entity schema 与算子声明（`profile` / `events` / `preferences` / `entities` / `experiences` / `tools` / `skills` / `trajectories` / `cases`） |
| `openviking/session/memory/merge_op/{base,patch,patch_handler,sum,replace,immutable}.py` | 算子库与 EUA 实现（Levenshtein + 0.8 阈值 + middle-out） |
| `openviking/session/memory/merge_op/link_merge.py` | 记忆间链接的合并与去重 |
| `openviking/session/memory/schema_model_generator.py` | YAML → Pydantic → 判别联合输出模型 |
| `openviking/session/memory/extract_loop.py` | 单遍提取 + 校验 + 修补重试 |
| `openviking/session/memory/memory_updater.py` | `read_message_ranges` / `MessageRange.pretty_print` / merge_op 应用 |
| `openviking/session/memory/session_extract_context_provider.py` | prefetch（top-k 候选实体） |
| `openviking/session/memory/memory_isolation_handler.py` | `RoleScope` 多租户隔离 |
| `openviking/session/memory/graph_view.py` | 记忆关联图（力导向） |
| `openviking/session/compressor_v3.py` | `SessionCompressorV3` 提取编排 |
| `openviking/session/auto_commit_policy.py` | 批次阈值策略 |
| `openviking/session/working_memory.py` | Working Memory v2（7 段结构化文档） |
| `openviking/session/retention.py` | turn-aware 保留边界规划 |
| `openviking/service/memory_compile.py` | `ov compile` 巩固入口 |
| `openviking/retrieve/hierarchical_retriever.py` | 全局召回 + Rerank |
| `openviking/retrieve/rerank_scoring.py` | Rerank 打分与回退 |
| `openviking/retrieve/context_assembler/params.py` | `DEFAULT_QUOTAS` / peer 惩罚 |
| `openviking/utils/time_decay.py` | `S_time` 编译为引擎 `score_fusion` |
| `openviking/storage/viking_vector_index_backend.py` | `search_in_tenant` / `search_by_keywords_in_tenant` |
| `openviking/ttl/` | TTL 过期与回收调度 |

[↑ 返回目录](#toc)
