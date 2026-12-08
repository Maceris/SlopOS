/**
 * test_latency (decisions/0196, 17a; design/scheduling.md, Latency): how late a thread on a high-priority budget of a
 * short period wakes for its deadlines, as an audio mixer would, with the CPUs idle, kept to each CPU, and with every
 * CPU running threads of a lower-priority budget flat out. Each run logs its worst, 99.9th percentile and median
 * lateness, in microseconds.
 *
 * What's held to is what an emulator can show of the kernel: under load, 999 wakes in 1000 within LOADED_BOUND, as a
 * wake that waited for a tick, its IPI missed, wouldn't be. The idle runs are logged, not held to: an emulator's idle
 * CPU wakes as its host lets it, to about 1.7 ms under TCG on Windows, and a guest of KVM in a VM can stall tens of
 * milliseconds while halted, its own ticks not coming either.
 */
package test_latency

import compiler from "base:compiler"
import intrinsics from "base:intrinsics"
import runtime from "base:runtime"
import os from "std:os"
import slop_os from "std:os/slop_os"
import process_manager from "std:os/slop_os/process_manager"
import testing from "std:testing"
import log_line from "../../log_line"
import test_kit from "../../test_kit"

#if TARGET_ARCH == .x86_64 {
    import x86_64 from "base:intrinsics/x86_64"
}
#else_if TARGET_ARCH == .arm64 {
    import aarch64 from "base:intrinsics/aarch64"
}
#else_if TARGET_ARCH == .riscv64 {
    import riscv64 from "base:intrinsics/riscv64"
}

NAME :: "test_latency"
/** A millisecond, in nanoseconds. */
MILLISECOND : u64 : 1_000_000
/** The waking thread's period, as a mixer's: 2 ms. */
PERIOD : u64 : 2 * MILLISECOND
/** Its time each period: a quarter of it, far more than a wake takes. */
WAKER_TIME : u64 : PERIOD / 4
/** Its priority, under the root's 255. */
WAKER_PRIORITY : u32 : 250
/** The spinners' priority, far under the waker's. */
SPINNER_PRIORITY : u32 : 10
/** How late 999 wakes in 1000 may be under load: half a tick, so a wake that waited for one fails. */
LOADED_BOUND : u64 : 5 * MILLISECOND
/** How many deadlines each run waits for: 3 seconds of them. */
WAKES : usize : 1500
/** The most CPUs spinners are started for. */
MAX_SPINNERS : usize : 16
/** A whole CPU, in the millionths shares are counted in. */
WHOLE_CPU : u64 : 1_000_000
/**
 * The chaser's period: 25 ms, two ticks and a half, so it spends its time before a tick and then waits in the
 * background band, and its time comes back half a tick from where the last came.
 */
CHASER_PERIOD : u64 : 25 * MILLISECOND
/** Its time each period: 1 ms, which a tick's charge always finds spent. */
CHASER_TIME : u64 : MILLISECOND
/** How many times its time comes back that are measured: 60 of its periods, 1.5 s. */
CHASES : usize : 60
/**
 * A gap in the chaser's running longer than this is a wait for its time: 5 ms, a third of the shortest such wait, and
 * longer than any interrupt's.
 */
WAIT_GAP : u64 : 5 * MILLISECOND
/**
 * How late its time coming back may run it, half the chases at most: a fifth of a tick, where one moved up only at a
 * tick is half a tick late each time, its period being two ticks and a half.
 */
BACK_MEDIAN_BOUND : u64 : 2 * MILLISECOND
/** And 9 in 10 at most: two fifths of a tick. */
BACK_HIGH_BOUND : u64 : 4 * MILLISECOND
/** How long the chaser runs at most, whether or not its waits are seen: 5 s. */
CHASE_LIMIT : u64 : 5_000 * MILLISECOND

