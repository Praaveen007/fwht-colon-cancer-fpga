#!/usr/bin/env python3
"""
Golden model + parameter export for the FWHT + Gaussian Naive Bayes colon-cancer
classifier on FPGA.

Pipeline (identical integer arithmetic to the RTL):
  1. Host side : x_q = round(log2(expression) * 2^FRAC)  -> int16 (Q8.8)
  2. FPGA      : pad 2000 -> 2048 with zeros, in-place FWHT (11 stages, exact integer)
  3. FPGA      : pick NFEAT coefficients (index ROM), f = sat16(coeff >>> shift_i)
  4. FPGA      : score_c = K_c + sum_i w_ci * (f_i - mu_ci)^2   for c in {normal, tumor}
                 class = (score_t < score_n) ? TUMOR(1) : NORMAL(0)

Training (feature selection + GNB fit) uses ONLY the training split, so the
held-out test accuracy is leakage-free. A 5-fold CV of the full fixed-point
pipeline (selection inside each fold) is also reported.

Outputs go to ../mem/ :
  samples.mem       62*2000 lines, 16-bit hex, sample-major (testbench / sample ROM)
  labels.mem        62 lines, true label (1 = tumor)
  split.mem         62 lines, 1 = held-out test sample
  feat_rom.mem      NFEAT lines, {shift[3:0], index[10:0]} (15 bits, hex)
  param_rom.mem     NFEAT lines, {mu_n[15:0], mu_t[15:0], w_n[17:0], w_t[17:0]} (68 bits, hex)
  gnb_consts.vh     K_N, K_T localparams (64-bit signed)
  expected.mem      62 lines, {class(4 bits), score_n(64), score_t(64)} hex
"""
import argparse
import math
import os
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

N_GENES = 2000
LOG2N = 11
N = 1 << LOG2N          # 2048
FRAC = 8                # Q8.8 input
FEAT_BITS = 13          # target |feature| < 2^13 on training data (int16 leaves 4x headroom)
W_BITS = 18             # unsigned weight width
MU_BITS = 16


# ---------------------------------------------------------------- data
def load_csv(path):
    raw = np.loadtxt(path, delimiter=",", skiprows=1)
    y = raw[:, 0].astype(np.int64)
    x = raw[:, 1:]
    assert x.shape[1] == N_GENES
    return x, y


def quantize_input(x):
    q = np.round(np.log2(x) * (1 << FRAC)).astype(np.int64)
    return np.clip(q, -32768, 32767)


