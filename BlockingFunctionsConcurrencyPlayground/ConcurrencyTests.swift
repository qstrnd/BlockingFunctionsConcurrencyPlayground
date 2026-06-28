import Foundation

// MARK: - Configuration

/// Duration of the simulated blocking call per task.
let blockingDurationMs: Int = 500

/// Number of tasks submitted to each actor (total = 2 ×).
let tasksPerActor: Int = 10

// MARK: - Blocking simulation
//
// Thread.sleep blocks the OS thread, preventing Swift's cooperative thread pool
// from reusing it for other suspended tasks.
//
// Real-world equivalents that cause the same problem:
//   getaddrinfo("example.com", nil, nil, nil)   — C-level DNS resolution
//   read(fd, &buf, count)                        — blocking file / socket I/O
//   DispatchSemaphore(value: 0).wait()           — semaphore without timeout
//   recv(socketFd, &buf, bufLen, 0)              — blocking socket receive
nonisolated func simulateBlocking() {
    Thread.sleep(forTimeInterval: Double(blockingDurationMs) / 1000.0)
}

// MARK: - Helpers

nonisolated func ts(_ date: Date = Date()) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: date)
}

private nonisolated func pad(_ n: Int) -> String { String(format: "%02d", n) }
private nonisolated func elapsedMs(_ a: Date, _ b: Date) -> Int {
    Int(b.timeIntervalSince(a) * 1000)
}

// MARK: - Starvation tracker

private actor StarvationTracker {
    private(set) var count = 0
    func record() { count += 1 }
    var summary: String {
        count == 0
            ? "✅ No starvation detected"
            : "⚠️  Starvation detected \(count) time(s)"
    }
}

// MARK: - Starvation monitor
//
// Periodically tries to wake up after a known delay via Task.sleep.
// Task.sleep is a proper suspension — it frees its thread while waiting.
// When it's ready to resume, it needs a free thread from the cooperative pool.
// If all threads are blocked, the wake-up is delayed → starvation detected.

private func makeStarvationMonitor(
    tracker: StarvationTracker,
    emit: @escaping @Sendable (String) -> Void
) -> Task<Void, Never> {
    Task.detached {
        let expectedSec = 0.05
        while !Task.isCancelled {
            let t0 = Date()
            try? await Task.sleep(nanoseconds: 50_000_000)
            let excessMs = Int((Date().timeIntervalSince(t0) - expectedSec) * 1000)
            if excessMs > 20 {
                await tracker.record()
                emit("⚠️  POOL STARVED — monitor woke \(excessMs)ms late [\(ts())]")
            }
        }
    }
}

// MARK: - Countdown
//
// Tracks in-flight tasks and fires `done` when the last one calls tick().

private actor Countdown {
    private var remaining: Int
    private let done: @Sendable () -> Void
    init(_ n: Int, done: @escaping @Sendable () -> Void) {
        remaining = n
        self.done = done
    }
    func tick() { remaining -= 1; if remaining == 0 { done() } }
}

// MARK: - Actor-isolated work: Test 2 (offload blocking to a serial DispatchQueue)
//
// The `await withCheckedContinuation` suspension yields the actor's cooperative
// thread back to the pool — no starvation. However, because all 100 tasks share
// ONE serial queue, the blocking calls themselves are serialised on that queue.
// The actors drain quickly (each task suspends immediately), but the serial queue
// processes work one-at-a-time: expected total ≈ tasksPerActor * 2 * blockingDurationMs.

private let blockingSerialQueue = DispatchQueue(label: "com.example.blockingSerial")

@GlobalActor1
func actor1BlockOnQueue() async -> (start: Date, end: Date) {
    let s = Date()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        blockingSerialQueue.async { simulateBlocking(); c.resume() }
    }
    return (s, Date())
}

@GlobalActor2
func actor2BlockOnQueue() async -> (start: Date, end: Date) {
    let s = Date()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        blockingSerialQueue.async { simulateBlocking(); c.resume() }
    }
    return (s, Date())
}

// MARK: - Test runners
//
// Neither function is async. Each spawns Task.detached for every job and uses
// a Countdown actor to detect completion and fire the onDone callback.

