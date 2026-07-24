# SFace CNN engine v1 — timing retrospective & v2 handoff (2026-07-24)

Written at the point where `main` is frozen for the CNN v1 line (commit
`6e4ffbc`) and a fresh redo starts on a branch forked from `b7aa497`
("Hough gen 2: 5 parallel theta lanes with on-chip M20K accumulation"),
the last commit before CNN work began (`93de19a`). This doc is committed
on both `main` and the redo branch so it's discoverable from either.

## Why the reset

v1's CNN engine (`domofon_cnn_{engine,pw_core,dw_core,requant,axi,top}.sv`)
is functionally complete and bit-exact (all 28 SFace layers, verified
against `sface_compile.py`'s golden vectors), and HW-integrated into
`golden_top` — but timing was bolted on after the fact across ~20 dedicated
"(timing)" commits, and even after two more real fixes this session, the
measured Fmax for the engine's clock domain is **194.02 MHz** against a
**310 MHz** target (the LPDDR4B EMIF's own `s0_axi4` clock — see
`sface-cnn-engine.md` project memory for how that number was confirmed via
Quartus's own Fmax Summary report). One violator class turned out to be a
placement-time Quartus decision that no amount of RTL restructuring could
influence (see "Dead ends" below). Rather than keep patching an
architecture that fights timing structurally, the plan is to redo the
compute core with timing budgeted in from the first line of RTL.

## What's proven and reusable as-is (don't redo)

- **`docs/cnn_engine_format.md`** — the blob format (descriptors, tiled
  int8 weights, per-channel requant params). The format itself was never
  the timing problem; keep it.
- **`scripts/sface_compile.py`** — ONNX → blob compiler + per-layer golden
  dumps, bit-exact integer reference model. Reuse unchanged.
- **Int8 quantization is validated**: embedding cosine similarity vs fp32
  onnxruntime, min 0.982 / median 0.991 on real face crops, pair-score
  shift ~+0.005 against the 0.45 threshold — the numerics are sound,
  don't re-run this analysis.
- **`domofon_cnn_requant.sv`** — the requant arithmetic itself (bias add,
  signed multiply, round, arithmetic shift, clamp) was never the
  bottleneck; only how it's *fed* (a wide combinational select mux
  straight into its bias-add register) was. The 3-stage internal pipeline
  (S0 bias+select, S1 multiply, S2 round/shift/clamp) is a reasonable
  starting point for v2, but re-examine whether the S2 stage (which does a
  variable-amount left-shift, an add, a variable-amount right-shift, and a
  clamp all in one cycle) has real margin at 310MHz — it was never
  isolated and measured on its own.
- **`rtl/domofon_cnn_mem_cdc.sv` + `sim/tb_domofon_cnn_mem_cdc.sv`** — a
  clock-domain-crossing bridge for a single-outstanding memory port
  (matches the engine's read/write protocol exactly), verified in
  isolation with a deliberately non-integer clock ratio (143MHz/310MHz),
  thousands of randomized operations across 9+ seeds, zero mismatches.
  Clock-frequency-agnostic — reusable unchanged if v2 adopts a
  split-clock architecture (see below).

## Root causes found this session (commit `87f09d3` on `main`)

1. **DSP-input mux blocking input-register packing** (the dominant
   violator, -3.301ns / thousands of failing endpoints on the real
   full-chip build): an out-of-bounds zeroing mux sat directly between a
   row-buffer M20K's output register and a DSP multiplier's input,
   preventing Quartus from packing that register into the DSP's own input
   register. Fixed by moving the zeroing to gate the *accumulate* step
   instead of the multiply input.
2. **Wide select-mux feeding a downstream register's arithmetic
   combinationally** (-1.8ns, was masked by #1): a 32-way `acc[]`/
   `par_mem[]` select fed the shared requant unit's bias-add register in
   the same cycle. Fixed with one more pipeline register between the
   select and the consumer.

Both fixes verified bit-exact via `tb_domofon_cnn_engine.sv`, and via real
Quartus fit+STA on the full `golden_top` build (not just a standalone
block — see "workflow notes" below, the standalone block-level project
can show spurious timing artifacts that don't reproduce on the real chip).

## The unresolved violators (why v2 needs a different architecture, not more patches)

After fixes #1+#2, digging further into `golden_top.sta.rpt`'s violated
paths (beyond just the single worst one) turned up **three** distinct
remaining problems, not one — only the first was ever investigated in
depth:

1. **DW core, DSP resource sharing** (~-1.9 to -2.0ns): Quartus's fitter
   packs spare DSP accumulate/adder hardware from one channel's physical
   DSP block into a *different, logically-independent* channel's block —
   e.g. `mult_2`'s product feeding `mult_4~mac_1`'s own internal adder
   input (the fit report literally describes `mult_4~mac_1` as
   implementing "Sum of two 18x18"). This is a **placement-time decision
   on the post-synthesis netlist** — confirmed by testing genvar-generate
   restructuring (fully separate per-channel scoped instances instead of a
   shared array + for-loop) on both the multiply and the accumulate step:
   **both gave byte-for-byte identical post-fit timing** to the
   un-restructured baseline. RTL-level structural changes cannot influence
   this; only a correct Quartus assignment (still unknown) or a
   fundamentally different architecture that gives the fitter less "spare
   capacity" to find in the first place would help.
2. **PW core, runtime-indexed accumulate** (-1.88ns,
   `u_pw|Mux_428~1_ERTM_Duplicate_5 -> u_pw|acc[4][3][14]`): the
   `acc[l][s3_pix] <= acc[l][s3_pix] + s3_sum[l]` accumulate uses `s3_pix`
   (a register) as a runtime array index every cycle in the hot loop; the
   fitter's select/decode logic for that index feeds the add
   combinationally in the same cycle. **The exact same class of bug** as
   the DW `acc[dl]`-select issue fixed in #2 above — it was simply never
   applied to PW, since PW wasn't the worst offender at the time.
3. **PW core, activation address into RAM** (-1.86ns,
   `u_pw|pix[2] -> act_mem_rtl_0...ram_block2a135~reg0`): the activation
   read address `pix * cfg_in_tiles + ict` lands directly on `act_mem`'s
   own physical M20K output register in the same cycle it's computed —
   the same *shape* as DW's original (fixed) rowbuf-into-DSP issue, but
   for a RAM read address instead of a DSP input.

None of these three were fixed this session (only the DW mux-into-DSP
issue and the requant-select issue were) — #2 and #3 were found afterward,
during the planning work for this redo, by looking past just the single
worst path in the STA report. This is itself a lesson: **always scan the
first ~10-20 violated paths, not just the worst one** — v1's triage
repeatedly focused on the top path and missed siblings of the same
severity in the other core.

### Dead ends — don't retry any of these blindly

- `(* multstyle = "logic" *)` in three syntactic forms (on the array
  declaration, on a genvar-generated per-channel scalar register, on a
  genvar-generated per-channel continuous-assign wire) — Quartus's
  synthesis log rejects all three identically: `Target of multistyle not
  multiplier or user instance`. This Quartus version/flow does not honor
  `multstyle` on an unrolled per-channel multiply this way.
- `set_instance_assignment -name DSP_BLOCK_BALANCING "NO CHAIN"` — wrong
  assignment; Quartus rejected the value outright (error 125036).
  `DSP_BLOCK_BALANCING` is actually about logic-vs-DSP area tradeoff, not
  cascade chaining.
- `set_global_assignment -name AUTO_CASCADE_CHAINS Off` — valid, compiled
  clean, **zero effect** on this specific issue.
- `(* preserve *)` on the accumulator/product arrays — compiled, but made
  timing measurably *worse* (blocks beneficial retiming too).
- genvar-generate restructuring alone, no attribute — zero effect (see
  above), proves the issue is placement-time, not RTL-structural.

If a future session wants to keep chasing this exact issue instead of
redoing the architecture, it needs real Quartus/Agilex-5-Pro documentation
access to find the actual correct lever — not more attribute guessing.

## Architectural lessons for v2 (timing as a first-class constraint)

- **A 32-wide (or 128-wide) parallel MAC array indexed by a shared array +
  for-loop invites the fitter to treat spare per-channel DSP capacity as a
  poolable resource**, even when every channel is logically independent —
  and per-channel `generate` scoping does *not* prevent this (see above).
  Consider a smaller number of genuinely time-multiplexed MAC lanes
  (the PW core's existing approach — 128 mults time-multiplexed 4× rather
  than one DSP per channel across 512 possible MACs — already points this
  direction) so there's less spare capacity for the fitter to find in the
  first place, and the design is easier to reason about under STA.
- **Any select-mux feeding directly into a DSP, or into a register whose
  output feeds a DSP, needs its own pipeline stage as a design rule from
  the start** — not something to discover after the fact via a failing
  STA report. Every timing fix this session and last was exactly this
  shape (mux-then-arithmetic-in-one-cycle).
- **Decide the clock architecture before writing RTL.** Given the measured
  Fmax (194MHz) even for an already twice-pipelined v1 core, budget either
  (a) much deeper pipelining margin from the start if 310MHz on a single
  clock domain is a hard requirement, or (b) adopt a split-clock design
  from day one: compute core on its own slower (~150-190MHz) clock,
  bridged via CDC to the 310MHz AXI4-facing logic. Given how much
  dedicated effort (~20 commits + this session) went into chasing 310MHz
  on a single domain without fully closing it, (b) is probably the
  pragmatic choice — and `domofon_cnn_mem_cdc.sv` above is already built
  and verified for exactly this.
- If (b) is chosen, the clock source is a real system decision, not an RTL
  one: the LPDDR4B EMIF's own IOPLL already generates a spare 155MHz
  output but it's unwired inside the qsys-generated subsystem (exporting
  it means a qsys regen — see `qsys-generation-pitfalls` project memory
  for why that's risky and how to do it safely with a checkpoint first).
  A lower-risk alternative: the standalone (non-qsys) `pll` IP at
  `GHRD/ip/pll.ip` currently only exposes one 100MHz output
  (`system_clk_100_internal` in `golden_top.v`) — adding a second output
  there doesn't touch the hard-won LPDDR4B bring-up at all.

## Workflow notes worth keeping for v2

- The real, authoritative timing source of truth is the full SoC build at
  `/home/togr/domofon/GHRD` (`golden_top.qsf` references the CNN RTL files
  directly — always live, never stale). Run
  `cd /home/togr/domofon/GHRD && quartus_sh --flow compile golden_top -c golden_top`
  (~27min), then read `output_files/golden_top.sta.summary` for worst
  slack per clock, and `output_files/golden_top.sta.rpt`'s "Fmax Summary"
  section for the real achievable Fmax (search `Fmax Summary` — don't
  hand-compute it from slack, Quartus's own number accounts for things a
  manual calc misses).
- For **fast iteration** (~2-3min vs 27min), there's a standalone
  block-level project mirroring the existing `domofon_pixel_core` pattern:
  `hdl/scripts/create_quartus_cnn_project.tcl` (creates
  `build/quartus_cnn/domofon_cnn_top`) + `hdl/constraints/domofon_cnn_top.sdc`.
  **Caveat**: all ports are `VIRTUAL_PIN` here (no real downstream
  consumer), so Quartus can relocate low-fanout registers into unrelated
  spare DSP storage, producing spurious "critical paths" that don't
  reproduce on the real chip — always cross-check a fast-project finding
  against a real GHRD compile before trusting it, but it's reliable enough
  to A/B test whether a specific change *changed anything at all* (e.g.
  it correctly showed the multstyle/generate-block experiments had zero
  effect, matching the real chip).
- Questa/vsim needs `export SALT_LICENSE_SERVER=";/home/togr/.altera.quartus/questa_lic.dat"`
  — set in `~/.bashrc` but not sourced by non-interactive shells, so
  export it explicitly every time.
- Testbench lesson (cost real debugging time this session): for
  single-cycle handshake pulses, always use a **pre-test** loop —
  `while (!cond) @(posedge clk);` — never a **post-test** `do @(posedge clk); while (!cond);`,
  which unconditionally burns one clock edge before ever checking the
  condition and can silently miss a pulse that happens to land on the
  same cycle as a preceding event.

## Branch layout

- `main` — full v1 CNN history, frozen at this commit, kept for reference
  (bit-exact functional model, compiler, format spec, CDC bridge all still
  valid and reusable).
- Redo branch (forked from `b7aa497`, the last commit before CNN work
  started) — the Hough gen-2 optimizations (5 parallel theta lanes,
  on-chip M20K accumulation) are already in this ancestry, no cherry-pick
  needed. Fresh CNN compute-core design starts here, timing-first.
