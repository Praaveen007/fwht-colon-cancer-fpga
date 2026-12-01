"""
colon_axil.py - PYNQ driver for IP 1 (AXI4-Lite only).

Every gene word is written to the DATA_IN register, then STATUS.DONE is polled
and the result registers are read. Simple, but loading 2000 words one register
write at a time is slow; IP 2 (AXI4-Stream + DMA) removes that bottleneck.

    from colon_axil import ColonAxil
    hw = ColonAxil("colon_axil.bit")
    cls, score_n, score_t = hw.classify(sample)      # sample: 2000 int16 words
"""
import time
import numpy as np
from pynq import Overlay

# register offsets (bytes)
CTRL, STATUS, DATA_IN, RESULT = 0x00, 0x04, 0x08, 0x0C
SCORE_N_LO, SCORE_N_HI, SCORE_T_LO, SCORE_T_HI = 0x10, 0x14, 0x18, 0x1C
WORD_CNT, LAT_COMPUTE, LAT_TOTAL, SAMPLE_CNT, VERSION, NGENES = 0x20, 0x24, 0x28, 0x2C, 0x30, 0x34

ST_DONE, ST_BUSY, ST_READY, ST_OVERRUN = 0x1, 0x2, 0x4, 0x8
EXPECTED_VERSION = 0x434C0001


def _s64(lo, hi):
    v = (int(hi) << 32) | int(lo)
    return v - (1 << 64) if v >> 63 else v


class ColonAxil:
    def __init__(self, bitfile="colon_axil.bit", ip_name="colon_ip"):
        self.ol = Overlay(bitfile)
        self.ip = getattr(self.ol, ip_name)
        self.mmio = self.ip.mmio
        self.reg = getattr(self.mmio, "array", None)     # fast uint32 view, if available
        ver = self.read(VERSION)
        if ver != EXPECTED_VERSION:
            raise RuntimeError("unexpected VERSION 0x%08X (wrong bitstream or .hwh?)" % ver)
        self.ng = self.read(NGENES)
        self.reset()

    # ---- register access
    def read(self, off):
        return int(self.mmio.read(off))

    def write(self, off, val):
        self.mmio.write(off, int(val))

    def reset(self):
        self.write(CTRL, 0x1)

    # ---- one inference
    def load(self, sample):
        """Write the gene words one by one (the hardware holds each write until
        the core has taken the word, so no status check is needed per word)."""
        words = np.asarray(sample, dtype=np.int16).view(np.uint16).astype(np.uint32)
        if len(words) != self.ng:
            raise ValueError("sample must have %d words" % self.ng)
        if self.reg is not None:
            reg, i = self.reg, DATA_IN // 4
            for w in words:
                reg[i] = w
        else:
            for w in words:
                self.mmio.write(DATA_IN, int(w))

    def wait_done(self, timeout=1.0):
        t_end = time.time() + timeout
        while not (self.read(STATUS) & ST_DONE):
            if time.time() > t_end:
                raise TimeoutError("STATUS.DONE not set (STATUS = 0x%X, WORD_CNT = %d)"
                                   % (self.read(STATUS), self.read(WORD_CNT)))

    def result(self):
        cls = self.read(RESULT) & 1
        sn = _s64(self.read(SCORE_N_LO), self.read(SCORE_N_HI))
        st = _s64(self.read(SCORE_T_LO), self.read(SCORE_T_HI))
        return cls, sn, st

    def classify(self, sample):
        self.load(sample)
        self.wait_done()
        if self.read(STATUS) & ST_OVERRUN:
            raise RuntimeError("ERR_OVERRUN: a word was dropped")
        return self.result()

    # ---- hardware cycle counters
    def latency_cycles(self):
        """(compute, total) clock cycles of the last inference."""
        return self.read(LAT_COMPUTE), self.read(LAT_TOTAL)
