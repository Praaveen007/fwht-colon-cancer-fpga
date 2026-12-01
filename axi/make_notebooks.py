#!/usr/bin/env python3
"""Writes the two PYNQ notebooks (plain nbformat-4 JSON, no outputs)."""
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))


def nb(cells):
    out = []
    for kind, src in cells:
        lines = src.strip("\n").split("\n")
        src_list = [ln + "\n" for ln in lines[:-1]] + [lines[-1]]
        if kind == "md":
            out.append({"cell_type": "markdown", "metadata": {}, "source": src_list})
        else:
            out.append({"cell_type": "code", "execution_count": None, "metadata": {},
                        "outputs": [], "source": src_list})
    return {"cells": out, "nbformat": 4, "nbformat_minor": 4,
            "metadata": {"kernelspec": {"display_name": "Python 3", "language": "python",
                                        "name": "python3"},
                         "language_info": {"name": "python"}}}


COMMON_CHECK = r'''
hw_res, wall, lat = [], [], []
for x in samples:
    t0 = time.perf_counter()
    r = hw.classify(x)
    wall.append(time.perf_counter() - t0)
    hw_res.append(r)
    lat.append(hw.latency_cycles())

match = sum(a == b for a, b in zip(hw_res, expected))
print("Board vs golden model : %d / %d bit-exact (class and both scores)" % (match, len(expected)))
stats = report([r[0] for r in hw_res], labels, split)
'''

SW_BASELINE = r'''
sw = SwModel("mem")
sw_res, sw_wall = [], []
for x in samples:
    t0 = time.perf_counter()
    r = sw.predict(x)
    sw_wall.append(time.perf_counter() - t0)
    sw_res.append(r)
print("Software model vs golden model : %d / %d bit-exact"
      % (sum(a == b for a, b in zip(sw_res, expected)), len(expected)))
'''

TIMING = r'''
FCLK_MHZ = 100.0
lat = np.array(lat)
wall_ms = 1e3 * np.array(wall)
sw_ms = 1e3 * np.array(sw_wall)
print("Hardware compute latency (cycle counter) : %d cycles = %.1f us"
      % (lat[:, 0].mean(), lat[:, 0].mean() / FCLK_MHZ))
print("Hardware load + compute  (cycle counter) : %.0f cycles = %.1f us"
      % (lat[:, 1].mean(), lat[:, 1].mean() / FCLK_MHZ))
print("Wall clock per sample, Python + FPGA     : mean %.3f ms, std %.3f, min %.3f, max %.3f"
      % (wall_ms.mean(), wall_ms.std(), wall_ms.min(), wall_ms.max()))
print("Wall clock per sample, NumPy on the ARM  : mean %.3f ms, std %.3f, min %.3f, max %.3f"
      % (sw_ms.mean(), sw_ms.std(), sw_ms.min(), sw_ms.max()))
print("Ratio (ARM software / Python + FPGA)     : %.2f" % (sw_ms.mean() / wall_ms.mean()))
'''

IP1 = [
    ("md", """
# Colon cancer classifier on PYNQ-Z2: IP 1 (AXI4-Lite only)

FWHT feature extraction and Gaussian Naive Bayes classification run in the PL.
Each of the 2000 gene words is written to the `DATA_IN` register; the class and
both scores are read back from result registers.

Files needed next to this notebook: `colon_axil.bit`, `colon_axil.hwh`,
`colon_axil.py`, `colon_data.py` and the `mem/` folder.
"""),
    ("code", """
import time
import numpy as np
from colon_axil import ColonAxil, STATUS, VERSION, NGENES
from colon_data import load_dataset, SwModel, report

hw = ColonAxil("colon_axil.bit")
print("VERSION 0x%08X, genes per sample %d, STATUS 0x%X"
      % (hw.read(VERSION), hw.read(NGENES), hw.read(STATUS)))
"""),
    ("code", """
samples, labels, split, expected = load_dataset("mem")
print(samples.shape, "tumor:", int(labels.sum()), "normal:", int((labels == 0).sum()),
      "held-out test:", int(split.sum()))
"""),
    ("md", "## One sample"),
    ("code", """
cls, sn, st = hw.classify(samples[0])
print("class:", "TUMOR" if cls else "NORMAL", " score_n:", sn, " score_t:", st)
print("golden:", expected[0], " label:", int(labels[0]))
print("latency (compute, total) cycles:", hw.latency_cycles())
"""),
    ("md", "## All 62 samples: bit-exact check and accuracy"),
    ("code", COMMON_CHECK),
    ("md", "## Software baseline on the ARM core (same integer arithmetic)"),
    ("code", SW_BASELINE),
    ("md", """
## Timing

`LAT_COMPUTE` counts clock cycles inside the PL, so it is exact. In this IP the
load phase is limited by 2000 register writes from Python, which is why the
wall-clock time is much larger than the compute latency. IP 2 removes this.
"""),
    ("code", TIMING),
]

