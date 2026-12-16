package com.hmdp.service.impl;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.hmdp.entity.OrderFailed;
import com.hmdp.entity.VoucherOrder;
import com.hmdp.mapper.OrderFailedMapper;
import com.hmdp.mapper.VoucherOrderMapper;
import com.hmdp.mq.OrderCreatedEvent;
import com.hmdp.utils.ScheduledTaskLock;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.ArgumentCaptor;
import org.mockito.InjectMocks;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;
import org.springframework.data.redis.core.HashOperations;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.ValueOperations;
import org.springframework.data.redis.core.ZSetOperations;
import org.springframework.data.redis.core.script.RedisScript;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.test.util.ReflectionTestUtils;

import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.TimeUnit;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.*;

@ExtendWith(MockitoExtension.class)
class OrderReconcilerServiceTest {

    /** 单实例测试里锁总是拿得到：直接执行任务。 */
    @Mock
    private ScheduledTaskLock scheduledTaskLock;


    @InjectMocks
    private OrderReconcilerService reconciler;

    @Mock
    private StringRedisTemplate stringRedisTemplate;

    @Mock
    private VoucherOrderMapper voucherOrderMapper;

    @Mock
    private OrderFailedMapper orderFailedMapper;

    @Mock
    private VoucherOrderTxService voucherOrderTxService;

    @Mock
    private KafkaTemplate<String, String> kafkaTemplate;

    @Mock
    private ObjectMapper objectMapper;

    @Mock
    private ZSetOperations<String, String> zSetOps;

    @Mock
    private HashOperations<String, Object, Object> hashOps;

    @Mock
    private ValueOperations<String, String> valueOps;

    @BeforeEach
    void setUp() {
        lenient().when(scheduledTaskLock.runExclusively(anyString(), anyLong(), any(Runnable.class)))
                .thenAnswer(inv -> {
                    inv.getArgument(2, Runnable.class).run();
                    return true;
                });
        ReflectionTestUtils.setField(reconciler, "orderCreatedTopic", "order.created");
        ReflectionTestUtils.setField(reconciler, "ageThresholdSeconds", 90L);
        ReflectionTestUtils.setField(reconciler, "batchSize", 200);
        ReflectionTestUtils.setField(reconciler, "releaseRetryBatchSize", 100);
        lenient().when(stringRedisTemplate.opsForZSet()).thenReturn(zSetOps);
        lenient().when(stringRedisTemplate.opsForHash()).thenReturn(hashOps);
        lenient().when(stringRedisTemplate.opsForValue()).thenReturn(valueOps);
    }

    /** 捕获推迟 index 的 Lua 调用参数：[score, member]。 */
    @SuppressWarnings("unchecked")
    private List<String> captureDeferArgs() {
        ArgumentCaptor<String> score = ArgumentCaptor.forClass(String.class);
        ArgumentCaptor<String> member = ArgumentCaptor.forClass(String.class);
        verify(stringRedisTemplate).execute(
                any(RedisScript.class), eq(List.of("seckill:pending:index")), score.capture(), member.capture());
        return List.of(score.getValue(), member.getValue());
    }

    @SuppressWarnings("unchecked")
    private void verifyNoDefer() {
        verify(stringRedisTemplate, never()).execute(any(RedisScript.class), anyList(), any(), any());
    }

