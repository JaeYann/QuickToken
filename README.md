# Quick Token

服务于 [Quick Video](https://github.com/JaeYann/QuickVideo) 等 AI 应用的轻量级 Token 计费与账单管理系统。聚焦四个核心问题：API Key 校验与限流、RocketMQ 异步记账与并发扣减、百万级账单深分页优化、以及防 OOM 流式导出，未堆砌周边 CRUD。

---

## 技术栈

Java 21 · Spring Boot 3.5.9 · MyBatis-Plus 3.5.9 · MySQL 8 · Redis（Lua）· RocketMQ

---

## 架构与数据流

```mermaid
flowchart LR
    App["AI 应用 (如 Quick Video)"] -->|"X-Api-Key + model"| API["TokenController"]
    API -->|"查询账户与计费规则"| Cache["RuleCacheService"]
    Cache <-->|"Cache-Aside / 延迟双删"| Redis["Redis"]
    API -->|"滑动窗口限流"| RL["RateLimitService"]
    RL <--> Redis

    App -->|"发送消耗事件"| MQ["RocketMQ (quick-token-usage)"]
    MQ --> Consumer["BillingConsumer"]
    Consumer --> Billing["BillingService (@Transactional)"]
    Billing -->|"INSERT IGNORE (uk_event_id)"| Bill[("token_bill")]
    Billing -->|"乐观锁扣减余额"| Acc[("token_account")]

    Admin["管理后台"] -->|"覆盖索引 + 延迟关联"| Query["BillQueryExportService"]
    Admin -->|"主键游标分批 + 流式 CSV"| Query
    Query --> Bill
```

---

## 目录结构

```text
QuickToken/
├── pom.xml
├── benchmark/explain-compare.sql          # 深分页优化前后 EXPLAIN 对比 SQL
└── src/
    ├── main/resources/
    │   ├── application.yml                # 数据源、Redis、RocketMQ、限流与导出配置
    │   └── schema.sql                     # 表结构、uk_event_id 唯一索引、idx_bill_query 覆盖索引
    ├── main/java/com/jaeyann/quicktoken/
    │   ├── QuickTokenApplication.java     # 启动入口
    │   ├── model/Models.java              # 实体、MQ 事件与查询条件
    │   ├── mapper/Mappers.java            # 幂等写入、乐观锁、延迟关联与游标分批 SQL
    │   ├── service/
    │   │   ├── BillingService.java        # 异步记账幂等、事务与乐观锁扣减
    │   │   ├── RuleCacheService.java      # Cache-Aside 读 + 更新延迟双删
    │   │   ├── RateLimitService.java      # Redis ZSET + Lua 滑动窗口限流
    │   │   └── BillQueryExportService.java # 深分页查询与主键游标流式导出
    │   ├── mq/BillingConsumer.java        # RocketMQ 消费者
    │   └── web/TokenController.java       # REST 接口
    └── test/java/com/jaeyann/quicktoken/service/
        └── QuickTokenCoreTest.java        # 核心单元测试
```

---

## 核心设计与取舍

### 1. RocketMQ 异步记账：幂等、事务与乐观锁

相关文件：`BillingService.java`、`BillingConsumer.java`、`Mappers.java`

大模型调用本身耗时较长，若将流水落库与额度扣减放在主请求链路中，数据库抖动或账户行锁争用会直接拉长上游响应时间。因此模型调用完成后投递事件至 RocketMQ，由消费端异步记账。

针对 RocketMQ 至少一次投递可能带来的重复消费，消费逻辑在同一个 `@Transactional` 本地事务内分两步完成：

1. 利用 `token_bill.uk_event_id` 唯一索引执行 `INSERT IGNORE`。影响行数为 `0` 表示重复事件，直接返回 `false` 并向 MQ ACK；为 `1` 时继续扣款。
2. 执行 `deductWithOptimisticLock`，SQL 同时约束 `version = #{version}` 与 `balance >= #{cost}`。若余额不足、账户禁用或并发冲突达到重试上限（3 次），抛出异常触发事务整体回滚，已插入的流水同步回滚，后续 MQ 重投仍可正常进入处理逻辑。

实现上的两点权衡：
- `INSERT IGNORE` 可能同时忽略非幂等键类的约束告警，因此字段有效性校验必须在入库前完成，`uk_event_id` 仅承担事件幂等语义。
- 高频热点账户在瞬时并发下会出现较高的乐观锁冲突率，重试会增加数据库压力。当前场景下通过有限次重试加 MQ 重投处理；并发继续上升时，应演进为 Redis 预扣减并定时异步合批落库。

### 2. 百万级账单深分页（800ms → 60ms）

相关文件：`schema.sql`、`Mappers.java`、`BillQueryExportService.java`、`benchmark/explain-compare.sql`

账单表达到百万级后，带 `user_id`、`model`、时间范围筛选且偏移量 `50 万` 的分页查询耗时约 `800ms`。通过 `EXPLAIN` 分析，主要瓶颈在于索引顺序与过滤排序条件不匹配，以及 `SELECT * ... LIMIT 500000, 20` 造成大量无效回表。

优化采用**联合覆盖索引 + 延迟关联**：
- 创建 `idx_bill_query (user_id, model, created_at, id)`，将等值字段前置、范围与排序字段在后，并将主键 `id` 纳入索引。
- `pageIdsCovered` 子查询仅扫描二级索引跳过前 `50 万` 行，取出当页 20 个 `id`，不回表。
- `selectByIds` 按这 20 个主键回表读取完整记录，将回表次数降至 20 次。

优化后，偏移量 `50 万` 的查询耗时从 `800ms` 降至 `60ms`。

当偏移量增长至数百万级时，单纯扫描二级索引树仍会线性变慢。纯性能上游标分页（按 `(created_at, id)` 向后翻页）更优，但管理后台需要支持按页码跳页核账，因此按场景区分：
- 后台分页列表：联合覆盖索引 + 延迟关联，兼顾跳页交互与查询性能。
- 导出与批处理：无需跳页，统一使用主键游标 `WHERE id > lastId ORDER BY id LIMIT batchSize`。

### 3. 缓存一致性与 Redis ZSET + Lua 限流

相关文件：`RuleCacheService.java`、`RateLimitService.java`

**Cache-Aside + 延迟双删**：高频校验与单价查询走 Redis 缓存，规则更新时执行“先删缓存 → 更新 DB → 延迟 `500ms` 再删一次”，以缩短并发读写下旧值回填缓存的时间窗口。延迟双删本身无法保证强一致（慢查询超时或进程重启丢失延迟任务仍可能产生短暂脏读），因此所有缓存设置 `10 分钟` TTL 兜底，并且仅对单价和元数据走缓存，实际扣款始终以 MySQL 事务数据为准。

**滑动窗口限流**：固定窗口在边界处可能放过两倍突发流量，因此选用滑动窗口。Lua 脚本将 `ZREMRANGEBYSCORE`、`ZCARD`、`ZADD`、`PEXPIRE` 合并为原子操作，避免并发竞态。由于 ZSET 的 member 需保持唯一，成员值采用 `now + ":" + UUID`，防止同一毫秒内的并发请求互相覆盖导致计数偏低。生产接入时还应明确 Redis 异常下的降级策略（Fail-Open 配合本地限流，或 Fail-Closed 优先控费）。

### 4. 全量账单导出 OOM 排查与流式改造（480MB → 130MB，无 Full GC）

相关文件：`BillQueryExportService.java`、`TokenController.java`

在 `-Xmx512m` 堆内存下导出 `10 万` 条账单时，堆内存峰值逼近 `480MB` 并触发频繁 GC 乃至 OOM。通过 `jmap` 抓取 Heap Dump 并使用 MAT 分析 Dominator Tree，确认根因在于一次性加载全量结果集并在堆内构建完整导出内容。

改造方案分为两步：
1. **游标分批查询**：放弃深 `LIMIT` 偏移，改用主键游标 `WHERE id > lastId ORDER BY id LIMIT 2000`，控制单批驻留堆内存的数据量。
2. **流式写入**：基于 Spring `StreamingResponseBody` 与 `BufferedWriter`，每批写完立即 `flush()`，让已完成批次的对象及时在 Young GC 中回收。

相同 `512MB` 堆内存导出 `10 万` 条账单，峰值降至 `130MB`，未触发 Full GC。数据量进一步达到百万行级时，应转为异步导出任务（后台生成文件上传对象存储，前端通过下载链接获取），避免同步 HTTP 长连接占用工作线程。

---

## 接口说明

| 方法 | 路径 | 说明 |
| :--- | :--- | :--- |
| `GET` | `/api/v1/auth/check?model=...` | 携带 `X-Api-Key`，执行账户校验、限流检查与计费规则就绪判断 |
| `PUT` | `/api/v1/pricing` | 更新模型计费规则（触发延迟双删） |
| `GET` | `/api/v1/bills` | 多条件筛选与覆盖索引延迟关联分页 |
| `GET` | `/api/v1/bills/export` | 主键游标分批与流式 CSV 导出 |

---

## 优化对比

| 场景 | 优化前 | 优化后 | 测试条件 |
| :--- | :---: | :---: | :--- |
| 百万级账单深分页（偏移 50 万） | `~800ms` | `~60ms` | 联合覆盖索引 + 延迟关联 |
| 10 万条账单导出堆内存峰值 | `~480MB` | `~130MB` | `-Xmx512m`，游标分批 + 流式 CSV，无 Full GC |

---

## 启动方式

```bash
# 1. 初始化库表与示例计费规则
mysql -u root -p < src/main/resources/schema.sql

# 2. 通过环境变量配置 DB_URL / DB_USERNAME / DB_PASSWORD / REDIS_HOST / REDIS_PASSWORD / ROCKETMQ_NAME_SERVER

# 3. 启动服务（默认端口 8090）
mvn spring-boot:run
```

---

## 已知局限与后续方向

- 缺少周期性离线对账任务，用于核验 `SUM(token_bill.cost)` 与账户累计扣减额是否一致。
- 极端热点账户并发扣费场景可演进为 Redis 预扣减 + 异步批量落库。
- 百万行级以上导出需改为异步任务 + 对象存储下载。
- 账单表达到千万级后可结合按月分区与冷热归档控制在线表体积。
