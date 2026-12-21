# Layer norm: the math behind `layernorm_golden_stages.py`

Notation: $N = 16$ elements, input $x_i$ is real, $X_i = 128\,x_i$ is the Q8.7 integer the hardware sees.
Everything below is in the order the golden model runs it.

---

## 0. Plain layer norm (what we are approximating)

$$
\mu = \frac{1}{N}\sum_i x_i
\qquad
\sigma^2 = \frac{1}{N}\sum_i x_i^2 - \mu^2
\qquad
y_i = \frac{x_i - \mu}{\sqrt{\sigma^2 + \varepsilon}}
$$

Two hard operations: a **reciprocal square root** and **16 multiplies**. The log domain turns both into
adds and shifts.

---

## 1. Chunk sums (4 values per cycle)

$$
c_1 = \sum_{j \in \text{chunk}} X_j
\qquad
c_2 = \sum_{j \in \text{chunk}} X_j^2
$$

## 2. Running sums over the 4 chunks

$$
S_1 = \sum_{i=0}^{15} X_i = 2^{7}\sum x_i
\qquad
S_2 = \sum_{i=0}^{15} X_i^2 = 2^{14}\sum x_i^2
$$

($S_2$ carries $2^{14}$ because squaring a Q8.7 number squares its $2^7$ scale.)

## 3. Mean and variance (integers only, no division)

Mean is a shift, since $N = 2^4$:

$$
\mu_X = S_1 \gg 4 \qquad (\text{Q8.7})
$$

Variance, scaled so it stays an exact integer:

$$
V = N\,S_2 - S_1^2 = 16\,S_2 - S_1^2
$$

Why this equals $\sigma^2$ times a constant:

$$
V = 2^{14}\Big(N\sum x_i^2 - \big(\sum x_i\big)^2\Big)
  = 2^{14}\,N^2\Big(\tfrac{1}{N}\sum x_i^2 - \mu^2\Big)
  = 2^{14}\cdot 2^{8}\,\sigma^2
$$

$$
\boxed{V = 2^{22}\,\sigma^2}
$$

The $2^{22}$ is never computed. It only shows up as the constant $22$ in step 5.

Add epsilon on the same scale (so $\log_2 0$ never happens):

$$
V' = V + \varepsilon_{\text{const}}
\qquad
\varepsilon_{\text{const}} = \operatorname{round}(\varepsilon \cdot 2^{22}) \approx 42 \quad (\varepsilon = 10^{-5})
$$

---

## 4. $\log_2$ of the variance (same trick as softmax S9)

Write $V'$ with its leading one at bit position $p$:

$$
V' = 2^{p}\,(1 + m), \qquad m \in [0,1)
\quad\Rightarrow\quad
\log_2 V' = p + \log_2(1+m)
$$

Take the 7 bits below the leading one, split them into `idx` (3 bits) and `w` (4 bits), and look up the
fraction with the 8-segment LUT:

$$
f \approx \underbrace{L[\text{idx}]}_{\text{9-entry table}} + \frac{(L[\text{idx}+1] - L[\text{idx}])\cdot w}{16}
\qquad (\text{Q0.10})
$$

$$
f_7 = f \gg 3 \qquad (\text{Q0.7})
$$

Remove the scale:

$$
\log_2(\sigma^2 + \varepsilon) = \log_2 V' - 22 = p + f - 22
$$

## 5. Reciprocal square root exponent

$$
e = -\tfrac12 \log_2(\sigma^2 + \varepsilon) = \tfrac12\,(22 - p - f)
$$

In Q8.7 (this is the line in the code):

$$
\boxed{e = \Big(\big((22 - p)\ll 7\big) - f_7\Big) \gg 1}
$$

This is a **single number for the whole row**. Dividing by $\sqrt{\cdot}$ became a shift and a subtract.

---

## 6. Per element: centre

$$
d_i = \operatorname{sat16}(X_i - \mu_X)
\qquad
s_i = [\,d_i < 0\,]
$$

