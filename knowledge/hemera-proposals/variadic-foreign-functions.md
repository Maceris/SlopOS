# Proposal: Variadic Foreign Functions

Status: **decided and built** (2026-12-05). The user chose the name `#variadic_after(n)`, and allowed it only on
`#foreign` declarations, not on function types. So a variadic foreign function can only be called, never used as a
value, and the reflection part below is left out. Hemera's `docs/directives.md` (*`#variadic_after`*) is the
reference.

## Problem

C functions such as `openat`, `fcntl`, `ioctl`, `open` and `printf` are variadic. Hemera can't declare a variadic
foreign function (`docs/directives.md`, *`#foreign`*). A Hemera program calls them as if they had fixed parameters.
That works only where the platform passes a variadic argument the same way as a fixed one:

* Linux and macOS on x86-64 (System V): mostly the same, except that the caller sets `al` to the number of vector
  registers used, which matters for floating-point arguments.
* Windows x64: a variadic floating-point argument is also copied into the matching integer register.
* Apple AArch64: every variadic argument goes on the stack, in its own 8-byte slot, even while argument registers are
  free.
* RISC-V: a variadic argument twice the width of a register goes in an even-odd register pair, or on the stack.

`std/os/mac.hsc` works around the Apple AArch64 rule. It declares `openat` and `fcntl` with five unused `u64`
parameters, so that the real variadic argument is the ninth and lands on the stack, where the callee reads it. This
covers one convention, and it lies about the C prototype. Every new variadic function needs its own padding, worked
out by hand for each architecture.

## Proposal

A `#foreign` function, or the type of a `.c` function without a context, can be marked `#variadic_after(n)`. `n` is
a compile-time integer. The first `n` parameters are C's fixed parameters. The ones after them are passed as C passes
the arguments in `...`:

```
LIBSYSTEM :: #library("System")

c_openat #foreign(LIBSYSTEM) #link_name("openat") #variadic_after(3) : fn(at: i32, path: cstring, flags: i32, mode: u32) -> i32 : ---
c_fcntl_int #foreign(LIBSYSTEM) #link_name("fcntl") #variadic_after(2) : fn(descriptor: i32, command: i32, argument: i32) -> i32 : ---
c_fcntl_pointer #foreign(LIBSYSTEM) #link_name("fcntl") #variadic_after(2) : fn(descriptor: i32, command: i32, argument: rawptr) -> i32 : ---
```

* **A call is still fully typed.** The prototype fixes how many arguments a call passes and what their types are.
  When C callers vary those, Hemera declares one prototype per form it uses, and gives each the same `#link_name`.
  Hemera gets no untyped argument list.
* **Rules for `n`.** `n` is from 0 to the number of parameters. Zero is C23's `fn(...)`. When `n` equals the number of
  parameters, the call passes no variadic arguments, but it is still made as a variadic call, as the ABI requires.
* **Allowed types after `n`.** Each must be a type C's default argument promotions leave as it is:
  * integers and enums of at least 32 bits;
  * `f64`;
  * pointers: `rawptr`, `ptr[T]`, `cstring`, optional pointers, and `.c` function values.

  Anything else is a compile error that names the type to widen it to. That includes `f32`, `bool`, integers narrower
  than 32 bits and structs. The callee reads each argument with `va_arg` at the promoted type, so a narrower type would
  be a silent mismatch.
* **Part of the type.** The marker belongs to the function's type, like the calling convention. So a variadic function
  from `dlsym` or a library is called correctly through its value. A variadic and a non-variadic type never convert to
  each other. Only `.c` functions without a context can be marked. A Hemera function body can't be variadic in C's
  sense: Hemera keeps its own variadics (`docs/functions.md`), and there's no `va_list` in this proposal.
* **Code generation.** LLVM's call is made with the function type marked as varargs, with `n` fixed parameters.
  LLVM then applies each target's rules: Apple's stack slots, System V's `al`, Windows' integer copies of
  floating-point arguments, and RISC-V's register pairs. The shim that runs a foreign call on the thread's own stack
  (`docs/calling_convention.md`, *Calls to Foreign Code*) calls the callee the same way.
* **Reflection.** `FunctionInfo`, and the type information of a function type, report `n`, or none. What the field is
  called is decided with `base/compiler`'s other names.

## What It Changes

* `docs/directives.md`: a `#variadic_after` section, and *`#foreign`*'s "there are no variadic foreign functions"
  replaced.
* `docs/calling_convention.md`: *Calls to Foreign Code* says how variadic arguments are passed.
* `docs/types.md`, or wherever function types' directives are listed: the marker as part of the type.
* The compiler: parsing the directive and checking it, the types after `n`, LLVM's varargs function type at calls and
  in the shim, and reflection. Tests that call `snprintf`, with integer, `f64`, pointer and string arguments, on
  Windows, Linux and macOS for both architectures, and one through a function value.
* `std/os/mac.hsc`: `c_openat` and `c_fcntl` lose their padding, and the separate AArch64 and x86-64 branches merge.

## Alternatives

* **Keep the padding.** No language change, but it covers one convention, and it's written per function and per
  architecture.
* **A general C-variadic tail** (`fn(format: cstring, ...)` that takes any arguments). More flexible, but the
  arguments go unchecked, and it gives Hemera a second kind of variadic with different rules.
* **A marker on the parameter** (`mode #c_variadic : u32`) rather than a count. This needs no counting, but it has
  to be on every parameter after the first, or it means "from here on", which reads worse than a count on the
  function.

## Decided (2026-12-05)

1. The name is `#variadic_after(n)`. `#c_variadic(n)` was the alternative.
2. The marker goes only on `#foreign` declarations. It isn't part of a function type, so naming such a function
   anywhere but in a call is an error (E4014), and reflection doesn't report it. Function values can be added by a
   later proposal, when something needs them.
