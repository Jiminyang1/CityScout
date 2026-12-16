#!/usr/bin/env bash
# 秒杀链路并发压测 (场景 F)
#
# 思路:
#   1. Reset 状态 (stock 还原到 STOCK 值)
#   2. 预创建 USER_COUNT 个测试用户拿 token
#   3. 每个用户同时发 BURST 个 seckill 请求（xargs -P 并发），考验超卖和"一人一单"
#   4. 等 consumer 处理完
#   5. 第一阶段对账: 成功数 = 中签用户数 = STOCK、单用户最多成功 1 次、两类拒绝数精确匹配、
#      DB/Redis 库存归零、无一人多单、无失败订单
#   6. 取消 vs 支付竞争: 对 RACE_ORDERS 个订单同时发 RACE_EACH 个支付 + RACE_EACH 个取消，
#      断言每单恰好一个请求成功，被取消的订单回补 DB/Redis 库存并释放名额，然后再对账一次
#
# 用法: ./scripts/press_test.sh [STOCK] [USER_COUNT]
#   默认: STOCK=100, USER_COUNT=200, BURST=5, RACE_ORDERS=30, RACE_EACH=3（环境变量可改）
#   需要 docker compose 的 backend（关闭了模拟支付，订单会停在未支付状态）

set -euo pipefail

BACKEND="${BACKEND:-http://localhost:8081/api}"
MYSQL_CTR="${MYSQL_CTR:-hm-dianping-mysql}"
REDIS_CTR="${REDIS_CTR:-hm-dianping-redis}"
KAFKA_CTR="${KAFKA_CTR:-hm-dianping-kafka}"
MYSQL_PWD="${MYSQL_PWD:-123456}"
VOUCHER_ID="${VOUCHER_ID:-1}"
STOCK="${1:-100}"
USER_COUNT="${2:-200}"
CONCURRENCY="${CONCURRENCY:-200}"
CONSUMER_DRAIN_SEC="${CONSUMER_DRAIN_SEC:-30}"
BURST="${BURST:-5}"
RACE_ORDERS="${RACE_ORDERS:-30}"
RACE_EACH="${RACE_EACH:-3}"

GREEN='\033[0;32m'; RED='\033[0;31m'; BLUE='\033[0;34m'; YELLOW='\033[0;33m'; NC='\033[0m'
log()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[PASS]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
fail() { echo -e "${RED}[FAIL]${NC} $*"; }

TMPDIR=$(mktemp -d)
# 不清理:留 /tmp/press_results.txt 给后续 debug 用
TOKENS=$TMPDIR/tokens.txt
RESULTS=/tmp/press_results.txt

mysql_exec() {
    docker exec "$MYSQL_CTR" mysql -uroot -p"$MYSQL_PWD" -N -B hmdp -e "$1" 2>/dev/null
}

# ---------- Step 1: Reset state ----------
# 删订单前先等 Kafka 消费组积压为 0：reconciler 补投的重复消息若还在路上，删掉订单行后它会把订单重新插回来
for _ in $(seq 1 150); do
    LAG=$(docker exec "$KAFKA_CTR" /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 \
        --describe --group hmdp-order-group 2>/dev/null | awk 'NR > 1 && $6 ~ /^[0-9]+$/ {l += $6} END {print l + 0}')
    [ "$LAG" = 0 ] && break
    sleep 2
done
[ "$LAG" = 0 ] || { fail "Kafka 消费积压 300s 内未清空 (lag=$LAG)"; exit 1; }
log "Reset state: stock=$STOCK, voucher=$VOUCHER_ID"
docker exec "$REDIS_CTR" redis-cli SET "seckill:stock:$VOUCHER_ID" "$STOCK" > /dev/null
docker exec "$REDIS_CTR" redis-cli DEL "seckill:order:$VOUCHER_ID" "seckill:pending:index" > /dev/null
# 清掉 pending Hash (会有零碎,用 SCAN 安全删)
docker exec "$REDIS_CTR" redis-cli --scan --pattern "seckill:pending:$VOUCHER_ID:*" \
    | xargs -r -n100 docker exec "$REDIS_CTR" redis-cli DEL > /dev/null 2>&1 || true
