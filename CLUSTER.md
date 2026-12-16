# 多实例集群测试

`docker-compose.cluster.yml` + `scripts/cluster_test.sh`。2026-12-16 在一台 M3 Pro 笔记本上实测
（Docker Desktop VM 11 CPU / 7.7 GB，所有容器和压测客户端都在同一台机器上）。

## 分布式化了什么，没分布式化什么

| 层 | 部署 | 说明 |
|---|---|---|
| 后端 | **3 个实例**，每个限 2 核、堆 512 MB | 无状态：登录态、库存、一人一单、订单 ID 都在 Redis，任何实例都能处理任何请求 |
| Kafka | **3 个 broker**（KRaft 3 节点仲裁），topic RF=3、`min.insync.replicas=2` | `__consumer_offsets` 也是 3 副本；producer `acks=all` 这才真正要求至少 2 个副本写入 |
| 负载均衡 | nginx 轮询（`gateway/nginx.cluster.conf`） | 不限流；`resolve` 定期重新解析后端名字 |
| MySQL / Redis | **单节点** | 仍是单点故障。Redis Cluster 需要先把全局的 `seckill:pending:index` 做 hashtag 改造 |

三个实例挤在同一台笔记本上，共享 CPU、内存和磁盘，所以**这里证明的是正确性和容错，不能证明"加机器就线性扩容"**。

## 为多实例改了什么代码

1. **定时任务分布式锁** `ScheduledTaskLock`：reconciler、release-retry、order-timeout 每轮先抢
   `lock:schedule:{name}`，抢到才执行。不加锁时 3 个实例都会跑 reconciler，同一单被重投 3 次，
   重投计数（`seckill:republish:{orderId}`）也被加 3 倍，指数退避直接失效。
2. **Kafka 副本数、min.insync、每实例消费线程数可配置**（默认值不变，单机环境不受影响）。
3. **Kafka 数据目录**：`apache/kafka` 镜像默认写 `/tmp/kraft-combined-logs`，原来的 compose 把卷挂在
   `/var/lib/kafka/data`，数据其实从没落到卷上，容器一重建消息就丢。两个 compose 都补了 `KAFKA_LOG_DIRS`。

## 结果

### 正确性（全部通过）

| 场景 | 结果 |
|---|---|
| 跨实例并发：500 用户 × 每人同时 10 次抢 200 个名额，再对 100 单同时发支付和取消 | 恰好 200 人中签、每人最多 1 单、两类拒绝数精确匹配；100 单每单恰好 1 个请求成功。LB 日志：请求按 2333 / 2334 / 2333 分到 3 个实例 |
| 定时任务锁：观察 150 秒 | reconciler 执行 2 次、order-timeout 5 次、release-retry 2 次（全集群），即每轮只在一个实例执行 |
| 杀掉持锁实例 | 另一个实例 28 秒后接手 order-timeout（上限 = 锁最长持有 90 秒） |
| 3 个实例重放冒烟场景 D（消费者全关，reconciler 3 秒一轮） | 重投间隔仍是 8s / 16s / 20s，Kafka 新增消息 = 1 + 重投次数；恢复消费者后只落库 1 次，重复消息在各实例上幂等跳过 |

### 容错（2000 单/秒压测中途 `docker kill`，预热 20 秒）

失败率按统计窗口内的 8 万个请求计（不含预热）。每次都检查不变量：客户端成功数 ≤ DB 订单数 ≤ 请求数，DB 订单数 = Redis 一人一单集合大小 = Redis 库存扣减量，
pending 清空，无死信，无一人多单。

| 故障 | 请求失败 | p50 / p99 | 下单成功但响应丢失 | 不变量 |
|---|---|---|---|---|
| 杀 1 个后端（LB `max_fails=1`） | 2.7%（2191 次） | 5 ms / 3.0 s | 16 单 | ✅ |
| 杀 1 个后端（LB `max_fails=0`） | 0.9%（699 次） | 38 ms / 1.2 s | 2 单 | ✅ |
| 杀 1 个 Kafka broker（两次） | 0.07% / 0 | 2–5 ms / 29–228 ms | 0 | ✅ leader 迁到存活 broker，ISR 3→2，重启后回到 3 |
| 对照组：启动再杀一个无关容器 | 0 | 11 ms / 240 ms | 0 | ✅ |

"响应丢失"的订单：Lua 已经扣了名额，实例在把消息发到 Kafka 之前就被杀了。它们在 pending 里等 90 秒后，
由**另一个实例**上的 reconciler 补投落库——这正是 pending + reconciler 设计要覆盖的场景。

### 吞吐（每实例 2 核：1 个实例 vs 3 个实例）

固定到达率压测（`scripts/bench/SeckillBench.java`），每档 30 秒、预热 15 秒，测量前先热身 45 秒。每个请求都是新用户、库存充足，
走完整链路（token 校验 → Redis ID → Lua → Kafka）。每轮结束都等落库并对账：DB 订单 = 客户端成功，0 死信，0 响应丢失（4500/s 那档除外，见下）。

