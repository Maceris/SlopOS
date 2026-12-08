# Hemera Feedback Log

The stated goal of SlopOS is to test how Hemera's design scales in real-world use. This
file is where that evidence accumulates: what the language, compiler and `std` make easy, hard or
impossible, from building and running the code and from marker comments in the source
(`grep -rn "HEMERA(\|STD(" src/`, see `conventions.md`).

Designs still open live in `hemera-proposals/`; once one is in Hemera, Hemera's docs are the
reference and the proposal is removed (code insertion and cryptography were, 2026-10-23, relative pointers and endian-specific integers 2026-10-25, and builds as programs 2026-10-26). This file is
the index and status board.
Since `decisions/0030`, SlopOS changes Hemera's `base/`, `std/`, `examples/` and `docs/`
directly; those changes are logged here too, with the reason. The compiler (`apps/`) is built out
as SlopOS needs it (`decisions/0047`), and that's logged here too. An item is done once it's in
Hemera's `docs/` and works: implemented in the compiler, `base` or `std`, with tests.
Severity: **blocker** / **friction** / **nice**.

---

## 1. Open Items

### Language and library design

| Topic | State | Details |
|---|---|---|

### Smaller gaps

Known limits, each an error rather than wrong code. Severity: nice.

- The bounds proof loses a counter kept at most a constant count through a loop: `if n < buffer.count { buffer[n] =
  byte; n += 1 }` over elements, then `buffer[0..<n]`, is E4031 when `buffer` is a fixed array, as its count is the
  constant, and the bound against it loosens by one each time around until it's dropped (widening without
  thresholds). `docs/types.md` says one "kept below a count keeps that". Found in Before M19's N2, where the powerbox
  needed an `if` it can't reach. Severity: friction (2026-11-23).
- **A build that wasn't reproducible** (2026-12-07, Hemera f4f7c234, Release on Windows, the host heavily loaded): of two
  RISC-V programs builds of the same SlopOS source (`targets=programs,arch=riscv64`), the first's `test_gui.elf`
  differed from the second's in 32 bytes only, at offset 223080: `8cb0239a…e895` where the rebuild, `service_kit.library`
  and every other program have `bac25707…c659`. The bad binary ended with 1 before its window (6 boots of 6), the
  runtime's code for a library it can't bind; the rebuild passed 6 of 6. So a library's 32-byte hash or identity, as a
  program embeds it, came out different once for the same input: perhaps an uninitialized buffer, an unordered map, a
  race in parallel code generation, or a stale cache. Not reproduced since, and the binaries weren't kept. Severity:
  bug, to look into.


### Targets and runtime

From the survey of Hemera's docs against its compiler (2026-10-24):

- **macOS / Mach-O**: Hemera c1b30032 (5.13's first batch) links hosted macOS programs with `ld64.lld` against
  libSystem, and `base/runtime/mac.hsc` gives memory, output, the command line, exit, clocks and random numbers.
  Threads, runtime faults, `std/os`'s files and processes, and typed libraries came in the commits after. Its
  inline-assembly symbols now go through `assembly_name`, a rename only on Mach-O, so SlopOS's ELF output is unchanged.
  2c303653 added threads, callbacks from foreign code and fault reports through signals; abc10e90 put `std/os` over
  libSystem, with what Linux and macOS share moved to `std/os/unix.hsc` (SlopOS's branches untouched; unit tests 26/26
  and the libc and file boot tests 33/33 passed on it, 2026-12-05). cc314ca6 added typed libraries (dylibs, loaded
  with dlopen), finishing 5.13; every build-package target now gets the command line's `--sysroot`, which SlopOS
  doesn't pass (unit tests 26/26, the library and libc boot tests 21/21, 2026-12-05).
- **Signals**: `multitasking.md` describes per-carrier alternate signal stacks, but the runtime installs no signal
  handlers on Linux. This doesn't affect SlopOS (section 2, *Fibers*).

## 2. Design Notes

Context for the open items, and choices SlopOS relies on.

- **No mutable globals vs. kernel state.** Page tables, run queues, the IDT and the physical
  memory allocator are reached through the CPU's `PerCpu` block. Since 2026-10-13 (proposed,
  `design/layers.md` L1) that's through the carrier block, which in the kernel is one per CPU,
  reached via one typed accessor so the cast lives in one place:
  ```
  per_cpu :: fn() -> ptr[mut PerCpu] {
      return cast[ptr[mut PerCpu]](intrinsics.carrier().program_data)
  }
  ```
  Before, it was `context.user_data`, which is sound only while a kernel entry never leaves its
  CPU; the carrier is right by definition, and leaves `user_data` free.
  The IDT and GDT still live at fixed addresses the CPU knows, which is "global" to the
  hardware even if no Hemera code treats it so. This is sound because a kernel entry never
  leaves its CPU (`decisions/0023`). Each `PerCpu` holds a prebuilt `Context`, so entry stubs
  pass a pointer to it and the "context at `gs:[0]`" idea isn't needed (`design/kernel.md` §3).
  The kernel is `user_data`'s only user. The shared-`rawptr` friction shows up in user space:
  Hemera's context extensions (`docs/multitasking.md`). Since 2026-10-04 the kernel also needs a carrier
  block per CPU for the prologue stack check (item 10); see `design/kernel.md` §3.
