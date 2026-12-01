// -----------------------------------------------------------------------------
// colon_axil_ip.v  -  IP 1: AXI4-Lite ONLY wrapper for the FWHT + GNB classifier
//
//  Everything goes through one AXI4-Lite slave (hand-written, no vendor IP):
//    * the processor writes the 2000 gene words one by one into DATA_IN
//    * it polls STATUS.DONE (or uses irq) and reads the class and both scores
//
//  Register map (32-bit registers, byte offsets)
//    0x00 CTRL        W   [0] SOFT_RESET (write 1, self-clearing)
//                     RW  [1] IRQ_EN
//    0x04 STATUS      R   [0] DONE        result registers hold a new result
//                         [1] BUSY        core is transforming / classifying
//                         [2] IN_READY    core accepts a DATA_IN word now
//                         [3] ERR_OVERRUN a DATA_IN word was dropped (timeout)
//                     W   write 1 to bit 0 / bit 3 to clear it (W1C)
//    0x08 DATA_IN     W   [15:0] one gene word, log2(expression) in Q8.8
//    0x0C RESULT      R   [0] class: 1 = tumor, 0 = normal
//    0x10 SCORE_N_LO  R   normal-class score, bits 31:0
//    0x14 SCORE_N_HI  R   normal-class score, bits 63:32
//    0x18 SCORE_T_LO  R   tumor-class score, bits 31:0
//    0x1C SCORE_T_HI  R   tumor-class score, bits 63:32
//    0x20 WORD_CNT    R   words accepted for the current sample (0 .. NG)
//    0x24 LAT_COMPUTE R   clock cycles, last word accepted -> result
//    0x28 LAT_TOTAL   R   clock cycles, first word accepted -> result
//    0x2C SAMPLE_CNT  R   results produced since reset
//    0x30 VERSION     R   0x434C0001  ("CL", IP 1)
//    0x34 NGENES      R   NG parameter
//
//  DATA_IN handshake: the write response (BVALID) is returned only after the
//  core has taken the word, so software can never outrun the hardware. If the
//  core does not take the word within 2^TIMEOUT_W cycles the word is dropped,
//  ERR_OVERRUN is set and the write still completes (the bus never hangs).
//
//  DONE is set by a new result and cleared by W1C, by SOFT_RESET, or
//  automatically when the first word of the next sample is accepted.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module colon_axil_ip #(
    parameter NG         = 2000,
    parameter LOG2N      = 11,
    parameter NFEAT      = 200,
    parameter NW         = 8,
    parameter FEAT_FILE  = "feat_rom.mem",
    parameter PARAM_FILE = "param_rom.mem",
    parameter ADDR_W     = 8,           // AXI-Lite address width (bytes)
    parameter TIMEOUT_W  = 16           // DATA_IN wait limit = 2^TIMEOUT_W cycles
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET s_axi_aresetn" *)
    input  wire                 s_axi_aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 s_axi_aresetn,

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
    wire clk = s_axi_aclk;

    // register index = byte offset / 4
    localparam [5:0] R_CTRL   = 6'h00, R_STATUS = 6'h01, R_DATA   = 6'h02,
                     R_RESULT = 6'h03, R_SN_LO  = 6'h04, R_SN_HI  = 6'h05,
                     R_ST_LO  = 6'h06, R_ST_HI  = 6'h07, R_WCNT   = 6'h08,
                     R_LATC   = 6'h09, R_LATT   = 6'h0A, R_SCNT   = 6'h0B,
                     R_VER    = 6'h0C, R_NG     = 6'h0D;
    localparam [31:0] VERSION = 32'h434C_0001;

    // =========================================================================
    // Core
    // =========================================================================
    reg  [1:0]          srst_cnt;               // soft-reset stretch (2 cycles)
    wire                core_rst = !s_axi_aresetn || (srst_cnt != 2'd0);

    reg                 push;                   // a DATA_IN word is waiting
    reg  [15:0]         push_data;
    wire                core_tvalid = push && !core_rst;
    wire                core_tready;
    wire                accept = core_tvalid && core_tready;

    wire                res_valid, res_class;
    wire signed [63:0]  res_score_n, res_score_t;

    colon_classifier_top #(
        .NG(NG), .LOG2N(LOG2N), .NFEAT(NFEAT), .NW(NW),
        .FEAT_FILE(FEAT_FILE), .PARAM_FILE(PARAM_FILE)
    ) u_core (
        .clk(clk), .rst(core_rst),
        .s_tvalid(core_tvalid), .s_tdata(push_data), .s_tready(core_tready),
        .res_valid(res_valid), .res_class(res_class),
        .res_score_n(res_score_n), .res_score_t(res_score_t), .busy());

    // =========================================================================
    // AXI4-Lite write side
    //   AW and W are captured independently (either may arrive first). When both
    //   are held the write executes: a register write answers on the next cycle,
    //   a DATA_IN write answers once the core has accepted the word.
    // =========================================================================
    reg                 aw_hold, w_hold, bvalid;
    reg  [ADDR_W-1:0]   awaddr_q;
    reg  [31:0]         wdata_q;
    reg  [3:0]          wstrb_q;
    reg  [TIMEOUT_W-1:0] push_to;

    assign s_axi_awready = !aw_hold;
    assign s_axi_wready  = !w_hold;
    assign s_axi_bvalid  = bvalid;
    assign s_axi_bresp   = 2'b00;               // always OKAY

    wire        wr_go   = aw_hold && w_hold && !bvalid && !push;
    wire [5:0]  wr_idx  = awaddr_q[7:2];
    wire        wr_ctrl = wr_go && (wr_idx == R_CTRL)   && wstrb_q[0];
    wire        wr_stat = wr_go && (wr_idx == R_STATUS) && wstrb_q[0];
    wire        wr_data = wr_go && (wr_idx == R_DATA)   && (&wstrb_q[1:0]);
    wire        soft_rst = wr_ctrl && wdata_q[0];
    wire        push_timeout = push && !accept && (&push_to);

    always @(posedge clk) begin
        if (!s_axi_aresetn) begin
            aw_hold <= 1'b0; w_hold <= 1'b0; bvalid <= 1'b0;
            push <= 1'b0; push_to <= 0; push_data <= 16'd0;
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
                if (wr_data) begin              // hand the word to the core
                    push      <= 1'b1;
                    push_data <= wdata_q[15:0];
                    push_to   <= 0;
                end else begin
                    bvalid <= 1'b1;             // plain register write
                end
            end

            if (push) begin
                if (accept || push_timeout) begin
                    push   <= 1'b0;
                    bvalid <= 1'b1;
                end else begin
                    push_to <= push_to + 1'b1;
                end
            end

            if (bvalid && s_axi_bready) bvalid <= 1'b0;
        end
    end

    // =========================================================================
    // Control, status and result registers
    // =========================================================================
    reg         irq_en, done, err_overrun;
    reg         r_class;
    reg  [63:0] r_score_n, r_score_t;
    reg  [15:0] word_cnt;
    reg  [31:0] sample_cnt;
    reg         tot_run, cmp_run;
    reg  [31:0] tot_cnt, cmp_cnt, lat_total, lat_compute;

    wire first_word = accept && (word_cnt == 16'd0 || word_cnt == NG);
    wire last_word  = accept && (word_cnt == NG - 1);

    always @(posedge clk) begin
        if (!s_axi_aresetn) begin
            srst_cnt <= 2'd0; irq_en <= 1'b0;
            done <= 1'b0; err_overrun <= 1'b0;
            r_class <= 1'b0; r_score_n <= 64'd0; r_score_t <= 64'd0;
            word_cnt <= 16'd0; sample_cnt <= 32'd0;
            tot_run <= 1'b0; cmp_run <= 1'b0;
            tot_cnt <= 32'd0; cmp_cnt <= 32'd0;
            lat_total <= 32'd0; lat_compute <= 32'd0;
        end else begin
            if (srst_cnt != 2'd0) srst_cnt <= srst_cnt - 1'b1;

            if (wr_ctrl) irq_en <= wdata_q[1];

            // ---- word counter and latency timers
            if (accept) word_cnt <= first_word ? 16'd1 : word_cnt + 1'b1;

            if (first_word)   begin tot_run <= 1'b1; tot_cnt <= 32'd0; end
            else if (tot_run) tot_cnt <= tot_cnt + 1'b1;
            if (last_word)    begin cmp_run <= 1'b1; cmp_cnt <= 32'd0; end
            else if (cmp_run) cmp_cnt <= cmp_cnt + 1'b1;

            // ---- sticky flags (clear first, set wins)
            if (first_word)               done <= 1'b0;
            if (wr_stat && wdata_q[0])    done <= 1'b0;
            if (wr_stat && wdata_q[3])    err_overrun <= 1'b0;
            if (push_timeout)             err_overrun <= 1'b1;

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

            // ---- soft reset: core is held in reset for the next 2 cycles
            if (soft_rst) begin
                srst_cnt <= 2'd2;
                done <= 1'b0; err_overrun <= 1'b0;
                word_cnt <= 16'd0; sample_cnt <= 32'd0;
                tot_run <= 1'b0; cmp_run <= 1'b0;
                lat_total <= 32'd0; lat_compute <= 32'd0;
            end
        end
    end

    assign irq = irq_en && done;

    wire st_busy  = !core_tready && !core_rst;
    wire st_ready =  core_tready && !core_rst && !push;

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
        if (!s_axi_aresetn) begin
            rvalid <= 1'b0;
            rdata  <= 32'd0;
        end else if (s_axi_arvalid && s_axi_arready) begin
            rvalid <= 1'b1;
            case (s_axi_araddr[7:2])
                R_CTRL:   rdata <= {30'd0, irq_en, 1'b0};
                R_STATUS: rdata <= {28'd0, err_overrun, st_ready, st_busy, done};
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

    // unused inputs (kept so the port list is a complete AXI4-Lite interface)
    wire _unused = &{1'b0, s_axi_awprot, s_axi_arprot, wstrb_q[3:2], wdata_q[31:16]};
endmodule
