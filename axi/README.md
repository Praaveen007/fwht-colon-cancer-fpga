# AXI wrappers for the FWHT + GNB colon-cancer classifier (PYNQ-Z2)

Two separate custom IPs around the same classifier core (`rtl/colon_classifier_top.v`).
The core is unchanged; each wrapper only translates AXI signals to the core's
valid/ready input and result outputs. Both AXI4-Lite slaves are written by hand
in plain Verilog, with no vendor IP inside.

| | IP 1: `colon_axil_ip` | IP 2: `colon_axis_ip` |
|---|---|---|
| Folder | `ip1_axil_only/` | `ip2_axis_dma/` |
| Sample input | 2000 writes to the `DATA_IN` register | one AXI4-Stream packet (2000 words, TLAST) from an AXI DMA |
| Result | AXI4-Lite registers | AXI4-Lite registers |
| Block design | PS -> AXI interconnect -> IP | PS -> AXI interconnect -> DMA + IP, DMA -> PS HP0, DMA stream -> IP |
| Use it for | learning AXI4-Lite, first bring-up | latency and throughput numbers |

## Verified in simulation (Icarus Verilog, `sim/run_axi_sims.sh`)

| Check | IP 1 | IP 2 |
|---|---|---|
| Result registers vs Python golden model | 62 / 62 bit-exact | 62 / 62 bit-exact |
| Held-out test accuracy (19 samples) | 17 / 19 | 17 / 19 |
| Compute latency (last word -> result) | 11,535 cycles | 11,535 cycles |
| Load + compute, hardware only | limited by the bus master | 13,534 cycles (135.3 us at 100 MHz) |
| Self-checks | 408, 0 failed | 416, 0 failed |
| AXI4-Lite protocol monitor violations | 0 | 0 |
| Resources, wrapper + core (Yosys estimate) | ~1070 LUT, ~1110 FF, 10 DSP48E1, 6 RAMB18 | ~1070 LUT, ~1090 FF, 10 DSP48E1, 6 RAMB18 |

Logs: `sim/sim_log_ip1_axil.txt`, `sim/sim_log_ip2_axis.txt`.

**Not verified yet:** the Vivado build scripts, timing closure at 100 MHz, and
anything on the board. Vivado was not available where this was written, so the
Tcl scripts and notebooks are untested. Check `timing.rpt` (WNS >= 0) after the
build, and replace the Yosys estimate with Vivado's `utilization.rpt`.

## Register map

32-bit registers; offsets in bytes. Shared by both IPs unless marked.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| 0x00 | CTRL | W / RW | [0] SOFT_RESET (write 1, self-clearing), [1] IRQ_EN, [2] FRAME_CLR (IP 2 only, with SOFT_RESET) |
| 0x04 | STATUS | R, W1C | [0] DONE, [1] BUSY, [2] IN_READY; IP 1: [3] ERR_OVERRUN; IP 2: [4] ERR_SHORT, [5] ERR_LONG, [6] DRAINING |
| 0x08 | DATA_IN | W | IP 1 only: [15:0] one gene word, log2(expression) in Q8.8 |
| 0x0C | RESULT | R | [0] class: 1 = tumor, 0 = normal |
| 0x10 / 0x14 | SCORE_N_LO / HI | R | normal-class score, signed 64-bit |
| 0x18 / 0x1C | SCORE_T_LO / HI | R | tumor-class score, signed 64-bit |
| 0x20 | WORD_CNT | R | words accepted for the current sample |
| 0x24 | LAT_COMPUTE | R | clock cycles, last word accepted -> result |
| 0x28 | LAT_TOTAL | R | clock cycles, first word accepted -> result |
| 0x2C | SAMPLE_CNT | R | results since reset |
| 0x30 | VERSION | R | 0x434C0001 (IP 1), 0x434C0002 (IP 2) |
| 0x34 | NGENES | R | 2000 |

DONE is set by a new result. It is cleared by writing 1 to it, by SOFT_RESET,
or automatically when the first word of the next sample is accepted. The lower
score wins: class = 1 when SCORE_T < SCORE_N.

