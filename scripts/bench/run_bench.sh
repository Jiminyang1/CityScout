#!/usr/bin/env bash
# 秒杀接口吞吐 / 延迟基准测试。三个数字分开测、分开报，不混成一个"TPS"：
#
#   admit  成功下单准入率：每个请求都是新用户且库存充足 → 走完整链路
#          （token 校验 + Redis ID + Lua 预扣 + Kafka 发送），每一步结束后等消费者落库并对账。
#   reject 售罄拒绝路径：Redis 库存为 0，Lua 直接返回库存不足（秒杀开抢后绝大多数请求走这里）。
#   drain  消费落库吞吐：先关掉订单消费者攒 N 条积压，再打开消费者，看 MySQL 每秒落多少单。
#
# 用法:
#   scripts/bench/run_bench.sh admit  "1000 2000 4000" [DURATION=30] [RUNS=1] [WHERE=host]
#   scripts/bench/run_bench.sh reject "4000 8000"      [DURATION=30] [RUNS=1] [WHERE=host]
#   scripts/bench/run_bench.sh drain  100000
#
#   WHERE=host 在宿主机跑压测客户端（经 Docker Desktop 端口转发）；
#   WHERE=net  在 compose 网络里的容器中跑（直连 backend:8081，与后端共享 Docker VM 的 CPU；
#              客户端容器默认 4 核，BENCH_CLIENT_CPUS 可改。看结果里的 max_send_lag_ms：
#              几十毫秒以上说明客户端自己没按时发出请求，这组数据测的是客户端而不是后端）。
#   BENCH_JAVA_OPTS 会作为 JAVA_TOOL_OPTIONS 传给 backend，例如 "-Xlog:gc:stdout" 看 GC 停顿。
#
# 压测期间 backend 以 INFO 日志级别重建（默认配置是 com.hmdp=debug，会打印每条 SQL），
# 并把 reconciler 阈值调到 1 小时，避免它在积压时补投重复消息干扰测量；结束后恢复默认配置。
# 会清空 VOUCHER_ID 的订单数据。结果写到 scripts/bench/results/。
#
# BENCH_CLUSTER=1：压 docker-compose.cluster.yml 的集群（请求打负载均衡 :8090，不重建后端，
# 后端配置由集群 compose 决定，见 scripts/cluster_test.sh bench）。只支持 admit / reject。
set -euo pipefail

MODE="${1:?mode: admit|reject|drain}"
ARG2="${2:?rates or drain count}"
DURATION="${3:-30}"
RUNS="${4:-1}"
WHERE="${5:-host}"
WARMUP="${WARMUP:-5}"
VOUCHER_ID="${VOUCHER_ID:-1}"
CLUSTER="${BENCH_CLUSTER:-0}"
if [ "$CLUSTER" = 1 ]; then
    MYSQL_CTR="${MYSQL_CTR:-cs-cluster-mysql}"
    REDIS_CTR="${REDIS_CTR:-cs-cluster-redis}"
    KAFKA_CTR="${KAFKA_CTR:-cs-cluster-kafka-1}"
    BENCH_URL="${BENCH_URL:-http://localhost:8090/api}"
    NET_URL="http://lb:8090/api"
    CPU_CONTAINERS=$(docker ps --format '{{.Names}}' | grep '^cs-cluster-' | grep -v -- '-lb$' | sort | tr '\n' ' ')
else
    MYSQL_CTR="${MYSQL_CTR:-hm-dianping-mysql}"
    REDIS_CTR="${REDIS_CTR:-hm-dianping-redis}"
    KAFKA_CTR="${KAFKA_CTR:-hm-dianping-kafka}"
    BENCH_URL="${BENCH_URL:-http://localhost:8081/api}"
    NET_URL="http://backend:8081/api"
    CPU_CONTAINERS="hm-dianping-backend hm-dianping-mysql hm-dianping-redis hm-dianping-kafka"
fi
export REDIS_CTR   # make_tokens.sh 从环境变量读
MYSQL_PWD="${MYSQL_PWD:-123456}"
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-600}"

REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
RESULT_DIR="$REPO_DIR/scripts/bench/results"
STAMP="$(date +%Y%m%d-%H%M%S)"
RESULT_FILE="$RESULT_DIR/$STAMP-$MODE-$WHERE${BENCH_TAG:+-$BENCH_TAG}.jsonl"
WORK="$(mktemp -d)"
CLASSES="$WORK/classes"
OVERRIDE="$WORK/bench.override.yml"
if [ "$CLUSTER" = 1 ]; then
    NETWORK="cityscout-cluster_cluster"