    private void stubRepublishable(long orderId, String member) throws Exception {
        stubCandidates(member);
        when(voucherOrderMapper.selectById(orderId)).thenReturn(null);
        when(orderFailedMapper.selectById(orderId)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:" + orderId)).thenReturn(false);
        Map<Object, Object> pending = new HashMap<>();
        pending.put("userId", "9");
        pending.put("requestId", "req-" + orderId);
        when(hashOps.entries("seckill:pending:1:" + orderId)).thenReturn(pending);
        when(objectMapper.writeValueAsString(any())).thenReturn("{\"orderId\":" + orderId + "}");
    }

    /** 断言 score 让 member 在 [before, after] + delayMs 这段时间后才重新可见（score + 90s 阈值 = 下次检查时间）。 */
    private static void assertNextCheckAt(String score, long before, long after, long delayMs) {
        long nextCheckAt = Long.parseLong(score) + 90_000L;
        assertTrue(nextCheckAt >= before + delayMs && nextCheckAt <= after + delayMs,
                "nextCheckAt=" + nextCheckAt + " not in [" + (before + delayMs) + ", " + (after + delayMs) + "]");
    }

    private void stubCandidates(String... members) {
        Set<String> set = new LinkedHashSet<>();
        Collections.addAll(set, members);
        when(zSetOps.rangeByScore(eq("seckill:pending:index"), eq(0d), anyDouble(), eq(0L), eq(200L)))
                .thenReturn(set);
    }

    private static double anyDouble() {
        return org.mockito.ArgumentMatchers.anyDouble();
    }

    // ---------- 空场景 ----------

    @Test
    void reconcile_emptyIndex_noop() {
        when(zSetOps.rangeByScore(any(), eq(0d), anyDouble(), eq(0L), eq(200L)))
                .thenReturn(Collections.emptySet());

        reconciler.reconcile();

        verifyNoInteractions(voucherOrderMapper, orderFailedMapper, voucherOrderTxService, kafkaTemplate);
    }

    @Test
    void retryRedisReleases_delegatesToTxService() {
        when(voucherOrderTxService.retryPendingRedisReleases(100)).thenReturn(2);

        reconciler.retryRedisReleases();

        verify(voucherOrderTxService).retryPendingRedisReleases(100);
    }

    // ---------- 分支 1：DB 已存在 → CLEANUP ----------

    @Test
    void reconcile_dbHasOrder_cleansPendingAndIndex() {
        stubCandidates("1:5001");
        when(voucherOrderMapper.selectById(5001L)).thenReturn(new VoucherOrder().setId(5001L));

        reconciler.reconcile();

        verify(stringRedisTemplate).delete("seckill:pending:1:5001");
        verify(zSetOps).remove("seckill:pending:index", "1:5001");
        // 没走 release/republish
        verifyNoInteractions(voucherOrderTxService, kafkaTemplate);
    }

    // ---------- 分支 2：tb_order_failed 已存在 → RELEASE ----------

    @Test
    void reconcile_failedHasRow_callsRelease() {
        stubCandidates("1:5002");
        when(voucherOrderMapper.selectById(5002L)).thenReturn(null);
        when(orderFailedMapper.selectById(5002L)).thenReturn(new OrderFailed().setOrderId(5002L));

        Map<Object, Object> pending = new HashMap<>();
        pending.put("userId", "9");
        pending.put("requestId", "req-1");
        when(hashOps.entries("seckill:pending:1:5002")).thenReturn(pending);

        reconciler.reconcile();

        verify(voucherOrderTxService).releaseRedisReservation(1L, 9L, 5002L, false);
        verifyNoInteractions(kafkaTemplate);
    }

    @Test
    void reconcile_failedHasRow_butPendingMissing_onlyCleansIndex() {
        stubCandidates("1:5003");
        when(voucherOrderMapper.selectById(5003L)).thenReturn(null);
        when(orderFailedMapper.selectById(5003L)).thenReturn(new OrderFailed().setOrderId(5003L));
        when(hashOps.entries("seckill:pending:1:5003")).thenReturn(Collections.emptyMap());

        reconciler.reconcile();

        verify(zSetOps).remove("seckill:pending:index", "1:5003");
        verifyNoInteractions(voucherOrderTxService);
    }

    // ---------- 分支 3：都没有 → REPUBLISH ----------

    @Test
    void reconcile_neitherExists_republishesToKafka() throws Exception {
        stubCandidates("1:5004");
        when(voucherOrderMapper.selectById(5004L)).thenReturn(null);
        when(orderFailedMapper.selectById(5004L)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:5004")).thenReturn(false);

        Map<Object, Object> pending = new HashMap<>();
        pending.put("userId", "9");
        pending.put("requestId", "req-zzz");
        when(hashOps.entries("seckill:pending:1:5004")).thenReturn(pending);
        when(objectMapper.writeValueAsString(any())).thenReturn("{\"orderId\":5004}");

        reconciler.reconcile();

        verify(kafkaTemplate).send(eq("order.created"), eq("9"), eq("{\"orderId\":5004}"));
        verifyNoInteractions(voucherOrderTxService);
    }

    @Test
    void reconcile_neitherExists_butDltFenceExists_skipsRepublish() {
        stubCandidates("1:5009");
        when(voucherOrderMapper.selectById(5009L)).thenReturn(null);
        when(orderFailedMapper.selectById(5009L)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:5009")).thenReturn(true);

        reconciler.reconcile();

        verifyNoInteractions(kafkaTemplate, voucherOrderTxService);
        verify(hashOps, never()).entries(anyString());
    }

    @Test
    void reconcile_neitherExists_butPendingMissing_skipsAndRemovesIndex() {
        stubCandidates("1:5005");
        when(voucherOrderMapper.selectById(5005L)).thenReturn(null);
        when(orderFailedMapper.selectById(5005L)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:5005")).thenReturn(false);
        when(hashOps.entries("seckill:pending:1:5005")).thenReturn(Collections.emptyMap());

        reconciler.reconcile();

        verify(zSetOps).remove("seckill:pending:index", "1:5005");
        verifyNoInteractions(kafkaTemplate, voucherOrderTxService);
    }

    @Test
    void reconcile_neitherExists_butPendingMissingUserId_skipsWithoutRemove() {
        stubCandidates("1:5006");
        when(voucherOrderMapper.selectById(5006L)).thenReturn(null);
        when(orderFailedMapper.selectById(5006L)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:5006")).thenReturn(false);

        Map<Object, Object> pending = new HashMap<>();
        pending.put("requestId", "req-x");
        // userId 缺失
        when(hashOps.entries("seckill:pending:1:5006")).thenReturn(pending);

        reconciler.reconcile();

        // 不重投，也不清 index (因为可能只是数据残缺,reconciler 下一轮可再试)
        verifyNoInteractions(kafkaTemplate, voucherOrderTxService);
        verify(zSetOps, never()).remove(any(), eq("1:5006"));
    }

    // ---------- 重投退避 / fence 推后 ----------

    @Test
    void reconcile_firstRepublish_defersIndexByInitialBackoff() throws Exception {
        stubRepublishable(5201L, "1:5201:9");
        when(valueOps.increment("seckill:republish:5201")).thenReturn(1L);

        long before = System.currentTimeMillis();
        reconciler.reconcile();
        long after = System.currentTimeMillis();

        verify(kafkaTemplate).send(eq("order.created"), eq("9"), eq("{\"orderId\":5201}"));
        verify(stringRedisTemplate).expire("seckill:republish:5201", 24 * 3600L, TimeUnit.SECONDS);
        List<String> args = captureDeferArgs();
        assertEquals("1:5201:9", args.get(1));
        assertNextCheckAt(args.get(0), before, after, 60_000L);
        // 推后而不是删除：消费者落库后 afterCommit 才清 index
        verify(zSetOps, never()).remove(any(), eq("1:5201:9"));
    }

    @Test
    void reconcile_thirdRepublish_backsOffExponentially() throws Exception {
        stubRepublishable(5202L, "1:5202:9");
        when(valueOps.increment("seckill:republish:5202")).thenReturn(3L);

        long before = System.currentTimeMillis();
        reconciler.reconcile();
        long after = System.currentTimeMillis();

        assertNextCheckAt(captureDeferArgs().get(0), before, after, 240_000L);
    }

    @Test
    void reconcile_republishCounterFails_stillRepublishes() throws Exception {
        stubRepublishable(5203L, "1:5203:9");
        when(valueOps.increment("seckill:republish:5203")).thenThrow(new RuntimeException("redis down"));

        reconciler.reconcile();

        verify(kafkaTemplate).send(eq("order.created"), eq("9"), eq("{\"orderId\":5203}"));
        verifyNoDefer();
    }

    @Test
    void reconcile_serializationFails_doesNotDefer() throws Exception {
        stubRepublishable(5204L, "1:5204:9");
        when(objectMapper.writeValueAsString(any())).thenThrow(new RuntimeException("boom"));

        reconciler.reconcile();

        verifyNoInteractions(kafkaTemplate, valueOps);
        verifyNoDefer();
    }

    @Test
    void reconcile_fenced_defersIndexWithoutCountingRepublish() {
        stubCandidates("1:5205:9");
        when(voucherOrderMapper.selectById(5205L)).thenReturn(null);
        when(orderFailedMapper.selectById(5205L)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:5205")).thenReturn(true);

        long before = System.currentTimeMillis();
        reconciler.reconcile();
        long after = System.currentTimeMillis();

        List<String> args = captureDeferArgs();
        assertEquals("1:5205:9", args.get(1));
        assertNextCheckAt(args.get(0), before, after, 60_000L);
        verifyNoInteractions(kafkaTemplate, valueOps);
    }

    @Test
    void republishBackoff_doublesAndCaps() {
        assertEquals(60_000L, reconciler.republishBackoffMs(0));
        assertEquals(60_000L, reconciler.republishBackoffMs(1));
        assertEquals(120_000L, reconciler.republishBackoffMs(2));
        assertEquals(480_000L, reconciler.republishBackoffMs(4));
        assertEquals(600_000L, reconciler.republishBackoffMs(5));
        assertEquals(600_000L, reconciler.republishBackoffMs(Long.MAX_VALUE));
    }

    // ---------- 非法 member ----------

    @Test
    void reconcile_invalidMember_removedFromIndex() {
        stubCandidates("garbage_no_colon");

        reconciler.reconcile();

        verify(zSetOps).remove("seckill:pending:index", "garbage_no_colon");
        verifyNoInteractions(voucherOrderMapper, orderFailedMapper);
    }

    @Test
    void reconcile_nonNumericMember_removedFromIndex() {
        stubCandidates("abc:def");

        reconciler.reconcile();

        verify(zSetOps).remove("seckill:pending:index", "abc:def");
        verifyNoInteractions(voucherOrderMapper, orderFailedMapper);
    }

    // ---------- 异常隔离 ----------

    @Test
    void reconcile_exceptionInOneItem_doesNotAbortBatch() {
        stubCandidates("1:5007", "1:5008");
        when(voucherOrderMapper.selectById(5007L)).thenThrow(new RuntimeException("DB down"));
        when(voucherOrderMapper.selectById(5008L))
                .thenReturn(new VoucherOrder().setId(5008L));

        reconciler.reconcile();

        // 5008 仍然被清理
        verify(stringRedisTemplate).delete("seckill:pending:1:5008");
        verify(zSetOps).remove("seckill:pending:index", "1:5008");
    }

    // ---------- 新格式 member：{voucherId}:{orderId}:{userId} ----------

    @Test
    void reconcile_newFormat_dbHasOrder_removesExactMember() {
        stubCandidates("1:5101:9");
        when(voucherOrderMapper.selectById(5101L)).thenReturn(new VoucherOrder().setId(5101L));

        reconciler.reconcile();

        verify(stringRedisTemplate).delete("seckill:pending:1:5101");
        verify(zSetOps).remove("seckill:pending:index", "1:5101:9");
        verifyNoInteractions(voucherOrderTxService, kafkaTemplate);
    }

    @Test
    void reconcile_newFormat_pendingHashLost_republishesWithUserIdFromIndex() throws Exception {
        stubCandidates("1:5102:9");
        when(voucherOrderMapper.selectById(5102L)).thenReturn(null);
        when(orderFailedMapper.selectById(5102L)).thenReturn(null);
        when(stringRedisTemplate.hasKey("seckill:dlt:fence:5102")).thenReturn(false);
        when(hashOps.entries("seckill:pending:1:5102")).thenReturn(Collections.emptyMap());
        when(objectMapper.writeValueAsString(any())).thenReturn("{\"orderId\":5102}");

        reconciler.reconcile();

        ArgumentCaptor<Object> event = ArgumentCaptor.forClass(Object.class);
        verify(objectMapper).writeValueAsString(event.capture());
        OrderCreatedEvent sent = (OrderCreatedEvent) event.getValue();
        assertEquals(5102L, sent.getOrderId());
        assertEquals(9L, sent.getUserId());
        assertEquals(1L, sent.getVoucherId());
        assertEquals("reconcile-5102", sent.getRequestId());
        verify(kafkaTemplate).send(eq("order.created"), eq("9"), eq("{\"orderId\":5102}"));
        // 不清 index：等消费者落库后 afterCommit 清理，或者下一轮 reconciler 再处理
        verify(zSetOps, never()).remove(any(), eq("1:5102:9"));
    }

    @Test
    void reconcile_newFormat_failedOrder_pendingLost_noOtherActiveOrder_forceReleases() {
        stubCandidates("1:5103:9");
        when(voucherOrderMapper.selectById(5103L)).thenReturn(null);
        when(orderFailedMapper.selectById(5103L)).thenReturn(new OrderFailed().setOrderId(5103L));
        when(hashOps.entries("seckill:pending:1:5103")).thenReturn(Collections.emptyMap());
        when(voucherOrderMapper.selectCount(any())).thenReturn(0L);

        reconciler.reconcile();

        verify(voucherOrderTxService).releaseRedisReservation(1L, 9L, 5103L, true);
        verifyNoInteractions(kafkaTemplate);
    }

    @Test
    void reconcile_newFormat_failedOrder_pendingLost_userHasOtherActiveOrder_onlyCleansIndex() {
        stubCandidates("1:5104:9");
        when(voucherOrderMapper.selectById(5104L)).thenReturn(null);
        when(orderFailedMapper.selectById(5104L)).thenReturn(new OrderFailed().setOrderId(5104L));
        when(hashOps.entries("seckill:pending:1:5104")).thenReturn(Collections.emptyMap());
        when(voucherOrderMapper.selectCount(any())).thenReturn(1L);

        reconciler.reconcile();

        verify(zSetOps).remove("seckill:pending:index", "1:5104:9");
        verifyNoInteractions(voucherOrderTxService, kafkaTemplate);
    }

    @Test
    void reconcile_newFormat_failedOrder_pendingPresent_releasesWithPendingUser() {
        stubCandidates("1:5105:9");
        when(voucherOrderMapper.selectById(5105L)).thenReturn(null);
        when(orderFailedMapper.selectById(5105L)).thenReturn(new OrderFailed().setOrderId(5105L));
        Map<Object, Object> pending = new HashMap<>();
        pending.put("userId", "9");
        when(hashOps.entries("seckill:pending:1:5105")).thenReturn(pending);

        reconciler.reconcile();

        verify(voucherOrderTxService).releaseRedisReservation(1L, 9L, 5105L, false);
        verify(voucherOrderMapper, never()).selectCount(any());
    }

    @Test
    void reconcile_malformedNewFormatMembers_removedFromIndex() {
        stubCandidates("1:5106:x", "1:2:3:4");

        reconciler.reconcile();

        verify(zSetOps).remove("seckill:pending:index", "1:5106:x");
        verify(zSetOps).remove("seckill:pending:index", "1:2:3:4");
        verifyNoInteractions(voucherOrderMapper, orderFailedMapper);
    }
}
