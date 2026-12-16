package com.hmdp.utils;

import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.script.DefaultRedisScript;
import org.springframework.stereotype.Component;

import java.util.Collections;
import java.util.UUID;
import java.util.concurrent.TimeUnit;

/**
 * 多实例部署时让 @Scheduled 任务每一轮只在一个实例上执行（思路同 ShedLock）。
 *
 * 每个实例照常按自己的 fixedDelay 触发，触发时先 SET lock:schedule:{name} NX PX lockAtMostFor，
 * 抢到才执行。执行完不直接删锁，而是把锁保留到 lockAtLeastFor（默认间隔的 80%），否则各实例相位不同，
 * A 刚跑完删锁、B 一秒后触发又跑一遍，整体频率会变成实例数倍。
 *
 * lockAtMostFor 是持锁实例崩溃后的兜底：锁到期才会被别的实例接手，所以只取间隔的小倍数（3 倍，至少 10 秒）。
 * 任务真跑超过这个时间，另一个实例可能并发执行；这些任务本身都是幂等的（条件更新 / 释放幂等标记），
 * 只会多做一次无用功。
 *
 * 拿锁时 Redis 不可用就跳过本轮：这些任务本来也依赖 Redis。
 */
@Slf4j
@Component
public class ScheduledTaskLock {

    /** 只有自己持有时才处理：remainingMs > 0 时缩短为剩余的最短持有时间，否则删除。 */
    private static final DefaultRedisScript<Long> RELEASE_SCRIPT = new DefaultRedisScript<>(
            "if redis.call('get', KEYS[1]) ~= ARGV[1] then return 0 end "
                    + "if tonumber(ARGV[2]) > 0 then return redis.call('pexpire', KEYS[1], ARGV[2]) end "
                    + "return redis.call('del', KEYS[1])",
            Long.class);

    private final StringRedisTemplate stringRedisTemplate;

    @Value("${app.instance-id:${HOSTNAME:local}}")
    private String instanceId = "local";

    public ScheduledTaskLock(StringRedisTemplate stringRedisTemplate) {
        this.stringRedisTemplate = stringRedisTemplate;
    }

    /**
     * 抢到锁就执行 task。
     *
     * @param name       锁名，每个定时任务一个
     * @param intervalMs 任务的调度间隔，用来推算 lockAtMostFor / lockAtLeastFor
     * @return 本实例是否执行了 task
     */
    public boolean runExclusively(String name, long intervalMs, Runnable task) {
        return runExclusively(name, lockAtMostFor(intervalMs), lockAtLeastFor(intervalMs), task);
    }

    public boolean runExclusively(String name, long lockAtMostForMs, long lockAtLeastForMs, Runnable task) {
        String key = RedisConstants.SCHEDULE_LOCK_KEY + name;
        String token = instanceId + ":" + UUID.randomUUID();
        Boolean acquired;
        try {
            acquired = stringRedisTemplate.opsForValue()
                    .setIfAbsent(key, token, lockAtMostForMs, TimeUnit.MILLISECONDS);
        } catch (Exception e) {
            log.warn("定时任务 {} 拿锁失败，跳过本轮, instance={}", name, instanceId, e);
            return false;
        }
        if (!Boolean.TRUE.equals(acquired)) {
            return false;
        }

        log.info("定时任务 {} 本轮由 {} 执行", name, instanceId);
        long start = System.currentTimeMillis();
        try {
            task.run();
        } finally {
            long remaining = lockAtLeastForMs - (System.currentTimeMillis() - start);
            try {
                stringRedisTemplate.execute(RELEASE_SCRIPT, Collections.singletonList(key),
                        token, String.valueOf(Math.max(remaining, 0L)));
            } catch (Exception e) {
                log.warn("定时任务 {} 释放锁失败，锁会在 {}ms 内自动过期", name, lockAtMostForMs, e);
            }
        }
        return true;
    }

    static long lockAtMostFor(long intervalMs) {
        return Math.max(intervalMs * 3, 10_000L);
    }

    static long lockAtLeastFor(long intervalMs) {
        return intervalMs * 8 / 10;
    }

    public String instanceId() {
        return instanceId;
    }
}
