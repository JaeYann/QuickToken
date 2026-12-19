# Quick Video（DOVideo-AI）— 长视频多模态理解助手

一款面向长视频内容理解与分析的 **Video Agent** 平台。上传长视频并提出分析目标后，系统异步提取语音与画面文字并按时间轴融合，通过受控的 **Planner → Executor → Critic** 闭环生成带时间戳证据的结构化结论（支持通用、学习、审查、创作四种模式），并支持围绕同一视频继续追问与溯源核对。

> 配套计费底座：[Quick Token — 计费与账单管理系统](https://github.com/JaeYann/QuickToken)（可将模型调用的 Token 计费、额度扣减与限流解耦为独立服务）。

---

## 核心技术栈

| 层次 | 技术与版本 | 用途 |
| :--- | :--- | :--- |
| 前端工作台 | Vue 3、Vite、SSE、Marked | 分片上传、任务管理、实时阶段推送、安全 Markdown 渲染 |
| 后端 API | Java 21、Spring Boot 3.5.9、Undertow、MyBatis-Plus 3.5.9、Flyway | 鉴权、媒体管理、任务调度与数据库迁移 |
| 异步与协调 | RocketMQ 5.3.4（starter 2.3.0）、Redis 7.4、Redisson 3.52.0 | 异步削峰、分布式锁、限流、Checkpoint 缓存与消费幂等 |
| 存储与检索 | MySQL 8、MinIO 8.6.0、Qdrant | 业务与 Checkpoint 持久化、视频/证据帧对象存储、向量召回 |
| 媒体与 AI | FFmpeg / FFprobe、Tesseract（`chi_sim` + `eng`）、LangChain4j 1.16.3 | 音轨切片、场景抽帧、OCR、Agent 推理与 Embedding |
| 工程治理 | Spotless（Google Java Format）、Prettier、ArchUnit 1.5.1 | 代码格式、4 条分层架构规则与回归测试 |

---

## 系统主流程

```mermaid
sequenceDiagram
    autonumber
    actor User as 用户
    participant Web as Vue 3 工作台
    participant API as Spring Boot API
    participant MinIO as MinIO
    participant MQ as RocketMQ
    participant Worker as VideoAnalysisConsumer
    participant Ctx as VideoContextService
    participant Ret as VideoEvidenceRetrievalService
    participant Agent as AgentLoopService
    participant Store as MySQL + Redis + Qdrant

    User->>Web: 选择长视频（5MB 分片）
    Web->>API: 分片上传（Redisson 读锁并发 + SHA-256 校验）
    API->>MinIO: 写入分片，合并时加写锁并校验总指纹
    User->>API: 提交分析目标与模式（可选自动路由）
    API->>Store: Lua 原子双计数器限流 + 创建任务记录
    API->>MQ: 投递 AnalysisTaskMsg
    API-->>Web: 立即返回（202 Accepted）

    MQ->>Worker: 异步消费（maxReconsumeTimes=2）
    Worker->>Store: 检查幂等锁、内容哈希复用与 Checkpoint
    par 语音分支（asrExecutor）
        Worker->>Ctx: 音频 60s 分段 + ASR
    and 视觉分支（ocrExecutor）
        Worker->>Ctx: FFmpeg scene>0.35 抽帧 + 30s 保底 + dHash 去重 + OCR
    end
    Ctx->>Store: 按 60s 时间窗合并 VideoSegment 并记录 Coverage

    Worker->>Ret: 5 分钟分块摘要/关键词/Embedding + Qdrant 索引
    Ret-->>Agent: Embedding + BM25（文本/OCR）→ RRF 融合 → Rerank 精排
    loop 最多 2 轮且 Critic 未通过
        Agent->>Agent: Planner → Executor（草稿落盘）→ Critic（原始片段反查引用）
        Agent->>Ret: 缺失证据时定向补检
    end
    User->>API: 多轮追问（静态前缀前置 + Prefix Cache）
    API->>Agent: MCP 工具协同（search_video_evidence / get_video_segment / verify_evidence_quote）
    Agent->>Store: 持久化最终结果与 Checkpoint
    Worker-->>Web: SSE 推送阶段变化与结果
```

---

## 核心设计与我的思考

相比罗列功能，这一节记录源码里几个关键的工程取舍——**为什么这么做、挡住了哪些并发或失败场景、以及还有哪些边界没有彻底解决**。

### 1. 受控 `Planner → Executor → Critic` 闭环与细粒度 Checkpoint

对应实现：`AgentLoopService.java`、`AgentCheckpointService.java`、`ModeRouter.java`

- **为什么必须给 Agent 加“硬预算”？**
  无边界的 Agent 循环在长视频场景下很容易因为模型反复挑刺而烧干 Token 和时间。因此 `AgentLoopService` 同时约束了四个维度的终止预算：`max-rounds=2`、`max-duration-ms=120000`、`max-estimated-tokens=50000`、`max-estimated-cost`（可选），并在每步前后检查剩余 deadline。
- **为什么把 Checkpoint 细拆到 Planner / Executor 草稿 / Critic 状态？**
  - **Executor 草稿先落盘再调 Critic**：如果 MQ 在 Critic 阶段超时重试，重启后可直接命中 `criticCheckpointResumes`，从校验继续，避免重新生成整份结构化产物。
  - **防脏复用（`coverage.version()`）**：如果视频之前是降级上下文（例如 OCR 分支失败），重新补跑出完整上下文后，`coverage.version()` 会变化，旧版 Critic 状态会被主动丢弃，防止把残缺证据的结论当成终态复用。
  - **终态有效性兜底**：命中终态 Checkpoint 时仍会检查 Plan 结构、模式必填 Section 与证据边界，不合规时自动修复而非直接返回坏结果。
- **为什么 Critic 校验要回到 `source`（原始片段）？**
  检索阶段返回的 `relevantContext` 经过了裁剪，可能截断限定从句，导致 Critic 误判引用或漏检幻觉。所以在 `enforceEvidenceBounds` 里会拿回未裁剪的原始 `VideoSegment` 校验引用文本与时间戳，并拦截“Critic 声称 `passed=true` 但其实填了 `missingRequirements` / `unsupportedClaims`”的自相矛盾输出。
- **取舍**：两轮上限保证成本可控，但也意味着极复杂的长视频问题在第二轮仍未通过时，只能带着 warning 返回结果（标记 `ANALYSIS_COMPLETED_WITH_WARNINGS`）交由用户核对。

### 2. 并行多模态 `VideoContext`、资源预算与并发清理

对应实现：`VideoContextService.java`、`ThreadPoolConfig.java`、`MediaProcessRunner.java`、`MediaWorkspaceBudget.java`

- **为什么抽帧要“场景变化 + 30s 保底 + dHash 去重 + 动态帧预算”？**
  - 只按固定间隔抽帧会漏掉快速切换的 PPT/代码板书；只靠场景变化（`gt(scene,0.35)`）又会在讲师长时间停留在同一页静态板书时什么都不抽，所以加了 `30s` 保底采样。
  - 高剪辑视频不能无限抽帧挤爆磁盘和 OCR 时间，因此通过 `MediaWorkspaceBudget` 按**视频时长 + 临时目录可用空间**动态分配 `frameLimit`，并把最小抽帧间隔均匀摊开到整条视频。
  - 在 FFmpeg 命令中使用 `-fps_mode vfr` 而不是已弃用的 `-vsync`（后者在 FFmpeg 8+ 中已移除会导致直接报错）。
  - OCR 前计算 `9×8` 灰度差分哈希（`differenceHash`），与上一张**成功识别出非空文本**的画面汉明距离 `≤ 5` 时跳过，减少重复识别开销。
- **并发与取消时最容易踩的两个坑：**
  1. **队列中被取消的 `Future` 不会执行 `callable` 的 `finally`**：直接用 `CountDownLatch.await()` 会死等。因此封装了 `BranchTask`（继承 `FutureTask`），用 `AtomicBoolean claimed` 保证 `run()` 与 `cancel()` 恰好有一次触发 `finished.countDown()`。
  2. **超时取消时子线程可能还在读临时文件**：如果主线程立刻删除 `workDir` 会引发 IO 冲突。当前策略是取消后先等待最多 10 秒；若分支仍未退出，则启动虚拟线程异步等待 `branchesFinished.await()`，完成后再清理临时目录、已上传的证据帧并归还 `MediaWorkspaceBudget` 租约。
- **隔离线程池与单实例容量控制：**
  `ThreadPoolConfig` 为导入、AI 任务、ASR、OCR、模型调用划分了 5 个独立的有界线程池（`allowCoreThreadTimeOut=true` + `AbortPolicy` + `RunContext.wrap(TraceScope.wrap(task))` 传递链路与运行上下文）。原生媒体工具统一收口到 `MediaProcessRunner`，默认最多并发 2 个进程、单进程线程预算为 1，宁可排队（超 30 秒返回 503 繁忙）也不让并发把单机打死。
- **单路失败容错与增量复用：**
  语音与画面通过 `Coverage` 分别标记 `COMPLETE / PARTIAL / RETRYABLE / NO_STREAM / REJECTED`。只有单路失败时仍带着另一半信息继续分析；下次重试时若 `asr` 或 `ocr` 分支已完整，直接复用既有结果，只补跑缺失分支。

### 3. 多模态混合检索：`Embedding + BM25` 双路召回、`RRF` 融合与 `Rerank` 精排

对应实现：`HybridRetrievalRanker.java`、`EvidenceReranker.java`、`VideoEvidenceRetrievalService.java`、`VideoChunkingService.java`、`QdrantVectorStore.java`

- **为什么要多路召回 + RRF + Rerank，而不是只靠单一向量检索？**
  - **Embedding 语义召回**（优先 Qdrant，不可用时回退内存余弦）：解决同义改写和口语提问，但对代码变量名、函数名、报错码容易失准。
  - **Okapi BM25 词法召回**（`k1=1.5`、`b=0.75`，中英文混合分词：英文/数字保留标识符，中文 2-gram）：分别针对**综合文本**（摘要/关键词/ASR/OCR）和**视觉 OCR**（PPT/板书）建排名，且**严格过滤零分文档**避免无关切片污染融合结果。
  - **RRF（倒数排名融合，`k=60`）**：`score(d) = Σ 1 / (60 + rank)`，每路去重后按名次融合，避免向量相似度与 BM25 分数量纲不一致导致需要人工调权。
  - **Rerank 精排（`EvidenceReranker`）**：对 RRF 融合后的候选（Top 6）做二次精排取 Top 3。支持配置 `ai.rerank.enabled=true` 调用远程兼容 `/v1/rerank`（如 `BAAI/bge-reranker-v2-m3`）；未启用或远程异常时自动降级到本地跨通道精排（结合粗排分、查询词覆盖率与连续短语命中加分）。
- **两级检索与降级容错：**
  先按 5 分钟窗口生成 `VideoChunk`，再定位原始 60s `VideoSegment`（展示时标记 `ASR` / `OCR` / `ASR+OCR`）。Qdrant、Embedding、意图规划或远程 Rerank 任一环故障时，均自动降级，不拖垮主分析链路。
- **性能治理中的一个真实改进：**
  `VideoChunkingService` 最初对每个 5 分钟窗口重新遍历全部片段，空白时间跨度也会空转。改为排序后单游标扫描后，分区扫描复杂度从 `O(窗口数 × 片段数)` 降为 `O(片段数)`（整体排序 `O(n log n)`）。

### 4. 静态上下文前置策略（Prefix Cache 优化）与 MCP 工具协同调度

对应实现：`PrefixCachePromptBuilder.java`、`McpToolRegistry.java`、`VideoMcpToolServer.java`、`AiService.java`、`DeepSeekUtils.java`

- **静态上下文前置（`PrefixCachePromptBuilder`）：**
  多轮追问时，把跨轮保持不变的静态内容（`System 规则` + `原始分析目标` + `视频基础分析摘要`）严格前置并规范化换行，保证字节级稳定；把每轮都会变的动态内容（`历史对话` + `本轮工具检索证据` + `当前追问`）放在后缀，防止动态 RAG 召回片段插在前面击穿模型侧 Prefix Cache。每次构建计算前缀 `SHA-256` 指纹并上报 `prefixCacheLocalReuseHits` / `prefixCacheLocalReuseMisses`（注：此指标统计客户端前缀字节级复用情况，实际缓存计费命中以模型服务商返回的 cached tokens 为准）。
- **MCP 工具协同调度（`McpToolRegistry` + `VideoMcpToolServer`）：**
  将现有视频分析能力以标准 MCP `tools/list` / `tools/call` 协议封装为三个受控工具并自动导出为 LangChain4j `ToolSpecification`：
  1. `search_video_evidence`：调用多模态混合检索（Embedding + BM25 + RRF + Rerank）；
  2. `get_video_segment`：按毫秒区间读取原始 ASR、OCR 与证据帧路径；
  3. `verify_evidence_quote`：调用 `EvidenceVerificationService` 核验引文与时间戳是否真实存在于原始视频上下文。
  注册表负责工具白名单与 JSON Schema 必填参数校验，防止模型幻觉调用未授权工具；`DeepSeekUtils.chatWithTools` 通过工具名路由至 `McpToolRegistry`，受总轮次和调用次数上限约束。

### 5. 分片上传读写锁、双层限流与 RocketMQ 幂等消费

对应实现：`ChunkUploadService.java`、`AnalysisDispatchService.java`、`VideoAnalysisConsumer.java`

- **分片上传为什么用 Redisson 读写锁？**
  前端按 5MB 分片（上限 410 片 / 2GB）。并发上传多个分片之间互不冲突，因此 `uploadChunk` 拿**读锁**并发执行；`complete` 合并文件时拿**写锁**与上传互斥，并校验每个分片的 `SHA-256` 以及最终合并文件的总大小与指纹。此外在锁前后二次检查 `completedUpload`，防止合并完成后因响应丢失而重传的“晚到分片”重新创建临时对象。
- **Redis Lua 双计数器原子限流（Hash Tag）：**
  提交分析与追问共用同一套配额（单用户 `5 次/分`、全局 `30 次/分`）。Key 使用 `limit:{ai}:user:{userId}` 和 `limit:{ai}:global`，通过共同的 Hash Tag `{ai}` 保证集群模式下落在同一分片；Lua 脚本**先同时检查两个计数器，再一起递增**，避免用户已超限却误扣全局配额（或反之）。限流器本身异常时返回 503（Fail-Closed），守住外部模型费用护栏。
- **RocketMQ 消费幂等与重试上限对齐：**
  - 任务键统一包含 `媒体 ID + 目标摘要 + 分析模式`，避免同一视频的不同分析模式互相串键。
  - 若不同用户/记录上传了相同内容哈希的视频，通过 `contentLock` 协调共享锁复用已完成结果，避免重复转写和推理。
  - `@RocketMQMessageListener(maxReconsumeTimes = 2)` 与应用侧 `MAX_DELIVERY_ATTEMPTS = 3` 显式对齐（2 次重投 = 最多 3 次投递），防止异常发生在 Redis 计数前导致退回 RocketMQ 默认 16 次重投空转。

---

## 已有实测与验证记录

以下结果直接来自仓库 `docs/performance-review-2026-11-22.md` 中的真实记录：

| 验证项 | 结果与说明 |
| :--- | :--- |
| 分块局部微基准（合成 60 小时时间轴） | 3,600 个乱序 1 分钟片段、720 个窗口，预热 4 轮、交替执行 9 轮取中位：`24.419ms → 11.916ms`（减少约 `51.2%`，不含模型/网络/DB 耗时） |
| 并发分块共享锁回归 | 双线程并发请求同媒体分块，验证摘要构建、持久化与索引各只执行 1 次 |
| 前端列表渲染隔离（`MediaCard.vue`） | 挂载 1,000 张卡片，10 次无关父组件更新后总渲染次数保持 1,000 |
| 自动化测试与架构检查 | 本地 129 项通过：后端 48（含 4 条 ArchUnit 架构规则）、网页 27、扩展 54 |
| 单机资源预算 | 默认单实例 `ANALYSIS_WORKER_CONCURRENCY=2`、`MEDIA_MAX_PROCESSES=2`、`MEDIA_PROCESS_THREADS=1` |

---

## 目录结构

```text
DOVideo-AI
├── client/          # Vue 3 工作台（支持 ?demo 免后端预览）
├── server/          # Spring Boot 3.5.9 API 与 Video Agent
├── extension/       # Chrome 侧栏扩展与回归测试
├── docs/            # 设计文档、性能与可靠性审查记录、截图
├── scripts/         # 本地启动脚本（dev-up.sh）
├── rocketmq/        # Broker 配置
├── docker-compose.yml
└── .env.example     # 本地环境变量模板（切勿提交真实密钥）
```

---

## 快速开始

### 环境要求
- JDK 21、Node.js 22.12+、Docker Compose v2
- `ffmpeg` / `ffprobe`、`tesseract`（需包含 `chi_sim` 与 `eng` 语言包）

### 启动步骤

```bash
# 1. 复制配置模板并替换密码与 API Key
cp .env.example .env

# 2. 启动 MySQL / Redis / MinIO / Qdrant / RocketMQ（可选 QDRANT_ENABLED=false）
./scripts/dev-up.sh

# 3. 启动后端（默认 http://localhost:9090，健康检查 /health）
set -a && source .env && set +a
cd server && ./mvnw spring-boot:run

# 4. 启动前端（默认 http://localhost:5173，免后端预览加 ?demo）
cd ../client && npm ci && npm run dev
```

Windows PowerShell 下请按 `.env` 中的变量手动注入环境变量后分别在 `server/` 和 `client/` 启动。

---

## 已知局限与下一步演进

以下问题在当前实现中仍然存在，也是后续计划优先推进的方向：

1. **混合检索精细化调参**：支持远程 `/v1/rerank` 与本地精排双通道，后续可按业务视频类型细分不同通道的候选数量与 RRF 平滑常数 `k`。
2. **多轮前缀缓存策略扩展**：当前已落地静态前缀前置与 `SHA-256` 前缀复用追踪，后续可将前缀缓存结构推广至 Planner/Executor 阶段与长对话窗口裁剪。
3. **跨存储恰好一次语义**：目前 MySQL、Redis、MinIO 与 RocketMQ 之间依赖事务 + 锁 + 幂等键 + 失败重试达到最终可用，并未宣称跨存储全局恰好一次；删除任务与在途消费之间的极端竞态仍需进一步收敛。
4. **独立 MCP Server 传输层**：当前 `McpToolRegistry` / `VideoMcpToolServer` 提供进程内 MCP `tools/list`、`tools/call` 协议适配，后续可扩展 stdio / HTTP SSE 传输层供外部 MCP 客户端直接接入。
