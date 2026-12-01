# FWHT + Gaussian Naive Bayes Colon-Cancer Classifier on FPGA (Verilog RTL)

Hardware inference for colon-cancer detection from microarray gene expression
(Alon et al. 1999 dataset: 62 samples, 2000 genes, 40 tumor / 22 normal).
Training stays in Python; the FPGA runs **FWHT feature extraction + GNB classification**
in pure Verilog, with no HLS and no vendor IP.

```
 log2(expr) Q8.8 ──► FWHT engine ──► feature_select ──► gnb_classifier ──► class + scores
  2000 x int16       2048-pt, 11 stages   200 coeffs,       2 classes in parallel
  (AXI-Stream-like)  adders only          shift + sat16     5-stage DSP pipeline
```

## Verified results (Icarus Verilog, `sim/sim_log.txt`)

| Check | Result |
|---|---|
| RTL vs Python golden model | **62 / 62 bit-exact** (class and both 64-bit scores) |
| Held-out test accuracy (19 samples) | **17 / 19 = 89.5 %** (TP 11, TN 6, FP 1, FN 1) |
| 5-fold CV, full fixed-point pipeline | 87.1 % (fixed point = float, no accuracy loss) |
| Latency per sample | 13,534 cycles = **108 µs @ 125 MHz** |
| Resources (Yosys `synth_xilinx` estimate) | ~890 LUT, ~710 FF, 10 DSP48E1, 6 RAMB18 |

Feature selection and the GNB fit use **only the training split**, and selection is
redone inside every CV fold, so there is no train/test leakage. The resource numbers
are a Yosys estimate; run Vivado for the real utilization and timing.

## AXI versions for the Zynq PS (PYNQ overlay)

`axi/` holds two custom AXI IPs built around this core: an AXI4-Lite-only
wrapper and an AXI4-Stream + DMA wrapper with AXI4-Lite result registers, each
with its own testbench, Vivado block-design script and PYNQ notebook. See
[`axi/README.md`](axi/README.md).

## Folder layout

```
data/alon_colon.csv          dataset (label, g1..g2000)
python/golden_model.py       quantization, integer FWHT, training, .mem export, bit-exact predictions
rtl/tdp_ram.v                true dual-port BRAM (Vivado inference template)
rtl/fwht_engine.v            load -> zero-pad -> 11 in-place butterfly stages (ping-pong banks)
rtl/feature_select.v         index/shift ROM -> coefficient read -> >>> shift -> saturate int16
rtl/gnb_classifier.v         score_c = K_c + sum w_ci (f_i - mu_ci)^2 , argmin
rtl/colon_classifier_top.v   core top: valid/ready input stream, result pulse
tb/tb_colon_classifier.v     self-checking testbench (all 62 samples)
tb/tb_pynqz2_demo.v          board-top testbench (button presses -> LEDs)
tb/tb_colon_classifier_sv.sv  SystemVerilog version of the testbench (struct, tasks, assertions, scoreboard)
board/pynqz2_demo_top.v      stand-alone PYNQ-Z2 demo (samples in BRAM, BTN/LED UI)
board/btn_pulse.v            debouncer
board/pynqz2.xdc             PYNQ-Z2 pins (125 MHz H16, BTN0/1, LED0-3, RGB LD4/LD5)
board/build_vivado.tcl       one-command synth -> impl -> bitstream
mem/                         generated ROM contents + gnb_consts.vh + expected outputs
sim/run_sim.sh               regenerate + compile + simulate
sim/run_sim_sv.sh            run the SystemVerilog testbench
```

## How it works

1. **Host preprocessing.** `x_q = round(log2(expression) * 256)` gives int16 in Q8.8 format.
   The log is kept off-chip; it is standard microarray normalization.
2. **FWHT engine.** The 2000 words are written to bank 0 and zero-padded to 2048. Each of the
   11 stages reads a pair (i, j = i + 2^s) from one bank and writes (u+v, u−v) to the other
   bank one cycle later, at one butterfly per clock. The index *i* is *k* with a 0 inserted
   at bit *s*. Coefficients are 27 bits wide (16 + 11), so the transform is exact with no
   overflow and no scaling.
3. **Feature select.** For n = 0..199, the ROM word `{shift, index}` gives
   `f = sat16(coeff[index] >>> shift)`. The per-feature shift keeps every feature at about
   13 bits on the training data.
4. **GNB.** Each class needs one subtract, one square (17×17) and one weight multiply
   (34×18) per feature, then a 64-bit accumulate. The final step adds the constant
   `K_c = Σ½ln(2πσ²) − ln P(c)`, scaled by 2^34. The output is
   `class = score_T < score_N`, where 1 = tumor.

## Run it

```bash
pip install numpy                 # + iverilog (apt install iverilog)
./sim/run_sim.sh                  # golden model -> RTL sim -> PASS/FAIL + accuracy
```
On the PYNQ-Z2:
```bash
vivado -mode batch -source board/build_vivado.tcl
```
Program `build/colon_fwht.runs/impl_1/pynqz2_demo_top.bit`. Each press of **BTN0**
classifies the next sample. The outputs are:
- LED0: prediction
- LED1: true label
- LED2: correct
- LED3: test-split sample
- LD4: green if correct, red if wrong
- LD5: blue while computing

**BTN1** resets.

## Using your own paper's setup

- **Your 200 features.** Replace the Fisher-score selection in `train()` with your index
  list. Everything downstream regenerates automatically.
- **Different classifier.**
  - *SDC (linear/softmax):* change the S2–S3 stages to a single `w*f` MAC.
  - *GMM:* run this datapath once per component and take the min score as a max-approximation.
  - *SVM-RBF:* compute ‖f−sv‖² with the same subtract/square datapath, then apply an exp() LUT
    and a weighted sum over the support vectors.
- **Wavelet (DWT) version.** Replace `fwht_engine` with a lifting-scheme DWT. A Haar level
  is just `d = odd − even; s = even + (d >>> 1)`. The rest of the pipeline stays the same.
- **PS ↔ PL with PYNQ.** The core's `s_tvalid/s_tdata/s_tready` is already AXI-Stream
  shaped. Wrap it with an AXI-Lite result register and drive it from an AXI DMA so Python
  on the board can send any sample and read back the scores.

## Notes

- I could not run Vivado here, so timing at 125 MHz is not verified. All multipliers and
  adders are registered, so it should close easily. Check `build/timing.rpt`.
- The board top keeps all 62 samples in BRAM (about 55 RAMB36 out of 140 on the xc7z020).
- Accuracy here is on the public Alon split with a simple GNB. Your published results
  use your own pipeline and classifiers, so the numbers will differ.

## Data

`data/alon_colon.csv` is the public Alon et al. (1999) colon dataset (2000 genes, 62 samples:
40 tumour, 22 normal), exported from the `datamicroarray` collection
(https://github.com/ramey/datamicroarray). `mem/` holds the ROM and golden files written by
`python/golden_model.py`, so the testbenches and Vivado scripts run without regenerating them.

## Author

Praaveen Hari G S — B.E. Electronics and Communication Engineering,
Bannari Amman Institute of Technology.
