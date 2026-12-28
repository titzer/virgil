# Idea: One spill placement pass for the shadow stack and the register allocator

This is a critique of `ShadowStackSpiller` and a sketch of what could replace it.
Measurements are from compiling Aeneas in December 2026, on the `fix_spill` branch.

## The problem being solved

At some program points a value cannot stay where it is.

 * On Wasm, a reference cannot stay in a local across a safepoint, because the GC cannot see locals.
 * On native targets, no value can stay in a register across a call, because every register is caller-saved.
 * Anywhere on native targets, at most `k` values can be in registers at once.

All three have the same answer: keep the value in a memory slot for part of its lifetime, and decide where to save and restore it.
They differ only in how many values may stay in registers at a point:

| Point | Values that may stay in registers |
|---|---|
| Wasm safepoint | no references; any number of others |
| Native call | 0 today; the number of callee-saved registers, if there were any |
| Safepoint poll with a register map | `k` |
| Any other native point | `k` |
| Any other Wasm point | unlimited |

So the shadow stack is not a special case that the allocator happens to reuse.
It is register allocation where `k` is either 0 or infinite.

## What we have

Spill code is placed by two unrelated mechanisms that run one after the other.

**1. `ShadowStackSpiller`** handles values that are live across a livepoint. It never considers register pressure.

 1. Give a slot to every variable that is live at any livepoint.
 2. For the shadow stack, allocate the frame in the common dominator of all livepoints, outside of loops. Free it wherever control leaves the region dominated by that block.
 3. Save each variable at its definition, or at the frame allocation if it was defined earlier.
 4. Compute which variables are killed and not yet restored at the end of each block, to a fixpoint.
 5. Restore before the first use after a kill. If the kill was in another block, move the restore to the start of the block.
 6. Move restores up the dominator tree, if all successors need them and nothing below kills the variable.

**2. `GlobalRegAlloc`** handles pressure. It never considers livepoints, because the first pass already removed them.
It colors the graph, picks the node with the lowest `uses * 10^loop depth / degree`, and spills that variable *everywhere*: a save at each definition and a new restore before each use. Then it rebuilds the graph and repeats.

## What is wrong with it

### It restores inside loops that contain no kills

This is the most important defect in the generated code.

```
gc();
for (i < n) { a.y = s; s += a.x + i; a.x = s; }
```

There is no safepoint in the loop, but `a` is reloaded on every iteration.
At the loop header, `a` is killed on the entry edge and not on the back edge. The union says "killed", so the first use in the body gets a restore.
Moving it up does not help, because the loop exit does not need it.
On x86-64 at -O2, both `a` and `n` are reloaded on every iteration.

The restore belongs on the loop entry edge. Nothing in the pass can express that, because it only places code in blocks and never weighs one block against another.

### Moving restores up does almost nothing

`-spill-stress=2` disables step 6 and restores at the first use in each block instead.

| Target | Code size with step 6 | Without | Change |
|---|---|---|---|
| wasm -O1 | 2532112 | 2538219 | +0.24% |
| x86-64-linux -O2 | 2937888 | 2938912 | +0.03% |
| arm64-linux -O2 | 3385808 | 3385584 | -0.01% |

An x86-64 Aeneas built either way compiles itself in the same time (1.275s and 1.277s, best of 7).
This is the subtlest code in the pass, and it could be deleted today at very little cost.

### Placement ignores frequency

Block weights exist in `GlobalRegAlloc`, but are computed after this pass and not passed to it.
Saves are always at the definition, even if the definition is in a hot loop and the only livepoint is on a cold path outside of it.

### The frame is entangled with the restores

The frame is placed first, so freeing it becomes an event that the restore logic must handle.
Anything killed must be restored before the free, whether or not it is used again.
An experimental version that skipped the dead restores, along with other changes, made Wasm code 2.3% smaller and left native code unchanged.
If the frame were placed last, around the saves and restores that were actually chosen, the problem would not exist.

### Analysis and mutation are interleaved

The pass inserts instructions into the stream it is still analyzing, and reuses matrix rows for different meanings in different steps.
There is no point at which the plan exists as data, so it cannot be printed, checked, or compared with an alternative.
`SpillVerifier` has to recover the plan from the emitted code.

### The two mechanisms cannot trade off

 * All registers are lost at each call, so callee-saved registers would gain nothing: this pass spills everything before the allocator sees it.
 * The allocator treats restores made by this pass as ordinary definitions. It can delete them again when it spills the same variable, but cannot move them.
 * A value spilled by the allocator is reloaded at every use, even for adjacent uses with no pressure between them.

### Slots are never shared

