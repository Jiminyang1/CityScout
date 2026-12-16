# CityScout - 本地商铺与秒杀券系统

## 项目概览

Spring Boot + Redis + Kafka + MySQL 秒杀系统，带 React + Vite + TypeScript 桌面 Web 前端。当前前端只覆盖第一阶段消费者闭环：登录、浏览商铺、查看券、秒杀下单、订单状态、模拟支付和取消订单。

## 架构

```
用户 Web → Vite dev server(5173) 或 nginx Gateway(8080)
          │
          ├─ Gateway: IP 粗限流 /api/user/code, /api/user/login, /api/voucher-order/, /api/*
          ↓
                                                ┌──────────────────────┐
用户请求 → Controller ─┬─ Lua 原子(扣库存+pending Hash) ─┐                │
                       │                                  │                │
                       └─→ 立即返回 orderId            Kafka order.created │
                                                          │                │
                                                          ↓                │
                                          Consumer (并发=8, 幂等落库)      │
                                                          │                │
                                              ┌───────────┴─────────────┐  │
                                          成功                 业务失败  │
                                              ↓          (首次+3次重试) ↓ │
                                  事务: INSERT + stock-1            DLT topic
                                  (DB/Redis 暂时不可用：指数退避重试，不进 DLT)
                                  afterCommit: 清 pending                ↓ │
                                                                    DLT Consumer
                                                                    └─ tb_order_failed
                                                                    └─ Redis release
                                                                            ↑
                                                              定时扫 pending 索引
                                                              ┌─→ DB 有 → 清 pending
                                                              ├─→ failed 有 → 释放
                                                              ├─→ DLT fence 在 → 跳过
                                                              └─→ 都没有 → 重投 Kafka
                                                                 (pending 丢了用 member 里的 userId)
                                                                 重投/fence 后推迟 score，按次数指数退避
                                              OrderReconcilerService (60s/轮)
```

仓库内可共享的架构说明以 `README.md` 为准。

## 本地文件约定

- `docs/` 是本机交互式教学手册（`docs/index.html` 首页，`docs/chapters/NN-*.html` 各章，`docs/assets/hb.css` + `hb.js` 共享组件），已通过 `.git/info/exclude` 忽略；可以阅读参考，但不要 `git add`、不要提交，也不要假设其他开发者或 agent 一定有这个目录。
- 改了秒杀链路、Redis key、Kafka 配置、表结构等行为时，如果本机有 `docs/`，顺手更新对应章节里的代码摘录。

## 核心组件

- **Frontend** `frontend/` — React + Vite + TS 桌面 Web，Vite proxy 将 `/api` 转到 `http://localhost:8081`
- **Gateway** `gateway/nginx.conf` — Docker demo 入口，监听 `8080`，对登录、验证码、订单和普通 API 做 IP 粗限流，超出返回 429
- **Redis Lua** `seckill.lua` — 原子完成：校验秒杀时间窗（`seckill:meta`）、校验一人一单、校验库存、扣库存+加 user、写 pending Hash + index ZSET。pending 是 Redis 侧 outbox 凭证；重复释放通过 `seckill:released:{orderId}` 做 7 天幂等保护。
- **Producer** — `kafkaTemplate.send()` fire-and-forget（不调 `.get()`），失败不补偿，依赖 reconciler
- **Consumer** — 幂等落库（INSERT + stock 扣减）。业务失败 → 首次 + 3 次重试 → DLT；DB/Redis 暂时不可用（`TransientFailures` 判定）→ 指数退避 1s→30s、默认不设上限，等依赖恢复，不进 DLT
- **DLT Consumer** `OrderDltConsumer` — 落 `tb_order_failed` + 调用 release Lua 释放 Redis 名额
- **Reconciler** `OrderReconcilerService` — 60s 定时扫描 pending index，四分支自愈（清理 / 释放 / fence 跳过 / 重投）；重投后用 `ZADD XX` 把 score 推后（60s 起翻倍、封顶 600s，`app.reconciler.republish-backoff-*`），fence 分支推后 60s，防止消费积压时每轮重复重投、也防止卡住的 member 占住队头；pending Hash 丢失时用 index member 里的 userId 重投或强制释放（释放前确认该用户没有别的有效订单），并重试 cancel release outbox
- **Redis 准入数据自愈** `SeckillRedisInitializer` — 启动时由 `SeckillStockBootstrap` 调用；运行期 Lua 返回 3 时下单接口在 `lock:seckill:init:{voucherId}`（10s）下从 DB 补齐 order 集合 → meta → SETNX stock，再重试一次 Lua；券不存在时锁不释放，兼做 10s 负缓存
- **定时任务分布式锁** `ScheduledTaskLock` — reconciler、release-retry、order-timeout 三个 `@Scheduled` 任务每轮先 `SET lock:schedule:{name} NX PX`，抢到才执行（同 ShedLock 思路）；执行完把锁保留到间隔的 80%（防止相位不同的实例紧接着再跑一遍），最长持有 3 倍间隔（持锁实例崩溃后的接手上限）。实例标识取 `app.instance-id`，默认 `HOSTNAME`
- **取消** `cancelUnpaidOrder` — DB 事务内改状态 + 回补 stock + 写 `tb_order_release_retry`，Redis 释放放在 `afterCommit`，失败后定时重试
- **OrderTimeoutService** — 定时查询 15 分钟未支付订单，并通过 Spring 代理逐单调用事务取消流程，每单独立事务
- **验证码限流** `UserServiceImpl.sendCode` — 同手机号 60 秒一次、每天最多 10 次，Redis key 为 `login:code:cooldown:{phone}` 和 `login:code:daily:{phone}:{yyyyMMdd}`
- **上传** — 图片目录由 `app.upload.image-dir` 配置，默认 `./data/imgs`；文件名限制为安全后缀，删除路径限制在 `blogs/` 下
- **登录拦截** — 匿名路由白名单集中配置在 `MvcConfig`，商铺和优惠券写接口需要登录