else
    NETWORK="$(basename "$REPO_DIR" | tr '[:upper:]' '[:lower:]')_hm-dianping-network"
fi

log() { echo "[bench] $*" >&2; }
die() { echo "[bench] FAIL: $*" >&2; exit 1; }
m() { docker exec "$MYSQL_CTR" mysql -uroot -p"$MYSQL_PWD" -N -B hmdp -e "$1" 2>/dev/null; }
r() { docker exec "$REDIS_CTR" redis-cli "$@"; }

BACKEND_OVERRIDDEN=0
recreate_backend() {
    local consumer="${1:-true}"
    if [ "$CLUSTER" = 1 ]; then
        [ "$consumer" = true ] || die "集群模式不支持 drain（需要关掉消费者），用单机环境测"
        wait_ready
        return 0
    fi
    cat > "$OVERRIDE" <<YAML
services:
  backend:
    environment:
      - LOGGING_LEVEL_COM_HMDP=INFO
      - APP_KAFKA_CONSUMER_AUTO_STARTUP=$consumer
      - APP_RECONCILER_AGE_THRESHOLD_SECONDS=3600
      - JAVA_TOOL_OPTIONS=${BENCH_JAVA_OPTS:-}
YAML
    (cd "$REPO_DIR" && docker compose -f docker-compose.yml -f "$OVERRIDE" up -d --no-deps --force-recreate backend) >/dev/null 2>&1
    BACKEND_OVERRIDDEN=1
    wait_ready
}

wait_ready() {
    for _ in $(seq 1 90); do
        [ "$(curl -s -o /dev/null -w '%{http_code}' "$BENCH_URL/shop-type/list")" = 200 ] && return 0
        sleep 1
    done
    die "backend 90s 内未就绪"
}

# 压测 token 一次可能写进上百万个，留在 Redis 里会让后续 RDB/AOF 变重、干扰下一次测量
purge_tokens() {
    docker exec "$REDIS_CTR" sh -c \
        "redis-cli --scan --pattern 'login:token:be0c4000-*' | xargs -n 1000 redis-cli UNLINK >/dev/null" || true
}

cleanup() {
    log "清理压测 token..."
    purge_tokens
    if [ "$BACKEND_OVERRIDDEN" = 1 ]; then
        log "恢复 backend 默认配置..."
        (cd "$REPO_DIR" && docker compose up -d --no-deps --force-recreate backend) >/dev/null 2>&1 || true
    fi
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
    die "Kafka 积压 / pending 600s 内未清空: lag=$(kafka_lag) pending=$(r ZCARD seckill:pending:index)"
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
    [ "$(r ZCARD seckill:pending:index)" = 0 ] || die "pending index 非空，先清理再测"
}

db_orders() { m "SELECT COUNT(*) FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID"; }

# 等 pending 清空且 DB 订单数连续 5 次不变，返回耗时秒数（过载时客户端超时的请求可能已经下单成功，
# 所以 DB 订单数可能多于客户端成功数，不能要求严格相等）
wait_settled() {
    local start now d last=-1 stable=0
    start=$(date +%s)
    while true; do
        d=$(db_orders)
        if [ "$(r ZCARD seckill:pending:index)" = 0 ] && [ "$d" = "$last" ]; then
            stable=$((stable + 1))
            if [ "$stable" -ge 5 ]; then
                echo $(( $(date +%s) - start ))
                return 0
            fi
        else
            stable=0
        fi
        last=$d
        now=$(date +%s)
        [ $((now - start)) -lt "$DRAIN_TIMEOUT" ] || die "等待落库超时: DB=$d pending=$(r ZCARD seckill:pending:index)"
        sleep 2
    done
}

# 等 pending 清空且 DB 订单数达到 expected，返回耗时秒数
wait_drained() {
    local expected="$1" start now
    start=$(date +%s)
    while true; do
        if [ "$(r ZCARD seckill:pending:index)" = 0 ] && [ "$(db_orders)" = "$expected" ]; then
            echo $(( $(date +%s) - start ))
            return 0
        fi
        now=$(date +%s)
        [ $((now - start)) -lt "$DRAIN_TIMEOUT" ] || die "等待落库超时: DB=$(db_orders) 期望=$expected pending=$(r ZCARD seckill:pending:index)"
        sleep 1
    done
}