/** What the chaser has and finds: its budget, how long it may run, and when it ran again after each wait. */
Chasing :: struct {
    /** The budget it runs on. */
    budget : slop_os.CpuBudget,
    /** A gap in its running at least this long is a wait for its time, in counter ticks. */
    gap : u64,
    /** How long it runs at most, from its first counter read, in counter ticks. */
    limit : u64,
    /** The counter's value when it first ran, then when it ran again after each wait, the first found of them. */
    starts : u64[CHASES + 2],
    /** How many of starts it found, written with a release store once it's done. */
    found : u64,
}

/** What main was given that the tests use. */
Given :: struct {
    /** The debug log, where each run's numbers go. */
    log : slop_os.DebugLog,
    /** The root CPU budget, split for the waker and the spinners; none if main wasn't given it. */
    cpu_budget : slop_os.CpuBudget?,
}

/** What the spinners share: their budget, and whether they're to stop. */
Spinning :: struct {
    /** The budget each spinner runs on. */
    budget : slop_os.CpuBudget,
    /** Set to 1 once they're to stop, read and written atomically. */
    stop : u64,
    /** How many have started spinning, counted atomically. */
    started : u64,
}

/** One run's lateness: its worst, 99.9th percentile and median, in nanoseconds, and whether any wake came early. */
Lateness :: struct {
    worst  : u64,
    high   : u64,
    median : u64,
    early  : bool,
}

/**
 * Spin on the spinners' budget until told to stop.
 *
 * @param data The Spinning, shared with the test.
 */
spin :: fn(data #escaping : any) {
    // An any holds where its value is: here, the Spinning's address
    spinning :: cast[ptr[ptr[mut Spinning]]](data.data)^
    _ = slop_os.thread_use_cpu_budget(spinning.budget)
    _ = intrinsics.interlocked_exchange_add_u64(&spinning.started, 1)
    loop {
        intrinsics.spin_hint()
    }
    while intrinsics.atomic_load_u64_acquire(&spinning.stop) == 0
}

/**
 * Run on the chaser's budget, reading the counter and nothing else, so as never to enter the kernel and be charged in
 * pieces, noting when it runs again after each wait, until it's found them all or it's time to give up.
 *
 * @param data The Chasing, shared with the test.
 */
chase :: fn(data #escaping : any) {
    // An any holds where its value is: here, the Chasing's address
    chasing :: cast[ptr[ptr[mut Chasing]]](data.data)^
    _ = slop_os.thread_use_cpu_budget(chasing.budget)
    last := read_counter()
    chasing.starts[0] = last
    give_up :: last + chasing.limit
    found := cast[usize](1)
    loop {
        now :: read_counter()
        if now - last >= chasing.gap && found < chasing.starts.count {
            chasing.starts[found] = now
            found += 1
        }
        last = now
    }
    while found < chasing.starts.count && last < give_up
    intrinsics.atomic_store_u64_release(&chasing.found, cast[u64](found))
}

/**
 * Read the CPU's counter directly, without entering the kernel.
 *
 * @return The counter, in its own ticks: x86-64's time-stamp counter, AArch64's CNTVCT_EL0, RISC-V's time CSR.
 */
read_counter :: fn() -> u64 {
    #if TARGET_ARCH == .x86_64 {
        return x86_64.rdtsc()
    }
    #else_if TARGET_ARCH == .riscv64 {
        return riscv64.csrr(.TIME)
    }
    #else {
        return aarch64.read_system_register(.CNTVCT_EL0)
    }
}

/**
 * Wake for WAKES deadlines a PERIOD apart, on the calling thread's budget, each waited for on a port with nothing bound
 * to it, and say how late each wake was.
 *
 * @param late Where each wake's lateness goes, in nanoseconds, WAKES of them.
 * @return Whether every wait could be made; false without a port.
 */
