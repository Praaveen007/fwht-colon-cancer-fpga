#!/usr/bin/env python3
"""
offline_check.py - run both PYNQ drivers on a PC, without a board.

A small fake `pynq` module stands in for the overlay: its register model follows
the two register maps and computes results with SwModel. This checks the driver
code paths (register offsets, polling, 64-bit sign handling, DMA call order) and
that SwModel reproduces expected.mem. It does NOT test the hardware; the RTL is
tested by the Verilog testbenches.

    python3 axi/pynq_common/offline_check.py
"""
import os
import sys
import types
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
MEM = os.path.join(ROOT, "mem")
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "axi", "ip1_axil_only", "pynq"))
sys.path.insert(0, os.path.join(ROOT, "axi", "ip2_axis_dma", "pynq"))

from colon_data import load_dataset, SwModel, report, NG  # noqa: E402

MODEL = SwModel(MEM)
COMPUTE_CYCLES = 11535


class FakeRegs:
    """Register model shared by both fake IPs."""

    def __init__(self, version, has_data_in):
        self.version, self.has_data_in = version, has_data_in
        self.clear()

    def clear(self):
        self.words, self.done, self.res, self.scnt, self.err = [], 0, (0, 0, 0), 0, 0

    def push(self, w):
        if len(self.words) == NG:
            self.words = []
        if not self.words:
            self.done = 0
        self.words.append(np.int16(np.uint16(w & 0xFFFF)))
        if len(self.words) == NG:
            self.res = MODEL.predict(np.array(self.words, dtype=np.int16))
            self.done, self.scnt = 1, self.scnt + 1

    def read(self, off):
        cls, sn, st = self.res
        u = lambda v: v & 0xFFFFFFFFFFFFFFFF
        return {0x04: self.done | 0x4 | self.err, 0x0C: cls,
                0x10: u(sn) & 0xFFFFFFFF, 0x14: u(sn) >> 32,
                0x18: u(st) & 0xFFFFFFFF, 0x1C: u(st) >> 32,
                0x20: len(self.words), 0x24: COMPUTE_CYCLES,
                0x28: COMPUTE_CYCLES + NG - 1, 0x2C: self.scnt,
                0x30: self.version, 0x34: NG}.get(off, 0)

    def write(self, off, val):
        if off == 0x00 and val & 1:
            self.clear()
        elif off == 0x04:
            self.done &= ~val & 1
            self.err &= ~val
        elif off == 0x08 and self.has_data_in:
            self.push(val)


class FakeArray:
    def __init__(self, regs):
        self.regs = regs

    def __setitem__(self, i, v):
        self.regs.write(4 * i, int(v))

    def __getitem__(self, i):
        return self.regs.read(4 * i)


class FakeIP:
    def __init__(self, regs):
        self.mmio = types.SimpleNamespace(read=regs.read, write=regs.write, array=FakeArray(regs))


class FakeBuf(np.ndarray):
    def flush(self):
        pass

    def freebuffer(self):
        pass


class FakeDMA:
    def __init__(self, regs):
        self.sendchannel = types.SimpleNamespace(transfer=self._transfer, wait=lambda: None)
        self.regs = regs

    def _transfer(self, buf):
        assert buf.dtype == np.uint32
        if len(buf) < NG:                    # short packet: ERR_SHORT, sample discarded
            self.regs.words, self.regs.err = [], 0x10
            return
        for w in buf[:NG]:
            self.regs.push(int(w))
        if len(buf) > NG:
            self.regs.err = 0x20


def fake_overlay(bitfile):
    if "axil" in bitfile:
        return types.SimpleNamespace(colon_ip=FakeIP(FakeRegs(0x434C0001, True)))
    regs = FakeRegs(0x434C0002, False)
    return types.SimpleNamespace(colon_ip=FakeIP(regs), axi_dma_0=FakeDMA(regs))


sys.modules["pynq"] = types.SimpleNamespace(
    Overlay=fake_overlay,
    allocate=lambda shape, dtype: np.zeros(shape, dtype=dtype).view(FakeBuf))

from colon_axil import ColonAxil  # noqa: E402
from colon_axis import ColonAxis  # noqa: E402


def main():
    samples, labels, split, expected = load_dataset(MEM)
    ok = True

    sw = [MODEL.predict(x) for x in samples]
    n = sum(a == b for a, b in zip(sw, expected))
    print("SwModel vs expected.mem          : %d / %d bit-exact" % (n, len(expected)))
    ok &= n == len(expected)
    report([r[0] for r in sw], labels, split)

    for name, hw in (("ColonAxil (IP 1) driver", ColonAxil("colon_axil.bit")),
                     ("ColonAxis (IP 2) driver", ColonAxis("colon_axis.bit"))):
        res = [hw.classify(x) for x in samples]
        n = sum(a == b for a, b in zip(res, expected))
        print("%s vs expected : %d / %d  latency regs %s"
              % (name, n, len(expected), hw.latency_cycles()))
        ok &= n == len(expected)

    print("RESULT:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
