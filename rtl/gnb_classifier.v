// -----------------------------------------------------------------------------
// gnb_classifier.v  -  Gaussian Naive Bayes (diagonal covariance), 2 classes
//
//   score_c = K_c + sum_i  w_ci * (f_i - mu_ci)^2          c in {N, T}
//   w_ci    = round( 1 / (2 var_ci) * 2^WF )                (18-bit unsigned)
//   K_c     = round( (sum_i 0.5*ln(2*pi*var_ci) - ln P(c)) * 2^WF )
//   class   = (score_T < score_N) ? 1 (tumor) : 0 (normal)
//
//  param_rom word n = {mu_n[15:0], mu_t[15:0], w_n[17:0], w_t[17:0]}
//  Both classes evaluated in parallel, one feature per clock, 5-stage pipeline:
//    S0 param ROM read | S1 diff | S2 square | S3 x weight | S4 accumulate
//  Pulse 'start' before the feature stream to clear the accumulators.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module gnb_classifier #(
    parameter NFEAT = 200,
    parameter NW    = 8,
    parameter PARAM_FILE = "param_rom.mem"
)(
    input  wire                 clk,
    input  wire                 rst,
    input  wire                 start,
    input  wire                 in_valid,
    input  wire signed [15:0]   in_data,
    input  wire [NW-1:0]        in_n,
    input  wire                 in_last,
    output reg                  out_valid,
    output reg                  out_class,
    output reg  signed [63:0]   score_n,
    output reg  signed [63:0]   score_t
);
    `include "gnb_consts.vh"     // K_N, K_T (generated)

    reg [67:0] prom [0:NFEAT-1];
    initial $readmemh(PARAM_FILE, prom);

    // ---------------- S0: parameter fetch, hold feature
    reg [67:0]        p_q;
    reg signed [15:0] f0;
    reg               v0, l0;
    always @(posedge clk) begin
        p_q <= prom[in_n];
        f0  <= in_data;
    end
    wire signed [15:0] mu_n = p_q[67:52];
    wire signed [15:0] mu_t = p_q[51:36];
    wire        [17:0] w_n  = p_q[35:18];
    wire        [17:0] w_t  = p_q[17:0];

    // ---------------- S1: difference (17-bit)
    reg signed [16:0] d_n, d_t;
    reg        [17:0] w_n1, w_t1;
    reg               v1, l1;
    // ---------------- S2: square (34-bit, DSP)
    reg signed [33:0] q_n, q_t;
    reg        [17:0] w_n2, w_t2;
    reg               v2, l2;
    // ---------------- S3: x weight (53-bit, DSP)
    reg signed [52:0] m_n, m_t;
    reg               v3, l3;
    // ---------------- S4: accumulate
    reg signed [63:0] acc_n, acc_t;
    reg               fin;

    wire signed [63:0] tot_n = acc_n + K_N;
    wire signed [63:0] tot_t = acc_t + K_T;

    always @(posedge clk) begin
        // datapath (no reset needed)
        d_n  <= {f0[15], f0} - {mu_n[15], mu_n};
        d_t  <= {f0[15], f0} - {mu_t[15], mu_t};
        w_n1 <= w_n;  w_t1 <= w_t;

        q_n  <= d_n * d_n;
        q_t  <= d_t * d_t;
        w_n2 <= w_n1; w_t2 <= w_t1;

        m_n  <= q_n * $signed({1'b0, w_n2});
        m_t  <= q_t * $signed({1'b0, w_t2});

        if (rst) begin
            v0 <= 1'b0; v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0;
            l0 <= 1'b0; l1 <= 1'b0; l2 <= 1'b0; l3 <= 1'b0;
            fin <= 1'b0; out_valid <= 1'b0; out_class <= 1'b0;
            acc_n <= 0; acc_t <= 0;
            score_n <= 0; score_t <= 0;
        end else begin
            v0 <= in_valid; l0 <= in_valid & in_last;
            v1 <= v0;       l1 <= l0;
            v2 <= v1;       l2 <= l1;
            v3 <= v2;       l3 <= l2;

            if (start) begin
                acc_n <= 0;
                acc_t <= 0;
            end else if (v3) begin
                acc_n <= acc_n + m_n;
                acc_t <= acc_t + m_t;
            end
            fin <= v3 & l3;

            out_valid <= fin;
            if (fin) begin
                score_n   <= tot_n;
                score_t   <= tot_t;
                out_class <= (tot_t < tot_n);
            end
        end
    end
endmodule