IP2 = [
    ("md", """
# Colon cancer classifier on PYNQ-Z2: IP 2 (AXI4-Stream + DMA)

One sample is one DMA transfer of 2000 words into the classifier's AXI4-Stream
input. The class and both scores are read from AXI4-Lite registers.

Files needed next to this notebook: `colon_axis.bit`, `colon_axis.hwh`,
`colon_axis.py`, `colon_data.py` and the `mem/` folder.
"""),
    ("code", """
import time
import numpy as np
from colon_axis import ColonAxis, STATUS, VERSION, NGENES
from colon_data import load_dataset, SwModel, report

hw = ColonAxis("colon_axis.bit")
print("VERSION 0x%08X, genes per sample %d, STATUS 0x%X"
      % (hw.read(VERSION), hw.read(NGENES), hw.read(STATUS)))
"""),
    ("code", """
samples, labels, split, expected = load_dataset("mem")
print(samples.shape, "tumor:", int(labels.sum()), "normal:", int((labels == 0).sum()),
      "held-out test:", int(split.sum()))
"""),
    ("md", "## One sample"),
    ("code", """
cls, sn, st = hw.classify(samples[0])
print("class:", "TUMOR" if cls else "NORMAL", " score_n:", sn, " score_t:", st)
print("golden:", expected[0], " label:", int(labels[0]))
print("latency (compute, total) cycles:", hw.latency_cycles())
"""),
    ("md", "## All 62 samples: bit-exact check and accuracy"),
    ("code", COMMON_CHECK),
    ("md", "## Software baseline on the ARM core (same integer arithmetic)"),
    ("code", SW_BASELINE),
    ("md", """
## Timing

`LAT_TOTAL` counts clock cycles from the first stream word to the result, so it
is the true hardware latency of one inference (load + FWHT + classify). The
wall-clock figure also includes the Python and DMA driver overhead.
"""),
    ("code", TIMING),
    ("md", "## Framing check: a short packet must be rejected"),
    ("code", """
from colon_axis import ST_ERR_SHORT, SAMPLE_CNT
from pynq import allocate

before = hw.read(SAMPLE_CNT)
short = allocate(shape=(700,), dtype=np.uint32)
short[:] = samples[5][:700].view(np.uint16)
short.flush()
hw.dma.sendchannel.transfer(short)
hw.dma.sendchannel.wait()
st = hw.read(STATUS)
print("STATUS 0x%X  ERR_SHORT:" % st, bool(st & ST_ERR_SHORT),
      " results produced:", hw.read(SAMPLE_CNT) - before)
hw.write(STATUS, ST_ERR_SHORT)        # clear the flag
short.freebuffer()
print("next good sample:", hw.classify(samples[9]) == expected[9])
"""),
]

for path, cells in (("ip1_axil_only/pynq/colon_axil_demo.ipynb", IP1),
                    ("ip2_axis_dma/pynq/colon_axis_demo.ipynb", IP2)):
    with open(os.path.join(HERE, path), "w") as f:
        json.dump(nb(cells), f, indent=1)
    print("wrote", path)