# 压测中途采一次各容器 CPU（docker stats 的 % 以单核为 100%）
sample_cpu() {
    sleep "$1"
    # shellcheck disable=SC2086
    docker stats --no-stream --format '{{.Name}}={{.CPUPerc}}' $CPU_CONTAINERS 2>/dev/null \
        | sed -e 's/hm-dianping-//' -e 's/cs-cluster-//' | tr '\n' ' '
}

run_client() {
    local rate="$1" token_start="$2" token_count="$3" label="$4"
    local args=(--rate "$rate" --duration "$DURATION" --warmup "$WARMUP"
                --token-start "$token_start" --token-count "$token_count" --label "$label")
    if [ "$WHERE" = net ]; then
        docker run --rm --network "$NETWORK" -v "$CLASSES:/bench:ro" --entrypoint java \
            --cpus "${BENCH_CLIENT_CPUS:-4}" cityscout-backend:latest -cp /bench SeckillBench --url "$NET_URL" "${args[@]}"
    else
        java -cp "$CLASSES" SeckillBench --url "$BENCH_URL" "${args[@]}"
    fi
}

record() {
    local json="$1" cpu="$2" extra="$3"
    python3 -I - "$json" "$cpu" "$extra" "$WHERE" >> "$RESULT_FILE" <<'PY'
import json, sys
row = json.loads(sys.argv[1])
row["where"] = sys.argv[4]
row["cpu_mid_run"] = sys.argv[2].strip()
row.update(json.loads(sys.argv[3]))
print(json.dumps(row, ensure_ascii=False))
PY
    python3 -I - "$json" "$cpu" "$extra" <<'PY' >&2
import json, sys
d = json.loads(sys.argv[1]); e = json.loads(sys.argv[3])
print(f"[bench]   target={d['target_rps']}/s achieved={d['achieved_rps']}/s success={d['success_rps']}/s "
      f"err={d['error_rate']} p50={d['p50_ms']}ms p99={d['p99_ms']}ms p999={d['p999_ms']}ms "
      f"lag={d['max_send_lag_ms']}ms {' '.join(f'{k}={v}' for k, v in e.items())}")
print(f"[bench]   cpu: {sys.argv[2].strip()}")
PY
}

write_env() {
    {
        echo "# $STAMP $MODE where=$WHERE duration=${DURATION}s warmup=${WARMUP}s runs=$RUNS"
        echo "# host: $(sysctl -n machdep.cpu.brand_string 2>/dev/null || uname -m), $(sysctl -n hw.ncpu 2>/dev/null) cores, $(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1073741824 )) GB"
        if [ "$CLUSTER" = 1 ]; then
            local backends
            backends=$(docker ps --format '{{.Names}}' | grep -c '^cs-cluster-backend-' || true)
            echo "# docker VM: $(docker info --format '{{.NCPU}} CPUs, {{.MemTotal}} bytes') ; cluster: $backends backend instance(s), cpus limit each: $(docker inspect cs-cluster-backend-1 --format '{{.HostConfig.NanoCpus}}' | awk '{print $1/1e9}'), 3 Kafka brokers RF=3 min.insync=2"
            echo "# commit: $(git -C "$REPO_DIR" rev-parse --short HEAD)$(git -C "$REPO_DIR" diff --quiet || echo '+dirty')"
            echo "# backend: logging com.hmdp=INFO, via nginx LB :8090 (no rate limit), payment simulation off, reconciler age threshold=$(docker inspect cs-cluster-backend-1 --format '{{range .Config.Env}}{{println .}}{{end}}' | grep AGE_THRESHOLD | cut -d= -f2)s"
        else
            echo "# docker VM: $(docker info --format '{{.NCPU}} CPUs, {{.MemTotal}} bytes') ; backend cpus limit: $(docker inspect hm-dianping-backend --format '{{.HostConfig.NanoCpus}}' | awk '{print $1/1e9}')"
            echo "# commit: $(git -C "$REPO_DIR" rev-parse --short HEAD)$(git -C "$REPO_DIR" diff --quiet || echo '+dirty')"
            echo "# backend: logging com.hmdp=INFO, gateway bypassed (direct :8081), payment simulation off"
        fi
    } > "$RESULT_FILE.env"
}

mkdir -p "$RESULT_DIR"
javac --release 17 -d "$CLASSES" "$REPO_DIR/scripts/bench/SeckillBench.java"