measure :: fn(late : mut u64[]) -> bool {
    port :: slop_os.port_create(slop_os.startup_block().budget) or_return false
    defer slop_os.handle_close(cast[slop_os.Handle](port))
    packets : slop_os.Packet[1]
    start :: slop_os.clock_monotonic() or_return false
    for i in 0..<late.count {
        deadline :: start + cast[u64](i + 1) * PERIOD
        _ = slop_os.port_wait(port, packets, deadline)
        now :: slop_os.clock_monotonic() or_else deadline
        late[i] = if now >= deadline { now - deadline } else { ~cast[u64](0) }
    }
    return true
}

/**
 * Sort lateness, and take its worst, 99.9th percentile and median.
 *
 * @param late Each wake's lateness, sorted in place; ~0 for one that came early.
 * @return Its numbers.
 */
summed :: fn(late : mut u64[]) -> Lateness {
    for i in 1..<late.count {
        held :: late[i]
        at := i
        loop {
            if at == 0 || late[at - 1] <= held {
                break
            }
            late[at] = late[at - 1]
            at -= 1
        }
        late[at] = held
    }
    if late.count == 0 {
        return Lateness.{}
    }
    last :: late.count - 1
    high :: (late.count * 999) / 1000
    middle :: late.count / 2
    if last >= late.count || high >= late.count || middle >= late.count {
        return Lateness.{}
    }
    return Lateness.{worst = late[last], high = late[high], median = late[middle], early = late[last] == ~cast[u64](0)}
}

/**
 * Run the waker on a high-priority budget of PERIOD split off the root, measure, and log the numbers.
 *
 * @param t The test's state.
 * @param given What main was given.
 * @param what What the run is, for its log line, as "idle" or "under load".
 * @param cpus The CPUs the waker's kept to, a bit for each, as cpu_budget_set_cpus takes them; 0 for any.
 * @return Its numbers; an error if the budget couldn't be made or the waits couldn't be.
 */
run :: fn(
    t : ptr[mut testing.T],
    given : ptr[Given],
    what : string,
    cpus : u64 = 0
) -> Result[Lateness, testing.Stopped] {
    root :: testing.require_some(t, given.cpu_budget, "the root task grants the root CPU budget")?
    block :: slop_os.startup_block()
    waking :: testing.require_ok(
        t,
        slop_os.cpu_budget_create(root, block.budget, WAKER_PRIORITY, PERIOD, WAKER_TIME),
        "the waker's budget, a quarter of a CPU every 2 ms at priority 250"
    )?
    defer slop_os.handle_close(cast[slop_os.Handle](waking))
    if cpus != 0 {
        testing.require_ok(
            t,
            slop_os.cpu_budget_set_cpus(waking, u64.[cpus]),
            "the waker's budget is kept to its CPUs"
        )?
    }
    testing.require_ok(t, slop_os.thread_use_cpu_budget(waking), "the waker runs on its budget")?
    late, made :: runtime.new_array(u64, WAKES)
    if made != null {
        _ = slop_os.thread_use_cpu_budget(cast[slop_os.CpuBudget](slop_os.NO_HANDLE))
        testing.fail(t, "no memory for the wakes")
        return .Error(.Failed)
    }
    defer runtime.free_array(late)
    measured :: measure(late)
    _ = slop_os.thread_use_cpu_budget(cast[slop_os.CpuBudget](slop_os.NO_HANDLE))
    testing.require(t, measured, "each wait could be made")?
    numbers :: summed(late)
    log_line.write(
        given.log,
        "%: %, % wakes every 2 ms: worst % us, 99.9th % us, median % us",
        NAME,
        what,
        WAKES,
        numbers.worst / 1000,
        numbers.high / 1000,
        numbers.median / 1000
    )
    return .Ok(numbers)
}

/**
 * Say how late the waker wakes with the CPUs idle, on any CPU, kept to the boot CPU, which always ticks, and kept to
 * CPU 1, which stops ticking while it's idle (decisions/0128): never before its deadline; how late is logged, not held
 * to, as an emulator's host decides it.
 *
 * @param t The test's state.
 * @return Ok once it's run; Error if main wasn't given the root budget, or a budget couldn't be made.
 */
