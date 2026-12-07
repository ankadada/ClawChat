package com.anka.clawbot

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class PhoneTakeoverCoordinatorTest {

    @Test
    fun awaitDecisionWakesImmediatelyOnDoneAndRunsCleanup() {
        val registry = TakeoverRegistry()
        val started = CountDownLatch(1)
        val finishedDecision = AtomicReference<String?>(null)
        val resultRef = AtomicReference<String?>(null)

        val worker = Thread {
            val decision = registry.awaitDecision(
                requestId = "req-1",
                sessionId = "sess-a",
                reason = "请完成滑块验证",
                timeoutMs = 5_000L,
                onStart = { started.countDown() },
                onFinish = { finishedDecision.set(it) },
            )
            resultRef.set(decision)
        }
        worker.start()
        assertTrue(started.await(2, TimeUnit.SECONDS))
        assertEquals(1, registry.activeCount())

        assertTrue(registry.resolve("req-1", TakeoverRegistry.DECISION_DONE))
        // Second resolve is ignored.
        assertFalse(registry.resolve("req-1", TakeoverRegistry.DECISION_SKIPPED))

        worker.join(2_000L)
        assertEquals(TakeoverRegistry.DECISION_DONE, resultRef.get())
        assertEquals(TakeoverRegistry.DECISION_DONE, finishedDecision.get())
        assertEquals(0, registry.activeCount())
    }

    @Test
    fun awaitDecisionSupportsSkipTimeoutAndCancelAll() {
        val registry = TakeoverRegistry()

        // Timeout case.
        val timeoutFinished = AtomicReference<String?>(null)
        val timedOut = registry.awaitDecision(
            requestId = "req-timeout",
            sessionId = "sess-b",
            reason = "test",
            timeoutMs = 30L,
            onFinish = { timeoutFinished.set(it) },
        )
        assertEquals(TakeoverRegistry.DECISION_TIMEOUT, timedOut)
        assertEquals(TakeoverRegistry.DECISION_TIMEOUT, timeoutFinished.get())

        // Unknown requestId fails cleanly.
        assertFalse(registry.resolve("nonexistent", TakeoverRegistry.DECISION_DONE))
        // Invalid decision rejected.
        assertFalse(registry.resolve("req-timeout", "invalid_choice"))

        // cancelAll unblocks active waiters.
        val started = CountDownLatch(1)
        val decisionRef = AtomicReference<String?>(null)
        val cancelFinished = AtomicReference<String?>(null)
        val worker = Thread {
            decisionRef.set(
                registry.awaitDecision(
                    requestId = "req-cancel",
                    sessionId = "sess-c",
                    reason = "支付验证",
                    timeoutMs = 5_000L,
                    onStart = { started.countDown() },
                    onFinish = { cancelFinished.set(it) },
                ),
            )
        }
        worker.start()
        assertTrue(started.await(2, TimeUnit.SECONDS))
        registry.cancelAll(TakeoverRegistry.DECISION_CANCELLED)
        worker.join(2_000L)
        assertEquals(TakeoverRegistry.DECISION_CANCELLED, decisionRef.get())
        assertEquals(TakeoverRegistry.DECISION_CANCELLED, cancelFinished.get())
        assertEquals(0, registry.activeCount())
    }
}