Each variable has its own slot for the whole method, so shadow stack frames are larger than needed.
A slot also keeps its object alive after the variable is dead, until the frame is freed.

## Redesign

Split the work into three steps, with a plan in between.

```
constraints  ->  plan  ->  check  ->  frame + code
```

### 1. Constraints

Each backend describes the limit at each point: how many values of each register class may stay in registers.
This is the table at the top. Wasm references get 0 at safepoints and infinity elsewhere.
It replaces the `useShadowStack` cases in the placement logic.

### 2. Plan

The best fit is the algorithm by Braun and Hack, "Register Spilling and Live-Range Splitting for SSA-Form Programs" (CC 2009).
It extends Belady's rule, "evict the value whose next use is furthest away", from straight-line code to a control flow graph.

Visit blocks in reverse postorder, tracking two sets:

 * `W`: values in registers
 * `S`: values that have been saved

```
for each block b:
    W = chooseEntry(b)              // from predecessors, or see below for loops
    for each instruction i in b:
        restore the uses of i that are not in W; add them to W
        while |W| > limit(i): evict the value with the furthest next use
              (save it if it is not in S and is used again)
        add the definitions of i to W
for each edge p -> b:
    restore values in Wentry(b) that are not in Wexit(p)
    save values in Sentry(b) that are not in Sexit(p)
```

At a loop header, `chooseEntry` prefers values that are used in the loop and can survive it, given the limits inside it.
That puts the restore on the entry edge and fixes the loop problem directly.
"Next use" distances treat uses after a loop as very far away, which makes the algorithm frequency-aware without profile data.

What this does in each case:

 * **Wasm:** with a limit of 0 or infinity there is never a choice of what to evict. Only the loop and edge rules matter.
 * **Native calls:** same, until there are callee-saved registers. Then the limit goes from 0 to their number, and the algorithm needs no other change.
 * **Pressure:** the same loop does the work that `selectSpill` does now.

The result is a list of `(variable, save or restore, position)`. It is data, not code.

Saves should be placed separately afterwards. A slot has a single value for the variable's lifetime, so a save can go anywhere between the definition and the first eviction.
Choose the lowest-weight block on the dominator path from one to the other.

### 3. Check, then emit

 * Check the plan against the constraints before emitting anything. `SpillVerifier` already has the right abstract state, and would remain useful as a check after emission.
 * Assign slots by coloring the lifetimes of the *slots*. This shrinks frames and stops dead slots from retaining objects.
 * Place the frame last, to cover all planned saves and restores. No flush is needed.

### What remains for the allocator

Coloring, coalescing and fixed registers stay in `GlobalRegAlloc`.
After the plan, pressure is at most `k` everywhere, so the spill loop becomes a rare fallback for fixed-register conflicts and unlucky coloring.

## Costs and risks

 * **Edges:** restores on edges need critical edges to be split. The spiller already assumes this for the frame, but it must become an invariant that is checked.
 * **Not quite SSA:** `Overwrite` operands and parallel moves give a variable several definitions. The algorithm tolerates this if every definition invalidates the slot, but that needs care.
 * **Two-address code and fixed registers** lower the real limit at some instructions. If the limits are optimistic, the fallback loop runs more often.
 * **Compile time:** next-use distances cost more than liveness. It may be offset by fewer coloring rounds, but that has to be measured.
 * **Wasm** has no pressure, but a reload has a code size cost, so edge restores need to be compared against restoring at the use.

## Getting there in steps

Each step is useful alone, and `-verify-spills` and `test/spill` check each one.

 1. **Restore on loop entry** for variables that are used but not killed in the loop. Small, and fixes the worst code.
 2. **Delete `pushRestoreUp`** if it still buys nothing after step 1.
 3. **Produce a plan as data**, with the current heuristics. Place the frame after it, which removes the flush.
 4. **Share block weights**, and place saves with them.
 5. **Replace the heuristic** with next-use distances, only for livepoints at first. Compare plans against the old heuristic on Aeneas.
 6. **Add the pressure limit**, and reduce the allocator's spill loop to a fallback.
 7. **Callee-saved registers** become possible, since something can now decide what to keep in them.

Steps 1 to 3 pay for themselves without committing to the rest. Step 6 is the real unification, and the first one with a risk of making native code worse.

## Open questions

 * How often is a kill-free loop entered with a killed variable? It needs a count, weighted by depth, before starting step 1.
 * Should constants and other cheap values be recomputed rather than saved? Only constants are today.
 * Can the Wasm GC clear only the part of the shadow stack that was used? It clears all of the unused part on each collection, which is up to 1MB by default.
