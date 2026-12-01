// -----------------------------------------------------------------------------
// colon_classifier_top.v  -  FWHT + Gaussian NB colon-cancer classifier core
//
//  Input : one microarray sample = NG words of log2(expression) in Q8.8 (int16),
//          streamed with valid/ready (AXI-Stream compatible: s_tvalid/s_tready).
//  Output: res_valid pulse with res_class (1 = tumor, 0 = normal) and both
//          class scores (64-bit signed, for debugging / confidence).
//
//  Flow:  stream in -> FWHT engine (load, pad, 11 stages)
//                   -> feature_select (NFEAT coefficients, shift/saturate)
//                   -> gnb_classifier  -> result, release FWHT engine
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module colon_classifier_top #(
    parameter NG    = 2000,
    parameter LOG2N = 11,
    parameter NFEAT = 200,
    parameter NW    = 8,
    parameter FEAT_FILE  = "feat_rom.mem",
    parameter PARAM_FILE = "param_rom.mem"
)(
    input  wire                clk,
    input  wire                rst,
    // sample stream
    input  wire                s_tvalid,
    input  wire signed [15:0]  s_tdata,
    output wire                s_tready,
    // result
    output reg                 res_valid,
    output reg                 res_class,
    output reg  signed [63:0]  res_score_n,
    output reg  signed [63:0]  res_score_t,
    output wire                busy
);
    localparam CW = 16 + LOG2N;

    localparam T_WAIT = 2'd0,   // loading / transforming
               T_CLS  = 2'd1,   // feature select + classify
               T_REL  = 2'd2;   // release FWHT engine

    reg  [1:0] tstate;
    reg        fs_start;
    reg        fwht_ack;

    wire                fwht_done;
    wire [LOG2N-1:0]    coef_addr;
    wire signed [CW-1:0] coef_data;

    wire                f_valid, f_last;
    wire signed [15:0]  f_data;
    wire [NW-1:0]       f_n;

    wire                c_valid, c_class;
    wire signed [63:0]  c_sn, c_st;

    fwht_engine #(.NG(NG), .LOG2N(LOG2N), .DIW(16)) u_fwht (
        .clk(clk), .rst(rst),
        .in_valid(s_tvalid), .in_data(s_tdata), .in_ready(s_tready),
        .done(fwht_done), .ack(fwht_ack),
        .rd_addr(coef_addr), .rd_data(coef_data));

    feature_select #(.NFEAT(NFEAT), .NW(NW), .AW(LOG2N), .CW(CW),
                     .FEAT_FILE(FEAT_FILE)) u_fsel (
        .clk(clk), .rst(rst), .start(fs_start),
        .coef_addr(coef_addr), .coef_data(coef_data),
        .out_valid(f_valid), .out_data(f_data), .out_n(f_n), .out_last(f_last));

    gnb_classifier #(.NFEAT(NFEAT), .NW(NW), .PARAM_FILE(PARAM_FILE)) u_gnb (
        .clk(clk), .rst(rst), .start(fs_start),
        .in_valid(f_valid), .in_data(f_data), .in_n(f_n), .in_last(f_last),
        .out_valid(c_valid), .out_class(c_class), .score_n(c_sn), .score_t(c_st));

    assign busy = !s_tready;

    always @(posedge clk) begin
        if (rst) begin
            tstate      <= T_WAIT;
            fs_start    <= 1'b0;
            fwht_ack    <= 1'b0;
            res_valid   <= 1'b0;
            res_class   <= 1'b0;
            res_score_n <= 0;
            res_score_t <= 0;
        end else begin
            fs_start  <= 1'b0;
            fwht_ack  <= 1'b0;
            res_valid <= 1'b0;
            case (tstate)
                T_WAIT: if (fwht_done) begin
                    fs_start <= 1'b1;
                    tstate   <= T_CLS;
                end
                T_CLS: if (c_valid) begin
                    res_valid   <= 1'b1;
                    res_class   <= c_class;
                    res_score_n <= c_sn;
                    res_score_t <= c_st;
                    fwht_ack    <= 1'b1;
                    tstate      <= T_REL;
                end
                T_REL: tstate <= T_WAIT;   // engine leaves DONE on this cycle
                default: tstate <= T_WAIT;
            endcase
        end
    end
endmodule
