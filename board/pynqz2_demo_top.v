// -----------------------------------------------------------------------------
// pynqz2_demo_top.v  -  Stand-alone PL demo for the PYNQ-Z2 (no PS needed)
//
//  All 62 Alon colon samples sit in an on-chip ROM (62 x 2000 x 16 bit, ~55 BRAM36).
//  BTN0 : classify the current sample, then advance to the next (wraps at 62)
//  BTN1 : reset
//
//  LED0 : predicted class   (1 = tumor)
//  LED1 : true label        (1 = tumor)
//  LED2 : prediction correct
//  LED3 : sample belongs to the held-out TEST split
//  LD4  : green = correct, red = wrong
//  LD5  : blue while the core is computing
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module pynqz2_demo_top (
    input  wire       sysclk,      // 125 MHz
    input  wire [1:0] btn,
    output wire [3:0] led,
    output wire       led4_r, led4_g, led4_b,
    output wire       led5_r, led5_g, led5_b
);
    localparam NS = 62;
    localparam NG = 2000;

    wire clk = sysclk;

    // ---------------- buttons / reset
    wire go, rst_lvl, unused_p, unused_l;
    btn_pulse u_b0 (.clk(clk), .btn(btn[0]), .level(unused_l), .pulse(go));
    btn_pulse u_b1 (.clk(clk), .btn(btn[1]), .level(rst_lvl), .pulse(unused_p));

    reg [3:0] por = 4'hF;              // power-on reset
    always @(posedge clk) por <= {por[2:0], 1'b0};
    wire rst = por[3] | rst_lvl;

    // ---------------- sample / label ROMs
    (* rom_style = "block" *) reg [15:0] srom [0:NS*NG-1];
    reg lab  [0:NS-1];
    reg tsp  [0:NS-1];
    initial begin
        $readmemh("samples.mem", srom);
        $readmemh("labels.mem",  lab);
        $readmemh("split.mem",   tsp);
    end

    // ---------------- streamer
    localparam D_IDLE = 2'd0, D_STREAM = 2'd1, D_WAIT = 2'd2;
    reg  [1:0]  dstate;
    reg  [5:0]  sel;
    reg  [16:0] raddr;
    reg  [10:0] g;
    reg  [15:0] rom_q;
    reg         tvalid;
    wire        tready;

    always @(posedge clk) rom_q <= srom[raddr];

    wire               res_valid, res_class, busy;
    wire signed [63:0] sn, st;

    colon_classifier_top u_core (
        .clk(clk), .rst(rst),
        .s_tvalid(tvalid), .s_tdata(rom_q), .s_tready(tready),
        .res_valid(res_valid), .res_class(res_class),
        .res_score_n(sn), .res_score_t(st), .busy(busy));

    reg pred, truth, correct, is_test, have_res;

    // tready stays high for the whole load phase, so a 1-cycle-latency ROM
    // can stream back-to-back once the engine is in LOAD.
    always @(posedge clk) begin
        if (rst) begin
            dstate <= D_IDLE; sel <= 0; raddr <= 0; g <= 0; tvalid <= 1'b0;
            pred <= 1'b0; truth <= 1'b0; correct <= 1'b0; is_test <= 1'b0; have_res <= 1'b0;
        end else begin
            case (dstate)
                D_IDLE: begin
                    tvalid <= 1'b0;
                    if (go && tready) begin
                        raddr  <= sel * NG;
                        g      <= 0;
                        dstate <= D_STREAM;
                    end
                end
                D_STREAM: begin
                    // rom_q for address issued last cycle is valid now
                    tvalid <= 1'b1;
                    raddr  <= raddr + 1'b1;
                    g      <= g + 1'b1;
                    if (g == NG-1) dstate <= D_WAIT;
                end
                D_WAIT: begin
                    tvalid <= 1'b0;
                    if (res_valid) begin
                        pred     <= res_class;
                        truth    <= lab[sel];
                        correct  <= (res_class == lab[sel]);
                        is_test  <= tsp[sel];
                        have_res <= 1'b1;
                        sel      <= (sel == NS-1) ? 6'd0 : sel + 1'b1;
                        dstate   <= D_IDLE;
                    end
                end
                default: dstate <= D_IDLE;
            endcase
        end
    end

    assign led    = {is_test, correct, truth, pred};
    assign led4_g = have_res &  correct;
    assign led4_r = have_res & ~correct;
    assign led4_b = 1'b0;
    assign led5_b = busy | (dstate != D_IDLE);
    assign led5_r = 1'b0;
    assign led5_g = 1'b0;
endmodule