func runTest1(emit: @escaping @Sendable (String) -> Void, onDone: @escaping @Sendable () -> Void = {}) {
    let coreCount = ProcessInfo.processInfo.activeProcessorCount
    let totalTasks = tasksPerActor * 2
    let rounds = Int(ceil(Double(totalTasks) / Double(coreCount)))
    let testStart = Date()
    emit("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    emit("TEST 1 — Block directly on cooperative pool threads (causes starvation)")
    emit("  \(totalTasks) nonisolated tasks × \(blockingDurationMs)ms  |  CPU cores (pool threads): \(coreCount)")
    emit("  All \(totalTasks) tasks start simultaneously. First \(coreCount) grab every pool thread and block.")
    emit("  Remaining \(max(0, totalTasks - coreCount)) tasks + starvation monitor are queued with no thread to run on.")
    emit("  Expected total: ~\(rounds * blockingDurationMs)ms  (\(totalTasks) tasks in \(rounds) rounds of \(coreCount))")
    emit("▶ start  \(ts(testStart))")

    let tracker = StarvationTracker()
    let monitor = makeStarvationMonitor(tracker: tracker, emit: emit)

    let countdown = Countdown(totalTasks) {
        monitor.cancel()
        Task.detached {
            let summary = await tracker.summary
            emit(summary)
            emit("■ end    \(ts())  |  total \(elapsedMs(testStart, Date()))ms")
            emit("")
            onDone()
        }
    }

    // No actor hop — each Task.detached runs directly on a cooperative pool thread
    // and immediately blocks it. With totalTasks > coreCount, all pool threads fill
    // up in the first round and the starvation monitor cannot be scheduled.
    for i in 0..<tasksPerActor {
        Task.detached {
            let s = Date()
            simulateBlocking()
            let e = Date()
            emit("  A1/\(pad(i))  \(ts(s)) → \(ts(e))  \(elapsedMs(s, e))ms")
            await countdown.tick()
        }
    }
    for i in 0..<tasksPerActor {
        Task.detached {
            let s = Date()
            simulateBlocking()
            let e = Date()
            emit("  A2/\(pad(i))  \(ts(s)) → \(ts(e))  \(elapsedMs(s, e))ms")
            await countdown.tick()
        }
    }
}

func runTest2(emit: @escaping @Sendable (String) -> Void, onDone: @escaping @Sendable () -> Void = {}) {
    let testStart = Date()
    emit("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    emit("TEST 2 — Block via serial DispatchQueue")
    emit("  \(tasksPerActor * 2) tasks × \(blockingDurationMs)ms  |  \(tasksPerActor) on GlobalActor1 + \(tasksPerActor) on GlobalActor2")
    emit("  Each task suspends (await) — actor threads freed, no pool starvation.")
    emit("  All blocking funnels through ONE serial queue → serialised externally.")
    emit("  Expected total: ~\(tasksPerActor * 2 * blockingDurationMs)ms  (serial queue, cooperative pool free)")
    emit("▶ start  \(ts(testStart))")

    let tracker = StarvationTracker()
    let monitor = makeStarvationMonitor(tracker: tracker, emit: emit)

    let countdown = Countdown(tasksPerActor * 2) {
        monitor.cancel()
        Task.detached {
            let summary = await tracker.summary
            emit(summary)
            emit("■ end    \(ts())  |  total \(elapsedMs(testStart, Date()))ms")
            emit("")
            onDone()
        }
    }

    for i in 0..<tasksPerActor {
        Task.detached {
            let (s, e) = await actor1BlockOnQueue()
            emit("  A1/\(pad(i))  \(ts(s)) → \(ts(e))  \(elapsedMs(s, e))ms")
            await countdown.tick()
        }
    }
    for i in 0..<tasksPerActor {
        Task.detached {
            let (s, e) = await actor2BlockOnQueue()
            emit("  A2/\(pad(i))  \(ts(s)) → \(ts(e))  \(elapsedMs(s, e))ms")
            await countdown.tick()
        }
    }
}