# ---------------------------------------------------------------- FWHT (same schedule as RTL)
def fwht_int(xq):
    """In-place iterative FWHT, natural (Hadamard) order, exact integers.
    xq: (n_samples, 2000) int64 -> (n_samples, 2048) int64"""
    a = np.zeros((xq.shape[0], N), dtype=np.int64)
    a[:, :N_GENES] = xq
    for s in range(LOG2N):
        h = 1 << s
        for k in range(N // 2):
            i = ((k >> s) << (s + 1)) | (k & (h - 1))
            j = i + h
            u = a[:, i].copy()
            v = a[:, j].copy()
            a[:, i] = u + v
            a[:, j] = u - v
    return a


def fwht_check(xq):
    """Cross-check against the Sylvester Hadamard matrix (natural order)."""
    H = np.array([[1]], dtype=np.int64)
    for _ in range(LOG2N):
        H = np.block([[H, H], [H, -H]])
    a = np.zeros((xq.shape[0], N), dtype=np.int64)
    a[:, :N_GENES] = xq
    return a @ H.T


# ---------------------------------------------------------------- training
def fisher_scores(c, y):
    c = c.astype(np.float64)
    m1, m0 = c[y == 1].mean(0), c[y == 0].mean(0)
    v1, v0 = c[y == 1].var(0), c[y == 0].var(0)
    return (m1 - m0) ** 2 / (v1 + v0 + 1e-12)


def sat16(v):
    return np.clip(v, -32768, 32767)


def extract(coeffs, idx, shift):
    return sat16(coeffs[:, idx] >> shift)   # numpy >> on int64 == Verilog >>> (arithmetic)


def train(coeffs_tr, y_tr, nfeat):
    sc = fisher_scores(coeffs_tr, y_tr)
    sc[0] = sc[0]  # DC allowed
    idx = np.argsort(-sc)[:nfeat]
    idx = np.sort(idx)
    mx = np.abs(coeffs_tr[:, idx]).max(0)
    shift = np.maximum(0, np.ceil(np.log2(mx + 1)).astype(np.int64) - FEAT_BITS)
    assert shift.max() <= 15
    f = extract(coeffs_tr, idx, shift)

    # Gaussian NB fit (float), then quantize
    params = {}
    var_all = f.astype(np.float64).var(0)
    eps = 1e-3 * var_all.max()
    for c in (0, 1):
        fc = f[y_tr == c].astype(np.float64)
        params[c] = (fc.mean(0), fc.var(0) + eps, (y_tr == c).mean())
    w_float = {c: 1.0 / (2.0 * params[c][1]) for c in (0, 1)}
    wmax = max(w_float[0].max(), w_float[1].max())
    wf = int(math.floor(math.log2(((1 << W_BITS) - 1) / wmax)))
    mu_q = {c: sat16(np.round(params[c][0]).astype(np.int64)) for c in (0, 1)}
    w_q = {c: np.round(w_float[c] * (1 << wf)).astype(np.int64) for c in (0, 1)}
    k_q = {}
    for c in (0, 1):
        var, prior = params[c][1], params[c][2]
        k = 0.5 * np.log(2 * np.pi * var).sum() - np.log(prior)
        k_q[c] = int(round(k * (1 << wf)))
    model = dict(idx=idx, shift=shift, mu_q=mu_q, w_q=w_q, k_q=k_q, wf=wf,
                 float_params=params)
    return model


def predict_fixed(coeffs, model):
    f = extract(coeffs, model["idx"], model["shift"])
    scores = {}
    for c in (0, 1):
        d = f - model["mu_q"][c]
        scores[c] = model["k_q"][c] + (model["w_q"][c] * d * d).sum(1)
    cls = (scores[1] < scores[0]).astype(np.int64)
    return cls, scores[0], scores[1]


def predict_float(coeffs, model):
    f = extract(coeffs, model["idx"], model["shift"]).astype(np.float64)
    s = {}
    for c in (0, 1):
        mu, var, prior = model["float_params"][c]
        s[c] = (0.5 * np.log(2 * np.pi * var) + (f - mu) ** 2 / (2 * var)).sum(1) - np.log(prior)
    return (s[1] < s[0]).astype(np.int64)


def stratified_split(y, test_frac, seed):
    rng = np.random.default_rng(seed)
    test = np.zeros(len(y), dtype=bool)
    for c in (0, 1):
        ids = np.where(y == c)[0]
        rng.shuffle(ids)
        test[ids[: int(round(len(ids) * test_frac))]] = True
    return test


def stratified_folds(y, k, seed):
    rng = np.random.default_rng(seed)
    fold = np.zeros(len(y), dtype=np.int64)
    for c in (0, 1):
        ids = np.where(y == c)[0]
        rng.shuffle(ids)
        fold[ids] = np.arange(len(ids)) % k
    return fold


def metrics(y, p):
    tp = int(((p == 1) & (y == 1)).sum()); tn = int(((p == 0) & (y == 0)).sum())
    fp = int(((p == 1) & (y == 0)).sum()); fn = int(((p == 0) & (y == 1)).sum())
    acc = (tp + tn) / len(y)
    return dict(TP=tp, TN=tn, FP=fp, FN=fn, acc=acc)


# ---------------------------------------------------------------- export
def hexw(v, bits):
    return format(int(v) & ((1 << bits) - 1), "0{}x".format((bits + 3) // 4))


def export(outdir, xq, y, test, model, cls, sn, st):
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, "samples.mem"), "w") as f:
        for row in xq:
            for v in row:
                f.write(hexw(v, 16) + "\n")
    with open(os.path.join(outdir, "labels.mem"), "w") as f:
        f.writelines(f"{v}\n" for v in y)
    with open(os.path.join(outdir, "split.mem"), "w") as f:
        f.writelines(f"{int(v)}\n" for v in test)
    with open(os.path.join(outdir, "feat_rom.mem"), "w") as f:
        for i, s in zip(model["idx"], model["shift"]):
            f.write(hexw((int(s) << LOG2N) | int(i), 4 + LOG2N) + "\n")
    with open(os.path.join(outdir, "param_rom.mem"), "w") as f:
        for i in range(len(model["idx"])):
            word = ((int(model["mu_q"][0][i]) & 0xFFFF) << 52) | \
                   ((int(model["mu_q"][1][i]) & 0xFFFF) << 36) | \
                   (int(model["w_q"][0][i]) << 18) | int(model["w_q"][1][i])
            f.write(hexw(word, 68) + "\n")
    with open(os.path.join(outdir, "gnb_consts.vh"), "w") as f:
        f.write("// Auto-generated by python/golden_model.py -- do not edit\n")
        f.write(f"// weight fraction bits WF = {model['wf']}\n")
        for name, c in (("K_N", 0), ("K_T", 1)):
            k = model["k_q"][c]
            sign = "-" if k < 0 else ""
            f.write(f"localparam signed [63:0] {name} = {sign}64'sd{abs(k)};\n")
        f.write(f"localparam integer NFEAT_GEN = {len(model['idx'])};\n")
    with open(os.path.join(outdir, "expected.mem"), "w") as f:
        for c, a, b in zip(cls, sn, st):
            f.write(hexw(c, 4) + hexw(a, 64) + hexw(b, 64) + "\n")


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--csv", default=os.path.join(ROOT, "data", "alon_colon.csv"))
    ap.add_argument("--out", default=os.path.join(ROOT, "mem"))
    ap.add_argument("--nfeat", type=int, default=200)
    ap.add_argument("--test-frac", type=float, default=0.3)
    ap.add_argument("--seed", type=int, default=7)
    args = ap.parse_args()

    x, y = load_csv(args.csv)
    xq = quantize_input(x)
    coeffs = fwht_int(xq)
    assert np.array_equal(coeffs, fwht_check(xq)), "FWHT mismatch vs Hadamard matrix"
    print(f"Samples: {len(y)} (tumor {int(y.sum())}, normal {int((y == 0).sum())}), "
          f"genes: {N_GENES} -> padded {N}")
    print(f"Max |FWHT coeff|: {int(np.abs(coeffs).max())} "
          f"({int(np.abs(coeffs).max()).bit_length() + 1} bits signed)")

    # ---- 5-fold CV of the whole fixed-point pipeline (selection inside folds)
    fold = stratified_folds(y, 5, args.seed)
    p_fix = np.zeros_like(y); p_flt = np.zeros_like(y)
    for k in range(5):
        tr = fold != k
        m = train(coeffs[tr], y[tr], args.nfeat)
        p_fix[~tr] = predict_fixed(coeffs[~tr], m)[0]
        p_flt[~tr] = predict_float(coeffs[~tr], m)
    print("5-fold CV  float :", metrics(y, p_flt))
    print("5-fold CV  fixed :", metrics(y, p_fix))

    # ---- deployed model: train split only
    test = stratified_split(y, args.test_frac, args.seed)
    model = train(coeffs[~test], y[~test], args.nfeat)
    cls, sn, st = predict_fixed(coeffs, model)
    pfl = predict_float(coeffs, model)
    print(f"Deployed model: train {int((~test).sum())} / test {int(test.sum())}, "
          f"NFEAT={args.nfeat}, WF={model['wf']}, shifts {int(model['shift'].min())}..{int(model['shift'].max())}")
    print("  train fixed :", metrics(y[~test], cls[~test]))
    print("  test  fixed :", metrics(y[test], cls[test]))
    print("  test  float :", metrics(y[test], pfl[test]))
    print("  fixed vs float agreement (all 62):", float((cls == pfl).mean()))
    export(args.out, xq, y, test, model, cls, sn, st)
    print("Exported to", args.out)


if __name__ == "__main__":
    main()