- **Fibers.** Since 2026-10-04 a fiber has its own small segmented stack (about 1.4 KiB per
  idle fiber, Hemera `docs/multitasking.md`), frames never move, and suspending saves
  registers on the fiber's own stack. Resuming re-enters frames with real calls, so it works
  with hardware control-flow integrity. SlopOS has no signals and delivers faults as port
  packets, so nothing ever runs on a fiber's small segment without warning (Hemera's
  alternate-signal-stack caveat doesn't apply). Paired with ports it's the native async I/O
  model: submit, `park`, the completion packet resumes the fiber (`design/ipc.md` §4).
  Fibers stay out of freestanding builds: they need an allocator for segments and a scheduler
  on the carrier, and the kernel runs to completion anyway (`decisions/0023`, ties to the
  `std` tiers).
- **No thread-local storage.** `design/threads.md` relies on Hemera having no thread-local
  globals. Per-thread execution state is the carrier block in a reserved register, set up by
  `std`'s thread entry stub (`decisions/0026`). Hemera only needs OS thread-local storage
  for foreign callbacks, which SlopOS doesn't have yet. A future thread-local feature would
  add a per-thread cost to every SlopOS thread.
- **Atomics, watching.** No compare-exchange takes a separate failure ordering; revisit if LL/SC
  targets show a measurable cost. A spinlock still needs a `with` block to hold `acquired` across
  the loop condition; fine, but worth watching as more lock-free code gets written.
- **Segmented stacks, watching.** Threads pay `morestack` at segment boundaries where a fixed stack
  wouldn't; measure against the spare-segment cache once SlopOS has threads.
- **Sandboxed compilation.** A SlopOS that compiles software on-device could run `#run` code
  with no capabilities at all, which answers the untrusted-compilation problem.
