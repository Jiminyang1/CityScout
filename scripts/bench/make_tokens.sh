#!/usr/bin/env bash
# 批量写入压测用登录 token：login:token:{token} -> Hash(id, nickName, icon)，与真实登录写入的结构一致。
# token 必须符合 RefreshTokenInterceptor 的格式 {uuid}_{userId}，这里用确定性的
#   be0c4000-0000-4000-8000-{n 的 12 位十六进制}_{userId}，SeckillBench.java 用同一规则生成。
# 用户 id = 900000000 + n，避开真实用户 id。秒杀接口只用到 id，不需要 tb_user 里真有这一行。
#
# 用法: scripts/bench/make_tokens.sh START COUNT
set -euo pipefail

START="$1"
COUNT="$2"
REDIS_CTR="${REDIS_CTR:-hm-dianping-redis}"
TTL="${TOKEN_TTL:-3600}"

python3 -I - "$START" "$COUNT" "$TTL" <<'PY' | docker exec -i "$REDIS_CTR" redis-cli --pipe >/dev/null
import sys

start, count, ttl = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
out = sys.stdout.buffer


def cmd(*parts):
    buf = [b"*%d\r\n" % len(parts)]
    for p in parts:
        b = p.encode()
        buf.append(b"$%d\r\n%s\r\n" % (len(b), b))
    out.write(b"".join(buf))


for n in range(start, start + count):
    user_id = 900000000 + n
    key = f"login:token:be0c4000-0000-4000-8000-{n:012x}_{user_id}"
    cmd("HSET", key, "id", str(user_id), "nickName", f"bench_{n}", "icon", "")
    cmd("EXPIRE", key, ttl)
PY