## 技术栈

- Java 17, Spring Boot 3.5.x, MyBatis-Plus 3.5.16（spring-boot3 starter）
- React 18, Vite, TypeScript, ESLint
- Redis 6.2, Kafka 3.9 (KRaft), MySQL 8.0
- Spring Kafka 3.3.15（`DeadLetterPublishingRecoverer`）
- Jakarta APIs
- Docker Compose 一键部署

## Redis Key 设计

| Key | 类型 | 用途 |
|---|---|---|
| `seckill:stock:{voucherId}` | String | 库存计数 |
| `seckill:meta:{voucherId}` | Hash | 秒杀 begin/end 时间窗缓存，Lua 热路径读取 |
| `seckill:order:{voucherId}` | Set | 已下单 userId 集合（一人一单） |
| `seckill:pending:{voucherId}:{orderId}` | Hash | Lua 写入的待落库凭证（userId, requestId, createTs），TTL 24h |
| `seckill:pending:index` | ZSET | pending 全局索引，score 初始为 createTs、重投/fence 后被推后（score + 阈值 = 下次检查时间），member=`{voucherId}:{orderId}:{userId}`（兼容旧格式 `{voucherId}:{orderId}`） |
| `seckill:republish:{orderId}` | String | reconciler 对该订单的重投次数，用于指数退避，TTL 24h |
| `lock:schedule:{name}` | String | 定时任务互斥锁（`reconciler` / `release-retry` / `order-timeout`），value=`{instanceId}:{uuid}` |
| `lock:seckill:init:{voucherId}` | String | Redis 准入数据懒加载锁，TTL 10s；券不存在时保留到过期作负缓存 |
| `seckill:dlt:fence:{orderId}` | String | DLT 处理窗口标记，防止 reconciler 误重投失败订单，TTL 30 分钟 |
| `seckill:released:{orderId}` | String | 订单释放幂等标记，TTL 7 天 |
| `login:code:cooldown:{phone}` | String | 验证码 60 秒冷却 |
| `login:code:daily:{phone}:{yyyyMMdd}` | String | 验证码每日次数限制 |

## MySQL 表

- `tb_shop` — 演示商铺，`tb_voucher.shop_id` 引用；脚本在 `sql/20260516_add_tb_shop_demo.sql`
- `tb_seckill_voucher` — 秒杀库存，consumer 事务内扣减
- `tb_voucher_order` — 订单生命周期，PK=orderId，唯一索引 `uk_user_voucher_active`（基于 `active_order_key` 生成列防一人多单）
- `tb_order_failed` — DLT 处理后的终态失败订单，`queryOrder` 回退查询
- `tb_order_release_retry` — 取消/退款后 Redis 名额释放的 retry outbox

## Kafka 配置

- `order.created` — 8 partition，producer key=userId（同用户消息串行）
- `order.created.DLT` — 死信，由 `DeadLetterPublishingRecoverer` 自动转发
- Consumer concurrency=8（匹配 partition 数）
- Producer `acks=all`, `enable.idempotence=true`, `max.block.ms=1000`, `delivery.timeout.ms=30000`
- 副本数 `app.kafka.topic.replicas`（默认 1）、`app.kafka.topic.min-insync-replicas`（默认 1）、每实例消费线程 `app.kafka.consumer.concurrency`（默认 = 分区数）、`app.kafka.consumer.auto-startup`（测试开关）。集群部署（`docker-compose.cluster.yml`）用 3 / 2 / 3。只影响新建的 topic

