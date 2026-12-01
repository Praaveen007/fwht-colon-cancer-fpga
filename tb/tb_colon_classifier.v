// -----------------------------------------------------------------------------
// tb_colon_classifier.v  -  Self-checking testbench
//
//  Streams all 62 samples through colon_classifier_top and checks, per sample,
//  that class AND both 64-bit scores match the Python golden model bit-exactly.
//  Reports accuracy vs. true labels on the held-out test split and train split,
//  plus cycles per inference. Run from the mem/ directory (see sim/run_sim.sh).
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module tb_colon_classifier;
    localparam NS    = 62;
    localparam NG    = 2000;
    localparam CLK_P = 8;            // 125 MHz (PYNQ-Z2 PL clock)

    reg clk = 1'b0;
    reg rst = 1'b1;
    always #(CLK_P/2) clk = ~clk;

    reg                s_tvalid;
    reg  signed [15:0] s_tdata;
    wire               s_tready;
    wire               res_valid, res_class, busy;
    wire signed [63:0] res_score_n, res_score_t;

    colon_classifier_top dut (
        .clk(clk), .rst(rst),
        .s_tvalid(s_tvalid), .s_tdata(s_tdata), .s_tready(s_tready),
        .res_valid(res_valid), .res_class(res_class),
        .res_score_n(res_score_n), .res_score_t(res_score_t), .busy(busy));

    reg [15:0]  samples  [0:NS*NG-1];
    reg [0:0]   labels   [0:NS-1];
    reg [0:0]   split    [0:NS-1];
    reg [131:0] expected [0:NS-1];   // {class[3:0], score_n[63:0], score_t[63:0]}

    integer s, g, t0, t1;
    integer mism, te_n, te_ok, tr_n, tr_ok;
    integer tp, tn, fp, fn;
    reg     exp_class;
    reg signed [63:0] exp_sn, exp_st;

    initial begin
        $readmemh("samples.mem",  samples);
        $readmemh("labels.mem",   labels);
        $readmemh("split.mem",    split);
        $readmemh("expected.mem", expected);

        s_tvalid = 1'b0; s_tdata = 0;
        mism = 0; te_n = 0; te_ok = 0; tr_n = 0; tr_ok = 0;
        tp = 0; tn = 0; fp = 0; fn = 0;

        repeat (5) @(posedge clk);
        rst <= 1'b0;
        @(posedge clk);

        for (s = 0; s < NS; s = s + 1) begin
            // ---- stream one sample (drive/sample on negedge -> race-free, honours s_tready)
            g = 0;
            @(negedge clk);
            t0 = $time;
            while (g < NG) begin
                s_tvalid = 1'b1;
                s_tdata  = samples[s*NG + g];
                if (s_tready) g = g + 1;      // accepted at the next posedge
                @(negedge clk);
            end
            s_tvalid = 1'b0;

            // ---- wait for result
            while (!res_valid) @(negedge clk);
            t1 = $time;

            exp_class = expected[s][128];
            exp_sn    = expected[s][127:64];
            exp_st    = expected[s][63:0];

            if (res_class !== exp_class || res_score_n !== exp_sn || res_score_t !== exp_st) begin
                mism = mism + 1;
                $display("MISMATCH sample %0d: hw class %0d sn %0d st %0d | golden class %0d sn %0d st %0d",
                         s, res_class, res_score_n, res_score_t, exp_class, exp_sn, exp_st);
            end

            if (split[s]) begin
                te_n = te_n + 1;
                if (res_class == labels[s]) te_ok = te_ok + 1;
                if (res_class == 1 && labels[s] == 1) tp = tp + 1;
                if (res_class == 0 && labels[s] == 0) tn = tn + 1;
                if (res_class == 1 && labels[s] == 0) fp = fp + 1;
                if (res_class == 0 && labels[s] == 1) fn = fn + 1;
            end else begin
                tr_n = tr_n + 1;
                if (res_class == labels[s]) tr_ok = tr_ok + 1;
            end

            $display("sample %2d  %s  label %s  pred %s  %s  (%0d cycles)",
                     s, split[s] ? "TEST " : "train",
                     labels[s] ? "TUMOR " : "NORMAL", res_class ? "TUMOR " : "NORMAL",
                     (res_class == labels[s]) ? "ok   " : "WRONG", (t1 - t0) / CLK_P);
            @(posedge clk);
        end

        $display("--------------------------------------------------------------");
        $display("Bit-exact check vs golden model : %0d / %0d samples match", NS - mism, NS);
        $display("Held-out TEST accuracy          : %0d / %0d  (TP %0d TN %0d FP %0d FN %0d)",
                 te_ok, te_n, tp, tn, fp, fn);
        $display("Train accuracy                  : %0d / %0d", tr_ok, tr_n);
        $display("Latency per sample              : %0d cycles = %0d ns @ 125 MHz",
                 (t1 - t0) / CLK_P, t1 - t0);
        if (mism == 0) $display("RESULT: PASS");
        else           $display("RESULT: FAIL");
        $finish;
    end

    initial begin
        #200_000_000;
        $display("TIMEOUT");
        $finish;
    end
endmodule
