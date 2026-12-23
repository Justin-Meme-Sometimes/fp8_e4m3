"""cocotb testbench for fp8_layernorm: checks every pipeline stage against
layernorm_golden_stages.py and reports the FIRST stage that diverges.

Same timing model as test_softmax_stages.py: a snapshot of all watched signals is taken on every
falling edge; a chunk driven at snapshot d is visible `lat` register stages later at snapshot d + lat.

Stages whose signals do not exist in the RTL yet are SKIPPED, so the test grows with the design:
write a stage, name its signal as in STAGES (or edit the table), and the check switches on.

Env knobs: LN_ROWS (limit #rows), LN_RESET_EACH_ROW (default 1), LN_MAX_GAP (idle cycles before each chunk).
"""

import os
import random
from dataclasses import dataclass

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

from layernorm_golden_stages import LNTrace, bf16_signed_to_float, layernorm_float, trace_row

SEARCH = 3
TIMEOUT_CYCLES = 200
SETTLE_CYCLES = 10          # when there is no out_valid yet, run this long after the last chunk
RESET_EACH_ROW = os.environ.get("LN_RESET_EACH_ROW", "1") == "1"
MAX_GAP = int(os.environ.get("LN_MAX_GAP", "0"))

DIRECTED_ROWS = [
    [1.0] * 8 + [-1.0] * 8,                    # hand example: mu = 0, var = 1, y = +-1
    [1.0, 2.0, 3.0, 4.0] * 4,
    [float(i) for i in range(16)],
    [-float(i) for i in range(16)],
    [0.0] * 15 + [10.0],
    [-5.0] * 15 + [5.0],
    [2.0] * 8 + [-2.0] * 8,                    # sigma^2 = 4  -> p = 24, f = 0, e = -128 (rsqrt = 1/2)
    [0.5] * 8 + [-0.5] * 8,                    # sigma^2 = 1/4 -> p = 20, f = 0, e = +128 (rsqrt = 2)
    [255.0] * 8 + [-255.0] * 8,                # largest variance: V ~ 2^38, needs the full var width
]
EXTREME_ROWS = [[v] * 16 for v in (0.0, 3.0, -100.0, 255.0, -255.0)]   # var = 0, only eps survives
def _outlier_row(i: int) -> list[float]:
    rng = random.Random(i)
    return [rng.uniform(-1, 1) for _ in range(15)] + [50.0]


OUTLIER_ROWS = [_outlier_row(i) for i in range(5)]
# S4 cases: one_pos of V + eps should hit every value from 5 (V ~ 0, only eps) up to 37 (+-255 rows).
# V = sigma^2 * 2^22, so amplitude 2^(k/2) gives p ~ k + 20; sweep k in half-octave steps.
TINY_VAR_ROWS = [
    [0.0] * 15 + [1 / 128],                    # one LSB of difference: V = 15 * 2^4 ... only eps and a sliver
    [0.0] * 8 + [1 / 128] * 8,
    [0.0] * 8 + [2 / 128] * 8,
    [1.0] * 15 + [1.0 + 1 / 128],
]
def _sweep_row(k: int, j: int) -> list[float]:
    rng = random.Random(100 * k + j)              # one generator per row, not per element
    amp = 2.0 ** (k / 2)
    return [rng.uniform(-amp, amp) for _ in range(16)]


SWEEP_ROWS = [_sweep_row(k, j) for k in range(-14, 16) for j in range(2)]
# V' exactly on, just below and just above a power of two (idx/w edge cases: mantissa all 0s / all 1s)
POW2_ROWS = [[a] * 8 + [-a] * 8 for a in (1 / 128, 2 / 128, 0.5, 1.0, 2.0, 4.0, 16.0, 64.0, 128.0)]
RANDOM_SETS = [(1.0, 30), (6.0, 30), (60.0, 30)]                      # (range, count)
OFFSET_ROWS = 15                                                      # 100 + U(-1, 1)


@dataclass
class Stage:
    name: str
    signal: str        # RTL signal (packed lanes of 16 bits, or a single value of `width` bits)
    lanes: int
    width: int
    signed: bool
    per: str           # "chunk" or "row"
    tol: float
    golden: object     # fn(LNTrace, chunk_idx) -> list of expected raw values
    lat: int = 0       # chunk stages: register depth after the chunk is driven
    valid: str = ""    # row stages: signal whose first rising 1 marks when it is valid


