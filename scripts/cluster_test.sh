#!/usr/bin/env bash
# 多实例集群测试（docker-compose.cluster.yml：3 个后端 + 3 个 Kafka broker + nginx 负载均衡，
# MySQL / Redis 仍是单节点）。先 `docker compose stop` 停掉默认环境，再
# `docker compose -f docker-compose.cluster.yml up -d --build`。
#
# 场景:
#   bench         吞吐：每个实例限 2 核，对比 1 个实例和 3 个实例的准入能力（经负载均衡）
#   kill-backend  压测中途 docker kill 一个后端：已经过 Lua 的订单不能丢（包括 Kafka 还没发出去就死掉的，
#                 要靠其他实例上的 reconciler 补投），并统计"下单成功但客户端没收到响应"的订单数
#   kill-broker   压测中途 docker kill 一个 Kafka broker：RF=3 / min.insync=2 下不丢单不重复，
#                 展示分区 leader 迁移、ISR 收缩和恢复
#   lock          定时任务每轮只在一个实例执行；杀掉持锁实例后别的实例接手，统计接手耗时
#   republish     在 3 个实例上重放冒烟场景 D：消费者全关、reconciler 调快，重投仍按 8s/16s/20s 退避
#                 （没有分布式锁时 3 个实例都会重投、计数涨 3 倍），Kafka 新增消息 = 1 + 重投次数
#   kill-dummy    对照组：压测中启动并杀掉一个无关容器，看本机 Docker 网络本身会不会造成错误
#   all           依次跑 lock、republish、kill-backend、kill-broker（bench 太久，单独跑）
#
# 用法: scripts/cluster_test.sh <场景>
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE=(docker compose -f "$REPO_DIR/docker-compose.cluster.yml")
LB="${LB:-http://localhost:8090/api}"
export MYSQL_CTR=cs-cluster-mysql
export REDIS_CTR=cs-cluster-redis   # make_tokens.sh 从环境变量读
KAFKA_CTR=cs-cluster-kafka-1
VOUCHER_ID="${VOUCHER_ID:-1}"
FAULT_RATE="${FAULT_RATE:-2000}"
FAULT_DURATION="${FAULT_DURATION:-40}"
FAULT_WARMUP="${FAULT_WARMUP:-20}"  # 预热秒数：刚重启的 2 核 JVM 冷启动时扛不住 2000/s，不预热测到的是冷启动而不是故障
FAULT_AT="${FAULT_AT:-35}"          # 从开始发请求起第几秒注入故障（含预热）
SETTLE_TIMEOUT="${SETTLE_TIMEOUT:-600}"
WORK="$(mktemp -d)"
CLASSES="$WORK/classes"

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'; NC='\033[0m'
log()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[PASS]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
fail() { echo -e "${RED}[FAIL]${NC} $*"; exit 1; }

m() { docker exec "$MYSQL_CTR" mysql -uroot -p123456 -N -B hmdp -e "$1" 2>/dev/null; }
r() { docker exec "$REDIS_CTR" redis-cli "$@"; }
kt() { docker exec cs-cluster-kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 "$@" 2>/dev/null; }

# 所有后端日志里某个字符串出现的总次数（不能用 grep -q，pipefail 下 SIGPIPE 会误判）
logs_count() {
    local total=0 c b
    for b in 1 2 3; do
        c=$(docker logs "cs-cluster-backend-$b" 2>&1 | grep -c -- "$1" || true)
        total=$((total + c))
    done
    echo "$total"
}

# 用环境变量覆盖集群 compose 里的配置并重建 3 个后端（env 变了 compose 才会重建）
recreate_backends() {
    (cd "$REPO_DIR" && env "$@" "${COMPOSE[@]}" up -d --no-deps backend-1 backend-2 backend-3) >/dev/null 2>&1
    wait_lb_ready
    sleep 10   # 等 Kafka 消费组 rebalance 完成
}

restore_backends() {
    (cd "$REPO_DIR" && "${COMPOSE[@]}" up -d --no-deps backend-1 backend-2 backend-3) >/dev/null 2>&1 || true
}

wait_lb_ready() {
    for _ in $(seq 1 120); do
        [ "$(curl -s -o /dev/null -w '%{http_code}' "$LB/shop-type/list")" = 200 ] && return 0
        sleep 1
    done
    fail "负载均衡 120s 内没有可用后端"
}

# docker start 一个后端并等它启动完成（docker logs 会保留重启前的日志，所以只看 --since 之后的）
start_backend() {
    local b="$1" since
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    docker start "cs-cluster-backend-$b" >/dev/null
    for _ in $(seq 1 120); do
        [ "$(docker logs --since "$since" "cs-cluster-backend-$b" 2>&1 | grep -c 'Started HmDianPingApplication' || true)" -ge 1 ] && return 0
        sleep 1
    done
    fail "backend-$b 120s 内未启动"
}

RESTORE_NEEDED=0
cleanup() {
    for c in cs-cluster-backend-1 cs-cluster-backend-2 cs-cluster-backend-3 cs-cluster-kafka-1 cs-cluster-kafka-2 cs-cluster-kafka-3; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != true ]; then
            warn "重新启动 $c"
            docker start "$c" >/dev/null 2>&1 || true
        fi
    done
    if [ "$RESTORE_NEEDED" = 1 ]; then
        warn "恢复后端默认配置..."
        restore_backends
    fi
    docker exec "$REDIS_CTR" sh -c \
        "redis-cli --scan --pattern 'login:token:be0c4000-*' | xargs -n 1000 redis-cli UNLINK >/dev/null" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

# Kafka 消费组积压。pending 清空不代表 Kafka 里没有消息了：reconciler 补投的重复消息可能还在路上，
# 这时删掉订单行，重复消息到达后会把订单"复活"（主键不存在就插入成功）。删数据前必须等积压为 0。
kafka_lag() {
    docker exec "$KAFKA_CTR" /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 \
        --describe --group hmdp-order-group 2>/dev/null | awk 'NR > 1 && $6 ~ /^[0-9]+$/ {l += $6} END {print l + 0}'
}

wait_kafka_idle() {
    for _ in $(seq 1 300); do
        [ "$(kafka_lag)" = 0 ] && [ "$(r ZCARD seckill:pending:index)" = 0 ] && return 0
        sleep 2
    done
    fail "Kafka 积压 / pending 600s 内未清空: lag=$(kafka_lag) pending=$(r ZCARD seckill:pending:index)"
}

reset_voucher() {
    local stock="$1" now
    wait_kafka_idle
    now=$(date -u +%s)
    m "UPDATE tb_seckill_voucher SET stock=$stock,
         begin_time=FROM_UNIXTIME($((now - 3600))), end_time=FROM_UNIXTIME($((now + 86400)))
       WHERE voucher_id=$VOUCHER_ID;
       DELETE FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID;
       DELETE FROM tb_order_failed WHERE voucher_id=$VOUCHER_ID;
       DELETE FROM tb_order_release_retry WHERE voucher_id=$VOUCHER_ID;"
    r SET "seckill:stock:$VOUCHER_ID" "$stock" >/dev/null
    r DEL "seckill:order:$VOUCHER_ID" >/dev/null
    r HSET "seckill:meta:$VOUCHER_ID" beginTs "$(((now - 3600) * 1000))" endTs "$(((now + 86400) * 1000))" >/dev/null
    [ "$(r ZCARD seckill:pending:index)" = 0 ] || fail "pending index 非空 ($(r ZCARD seckill:pending:index))，先等它清空"
}

kafka_total_offset() {
    docker exec cs-cluster-kafka-1 /opt/kafka/bin/kafka-get-offsets.sh \
        --bootstrap-server kafka-1:9092 --topic order.created 2>/dev/null \
        | awk -F: '{s += $3} END {print s + 0}'
}

compile_bench() {
    [ -d "$CLASSES" ] || javac --release 17 -d "$CLASSES" "$REPO_DIR/scripts/bench/SeckillBench.java"
}

# ---------------------------------------------------------------------------
# 压测中注入故障，然后检查不变量:
#   客户端成功数 S ≤ DB 订单数 D ≤ 总请求数，D = Redis 一人一单集合大小 = Redis 库存扣减量，
#   pending 清空，无死信，无一人多单。D - S 就是"下单成功但响应丢了"的订单。
# ---------------------------------------------------------------------------
fault_run() {
    local name="$1" inject="$2" recover="$3"
    compile_bench
    local stock=10000000
    reset_voucher "$stock"
    local n=$((FAULT_RATE * (FAULT_DURATION + FAULT_WARMUP)))
    "$REPO_DIR/scripts/bench/make_tokens.sh" 0 "$n"

    log "$name: ${FAULT_RATE}/s 压 $((FAULT_DURATION + FAULT_WARMUP))s（含 ${FAULT_WARMUP}s 预热），第 ${FAULT_AT}s 注入故障"
    java -cp "$CLASSES" SeckillBench --url "$LB" --rate "$FAULT_RATE" --duration "$FAULT_DURATION" --warmup "$FAULT_WARMUP" \
        --token-start 0 --token-count "$n" --label "$name" > "$WORK/$name.json" &
    local gen=$!
    sleep "$FAULT_AT"
    log "注入故障: $inject"
    eval "$inject"
    local t_fault
    t_fault=$(date +%s)
    "${@:4}" 2>/dev/null || true   # 可选：故障期间的观测命令
    wait "$gen" || true
    log "压测结束，恢复: $recover"
    eval "$recover"

    local json s
    json=$(cat "$WORK/$name.json")
    s=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["total_success_incl_warmup"])' "$json")
    log "客户端: 成功 $s / 请求 $n，失败 $((n - s))；$(python3 -I -c '
import json,sys; d=json.loads(sys.argv[1])
print("统计窗口 p50=%sms p99=%sms max=%sms，失败分类 http_error=%s exception=%s dropped=%s；异常: %s" % (
    d["p50_ms"], d["p99_ms"], d["max_ms"], d["http_error"], d["exception"], d["dropped"], d["exception_types_incl_warmup"]))' "$json")"

    log "等待落库与 reconciler 收敛（最多 ${SETTLE_TIMEOUT}s）..."
    local start d pending last_d=-1 stable=0
    start=$(date +%s)
    while true; do
        pending=$(r ZCARD seckill:pending:index)
        d=$(m "SELECT COUNT(*) FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID")
        if [ "$pending" = 0 ] && [ "$d" = "$last_d" ]; then
            stable=$((stable + 1))
            [ "$stable" -ge 5 ] && break
        else
            stable=0
        fi
        last_d=$d
        [ $(( $(date +%s) - start )) -lt "$SETTLE_TIMEOUT" ] || fail "收敛超时: DB=$d pending=$pending"
        sleep 2
    done
    log "收敛用时 $(( $(date +%s) - start ))s（故障后 $(( $(date +%s) - t_fault ))s）"

    local set_size redis_stock failed dup republished
    set_size=$(r SCARD "seckill:order:$VOUCHER_ID")
    redis_stock=$(r GET "seckill:stock:$VOUCHER_ID")
    failed=$(m "SELECT COUNT(*) FROM tb_order_failed WHERE voucher_id=$VOUCHER_ID")
    dup=$(m "SELECT COUNT(*) FROM (SELECT user_id FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID GROUP BY user_id HAVING COUNT(*) > 1) t")
    republished=$(logs_count "reconciler 已提交重投请求")

    echo "  客户端成功 S=$s  DB 订单 D=$d  一人一单集合=$set_size  Redis 库存扣减=$((stock - redis_stock))  死信=$failed  一人多单=$dup  reconciler 重投=$republished"
    [ "$d" -ge "$s" ] || fail "丢单：DB 订单 $d < 客户端成功 $s"
    [ "$d" -le "$n" ] || fail "DB 订单 $d > 请求数 $n"
    [ "$d" = "$set_size" ] || fail "DB 订单 $d ≠ 一人一单集合 $set_size"
    [ "$d" = "$((stock - redis_stock))" ] || fail "DB 订单 $d ≠ Redis 库存扣减 $((stock - redis_stock))"
    [ "$failed" = 0 ] || fail "出现死信订单 $failed"
    [ "$dup" = 0 ] || fail "出现一人多单 $dup"
    ok "$name: 没有丢单，Redis/DB 一致；$((d - s)) 单下单成功但客户端没收到响应（由 reconciler 等兜底落库）"
}

