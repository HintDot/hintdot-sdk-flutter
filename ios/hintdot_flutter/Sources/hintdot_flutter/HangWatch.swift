import Foundation

/// Asks the app's main thread for an answer twice a second, from a queue of its own, while started.
///
/// An answer later than `reportFrom` is handed to `onSilence` on the main thread: when it was asked for (epoch
/// milliseconds), how long it took, and the longest gap between this queue's own checks meanwhile. A long gap means the
/// whole process was suspended, not that the app froze: Dart decides. After `markFrom` without an answer a mark file says
/// so, and the answer deletes it. Start and stop from the main thread.
final class HangWatch {
  private let onSilence: (_ since: Int64, _ durationMs: Int64, _ gapMs: Int64) -> Void
  private var run: Run?

  init(onSilence: @escaping (_ since: Int64, _ durationMs: Int64, _ gapMs: Int64) -> Void) {
    self.onSilence = onSilence
  }

  func start(mark: String, reportFrom: TimeInterval, markFrom: TimeInterval) {
    stop()
    let next = Run(mark: mark, reportFrom: reportFrom, markFrom: markFrom, onSilence: onSilence)
    run = next
    next.start()
  }

  func stop() {
    run?.end()
    run = nil
  }

  private final class Run {
    private static let period: TimeInterval = 0.5

    private let mark: String
    private let reportFrom: TimeInterval
    private let markFrom: TimeInterval
    private let onSilence: (Int64, Int64, Int64) -> Void
    private let queue = DispatchQueue(label: "com.hintdot.hang-watch", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    private let lock = NSLock()

    /* All below under the lock. Times are the system's uptime but askedWall. */
    private var ended = false
    private var waiting = false
    private var marked = false
    private var askedAt: TimeInterval = 0
    private var askedWall: Int64 = 0
    private var countedFrom: TimeInterval = 0
    private var checkedAt = ProcessInfo.processInfo.systemUptime
    private var longestGap: TimeInterval = 0

    init(
      mark: String, reportFrom: TimeInterval, markFrom: TimeInterval,
      onSilence: @escaping (Int64, Int64, Int64) -> Void
    ) {
      self.mark = mark
      self.reportFrom = reportFrom
      self.markFrom = markFrom
      self.onSilence = onSilence
      timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() {
      timer.schedule(deadline: .now(), repeating: Run.period, leeway: .milliseconds(50))
      timer.setEventHandler { [weak self] in self?.check() }
      timer.resume()
    }

    func end() {
      timer.cancel()
      lock.lock()
      ended = true
      unmark()
      lock.unlock()
    }

    private func check() {
      lock.lock()
      defer { lock.unlock() }
      if ended {
        return
      }
      let now = ProcessInfo.processInfo.systemUptime
      let gap = now - checkedAt
      checkedAt = now
      if !waiting {
        waiting = true
        askedAt = now
        askedWall = Int64(Date().timeIntervalSince1970 * 1000)
        countedFrom = now
        longestGap = 0
        DispatchQueue.main.async { [weak self] in self?.answer() }
        return
      }
      longestGap = max(longestGap, gap)
      if gap > markFrom {
        /* The process was suspended: the count starts again. */
        countedFrom = now
      } else if !marked && now - countedFrom >= markFrom {
        marked = write()
      }
    }

    private func answer() {
      lock.lock()
      if ended {
        lock.unlock()
        return
      }
      let now = ProcessInfo.processInfo.systemUptime
      let since = askedWall
      let duration = now - askedAt
      let gap = max(longestGap, now - checkedAt)
      waiting = false
      unmark()
      lock.unlock()
      if duration >= reportFrom {
        onSilence(since, Int64(duration * 1000), Int64(gap * 1000))
      }
    }

    /* False when there is no folder yet or the disk is full: tried again at the next check. */
    private func write() -> Bool {
      let line = "\(ProcessInfo.processInfo.processIdentifier) \(askedWall)"
      do {
        try line.write(toFile: mark, atomically: true, encoding: .utf8)
        return true
      } catch {
        return false
      }
    }

    private func unmark() {
      if marked {
        try? FileManager.default.removeItem(atPath: mark)
        marked = false
      }
    }
  }
}
