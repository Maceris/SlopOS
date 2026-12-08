# 0204: Refills Run a Thread When They Come, Not at the Next Tick

Status: accepted
Date: 2026-12-07
Related: `0037` (budgets), `0050` (dispatch, ticks), `0099` (budgets' CPUs), `0127`, `0128` (tickless idle), `0187`
(spent budgets), `0196` (17a, the latency test), `../design/scheduling.md` §2

## Context
A thread whose budget is spent waits in its CPU's background band. Until now it moved back up to its budget's priority
only at that CPU's next tick (`relevel`), and ticks come every 10 ms: a thread whose budget refilled could wait up to a
tick behind lower-priority work after its time was back. Deadlines already program the timer exactly (`timers.hsc`);
refills didn't. `test_latency` under load on RISC-V failed most runs until `bf5360d` stopped a waker being demoted
before it ran, and it still depended on where its refills fell against the ticks.

## Decision
- **Each run queue keeps `refill_due`**: when the first thread of its background band has time again, by its budget's
  refills (`time_back`: the refill, oldest first, that has paid the budget's debt and gives back a tick more; no later
  than any before it, as `replenish` takes them in turn). 0 while there's none.
- **Kept cheaply**: a thread put in the band with a budget brings it forward, if sooner, under the queue's lock (the
  budget's lock is taken after it, as `pick` does already); a relevel sets it anew from what's left in the band; the
  band emptying clears it. Nothing walks the queue at other interrupts.
- **It's only ever early.** What's charged after it's taken puts a refill off (more debt, or a later refill merged into
  the last), never forward, so a timer armed for it fires at the refill or before; a thread stolen or destroyed leaves
  it early too. An early one costs an interrupt whose relevel finds nothing, and sets it anew.
- **The timer**: `program_deadline` arms the CPU for the earliest of its next tick, its timers and `refill_due`, and
  remembers what it armed (`armed_deadline`). At any entry, once `refill_due` has come, `schedule` relevels as at a tick,
  and a thread moved above what the CPU runs preempts it. Before leaving, `schedule` arms the timer anew if `refill_due`
  is now sooner than what's armed (`arm_for_refills`).
- **A timer whose deadline has passed is never armed again for a time past**: its interrupt is on its way, and
  `handle_timer` arms it anew. `arm_for_refills` leaves it alone, and `program_deadline` leaves out a `refill_due` already
  past, which the scheduler's relevel, right after, deals with. Under emulation a timer's interrupt comes a millisecond
  or more after its deadline. A system call in that gap that rearmed the timer for the past took the interrupt as it
  returned, and so did the tick: the RISC-V profile test found half its samples in `slop_os.system_call`, against none
  before.
- **Other CPUs**: `make_ready` that brings another CPU's `refill_due` forward sends it a reschedule IPI, so it arms its
  timer anew. A budget shared by threads waiting on several CPUs is waited for on each, by each one's own `refill_due`.
- **Tickless CPUs** have an empty queue, so nothing to wait for: `program_deadline` leaves `refill_due` out while a CPU
  idles without ticking, and a thread queued there wakes it already.
- **Test**: `test_latency`'s third test, a thread on 1 ms every 25 ms at priority 250 spinning flat out, so each tick
  finds its time spent, behind a whole-CPU spinner at priority 10 on the same CPU: half its returns within 2 ms of its
  refill, 9 in 10 within 4 ms. Moved up at ticks, every one is half a tick late, as its period is two ticks and a half.

## Alternatives considered
- **A `TimerEntry` per budget or per thread on the timer heap**: arming one from another CPU's `make_ready` would arm it
  on the wrong CPU's heap, and the heap grows by allocating; a budget shared across CPUs would need one per CPU anyway.
- **Ticking faster**: every CPU pays for it, all the time, for a few threads' sake.
- **Relevelling at every interrupt**: walks the band, taking each budget's lock, where one comparison does.

## Consequences
- A budget's time comes back to its threads within an interrupt's latency of its refill, whatever the ticks.
- A CPU running a thread that keeps re-entering the band may arm its timer once more per entry than before (one lock
  and a register write); a remote wake of a spent thread may cost an IPI.
- A budget whose parameters are set anew (`cpu_budget_set`) can have time sooner than `refill_due` says: its threads
  move up at the next tick, as before.
- Profiles (decisions/0183, 0194) sample ticks alone, not every timer interrupt as before, as their documents said:
  a refill comes a period after its time began to be spent, often at a system call, so refills' interrupts aren't a
  fair sample of where a thread spends its time.