wakes_for_its_deadlines_with_the_cpus_idle #test :: fn(t : ptr[mut testing.T]) -> testing.Outcome {
    given :: test_kit.given(t, Given)?
    numbers :: run(t, given, "idle")?
    testing.expect(t, !numbers.early, "no wake comes before its deadline")
    on_boot_cpu :: run(t, given, "idle on CPU 0", 1)?
    testing.expect(t, !on_boot_cpu.early, "nor on the boot CPU")
    on_cpu_1 :: run(t, given, "idle on CPU 1", 2)?
    testing.expect(t, !on_cpu_1.early, "nor on a CPU that stops ticking while it's idle")
    return .Ok
}

/**
 * Check how late the waker wakes while a spinner on a lower-priority budget runs on every CPU, which its priority
 * preempts: never before its deadline, and 999 wakes in 1000 within LOADED_BOUND.
 *
 * @param t The test's state.
 * @return Ok once it's run; Error if main wasn't given the root budget, or a budget or a spinner couldn't be made.
 */
wakes_for_its_deadlines_with_every_cpu_busy #test :: fn(t : ptr[mut testing.T]) -> testing.Outcome {
    given :: test_kit.given(t, Given)?
    root :: testing.require_some(t, given.cpu_budget, "the root task grants the root CPU budget")?
    whole :: testing.require_some(t, slop_os.cpu_budget_describe(root), "the root budget can be described")?
    cpus :: cast[usize](whole.share / WHOLE_CPU)
    block :: slop_os.startup_block()
    // Every CPU's time but the waker's and a little, so the split fits; past it, the spinners run in the background
    spare :: whole.share - WHOLE_CPU / 2
    spinner_time :: (10 * MILLISECOND * spare) / WHOLE_CPU
    // On the heap, as the spinners' threads have it
    spinning :: runtime.new(Spinning)
    defer runtime.free(spinning)
    spinning.budget = testing.require_ok(
        t,
        slop_os.cpu_budget_create(root, block.budget, SPINNER_PRIORITY, 10 * MILLISECOND, spinner_time),
        "the spinners' budget, nearly every CPU at priority 10"
    )?
    defer slop_os.handle_close(cast[slop_os.Handle](spinning.budget))
    count :: min(MAX_SPINNERS, cpus)
    threads : ptr[mut runtime.Thread][MAX_SPINNERS]
    started := cast[usize](0)
    for i in 0..<count {
        if i < threads.count {
            threads[i] = runtime.thread_create(spin, spinning)
            if runtime.thread_start(threads[i]) {
                started += 1
            }
        }
    }
    testing.expect_eq(t, started, count, "a spinner for each CPU")
    // Each spinning before the waker starts
    deadline :: (slop_os.clock_monotonic() or_else 0) + 5_000 * MILLISECOND
    loop {
        intrinsics.spin_hint()
    }
    while intrinsics.atomic_load_u64_acquire(&spinning.started) < cast[u64](started)
        && (slop_os.clock_monotonic() or_else deadline) < deadline
    numbers :: run(t, given, "under load")
    intrinsics.atomic_store_u64_release(&spinning.stop, 1)
    for i in 0..<started {
        if i < threads.count {
            runtime.thread_join(threads[i])
        }
    }
    measured :: numbers?
    testing.expect(t, !measured.early, "no wake comes before its deadline")
    testing.expect_lt(
        t,
        measured.high,
        LOADED_BOUND,
        "999 wakes in 1000 come within half a tick, the spinners preempted"
    )
    return .Ok
}

