# Quick Token — 轻量级 Token 计费与账单管理系统

一款服务于 [Quick Video](https://github.com/JaeYann/QuickVideo) 等 AI 应用的 Token 账单计费与管控系统。涵盖 **API Key 校验与防刷限流、多模型差异化计费规则配置、RocketMQ 异步记账与额度扣减、百万级账单多条件深分页查询以及防 OOM 流式导出** 等核心模块。

> [!NOTE]
> **为什么这个仓库代码量刻意控制得很小？**  
> 计费系统的含金量不在堆砌几万行 CRUD，而在**并发一致性、索引设计、缓存边界和内存安全**。我将核心业务压缩在不到 450 行 Java 代码里，去掉所有无意义的封装层，方便面试官或审阅者在 5 分钟内通读全部关键实现，并把工程取舍、踩坑和边界完整沉淀在这份 README 中。

---

## 核心技术栈

- **应用框架**：Java 21、Spring Boot 3.5.9、MyBatis-Plus 3.5.9
- **存储与缓存**：MySQL 8（联合覆盖索引 / 唯一索引 / 事务）、Redis（`Cache-Aside` / `ZSET + Lua`）
- **消息中间件**：RocketMQ 5.x（`rocketmq-spring-boot-starter 2.3.0`）
- **排查与分析**：`EXPLAIN`、`jmap`、MAT（Memory Analyzer Tool）

---

## 整体架构与主流程

```mermaid
flowchart LR
    App["AI 应用 / 调用方 (如 Quick Video)"] -->|"1. X-Api-Key + model"| API["TokenController"]
    API -->|"2. Cache-Aside 查账户与规则"| Cache["RuleCacheService"]
    Cache <-->|"读取 / 延迟双删 + TTL 兜底"| Redis["Redis"]
    API -->|"3. ZSET + Lua 滑动窗口限流"| RL["RateLimitService"]
    RL <--> Redis

    App -->|"4. 推理完成发送消耗事件"| MQ["RocketMQ (quick-token-usage)"]
    MQ --> Consumer["BillingConsumer"]
    Consumer --> Billing["BillingService (@Transactional)"]
    Billing -->|"5a. INSERT IGNORE (uk_event_id)"| BillTable[("MySQL token_bill")]
    Billing -->|"5b. 乐观锁扣减余额"| AccTable[("MySQL token_account")]

    Admin["管理后台"] -->|"6. 多条件深分页 (覆盖索引 + 延迟关联)"| Query["BillQueryExportService"]
    Admin -->|"7. 流式 CSV 导出 (主键游标分批)"| Query
    Query --> BillTable
```

---

## 项目结构（每个文件只干一件事）

```text
QuickToken/
├── pom.xml
├── benchmark/
│   └── explain-compare.sql             # 百万级账单深分页 EXPLAIN 前后对比脚本
└── src/
    ├── main/resources/
    │   ├── application.yml             # 数据源、Redis、RocketMQ、限流与导出批次参数
    │   └── schema.sql                  # 建表 DDL、幂等唯一索引、联合覆盖索引与示例规则
    ├── main/java/com/jaeyann/quicktoken/
    │   ├── QuickTokenApplication.java  # 启动入口
    │   ├── model/Models.java           # 实体类、MQ 消息体与查询条件
    │   ├── mapper/Mappers.java         # 关键 SQL：INSERT IGNORE / 乐观锁 / 延迟关联 / 游标分批
    │   ├── service/
    │   │   ├── BillingService.java     # 异步记账幂等、事务原子性、乐观锁并发扣减
    │   │   ├── RuleCacheService.java   # Cache-Aside 读 + 更新延迟双删
    │   │   ├── RateLimitService.java   # Redis ZSET + Lua 原子性滑动窗口限流
    │   │   └── BillQueryExportService.java # 覆盖索引深分页 + 主键游标流式 CSV 导出
    │   ├── mq/BillingConsumer.java     # RocketMQ 消费者（maxReconsumeTimes = 3）
    │   └── web/TokenController.java    # REST API（校验、规则更新、查询、流式导出）
    └── test/java/com/jaeyann/quicktoken/service/
        └── QuickTokenCoreTest.java     # 幂等去重、乐观锁重试、游标流式导出单元测试
```

---

## 核心设计与我的思考

下面四个模块对应简历中的四条核心亮点。我尽量不重复八股文定义，而是写清楚：**当时面临什么问题、对比过哪些方案、为什么最终这么写、代码里有哪些容易忽略的坑，以及这套方案在什么规模下会失效。**

### 1. RocketMQ 异步记账：幂等、事务原子性与并发扣减

对应代码：[`BillingService.java`](src/main/java/com/jaeyann/quicktoken/service/BillingService.java)、[`BillingConsumer.java`](src/main/java/com/jaeyann/quicktoken/mq/BillingConsumer.java)、[`Mappers.java`](src/main/java/com/jaeyann/quicktoken/mapper/Mappers.java)

- **为什么要异步记账，而不是同步扣费？**
  AI 推理接口本身耗时较长且波动大。如果把流水落库和账户扣款强绑定在业务主链路里，一旦数据库出现短时抖动或同一账户行锁排队，就会直接放大调用延迟甚至拖垮上游应用。通过 RocketMQ 把记账解耦到消费端，既让主链路更轻，也能在流量突发时削峰。
- **核心时序：如何保证“不重复扣、不漏扣”？**
  RocketMQ 提供的是 *At-Least-Once*（至少一次）投递语义，网络抖动、消费者重启、Rebalance 都可能造成重复消费。在 `BillingService.consumeEvent` 中，我把两步包在同一个 `@Transactional` 本地事务里：
  1. **先写流水判定幂等**：利用 `token_bill.uk_event_id` 唯一索引执行 `INSERT IGNORE`。返回影响行数 `0`，说明该事件已经被处理过，直接幂等返回 `false` 并向 MQ 正常 ACK；返回 `1`，说明是首次消费，继续扣款。
  2. **再执行余额扣减**：在同一事务里通过 `deductWithOptimisticLock`（带 `version = #{version}` 且 `balance >= #{cost}`）更新账户余额。如果账户余额不足、被禁用或并发冲突耗尽重试次数，**抛出异常触发整个事务回滚**——刚才插入的流水也会一并回滚，这样 MQ 下次重投时仍能正常重新进入处理逻辑，不会出现“流水写了但钱没扣”的死账。
- **两个很容易被忽略的工程细节：**
  - **`INSERT IGNORE` 的隐患**：它不仅会吞掉幂等键冲突，还可能把某些非预期约束或类型警告静默降级。因此业务字段必须在进入前完成校验，且明确 `uk_event_id` 仅承载事件幂等语义。
  - **并发扣减方案取舍对比：**

| 方案 | 优点 | 代价 / 适用边界 | 本项目选择 |
| :--- | :--- | :--- | :--- |
| **乐观锁（`version`）+ 余额条件** | 无长事务行锁阻塞，逻辑透明，适合中低并发 | 同一热点账户瞬时并发高时，大量请求返回 0 行导致重试放大 DB 压力 | 当前采用（最多重试 3 次，耗尽交由 MQ 重试） |
| **纯条件更新（`balance >= cost`）** | 不依赖版本号字段，直接减少无谓的冲突重试 | 无法单独识别“余额已被其他业务修改”的版本语义，并发下仍争用同一行锁 | SQL 中已同时保留 `balance >= #{cost}` 防超扣兜底 |
| **Redis 预扣减 + 异步批量落库** | 抗极高并发热点账户吞吐最强 | 引入 Redis 与 MySQL 双写一致性、对账与故障恢复复杂度 | 留作高并发热点账户场景的演进方向 |

### 2. 百万级账单多条件筛选与深分页优化（`800ms → 60ms`）

对应代码：[`schema.sql`](src/main/resources/schema.sql)、[`Mappers.java`](src/main/java/com/jaeyann/quicktoken/mapper/Mappers.java)、[`BillQueryExportService.java`](src/main/java/com/jaeyann/quicktoken/service/BillQueryExportService.java)、[`explain-compare.sql`](benchmark/explain-compare.sql)

- **问题根因：**
  账单流水表造数至百万级后，带多条件筛选（`user_id`、`model`、时间范围）且偏移量达到 `50 万` 的分页查询耗时上升至约 `800ms`。通过 `EXPLAIN` 定位，瓶颈在于两处：
  1. 索引列顺序与 `WHERE + ORDER BY` 不匹配，引发多余扫描与 `Using filesort`；
  2. 直接 `SELECT * ... LIMIT 500000, 20` 会导致前 `50 万` 行也产生不必要的随机回表，随后立刻丢弃。
- **优化手段（两步走）：**
  1. 建立联合覆盖索引 `idx_bill_query (user_id, model, created_at, id)`，匹配高频等值条件（`user_id`、`model`）+ 范围/排序条件（`created_at`），并把主键 `id` 纳入索引尾端；
  2. **覆盖索引 + 延迟关联**：
     - 第 1 步（`pageIdsCovered`）：子查询只取 `id`，完全在二级索引树内完成跳过前 `50 万` 行的动作，不回表；
     - 第 2 步（`selectByIds`）：拿到当页 20 个主键后再按 `id IN (...)` 关联回表读取完整记录，把随机回表次数从 `500,020` 次压缩到 `20` 次。
  - 在偏移量 `50 万` 的测试场景下，查询耗时由 **`800ms` 降至 `60ms`**。
- **关键取舍：为什么分页不直接全换成游标分页？**
  坦诚地说，当偏移量涨到数百万甚至千万级时，即使只扫二级索引树也会随偏移量线性变慢，**纯性能最优解其实是游标分页（Seek / Keyset Pagination，例如 `WHERE (created_at, id) < (?, ?)`）**。但管理后台存在“人工按页码跳页核账”的交互需求，游标分页无法直接跳到第 N 页。因此我在项目里做了**按场景分层**：

| 场景 | 是否需要跳页 | 采用方案 | 原因 |
| :--- | :---: | :--- | :--- |
| 管理后台账单列表 | 是 | 联合覆盖索引 + 延迟关联 | 兼顾跳页交互与十万/百万级偏移查询性能 |
| 全量账单导出 / 批处理对账 | 否 | 主键游标分批（`WHERE id > lastId LIMIT batchSize`） | 恒定走主键范围扫描，偏移越大也不退化 |

### 3. 高频校验与计费规则查询：`Cache-Aside + 延迟双删` & `Redis ZSET + Lua` 限流

对应代码：[`RuleCacheService.java`](src/main/java/com/jaeyann/quicktoken/service/RuleCacheService.java)、[`RateLimitService.java`](src/main/java/com/jaeyann/quicktoken/service/RateLimitService.java)

#### （1）Cache-Aside + 延迟双删：划清一致性边界
- 每次 API 调用前都要校验 API Key 状态并查询模型单价，全量直打 MySQL 浪费连接池且延迟高，因此引入 Cache-Aside 缓存热点规则与账户信息。
- 更新计费规则时执行**延迟双删**：先删缓存 → 更新 DB → 后台调度器延迟 `500ms` 再删一次，用来缩短并发读写交错时“读请求把旧值回填进缓存”的不一致窗口。
- **必须认清的边界**：延迟双删**只能缓解、不能保证强一致**（比如慢查询耗时超过 `500ms`，或者进程恰好在延迟任务触发前重启导致第二次删除丢失）。所以我的处理原则是：
  1. 所有缓存统一设置 **TTL（默认 10 分钟）** 作为最终一致性兜底；
  2. **按数据敏感度分级**：计费规则与元数据可容忍短暂最终一致，走缓存读取；**真正的余额扣减与账单落库必须回源 MySQL 事务**，绝不信任缓存余额直接放行扣款。

#### （2）为什么限流选 `Redis ZSET + Lua` 滑动窗口？

| 限流算法 | 特点 | 局限 / 适用场景 |
| :--- | :--- | :--- |
| **固定窗口计数器** | 实现最简单、省内存 | 窗口交界处容易放过 2 倍突发流量 |
| **滑动窗口（本项目 `ZSET + Lua`）** | 精确统计最近 `windowMs` 内的真实请求数，平滑拦截临界突发 | 高 QPS + 长窗口下 ZSET 元素占用内存较高，需配合裁剪与 TTL |
| **令牌桶 / 漏桶** | 支持一定突发或恒定速率整形 | 若需严格统计单 Key 近 1 分钟请求上限，滑动窗口语义更直观 |

- **代码里的三个关键防坑细节：**
  1. **原子性**：把 `ZREMRANGEBYSCORE`（清理窗口外过期记录）→ `ZCARD`（统计当前请求数）→ `ZADD`（记录本次放行）→ `PEXPIRE`（续期防冷 Key 常驻内存）四步收进同一段 Lua 脚本，消除高并发竞态条件。
  2. **防止同毫秒请求被覆盖**：ZSET 的 member 唯一性要求不能只存时间戳 `now`；否则同一毫秒进来 10 个并发请求只会占 1 个位置，导致限流失效。代码中拼接了 **`now + ":" + UUID`** 保证唯一。
  3. **Redis 故障时的降级思考**：限流器不可用时，需要在 **Fail-Open**（放行保障核心调用可用，可叠加本地限流）和 **Fail-Closed**（拒绝请求防恶意刷爆外部模型费用）之间结合业务风险做显式开关，而不是让异常裸抛。

### 4. 全量账单导出 OOM 排查与流式改造（`480MB → 130MB`，未触发 Full GC）

对应代码：[`BillQueryExportService.java`](src/main/java/com/jaeyann/quicktoken/service/BillQueryExportService.java)、[`TokenController.java`](src/main/java/com/jaeyann/quicktoken/web/TokenController.java)

- **排查链路（而不是靠猜）：**
  1. 在 `-Xmx512m` 堆内存限制下模拟导出 `10 万` 条账单，复现内存快速逼近上限、GC 频繁乃至 OOM；
  2. 使用 `jmap` 抓取堆转储文件（Heap Dump）；
  3. 用 **MAT（Memory Analyzer Tool）** 查看 **Dominator Tree** 与引用链，确认根因是一次性将全量查询结果加载进 JVM 堆内存并累积导出缓冲对象。
- **改造方案（双管齐下）：**
  1. **查询侧**：弃用一次性全量查表，也弃用越往后越慢的 `LIMIT offset, size`，改用**主键游标分批扫描**（`WHERE id > #{lastId} ORDER BY id ASC LIMIT #{limit}`），默认每批 `2000` 条，堆内任意时刻只驻留单批数据；
  2. **写入侧**：结合 Spring `StreamingResponseBody` 与 `BufferedWriter`，每读完一批立即写入 HTTP 响应流并 `flush()`，让旧批次对象尽快在 Young GC 阶段回收。
- **效果**：在 `512MB` 堆内存限制下导出 `10 万` 条账单，堆内存峰值由 **`480MB` 降至 `130MB`**，且优化后**未触发 Full GC**。
- **如果数据量再涨 10 倍怎么办？**
  同步 HTTP 流式导出仍会长时间占用网络连接和 Web 工作线程；当单次导出达到百万行级以上，更合理的架构是改为**异步导出任务**：接口受理返回任务 ID → 后台分批流式生成文件并上传对象存储（如 MinIO）→ 用户通过带签名的临时链接下载。

---

## 对外 API 一览

| 方法 | 路径 | 说明 |
| :--- | :--- | :--- |
| `GET` | `/api/v1/auth/check?model=...` | 携带 `X-Api-Key` 请求头，执行账户校验、`ZSET + Lua` 限流及计费规则就绪检查 |
| `PUT` | `/api/v1/pricing` | 更新多模型差异化计费规则（触发 `Cache-Aside` 延迟双删） |
| `GET` | `/api/v1/bills` | 多条件筛选 + 覆盖索引与延迟关联深分页查询（`userId`/`model`/`startTime`/`endTime`/`page`/`size`） |
| `GET` | `/api/v1/bills/export` | 主键游标分批 + 流式 CSV 导出（`StreamingResponseBody`） |

---

## 关键指标与测试口径

| 优化场景 | 优化前 | 优化后 | 测试条件与说明 |
| :--- | :---: | :---: | :--- |
| 百万级账单多条件深分页（偏移量 `50 万`） | `~800ms` | `~60ms` | 联合覆盖索引 `idx_bill_query` + 延迟关联，对比 SQL 见 [`benchmark/explain-compare.sql`](benchmark/explain-compare.sql) |
| `10 万` 条账单全量导出堆内存峰值 | `~480MB` | `~130MB` | `-Xmx512m` 堆内存限制，主键游标分批 + 流式导出，优化后未触发 Full GC |


---

## 快速开始

```bash
# 1. 初始化 MySQL 数据库、表结构与示例模型单价
mysql -u root -p < src/main/resources/schema.sql

# 2. 通过环境变量配置数据库连接、Redis 与 RocketMQ（勿将真实密码提交进仓库）
# DB_URL / DB_USERNAME / DB_PASSWORD / REDIS_HOST / REDIS_PASSWORD / ROCKETMQ_NAME_SERVER

# 3. 启动服务（默认端口 8090）
mvn spring-boot:run
```

---

## 与 Quick Video 的关系

`Quick Video` 聚焦长视频多模态理解与 Agent 工作流，`Quick Token` 负责模型调用侧的**额度管控、限流防刷与成本核算**。两者解耦后，计费系统可以独立演进，也能平滑复用到其他接入大模型 API 的应用。

---

## 已知局限与下一步演进

1. **周期性离线对账**：异步记账依靠幂等键和事务保证单条准确，但工程闭环还需要定时对账任务，核验 `SUM(token_bill.cost)` 与 `token_account` 累计扣减额度是否一致。
2. **热点账户并发优化**：极高并发下同一 API Key 集中扣费会使乐观锁冲突加剧，下一步可评估 Redis 预扣减 + 定时/异步批量落库。
3. **百万行级导出异步化**：当前流式导出适合十万级场景；更大数据量应转为异步导出任务 + 对象存储下载。
4. **单表膨胀与冷热归档**：账单表持续增长至千万级后，可结合按月分区或冷热归档策略控制在线表与索引体积，并补齐完整压测报告与 `EXPLAIN` 实测截图。
