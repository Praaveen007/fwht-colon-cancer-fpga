// -----------------------------------------------------------------------------
// tb_colon_classifier_sv.sv  -  SystemVerilog self-checking testbench
//
//  Same checks as the Verilog TB, written in SV style:
//    * logic / int / bit types, typedef struct for the golden record
//    * tasks with automatic storage: reset, drive_sample, wait_result, check
//    * immediate assertions on protocol rules
//    * a small scoreboard (confusion matrix) printed at the end
//  Run from mem/ (see sim/run_sim_sv.sh). Works with Icarus (-g2012),
//  Vivado xsim, Questa and VCS.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module tb_colon_classifier_sv;

  // ---------------- parameters
  localparam int NS    = 62;
  localparam int NG    = 2000;
  localparam int CLK_P = 8;          // 125 MHz

  // ---------------- clock / reset
  logic clk = 1'b0;
  logic rst;
  always #(CLK_P/2) clk = ~clk;

  // ---------------- DUT interface
  logic               s_tvalid;
  logic signed [15:0] s_tdata;
  logic               s_tready;
  logic               res_valid, res_class, busy;
  logic signed [63:0] res_score_n, res_score_t;

  colon_classifier_top dut (
    .clk(clk), .rst(rst),
    .s_tvalid(s_tvalid), .s_tdata(s_tdata), .s_tready(s_tready),
    .res_valid(res_valid), .res_class(res_class),
    .res_score_n(res_score_n), .res_score_t(res_score_t), .busy(busy));

  // ---------------- golden data
  typedef struct packed {
    logic               cls;
    logic signed [63:0] sn;
    logic signed [63:0] st;
  } golden_t;

  logic [15:0]  samples  [NS*NG];
  logic         labels   [NS];
  logic         split    [NS];
  logic [131:0] exp_raw  [NS];
  golden_t      golden   [NS];

  // ---------------- scoreboard
  int mism = 0;
  int tp = 0, tn = 0, fp = 0, fn = 0;     // held-out test split
  int tr_n = 0, tr_ok = 0;                // train split
  int lat_cycles;

  // ---------------- tasks
  task automatic do_reset();
    rst      = 1'b1;
    s_tvalid = 1'b0;
    s_tdata  = '0;
    repeat (5) @(posedge clk);
    rst = 1'b0;
    @(negedge clk);
  endtask

  // Stream one sample; drive and sample on negedge so it is race-free.
  task automatic drive_sample(input int s);
    int g = 0;
    while (g < NG) begin
      s_tvalid = 1'b1;
      s_tdata  = samples[s*NG + g];
      if (s_tready) g++;                  // accepted on the next posedge
      @(negedge clk);
    end
    s_tvalid = 1'b0;
  endtask

  task automatic wait_result(output int cycles);
    cycles = 0;
    while (!res_valid) begin
      @(negedge clk);
      cycles++;
      if (cycles > 50_000) $fatal(1, "Timeout waiting for res_valid");
    end
  endtask

  task automatic check(input int s);
    golden_t g;
    bit      ok;
    g  = golden[s];
    ok = (res_class === g.cls) && (res_score_n === g.sn) && (res_score_t === g.st);
    if (!ok) begin
      mism++;
      $error("sample %0d: hw (%0d, %0d, %0d) != golden (%0d, %0d, %0d)", s,
             res_class, res_score_n, res_score_t, g.cls, g.sn, g.st);
    end
    if (split[s]) begin
      case ({res_class, labels[s]})
        2'b11: tp++;
        2'b00: tn++;
        2'b10: fp++;
        2'b01: fn++;
      endcase
    end else begin
      tr_n++;
      if (res_class == labels[s]) tr_ok++;
    end
    $display("sample %2d  %s  label %-6s pred %-6s %s", s,
             split[s] ? "TEST " : "train",
             labels[s] ? "TUMOR" : "NORMAL", res_class ? "TUMOR" : "NORMAL",
             (res_class == labels[s]) ? "ok" : "WRONG");
  endtask

  // ---------------- protocol assertions (immediate, checked every clock)
  always @(posedge clk) if (!rst) begin
    assert (!(res_valid && s_tready && s_tvalid))
      else $error("new data accepted in the same cycle a result is reported");
    assert (!$isunknown(res_class) || !res_valid)
      else $error("res_class is X while res_valid is high");
  end

  // ---------------- main sequence
  initial begin
    int cyc;
    int t0;

    $readmemh("samples.mem",  samples);
    $readmemh("labels.mem",   labels);
    $readmemh("split.mem",    split);
    $readmemh("expected.mem", exp_raw);
    foreach (exp_raw[i]) begin
      golden[i] = exp_raw[i][128:0];   // packed struct = {cls, sn, st}
    end

    do_reset();

    for (int s = 0; s < NS; s++) begin
      t0 = $time;
      drive_sample(s);
      wait_result(cyc);
      lat_cycles = ($time - t0) / CLK_P;
      check(s);
      @(negedge clk);
    end

    $display("--------------------------------------------------------------");
    $display("Bit-exact vs golden : %0d / %0d", NS - mism, NS);
    $display("TEST  accuracy      : %0d / %0d  (TP %0d TN %0d FP %0d FN %0d)",
             tp + tn, tp + tn + fp + fn, tp, tn, fp, fn);
    $display("TRAIN accuracy      : %0d / %0d", tr_ok, tr_n);
    $display("Latency             : %0d cycles = %0d ns @ 125 MHz",
             lat_cycles, lat_cycles * CLK_P);
    if (mism == 0) $display("RESULT: PASS");
    else           $display("RESULT: FAIL");
    $finish;
  end

endmodule