# 种子数据的时间窗是固定日期，打开为 [now-1h, now+1d]（UTC），DB 与 Redis meta 同步
NOW_S=$(date -u +%s)
BEGIN_S=$((NOW_S - 3600)); END_S=$((NOW_S + 86400))
docker exec "$REDIS_CTR" redis-cli HSET "seckill:meta:$VOUCHER_ID" beginTs "$((BEGIN_S * 1000))" endTs "$((END_S * 1000))" > /dev/null
mysql_exec "UPDATE tb_seckill_voucher SET begin_time=FROM_UNIXTIME($BEGIN_S), end_time=FROM_UNIXTIME($END_S) WHERE voucher_id=$VOUCHER_ID;"
mysql_exec "UPDATE tb_seckill_voucher SET stock=$STOCK WHERE voucher_id=$VOUCHER_ID;
            DELETE FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID;
            DELETE FROM tb_order_failed WHERE voucher_id=$VOUCHER_ID;
            DELETE FROM tb_order_release_retry WHERE voucher_id=$VOUCHER_ID;"
ok "State reset"

# ---------- Step 2: Pre-create users + login ----------
log "Creating $USER_COUNT users..."
> "$TOKENS"

create_user() {
    local i=$1
    local phone=$(printf "130%08d" $i)
    local token=""
    for attempt in 1 2 3; do
        curl -s -X POST "$BACKEND/user/code?phone=$phone" -o /dev/null
        local code=$(docker exec "$REDIS_CTR" redis-cli GET "login:code:$phone" | tr -d '"\r')
        if [ -z "$code" ] || [ "$code" = "(nil)" ]; then
            sleep 0.2
            continue
        fi
        token=$(curl -s -X POST "$BACKEND/user/login" \
            -H "Content-Type: application/json" \
            -d "{\"phone\":\"$phone\",\"code\":\"$code\"}" \
            | python3 -c "import sys, json
try:
    d = json.load(sys.stdin)
    print(d.get('data','') if d.get('success') else '')
except: print('')")
        if [ -n "$token" ]; then break; fi
        sleep 0.2
    done
    echo "$token"
}
export -f create_user
export BACKEND REDIS_CTR

seq 1 "$USER_COUNT" | xargs -P 20 -I {} bash -c 'create_user "$@"' _ {} > "$TOKENS"
ACTUAL_USERS=$(grep -cv "^$" "$TOKENS" || true)
log "Got $ACTUAL_USERS valid tokens"
if [ "$ACTUAL_USERS" -ne "$USER_COUNT" ]; then
    fail "用户创建不全 ($ACTUAL_USERS / $USER_COUNT)"
    exit 1
fi

# ---------- Step 3: Fire concurrent seckill ----------
# 每个用户同时发 BURST 个请求：同一用户的请求在 xargs 队列里相邻，会几乎同时打到后端，
# 这样才能真正考验"一人一单"（只发 1 次的话，一人多单断言永远平凡成立）。
TOTAL_REQ=$((USER_COUNT * BURST))
log "Firing $TOTAL_REQ seckill requests: $USER_COUNT users × $BURST each (concurrency=$CONCURRENCY)..."
RESULTS_DIR=$TMPDIR/responses
mkdir -p "$RESULTS_DIR"

fire_one() {
    local idx=$1 k=$2 token=$3
    curl -s -X POST "$BACKEND/voucher-order/seckill/$VOUCHER_ID" \
        -H "authorization: $token" \
        > "$RESULTS_DIR/resp_${idx}_${k}.json"
}
export -f fire_one
export BACKEND VOUCHER_ID RESULTS_DIR

START_MS=$(python3 -c "import time; print(int(time.time()*1000))")
awk -v b="$BURST" 'NF { for (k = 1; k <= b; k++) print NR, k, $0 }' "$TOKENS" \
    | xargs -P "$CONCURRENCY" -L 1 bash -c 'fire_one "$1" "$2" "$3"' _
END_MS=$(python3 -c "import time; print(int(time.time()*1000))")
DUR_MS=$((END_MS - START_MS))

# 汇总每个响应文件；同时按用户统计成功次数，并记下成功的 (用户序号, orderId) 给竞争阶段用
RD="$RESULTS_DIR" python3 - "$TMPDIR/counts.txt" "$TMPDIR/success.txt" <<'PYEOF'
import sys, json, os, glob, re
out_path, success_path = sys.argv[1], sys.argv[2]
files = sorted(glob.glob(os.environ["RD"] + "/resp_*.json"))
counts = {"success": 0, "stock_not_enough": 0, "already": 0, "not_init": 0, "other": 0, "empty": 0, "total": 0}
per_user = {}
successes = []
for f in files:
    counts["total"] += 1
    idx = int(re.search(r"resp_(\d+)_\d+\.json$", f).group(1))
    body = open(f).read().strip()
    if not body:
        counts["empty"] += 1; continue
    try:
        d = json.loads(body)
        if d.get("success"):
            counts["success"] += 1
            per_user[idx] = per_user.get(idx, 0) + 1
            successes.append((idx, str(d.get("data"))))
        else:
            msg = d.get("errorMsg", "")
            if "库存不足" in msg: counts["stock_not_enough"] += 1
            elif "已下单" in msg: counts["already"] += 1
            elif "未就绪" in msg: counts["not_init"] += 1
            else: counts["other"] += 1
    except Exception:
        counts["other"] += 1
counts["users_with_success"] = len(per_user)
counts["max_success_per_user"] = max(per_user.values(), default=0)
with open(out_path, "w") as fh:
    for k, v in counts.items():
        fh.write(f"{k}={v}\n")
with open(success_path, "w") as fh:
    for idx, order_id in sorted(successes):
        fh.write(f"{idx} {order_id}\n")
PYEOF

count_of() { grep "^$1=" "$TMPDIR/counts.txt" | cut -d= -f2; }
HTTP_SUCCESS=$(count_of success)
NOT_ENOUGH=$(count_of stock_not_enough)
ALREADY=$(count_of already)
NOT_INIT=$(count_of not_init)
OTHER_FAIL=$(count_of other)
EMPTY=$(count_of empty)
TOTAL_RESP=$(count_of total)
USERS_WITH_SUCCESS=$(count_of users_with_success)
MAX_PER_USER=$(count_of max_success_per_user)
cp -r "$RESULTS_DIR" "$RESULTS" 2>/dev/null || true

log "Request results in ${DUR_MS}ms (total responses: $TOTAL_RESP):"
log "  success(立即拿到 orderId) = $HTTP_SUCCESS  (成功用户数 $USERS_WITH_SUCCESS，单用户最多成功 $MAX_PER_USER 次)"
log "  库存不足                   = $NOT_ENOUGH"
log "  用户已下单                 = $ALREADY"
log "  系统暂未就绪               = $NOT_INIT"
log "  其他失败                   = $OTHER_FAIL"
log "  空响应                     = $EMPTY"

# ---------- Step 4: Wait for consumer to drain ----------
log "Waiting ${CONSUMER_DRAIN_SEC}s for consumer + reconciler 收敛..."
for i in $(seq 1 "$CONSUMER_DRAIN_SEC"); do
    PENDING=$(docker exec "$REDIS_CTR" redis-cli ZCARD "seckill:pending:index" 2>/dev/null | tr -d '\r')
    DB_ORDERS=$(mysql_exec "SELECT COUNT(*) FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID AND status IN (1,2,3,5)")
    if [ "$PENDING" = "0" ] && [ "$DB_ORDERS" = "$STOCK" ]; then
        log "Consumer drained at ${i}s (pending=0, DB orders=$STOCK)"
        break
    fi
    sleep 1
done

ALL_OK=1
check() {
    local label="$1" actual="$2" expected="$3"
    if [ "$actual" = "$expected" ]; then
        ok "$label"
    else
        fail "$label: $actual != $expected"
        ALL_OK=0
    fi
}

# 对账：expected_cancelled = 竞争阶段被取消的订单数（第一阶段为 0）
reconcile() {
    local title="$1" cancelled="$2"
    local active=$((STOCK - cancelled))
    local db_stock db_orders db_dup redis_stock redis_order_set pending failed release_retry
    db_stock=$(mysql_exec "SELECT stock FROM tb_seckill_voucher WHERE voucher_id=$VOUCHER_ID")
    db_orders=$(mysql_exec "SELECT COUNT(*) FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID AND status IN (1,2,3,5)")
    db_dup=$(mysql_exec "SELECT COUNT(*) FROM (SELECT user_id, voucher_id, COUNT(*) c FROM tb_voucher_order WHERE voucher_id=$VOUCHER_ID AND status IN (1,2,3,5) GROUP BY user_id, voucher_id HAVING c > 1) t")
    redis_stock=$(docker exec "$REDIS_CTR" redis-cli GET "seckill:stock:$VOUCHER_ID" | tr -d '"\r')
    redis_order_set=$(docker exec "$REDIS_CTR" redis-cli SCARD "seckill:order:$VOUCHER_ID" | tr -d '\r')
    pending=$(docker exec "$REDIS_CTR" redis-cli ZCARD "seckill:pending:index" | tr -d '\r')
    failed=$(mysql_exec "SELECT COUNT(*) FROM tb_order_failed WHERE voucher_id=$VOUCHER_ID")
    release_retry=$(mysql_exec "SELECT COUNT(*) FROM tb_order_release_retry WHERE voucher_id=$VOUCHER_ID")

    echo
    echo "============================================"
    echo "  $title"
    echo "============================================"
    printf "  %-26s %s (期望 %s)\n" "DB stock"               "$db_stock"        "$cancelled"
    printf "  %-26s %s (期望 %s)\n" "DB 活跃订单数"            "$db_orders"       "$active"
    printf "  %-26s %s (期望 %s)\n" "DB 一人多单"             "$db_dup"          "0"
    printf "  %-26s %s (期望 %s)\n" "Redis stock"            "$redis_stock"     "$cancelled"
    printf "  %-26s %s (期望 %s)\n" "Redis order set"        "$redis_order_set" "$active"
    printf "  %-26s %s (期望 %s)\n" "Redis pending index"    "$pending"         "0"
    printf "  %-26s %s (期望 %s)\n" "tb_order_failed"        "$failed"          "0"
    printf "  %-26s %s (期望 %s)\n" "tb_order_release_retry" "$release_retry"   "0"
    echo "============================================"

    check "无超卖 (DB 活跃订单 = $active)"        "$db_orders"       "$active"
    check "无一人多单"                         "$db_dup"          "0"
    check "DB stock = $cancelled"            "$db_stock"        "$cancelled"
    check "Redis stock = $cancelled"         "$redis_stock"     "$cancelled"
    check "Redis order set = $active"        "$redis_order_set" "$active"
    check "pending index 干净"                "$pending"         "0"
    check "无 DLT 失败订单"                    "$failed"          "0"
    check "无待重试的 Redis 释放"               "$release_retry"   "0"
}

# ---------- Step 5: 第一阶段对账（抢购） ----------
reconcile "第一阶段对账 (用户=$USER_COUNT × $BURST 次, 库存=$STOCK)" 0
check "HTTP 成功数 = STOCK"               "$HTTP_SUCCESS"        "$STOCK"
check "成功用户数 = STOCK"                 "$USERS_WITH_SUCCESS"  "$STOCK"
check "同一用户并发 $BURST 次最多成功 1 次"   "$MAX_PER_USER"        "1"
check "拒绝 = 库存不足 + 已下单"            "$((NOT_ENOUGH + ALREADY))" "$((TOTAL_REQ - STOCK))"
check "无其他失败/空响应/未就绪"             "$((OTHER_FAIL + EMPTY + NOT_INIT))" "0"
# Lua 先查一人一单集合、再查库存，库存只减不增：拿到名额的用户第一个被执行的请求就成功，
# 之后的 BURST-1 个请求都是"已下单"；没拿到的用户所有请求都是"库存不足"。所以两类拒绝数是确定的。
check "已下单拒绝 = 中签用户 × (BURST-1)"     "$ALREADY"    "$((STOCK * (BURST - 1)))"
check "库存不足拒绝 = 未中签用户 × BURST"      "$NOT_ENOUGH" "$(((USER_COUNT - STOCK) * BURST))"

# ---------- Step 6: 取消 vs 支付 并发竞争 ----------
# 对 RACE_ORDERS 个未支付订单，同时发 RACE_EACH 个支付 + RACE_EACH 个取消。
# 两条路径都是 UPDATE ... WHERE status=1 的条件更新：每单必须恰好 1 个请求成功，
# 被取消的订单要回补 DB/Redis 库存并把用户移出一人一单集合，被支付的不能回补。
if [ "$RACE_ORDERS" -gt 0 ]; then
    RACE_N=$(head -n "$RACE_ORDERS" "$TMPDIR/success.txt" | wc -l | tr -d ' ')
    log "取消 vs 支付竞争: $RACE_N 个订单 × ($RACE_EACH 支付 + $RACE_EACH 取消) 并发..."
    RACE_DIR=$TMPDIR/race
    mkdir -p "$RACE_DIR"

    race_one() {
        local action=$1 order_id=$2 j=$3 token=$4 path
        [ "$action" = "pay" ] && path="simulate-pay" || path="cancel"
        curl -s -X POST "$BACKEND/voucher-order/$order_id/$path" \
            -H "authorization: $token" \
            > "$RACE_DIR/${order_id}_${action}_${j}.json"
    }
    export -f race_one
    export RACE_DIR

    head -n "$RACE_N" "$TMPDIR/success.txt" | while read -r idx order_id; do
        token=$(sed -n "${idx}p" "$TOKENS")
        for j in $(seq 1 "$RACE_EACH"); do
            echo "pay $order_id $j $token"
            echo "cancel $order_id $j $token"
        done
    done | xargs -P "$CONCURRENCY" -L 1 bash -c 'race_one "$1" "$2" "$3" "$4"' _

    RACE_DIR="$RACE_DIR" python3 - "$TMPDIR/race_counts.txt" "$TMPDIR/race_orders.txt" <<'PYEOF'
import sys, json, os, glob, re
counts_path, orders_path = sys.argv[1], sys.argv[2]
wins = {}
for f in glob.glob(os.environ["RACE_DIR"] + "/*.json"):
    order_id, action, _ = re.search(r"/(\d+)_(pay|cancel)_(\d+)\.json$", f).groups()
    wins.setdefault(order_id, [])
    try:
        if json.loads(open(f).read()).get("success"):
            wins[order_id].append(action)
    except Exception:
        pass
bad = [o for o, w in wins.items() if len(w) != 1]
with open(counts_path, "w") as fh:
    fh.write(f"orders={len(wins)}\n")
    fh.write(f"bad={len(bad)}\n")
    fh.write(f"pay_wins={sum(1 for w in wins.values() if w == ['pay'])}\n")
    fh.write(f"cancel_wins={sum(1 for w in wins.values() if w == ['cancel'])}\n")
with open(orders_path, "w") as fh:
    fh.write(",".join(wins.keys()))
for o in bad[:5]:
    print(f"  order {o} 成功请求: {wins[o]}", file=sys.stderr)
PYEOF

    race_of() { grep "^$1=" "$TMPDIR/race_counts.txt" | cut -d= -f2; }
    PAY_WINS=$(race_of pay_wins)
    CANCEL_WINS=$(race_of cancel_wins)
    RACE_IDS=$(cat "$TMPDIR/race_orders.txt")
    log "  支付胜出 $PAY_WINS 单，取消胜出 $CANCEL_WINS 单"

    check "竞争订单数 = $RACE_N"                "$(race_of orders)" "$RACE_N"
    check "每单恰好 1 个请求成功"                "$(race_of bad)"    "0"
    check "DB 已支付数 = 支付胜出数" \
        "$(mysql_exec "SELECT COUNT(*) FROM tb_voucher_order WHERE id IN ($RACE_IDS) AND status=2")" "$PAY_WINS"
    check "DB 已取消数 = 取消胜出数" \
        "$(mysql_exec "SELECT COUNT(*) FROM tb_voucher_order WHERE id IN ($RACE_IDS) AND status=4")" "$CANCEL_WINS"

    reconcile "竞争阶段对账 (取消 $CANCEL_WINS 单)" "$CANCEL_WINS"
fi

echo
if [ $ALL_OK = 1 ]; then
    ok "压测全部通过：无超卖、一人一单、取消/支付互斥、状态完全一致"
    exit 0
else
    fail "压测有断言失败，见上"
    exit 1
fi