/**
 * Check that a thread whose budget's time comes back between ticks runs then, preempting a lower-priority spinner,
 * rather than at its CPU's next tick (decisions/0204): the chaser, on a budget of priority 250 with 1 ms every 25 ms,
 * runs flat out, so each tick's charge finds its time spent and it waits in the background band, behind a spinner of
 * priority 10, until its time comes back, 25 ms after it ran from; both are kept to CPU 1, or CPU 0 if it's the only
 * one. Half its returns come within BACK_MEDIAN_BOUND, and 9 in 10 within BACK_HIGH_BOUND; the numbers are logged as
 * "back between ticks".
 *
 * How late each return is comes from the chaser's own counter reads: when it ran again, less when it ran again the
 * time before and its period. The counter's frequency is measured against the kernel's clock across the whole run.
 *
 * @param t The test's state.
 * @return Ok once it's run; Error if main wasn't given the root budget, a budget, a port or a thread couldn't be made,
 *     the spinner didn't spin within 5 s, or the chaser didn't wait for its time every period.
 */
a_thread_runs_when_its_time_comes_back_between_ticks #test :: fn(t : ptr[mut testing.T]) -> testing.Outcome {
    given :: test_kit.given(t, Given)?
    root :: testing.require_some(t, given.cpu_budget, "the root task grants the root CPU budget")?
    whole :: testing.require_some(t, slop_os.cpu_budget_describe(root), "the root budget can be described")?
    kept :: if whole.share >= 2 * WHOLE_CPU { cast[u64](2) } else { cast[u64](1) }
    block :: slop_os.startup_block()
    spinning :: runtime.new(Spinning)
    defer runtime.free(spinning)
    /*
     * A whole CPU, so it's never spent and the chaser waits behind it, unless there's only one, when it's what's left
     * but the chaser's and a little
     */
    spinner_time :: min(10 * MILLISECOND, (10 * MILLISECOND * (whole.share - WHOLE_CPU / 10)) / WHOLE_CPU)
    spinning.budget = testing.require_ok(
        t,
        slop_os.cpu_budget_create(root, block.budget, SPINNER_PRIORITY, 10 * MILLISECOND, spinner_time),
        "the spinner's budget, a whole CPU at priority 10"
    )?
    defer slop_os.handle_close(cast[slop_os.Handle](spinning.budget))
    testing.require_ok(t, slop_os.cpu_budget_set_cpus(spinning.budget, u64.[kept]), "the spinner is kept to its CPU")?
    chasing :: runtime.new(Chasing)
    defer runtime.free(chasing)
    chasing.budget = testing.require_ok(
        t,
        slop_os.cpu_budget_create(root, block.budget, WAKER_PRIORITY, CHASER_PERIOD, CHASER_TIME),
        "the chaser's budget, 1 ms every 25 ms at priority 250"
    )?
    defer slop_os.handle_close(cast[slop_os.Handle](chasing.budget))
    testing.require_ok(t, slop_os.cpu_budget_set_cpus(chasing.budget, u64.[kept]), "the chaser is kept to its CPU")?
    // The counter's ticks a millisecond, roughly for now, against the clock over a sleep of 20 ms
    port :: testing.require_ok(t, slop_os.port_create(block.budget), "a port to sleep on")?
    defer slop_os.handle_close(cast[slop_os.Handle](port))
    packets : slop_os.Packet[1]
    counted :: read_counter()
    clocked :: testing.require_ok(t, slop_os.clock_monotonic(), "the clock can be read")?
    slept := clocked
    loop {
        _ = slop_os.port_wait(port, packets, clocked + 20 * MILLISECOND)
        slept = slop_os.clock_monotonic() or_else slept
    }
    while slept < clocked + 20 * MILLISECOND
    rough :: (read_counter() - counted) * MILLISECOND / (slept - clocked)
    testing.require(t, rough > 0, "the counter counts")?
    chasing.gap = rough * (WAIT_GAP / MILLISECOND)
    chasing.limit = rough * (CHASE_LIMIT / MILLISECOND)
    spinner :: runtime.thread_create(spin, spinning)
    testing.require(t, runtime.thread_start(spinner), "the spinner starts")?
    /*
     * Spinning before the chaser starts, so the chaser's CPU is never idle: waited for asleep, not spinning, as this
     * thread, on the root's budget, would keep the spinner from its CPU if it were on it
     */
    started_by :: (slop_os.clock_monotonic() or_else 0) + 5_000 * MILLISECOND
    now := slop_os.clock_monotonic() or_else started_by
    loop {
        _ = slop_os.port_wait(port, packets, now + MILLISECOND)
        now = slop_os.clock_monotonic() or_else started_by
    }
    while intrinsics.atomic_load_u64_acquire(&spinning.started) == 0 && now < started_by
    spinning_then :: intrinsics.atomic_load_u64_acquire(&spinning.started) != 0
    chaser :: runtime.thread_create(chase, chasing)
    chased :: spinning_then && runtime.thread_start(chaser)
    if chased {
        runtime.thread_join(chaser)
    }
    intrinsics.atomic_store_u64_release(&spinning.stop, 1)
    runtime.thread_join(spinner)
    testing.require(t, spinning_then, "the spinner spins within 5 s")?
    testing.require(t, chased, "the chaser starts")?
    ended :: read_counter()
    ended_clock :: slop_os.clock_monotonic() or_else clocked
    found :: cast[usize](intrinsics.atomic_load_u64_acquire(&chasing.found))
    testing.require_eq(t, found, chasing.starts.count, "the chaser waits for its time every period")?
    // The counter's ticks against the clock's nanoseconds, across the whole run
    ticks :: max(ended - counted, 1)
    nanoseconds :: ended_clock - clocked
    period :: CHASER_PERIOD * ticks / max(nanoseconds, 1)
    late, made :: runtime.new_array(u64, CHASES)
    testing.require(t, made == null, "memory for the returns")?
    defer runtime.free_array(late)
    // The first wait's time was from before the chaser had its budget: not counted
    for i in 0..<late.count {
        if i + 2 < chasing.starts.count {
            ran :: chasing.starts[i + 2] - chasing.starts[i + 1]
            late[i] = if ran > period { (ran - period) * nanoseconds / ticks } else { cast[u64](0) }
        }
    }
    numbers :: summed(late)
    tenth :: late.count * 9 / 10
    high :: if tenth < late.count { late[tenth] } else { cast[u64](0) }
    log_line.write(
        given.log,
        "%: back between ticks, % times: worst % us, 90th % us, median % us",
        NAME,
        CHASES,
        numbers.worst / 1000,
        high / 1000,
        numbers.median / 1000
    )
    testing.expect_lt(t, numbers.median, BACK_MEDIAN_BOUND, "half the times its time comes back, it runs within 2 ms")
    testing.expect_lt(t, high, BACK_HIGH_BOUND, "and 9 in 10 within 4 ms, not at the next tick")
    return .Ok
}

/**
 * Run the tests, reporting to the debug log.
 *
 * @param log The debug log, writable, where each test and each run's numbers are reported.
 * @param platform Not used.
 * @param test_device Not used.
 * @param firmware Not used.
 * @param manager Not used.
 * @param program Not used.
 * @param peer Not used.
 * @param cpu_budget The root CPU budget, which the tests split; without it they fail.
 * @return How many tests failed: 0 when every one passed.
 */
main :: fn(
    log : slop_os.DebugLog,
    platform : slop_os.Platform?,
    test_device : slop_os.Memory?,
    firmware : slop_os.Memory?,
    manager : os.Channel[process_manager.ProcessManager]?,
    program : slop_os.Memory?,
    peer : slop_os.Channel?,
    cpu_budget : slop_os.CpuBudget?
) -> int {
    given :: Given.{log = log, cpu_budget = cpu_budget}
    return test_kit.run(log, NAME, #insert testing.tests_of(compiler.load_package(".")), given)
}
