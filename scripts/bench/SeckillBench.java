import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.Duration;
import java.util.Arrays;
import java.util.HashMap;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.locks.LockSupport;

/**
 * 秒杀接口固定到达率压测（open-loop）。
 *
 * 按 --rate 每秒匀速发出请求，延迟从"计划发出时刻"算起，所以服务端变慢时排队时间也会被计入，
 * 不会出现闭环压测里"后端越慢、客户端发得越少、延迟看起来越好"的问题（coordinated omission）。
 *
 * 第 i 个请求用第 n = tokenStart + i % tokenCount 个 token，由 make_tokens.sh 按同一规则预先写进 Redis。
 * 前 --warmup 秒的请求照发但不计入结果。
 *
 * 用法（只依赖 JDK 17）:
 *   javac -d /tmp/bench scripts/bench/SeckillBench.java
 *   java -cp /tmp/bench SeckillBench --rate 2000 --duration 30 --token-start 0 --label admit
 */
public class SeckillBench {

    private static final int SUCCESS = 0, SOLD_OUT = 1, ALREADY = 2, OTHER = 3, HTTP_ERROR = 4,
            EXCEPTION = 5, DROPPED = 6, NOT_DONE = 7;
    private static final String[] CLASS_NAMES =
            {"success", "sold_out", "already", "other", "http_error", "exception", "dropped", "not_done"};