### IP 1 behaviour
- The write response for `DATA_IN` is returned only after the core has taken the
  word, so software cannot outrun the hardware and needs no per-word status check.
- A `DATA_IN` write while the core is computing waits until the core is free and
  becomes word 1 of the next sample.
- If a word is not taken within 2^16 cycles it is dropped and ERR_OVERRUN is
  set; the bus never hangs.

### IP 2 behaviour
- A packet must be exactly 2000 words with TLAST on the last word. Only
  `TDATA[15:0]` is used.
- Short packet (TLAST early): ERR_SHORT, the partial sample is discarded, no result.
- Long packet (no TLAST on word 2000): ERR_LONG, the first 2000 words are
  classified and the rest are discarded up to TLAST.
- While the core computes, `s_axis_tready` is low, so packets can be queued back to back.
- SOFT_RESET in the middle of a packet discards the rest of that packet. If the
  stream source was reset too (no TLAST will ever come), write CTRL = 0x5.

## Folder layout

```
axi/
  ip1_axil_only/
    rtl/colon_axil_ip.v          wrapper (AXI4-Lite slave + core)
    tb/tb_colon_axil_ip.v        AXI4-Lite master BFM, tests T1-T7
    vivado/build_ip1.tcl         block design -> bitstream + .hwh
    pynq/                        driver, notebook, colon_data.py, mem/
  ip2_axis_dma/
    rtl/colon_axis_ip.v          wrapper (AXI4-Stream slave + AXI4-Lite slave + core)
    tb/tb_colon_axis_ip.v        stream master + AXI4-Lite BFM, tests S1-S8
    vivado/build_ip2.tcl         block design with AXI DMA -> bitstream + .hwh
    pynq/                        driver, notebook, colon_data.py, mem/
  pynq_common/
    colon_data.py                data loaders + bit-exact software model (NumPy)
    offline_check.py             runs both drivers on a PC with a fake overlay
  sync_pynq_files.sh             copies colon_data.py and mem/ into both pynq/ folders
  make_notebooks.py              regenerates the two notebooks
```

## 1. Simulate

```
./sim/run_sim.sh          # core only (regenerates mem/)
./sim/run_axi_sims.sh     # both AXI IPs, about one minute
```

The same testbenches run in Vivado XSim: each build script adds its testbench
and the `.mem` files to the `sim_1` fileset.

## 2. Build in Vivado

```
vivado -mode batch -source axi/ip1_axil_only/vivado/build_ip1.tcl
vivado -mode batch -source axi/ip2_axis_dma/vivado/build_ip2.tcl
```

Each script adds the wrapper to a block design as an RTL module reference
(Vivado infers `s_axi` and `s_axis` from the port names), runs implementation,
and copies `colon_axil.bit/.hwh` or `colon_axis.bit/.hwh` plus the utilization,
timing and power reports into that IP's `pynq/` folder.

To turn a wrapper into a reusable packaged IP instead, use *Tools -> Create and
Package New IP -> Package a specified directory* on the `rtl/` files, and add
`feat_rom.mem`, `param_rom.mem` and `gnb_consts.vh` to the IP's file groups.

If synthesis reports that `feat_rom.mem` or `param_rom.mem` cannot be read, set
the `FEAT_FILE` and `PARAM_FILE` parameters of `colon_ip` to absolute paths (the
scripts try this already).

## 3. Run on the PYNQ-Z2

1. Copy one IP's whole `pynq/` folder to the board (Jupyter upload or `scp`).
2. Open `colon_axil_demo.ipynb` or `colon_axis_demo.ipynb` and run all cells.
3. The notebook checks all 62 samples against the golden model, prints the
   confusion matrix, reads the hardware cycle counters, and times the same
   integer pipeline in NumPy on the ARM core for comparison.

Without a board, `python3 axi/pynq_common/offline_check.py` runs both drivers
against a fake overlay. That checks the driver code only, not the hardware.

## After retraining

`python/golden_model.py` rewrites `mem/`. Then run `axi/sync_pynq_files.sh`,
re-run the simulations, and rebuild the bitstreams (the ROM contents are part
of the bitstream).
