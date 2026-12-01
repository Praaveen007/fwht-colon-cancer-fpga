// -----------------------------------------------------------------------------
// colon_axis_ip.v  -  IP 2: AXI4-Stream data input + AXI4-Lite result registers
//
//  Data path : AXI DMA (MM2S) --AXI4-Stream--> s_axis --> FWHT + GNB core
//              One packet = one sample = NG words, TLAST on the last word.
//  Control   : AXI4-Lite slave (hand-written) for status, result and latency.
//
//  Register map (32-bit registers, byte offsets; same layout as IP 1 where shared)
//    0x00 CTRL        W   [0] SOFT_RESET (write 1, self-clearing)
//                     RW  [1] IRQ_EN
//                     W   [2] FRAME_CLR  (with SOFT_RESET: also stop draining; use
//                                         only if the stream source was reset too)
//    0x04 STATUS      R   [0] DONE       result registers hold a new result
//                         [1] BUSY       core is transforming / classifying
//                         [2] IN_READY   stream input accepts a word now
//                         [4] ERR_SHORT  TLAST arrived before word NG (sample dropped)
//                         [5] ERR_LONG   word NG had no TLAST (extra words dropped)
//                         [6] DRAINING   discarding words up to the next TLAST
//                     W   write 1 to bit 0 / 4 / 5 to clear it (W1C)
//    0x0C RESULT      R   [0] class: 1 = tumor, 0 = normal
//    0x10 SCORE_N_LO  R   normal-class score, bits 31:0
//    0x14 SCORE_N_HI  R   normal-class score, bits 63:32
//    0x18 SCORE_T_LO  R   tumor-class score, bits 31:0
//    0x1C SCORE_T_HI  R   tumor-class score, bits 63:32
//    0x20 WORD_CNT    R   words accepted for the current sample (0 .. NG)
//    0x24 LAT_COMPUTE R   clock cycles, last word accepted -> result
//    0x28 LAT_TOTAL   R   clock cycles, first word accepted -> result
//    0x2C SAMPLE_CNT  R   results produced since reset
//    0x30 VERSION     R   0x434C0002  ("CL", IP 2)
//    0x34 NGENES      R   NG parameter
//
//  Stream framing (the core itself only counts words, so the wrapper guards it):
//    * good packet  : NG words, TLAST on word NG            -> classified
//    * short packet : TLAST before word NG  -> ERR_SHORT, core reset, no result
//    * long packet  : word NG without TLAST -> ERR_LONG, first NG words are
//                     classified, the rest are discarded up to TLAST
//    * SOFT_RESET in the middle of a packet discards the rest of that packet
//  While the core is computing, s_axis_tready is low, so the DMA simply waits;
//  packets may be sent back to back.
//
//  Only s_axis_tdata[15:0] is used (Q8.8 gene word); upper bits are ignored.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module colon_axis_ip #(
    parameter NG         = 2000,
    parameter LOG2N      = 11,
    parameter NFEAT      = 200,
    parameter NW         = 8,
    parameter FEAT_FILE  = "feat_rom.mem",
    parameter PARAM_FILE = "param_rom.mem",
    parameter ADDR_W     = 8,           // AXI-Lite address width (bytes)
    parameter TDATA_W    = 32           // stream width (DMA default); low 16 bits used
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:s_axis, ASSOCIATED_RESET aresetn" *)
    input  wire                 aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 aresetn,

    // ---- AXI4-Stream slave (sample input)
    input  wire [TDATA_W-1:0]   s_axis_tdata,
    input  wire                 s_axis_tvalid,
    output wire                 s_axis_tready,
    input  wire                 s_axis_tlast,

    // ---- AXI4-Lite slave: write address channel
    input  wire [ADDR_W-1:0]    s_axi_awaddr,
    input  wire [2:0]           s_axi_awprot,
    input  wire                 s_axi_awvalid,
    output wire                 s_axi_awready,
    // ---- write data channel
    input  wire [31:0]          s_axi_wdata,
    input  wire [3:0]           s_axi_wstrb,
    input  wire                 s_axi_wvalid,
    output wire                 s_axi_wready,
    // ---- write response channel
    output wire [1:0]           s_axi_bresp,
    output wire                 s_axi_bvalid,
    input  wire                 s_axi_bready,
    // ---- read address channel
    input  wire [ADDR_W-1:0]    s_axi_araddr,
    input  wire [2:0]           s_axi_arprot,
    input  wire                 s_axi_arvalid,
    output wire                 s_axi_arready,
    // ---- read data channel
    output wire [31:0]          s_axi_rdata,
    output wire [1:0]           s_axi_rresp,
    output wire                 s_axi_rvalid,
    input  wire                 s_axi_rready,

    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 irq
);
    wire clk = aclk;

    // register index = byte offset / 4
    localparam [5:0] R_CTRL   = 6'h00, R_STATUS = 6'h01,
                     R_RESULT = 6'h03, R_SN_LO  = 6'h04, R_SN_HI  = 6'h05,
                     R_ST_LO  = 6'h06, R_ST_HI  = 6'h07, R_WCNT   = 6'h08,
                     R_LATC   = 6'h09, R_LATT   = 6'h0A, R_SCNT   = 6'h0B,
                     R_VER    = 6'h0C, R_NG     = 6'h0D;
    localparam [31:0] VERSION = 32'h434C_0002;

    // =========================================================================
    // Core
    // =========================================================================
    reg  [1:0]          crst_cnt;               // core-reset stretch (2 cycles)
    wire                core_rst = !aresetn || (crst_cnt != 2'd0);

    wire                core_tvalid, core_tready;
    wire                res_valid, res_class;
    wire signed [63:0]  res_score_n, res_score_t;

    colon_classifier_top #(
        .NG(NG), .LOG2N(LOG2N), .NFEAT(NFEAT), .NW(NW),
        .FEAT_FILE(FEAT_FILE), .PARAM_FILE(PARAM_FILE)
    ) u_core (
        .clk(clk), .rst(core_rst),
        .s_tvalid(core_tvalid), .s_tdata(s_axis_tdata[15:0]), .s_tready(core_tready),
        .res_valid(res_valid), .res_class(res_class),
        .res_score_n(res_score_n), .res_score_t(res_score_t), .busy());

    // =========================================================================
    // Stream front end: forward exactly NG words per packet, check TLAST
    // =========================================================================
    localparam F_PASS  = 1'b0,                  // forwarding words to the core
               F_DRAIN = 1'b1;                  // discarding words up to TLAST

    reg         fstate;
    reg  [15:0] fcnt;                           // words of this packet forwarded so far

    wire pass_ok       = (fstate == F_PASS) && !core_rst;
    assign core_tvalid   = s_axis_tvalid && pass_ok;
    assign s_axis_tready = (fstate == F_DRAIN) || (pass_ok && core_tready);

    wire accept     = core_tvalid && core_tready;                    // word into the core
    wire drain_beat = s_axis_tvalid && (fstate == F_DRAIN);          // word discarded
    wire is_ng      = (fcnt == NG - 1);                              // this is word NG
    wire short_pkt  = accept &&  s_axis_tlast && !is_ng;
    wire long_pkt   = accept && !s_axis_tlast &&  is_ng;

    // =========================================================================
    // AXI4-Lite write side (AW and W captured independently, one write at a time)
    // =========================================================================
    reg                 aw_hold, w_hold, bvalid;
    reg  [ADDR_W-1:0]   awaddr_q;
    reg  [31:0]         wdata_q;
    reg  [3:0]          wstrb_q;

    assign s_axi_awready = !aw_hold;
    assign s_axi_wready  = !w_hold;
    assign s_axi_bvalid  = bvalid;
    assign s_axi_bresp   = 2'b00;               // always OKAY

    wire        wr_go   = aw_hold && w_hold && !bvalid;
    wire [5:0]  wr_idx  = awaddr_q[7:2];
    wire        wr_ctrl = wr_go && (wr_idx == R_CTRL)   && wstrb_q[0];
    wire        wr_stat = wr_go && (wr_idx == R_STATUS) && wstrb_q[0];
    wire        soft_rst  = wr_ctrl && wdata_q[0];
    wire        frame_clr = wdata_q[2];         // qualifies soft_rst

    always @(posedge clk) begin
        if (!aresetn) begin
            aw_hold <= 1'b0; w_hold <= 1'b0; bvalid <= 1'b0;
            awaddr_q <= 0; wdata_q <= 32'd0; wstrb_q <= 4'd0;
        end else begin
            if (s_axi_awvalid && s_axi_awready) begin
                aw_hold  <= 1'b1;
                awaddr_q <= s_axi_awaddr;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                w_hold  <= 1'b1;
                wdata_q <= s_axi_wdata;
                wstrb_q <= s_axi_wstrb;
            end
            if (wr_go) begin
                aw_hold <= 1'b0;
                w_hold  <= 1'b0;
                bvalid  <= 1'b1;
            end
            if (bvalid && s_axi_bready) bvalid <= 1'b0;
        end
    end

    // =========================================================================
    // Framing state, status and result registers
    // =========================================================================
    reg         irq_en, done, err_short, err_long;
    reg         r_class;
    reg  [63:0] r_score_n, r_score_t;
    reg  [15:0] word_cnt;
    reg  [31:0] sample_cnt;
    reg         tot_run, cmp_run;
    reg  [31:0] tot_cnt, cmp_cnt, lat_total, lat_compute;

    wire first_word = accept && (word_cnt == 16'd0 || word_cnt == NG);
    // a packet is open if some of its words went in, or its tail is being drained
    wire pkt_open   = (fcnt != 16'd0) || (fstate == F_DRAIN);

    always @(posedge clk) begin
        if (!aresetn) begin
            crst_cnt <= 2'd0; irq_en <= 1'b0;
            fstate <= F_PASS; fcnt <= 16'd0;
            done <= 1'b0; err_short <= 1'b0; err_long <= 1'b0;
            r_class <= 1'b0; r_score_n <= 64'd0; r_score_t <= 64'd0;
            word_cnt <= 16'd0; sample_cnt <= 32'd0;
            tot_run <= 1'b0; cmp_run <= 1'b0;
            tot_cnt <= 32'd0; cmp_cnt <= 32'd0;
            lat_total <= 32'd0; lat_compute <= 32'd0;
        end else begin
            if (crst_cnt != 2'd0) crst_cnt <= crst_cnt - 1'b1;

            if (wr_ctrl) irq_en <= wdata_q[1];

            // ---- packet framing
            if (accept) begin
                if (s_axis_tlast || is_ng) fcnt <= 16'd0;        // packet (or its NG words) ended
                else                       fcnt <= fcnt + 1'b1;
                if (long_pkt) fstate <= F_DRAIN;
            end
            if (drain_beat && s_axis_tlast) fstate <= F_PASS;

            // ---- word counter and latency timers
            if (accept) word_cnt <= first_word ? 16'd1 : word_cnt + 1'b1;

            if (first_word)   begin tot_run <= 1'b1; tot_cnt <= 32'd0; end
            else if (tot_run) tot_cnt <= tot_cnt + 1'b1;
            if (accept && is_ng) begin cmp_run <= 1'b1; cmp_cnt <= 32'd0; end
            else if (cmp_run)    cmp_cnt <= cmp_cnt + 1'b1;

            // ---- sticky flags (clear first, set wins)
            if (first_word)             done      <= 1'b0;
            if (wr_stat && wdata_q[0])  done      <= 1'b0;
            if (wr_stat && wdata_q[4])  err_short <= 1'b0;
            if (wr_stat && wdata_q[5])  err_long  <= 1'b0;
            if (long_pkt)               err_long  <= 1'b1;

            // ---- result capture
            if (res_valid) begin
                done        <= 1'b1;
                r_class     <= res_class;
                r_score_n   <= res_score_n;
                r_score_t   <= res_score_t;
                sample_cnt  <= sample_cnt + 1'b1;
                lat_total   <= tot_cnt + 1'b1;
                lat_compute <= cmp_cnt + 1'b1;
                tot_run     <= 1'b0;
                cmp_run     <= 1'b0;
            end

            // ---- short packet: throw the partial sample away
            if (short_pkt) begin
                err_short <= 1'b1;
                crst_cnt  <= 2'd2;
                word_cnt  <= 16'd0;
                tot_run   <= 1'b0;
            end

            // ---- soft reset: core held in reset for 2 cycles; if a packet is
            //      open, the rest of it is discarded so framing stays aligned
            if (soft_rst) begin
                crst_cnt <= 2'd2;
                fcnt     <= 16'd0;
                if (frame_clr)
                    fstate <= F_PASS;
                else if (accept || drain_beat)
                    fstate <= s_axis_tlast ? F_PASS : F_DRAIN;   // packet ends on this beat?
                else
                    fstate <= pkt_open ? F_DRAIN : F_PASS;
                done <= 1'b0; err_short <= 1'b0; err_long <= 1'b0;
                word_cnt <= 16'd0; sample_cnt <= 32'd0;
                tot_run <= 1'b0; cmp_run <= 1'b0;
                lat_total <= 32'd0; lat_compute <= 32'd0;
            end
        end
    end

    assign irq = irq_en && done;

    wire st_busy  = !core_tready && !core_rst;
    wire st_drain = (fstate == F_DRAIN);

    // =========================================================================
    // AXI4-Lite read side
    // =========================================================================
    reg         rvalid;
    reg  [31:0] rdata;

    assign s_axi_arready = !rvalid;
    assign s_axi_rvalid  = rvalid;
    assign s_axi_rdata   = rdata;
    assign s_axi_rresp   = 2'b00;

    always @(posedge clk) begin
        if (!aresetn) begin
            rvalid <= 1'b0;
            rdata  <= 32'd0;
        end else if (s_axi_arvalid && s_axi_arready) begin
            rvalid <= 1'b1;
            case (s_axi_araddr[7:2])
                R_CTRL:   rdata <= {30'd0, irq_en, 1'b0};
                R_STATUS: rdata <= {25'd0, st_drain, err_long, err_short, 1'b0,
                                    s_axis_tready, st_busy, done};
                R_RESULT: rdata <= {31'd0, r_class};
                R_SN_LO:  rdata <= r_score_n[31:0];
                R_SN_HI:  rdata <= r_score_n[63:32];
                R_ST_LO:  rdata <= r_score_t[31:0];
                R_ST_HI:  rdata <= r_score_t[63:32];
                R_WCNT:   rdata <= {16'd0, word_cnt};
                R_LATC:   rdata <= lat_compute;
                R_LATT:   rdata <= lat_total;
                R_SCNT:   rdata <= sample_cnt;
                R_VER:    rdata <= VERSION;
                R_NG:     rdata <= NG;
                default:  rdata <= 32'd0;
            endcase
        end else if (rvalid && s_axi_rready) begin
            rvalid <= 1'b0;
        end
    end

    // unused inputs (kept so the port lists are complete AXI interfaces)
    wire _unused = &{1'b0, s_axi_awprot, s_axi_arprot, wstrb_q[3:1], wdata_q[31:6],
                     wdata_q[3], s_axis_tdata[TDATA_W-1:16]};
endmodule
