# Whole-program heap analysis: race safety, tear-free values, and heap optimizations

Status: design proposal (December 2026). Nothing here is implemented.

## 1. Goal

Virgil is getting native threads: a thread register (#859), `CiRuntime.{get,set}ThreadPointer`
(#860), per-thread component state with lazy initialization (`thread_init`), and next a spawn
construct. Once two threads can reach the same object, the compiler must decide what a racy
program is allowed to observe.

The guarantee we want is **type safety under data races**:

> A racy program may observe surprising *values*, but every value it observes is one that the
> source-level type system allows. In particular, races never break memory safety.

That is the guarantee Java gives for references and (most) primitives, and that OCaml 5 gives
for everything. It is weaker than "data-race-free programs are sequentially consistent", which
is a separate question for the memory model; we can add that guarantee later without changing
anything here.

Two mechanisms can break the guarantee:

1. **Tearing.** Normalization flattens one source-level value into several machine scalars. A
   racing reader can combine scalars from two different writes and get a value that no write
   produced. When the scalars carry an invariant between them (a range's bounds, a closure's
   receiver and method), the torn value breaks memory safety.
2. **Unsafe publication on weakly ordered hardware.** On arm64 and riscv64, a reader can see a
   reference to a new object before the stores that initialized its header and fields. Reading
   a stale header means type confusion in dispatch, in casts, and in the GC.

This document proposes a whole-program heap analysis, run after normalization, that:

- (a) conservatively finds the locations that may be accessed by more than one thread, and
  among them the potential races;
- (b) inserts the least synchronization that prevents tearing and unsafe publication;
- (c) supplies points-to, escape and mod/ref facts to other heap analyses: stack allocation,
  purity, load elimination across calls, thread-initializer templates, and removing write
  barriers.

## 2. What can tear, and does it matter?

These are the normalized representations that use more than one scalar, from
`ReachabilityNormalizer.norm()` in `aeneas/src/ir/Normalization.v3` and `TypeNorm.v3`. The
question for each is whether a torn combination is still a legal value of the source type.

| Source type | Normalized scalars | Invariant between the scalars | Torn value legal? | Class |
|---|---|---|---|---|
| `long`/`u64` on 32-bit targets | (hi, lo) | none | yes: every bit pattern is a `long` | benign |
| tuple of independent scalars, e.g. `(int, bool)` | one per element | none | yes | benign |
| `Range<T>` (`RANGE`) | (array, start, length), with one array per element scalar if the element type is a tuple and `MixedArrays` is off | `start + length <= array.length` (for every array) | **no**: out-of-bounds access | **critical** |
| `Ref<L>` for a layout `L` (`REF`) | (byte array, start) | `start + L.size <= array.length` | **no**: out-of-bounds access | **critical** |
| closure (`CLOSURE`) | (funcref, receiver as AnyRef) | the receiver's type matches what the method expects | **no**: method runs on a receiver of the wrong type | **critical** |
| `Array<(A, B)>` without `MixedArrays` | (array of A, array of B) | the arrays have the same length | **no**: bounds are checked against one array and used on another | **critical** |
| unboxed variant (`VariantNormalizer`) | tag plus scalar slots shared between cases | the tag determines the class of each reference slot | **no** if a reference slot holds different classes in different cases: a torn tag/slot pair is type confusion; yes if the shared slots only hold non-reference bits | **critical or benign, per variant** |
| boxed variant, class reference, `#packed` tagged reference | 1 scalar | — | single-copy atomic | safe |

Three consequences keep the cost down:

- **Only the critical rows need synchronization.** Tuples of independent scalars and 64-bit
  integers on 32-bit targets can stay tearable, as Java allows for non-volatile
  `long`/`double` (JLS §17.7). The classification is a function of the *normalized type*, so a
  pass can compute it from the `TypeNorm` with no source knowledge.
- **Variants are immutable.** Fields of boxed variants are never written after construction,
  so they only need safe publication (§3), not tear protection.
- **Thread-component fields are per-thread by construction** (the `thread_init` work), so they
  never race. A `Pointer` to them can escape, but `Pointer` is unsafe anyway.

The locations that need protection are therefore: **mutable** class fields, global
(non-thread) component fields, and array elements whose normalized type is critical, and that
the analysis cannot prove are accessed by only one thread.

Other systems:

- Go documents that races on its multi-word values (slices, interfaces, strings) can corrupt
  memory. That is exactly the gap we want to close.
- Java's Valhalla value classes (JEP 401) are atomic by default and opt into tearing with
  `LooselyConsistentValue`. Our split is "critical by invariant" versus "benign", chosen by the
  compiler, not by the programmer.

## 3. Safe publication (independent of tearing)

On arm64 and riscv64, a newly allocated object must not become visible to another thread
before its header and initializing stores. The standard fix is a **store-store fence between
an object's initialization and the first store that publishes its reference**:
`dmb ishst` on arm64, `fence w,w` on riscv64. x86 is TSO, so nothing is needed there.
Readers need no fence: both architectures preserve ordering for address-dependent loads.
HotSpot does the same on ARM: a StoreStore barrier at the end of allocation, and for final
fields.

- **Simplest form:** a fence after every allocation that may escape the current thread.
  Escape analysis (§4.2) removes it for objects that don't escape, which is the bulk of
  allocations.
- **Also needed for copied-in memory:** the GC zeroes or copies memory, and that memory is
  reused, so the same fence is needed wherever runtime code hands objects to other threads.
  That's a runtime-design item for step 3 (spawn, TLABs, GC handshake).

## 4. Analysis techniques

### 4.1 Call graph and spawn structure

Reachability already builds a call graph using class-hierarchy analysis (CHA) plus the classes
that are actually live (`ReachabilityAnalyzer`, `RaMethod.RM_LIVE`). Normalization then
produces normalized SSA for **every live method together** (`ReachabilityNormalizer.normalize()`
calls `normCode` for each), so a whole-program pass over normalized SSA can run right after
`ra.transform()`.

Thread structure adds:

- **Per-spawn reachability:** compute the set of methods reachable from each spawn point, and
  from `main`. A method reached from only one thread context only ever runs on that thread.
  This is the analysis the threads design already wants for "per-thread state that only the
  main thread uses can become global".
- **May-happen-in-parallel (MHP):** fork-join structure (spawn ... join) orders some accesses.
  - *Without* locks, MHP plus thread-escape is most of what static race detection can do.
  - *With* locks or atomics, add lockset reasoning (§4.4).
  - The classic algorithm is Naumovich, Avrunin and Clarke (FSE 1999).

### 4.2 Points-to and thread escape

The core question is which abstract heap locations two threads can reach. Options in
increasing precision and cost:

1. **Type-based (TBAA-style, Diwan et al. PLDI 1998).** A field is potentially shared if its
   class is reachable, by following field types, from a shared root: global component fields,
   arguments or closures passed at spawn, and runtime handoff points. This is almost free
   (linear in types and fields), and Reachability already computes live classes and fields. It
   is very coarse: one shared `List<T>` makes every `List` shared.
2. **Steensgaard unification (POPL 1996).** Allocation-site abstraction, near-linear time, and
   field-sensitive in the variant that unifies per field. It's a good first precise step
   because it is cheap and simple, at roughly 800 lines.
3. **Andersen inclusion-based (thesis, 1994), field-sensitive and context-insensitive.**
   - The standard precision baseline: cubic in the worst case.
   - With online cycle elimination and wave propagation (Hardekopf and Lin, PLDI 2007; Pereira
     and Berlin, CGO 2009), it scales to millions of lines in seconds.
   - On normalized Virgil it is simpler than for C: references are typed, there is no address
     arithmetic outside `Pointer`, which is treated as unknown, and calls are explicit SSA ops.
4. **Context sensitivity.** Object sensitivity (Milanova et al., TOSEM 2005) gives large
   precision gains for container-heavy code. Virgil's monomorphization already supplies much
   of that for free: `List<int>` and `List<string>` are distinct classes after normalization.
   I'd defer it.

**Thread-escape** (Choi et al. OOPSLA 1999; Whaley and Rinard OOPSLA 1999; Blanchet OOPSLA
1999) is reachability over the points-to graph from shared roots. An allocation site that is
not thread-escaping produces only objects that are thread-local:

- their fields never race;
- their publication needs no fence;
- they're also candidates for further work: stack allocation if they don't escape the method,
  removal of GC write barriers, and lock elision later.

### 4.3 Purity and mod/ref summaries

From points-to facts, each method gets a summary of the abstract locations it may read and
write, the classic mod/ref analysis (Salcianu and Rinard, VMCAI 2005, for Java purity).
Summaries feed:

- **Load elimination.** `SsaBlockState.kill()` discards *all* impure loads at every call
  today; a summary lets a load survive a call that cannot write it. This is likely the biggest
  general optimization payoff of the whole effort.
- **Thread-initializer templates.** The `thread_init` follow-up idea: an initializer whose mod
  set is limited to its own component and whose ref set is limited to constants or other
  template components can be precomputed once and copied into each new thread.
- **Race reporting.** Accesses are reported per summary, not per instruction, which is the
  compositional approach of RacerD.

### 4.4 Static race detection

Given accesses with their abstract location, thread context and MHP relation, a **race
candidate** is a pair of accesses, at least one a write, to the same abstract location, from
contexts that may run in parallel and are not protected by a common lock. Systems that work
this way:

- **Chord** (Naik, Aiken and Whaley, PLDI 2006): points-to, thread-escape, MHP, lockset, and
  "conditional must-not-alias" to cut false positives.
- **RELAY** (Voung, Jhala and Lerner, FSE 2007): bottom-up relative locksets; scales to the
  Linux kernel.
- **RacerD** (Blackshear et al., OOPSLA 2018): compositional and summary-based; deployed at
  Facebook and Meta.

For Virgil, the detector has two outputs that must be kept apart:

- **Soundness for tearing** only needs a conservative *may be shared and written* set: the
  candidates over critical types. False positives cost a few nanoseconds of synchronization,
  never correctness.
- **A race report** for the programmer (`-print-races`) wants precision and a low false
  positive rate. It can be added later and kept informational.

Lockset reasoning depends on language constructs that don't exist yet: atomics, locks, and
whatever join or channel primitive comes with spawn. Until then, thread-escape and MHP from
spawn/join do the work.

### 4.5 Testing aids

- **Dynamic race detection** (Eraser, TOCS 1997; FastTrack, PLDI 2009) is the right *testing*
  tool for the static analysis. An instrumented build (`-rt.race-check`) that runs `test/thread`
  could confirm that every dynamically observed race on a critical location was covered
  statically.
- **A tear-stress harness:** writer threads alternate two values while readers check them.
  This is what a regression test for tearing looks like once spawn exists.

## 5. Synchronization strategies

Choose per critical location group, by type and target. Ordered from cheapest:

| Strategy | Works for | Writer cost | Reader cost | Notes |
|---|---|---|---|---|
| **Validate on read** | `Range`, `Ref<L>`, parallel tuple arrays | none | 1 length load + 1 add + 1 compare per array, often combined with the existing bounds check | A torn read is still a *legal* value: any array of the right type plus in-bounds indices. Fails safe by trapping or retrying. Target-independent; can be done in SSA. **Best default.** |
| **128-bit atomic move** | 2-scalar groups on 64-bit targets: closures, `Ref<L>`, 2-array tuples | 1 wide store | 1 wide load | x86-64: on CPUs with AVX, 16-byte aligned `movaps`/`movapd`/`movdqa` (and their VEX.128 and unmasked EVEX.128 forms) are atomic. Intel documented this in the December 2021 SDM (Vol. 3A §9.1.1); AMD confirmed it for cacheable memory in 2022 (GCC PR104688), and GCC 17's `-m128bit-atomic` relies on it for Intel, AMD, Hygon and Zhaoxin. Without AVX the only 16-byte atomic is `lock cmpxchg16b`, which also writes when used for a load. Whether Rosetta 2 preserves the guarantee is unknown. arm64: `ldp`/`stp` are single-copy atomic with FEAT_LSE2 (Armv8.4+); otherwise an `ldxp`/`stxp` loop. riscv64: none without Zacas (`amocas.q`). Needs 16-byte aligned field pairs, a layout change in `MachProgram`. |
| **Validate on read, receiver check** | closures | none | load the receiver's class ID and compare it with the method's expected receiver range, using the class ID ranges RA assigns | Costs about as much as a virtual-dispatch check. It needs a per-funcref "expected receiver" entry, which is new metadata. |
| **Box on write** | any group | allocation + 1 reference store | 1 extra load | Store a pointer to an immutable cell holding the value; reference atomicity gives tear-freedom. This is effectively what Java does. Allocation-heavy for frequently written fields. |
| **Seqlock** (Boehm, MSPC 2012), per object or **striped** by address hash (as in TL2, Dice et al. DISC 2006) | any group, any target | CAS + 2 stores + fences: about 20–50 cycles uncontended | 2 loads + load-load fence (free on x86, `dmb ishld` on arm64) + retry loop | The striped table needs no object header space; this is the universal fallback, e.g. riscv64 closures. Reads can starve under heavy write contention. |
| **Don't unbox** | variants with mixed-class reference slots | — | — | Keep such variants boxed when the type reaches a shared mutable location. This needs the decision *before* normalization, i.e. the type-level escape analysis (§4.2 option 1) in Reachability. |

Recommended defaults:

- `Range` and `Ref<L>`: **validate on read** on every target. It needs no writer-side work and
  usually merges with the bounds check that follows.
- Closures: a **128-bit atomic move** where the hardware guarantees it, otherwise a **striped
  seqlock**. On x86-64 the guarantee depends on AVX, which an ahead-of-time compiled binary
  can't assume. So either gate it on a target option (as GCC 17 does with `-m128bit-atomic`), or
  check AVX at startup and patch or select the code path.
- Parallel tuple arrays: **validate on read** (checking that the lengths are equal), or switch
  shared element types to `MixedArrays`.
- Unboxed variants with mixed-class reference slots: **don't unbox** if shared (decided in
  Reachability); a striped seqlock as the fallback.
- Publication: a **store-store fence** after allocating any thread-escaping object, on arm64
  and riscv64.

## 6. Where it goes in Aeneas

```
parse → verify → init → Reachability ─┬─ ra.analyze()
                                      ├─ ra.transform(): ReachabilityNormalizer.normalize()
                                      │        (normalized SSA for all live methods)
                                      └─ NEW: HeapAnalysis (whole program, normalized SSA)
                                               ├─ build points-to graph (§4.2)
                                               ├─ spawn contexts + MHP (§4.1)
                                               ├─ classify location groups (§2)
                                               ├─ annotate: facts on fields, allocation sites, methods
                                               └─ (optional) race report
emit → MachProgram.build → MachLowering (reads the annotations, inserts synchronization) → backends
```

Concrete pieces:

1. **Location groups.** Normalization splits one source field into several normalized fields
   (`RaField.liveFields()` returns a `Range<IrSpec>`). Record the group when it is created in
   `ReachabilityNormalizer`, as a side table `IrField → FieldGroup(kind, members, srcField)` in
   `Normalization.v3`. The pass and the lowering both key on groups. *(~60 lines)*
2. **`aeneas/src/ir/HeapAnalysis.v3` (new).**
   - Nodes: allocation sites (`ClassAlloc`, `ArrayAlloc`, and closure creation after
     normalization), component fields, and a few summary nodes: "unknown" for
     `Pointer`/`CiRuntime`, plus shared roots.
   - Edges come from `ClassSetField`/`ClassGetField`, `ComponentSetField`, array element
     operations, calls (CHA targets from the normalized SSA call ops), and returns.
   - A worklist solver with difference propagation and cycle elimination.
   - Outputs: per field group, "may be shared and written"; per allocation site, "thread
     escaping" and "method escaping"; per method, mod/ref.
   - *(~1500–2500 lines for Andersen; ~800 for Steensgaard.)*
3. **Spawn and MHP.** This hooks into the spawn op from step 3; until then, `main` is the only
   context and everything reached from global fields counts as potentially shared once a spawn
   exists. *(~300 lines)*
4. **Facts.** Results go in new `IrFlag`s on fields and methods (`F_SHARED_RACY`,
   `M_PURE_READ`, ...) and new `Fact`s on `ClassAlloc` (`O_THREAD_LOCAL`, `O_NO_ESCAPE`), so
   existing passes can consume them without depending on the analysis.
5. **Lowering.**
   - *Validate on read* is target-independent. It goes in `SsaNormalizer` or in a small
     post-pass over normalized SSA, inserting the length checks as ordinary SSA ops. This also
     covers the JVM and wasm targets, which have the same tearing problem for ranges.
     *(~150 lines)*
   - *Wide atomic moves* go in `MachLowering.genNormTypedLoads/Stores`: emit a 128-bit move
     opcode when the group is marked and the target supports it. That needs new instructions
     in the x86-64 and arm64 backends, plus 16-byte pair alignment in `MachProgram.processIrClass`
     layout. *(~100–150 lines per backend + ~80 for layout)*
   - The *seqlock* runtime is `rt/native/RiSync.v3`, with a stripe table, lock and unlock;
     its lowering lives in MachLowering. *(~150 runtime + ~200 lowering)*
   - The *publication fence* is a `StoreStoreFence` mach op after escaping allocations.
     *(~50 lines + 1 instruction per backend)*
6. **Consumers.**
   - `SsaOptimizer`: keep loads across calls whose mod set excludes them. *(~150 lines)*
   - Stack allocation of `O_NO_ESCAPE` objects in MachLowering *(~600–1000 lines)*. It has a GC
     interplay: Virgil's copying GC must not move stack objects, so `RiGc.scanRoot` would skip
     addresses outside the heap. Partial escape analysis (Stadler et al., CGO 2014) is the
     modern refinement.
   - Removing write barriers (called from `RiRuntime` since #848) for stores into thread-local
     objects.
   - The thread-initializer template analysis (§4.3).

## 7. Cost estimates

Aeneas is ~70k lines of Virgil today. All numbers are estimates, not measurements; compile
time is relative to the compiler compiling itself (≈3 MB native binary).

| Component | Code | Compile time | Runtime | Notes |
|---|---|---|---|---|
| Field groups | ~60 | negligible | — | Prerequisite for everything else |
| Type-level sharing (TBAA-style) | ~250 | <1% | — | Enough for a correct first version: protect every critical group in a shared type |
| Steensgaard points-to + thread-escape | ~800 | 1–3% | — | Big precision jump over type-level |
| Andersen (field-sensitive) | ~2000 | 5–15% (estimate; must be measured) | — | Run only at -O3 and above, per the opt-level ladder |
| Spawn contexts + MHP | ~300 | <1% | — | Needs the spawn construct |
| Validate on read (ranges, refs, tuple arrays) | ~150 | negligible | ~1 ns per racy read; usually merged with the bounds check | Target-independent |
| 128-bit moves (x86-64, arm64) | ~350 | — | ≈0; one wide move instead of two | arm64 needs a LSE2 check or a fallback |
| Striped seqlocks | ~350 | — | writes +20–50 cycles; reads +2 loads + fence | Only for groups not covered above |
| Publication fence | ~80 | — | ~1 fence per escaping allocation on arm64/riscv64 | Escape analysis removes most |
| Mod/ref for load elimination | ~400 | 1–2% | **speedup**, size TBD | Measure with `-print-phases` and the benchmark suite |
| Stack allocation | ~800 | small | **speedup**; less GC | GC must recognize stack objects |
| Race reporter (`-print-races`) | ~400 | small | — | Informational |

Order of magnitude: a *correct* first version (field groups + type-level sharing + validate on
read + publication fence + seqlock fallback) is ~900 lines and costs almost no compile time.
Precision (Steensgaard or Andersen, MHP) and the optimizations it enables add ~2–4k lines.

## 8. Suggested landing sequence

Each step is independently landable and testable:

1. **Field groups and classification**, plus `-print-heap` to dump which groups are critical.
   Tests: one per row of §2, checking the classification.
2. **Validate on read for ranges and `Ref<L>`.** It is harmless even single-threaded: one extra
   compare that the optimizer often removes. Tests: torn values built by hand through
   `Pointer` stores in single-threaded code, expecting a trap rather than memory corruption.
   Those tests work today, before spawn exists.
3. **Type-level sharing analysis**, driving the remaining strategies (seqlock fallback, wide
   moves, publication fence). Tests: `test/rt` thread-pointer-style tests plus, after spawn,
   tear-stress tests.
4. **Points-to and thread-escape** (Steensgaard first). Refines step 3; compare the protected
   sets before and after with a dump.
5. **Mod/ref for the optimizer, then stack allocation.** These are separate optimization
   projects that reuse the same graph.
6. **Race reporter**, once locks/atomics exist.

## 9. Open questions

- **Memory model.** Do we want DRF-SC (racy programs are type-safe; race-free programs are
  sequentially consistent, like Java and C++ without relaxed atomics)? If yes, the
  atomics/locks design needs acquire/release semantics. That's independent of the tear
  protection here, which also holds for racy programs.
- **Pointer-based escape.** `Pointer.atField` and `Pointer.atContents` let raw addresses
  escape. Treating them as "unknown" is sound but makes everything they touch shared.
  Programs that use them are already unsafe; whether to protect such locations at all is a
  policy decision.
- **Wasm and JVM.** Ranges tear on the JVM too (its fields are independent), so validate on
  read should be target-independent. wasm-gc has no shared objects until the
  shared-everything threads proposal; linear-memory wasm with threads is like native.
- **Variant unboxing.** Deciding "don't unbox shared mixed-class variants" needs a type-level
  answer *before* normalization, which is the one piece that can't live in the post-normalization
  pass.

## References

- Andersen. *Program Analysis and Specialization for the C Programming Language.* PhD thesis, DIKU, 1994.
- Steensgaard. *Points-to Analysis in Almost Linear Time.* POPL 1996.
- Diwan, McKinley, Moss. *Type-Based Alias Analysis.* PLDI 1998.
- Choi, Gupta, Serrano, Sreedhar, Midkiff. *Escape Analysis for Java.* OOPSLA 1999.
- Whaley, Rinard. *Compositional Pointer and Escape Analysis for Java Programs.* OOPSLA 1999.
- Blanchet. *Escape Analysis for Object-Oriented Languages: Application to Java.* OOPSLA 1999.
- Naumovich, Avrunin, Clarke. *An Efficient Algorithm for Computing MHP Information for Concurrent Java Programs.* FSE 1999.
- Savage et al. *Eraser: A Dynamic Data Race Detector for Multithreaded Programs.* TOCS 1997.
- Engler, Ashcraft. *RacerX: Effective, Static Detection of Race Conditions and Deadlocks.* SOSP 2003.
- Manson, Pugh, Adve. *The Java Memory Model.* POPL 2005.
- Salcianu, Rinard. *Purity and Side Effect Analysis for Java Programs.* VMCAI 2005.
- Milanova, Rountev, Ryder. *Parameterized Object Sensitivity for Points-to Analysis for Java.* TOSEM 2005.
- Naik, Aiken, Whaley. *Effective Static Race Detection for Java.* PLDI 2006.
- Dice, Shalev, Shavit. *Transactional Locking II.* DISC 2006.
- Hardekopf, Lin. *The Ant and the Grasshopper: Fast and Accurate Pointer Analysis for Millions of Lines of Code.* PLDI 2007.
- Voung, Jhala, Lerner. *RELAY: Static Race Detection on Millions of Lines of Code.* FSE 2007.
- Boehm, Adve. *Foundations of the C++ Concurrency Memory Model.* PLDI 2008.
- Pereira, Berlin. *Wave Propagation and Deep Propagation for Pointer Analysis.* CGO 2009.
- Flanagan, Freund. *FastTrack: Efficient and Precise Dynamic Race Detection.* PLDI 2009.
- Boehm. *Can Seqlocks Get Along with Programming Language Memory Models?* MSPC 2012.
- Stadler, Würthinger, Mössenböck. *Partial Escape Analysis and Scalar Replacement for Java.* CGO 2014.
- Dolan, Sivaramakrishnan, Madhavapeddy. *Bounding Data Races in Space and Time.* PLDI 2018.
- Blackshear, Gorogiannis, O'Hearn, Sergey. *RacerD: Compositional Static Race Detection.* OOPSLA 2018.
- The Go Memory Model (2022 revision): races on multiword values may corrupt memory.
- JEP 401: Value Classes and Objects (Project Valhalla): atomicity by default, `LooselyConsistentValue`.
- Intel SDM Vol. 3A §9.1.1 (December 2021 and later): 16-byte atomicity of aligned SSE/AVX moves on AVX-capable processors.
- GCC PR104688, *gcc and libatomic can use SSE for 128-bit atomic loads on Intel and AMD CPUs with AVX* (2022): AMD's confirmation; libatomic treats AVX+CX16 AMD like Intel.
- GCC 17 `-m128bit-atomic` (2026): relies on aligned 128-bit vector loads/stores being atomic on AVX processors from Intel, AMD, Hygon and Zhaoxin.
- Arm Architecture Reference Manual: FEAT_LSE2 single-copy atomicity of 128-bit `LDP`/`STP`.
- RISC-V Zacas extension: `amocas.q`.