| 实例数 | 目标速率 | 错误率 | p50 | p99 | 后端 CPU（每实例） |
|---|---|---|---|---|---|
| 1（直连 :8091） | 800/s | 0 | 0.8 ms | 5.5 ms | 0.85 核 |
| 1 | 1100/s | 0 | 1.0 ms | 4.3 ms | 0.97 核 |
| 1 | 1400/s | 0 | 1.1 ms | 42 ms | 1.16 核 |
| 1 | 1700/s | 0 | 1.6 ms | **281 ms** | 1.55 核 |
| 3（经 LB :8090） | 1500/s | 0 | 2.0 ms | 17 ms | 0.6–0.8 核 |
| 3 | 2500/s | 0 | 3.6 ms | 53 ms | 约 1.0 核 |
| 3 | 3500/s | 0 | 6.7 ms | 72 ms | 约 1.0 核 |
| 3 | 4500/s | 0.4% | 20 ms | **1161 ms** | 1.2–1.4 核 |

按"零错误且 p99 < 100 ms"算：1 个实例约 **1400/s**，3 个实例约 **3500/s**，大约 **2.5 倍**，不到线性的 3 倍。
原因没有逐项拆开，可能的因素：Redis / MySQL / 3 个 broker 是共享的；所有容器和压测客户端在同一台笔记本上
（压测期间宿主机 load average 6~12）；3 实例多了一跳 nginx。3 个 2 核实例的上限（约 4000/s）和之前单机环境里一个 8 核实例的上限相近。

两次作废的测量（都已删除，不在 `results/` 里）：
- 第一次：测到一半 Docker Desktop 停了，重启时把为"1 个实例"停掉的 backend-2/3 也拉了起来。
- 第二次：1 个实例经 LB 测。LB 是 `max_fails=0`，停掉的 backend-2/3 不会被摘掉，2/3 的请求先各等 500 ms 连接超时，
  900/s 起 99% 超时，而 backend-1 CPU 只有 17~38%——测到的是 LB 而不是后端，所以改成直连。

## 测试过程中发现的问题

1. **LB 健康检查的取舍（开源 nginx 只有被动检查）**。最初 `max_fails=1 fail_timeout=5s`：第一次杀 broker 时
   3 个后端同时出现约 2 秒连接超时，各失败一次就全部被摘掉，接下来 6 秒约 1.2 万个请求全是 "no live upstreams" 502。
   改成 `max_fails=0` 后不会再全摘，但被杀的后端也摘不掉——`resolve` 并不会因为容器停了就移除它，nginx 继续用旧 IP，
   每秒约 660 个请求先等 500 ms 连接超时再换一台，直到它重启。两害取其轻，实测 `max_fails=0` 两种故障下失败都更少。
   生产应换主动健康检查 + "全部不健康时仍放行"（Envoy panic threshold、HAProxy、K8s readiness）。
2. **杀 broker 瞬间的连接超时**：nginx 到各后端会出现一波约 2 秒的连接超时，规模 6~400 次不等。GC 已排除
   （开 GC 日志复现，最长停顿 156 ms），Docker 网络已排除（无关容器对照组 0 错误），原因未查明。
3. **2 核 JVM 的冷启动**：实例刚启动的前几十秒扛不住 2000/s（请求排队到 5~6 秒，第一轮杀后端测试 47% 失败基本是冷启动造成的）。
   滚动发布 / 扩容时新实例需要预热或 slow start（开源 nginx 没有 slow_start）。
4. **过载时有 4 单没发出去**：第一次吞吐测试中，过载时有 4 单通过了 Lua 但消息没进 Kafka，留在 pending。
   当时 reconciler 阈值被调成 1 小时所以一直没补；恢复 90 秒后立刻补投落库。没能复现，根因未确认（相关日志随容器重建丢失）。
5. **测试脚本的坑**：pending 清空 ≠ Kafka 里没消息。reconciler 补投的重复消息还在路上时删掉订单行，重复消息到达后会把订单
   "复活"（主键不存在就插入）。脚本现在删数据前先等消费组积压为 0。真实系统不删订单行，不受影响。
6. **reconciler 批量恢复很慢**：每轮最多处理 200 条、每 60 秒一轮，如果大量消息同时丢失（比如 Kafka 数据丢了），
   1.5 万单要一个多小时才能补投完。批量大小和间隔需要按最坏情况重新估算。

## 复现

```bash
docker compose stop                                   # 停掉默认环境（端口和内存）
docker compose -f docker-compose.cluster.yml up -d --build
scripts/cluster_test.sh lock          # 定时任务锁 + 杀持锁实例
scripts/cluster_test.sh republish     # 3 实例重放场景 D
scripts/cluster_test.sh kill-backend  # 压测中杀后端
scripts/cluster_test.sh kill-broker   # 压测中杀 Kafka broker
scripts/cluster_test.sh kill-dummy    # 对照组
scripts/cluster_test.sh bench         # 1 实例 vs 3 实例吞吐（约 25 分钟）
BACKEND=http://localhost:8090/api MYSQL_CTR=cs-cluster-mysql REDIS_CTR=cs-cluster-redis KAFKA_CTR=cs-cluster-kafka-1 \
  BURST=10 RACE_ORDERS=100 RACE_EACH=5 ./scripts/press_test.sh 200 500   # 跨实例并发正确性
docker compose -f docker-compose.cluster.yml down     # 加 -v 连数据一起删
```
