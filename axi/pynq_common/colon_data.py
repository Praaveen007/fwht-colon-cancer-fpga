"""
colon_data.py - data loaders and a bit-exact software model for the board notebooks.

Used by both IP 1 (AXI4-Lite only) and IP 2 (AXI4-Stream + DMA). Needs only numpy,
so it runs on the PYNQ-Z2 ARM core and on a PC.

  load_dataset(mem_dir)  -> samples (62 x 2000 int16), labels, split, expected
  SwModel(mem_dir)       -> same integer arithmetic as the RTL, run in software
                            (reference for bit-exact checks and for ARM timing)
"""
import os
import re
import numpy as np

NG = 2000
LOG2N = 11
N = 1 << LOG2N


def _hex_lines(path):
    with open(path) as f:
        return [ln.strip() for ln in f if ln.strip() and not ln.startswith("//")]


def _signed(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def load_dataset(mem_dir="mem"):
    """Returns (samples, labels, split, expected).

    samples  : (n, 2000) int16, log2(expression) in Q8.8
    labels   : (n,) 1 = tumor, 0 = normal
    split    : (n,) 1 = held-out test sample, 0 = training sample
    expected : list of (class, score_n, score_t) from the Python golden model
    """
    raw = np.array([int(h, 16) for h in _hex_lines(os.path.join(mem_dir, "samples.mem"))],
                   dtype=np.uint16)
    samples = raw.view(np.int16).reshape(-1, NG)
    labels = np.array([int(h, 16) for h in _hex_lines(os.path.join(mem_dir, "labels.mem"))])
    split = np.array([int(h, 16) for h in _hex_lines(os.path.join(mem_dir, "split.mem"))])
    expected = []
    for h in _hex_lines(os.path.join(mem_dir, "expected.mem")):
        v = int(h, 16)
        expected.append(((v >> 128) & 1,
                         _signed((v >> 64) & ((1 << 64) - 1), 64),
                         _signed(v & ((1 << 64) - 1), 64)))
    return samples, labels, split, expected


class SwModel:
    """FWHT + Gaussian NB in software, using the same ROM files as the FPGA."""

    def __init__(self, mem_dir="mem"):
        feat = [int(h, 16) for h in _hex_lines(os.path.join(mem_dir, "feat_rom.mem"))]
        self.idx = np.array([v & (N - 1) for v in feat], dtype=np.int64)
        self.shift = np.array([v >> LOG2N for v in feat], dtype=np.int64)
        par = [int(h, 16) for h in _hex_lines(os.path.join(mem_dir, "param_rom.mem"))]
        self.mu_n = np.array([_signed((v >> 52) & 0xFFFF, 16) for v in par], dtype=np.int64)
        self.mu_t = np.array([_signed((v >> 36) & 0xFFFF, 16) for v in par], dtype=np.int64)
        self.w_n = np.array([(v >> 18) & 0x3FFFF for v in par], dtype=np.int64)
        self.w_t = np.array([v & 0x3FFFF for v in par], dtype=np.int64)
        with open(os.path.join(mem_dir, "gnb_consts.vh")) as f:
            txt = f.read()
        self.k_n = self._const(txt, "K_N")
        self.k_t = self._const(txt, "K_T")

    @staticmethod
    def _const(txt, name):
        m = re.search(name + r"\s*=\s*(-?)64'sd(\d+)", txt)
        return -int(m.group(2)) if m.group(1) else int(m.group(2))

    @staticmethod
    def fwht(x):
        """2048-point Walsh-Hadamard transform (natural order), adds/subtracts only."""
        a = np.zeros(N, dtype=np.int64)
        a[:NG] = x
        h = 1
        while h < N:
            a = a.reshape(-1, 2, h)
            a = np.stack((a[:, 0] + a[:, 1], a[:, 0] - a[:, 1]), axis=1).reshape(-1)
            h <<= 1
        return a

    def predict(self, x):
        """x: 2000 int16 words. Returns (class, score_n, score_t) as Python ints."""
        c = self.fwht(np.asarray(x, dtype=np.int64))
        f = np.clip(c[self.idx] >> self.shift, -32768, 32767)
        dn = f - self.mu_n
        dt = f - self.mu_t
        sn = self.k_n + int((self.w_n * dn * dn).sum())
        st = self.k_t + int((self.w_t * dt * dt).sum())
        return (1 if st < sn else 0), sn, st


def report(pred, labels, split):
    """Confusion matrix on the held-out test split and accuracy on the train split."""
    pred = np.asarray(pred)
    te = split == 1
    tp = int(((pred == 1) & (labels == 1) & te).sum())
    tn = int(((pred == 0) & (labels == 0) & te).sum())
    fp = int(((pred == 1) & (labels == 0) & te).sum())
    fn = int(((pred == 0) & (labels == 1) & te).sum())
    tr_ok = int(((pred == labels) & ~te).sum())
    print("Held-out test : %d / %d correct  (TP %d  TN %d  FP %d  FN %d)"
          % (tp + tn, int(te.sum()), tp, tn, fp, fn))
    print("Train split   : %d / %d correct" % (tr_ok, int((~te).sum())))
    return dict(tp=tp, tn=tn, fp=fp, fn=fn, train_ok=tr_ok)