# Signal names for stages that are not written yet are PLACEHOLDERS: rename them to match your RTL.
ALL_STAGES = [
    Stage("S1 c1 chunk sum", "s1_ins_chunk", 1, 18, True, "chunk", 0, lambda t, c: [t.c1[c]], lat=1),
    Stage("S1 c2 chunk sum x^2", "s1_sq_chunk", 1, 33, True, "chunk", 0, lambda t, c: [t.c2[c]], lat=1),
    Stage("S2 running S1", "s2_ins_sum", 1, 20, True, "chunk", 0, lambda t, c: [t.s1[c]], lat=2),
    Stage("S2 running S2", "s2_sq_sum", 1, 35, True, "chunk", 0, lambda t, c: [t.s2[c]], lat=2),
    Stage("S3 mu Q8.7", "s3_mean", 1, 16, True, "row", 0, lambda t, c: [t.mu], valid="s4_valid"),
    Stage("S3 V = 16*S2 - S1^2", "s3_var", 1, 39, True, "row", 0, lambda t, c: [t.v], valid="s4_valid"),
    Stage("S3 V + eps", "var_p", 1, 39, True, "row", 0, lambda t, c: [t.v_eps], valid="s4_valid"),
    Stage("S4 one_pos p", "one_pos", 1, 16, False, "row", 0, lambda t, c: [t.one_pos], valid="s4_valid"),
    Stage("S4 log idx", "idx", 1, 4, False, "row", 0, lambda t, c: [t.log_idx], valid="s4_valid"),
    Stage("S4 log w", "w", 1, 4, False, "row", 0, lambda t, c: [t.log_w], valid="s4_valid"),
    Stage("S4 log2 frac Q0.10", "f", 1, 16, False, "row", 0, lambda t, c: [t.log_frac_q10], valid="s4_valid"),
    # S5: S4 results registered, then e = ((22 - p)*128 - f7) >> 1
    Stage("S5 one_pos (reg)", "s5_one_pos", 1, 6, False, "row", 0, lambda t, c: [t.one_pos], valid="s5_valid"),
    Stage("S5 f Q0.7", "s5_f_7", 1, 16, False, "row", 0, lambda t, c: [t.log_frac_q10 >> 3], valid="s5_valid"),
    Stage("S5 rsqrt exp e Q8.7", "s5_e", 1, 16, True, "row", 0, lambda t, c: [t.e], valid="s5_valid"),
    Stage("S6 d = x - mu", "s6_d", 16, 16, True, "row", 0, lambda t, c: t.d, valid="s7_valid"),
    Stage("S8 l = log2|d| + e", "s8_l", 16, 16, True, "row", 0, lambda t, c: t.l, valid="s9_valid"),
    Stage("FINAL y bf16", "out", 16, 16, False, "row", 0, lambda t, c: t.bf16, valid="out_valid"),
]


def decode(raw: int, lanes: int, width: int, signed: bool, lane_bits: int = 16) -> list[int]:
    out = []
    for i in range(lanes):
        v = (raw >> (i * lane_bits)) & ((1 << width) - 1)
        if signed and v & (1 << (width - 1)):
            v -= 1 << width
        out.append(v)
    return out


def present(dut, name: str) -> bool:
    try:
        getattr(dut, name)
        return True
    except AttributeError:
        return False


async def snapshot(dut, watch: list[str]) -> dict:
    snap = {}
    for name in watch:
        h = getattr(dut, name)
        try:
            snap[name] = int(h.value)
        except (TypeError, ValueError):   # unpacked array: lane i at bits [16i +: 16]
            snap[name] = sum((int(h[i].value) & 0xFFFF) << (16 * i) for i in range(len(h)))
    return snap


def read_stage(snap: dict, st: Stage) -> list[int]:
    return decode(snap[st.signal], st.lanes, st.width, st.signed)


def bad_lanes(got, exp, tol):
    return [i for i, (g, e) in enumerate(zip(got, exp)) if abs(g - e) > tol]


@dataclass
class Result:
    row: int
    stage: Stage
    chunk: int | None
    ok: bool
    got: list
    exp: list
    note: str = ""


async def reset(dut):
    dut.rst_n.value = 0
    dut.valid.value = 0
    dut.compute_state.value = 0
    dut.clr.value = 0
    dut.con.value = 0
    dut.ins.value = 0
    for _ in range(2):
        await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    await FallingEdge(dut.clk)


def pack_chunk(vals: list[int]) -> int:
    word = 0
    for i, v in enumerate(vals):
        word |= (v & 0xFFFF) << (16 * i)
    return word


