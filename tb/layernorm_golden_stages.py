"""Golden model for a softmax-style layer norm, with a per-stage trace.

Two models of the same thing:
  layernorm_float(x)   plain layer norm in float64 (the ground truth)
  trace_row(x_real)    fixed-point, log-domain model that mirrors the planned RTL

Fixed-point plan (N = 16 values, 4-wide chunks, x is Q8.7 like the softmax unit):
  1. per chunk:   c1 = sum(x)  (Q8.7)      c2 = sum(x*x)  (Q16.14)
  2. running:     S1 += c1                 S2 += c2
  3. mean/var:    mu = S1 >> 4  (Q8.7)
                  V  = 16*S2 - S1*S1 = sigma^2 * 2^22          (2^14 from Q8.7 squared, 2^8 from N^2)
                  V' = V + eps * 2^22
  4. log2(V'):    p = leading-one position, f = log2 of the 7 bits below it (LUT interpolation)
                  log2(sigma^2 + eps) = p + f - 22
  5. rsqrt exp:   e = -1/2 * log2(sigma^2 + eps) = ((22 - p) * 128 - f7) >> 1   (Q8.7)
  6. per element: d = sat16(x - mu), sign = d < 0
  7.              log2|d| = (q - 7) * 128 + f_d7    (q = leading-one position of |d|)
  8.              l = sat16(log2|d| + e)  -> 2^l as bf16 (same conversion as softmax) with the sign bit
The log2 / exp2 tables and the 2^out -> bf16 rule are shared with softmax_golden_stages.py.

    .venv/bin/python tb/layernorm_golden_stages.py
"""

import math
import random
from dataclasses import dataclass, field

from softmax_golden_stages import (
    CHUNK,
    Q_IN,
    ROW,
    SCALE_IN,
    W_BITS,
    bf16_to_float,
    exp2_frac_q10,
    log2_frac_q10,
    quantize,
    sat16,
)

N = ROW                         # 16
LOG2_N = 4
SCALE_SHIFT = 2 * Q_IN + 2 * LOG2_N   # 22: V = sigma^2 * 2^22
EPS = 1e-5
BF16_MAX_EXP = 254


@dataclass
class LNTrace:
    x: list[int]                                   # quantized inputs, Q8.7
    c1: list[int] = field(default_factory=list)    # per-chunk sum of x
    c2: list[int] = field(default_factory=list)    # per-chunk sum of x^2 (Q16.14)
    s1: list[int] = field(default_factory=list)    # running S1 after each chunk
    s2: list[int] = field(default_factory=list)    # running S2 after each chunk
    mu: int = 0                                    # Q8.7
    v: int = 0                                     # 16*S2 - S1^2 = sigma^2 * 2^22
    v_eps: int = 0                                 # V + eps * 2^22
    one_pos: int = 0                               # p
    log_idx: int = 0
    log_w: int = 0
    log_frac_q10: int = 0                          # f, Q0.10
    e: int = 0                                     # -1/2 log2(sigma^2 + eps), Q8.7
    d: list[int] = field(default_factory=list)     # x - mu, Q8.7 (saturated)
    log_d: list[int] = field(default_factory=list) # log2|d|, Q8.7 (None-like sentinel for d == 0)
    l: list[int] = field(default_factory=list)     # log2|y|, Q8.7
    bf16: list[int] = field(default_factory=list)  # y as bf16 bit patterns


def leading_one_split(v: int):
    """(position of the leading one, idx, w) of an integer v >= 1, as in softmax S9."""
    p = v.bit_length() - 1
    mant7 = ((v << Q_IN) >> p) & (SCALE_IN - 1)    # 7 bits below the leading one
    return p, mant7 >> W_BITS, mant7 & ((1 << W_BITS) - 1)


def log2_q7(v: int):
    """log2 of an integer v >= 1 as (p, f7): log2(v) ~= p + f7 / 128."""
    p, idx, w = leading_one_split(v)
    return p, idx, w, log2_frac_q10(idx, w), log2_frac_q10(idx, w) >> 3


def signed_exp2_to_bf16(l: int, sign: int) -> int:
    """2^(l/128) as bf16 with a sign bit; mirrors exp2_to_bf16 plus an exponent clamp."""
    k = l >> Q_IN
    frac = l & (SCALE_IN - 1)
    m = exp2_frac_q10(frac >> W_BITS, frac & ((1 << W_BITS) - 1))
    e = k + 127
    if e <= 0:
        return 0
    if e > BF16_MAX_EXP:
        e, mant = BF16_MAX_EXP, 0x7F
    else:
        mant = (m >> 3) & 0x7F
    return (sign << 15) | (e << 7) | mant


