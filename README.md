# BlockingFunctionsConcurrencyPlayground

A small demo showing how calling blocking APIs directly inside Swift's `async` context holds cooperative thread pool threads hostage, and how offloading that work to a `DispatchQueue` avoids starving the pool.

| Test 1 — starvation detected | Test 2 — no starvation |
|:---:|:---:|
| ![Test 1](Resources/test-1-strarvation.png) | ![Test 2](Resources/test-2-no-strarvation.png) |
| 20 nonisolated tasks block all 12 pool threads simultaneously. Monitor woke 452 ms late. | Tasks suspend via `await` before blocking; pool stays free. No starvation. |

## Background

Swift's cooperative thread pool allocates roughly **one thread per CPU core per QoS priority bucket**. Unlike a traditional thread pool that can park a waiting thread and spin up a new one, the cooperative pool expects every unit of work to either complete quickly or *suspend* — yielding the thread back so other tasks can use it.

When a blocking call such as `Thread.sleep`, `getaddrinfo`, `read`, or `recv` is made directly inside an `async` context, it occupies a pool thread for the entire duration of the call. If enough tasks do this simultaneously, the pool saturates: no thread is available to resume pending tasks or fire timers, and the runtime stalls.

This behaviour is covered by the Swift Evolution proposal [SE-0296](https://github.com/apple/swift-evolution/blob/main/proposals/0296-async-await.md) and discussed in depth on the Swift Forums:

> [Contract to not impede progress in concurrency pool](https://forums.swift.org/t/contract-to-not-impede-progress-in-concurrency-pool/83573)

Key takeaways from that thread:
- The pool cap is **one thread per core, per QoS bucket** — blocking one priority level does not starve another.
- John McCall (Swift core team) clarified that the "don't block" guidance is a *performance tool*, not a strict contract — you will not always see starvation, but you can trigger it with sufficient concurrent blocking tasks.
- A runtime bug means `Task.sleep` on the main actor still requires a cooperative pool thread to resume, so pool pressure can delay timers and other async work even when the main thread itself is free.

## Project structure

```
BlockingFunctionsConcurrencyPlayground/
├── App.swift                 — entry point
├── GlobalActors.swift        — GlobalActor1, GlobalActor2
├── ConcurrencyTests.swift    — blocking simulation, starvation monitor, test runners
└── ContentView.swift         — SwiftUI UI + selectable UITextView log
```

### GlobalActor1 / GlobalActor2

Two custom `@globalActor` types whose executors are borrowed from the cooperative thread pool. Used in Test 2 to show correct actor-based async suspension before offloading blocking work.

### Starvation monitor

A background `Task.detached` that attempts to wake every 50 ms via `Task.sleep`. Because `Task.sleep` is a proper suspension (it frees its thread while waiting), it needs a free pool thread to resume. When the pool is saturated, the monitor's wake-up is delayed — this delay is measured and logged.

```swift
// If the monitor wakes more than 20ms late, the pool had no free thread for it.
let excessMs = Int((Date().timeIntervalSince(t0) - 0.05) * 1000)
if excessMs > 20 { /* starvation */ }
```

### Blocking simulation

```swift
nonisolated func simulateBlocking() {
    Thread.sleep(forTimeInterval: Double(blockingDurationMs) / 1000.0)
}
```

`Thread.sleep` is used as a stand-in for real-world blocking calls that cause the same problem:

| Function | Context |
|---|---|
| `getaddrinfo(host, nil, nil, &res)` | C-level DNS resolution |
| `read(fd, &buf, count)` | Blocking file / socket I/O |
| `recv(socketFd, &buf, bufLen, 0)` | Blocking socket receive |
| `DispatchSemaphore(value: 0).wait()` | Semaphore without timeout |

---

## Test cases

Both tests spawn `tasksPerActor × 2` tasks and run a starvation monitor for the duration. Neither test function is `async` — they fire `Task.detached` jobs and use a `Countdown` actor to detect completion.

### Test 1 — Block directly on cooperative pool threads

```swift
for i in 0..<tasksPerActor {
    Task.detached {       // nonisolated — runs on a cooperative pool thread
        let s = Date()
        simulateBlocking()  // blocks that thread for blockingDurationMs
        let e = Date()
        emit("A1/\(i)  \(ts(s)) → \(ts(e))  \(elapsedMs(s,e))ms")
        await countdown.tick()
    }
}
```

Tasks are nonisolated — there is no actor hop, so each `Task.detached` runs directly on a pool thread and immediately blocks it. All `tasksPerActor × 2` tasks are submitted simultaneously. The first `activeProcessorCount` tasks claim every available thread and block for the full duration. The remaining tasks *and* the starvation monitor are queued with no thread to run on.

**Expected outcome:** starvation is detected during the first blocking round; total time ≈ `ceil(tasks / cores) × blockingDurationMs`.

**Actual result (12-core machine, 20 tasks × 500 ms):**

- 12 tasks start in round 1 at `3:27:23.905` and finish at `3:27:24.407` (~501 ms each).
- Starvation monitor fires: **woke 452 ms late** — it was queued for almost an entire blocking round with no pool thread available.
- Remaining 8 tasks start immediately after the first round completes.
- **Starvation detected 1 time(s) · total 1017 ms**

---

### Test 2 — Block via serial DispatchQueue (actor-isolated)

```swift
@GlobalActor1
func actor1BlockOnQueue() async -> (start: Date, end: Date) {
    let s = Date()
    // Suspending here yields GlobalActor1's cooperative thread back to the pool.
    // The blocking call runs on a DispatchQueue thread instead.
    await withCheckedContinuation { c in
        blockingSerialQueue.async { simulateBlocking(); c.resume() }
    }
    return (s, Date())
}
```

Tasks hop to `GlobalActor1` or `GlobalActor2`, then immediately suspend via `withCheckedContinuation`. The `await` releases the actor's cooperative thread back to the pool before any blocking occurs. The blocking call itself executes on a single serial `DispatchQueue`, so it never touches a pool thread.

Because the DispatchQueue is serial, all 20 tasks funnel through it one at a time — giving a total time of `tasks × blockingDurationMs`. The cooperative pool remains free the entire time.

**Expected outcome:** no starvation; total time ≈ `tasks × blockingDurationMs` (serialised by the DispatchQueue, not by thread exhaustion).

**Actual result (12-core machine, 20 tasks × 500 ms):**

- All 20 tasks start at `3:27:28.741` (actor suspension is near-instant).
- Tasks complete one by one, each ~500 ms after the previous: A1/00 at 505 ms, A2/03 at 1010 ms … A2/00 at 10074 ms.
- Starvation monitor runs freely throughout — no delays logged.
- **No starvation detected · total 10075 ms**

---

## Comparing the two tests

| | Test 1 | Test 2 |
|---|---|---|
| Task isolation | None (nonisolated `Task.detached`) | `@GlobalActor1` / `@GlobalActor2` |
| Blocking happens on | Cooperative pool thread | `DispatchQueue` thread |
| Pool threads occupied | Up to `activeProcessorCount` simultaneously | 0 (tasks suspend before blocking) |
| Starvation | ✅ Detected | ✅ Not detected |
| Total time (20 tasks × 500 ms, 12 cores) | ~1 000 ms (2 rounds of 12) | ~10 000 ms (serial queue) |

The tradeoff is real: Test 2 avoids starvation but the serial `DispatchQueue` becomes the new bottleneck, serialising all 20 blocking calls end-to-end. In production you would choose the queue's concurrency policy (serial vs. concurrent with a width limit) based on the resource being protected — a serial queue is appropriate for a single file handle or database connection; a concurrent queue with a semaphore-based width limit is better for a pool of resources.

## Requirements

- Xcode 16+, Swift 6
- iOS 17+ simulator or device
- Regenerate the `.xcodeproj` after cloning: `xcodegen generate`