## 时区

JVM 默认时区在 `HmDianPingApplication.main()` 强制设为 UTC，与 MySQL 容器一致。**必须保留**，否则 `OrderTimeoutService` 会误删订单（CST vs UTC 8h 差导致比较失败）。

## 测试

- 后端：`mvn test -q`（不需要启动 MySQL、Redis 或 Kafka；Mockito 单元测试覆盖：
  `BlogCommentsServiceImplTest`、`BlogServiceImplTest`、`FollowServiceImplTest`、
  `OrderDltProcessingServiceTest`、`OrderReconcilerServiceTest`、`OrderTimeoutServiceTest`、
  `ShopServiceImplTest`、`UserServiceImplTest`、`VoucherOrderTxServiceTest`、
  `UploadControllerTest`、`KafkaConsumerConfigTest`、`RefreshTokenInterceptorTest`、
  `TransientFailuresTest`、`SeckillRedisInitializerTest`、`VoucherOrderServiceImplTest`、`ScheduledTaskLockTest`；共 146 个，2 个跳过）
- `HmDianPingApplicationTests` 中的两个手动集成辅助方法需要本地 MySQL 和 Redis，默认跳过
- 前端：`cd frontend && npm run lint && npm run build`
- Docker/gateway：`docker compose config`，`docker compose up -d --build mysql redis kafka backend gateway`
- 端到端冒烟：`scripts/smoke_test.sh A|B|C|D|all`（全量约 3.5 分钟；每次先把券的时间窗打开为 [now-1h, now+1d]，库存不足 10 时 DB/Redis 各补 50）
  - A: happy path
  - B: Kafka 停机超过 producer `delivery.timeout.ms`(30s) → 原消息确认发送失败 → reconciler 重投（~2 分钟）。停机太短的话 producer 自己会补发，测不到 reconciler
  - C: DB stock 漂移触发 consumer 失败 → DLT 释放
  - D: 用 override 配置重建 backend，`app.kafka.consumer.auto-startup=false` 关掉订单消费者、reconciler 调快 → 断言重投间隔按 8s/16s/20s 退避、Kafka 新增消息数 = 1 + 重投次数 → 恢复消费者后只落库一次、重复消息全部幂等跳过（~1.5 分钟，脚本异常退出时 trap 会恢复 backend 和 Kafka）
- 并发压测：`scripts/press_test.sh [STOCK] [USER_COUNT]`（默认 100/200，约 10 秒）。并发能力的验证在这里，冒烟测试只管故障恢复
  - 抢购阶段：每个用户同时发 `BURST`（默认 5）个请求，断言成功数 = 中签用户数 = STOCK、单用户最多成功 1 次、"已下单"拒绝 = STOCK×(BURST-1)、"库存不足"拒绝 = 未中签用户×BURST，DB/Redis 归零且一致
  - 竞争阶段：对 `RACE_ORDERS`（默认 30）个未支付订单同时发 `RACE_EACH`（默认 3）个支付 + 同样多个取消，断言每单恰好一个请求成功，被取消的订单回补 DB/Redis 库存、释放一人一单名额，再全量对账
  - 实测 `BURST=10 RACE_ORDERS=100 RACE_EACH=5 ./scripts/press_test.sh 200 500`（5000 请求）全部通过；吞吐受 curl 逐个起进程限制，不代表后端容量
  - 跑完会清空该券订单数据，券库存剩下被取消的数量
- 集群测试：`scripts/cluster_test.sh lock|republish|kill-backend|kill-broker|kill-dummy|bench|all`，需要先起 `docker-compose.cluster.yml`。结果和结论见 `CLUSTER.md`
- 基准测试：`scripts/bench/run_bench.sh admit|reject|drain`，固定到达率压测客户端 `SeckillBench.java`（只依赖 JDK 17），方法、结果和无效数据说明见 `scripts/bench/README.md`，原始结果在 `scripts/bench/results/`。2026-12-15 笔记本实测：准入零错误 4000 单/秒（p50 约 2 ms），售罄拒绝零错误 8000/秒，落库约 1500 单/秒；p99 抖动主要来自 Redis RDB/AOF fork

跑测试需要：JDK 17 + Node.js 20+ + Docker Compose v2。当前解析的 Spring Kafka 为 3.3.15，Lombok 为 1.18.46。

## 需要注意的点

