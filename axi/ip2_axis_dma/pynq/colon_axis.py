"""
colon_axis.py - PYNQ driver for IP 2 (AXI4-Stream + DMA, AXI4-Lite result).

One sample = one DMA transfer of 2000 words (32-bit each, gene word in the low
16 bits). The DMA drives TLAST on the last word. The result is read from the
AXI4-Lite registers.

    from colon_axis import ColonAxis
    hw = ColonAxis("colon_axis.bit")
    cls, score_n, score_t = hw.classify(sample)      # sample: 2000 int16 words
"""
import time
import numpy as np
from pynq import Overlay, allocate

# register offsets (bytes)
CTRL, STATUS, RESULT = 0x00, 0x04, 0x0C
SCORE_N_LO, SCORE_N_HI, SCORE_T_LO, SCORE_T_HI = 0x10, 0x14, 0x18, 0x1C
WORD_CNT, LAT_COMPUTE, LAT_TOTAL, SAMPLE_CNT, VERSION, NGENES = 0x20, 0x24, 0x28, 0x2C, 0x30, 0x34

ST_DONE, ST_BUSY, ST_READY = 0x1, 0x2, 0x4
ST_ERR_SHORT, ST_ERR_LONG, ST_DRAINING = 0x10, 0x20, 0x40
EXPECTED_VERSION = 0x434C0002


def _s64(lo, hi):
    v = (int(hi) << 32) | int(lo)
    return v - (1 << 64) if v >> 63 else v


class ColonAxis:
    def __init__(self, bitfile="colon_axis.bit", ip_name="colon_ip", dma_name="axi_dma_0"):
        self.ol = Overlay(bitfile)
        self.ip = getattr(self.ol, ip_name)
        self.dma = getattr(self.ol, dma_name)
        self.mmio = self.ip.mmio
        ver = self.read(VERSION)
        if ver != EXPECTED_VERSION:
            raise RuntimeError("unexpected VERSION 0x%08X (wrong bitstream or .hwh?)" % ver)
        self.ng = self.read(NGENES)
        self.buf = allocate(shape=(self.ng,), dtype=np.uint32)   # DMA-visible buffer
        self.reset()

    # ---- register access
    def read(self, off):
        return int(self.mmio.read(off))

    def write(self, off, val):
        self.mmio.write(off, int(val))

    def reset(self):
        self.write(CTRL, 0x1)

    # ---- one inference
    def send(self, sample):
        """Copy the sample into the DMA buffer and stream it to the IP."""
        words = np.asarray(sample, dtype=np.int16).view(np.uint16)
        if len(words) != self.ng:
            raise ValueError("sample must have %d words" % self.ng)
        self.buf[:] = words                      # zero-extended to 32 bits
        self.buf.flush()
        self.dma.sendchannel.transfer(self.buf)
        self.dma.sendchannel.wait()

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
        self.send(sample)
        self.wait_done()
        st = self.read(STATUS)
        if st & (ST_ERR_SHORT | ST_ERR_LONG):
            raise RuntimeError("framing error, STATUS = 0x%X" % st)
        return self.result()

    # ---- hardware cycle counters
    def latency_cycles(self):
        """(compute, total) clock cycles of the last inference."""
        return self.read(LAT_COMPUTE), self.read(LAT_TOTAL)

    def close(self):
        self.buf.freebuffer()
