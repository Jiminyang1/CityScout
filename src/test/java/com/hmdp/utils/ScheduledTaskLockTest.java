package com.hmdp.utils;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.ValueOperations;
import org.springframework.data.redis.core.script.RedisScript;
import org.springframework.test.util.ReflectionTestUtils;

import java.util.List;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.ArgumentMatchers.startsWith;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

@ExtendWith(MockitoExtension.class)
class ScheduledTaskLockTest {

    @Mock
    private StringRedisTemplate stringRedisTemplate;

    @Mock
    private ValueOperations<String, String> valueOps;

    private ScheduledTaskLock lock;

    @BeforeEach
    void setUp() {
        lock = new ScheduledTaskLock(stringRedisTemplate);
        ReflectionTestUtils.setField(lock, "instanceId", "backend1");
        org.mockito.Mockito.lenient().when(stringRedisTemplate.opsForValue()).thenReturn(valueOps);
    }

    @SuppressWarnings("unchecked")
    private List<String> captureReleaseArgs() {
        ArgumentCaptor<String> token = ArgumentCaptor.forClass(String.class);
        ArgumentCaptor<String> remaining = ArgumentCaptor.forClass(String.class);
        verify(stringRedisTemplate).execute(any(RedisScript.class), eq(List.of("lock:schedule:reconciler")),
                token.capture(), remaining.capture());
        return List.of(token.getValue(), remaining.getValue());
    }

    @Test
    void acquired_runsTaskAndKeepsLockForAtLeastPartOfInterval() {
        when(valueOps.setIfAbsent(eq("lock:schedule:reconciler"), startsWith("backend1:"), eq(180_000L),
                eq(TimeUnit.MILLISECONDS))).thenReturn(true);
        AtomicInteger runs = new AtomicInteger();

        assertTrue(lock.runExclusively("reconciler", 60_000L, runs::incrementAndGet));

        assertEquals(1, runs.get());
        List<String> args = captureReleaseArgs();
        assertTrue(args.get(0).startsWith("backend1:"));
        // 任务几乎瞬间完成：锁应保留到间隔的 80% 左右，防止相位不同的另一个实例马上再跑一遍
        long remaining = Long.parseLong(args.get(1));
        assertTrue(remaining > 47_000L && remaining <= 48_000L, "remaining=" + remaining);
    }

    @Test
    @SuppressWarnings("unchecked")
    void notAcquired_skipsTaskAndDoesNotTouchLock() {
        when(valueOps.setIfAbsent(anyString(), anyString(), anyLong(), any())).thenReturn(false);
        AtomicInteger runs = new AtomicInteger();

        assertFalse(lock.runExclusively("reconciler", 60_000L, runs::incrementAndGet));

        assertEquals(0, runs.get());
        verify(stringRedisTemplate, never()).execute(any(RedisScript.class), anyList(), any(), any());
    }

    @Test
    void redisDownOnAcquire_skipsTask() {
        when(valueOps.setIfAbsent(anyString(), anyString(), anyLong(), any()))
                .thenThrow(new RuntimeException("redis down"));
        AtomicInteger runs = new AtomicInteger();

        assertFalse(lock.runExclusively("reconciler", 60_000L, runs::incrementAndGet));
        assertEquals(0, runs.get());
    }

    @Test
    void taskThrows_stillReleasesLockAndPropagates() {
        when(valueOps.setIfAbsent(anyString(), anyString(), anyLong(), any())).thenReturn(true);

        assertThrows(IllegalStateException.class, () -> lock.runExclusively("reconciler", 60_000L, () -> {
            throw new IllegalStateException("boom");
        }));

        captureReleaseArgs();
    }

    @Test
    void taskLongerThanAtLeast_deletesLock() {
        when(valueOps.setIfAbsent(anyString(), anyString(), anyLong(), any())).thenReturn(true);

        lock.runExclusively("reconciler", 20_000L, 0L, () -> { });

        assertEquals("0", captureReleaseArgs().get(1));
    }

    @Test
    void lockDurations_scaleWithIntervalAndHaveFloor() {
        assertEquals(180_000L, ScheduledTaskLock.lockAtMostFor(60_000L));
        assertEquals(10_000L, ScheduledTaskLock.lockAtMostFor(3_000L));
        assertEquals(48_000L, ScheduledTaskLock.lockAtLeastFor(60_000L));
        assertEquals(2_400L, ScheduledTaskLock.lockAtLeastFor(3_000L));
    }
}
