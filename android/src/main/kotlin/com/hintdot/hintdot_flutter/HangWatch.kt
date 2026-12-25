package com.hintdot.hintdot_flutter

import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import java.io.File
import java.io.IOException

/**
 * Asks the app's main thread for an answer twice a second, from a thread of its own, while started.
 *
 * An answer later than `reportFromMs` is handed to [onSilence] on the main thread: when it was asked for (epoch
 * milliseconds), how long it took, and the longest gap between this thread's own checks meanwhile. A long gap means the
 * whole process was suspended, not that the app froze: Dart decides. After `markFromMs` without an answer a mark file says
 * so, and the answer deletes it. Start and stop from the main thread.
 */
internal class HangWatch(private val onSilence: (since: Long, durationMs: Long, gapMs: Long) -> Unit) {
    private var run: Run? = null

    fun start(mark: File, reportFromMs: Long, markFromMs: Long) {
        stop()
        run = Run(mark, reportFromMs, markFromMs).also { it.start() }
    }

    fun stop() {
        run?.end()
        run = null
    }

    private inner class Run(
        private val mark: File,
        private val reportFromMs: Long,
        private val markFromMs: Long,
    ) : Thread("HintDot hang watch") {
        private val main = Handler(Looper.getMainLooper())
        private val lock = Any()

        /* All below under the lock. Times are uptimeMillis but askedWall. */
        private var ended = false
        private var waiting = false
        private var marked = false
        private var askedAt = 0L
        private var askedWall = 0L
        private var countedFrom = 0L
        private var checkedAt = SystemClock.uptimeMillis()
        private var longestGap = 0L

        init {
            isDaemon = true
        }

        override fun run() {
            try {
                while (check()) {
                    sleep(PERIOD_MS)
                }
            } catch (e: InterruptedException) {
                /* Stopped. */
            }
        }

        /* False once ended. */
        private fun check(): Boolean {
            synchronized(lock) {
                if (ended) {
                    return false
                }
                val now = SystemClock.uptimeMillis()
                val gap = now - checkedAt
                checkedAt = now
                if (!waiting) {
                    waiting = true
                    askedAt = now
                    askedWall = System.currentTimeMillis()
                    countedFrom = now
                    longestGap = 0
                    main.post(::answer)
                    return true
                }
                longestGap = maxOf(longestGap, gap)
                if (gap > markFromMs) {
                    /* The process was suspended: the count starts again. */
                    countedFrom = now
                } else if (!marked && now - countedFrom >= markFromMs) {
                    marked = write()
                }
                return true
            }
        }

        private fun answer() {
            val since: Long
            val duration: Long
            val gap: Long
            synchronized(lock) {
                if (ended) {
                    return
                }
                val now = SystemClock.uptimeMillis()
                since = askedWall
                duration = now - askedAt
                gap = maxOf(longestGap, now - checkedAt)
                waiting = false
                unmark()
            }
            if (duration >= reportFromMs) {
                onSilence(since, duration, gap)
            }
        }

        fun end() {
            synchronized(lock) {
                ended = true
                unmark()
            }
            interrupt()
        }

        private fun write(): Boolean = try {
            mark.writeText("${Process.myPid()} $askedWall")
            true
        } catch (e: IOException) {
            /* No folder yet or a full disk: tried again at the next check. */
            false
        }

        private fun unmark() {
            if (marked) {
                mark.delete()
                marked = false
            }
        }
    }

    private companion object {
        const val PERIOD_MS = 500L
    }
}