case "$MODE" in
admit)
    recreate_backend true
    write_env
    reset_voucher 100000000
    next_token=0
    expected=0
    for rate in $ARG2; do
        for run in $(seq 1 "$RUNS"); do
            n=$((rate * (DURATION + WARMUP)))
            "$REPO_DIR/scripts/bench/make_tokens.sh" "$next_token" "$n"
            log "admit rate=$rate run=$run tokens=[$next_token, $((next_token + n)))"
            sample_cpu $((WARMUP + DURATION / 2)) > "$WORK/cpu" &
            cpu_pid=$!
            json=$(run_client "$rate" "$next_token" "$n" "admit-$rate-$run")
            wait "$cpu_pid" || true
            all_success=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["total_success_incl_warmup"])' "$json")
            [ "$all_success" = "$n" ] || log "  注意: 只有 $all_success / $n 个请求下单成功"
            expected=$((expected + all_success))
            drain_s=$(wait_settled)
            db_total=$(db_orders)
            [ "$db_total" -ge "$expected" ] || die "丢单: DB 订单 $db_total < 客户端成功累计 $expected"
            lost_resp=$((db_total - expected))
            expected=$db_total
            failed=$(m "SELECT COUNT(*) FROM tb_order_failed WHERE voucher_id=$VOUCHER_ID")
            [ "$failed" = 0 ] || die "出现 DLT 失败订单: $failed"
            record "$json" "$(cat "$WORK/cpu")" \
                "{\"drain_after_run_s\": $drain_s, \"db_orders_total\": $db_total, \"lost_responses\": $lost_resp, \"dlt_failed\": $failed}"
            next_token=$((next_token + n))
        done
    done
    ;;
reject)
    recreate_backend true
    write_env
    reset_voucher 0
    pool=20000
    "$REPO_DIR/scripts/bench/make_tokens.sh" 0 "$pool"
    for rate in $ARG2; do
        for run in $(seq 1 "$RUNS"); do
            log "reject rate=$rate run=$run (库存 0，token 池 $pool 个循环使用)"
            sample_cpu $((WARMUP + DURATION / 2)) > "$WORK/cpu" &
            cpu_pid=$!
            json=$(run_client "$rate" 0 "$pool" "reject-$rate-$run")
            wait "$cpu_pid" || true
            record "$json" "$(cat "$WORK/cpu")" "{}"
        done
    done
    [ "$(db_orders)" = 0 ] || die "售罄路径不应产生订单"
    ;;
drain)
    count="$ARG2"
    recreate_backend false
    write_env
    reset_voucher 100000000
    "$REPO_DIR/scripts/bench/make_tokens.sh" 0 "$count"
    rate=2000
    log "消费者关闭，以 ${rate}/s 攒 $count 条积压..."
    WARMUP=0 DURATION=$(( (count + rate - 1) / rate )) run_client "$rate" 0 "$count" "drain-fill" > "$WORK/fill.json"
    produced=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["success"])' "$WORK/fill.json")
    log "积压 $produced 条，打开消费者..."
    recreate_backend true
    # 从第一条落库开始计时，排除容器启动时间
    while [ "$(db_orders)" = 0 ]; do sleep 0.2; done
    t_start=$(python3 -c 'import time; print(time.time())')
    samples="$WORK/drain_samples"
    : > "$samples"
    while true; do
        c=$(db_orders)
        echo "$(python3 -c 'import time; print(time.time())') $c" >> "$samples"
        [ "$c" -ge "$produced" ] && break
        sleep 1
    done
    t_end=$(python3 -c 'import time; print(time.time())')
    python3 -I - "$produced" "$t_start" "$t_end" "$samples" "$WHERE" <<'PY' | tee -a "$RESULT_FILE" >&2
import json, sys
n, t0, t1 = int(sys.argv[1]), float(sys.argv[2]), float(sys.argv[3])
rows = [tuple(map(float, l.split())) for l in open(sys.argv[4]) if l.strip()]
peak = max(((b[1] - a[1]) / (b[0] - a[0]) for a, b in zip(rows, rows[1:]) if b[0] > a[0]), default=0)
print(json.dumps({"label": "drain", "where": sys.argv[5], "orders": n, "seconds": round(t1 - t0, 1),
                  "avg_orders_per_s": round(n / (t1 - t0), 1), "peak_1s_orders_per_s": round(peak, 1)}))
PY
    [ "$(r ZCARD seckill:pending:index)" = 0 ] || log "注意: pending index 仍有 $(r ZCARD seckill:pending:index) 条（afterCommit 清理可能稍晚）"
    ;;
*)
    die "unknown mode $MODE"
    ;;
esac

log "结果: $RESULT_FILE"