# ---------------------------------------------------------------------------
scenario_kill_backend() {
    log "=== kill-backend: 压测中 docker kill backend-2 ==="
    fault_run kill-backend "docker kill cs-cluster-backend-2 >/dev/null" "start_backend 2"
}

scenario_kill_broker() {
    log "=== kill-broker: 压测中 docker kill kafka-2 ==="
    log "故障前 order.created 分区（前 4 个）:"
    kt --describe --topic order.created | grep Partition: | head -4 | awk '{print "   ", $3, $4, $5, $6, $7, $8, $9, $10}'
    fault_run kill-broker "docker kill cs-cluster-kafka-2 >/dev/null" \
        "docker start cs-cluster-kafka-2 >/dev/null" \
        bash -c "sleep 8; echo '  故障中 order.created 分区（前 4 个）:'; docker exec cs-cluster-kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:9092 --describe --topic order.created 2>/dev/null | grep Partition: | head -4 | awk '{print \"   \", \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10}'"
    log "等待 kafka-2 追上并回到 ISR..."
    for _ in $(seq 1 60); do
        under=$(kt --describe --under-replicated-partitions | grep -c Partition: || true)
        [ "$under" = 0 ] && break
        sleep 2
    done
    [ "$under" = 0 ] || fail "60×2s 后仍有 $under 个分区副本不足"
    ok "所有分区 ISR 恢复为 3 个副本"
    kt --describe --topic order.created | grep Partition: | head -4 | awk '{print "   ", $3, $4, $5, $6, $7, $8, $9, $10}'
}

