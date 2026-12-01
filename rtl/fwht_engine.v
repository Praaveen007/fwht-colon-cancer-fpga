// -----------------------------------------------------------------------------
// fwht_engine.v  -  In-place Fast Walsh-Hadamard Transform, ping-pong BRAM banks
//
//  * Accepts NG input words (signed DIW-bit), zero-pads to N = 2^LOG2N.
//  * LOG2N radix-2 butterfly stages:  (u, v) -> (u + v, u - v)
//    - Adders/subtractors only, no multipliers.
//    - One butterfly per clock: read 2 words from the source bank (ports A/B),
//      write 2 words to the destination bank one cycle later; banks swap per stage.
//    - Stage s pairs i and j = i + 2^s, with i = k with a 0 inserted at bit s.
//  * Exact integer arithmetic: CW = DIW + LOG2N bits, so no overflow, no scaling.
//  * Latency: NG (load) + (N - NG) (pad) + LOG2N * (N/2 + 1) (transform) cycles.
//  * Results are read through rd_addr / rd_data (1-cycle latency) while done = 1.
//    Pulse ack to release the engine for the next sample.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module fwht_engine #(
    parameter NG    = 2000,          // input length (genes)
    parameter LOG2N = 11,            // transform size N = 2^LOG2N
    parameter DIW   = 16,            // input width (signed)
    parameter CW    = DIW + LOG2N    // coefficient width (signed)
)(
    input  wire                 clk,
    input  wire                 rst,
    // input stream
    input  wire                 in_valid,
    input  wire signed [DIW-1:0] in_data,
    output wire                 in_ready,
    // status / results
    output wire                 done,
    input  wire                 ack,
    input  wire [LOG2N-1:0]     rd_addr,
    output wire signed [CW-1:0] rd_data
);
    localparam N  = 1 << LOG2N;
    localparam AW = LOG2N;

    localparam S_LOAD = 2'd0,
               S_PAD  = 2'd1,
               S_RUN  = 2'd2,
               S_DONE = 2'd3;

    reg [1:0]      state;
    reg [AW:0]     cnt;          // load / pad address
    reg [3:0]      stage;
    reg [AW-2:0]   k;            // butterfly index 0 .. N/2-1
    reg            drain;        // last butterfly of the stage issued, write pending
    reg            src;          // bank holding the current data
    reg            wvalid;       // write-back stage valid
    reg [AW-1:0]   wi, wj;       // write-back addresses

    assign in_ready = (state == S_LOAD);
    assign done     = (state == S_DONE);

    // ---------------- butterfly address generation: insert a 0 at bit 'stage'
    wire [AW-1:0] kx   = {1'b0, k};
    wire [AW-1:0] mask = ({AW{1'b1}} << stage);          // ones at bits >= stage
    wire [AW-1:0] bi   = ((kx & mask) << 1) | (kx & ~mask);
    wire [AW-1:0] bj   = bi | ({{(AW-1){1'b0}}, 1'b1} << stage);
    wire          issue = (state == S_RUN) && !drain;

    // ---------------- bank signals
    reg           b0_we_a, b0_we_b, b1_we_a, b1_we_b;
    reg  [AW-1:0] b0_addr_a, b0_addr_b, b1_addr_a, b1_addr_b;
    reg  [CW-1:0] b0_din_a, b0_din_b, b1_din_a, b1_din_b;
    wire [CW-1:0] b0_dout_a, b0_dout_b, b1_dout_a, b1_dout_b;

    tdp_ram #(.AW(AW), .DW(CW)) bank0 (
        .clk(clk),
        .we_a(b0_we_a), .addr_a(b0_addr_a), .din_a(b0_din_a), .dout_a(b0_dout_a),
        .we_b(b0_we_b), .addr_b(b0_addr_b), .din_b(b0_din_b), .dout_b(b0_dout_b));

    tdp_ram #(.AW(AW), .DW(CW)) bank1 (
        .clk(clk),
        .we_a(b1_we_a), .addr_a(b1_addr_a), .din_a(b1_din_a), .dout_a(b1_dout_a),
        .we_b(b1_we_b), .addr_b(b1_addr_b), .din_b(b1_din_b), .dout_b(b1_dout_b));

    // butterfly datapath (operands arrive one cycle after the read was issued)
    wire signed [CW-1:0] u   = src ? b1_dout_a : b0_dout_a;
    wire signed [CW-1:0] v   = src ? b1_dout_b : b0_dout_b;
    wire signed [CW-1:0] sum = u + v;
    wire signed [CW-1:0] dif = u - v;

    assign rd_data = src ? b1_dout_a : b0_dout_a;

    wire load_we            = (state == S_LOAD && in_valid) || (state == S_PAD);
    wire signed [CW-1:0] ld = (state == S_LOAD) ? {{(CW-DIW){in_data[DIW-1]}}, in_data}
                                                : {CW{1'b0}};

    // ---------------- port muxing
    always @(*) begin
        b0_we_a = 1'b0; b0_we_b = 1'b0; b1_we_a = 1'b0; b1_we_b = 1'b0;
        b0_addr_a = {AW{1'b0}}; b0_addr_b = {AW{1'b0}};
        b1_addr_a = {AW{1'b0}}; b1_addr_b = {AW{1'b0}};
        b0_din_a = sum; b0_din_b = dif; b1_din_a = sum; b1_din_b = dif;
        case (state)
            S_LOAD, S_PAD: begin
                b0_we_a   = load_we;
                b0_addr_a = cnt[AW-1:0];
                b0_din_a  = ld;
            end
            S_RUN: begin
                if (src == 1'b0) begin
                    b0_addr_a = bi;  b0_addr_b = bj;                 // read
                    b1_addr_a = wi;  b1_addr_b = wj;                 // write
                    b1_we_a   = wvalid; b1_we_b = wvalid;
                end else begin
                    b1_addr_a = bi;  b1_addr_b = bj;
                    b0_addr_a = wi;  b0_addr_b = wj;
                    b0_we_a   = wvalid; b0_we_b = wvalid;
                end
            end
            default: begin // S_DONE: result read port
                b0_addr_a = rd_addr;
                b1_addr_a = rd_addr;
            end
        endcase
    end

    // ---------------- control
    always @(posedge clk) begin
        if (rst) begin
            state  <= S_LOAD;
            cnt    <= 0;
            stage  <= 0;
            k      <= 0;
            drain  <= 1'b0;
            src    <= 1'b0;
            wvalid <= 1'b0;
            wi     <= 0;
            wj     <= 0;
        end else begin
            wvalid <= issue;
            wi     <= bi;
            wj     <= bj;
            case (state)
                S_LOAD: if (in_valid) begin
                    cnt <= cnt + 1'b1;
                    if (cnt == NG-1) state <= (NG == N) ? S_RUN : S_PAD;
                end
                S_PAD: begin
                    cnt <= cnt + 1'b1;
                    if (cnt == N-1) state <= S_RUN;
                end
                S_RUN: begin
                    if (!drain) begin
                        k <= k + 1'b1;
                        if (k == N/2-1) drain <= 1'b1;
                    end else begin
                        // last write of this stage commits at this edge
                        drain <= 1'b0;
                        k     <= 0;
                        src   <= ~src;
                        stage <= stage + 1'b1;
                        if (stage == LOG2N-1) state <= S_DONE;
                    end
                end
                S_DONE: if (ack) begin
                    state <= S_LOAD;
                    cnt   <= 0;
                    stage <= 0;
                    src   <= 1'b0;
                end
            endcase
        end
    end
endmodule