async def run_row(dut, row_idx: int, trace: LNTrace, stages: list[Stage], watch: list[str]) -> list[Result]:
    log: list[dict] = []
    drive_idx: list[int] = []
    wait_out = any(s.signal == "out" for s in stages)

    for c in range(4):
        for _ in range(random.randint(0, MAX_GAP) if MAX_GAP else 0):
            log.append(await snapshot(dut, watch))
            dut.valid.value = 0
            dut.compute_state.value = int(c > 0)
            await FallingEdge(dut.clk)
        log.append(await snapshot(dut, watch))
        drive_idx.append(len(log) - 1)
        dut.compute_state.value = 1
        dut.valid.value = 1
        dut.ins.value = pack_chunk(trace.x[c * 4 : c * 4 + 4])
        await FallingEdge(dut.clk)
    dut.compute_state.value = 0
    dut.valid.value = 0

    timed_out = False
    if wait_out:
        timed_out = True
        for _ in range(TIMEOUT_CYCLES):
            s = await snapshot(dut, watch)
            log.append(s)
            if s["out_valid"]:
                timed_out = False
                break
            await FallingEdge(dut.clk)
        extra = 2
    else:
        extra = SETTLE_CYCLES
    for _ in range(extra):
        await FallingEdge(dut.clk)
        log.append(await snapshot(dut, watch))

    results: list[Result] = []
    for st in stages:
        if st.per == "chunk":
            for c in range(4):
                exp = st.golden(trace, c)
                n = drive_idx[c] + st.lat
                got = read_stage(log[n], st) if n < len(log) else [None] * st.lanes
                ok = n < len(log) and not bad_lanes(got, exp, st.tol)
                note = ""
                if not ok:
                    for off in range(-SEARCH, SEARCH + 1):
                        m = n + off
                        if off and 0 <= m < len(log) and not bad_lanes(read_stage(log[m], st), exp, st.tol):
                            note = f"matches at {off:+d} cycle(s) -> timing, not value"
                            break
                results.append(Result(row_idx, st, c, ok, got, exp, note))
        else:
            exp = st.golden(trace, 0)
            n = next((i for i, s in enumerate(log) if s[st.valid]), None)
            if n is None:
                results.append(Result(row_idx, st, None, False, [None] * st.lanes, exp, f"{st.valid} never asserted"))
                continue
            got = read_stage(log[n], st)
            ok = not bad_lanes(got, exp, st.tol)
            note = ""
            if not ok:
                for m in range(n, len(log)):
                    if not bad_lanes(read_stage(log[m], st), exp, st.tol):
                        note = f"matches {m - n:+d} cycle(s) after {st.valid}"
                        break
            results.append(Result(row_idx, st, None, ok, got, exp, note))

    if timed_out:
        results.append(Result(row_idx, stages[-1], None, False, [], [], f"TIMEOUT: out_valid never asserted in {TIMEOUT_CYCLES} cycles"))
    return results


def accuracy_report(traces: list[LNTrace], outs: dict[int, list[int]], labels: list[str]) -> str:
    """RTL bf16 output vs exact float64 layer norm of the same quantized inputs."""
    cats: dict[str, list[tuple[float, float, list[float]]]] = {}
    for ri, tr in enumerate(traces):
        if ri not in outs:
            continue
        ref = layernorm_float(tr.x)
        hw = [bf16_signed_to_float(b) for b in outs[ri]]
        errs = [abs(h - r) for h, r in zip(hw, ref)]
        rels = [e / abs(r) for e, r in zip(errs, ref) if abs(r) > 0.05]
        for key in (labels[ri], "ALL"):
            cats.setdefault(key, []).append((sum(errs) / len(errs), max(errs), rels))
    lines = [f"\n{'rows':<14}{'n':>5}{'mean |err|':>13}{'max |err|':>12}{'mean rel err%':>15}"]
    for name in [k for k in cats if k != "ALL"] + ["ALL"]:
        v = cats[name]
        rels = [r for t in v for r in t[2]]
        lines.append(
            f"{name:<14}{len(v):>5}{sum(t[0] for t in v) / len(v):>13.5f}{max(t[1] for t in v):>12.5f}"
            f"{100 * sum(rels) / max(1, len(rels)):>15.3f}"
        )
    return "\n".join(lines)


def fmt(v):
    return "-" if v is None else str(v)