# 对照组：启动再杀掉一个和业务无关的空容器。如果这也让负载均衡出错，说明是 Docker Desktop
# 增删容器时 bridge 网络短暂卡顿，而不是被杀的服务本身造成的。
scenario_kill_dummy() {
    log "=== kill-dummy（对照组）: 压测中启动并杀掉一个无关容器 ==="
    fault_run kill-dummy \
        "docker run -d --rm --name cs-cluster-dummy --network cityscout-cluster_cluster redis:6.2-alpine >/dev/null; sleep 5; docker kill cs-cluster-dummy >/dev/null" \
        "true"
}

scenario_lock() {
    log "=== lock: 定时任务分布式锁 ==="
    local since window=150
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    log "观察 ${window}s：reconciler 间隔 60s、order-timeout 间隔 30s"
    sleep "$window"
    local job c
    for job in reconciler order-timeout release-retry; do
        c=0
        for b in 1 2 3; do
            c=$((c + $(docker logs --since "$since" "cs-cluster-backend-$b" 2>&1 | grep -c "定时任务 $job 本轮" || true)))
        done
        echo "  ${window}s 内 $job 共执行 $c 次（全集群）"
    done
    local rc tc
    rc=0; tc=0
    for b in 1 2 3; do
        rc=$((rc + $(docker logs --since "$since" "cs-cluster-backend-$b" 2>&1 | grep -c "定时任务 reconciler 本轮" || true)))
        tc=$((tc + $(docker logs --since "$since" "cs-cluster-backend-$b" 2>&1 | grep -c "定时任务 order-timeout 本轮" || true)))
    done
    # 不加锁时 3 个实例各跑一次：150s 内 reconciler 约 7~9 次、order-timeout 约 15~18 次
    [ "$rc" -ge 2 ] && [ "$rc" -le 4 ] || fail "reconciler ${window}s 内执行 $rc 次，预期 2~4 次（每 60s 一次）"
    [ "$tc" -ge 4 ] && [ "$tc" -le 7 ] || fail "order-timeout ${window}s 内执行 $tc 次，预期 4~7 次（每 30s 一次）"
    ok "每个定时任务每轮只在一个实例上执行"

    local holder holder_b
    holder=$(r GET lock:schedule:order-timeout | cut -d: -f1)
    [ -n "$holder" ] || { sleep 20; holder=$(r GET lock:schedule:order-timeout | cut -d: -f1); }
    holder_b=${holder#backend-}
    [ -n "$holder_b" ] || fail "读不到 order-timeout 锁的持有者"
    log "order-timeout 锁当前在 $holder，docker kill 它"
    local t0
    t0=$(date +%s)
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    docker kill "cs-cluster-backend-$holder_b" >/dev/null
    local taker=""
    for _ in $(seq 1 150); do
        for b in 1 2 3; do
            [ "$b" = "$holder_b" ] && continue
            if [ "$(docker logs --since "$since" "cs-cluster-backend-$b" 2>&1 | grep -c '定时任务 order-timeout 本轮' || true)" -gt 0 ]; then
                taker="backend-$b"
                break 2
            fi
        done
        sleep 1
    done
    [ -n "$taker" ] || fail "150s 内没有实例接手 order-timeout"
    ok "$taker 在持锁实例被杀 $(( $(date +%s) - t0 ))s 后接手 order-timeout（锁最长持有 90s = 3 × 30s 间隔）"
    start_backend "$holder_b"
}

scenario_republish() {
    log "=== republish: 3 个实例上重放场景 D（消费者全关，reconciler 3s 一轮、5s 阈值、退避 8s→20s）==="
    RESTORE_NEEDED=1
    recreate_backends CONSUMER_AUTO_STARTUP=false RECONCILER_FIXED_DELAY_MS=3000 RECONCILER_AGE_SECONDS=5 \
        REPUBLISH_BACKOFF_INITIAL_SECONDS=8 REPUBLISH_BACKOFF_MAX_SECONDS=20
    reset_voucher 1000
    "$REPO_DIR/scripts/bench/make_tokens.sh" 0 1
    local token offset_before order_id
    token="be0c4000-0000-4000-8000-000000000000_900000000"
    offset_before=$(kafka_total_offset)
    order_id=$(curl -s -X POST "$LB/voucher-order/seckill/$VOUCHER_ID" -H "authorization: $token" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['data']) if d.get('success') else sys.exit('下单失败: '+str(d))")
    local start last=0 cur now times=()
    start=$(date +%s)
    log "orderId=$order_id，观察 70s"
    while [ $(( $(date +%s) - start )) -lt 70 ]; do
        cur=$(r GET "seckill:republish:$order_id" | tr -d '"\r')
        cur=${cur:-0}
        if [ "$cur" != "$last" ]; then
            now=$(( $(date +%s) - start ))
            log "  t=+${now}s 第 ${cur} 次重投"
            times+=("$now")
            last=$cur
        fi
        sleep 1
    done
    [ "$last" -ge 3 ] && [ "$last" -le 6 ] || fail "70s 内重投 $last 次，预期 3~6 次（3 个实例各自重投会远多于此）"
    local k expected gap
    for ((k = 1; k < ${#times[@]}; k++)); do
        expected=$((8 << (k - 1))); [ "$expected" -gt 20 ] && expected=20
        gap=$((times[k] - times[k - 1]))
        [ "$gap" -ge $((expected - 2)) ] && [ "$gap" -le $((expected + 5)) ] || fail "第 $((k + 1)) 次重投间隔 ${gap}s，预期约 ${expected}s"
    done
    ok "重投 $last 次，间隔符合 8s/16s/20s 退避"
    local delta
    delta=$(( $(kafka_total_offset) - offset_before ))
    [ "$delta" = "$((last + 1))" ] || fail "order.created 新增 $delta 条，预期 $((last + 1))"
    ok "order.created 新增 $delta 条 = 原消息 + $last 次重投（没有被多个实例重复补投）"

    log "恢复默认配置（消费者打开）..."
    RESTORE_NEEDED=0
    restore_backends
    wait_lb_ready
    local rows=0
    for _ in $(seq 1 90); do
        rows=$(m "SELECT COUNT(*) FROM tb_voucher_order WHERE id=$order_id")
        [ "$rows" = 1 ] && break
        sleep 1
    done
    [ "$rows" = 1 ] || fail "恢复消费者后订单未落库"
    local dup=0
    for _ in $(seq 1 20); do
        dup=$(logs_count "订单已存在，幂等跳过, orderId=$order_id")
        [ "$dup" -ge "$last" ] && break
        sleep 1
    done
    [ "$dup" = "$last" ] || fail "幂等跳过 $dup 条，预期 $last 条"
    ok "订单只落库 1 次，$dup 条重复消息在各实例上幂等跳过"
}

# 刚启动的 2 核 JVM 冷启动时扛不住高压，测量前先用中等速率热身，再等积压落完
warm_up() {
    local rate="$1" secs="$2" url="${3:-$LB}"
    compile_bench
    local n=$((rate * secs))
    "$REPO_DIR/scripts/bench/make_tokens.sh" 8000000 "$n"
    reset_voucher 100000000
    log "热身: ${rate}/s × ${secs}s"
    java -cp "$CLASSES" SeckillBench --url "$url" --rate "$rate" --duration "$secs" --warmup 0 \
        --token-start 8000000 --token-count "$n" --label warmup >/dev/null || true
    for _ in $(seq 1 300); do
        [ "$(r ZCARD seckill:pending:index)" = 0 ] && return 0
        sleep 2
    done
    fail "热身后积压 600s 内未清空"
}

# 吞吐对比：每个实例限 2 核（BACKEND_CPUS），1 个实例 vs 3 个实例。reconciler 保持默认阈值，
# 这样过载时没发出去的消息也能被补投（之前把阈值调到 1 小时，有 4 单因此卡在 pending 里）。
# 1 个实例直连 backend-1（:8091），不经过负载均衡：LB 是 max_fails=0，停掉的 backend-2/3 不会被摘掉，
# 2/3 的请求会先各等 500ms 连接超时，测到的是 LB 而不是后端（第一次这么测，900/s 起 99% 超时）。
bench_one_instance() {
    log "--- 1 个实例（停掉 backend-2、backend-3，直连 backend-1 :8091）"
    docker stop cs-cluster-backend-2 cs-cluster-backend-3 >/dev/null
    sleep 15
    warm_up 500 45 http://localhost:8091/api
    BENCH_CLUSTER=1 BENCH_URL=http://localhost:8091/api BENCH_TAG=cluster-1inst-direct WARMUP=15 DRAIN_TIMEOUT=900 \
        "$REPO_DIR/scripts/bench/run_bench.sh" admit "${BENCH_RATES_1:-800 1100 1400 1700}" 30 1 host || warn "1 实例压测中途失败"
    start_backend 2; start_backend 3
}

scenario_bench() {
    log "=== bench: 每实例 2 核，1 个实例 vs 3 个实例 ==="
    bench_one_instance
    log "--- 3 个实例（经负载均衡）"
    sleep 15
    warm_up 1500 45
    BENCH_CLUSTER=1 BENCH_TAG=cluster-3inst WARMUP=15 DRAIN_TIMEOUT=900 \
        "$REPO_DIR/scripts/bench/run_bench.sh" admit "${BENCH_RATES_3:-1500 2500 3500 4500}" 30 1 host || warn "3 实例压测中途失败"
}

main() {
    for c in cs-cluster-mysql cs-cluster-redis cs-cluster-kafka-1 cs-cluster-lb; do
        docker ps --format '{{.Names}}' | grep -qx "$c" || fail "$c 未运行，先 docker compose -f docker-compose.cluster.yml up -d"
    done
    wait_lb_ready
    case "${1:-}" in
        bench)        scenario_bench ;;
        bench1)       bench_one_instance ;;
        kill-backend) scenario_kill_backend ;;
        kill-broker)  scenario_kill_broker ;;
        kill-dummy)   scenario_kill_dummy ;;
        lock)         scenario_lock ;;
        republish)    scenario_republish ;;
        all)          scenario_lock; echo; scenario_republish; echo; scenario_kill_backend; echo; scenario_kill_broker ;;
        *)            fail "用法: $0 bench|bench1|kill-backend|kill-broker|kill-dummy|lock|republish|all" ;;
    esac
    ok "完成"
}

main "$@"