($d_i = 0$ is a special case and outputs 0.)

## 7. Per element: $\log_2|d_i|$

Same leading-one split on $|d_i|$, with leading-one position $q$ and fraction $f_d$:

$$
|d_i| = 2^{q}(1 + m_d)
\quad\Rightarrow\quad
\log_2\frac{|d_i|}{128} = (q - 7) + f_d
$$

(The $-7$ removes the Q8.7 scale.) In Q8.7:

$$
\boxed{\ell_d = \big((q - 7) \ll 7\big) + f_{d,7}}
$$

## 8. Per element: multiply by rsqrt = add in the log domain

$$
y_i = \frac{d_i}{\sqrt{\sigma^2+\varepsilon}}
\quad\Rightarrow\quad
\log_2|y_i| = \log_2|d_i| - \tfrac12\log_2(\sigma^2+\varepsilon) = \log_2|d_i| + e
$$

$$
\boxed{\ell = \operatorname{sat16}(\ell_d + e)}
$$

The 16 multiplies became 16 adds.

## 9. Back to a number: $2^{\ell}$ as bf16 (shared with softmax)

Split $\ell$ (Q8.7) into integer part $k$ and fraction:

$$
k = \ell \gg 7
\qquad
\text{frac} = \ell \,\&\, 127 = (\text{idx}_e \ll 4) \,|\, w_e
$$

$$
2^{\ell/128} = 2^{k}\cdot 2^{\text{frac}/128}
\qquad
2^{\text{frac}/128} \approx E[\text{idx}_e] + \frac{(E[\text{idx}_e+1] - E[\text{idx}_e])\cdot w_e}{16}
\qquad (\text{Q1.10, in } [1,2))
$$

bf16 fields:

$$
\text{exp} = k + 127
\qquad
\text{mant} = (\text{Q1.10 value} \gg 3)\,\&\,\texttt{0x7F}
\qquad
\text{sign} = s_i
$$

$$
y_i = (-1)^{s_i}\cdot 2^{\,\text{exp}-127}\cdot\big(1 + \text{mant}/128\big)
$$

Flush to zero if $\text{exp} \le 0$, clamp to the max exponent (254) if it is too large.

---

## Worked example: eight $+1$, eight $-1$

| Step | Value |
|---|---|
| $X_i$ | $\pm 128$ |
| $S_1$ | $0$ |
| $S_2$ | $16 \cdot 128^2 = 2^{18}$ |
| $\mu_X$ | $0$ |
| $V = 16 S_2 - S_1^2$ | $2^{22}$ (so $\sigma^2 = 1$) |
| $V'$ | $2^{22} + 42$, so $p = 22$, $f \approx 0$ |
| $e$ | $((22-22)\ll 7 - 0)\gg 1 = 0$ (rsqrt = 1) |
| $d_i$ | $\pm 128$, so $q = 7$, $\ell_d = 0$ |
| $\ell = \ell_d + e$ | $0$, so $2^0 = 1$ |
| $y_i$ | $\pm 1$ |

---

## Where the error comes from

| Source | Effect |
|---|---|
| Linear interpolation in the $\log_2$ and $2^x$ tables | small, either sign |
| $f \gg 3$ (Q0.10 to Q0.7) truncates | biases $\log_2$ low |
| bf16 mantissa truncation ($\gg 3$) | biases the result low |
| Saturation of $d$ or $\ell$ | only for extreme rows |

Together these give about 0.6 to 1.6 % mean relative error with a systematic ~1 % underestimate. Rounding
the two truncations instead of dropping bits should remove most of that bias.

## Code map

| Math step | Python |
|---|---|
| 1, 2 | `c1`, `c2`, `s1`, `s2` loop in `trace_row` |
| 3 | `tr.mu`, `tr.v`, `tr.v_eps` |
| 4 | `log2_q7`, `leading_one_split` |
| 5 | `tr.e` |
| 6 to 8 | per-element loop: `d`, `log_d`, `l` |
| 9 | `signed_exp2_to_bf16` |