    public static void main(String[] args) throws Exception {
        Map<String, String> o = parse(args);
        String url = o.getOrDefault("url", "http://localhost:8081/api");
        long voucherId = Long.parseLong(o.getOrDefault("voucher", "1"));
        int rate = Integer.parseInt(req(o, "rate"));
        int duration = Integer.parseInt(o.getOrDefault("duration", "30"));
        int warmup = Integer.parseInt(o.getOrDefault("warmup", "5"));
        long tokenStart = Long.parseLong(o.getOrDefault("token-start", "0"));
        int total = rate * (warmup + duration);
        long tokenCount = Long.parseLong(o.getOrDefault("token-count", String.valueOf(total)));
        int maxInflight = Integer.parseInt(o.getOrDefault("max-inflight", "4000"));
        int timeoutSec = Integer.parseInt(o.getOrDefault("timeout", "10"));
        String label = o.getOrDefault("label", "run");
        String out = o.get("out");

        HttpClient client = HttpClient.newBuilder()
                .version(HttpClient.Version.HTTP_1_1)
                .connectTimeout(Duration.ofSeconds(5))
                .executor(Executors.newFixedThreadPool(16))
                .build();
        URI uri = URI.create(url + "/voucher-order/seckill/" + voucherId);

        long[] latency = new long[total];
        long[] endAt = new long[total];
        byte[] cls = new byte[total];
        Arrays.fill(cls, (byte) NOT_DONE);
        AtomicInteger inflight = new AtomicInteger();
        Map<String, AtomicInteger> exceptionTypes = new ConcurrentHashMap<>();
        CountDownLatch done = new CountDownLatch(total);
        long maxSendLag = 0;
        double periodNs = 1e9 / rate;

        long t0 = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(200);
        for (int i = 0; i < total; i++) {
            long target = t0 + (long) (i * periodNs);
            long now;
            while ((now = System.nanoTime()) < target) {
                long wait = target - now;
                if (wait > 2_000_000L) {
                    LockSupport.parkNanos(wait - 1_000_000L);
                } else {
                    Thread.onSpinWait();
                }
            }
            maxSendLag = Math.max(maxSendLag, now - target);

            if (inflight.get() >= maxInflight) {
                cls[i] = DROPPED;
                done.countDown();
                continue;
            }
            inflight.incrementAndGet();
            String token = token(tokenStart + i % tokenCount);
            HttpRequest request = HttpRequest.newBuilder(uri)
                    .header("authorization", token)
                    .timeout(Duration.ofSeconds(timeoutSec))
                    .POST(HttpRequest.BodyPublishers.noBody())
                    .build();
            final int idx = i;
            final long scheduled = target;
            client.sendAsync(request, HttpResponse.BodyHandlers.ofString()).whenComplete((resp, ex) -> {
                long end = System.nanoTime();
                latency[idx] = end - scheduled;
                endAt[idx] = end;
                cls[idx] = (byte) classify(resp, ex);
                if (ex != null) {
                    Throwable root = ex;
                    while (root.getCause() != null && root.getCause() != root) {
                        root = root.getCause();
                    }
                    exceptionTypes.computeIfAbsent(root.getClass().getSimpleName() + ": " + root.getMessage(),
                            k -> new AtomicInteger()).incrementAndGet();
                }
                inflight.decrementAndGet();
                done.countDown();
            });
        }
        boolean finished = done.await(timeoutSec + 5L, TimeUnit.SECONDS);

        // 只统计 warmup 之后计划发出的请求
        int first = rate * warmup;
        long windowStart = t0 + (long) (first * periodNs);
        long lastEnd = windowStart;
        long[] counts = new long[CLASS_NAMES.length];
        long[] ok = new long[total - first];
        int n = 0;
        for (int i = first; i < total; i++) {
            counts[cls[i]]++;
            if (cls[i] <= ALREADY) {
                ok[n++] = latency[i];
                lastEnd = Math.max(lastEnd, endAt[i]);
            }
        }
        long totalSuccess = 0;   // 含 warmup：这些订单同样会落库，对账要用
        for (int i = 0; i < total; i++) {
            if (cls[i] == SUCCESS) {
                totalSuccess++;
            }
        }
        long[] lat = Arrays.copyOf(ok, n);
        Arrays.sort(lat);
        long measured = total - first;
        long errors = counts[OTHER] + counts[HTTP_ERROR] + counts[EXCEPTION] + counts[DROPPED] + counts[NOT_DONE];
        double elapsedSec = Math.max(duration, (lastEnd - windowStart) / 1e9);

        StringBuilder json = new StringBuilder("{");
        kv(json, "label", "\"" + label + "\"");
        kv(json, "target_rps", rate);
        kv(json, "duration_s", duration);
        kv(json, "measured_requests", measured);
        for (int c = 0; c < CLASS_NAMES.length; c++) {
            kv(json, CLASS_NAMES[c], counts[c]);
        }
        kv(json, "error_rate", fmt(measured == 0 ? 0 : (double) errors / measured));
        kv(json, "achieved_rps", fmt(n / elapsedSec));
        kv(json, "success_rps", fmt(counts[SUCCESS] / elapsedSec));
        kv(json, "p50_ms", ms(pct(lat, 0.50)));
        kv(json, "p90_ms", ms(pct(lat, 0.90)));
        kv(json, "p99_ms", ms(pct(lat, 0.99)));
        kv(json, "p999_ms", ms(pct(lat, 0.999)));
        kv(json, "max_ms", ms(lat.length == 0 ? 0 : lat[lat.length - 1]));
        kv(json, "max_send_lag_ms", ms(maxSendLag));
        kv(json, "total_success_incl_warmup", totalSuccess);
        StringBuilder ex = new StringBuilder("{");
        exceptionTypes.entrySet().stream()
                .sorted((a, b) -> b.getValue().get() - a.getValue().get())
                .limit(5)
                .forEach(e -> ex.append('"').append(e.getKey().replace("\\", "/").replace("\"", "'"))
                        .append("\":").append(e.getValue().get()).append(','));
        if (ex.length() > 1) {
            ex.setLength(ex.length() - 1);
        }
        kv(json, "exception_types_incl_warmup", ex.append('}'));
        kv(json, "finished", finished);
        json.setLength(json.length() - 1);
        json.append("}");

        System.out.println(json);
        if (out != null) {
            Files.writeString(Path.of(out), json + "\n",
                    StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        }
        System.exit(0);
    }

    /** 与 make_tokens.sh 一致：{uuid}_{userId}，userId = 900000000 + n。 */
    static String token(long n) {
        return String.format("be0c4000-0000-4000-8000-%012x_%d", n, 900000000L + n);
    }

    private static int classify(HttpResponse<String> resp, Throwable ex) {
        if (ex != null) {
            return EXCEPTION;
        }
        if (resp.statusCode() != 200) {
            return HTTP_ERROR;
        }
        String body = resp.body();
        if (body.contains("\"success\":true")) {
            return SUCCESS;
        }
        if (body.contains("库存不足")) {
            return SOLD_OUT;
        }
        if (body.contains("已下单")) {
            return ALREADY;
        }
        return OTHER;
    }

    private static long pct(long[] sorted, double p) {
        if (sorted.length == 0) {
            return 0;
        }
        int idx = (int) Math.ceil(p * sorted.length) - 1;
        return sorted[Math.max(0, Math.min(idx, sorted.length - 1))];
    }

    private static String ms(long nanos) {
        return fmt(nanos / 1e6);
    }

    private static String fmt(double v) {
        return String.format(Locale.ROOT, "%.3f", v);
    }

    private static void kv(StringBuilder sb, String k, Object v) {
        sb.append('"').append(k).append("\":").append(v).append(',');
    }

    private static String req(Map<String, String> o, String k) {
        String v = o.get(k);
        if (v == null) {
            throw new IllegalArgumentException("missing --" + k);
        }
        return v;
    }

    private static Map<String, String> parse(String[] args) {
        Map<String, String> m = new HashMap<>();
        for (int i = 0; i + 1 < args.length; i += 2) {
            m.put(args[i].replaceFirst("^--", ""), args[i + 1]);
        }
        return m;
    }
}