def trace_row(row_real: list[float], eps: float = EPS) -> LNTrace:
    x = [quantize(v) for v in row_real]
    tr = LNTrace(x=x)

    s1 = s2 = 0
    for c in range(N // CHUNK):
        ins = x[c * CHUNK:(c + 1) * CHUNK]
        c1 = sum(ins)
        c2 = sum(v * v for v in ins)
        s1 += c1
        s2 += c2
        tr.c1.append(c1)
        tr.c2.append(c2)
        tr.s1.append(s1)
        tr.s2.append(s2)

    tr.mu = s1 >> LOG2_N
    tr.v = (s2 << LOG2_N) - s1 * s1
    assert tr.v >= 0
    tr.v_eps = tr.v + max(1, round(eps * (1 << SCALE_SHIFT)))

    tr.one_pos, tr.log_idx, tr.log_w, tr.log_frac_q10, f7 = log2_q7(tr.v_eps)
    tr.e = sat16((((SCALE_SHIFT - tr.one_pos) << Q_IN) - f7) >> 1)

    for xi in x:
        d = sat16(xi - tr.mu)
        tr.d.append(d)
        if d == 0:
            tr.log_d.append(0)
            tr.l.append(0)
            tr.bf16.append(0)
            continue
        a = abs(d)
        q, _, _, _, fd7 = log2_q7(a)
        log_d = ((q - Q_IN) << Q_IN) + fd7
        l = sat16(log_d + tr.e)
        tr.log_d.append(log_d)
        tr.l.append(l)
        tr.bf16.append(signed_exp2_to_bf16(l, 1 if d < 0 else 0))
    return tr


def layernorm_float(x_q: list[int], eps: float = EPS) -> list[float]:
    """Exact layer norm of the quantized inputs (the ground truth)."""
    xs = [v / SCALE_IN for v in x_q]
    mu = sum(xs) / len(xs)
    var = sum((v - mu) ** 2 for v in xs) / len(xs)
    return [(v - mu) / math.sqrt(var + eps) for v in xs]


def bf16_signed_to_float(b: int) -> float:
    mag = bf16_to_float(b & 0x7FFF)
    return -mag if b & 0x8000 else mag


def _report(name: str, rows: list[list[float]]):
    abs_errs, rel_errs, worst = [], [], 0.0
    for row in rows:
        tr = trace_row(row)
        ref = layernorm_float(tr.x)
        hw = [bf16_signed_to_float(b) for b in tr.bf16]
        for r, h in zip(ref, hw):
            err = abs(h - r)
            abs_errs.append(err)
            worst = max(worst, err)
            if abs(r) > 0.05:                       # relative error only where the answer is not ~0
                rel_errs.append(err / abs(r))
    print(f"{name:<14} rows={len(rows):<4} mean|err|={sum(abs_errs) / len(abs_errs):.5f} "
          f"max|err|={worst:.5f} mean rel err={100 * sum(rel_errs) / max(1, len(rel_errs)):.3f}%")


if __name__ == "__main__":
    # the hand-checked example: eight +1 and eight -1 -> mu = 0, var = 1, y = +/-1
    t = trace_row([1.0] * 8 + [-1.0] * 8)
    print("example [+1 x8, -1 x8]")
    print(f"  S1={t.s1[-1]}  S2={t.s2[-1]}  mu={t.mu}  V={t.v} (= 2^22 -> {t.v == 1 << 22})")
    print(f"  p={t.one_pos}  f={t.log_frac_q10}  e={t.e} (Q8.7, 0 means rsqrt = 1)")
    print(f"  y[0]={bf16_signed_to_float(t.bf16[0])}  y[15]={bf16_signed_to_float(t.bf16[15])}")

    t = trace_row([1.0, 2.0, 3.0, 4.0] * 4)
    print("example [1,2,3,4] x4  (float ref: -1.342, -0.447, 0.447, 1.342)")
    print("  hw :", [round(bf16_signed_to_float(b), 3) for b in t.bf16[:4]])

    random.seed(0)
    print()
    _report("all-equal", [[3.0] * 16, [-100.0] * 16, [0.0] * 16])
    _report("rand +-1", [[random.uniform(-1, 1) for _ in range(16)] for _ in range(200)])
    _report("rand +-6", [[random.uniform(-6, 6) for _ in range(16)] for _ in range(200)])
    _report("rand +-60", [[random.uniform(-60, 60) for _ in range(16)] for _ in range(200)])
    _report("big offset", [[100 + random.uniform(-1, 1) for _ in range(16)] for _ in range(200)])
    _report("one outlier", [[random.uniform(-1, 1) for _ in range(15)] + [50.0] for _ in range(200)])