1. **Redis 是名额事实源**：Lua 通过即对用户做出名额承诺，不可撤销（除非 DLT 主动释放或用户取消）。
2. **afterCommit 释放**：取消订单和 consumer 落库的 Redis 操作都放在 `TransactionSynchronizationManager.afterCommit`，避免事务回滚时 Redis 已经动手导致超卖。
3. **Bootstrap SETNX**：启动时不覆盖 Redis 现有库存值。Compose 已开启 Redis AOF（`appendfsync everysec`）；Redis 当前仍为单节点。
4. **唯一索引兜底**：`uk_user_voucher_active`（基于 `active_order_key` 生成列）是 consumer 端最后一道防线。Consumer 撞同 orderId = 幂等清 pending；撞同用户同券活跃订单 = 还回本次 Lua 预扣的 Redis stock，但保留 user set。
5. **DLT 触发条件**：业务异常首次 + 3 次重试后 → DLT；DB/Redis 连接类暂时性异常不进 DLT，指数退避直到恢复（`app.kafka.consumer.transient-retry.*`，`max-elapsed-ms<=0` 为不限时）；唯一索引冲突算幂等不算失败。
6. **定时任务多实例互斥**：三个 `@Scheduled` 任务经 `ScheduledTaskLock` 每轮只在一个实例执行；锁拿不到（包括 Redis 不可用）就跳过本轮。不加锁时 reconciler 会被每个实例重复执行，重投计数也被加 N 倍，退避失效。
7. **前端轮询降级**：订单详情只在 `status=0` 创建中时轮询，节奏为 `1s -> 2s -> 3s -> 5s -> 8s -> 10s`，终态立即停止。
8. **多实例部署用 `docker-compose.cluster.yml`**：默认 `docker-compose.yml` 的 gateway upstream 只有 `backend:8081`。集群环境是独立 project（容器名 `cs-cluster-*`，LB `:8090`，backend-1 直连 `:8091`），3 个后端 + 3 个 Kafka broker（RF=3、min.insync=2、内部 topic 也是 3 副本）+ `gateway/nginx.cluster.conf`（无限流、`resolve` 动态解析、`max_fails=0`）。MySQL / Redis 仍是单节点。启动前先 `docker compose stop` 停掉默认环境（端口和内存）
9. **超时取消事务**：`OrderTimeoutService` 只查询超时订单；每笔订单经 Spring 代理调用 `cancelUnpaidOrder`，各自在独立事务中提交后释放 Redis。
10. **访问控制**：匿名路由白名单位于 `MvcConfig`；商铺和优惠券写接口要求登录。

## 已知遗留

- `OrderTimeoutService` 当前依赖 JVM TZ=UTC 的硬编码。彻底修法是把 `LocalDateTime` 替成 `Instant` / `OffsetDateTime`。
- `PaymentSimulationService` 10% 模拟失败时无主动恢复，依赖 `OrderTimeoutService` 15 分钟超时。
- 集群 LB 用开源 nginx 只有被动健康检查：`max_fails=1` 时所有后端同时抖一下就全部被摘（实测杀 broker 时 6 秒全量 502）；`max_fails=0` 时被 `docker kill` 的实例不会被摘掉（`resolve` 会保留旧 IP），1/3 请求多等 500ms 连接超时直到它重启。当前取后者。生产应换主动健康检查 + 全不健康时放行（Envoy / HAProxy / K8s readiness）
- 杀 Kafka broker 的瞬间，nginx 到各后端会出现一波 2 秒左右的连接超时（6~400 次不等），GC（最长停顿 156ms）和 Docker 网络（无关容器对照组无错误）都已排除，原因未查明
- 单 Redis 节点，Lua KEYS 显式声明已做但 `seckill:pending:index` 全局 ZSET 在多 slot 集群下需要 hashtag 改造。
- Redis 丢数据后从 DB 重建时，DB 库存还没扣掉 Kafka 在途订单，Redis 可能短暂多放行几个；这些订单会被消费者 `stock > 0` 条件扣减拦下进 DLT（DB 不超卖，但这些用户看到下单失败）。生产仍需 Redis 主从/Sentinel。
- 消费者在 DB 长时间不可用时会一直退避重试并阻塞对应分区，这是有意为之；如果被误判为暂时性异常的业务错误出现，需要靠日志里 `transient=true` 的重试告警发现。
- `queryOrder` 对 DB/failed 都不存在的订单统一返回“创建中”，需要后续区分真实 in-flight 和未知/孤儿订单。
- 当前没有管理员角色；商铺和优惠券写接口虽要求登录，但任何登录用户都可访问。