- **Code insertion, later if needed** (its proposal, done 2026-10-23, is in Hemera's `docs/compilation.md` now):
  parsing text into code (`compiler.parse`), and typed expression quotes (`Code[T]`). Nothing needs either yet.
- **Typed linking, reproducible output and typed log records** (their proposals, done 2026-10-27 to 2026-10-29, are
  in Hemera's `docs/compilation.md`, *Typed Libraries* and *Deterministic Output*, and `docs/types.md`, *Schemas*).
- **Cryptography** (its proposal, done 2026-10-21, is in Hemera's `docs/memory.md`, *Secrets*, and `std/crypto`):
  value barriers beyond `intrinsics.select`'s own mask weren't added; the machine code is checked under
  Valgrind (`--valgrind-secrets`) instead.
- **Zeroing memory others read without a lock** (2026-11-06, `decisions/0052`). `mem_zero`, and an assignment like
  `x^ = T.{}` that becomes one, write a byte at a time in the freestanding kernel, whose `memset` is a byte loop; the
  docs promise nothing wider. A field another CPU reads without a lock then goes through values it never held: a
  binding's port, read as half an address, faulted the kernel. Code that remakes such memory stores those fields with
  atomics and zeroes around them. Not a bug in Hemera, but easy to miss. The freestanding `memset`, `memcpy` and
  `memmove` have gone 8 aligned bytes at a time from 16 bytes up since Hemera's 3e32cf57 (2026-11-11; its 5.8,
  resolved), which is faster but still promises no width, so the rule above stands.

## 3. Resolved

Resolved items are removed once they're done, and so are those decided against. Everything up to 2026-10-25 was:
the survey of Hemera's docs against its compiler and what came of it (complex numbers and quaternions, type values,
field defaults, variadic groups, `~` on untyped constants, pointers to `mut` views, several names in one declaration,
`#insert` in generic bodies, types declared in functions, the shortest float text, `find_packages` removed, parser
recovery dropped), relative pointers and endian-specific integers (whose proposal went with them), and the compiler's
one crash. They're in this file's history, up to commit `d8db719`, and in Hemera's own commits and `docs/`; older
references like "item 9" or "Resolved 2026-10-15" lead to commit `052f203`.
Since then: optional views as results (`-> ((mut u8[])?)`), `match f()? { ... }`, and an optional that starts zeroed
being `Some(0)`, now `None`, `None` being `Optional`'s first variant (decided with the owner, found in 8d3); the
intermittent E4012, a name called ambiguous between imports before the package's own `#insert`, which wins, was done;
and `#code` starting a statement in a block, found fixing it; and a `#run` seeing a type it
describes before it was laid out, once, as `syscall_table`'s `Result[ChannelPair, ChannelError]` with no variants (it
waits for what a description holds by value now).
Then the smaller gaps (2026-10-26): `is_ok` and `is_error` for results; `f()?.member`, the result unwrapped and then
its member, the error or `None` returned (decided with the owner); optionals and results of secrets (a public tag, a
secret value), secrets zeroed when freed, and `or_return` no longer making a public result secret; what a function
gives back pointers from, worked out from its body, so one returning `runtime.new`'s memory isn't taken to return the
caller's stack; `compute[T] { ... give x }`, a block with a value, for `or_else`'s fallback that does more (decided
with the owner: a block doesn't evaluate to its last expression); bounds proofs of `at + i` and through a pointer to a
fixed array (the `||` one was a misdiagnosis); `#insert` in generic types; generic types declared in functions;
constants of `#union` structs naming overlapping members; and `match` and `switch` on a `cstring`, decided against
(a string knows its length) and now a clear error, pointing to std's `c_string.to_string`, which now takes a limit and
gives `None` when there's no zero within it, rather than reading on (decided with the owner), as base's
`runtime.cstring_view` does too, for arguments, the environment and directory entries. Sharing parsed files between targets was dropped, since checking
changes the trees, and with it `hemera-proposals/build-programs.md`, which had nothing else open.
Then from the `rawptr` review and R1 (2026-10-30): `string_bytes(text)`, a string's bytes without reading its `data` as
a `rawptr` (`0103`); casts between an address and a float, `bool` or `char` refused, and an untyped constant cast to an
address checked as its own type (`cast[ptr[u8]](1.5)` had compiled); `--output=name.exe` no longer making
`name.exe.exe`; `-o value` taken as well as `-o=value`; and `std`'s `memory.FailingAllocator`, which fails the nth
allocation for fault injection's hosted sweeps (`0096`, `0104`); base's `array_try_reserve`, `array_try_add` and
`array_try_copy` (`0104`); and `std`'s ranked spin locks, `lock_ranked`, `lock_ranked_after` and `unlock_ranked` over a
`HeldRanks` (`0106`).
Then from 9e and 9f (2026-10-31): typed libraries on SlopOS, `base`'s loader binding them from grants (`0120`), and a
library's `base` sharing the program's process state, found when `service_kit` couldn't reserve addresses (`0121`,
`0124`).
Then from 11d (2026-11-05, `0176`), all in `std` and `base`: `schema.read_value[T]`, a value read back as another
program's is, checked, so code outside the RAW_POINTERS packages needn't cast; `terminal.set_completer[D]`, a
completer over data of the program's own type, and completions with descriptions, listed beside them, and a space
after a lone one; the terminal client giving back packets under keys not its own (`Other`), `read_line` going on with
a line it returned in the middle of, and `interrupted`, Ctrl-C without waiting; the stream reader's
`next_bytes_before`, a record or nothing by a deadline; and a lifecycle message from the program, Progress
(`lifecycle.report_progress`, base's `SLOP_OS_LIFECYCLE_PROGRESS`). One thing was easy to get wrong: in
`os.begin(&out)^ = .Variant(os.append(&out, ...))` the right side runs first, so the append lands before the message
and its relative is off, and the server drops the request as invalid; binding begin's pointer first is right, as the
rest of the code does.
Then after 11d (2026-11-05, `0177`): the generated `receive_request` and `receive_response` log a message that isn't
the protocol (`os.report_broken`, naming the package's `PROTOCOL`), which ends its connection, and a response of an
unknown variant is one; the stream's `answer` and `take_request` give null for one rather than skipping it; and the
terminal client keeps its events and text in growing arrays, each Input added after what's still to be read, so
`interrupted` sees Ctrl-C behind type-ahead.
Then for `0178` (2026-11-06), in `std/os/slop_os`'s system ABI: `SIGNAL_UNHELD` and the `memory_holders` call. And
`terminal.write_line` writes a line and its break together, as another client's text could land between them, which
a boot test of the shell caught as a program's line joined to the shell's table.
Then for 11e1 (2026-11-06, `0179`): what a SlopOS program's entry gives back, when it isn't an exit code, written for
its launcher (Hemera's `docs/compilation.md`, Entry Results): the generated entry hands it to base's
`runtime.os_entry_result`, which writes `SlopOsResultHeader` and the value in the grant `"result"` and makes the exit
code 1 for a `Result`'s `Error`; `std/os` gained `LaunchOptions.result`, `entry_result` to read it back, and
`ParameterName`, which an error holds to name the parameter it came from. The first build of a `main` giving back a
`Result` stopped at E5002, "a constant's value needs memory": the entry made the slot a large result comes back
through with the helper ordinary functions use, which needs a function state the entry doesn't have. It makes the
slot itself now, and a freestanding test builds such a program.
Then for 11e2 (2026-11-06, `0179`): `std`'s `dir` gained `Snapshot`, `Snapshots` and `OpenSnapshot`, and `files`
a `Snapshot`. The `os.begin(&out)^ = .Variant(os.append(&out, ...))` mistake of 11d was made four more times in the
file tools, each a request the server couldn't read; the compiler now warns of it (W4003): an assignment whose right
side calls something given `&x`, as a call on its left is, since the right side runs first (Hemera's
`docs/operators.md`). Once, too, the compiler crashed with an illegal instruction building every program for a boot
run, and didn't again when built alone or run again; not chased further.
Then for 11e3 (2026-11-06, `0179`): nothing new in Hemera. What cost time was what has before: `x is_some || y`
needing its parentheses, and an index guarded by `n == 0 || ...` in an `if` before it not proven in bounds, where a
separate `if n == 0 { return }` is.
Then for `0184` (2026-11-08), in `std/os/slop_os`'s system ABI: `PortError.BufferTooSmall` (16), which `port_wait`
gives for empty packets rather than returning 0 at once, and `channel_notify_and_wait` too, as `ChannelError`'s;
`port_wait`'s doc says so and how to pause instead. An empty wait reading as a pause cost a 12c test a stall that
looked like a hung `port_wait`.
Then for 12e (2026-11-08, `0185`), in the compiler: `--debug` describes locals and parameters with DWARF variables and
full types, each local in a stack slot of its own; a SlopOS program's debug info goes in `<name>.debug`, the program
linked with its DWARF and a table naming each local's type as a schema, written by a C++ port of base's schema writer
(`middle_end/schema_writer.cpp`), as compile-time code calling `runtime.schema_try_write` can't be relied on there; and
such a program has no table of functions' names, which kept every function alive after inlining and made programs
twice their size. MLIR's debug attributes have no enumerators and no vendor attributes, so enums are their backing
integers by name and the table is keyed by linkage name, local name and line. Optimized code puts locals in pieces
(`DW_OP_piece`) unless all of a value is read through memory, so the test reads each value through volatile loads.
Then for 12f (2026-11-08, `0185`): `std/os/slop_os`'s `process_set_debug` (89); base's `Fiber` gained `all_next` and
`all_previous`, and `std`'s `FiberPool` a list of every live fiber through them, for a debugger; the debug table names the
runtime's types after its functions. Two bugs found: base's `slop_os_start_thread` gave x86-64 threads a 16-byte aligned
stack pointer at their entry, 8 off what a called function expects, so an aligned store in a thread's frame faulted
(nothing had made one before a fiber pool on a second thread did); and `std`'s launch kept the address space rightless,
so it couldn't be passed on; it has `RIGHT_TRANSFER` now.
Then for 12g (2026-11-08, `0185`): base's `slop_os_adopt_events_ring`, for a process given its log ring after it
started. A protocol message's 4 KiB limit and a typed file's plain-data lists shaped the recording file: it's laid out
by hand on the heap, its events as a plain struct. A build once stopped in the compiler's JIT (`RuntimeDyld`'s
`resolveRelocation`, COFF x86-64, a fatal error), and didn't again; not chased further.
Then for 12h (2026-11-09, `0185`): base's `CarrierBlock.thread_page`, `Fiber.cpu_budget`, `runtime.note_running_fiber`
and `runtime.bind_cpu_budget`, no-ops but on SlopOS, where they write the per-thread page; std's fiber scheduler calls
the first around each turn. `HemeraTest` embeds base as `hemera` does, so both are rebuilt after a base change.
Imports changed (2026-11-14, decided with the owner, Hemera's `docs/packages.md`): a built-in location is a prefix
with a colon and the package's whole folder, `import uefi from "std:os/uefi"`, and a location without one is always
relative. The name after `import` must be the package's own, from its package statement (E4043), so a different name
is an alias. Every import in `src` was rewritten by script, 1,588 lines in 370 files; 133 took an alias, mostly
`import arch_x86_64 as arch`, `import shell_language as language` and the protocols' `import powerbox as
powerbox_protocol`. The house rules' `is_std` (`src/checks`) tells std's imports by a `std:` location or none. The
specs and the protocols design note use the new form; decisions and `compiler-plan.md` keep the old, as written.
M19, RISC-V (2026-11-25, `decisions/0199`). R1: LLVM's RISC-V backend, three patches of Hemera's (the prologue
stack check, quoted symbols in `call` and `la`, and instruction selection looping on an AND mask with Zba or Zbs,
found compiling `std/ntp`); the carrier `s11`; `morestack`, fibers and stack traces in RISC-V assembly; Linux on
riscv64 in `base` and `std/os`; the thread carrier local-exec in an executable, as RISC-V's linker doesn't relax
general-dynamic. R2: `#calling_convention(.entry)` for `stvec`, `riscv64.RegisterFrame` and `TrapScratch`, CSRs as
compile-time arguments, fences, `sfence.vma`, `sbi_call`, `enter` and `semihosting` in `base/intrinsics/riscv64`,
and UEFI on riscv64 as an ELF Hemera turns into a PE. R3, in `std` only: RISC-V's `CpuFeature`s (128 on) in
`std/os/slop_os`, and `RISCV_EFI_BOOT_PROTOCOL` (`uefi.RiscvBoot`) in `std/os/uefi`, for the boot hart's ID.
R5 (2026-11-26): `riscv64.save_floating`, `restore_floating`, `save_vector` and `restore_vector`, which turn D and V
on for their own instructions in a kernel built without them; SlopOS's runtime in `base` on riscv64 (system calls by
`ecall`, typed libraries as `EM_RISCV` with `R_RISCV_RELATIVE`) and `std/os/slop_os`'s system calls and 33
`THREAD_REGISTERS`; a fiber's first segment 1536 bytes on RISC-V, whose frames are bigger, as 1 KiB overflowed in a
kernel fiber that can't grow; and the UEFI runtime starting a program's first output on a line of its own when the
firmware left the console's cursor mid-line. R6 (2026-11-26): control-flow integrity on RISC-V, Zicfilp's `lpad 0` at
entries and after every call (LLVM patch 0010, the call aligned so its landing pad is) and Zicfiss's `sspush` and
`sspopchk` (LLVM's `hw-shadow-stack`), with the fiber switches keeping `ssp` and the module assembly's landing pads;
`riscv64.TrapScratch`'s `kernel_shadow_stack` and `user_shadow_stack`, for the one `ssp` a hart has for every mode;
LLVM patch 0011's `branch-to-sspopchk`, a branch to each epilogue's `sspopchk` for QEMU 11.1, which loses the pc
after one that passes; `slop_os.shadow_stacks_budget` counting Zicfiss's shadow stacks, as it did CET's and the
GCS's; and the build cache keyed by the linker it finds on the PATH, as an lld that drops RISC-V's property note had
linked a program the cache then gave back. R7 (2026-11-27), from its review: `vstart` zeroed around the
whole-register vector saves and restores, which would otherwise leave a thread another's bytes; morestack, the fiber
switches and the small frame that calls morestack (LLVM patch 0012) pushing and checking their own returns, as
RISC-V's shadow stack checks only the returns that say so, and without which a resumed fiber left it an entry off;
patch 0011's branch made inline assembly, as LLVM took the `BEQ` for the block's terminator; the trap entry clearing
`sstatus.SDT` with `SUM`; and the UEFI runtime noting its first console write with a plain store, as the atomic was
an LSE instruction the bootloader ran on ARMv8.0 before it could say it refuses the CPU. Left as they are: unlabeled
landing pads (`lpad 0`, as IBT and BTI are), the fiber switches' `ssp` from the carrier block's ordinary memory (as
the GCS's is), and the resume loop's indirect jump, which any landing pad passes. Before ABI v1 (2026-11-27): the
linker found beside the compiler before the PATH, Hemera's build putting its own lld there with the DLLs it and the
compiler load, so its `bin` folder is the whole toolchain (`decisions/0200`). M20 (2026-11-27, `decisions/0201`): 20g's
`RiscvSdtrig` CPU feature; 20k's callbacks from C on SlopOS, the runtime pointing each thread's thread pointer (fs
base through the new `thread_set_pointer`, `TPIDR_EL0`, `tp`) at a word holding its carrier block, which the callback
shim reads, as it reads its thread-local slot on Windows and Linux. 20i and 20j's indexes and queries in std's
SlopOS packages: dir's `DeclareIndex`, `DropIndex`, `Indexes`, `Query` and `LiveQuery`, files' `IndexOf`, `Index`,
`IndexedKind` and `Features.indexes`, a `query` protocol package (a live query's channel, and a predicate's terms),
and os's typed API over them (`declare_index[T]`, `where_number[T]`, `where_text[T]`, `both`, `either`, `negate`,
`query_in`, `open_live_query`, `next_live_event`). A predicate's `Term` holds its kind and comparison as `u32`s, as a
Relative's items are plain data, no enums (friction: the server checks each one by hand that the validator would).
20m's review of them: `drop_index`, the indexes declared, dropped and listed on a volume's root alone, a `Match` of
file 0 for a page that found none in what the server looked at (`query_in` going on past it), `Resync` and `NotFound`
for an index declared or dropped under a live query, and `where_number` refusing a negative value for an unsigned or
bool field. 20n's fixes before v1, in the ABI package and base's runtime: ABI 15; the runtime refusing only a kernel
older than the program, and a startup block too small for `cpu_features` (`SlopOsStartup` now has them); the grant
"arguments"' layouts moved out of the runtime's `#if OS == .SlopOS` so the package mirrors them with asserts
(`ArgumentsHeader`, `ArgumentHeader`, `ARGUMENTS_MAGIC`); `NoSuchCall` (7) in every error enum and `MemoryError`'s
28 to 32 moved to 49 to 53; `intercept_attach` and `intercept_set` taking a set of calls, `u64[]` (`add_call` in place
of `syscall_bit`; `syscall_count` for the kernel's size of one); `process_threads` from an ID; `port_bind`'s key second;
`memory_page_accessed` giving a bool; `ThreadDebug` size-prefixed with a slot count; `reserved` fields for every gap
(`HandleInfo` now rights then kind, `DebugSlot`, `MsiMessage`, `Sample`); typed counts (`DEBUG_SLOTS` and the
like, `u32`); `Lending` backed by `u32`; and `has_feature` and `add_feature` bounds-checked. Friction: a field's
default can't be `size_of` its own struct (a circular dependency), so `ThreadDebug.size`'s is written out; and a build
check's `BuildOptions` names an output-less target by its output's file, its `output_type` read as `Executable`.
M21 (2026-11-27, `decisions/0202`), 21a: base's `map_pages` makes its memory before it takes the free range's
addresses, `reserve_addresses` moves its offset only past what fits (a compare-and-swap), and `release_addresses` gives
back the last taken, so an allocation the budget or the range can't give leaves later mappings working (the libc's
check against the budget is gone); and the build cache keys a program by the bytes of each library it links found in
its library folders, and a target's record by those folders' files, so a changed C library relinks its programs
(`tools/c_libraries.py`'s keyed folders are gone). 21b, in the ABI package and base: `CpuFeatures` 1024 bits, 256 an
architecture (AArch64's from 256, RISC-V's from 512), `RiscvSdtrig` gone; `StopInfo` and `CpuBudgetInfo`
size-prefixed (`STOP_INFO_SIZE`, `CPU_BUDGET_INFO_SIZE`), `CpuBudgetInfo` without its CPUs; `cpu_budget_set_cpus`
taking a `u64[]`, `cpu_budget_cpus` appended (100), `add_cpu` and `has_cpu`; the startup block's `max_memory_size`,
`max_device_msis` and `cpu_count` (base's `SlopOsStartup` mirrors them) in place of `MAX_MEMORY_SIZE` and
`MAX_DEVICE_MSIS`; `SLOP_OS_EXIT_WRONG_ABI` 256 and `SLOP_OS_EXIT_MISSING_GRANT` 257; `CALLING_CONVENTION_VERSION`;
each architecture's `REGISTER_` constants; `Protocol` and `Lending` moved to `os` (`slop_os_protocols.hsc`), which the
protocol packages import already. Friction: a constant that's a cast of another package's constant (`PC_REGISTER :
usize : cast[usize](slop_os.REGISTER_PC)`) isn't one a bounds check proves an index by, though a literal is, so
crash_reports writes them out and asserts them against the package's. 21c: `RIGHT_PORT_WAKE` split from
`RIGHT_PORT_BIND`, `RIGHT_BUDGET_WATCH` from `RIGHT_BUDGET_CHARGE`, the Platform's `RIGHT_PLATFORM_DEVICES`,
`RIGHT_PLATFORM_POWER` and `RIGHT_PLATFORM_DUPLICATE`; `coverage_take` taking the debug log, with `CoverageError`'s
handle tags; the process manager's `Load` carrying its calls as a `Relative[u64]`, which the launcher fills with every
call for a debugger; a launched program's budget with `RIGHT_BUDGET_WATCH`. 21e: std's `schema.try_parse`, giving back OutOfMemory where
`parse` calls the assertion handler (a failed list's add noted in `Schema.short_of_memory`, what was read freed); files'
`NotVolumeRoot`, mapped to `AccessDenied`; dir's `Indexes` on any directory, so `index_of`, `where_number` and
`where_text` take any directory of the volume; `where_text`'s long constants compared whole.
21i: base's page heap has size classes to 32 KiB (`PAGE_HEAP_CLASSES` 12, 16 bytes doubling), carved from chunks of
64 KiB or four of a class's blocks (`page_heap_chunk`), so only blocks past 32 KiB get pages of their own; a
4000-byte block takes 4112 bytes of a chunk, not a page of its own and one for its handle, and test_c_ports'
big.lua holds 9.6 MB in 4000-byte strings on Lua's 16 MiB (19 MiB of pages before). And std's
`os.LaunchOptions.memory_budget`: the budget a launched program's is split off, which needs `RIGHT_BUDGET_CHARGE`
(null for the launcher's own), so a shell launches each program from a budget the session manager made for it of
the sessions', rather than its own.

Then, moved from the open items on 2026-12-04 (each done 2026-11-21 to 23): checked arithmetic
(`intrinsics.add_overflows` and its kin, `std:math`'s `checked_add` and the like, `docs/operators.md`), `is_ok` and
`is_error` binding tighter than `&&` and `||`, W2003 for an escape a string doesn't know, and an undeclared name no
longer hidden behind E4030s. Hemera's helper milestones gave builtins and std helpers SlopOS had kept copies of, which are
now in their place: `min`, `max`, `clamp`, `align_up`, `string_of_bytes`, `to_lower`, `to_upper`, `is_digit`;
`slices.equal`, `compare`, `sort_by`, `sort_stable_by`, `sort_by_key`, `sort_stable_by_key`; `std:strings`'s
`starts_with`, `ends_with`, `contains`, `find`, `trim_any`, `concat`, `clone`, `join`, `compare`; `memory.copy`;
`std:random`'s `seeded`, `generator_u64` and `generator_below` in the fuzz and chaos tests; `hashing.fnv1a_64`;
`hex.digit_of`, `digit_value` and `encode`; `std:encoding/binary`'s `read_at` and `write_at` in fat, gpt and slopfs's
keys; and `std:unicode`'s `decode` and `encode` in the console, psf2, slopfs and fat and gpt's names. Kept where they
differ: NUL-terminated and ranged `text_of`s, fat's case-blind `same_name`, `bundle.from_hex` (lowercase only), libc's
base-36 `digit_value`, fat's `utf8_of_units` (stops at a 0 unit, `?` for a lone surrogate), elf_loader's `page_up`
(an optional on overflow), CRC-32, and net_stack's ChaCha and the bootloader's KASLR generators. net_stack's tests'
xorshift draws were kept at first, as with std's generator `exchanges_bytes_on_a_lossy_link` timed out at seed 7 and
`resolves_over_a_lossy_link` failed at seed 3; traced, neither was the generator (2026-12-06). Seed 7 found a TCP bug:
after a timeout `snd_nxt` goes back to `snd_una`, and bare ACKs were sent from it, below the peer's `rcv_nxt`, so with
both sides timing out at once neither's ACKs were taken (sent from `snd_max` now, as BSD does). Seed 3 found two in the
stack: a neighbour entry kept one packet waiting for its MAC address, so a DNS lookup's A query was pushed out by its
AAAA query (a pool of `HELD` packets now), and a query's retry took a new ID, refusing a late answer to the try before
(the ID's kept now). What was left was loss: at 20% each way a lookup's four tries all fail about one time in 30, so
the DNS test runs at 10% with its seeds pinned and why written there. The tests draw from `random.seeded` now, and
slopfs's container test's byte pattern too, in place of an LCG; the libc's C `rand` keeps its own. `runtime.log_info`
in the apps stayed: it's the log the boot tests read, not
output for a person.
Two things the migration raised turned out to be as documented or now are. The console's unqualified `decode_utf8`
reaching `psf2`'s is how imports work: `docs/packages.md` (Name Collision) makes an import's prefix optional when no
name collides. And `clamp(x, low, high)` with `low > high` gives `low` for a value below `low` and `high` for any
other; its doc now says so. Also from Hemera's range typing: a range with one typed bound takes that type, and two
typed bounds the wider, so the `cast[usize](0)..<count` casts (about 248) can go where the other bound is typed; ranges
of two literals, like `0..<32`, still give `int`.
Then three workarounds went (2026-12-04, Hemera 3d44c8d5). A character literal, or a constant of one, is a `u8` where
one is wanted (`docs/types.md`, Characters; E2012 for one longer than a byte): 458 `cast[u8]('x')` dropped, libc's
local `dot :: cast[u8]('.')` keeping its cast so it stays a `u8`. A range takes its typed bound's type: 118
`cast[usize](0)` and `cast[usize](1)` lower bounds dropped, 124 kept where the other bound is literals or untyped
constants (`0..<32`, `MAX_RINGS`), as such a range is an `int`. And the bounds proof sees through base's `min`, `max`
and `clamp` of integers (`docs/types.md`, What's Proven), which it didn't when the helpers came in (an index or slice
was E4031, a field `#at_most` set from `min(x, LIMIT)` E4048, where the `if` passed): the if forms kept for it, and
the if-expression minimums and maximums left beside them, became 127 `min` or `max` calls and 3 `clamp`s, none of
them failing the proof.
Then four more (2026-12-05, Hemera 13e952f2). 5.2: the bounds proof follows a constant worked out from another
package's, so crash_reports' `PC_REGISTER`, `FRAME_REGISTER` and `STACK_REGISTER` are casts of the ABI package's
`REGISTER_PC`, `_FP` and `_SP`, the per-architecture numbers, their `#assert`s and an index check gone (the friction
noted above). 5.6: atomics and volatile accesses generic over integers (and `rawptr` for atomics), the order
a compile-time `LoadOrder`, `StoreOrder` or `MemoryOrder`; with it `#if` on a compile-time parameter in a generic body,
a compile-time parameter's default naming the bound generic parameters, and `size_of` on a type value, so a
`#constraint` can use `size_of(T)`. SlopOS's per-width register helpers collapsed onto `volatile_load` and
`volatile_store`: AArch64's GIC, ITS and early UART, the i6300esb watchdog and the three IOMMUs, 22 helpers to 10 over
120 calls; the rest of the named forms stay, as the switch is optional and none of them was a per-width wrapper.
7.2: `binary.read_or_zero` and `write_if_fits` in fat, gpt and slopfs's keys, 39 reads and 67 writes; net_stack's
big-endian readers and writers stay, as they read the bytes within the end and write the part that fits, where these
are whole or nothing. 7.3: `slices.sort_stable_with` takes a context, so the shell language's `sort` sorts with it
rather than inserting into a new list. Its order had to become a strict weak one: keys of the first ordered key's kind
(null aside) sort, and every other item comes after them all, as it came (`design/shell.md`).
7.4 (Hemera 8de3a36e): `strings.join_into` and `concat_into` write into the caller's bytes, allocating nothing, and
cut at a character's boundary, a separator written only if the next piece's first character fits after it. They took
the place of generations', bundle_store_service's, generation_builder's and store_builder's `joined`, which cut at a
byte (26 calls; every one of their texts is an ASCII path, so no caller depended on the byte cut), and gui_kit's
`join_into`, which cut at a character already (label_of and button_of). Other `joined`s stay as they do more than
join: file_tools' leaves out a "." folder, the terminal's chooser's joins a name to its folder, and image_builder's
writes into a text buffer.
W4000 on `testing.fixture[X](source, make, release)`, "Redundant generic argument. F is given twice", is as designed:
`make`'s type (`fn() -> X?`) already binds F, so `[X]` gives it a second time. The four calls (elf_loader's test, fat's
and slopfs's fuzz tests, there since 2026-11-09) dropped the `[X]` (2026-12-05). A nicety for Hemera: the message
could name the argument that bound F the second time. The same warning came from the generic register helpers
5.6 brought in: 20 `read[u16]`/`write[u32]` calls in i6300esb and vtd whose value is typed dropped their `[T]`.
W4000 counting an untyped literal as binding T (`write[u8](driver.config, LOCK, 0)` in i6300esb, and
`write[u64](iommu, QUEUE_TAIL, 0)` and `write[u32](iommu, FAULT_CONTROL, 0)` in vtd, warned "T is given twice") was
fixed in Hemera add9db04: an untyped literal binds only its default type (0 alone would make T `int`, an 8-byte store),
so the `[T]` stays, and W4000 no longer counts such a binding. Those calls have since moved to `std:memory/mmio`'s
`write_u8`, `write_u32` and `write_u64`, whose value is typed by the function (2026-12-05).
`std:memory/mmio` taking `uintptr` bases and offsets while SlopOS's register addresses were `u64` (each call would
have needed two casts, so every package kept its own volatile `read`/`write` pair) was resolved in SlopOS, not Hemera,
by the owner's principle that SlopOS adapts to Hemera (`decisions/0030`, amendment of 2026-12-05). Register bases,
offsets and mapped device addresses are `uintptr` now, kernel and user space, and the per-package pairs went to mmio,
`_le` forms for PCI configuration space, virtio and AML's system memory. `uintptr` is made where a mapping is: the
kernel's `cast[uintptr](direct_map_offset + physical)`, and driver_kit's `map_device`/`map_bar`/`map_bars` (and the
platform, clock and power-button services' own `memory_map`s) casting the `u64` address ABI v1 maps at. Physical
addresses, the direct-map offset, DMA and queue memory, page tables and firmware tables stay `u64`; the ABI is
unchanged, since its bindings are Hemera's `std/os/slop_os` and the edges are few. Virtio's `write_u64`, two
little-endian 32-bit halves, went too once Hemera a8612465 added `mmio.write_u64_halves_le` and `read_u64_halves_le`
(2026-12-05). And an `#export` takes `#link_name` (Hemera 4ec4b693), so the libc's Hemera primitives, once
`slopos_libc_*` because an identifier can't start with `_`, have C's reserved names: `exit_now` is exported as `_Exit`,
which start.c no longer defines, and the rest `libc_<name>` as `__libc_<name>` (2026-12-05).
Left as they are: pci's `table_u8`
to `table_u64`, unaligned reads of firmware tables in RAM, the RISC-V 16550's register access, whose width and shift
the console word encodes, and the AHCI and xHCI `wait_for`s, which poll against a clock deadline rather than mmio's
`wait_u32` count (2026-12-05).
A generic function declared inside a function, once E4024 (a generic type there worked), is allowed since Hemera
a8612465 (2026-12-05).
Variadic foreign functions, which Hemera lacked (`std/os/mac.hsc` declared `openat` and `fcntl` with padding
parameters, as Apple's AArch64 ABI passes variadic arguments on the stack), came in Hemera 7444e24f as
`#variadic_after(n)` on a `#foreign` prototype: the parameters after the nth go as C's `...`, and must be promoted
types (32/64-bit integers or enums, f64, pointers); such a function can only be called. n must be C's own count of
fixed parameters, as Apple's arm64 puts a fixed one declared variadic on the stack, where the callee doesn't read it.
SlopOS has no use for it yet, its libc's C calling Hemera and not the other way (unit tests 26/26, the libc and shell
boot tests 39/39, 2026-12-06).
Hemera 66d4bd4b fixed tooling SlopOS meets (2026-12-06): a statement missing its last operand (`x =` alone on a line)
no longer makes the parser loop forever, which had hung hemera-format; a comment inside a top-level `#if { }` stays in
its braces; go-to-definition prefers a nested function's declaration to a local of the same name; LSP completion offers
the builtin types, constants, keywords and builtin and runtime functions; and the VS Code grammar knows `char`,
`vector`, `matrix` and `v128`/`v256`/`v512` as types and `name #directive(args) :: ...` declarations. New formatter
rule B9 keeps a literal of unnamed items written several to a line over several lines (a matrix by rows, a byte table
in groups) as it is written, so formatting SlopOS may now keep row-style literals it used to spread one item per
line. No SlopOS change was needed (unit tests 26/26).
A dry run of that hemera-format over SlopOS found two layout bugs, fixed in Hemera 4c3e28fb (2026-12-06): an
`if`/`else if` chain that had to break put its last `else if … else` on one line while the branches above stayed
broken (vt's `ss3_key`, xhci's speed field), and a comment line past 120 columns was broken alone, leaving a lone word
like ` * is` before the paragraph's next line. A chain now breaks as a whole, and a comment's overflow joins the rest of
its paragraph. SlopOS was then formatted with it (154 files): lines past 120 broken, runs of declarations aligned at
their `:`, imports sorted, and lines that fit since the cast and min/max cleanups joined.
Hemera 8565b85b (2026-12-06): `std:random`'s Generator has PCG64 (XSL RR 128/64) beside xoshiro256**, the default,
by `random.seeded_pcg64(seed)` or `random.pcg64_of(state, stream)`, drawn from as xoshiro256** is; SlopOS's tests
use the default, needing no second stream. hemera-format keeps a comment between empty brackets there
(`f(/* none */)`), and one after a `|>` stage or a union variant after it, and breaks a `|>` chain that doesn't fit
before every `|>`; the lone-word comment lines the old reflow left aren't rejoined by it. Linux's fault reports
(segfault, bus error, division, illegal instruction, trap) cover AArch64 and RISC-V too. And an unknown name for a
target flag (`--arch`, `--subarchitecture`, `--vendor`, `--os`, `--environment`, `--obj`) or a second stage flag
(`-S`, `-c`, `--check`) stops the build with exit code 1, where it used to be printed and ignored; SlopOS passes only
`--os=none` (boot.py; the `--arch` in its scripts is their own option). A friction: `hemera --list=arch` and
`--list=obj` answer "Nothing to list", as `--list` takes only the long names `architecture` and `object-format`, not
the flags' own short ones.
With that formatter, SlopOS's lone-word comment lines were joined by hand (2026-12-06): each comment line of one or two
words after a longer line of the same comment was joined to it and the formatter run again, all but list items, lines
after a `:`, and an `@tag`'s second and later continuation lines; three joins were undone by eye (a `TODO` line, a
label before a list, a path broken at its `/`). About 160 lone words went, in 168 files. Two frictions: an `@tag`
continuation line past 120 columns, other than the tag's first, isn't broken (two were in SlopOS, at 162 and 200
columns, rewrapped by hand; two at 121 are still there), and neither is a list item's line (`* - name: ...`).
Hemera f4f7c234 (2026-12-07) fixes all three. hemera-format breaks an `@tag`'s continuation lines past 120 wherever they
are (a line indented 4 under the tag counts as one), and list items (`- `, `* `, `+ `, `12. `) too, lining the rest up
after the marker; a line indented 4 right under a numbered item now joins it, so a code example after an item wants a
blank line before it. `hemera --list` takes `arch`, `subarch`, `env` and `obj` as well as the long names. Formatting
SlopOS with it changed only the two lines at 121 (symbols.hsc's `@param queries`, test_file_tree.hsc's
`@param reading`); "16 kHz", split at its space, was moved down whole by hand. No list item in SlopOS was over 120.
The same commit makes `slices.sort` a pdqsort and adds `slices.sort_stable_buffered` (merging through scratch the
caller passes) and `std:slices/allocating`'s `sort_stable`. SlopOS's calls need no change: echo's `sort_by` and slopfs verify's
`sort_by_key` now run pdqsort, and the stable sorts (profiling, tracing, shell stages) still merge in place. Unit tests, boot tests and the formatter
round trips pass with it; the boot tests' three flakes (AArch64's guided fuzzer ending with 134, seen on 2026-12-05 too;
RISC-V's latency and Ctrl-C jobs tests) are SlopOS's own, passing when run again.

## 4. Features That Look Like a Strong Fit

- **Relative pointers** (`relptr*`) → position-independent shared-memory IPC and on-disk structures.
- **Endian-specific integers, `#packed`, `#align`** → descriptors, network and disk formats.
- **`Result` / tagged unions, no exceptions** → typed syscall errors; device protocols as unions.
- **Context + allocators** → process spawn context and per-process memory budgets.
- **Named parameters + defaults** → automatic CLI generation from function signatures.
- **Compile-time execution + `FunctionInfo`/`TypeInfo`** → syscall tables, IPC stubs, serializers, house-rule checks.
- **`distinct` types** → capability handles that can't be confused with each other or with integers.
- **`|>` pipe operator** → a model for typed process pipelines.
- **`#if OS == ...` branching in `std`** → SlopOS slots in as a new branch.
