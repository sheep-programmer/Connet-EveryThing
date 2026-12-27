package dev.cet.cet_app

import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/** Gives queued input a lifetime shorter than the session/service that queued it. */
internal class RemoteActionGate(private val connected: () -> Boolean) {
    private val generation = AtomicLong(0)
    fun invalidate() { generation.incrementAndGet() }
    fun currentEpoch(): Long = generation.get()
    fun isCurrent(expected: Long): Boolean = generation.get() == expected && connected()
    fun action(expected: Long = currentEpoch()): Action = Action(expected)
    inner class Action internal constructor(private val expected: Long) {
        private val state = AtomicInteger(0) // queued, running, complete, cancelled
        fun cancel() { state.compareAndSet(0, 3) }
        fun run(block: () -> Unit): Boolean {
            if (!state.compareAndSet(0, 1)) return false
            if (!isCurrent(expected)) { state.set(3); return false }
            try { block() } finally { state.set(2) }
            return true
        }
    }
}