def report_first_divergence(row_idx: int, row_results: list[Result], printed: list[int], limit: int = 8):
    for r in row_results:
        if r.ok:
            continue
        if printed[0] >= limit:
            return
        printed[0] += 1
        where = f"chunk {r.chunk}" if r.chunk is not None else "row"
        cocotb.log.warning(
            f"row {row_idx:2d} FIRST DIVERGENCE at [{r.stage.name}] ({r.stage.signal}, {where}, tol {r.stage.tol})\n"
            f"        got : {[fmt(v) for v in r.got]}\n"
            f"        exp : {r.exp}" + (f"\n        note: {r.note}" if r.note else "")
        )
        return


@cocotb.test()
async def layernorm_stage_by_stage(dut):
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())

    stages = [s for s in ALL_STAGES if present(dut, s.signal) and (not s.valid or present(dut, s.valid))]
    skipped = [s.name for s in ALL_STAGES if s not in stages]
    watch = sorted({s.signal for s in stages} | {s.valid for s in stages if s.valid} | ({"out_valid"} if any(s.signal == "out" for s in stages) else set()))
    dut._log.info(f"checking {len(stages)} stages; skipped (no RTL signal yet): {skipped}")

    random.seed(0)
    rows, labels = [], []
    rows += DIRECTED_ROWS;  labels += ["directed"] * len(DIRECTED_ROWS)
    rows += EXTREME_ROWS;   labels += ["all-equal"] * len(EXTREME_ROWS)
    rows += OUTLIER_ROWS;   labels += ["outlier"] * len(OUTLIER_ROWS)
    rows += TINY_VAR_ROWS;  labels += ["tiny var"] * len(TINY_VAR_ROWS)
    rows += POW2_ROWS;      labels += ["pow2 var"] * len(POW2_ROWS)
    rows += SWEEP_ROWS;     labels += ["sweep 2^k"] * len(SWEEP_ROWS)
    for rng, count in RANDOM_SETS:
        rows += [[random.uniform(-rng, rng) for _ in range(16)] for _ in range(count)]
        labels += [f"rand +-{rng:g}"] * count
    rows += [[100 + random.uniform(-1, 1) for _ in range(16)] for _ in range(OFFSET_ROWS)]
    labels += ["big offset"] * OFFSET_ROWS
    limit = int(os.environ.get("LN_ROWS", len(rows)))
    rows, labels = rows[:limit], labels[:limit]

    trs = [trace_row(r) for r in rows]
    ps = sorted({t.one_pos for t in trs})
    dut._log.info(f"{len(rows)} rows; one_pos of V+eps covered: {ps}")
    dut._log.info(f"e (rsqrt exponent, Q8.7) range over the rows: {min(t.e for t in trs)} .. {max(t.e for t in trs)}")

    await reset(dut)

    all_results: list[Result] = []
    traces: list[LNTrace] = []
    printed = [0]
    for ri, row in enumerate(rows):
        if RESET_EACH_ROW and ri:
            await reset(dut)
        trace = trace_row(row)
        traces.append(trace)
        res = await run_row(dut, ri, trace, stages, watch)
        all_results += res
        report_first_divergence(ri, res, printed)
        for _ in range(3):
            await FallingEdge(dut.clk)

    lines = [f"\n{'stage':<26}{'signal':<16}{'pass/total':>12}   tol"]
    total_fail = 0
    for st in stages:
        rs = [r for r in all_results if r.stage is st]
        ok = sum(r.ok for r in rs)
        total_fail += len(rs) - ok
        per_chunk = ""
        if st.per == "chunk":
            per_chunk = "  per-chunk: " + " ".join(
                f"c{c}={sum(r.ok for r in rs if r.chunk == c)}/{sum(1 for r in rs if r.chunk == c)}" for c in range(4)
            )
        lines.append(f"{'ok  ' if ok == len(rs) else 'FAIL'} {st.name:<26}{st.signal:<16}{ok:>6}/{len(rs):<5}  {st.tol}{per_chunk}")
    first_bad = next((st for st in stages if any((r.stage is st and not r.ok) for r in all_results)), None)
    lines.append(f"\nrows: {len(rows)}   failing checks: {total_fail}")
    lines.append(f"earliest failing stage in pipeline order: {first_bad.name if first_bad else 'none'}")
    dut._log.info("\n".join(lines))

    outs = {r.row: r.got for r in all_results if r.stage.signal == "out" and r.got and None not in r.got}
    if outs:
        dut._log.info("bf16 output (out) vs exact float64 layer norm" + accuracy_report(traces, outs, labels))

    assert total_fail == 0, f"{total_fail} stage checks failed; earliest failing stage: {first_bad.name if first_bad else '-'}"
