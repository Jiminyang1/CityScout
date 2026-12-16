package com.hmdp.service.impl;

import com.hmdp.entity.VoucherOrder;
import com.hmdp.utils.ScheduledTaskLock;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;

import jakarta.annotation.Resource;
import java.time.LocalDateTime;
import java.util.List;

@Slf4j
@Service
public class OrderTimeoutService {

    @Resource
    private VoucherOrderTxService voucherOrderTxService;

    @Value("${app.order.unpaid-timeout-minutes:15}")
    private long unpaidTimeoutMinutes;

    @Value("${app.order.timeout-scan-limit:100}")
    private int timeoutScanLimit;

    @Value("${app.order.timeout-scan-fixed-delay-ms:30000}")
    private long fixedDelayMs = 30000L;

    @Resource
    private ScheduledTaskLock scheduledTaskLock;

    @Scheduled(fixedDelayString = "${app.order.timeout-scan-fixed-delay-ms:30000}")
    public void cancelExpiredUnpaidOrders() {
        // 多实例时只让一个实例扫描；即使并发执行，cancelUnpaidOrder 的 status=1 条件更新也只会成功一次
        scheduledTaskLock.runExclusively("order-timeout", fixedDelayMs, this::cancelExpiredUnpaidOrdersOnce);
    }

    void cancelExpiredUnpaidOrdersOnce() {
        LocalDateTime expireBefore = LocalDateTime.now().minusMinutes(unpaidTimeoutMinutes);
        List<VoucherOrder> orders = voucherOrderTxService.listExpiredUnpaidOrders(expireBefore, timeoutScanLimit);
        int expired = 0;
        for (VoucherOrder order : orders) {
            try {
                if (voucherOrderTxService.cancelUnpaidOrder(order.getId(), order.getUserId())) {
                    expired++;
                }
            } catch (RuntimeException e) {
                log.warn("未支付订单超时取消失败, orderId={}", order.getId(), e);
            }
        }
        if (expired > 0) {
            log.info("未支付订单超时取消完成, count={}, expireBefore={}", expired, expireBefore);
        }
    }
}
