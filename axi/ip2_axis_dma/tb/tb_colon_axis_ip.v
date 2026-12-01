// -----------------------------------------------------------------------------
// tb_colon_axis_ip.v  -  Self-checking testbench for IP 2 (AXI4-Stream + AXI4-Lite)
//
//  An AXI4-Stream master (task send_packet) plays the role of the AXI DMA MM2S
//  channel; an AXI4-Lite master BFM plays the role of the Zynq PS. Results are
//  compared bit-for-bit with the Python golden model.
//
//  Tests
//    S1  register reset values, VERSION, NGENES
//    S2  all 62 samples: continuous TVALID (DMA-like) and random TVALID gaps
//    S3  three packets back to back while results are read over AXI4-Lite
//    S4  short packets (700, 1999 and 1 words)        -> ERR_SHORT, no result
//    S5  long packets (2100 and 2001 words)           -> ERR_LONG, extra dropped
//    S6  interrupt
//    S7  SOFT_RESET in the middle of a packet and in the middle of computing
//    S8  FRAME_CLR after a stream source stopped without TLAST
//  Junk is driven on TDATA[31:16] to prove only the low 16 bits are used.
//  Protocol monitors check that BVALID / RVALID / RDATA hold until accepted.
//
//  Run from the mem/ directory (see sim/run_axi_sims.sh). Icarus, XSim, Questa.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module tb_colon_axis_ip;
    localparam NS    = 62;
    localparam NG    = 2000;
    localparam CLK_P = 10;                 // 100 MHz (PS FCLK_CLK0)

    localparam [7:0] A_CTRL = 8'h00, A_STATUS = 8'h04, A_RESULT = 8'h0C,
                     A_SN_LO = 8'h10, A_SN_HI = 8'h14, A_ST_LO = 8'h18, A_ST_HI = 8'h1C,
                     A_WCNT = 8'h20, A_LATC = 8'h24, A_LATT = 8'h28, A_SCNT = 8'h2C,
                     A_VER = 8'h30, A_NG = 8'h34;

    reg clk = 1'b0, rstn = 1'b0;
    always #(CLK_P/2) clk = ~clk;

    // ---------------- AXI4-Stream master signals
    reg  [31:0] tdata = 0;  reg tvalid = 0;  reg tlast = 0;
    wire        tready;

    // ---------------- AXI4-Lite master signals
    reg  [7:0]  awaddr = 0;  reg awvalid = 0;
    reg  [31:0] wdata  = 0;  reg [3:0] wstrb = 0; reg wvalid = 0;
    reg         bready = 0;
    reg  [7:0]  araddr = 0;  reg arvalid = 0;
    reg         rready = 0;
    wire        awready, wready, bvalid, arready, rvalid, irq;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;

    colon_axis_ip dut (
        .aclk(clk), .aresetn(rstn),
        .s_axis_tdata(tdata), .s_axis_tvalid(tvalid), .s_axis_tready(tready), .s_axis_tlast(tlast),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b000), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b000), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .irq(irq));

    // ---------------- golden data
    reg [15:0]  samples  [0:NS*NG-1];
    reg [0:0]   labels   [0:NS-1];
    reg [0:0]   split    [0:NS-1];
    reg [131:0] expected [0:NS-1];         // {class[3:0], score_n[63:0], score_t[63:0]}

    // ---------------- scoreboard
    integer errs = 0, checks = 0, proto_errs = 0;
    integer mism = 0, tp = 0, tn = 0, fp = 0, fn = 0, tr_n = 0, tr_ok = 0;
    integer n_wr = 0, n_rd = 0, n_beats = 0, n_pkts = 0;

    task check(input cond, input [8*64-1:0] msg);
        begin
            checks = checks + 1;
            if (!cond) begin
                errs = errs + 1;
                $display("  ** FAIL @%0t: %0s", $time, msg);
            end
        end
    endtask

    // ---------------- protocol monitors
    reg        bvalid_d = 0, bready_d = 0, rvalid_d = 0, rready_d = 0;
    reg [31:0] rdata_d = 0;
    always @(posedge clk) begin
        if (rstn) begin
            if (bvalid_d && !bready_d && !bvalid) proto_errs = proto_errs + 1;
            if (rvalid_d && !rready_d && (!rvalid || rdata !== rdata_d)) proto_errs = proto_errs + 1;
            if (bvalid && bresp !== 2'b00) proto_errs = proto_errs + 1;
            if (rvalid && rresp !== 2'b00) proto_errs = proto_errs + 1;
            if (tvalid && tready) n_beats = n_beats + 1;
        end
        bvalid_d <= bvalid; bready_d <= bready;
        rvalid_d <= rvalid; rready_d <= rready; rdata_d <= rdata;
    end

    // ---------------- AXI4-Lite master BFM (drive and sample on the falling edge)
    integer seed = 32'h0C01_0A22, sseed = 32'h5EED_0001;
    reg     stress = 1'b0;

    function integer rdly(input integer max);
        begin
            rdly = stress ? ({$random(seed)} % (max + 1)) : 0;
        end
    endfunction

    task axil_write(input [7:0] addr, input [31:0] data);
        integer d_aw, d_w, d_b;
        begin
            d_aw = rdly(2); d_w = rdly(2); d_b = rdly(2);
            n_wr = n_wr + 1;
            fork
                begin
                    repeat (d_aw) @(negedge clk);
                    awaddr = addr; awvalid = 1'b1;
                    while (!awready) @(negedge clk);
                    @(negedge clk); awvalid = 1'b0;
                end
                begin
                    repeat (d_w) @(negedge clk);
                    wdata = data; wstrb = 4'hF; wvalid = 1'b1;
                    while (!wready) @(negedge clk);
                    @(negedge clk); wvalid = 1'b0;
                end
                begin
                    repeat (d_b) @(negedge clk);
                    bready = 1'b1;
                    while (!bvalid) @(negedge clk);
                    @(negedge clk); bready = 1'b0;
                end
            join
        end
    endtask

    task axil_read(input [7:0] addr, output [31:0] data);
        integer d_r;
        begin
            d_r = rdly(2);
            n_rd = n_rd + 1;
            araddr = addr; arvalid = 1'b1;
            while (!arready) @(negedge clk);
            @(negedge clk); arvalid = 1'b0;
            repeat (d_r) @(negedge clk);
            rready = 1'b1;
            while (!rvalid) @(negedge clk);
            data = rdata;
            @(negedge clk); rready = 1'b0;
        end
    endtask

    // ---------------- AXI4-Stream master (the DMA's job on the board)
    //  len      : number of words to send (taken from sample s, wrapping)
    //  with_last: assert TLAST on the final word
    //  gap_pct  : chance (in %) of an idle cycle before each word
    task send_packet(input integer s, input integer len, input with_last, input integer gap_pct);
        integer g;
        begin
            g = 0;
            n_pkts = n_pkts + 1;
            while (g < len) begin
                if (gap_pct > 0 && ({$random(sseed)} % 100) < gap_pct) begin
                    tvalid = 1'b0; tlast = 1'b0;
                    @(negedge clk);
                end else begin
                    tdata  = {$random(sseed), samples[s*NG + (g % NG)]};   // junk in [31:16]
                    tlast  = with_last && (g == len - 1);
                    tvalid = 1'b1;
                    while (!tready) @(negedge clk);     // TVALID held until accepted
                    @(negedge clk);
                    g = g + 1;
                end
            end
            tvalid = 1'b0; tlast = 1'b0;
        end
    endtask

    // ---------------- helpers
    reg [31:0] rd, st, lo, hi, sc;
    reg [63:0] hw_sn, hw_st;
    reg        hw_class;
    integer    lat_c, lat_t, lat_c0;

    task wait_done;
        integer polls;
        begin
            polls = 0;
            axil_read(A_STATUS, st);
            while (!st[0]) begin
                repeat (50) @(negedge clk);
                axil_read(A_STATUS, st);
                polls = polls + 1;
                if (polls > 2000) begin
                    $display("  ** TIMEOUT waiting for STATUS.DONE"); $finish;
                end
            end
        end
    endtask

    task wait_scnt(input integer target);
        integer polls;
        begin
            polls = 0;
            axil_read(A_SCNT, sc);
            while (sc < target) begin
                repeat (50) @(negedge clk);
                axil_read(A_SCNT, sc);
                polls = polls + 1;
                if (polls > 4000) begin
                    $display("  ** TIMEOUT waiting for SAMPLE_CNT"); $finish;
                end
            end
        end
    endtask

    task read_result;
        begin
            axil_read(A_RESULT, rd); hw_class = rd[0];
            axil_read(A_SN_LO, lo); axil_read(A_SN_HI, hi); hw_sn = {hi, lo};
            axil_read(A_ST_LO, lo); axil_read(A_ST_HI, hi); hw_st = {hi, lo};
        end
    endtask

    task check_result(input integer s, input tally);
        reg ok;
        begin
            ok = (hw_class === expected[s][128]) &&
                 (hw_sn === expected[s][127:64]) && (hw_st === expected[s][63:0]);
            check(ok, "result registers differ from golden model");
            if (!ok) begin
                mism = mism + 1;
                $display("     sample %0d: hw (%0d, %h, %h) golden (%0d, %h, %h)", s,
                         hw_class, hw_sn, hw_st, expected[s][128], expected[s][127:64], expected[s][63:0]);
            end
            if (tally) begin
                if (split[s]) begin
                    case ({hw_class, labels[s][0]})
                        2'b11: tp = tp + 1;
                        2'b00: tn = tn + 1;
                        2'b10: fp = fp + 1;
                        2'b01: fn = fn + 1;
                    endcase
                end else begin
                    tr_n = tr_n + 1;
                    if (hw_class == labels[s][0]) tr_ok = tr_ok + 1;
                end
            end
        end
    endtask

    task run_sample(input integer s);
        begin
            send_packet(s, NG, 1'b1, 0);
            wait_done;
            read_result;
            check_result(s, 1'b0);
        end
    endtask

    // ---------------- main
    integer s, n, base, gap;
    initial begin
        $readmemh("samples.mem",  samples);
        $readmemh("labels.mem",   labels);
        $readmemh("split.mem",    split);
        $readmemh("expected.mem", expected);

        repeat (5) @(posedge clk);
        @(negedge clk); rstn = 1'b1;
        repeat (3) @(negedge clk);

        // ---- S1: reset values
        $display("S1  reset values");
        axil_read(A_VER, rd);    check(rd === 32'h434C_0002, "VERSION");
        axil_read(A_NG, rd);     check(rd === NG, "NGENES");
        axil_read(A_STATUS, rd); check(rd === 32'h4, "STATUS after reset (IN_READY only)");
        axil_read(A_CTRL, rd);   check(rd === 32'h0, "CTRL after reset");
        axil_read(A_WCNT, rd);   check(rd === 32'h0, "WORD_CNT after reset");
        axil_read(A_SCNT, rd);   check(rd === 32'h0, "SAMPLE_CNT after reset");

        // ---- S2: all samples
        $display("S2  all %0d samples as AXI4-Stream packets", NS);
        lat_c0 = -1;
        for (s = 0; s < NS; s = s + 1) begin
            stress = (s < 3) || (s % 20 == 7);
            gap    = stress ? 30 : 0;
            send_packet(s, NG, 1'b1, gap);
            axil_read(A_WCNT, rd);   check(rd === NG, "WORD_CNT = NG after TLAST");
            axil_read(A_STATUS, rd); check(rd === 32'h2, "STATUS = BUSY only while computing");
            wait_done;
            read_result;
            check_result(s, 1'b1);
            axil_read(A_SCNT, rd); check(rd === s + 1, "SAMPLE_CNT");
            axil_read(A_LATC, rd); lat_c = rd;
            axil_read(A_LATT, rd); lat_t = rd;
            if (lat_c0 < 0) lat_c0 = lat_c;
            check(lat_c == lat_c0, "LAT_COMPUTE is the same for every sample");
            if (gap == 0) check(lat_t == lat_c + NG - 1, "one word per cycle when TVALID is continuous");
            else          check(lat_t >  lat_c + NG - 1, "LAT_TOTAL grows with TVALID gaps");
            $display("  sample %2d %s label %-6s pred %-6s %s  compute %0d cyc, total %0d cyc%s", s,
                     split[s] ? "TEST " : "train",
                     labels[s][0] ? "TUMOR" : "NORMAL", hw_class ? "TUMOR" : "NORMAL",
                     (hw_class == labels[s][0]) ? "ok   " : "WRONG", lat_c, lat_t,
                     stress ? "  [gaps + stress]" : "");
        end
        stress = 1'b0;

        // ---- S3: back-to-back packets, results read concurrently
        $display("S3  three packets back to back");
        axil_read(A_SCNT, rd); base = rd;
        fork
            begin
                send_packet(20, NG, 1'b1, 0);
                send_packet(21, NG, 1'b1, 0);
                send_packet(22, NG, 1'b1, 0);
            end
            begin
                wait_scnt(base + 1); read_result; check_result(20, 1'b0);
                wait_scnt(base + 2); read_result; check_result(21, 1'b0);
                wait_scnt(base + 3); read_result; check_result(22, 1'b0);
            end
        join
        axil_read(A_SCNT, rd);   check(rd === base + 3, "three results from three packets");
        axil_read(A_STATUS, rd); check(rd[6:4] === 3'b000, "no framing errors so far");

        // ---- S4: short packets
        $display("S4  short packets");
        axil_read(A_SCNT, rd); base = rd;
        send_packet(5, 700, 1'b1, 0);
        repeat (3) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd === 32'h14, "ERR_SHORT set, input ready again");
        axil_read(A_WCNT, rd);   check(rd === 32'd0, "partial sample discarded");
        run_sample(9);
        axil_read(A_SCNT, rd);   check(rd === base + 1, "short packet produced no result");
        axil_write(A_STATUS, 32'h10);
        axil_read(A_STATUS, rd); check(rd[4] === 1'b0, "ERR_SHORT cleared by W1C");
        send_packet(5, NG - 1, 1'b1, 0);                // one word short
        repeat (3) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd[4] === 1'b1, "ERR_SHORT for NG-1 words");
        send_packet(5, 1, 1'b1, 0);                     // single-word packet
        repeat (3) @(negedge clk);
        axil_read(A_WCNT, rd);   check(rd === 32'd0, "single-word packet discarded");
        run_sample(10);
        axil_read(A_SCNT, rd);   check(rd === base + 2, "two results after three short packets");
        axil_write(A_STATUS, 32'h10);

        // ---- S5: long packets
        $display("S5  long packets");
        send_packet(6, NG + 100, 1'b1, 0);
        axil_read(A_STATUS, rd); check(rd[5] === 1'b1, "ERR_LONG set");
        check(rd[6] === 1'b0, "drain finished at TLAST");
        send_packet(7, NG, 1'b1, 0);                    // waits for the core, then loads
        read_result; check_result(6, 1'b0);             // first NG words were classified
        wait_done; read_result; check_result(7, 1'b0);  // next packet is intact
        axil_write(A_STATUS, 32'h20);
        axil_read(A_STATUS, rd); check(rd[5] === 1'b0, "ERR_LONG cleared by W1C");
        send_packet(8, NG + 1, 1'b1, 0);                // one word long
        axil_read(A_STATUS, rd); check(rd[5] === 1'b1, "ERR_LONG for NG+1 words");
        wait_done; read_result; check_result(8, 1'b0);
        axil_write(A_STATUS, 32'h20);
        run_sample(11);

        // ---- S6: interrupt
        $display("S6  interrupt");
        axil_write(A_STATUS, 32'h1);
        axil_write(A_CTRL, 32'h2);
        check(irq === 1'b0, "irq low before result");
        send_packet(0, NG, 1'b1, 0);
        n = 0;
        while (!irq && n < 100000) begin @(negedge clk); n = n + 1; end
        check(irq === 1'b1, "irq rises with DONE");
        read_result; check_result(0, 1'b0);
        axil_write(A_STATUS, 32'h1);
        check(irq === 1'b0, "irq falls after W1C");
        axil_write(A_CTRL, 32'h0);

        // ---- S7: soft reset
        $display("S7  soft reset mid-packet and mid-compute");
        fork
            send_packet(5, NG, 1'b1, 0);
            begin
                repeat (600) @(negedge clk);
                axil_write(A_CTRL, 32'h1);
                axil_read(A_STATUS, rd); check(rd[6] === 1'b1, "rest of the packet is being drained");
            end
        join
        repeat (3) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd === 32'h4, "idle and aligned after the drained packet");
        axil_read(A_WCNT, rd);   check(rd === 32'd0, "WORD_CNT cleared by soft reset");
        axil_read(A_SCNT, rd);   check(rd === 32'd0, "SAMPLE_CNT cleared by soft reset");
        run_sample(12);
        send_packet(5, NG, 1'b1, 0);
        repeat (3000) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd[1] === 1'b1, "BUSY before soft reset");
        axil_write(A_CTRL, 32'h1);
        repeat (2) @(negedge clk);                      // core is held in reset for 2 cycles
        axil_read(A_STATUS, rd); check(rd === 32'h4, "STATUS after soft reset while computing");
        run_sample(13);

        // ---- S8: stream source stops without TLAST
        $display("S8  FRAME_CLR after a source died mid-packet");
        send_packet(5, 500, 1'b0, 0);                   // no TLAST, then silence
        axil_read(A_WCNT, rd);   check(rd === 32'd500, "500 words waiting, no TLAST");
        axil_write(A_CTRL, 32'h1);                      // plain soft reset -> waits for TLAST
        repeat (2) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd[6] === 1'b1, "DRAINING after plain soft reset");
        axil_write(A_CTRL, 32'h5);                      // SOFT_RESET + FRAME_CLR
        repeat (2) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd === 32'h4, "FRAME_CLR returns to idle");
        run_sample(14);

        // ---- summary
        $display("--------------------------------------------------------------");
        $display("IP 2 (AXI4-Stream in, AXI4-Lite result)");
        $display("Bit-exact vs golden model (S2)  : %0d / %0d samples match", NS - mism, NS);
        $display("Held-out TEST accuracy          : %0d / %0d  (TP %0d TN %0d FP %0d FN %0d)",
                 tp + tn, tp + tn + fp + fn, tp, tn, fp, fn);
        $display("Train accuracy                  : %0d / %0d", tr_ok, tr_n);
        $display("Compute latency (LAT_COMPUTE)   : %0d cycles = %0d ns @ 100 MHz", lat_c0, lat_c0 * CLK_P);
        $display("Packet latency, continuous data : %0d cycles = %0d ns @ 100 MHz",
                 lat_c0 + NG - 1, (lat_c0 + NG - 1) * CLK_P);
        $display("Stream                          : %0d packets, %0d words accepted", n_pkts, n_beats);
        $display("AXI4-Lite transactions          : %0d writes, %0d reads", n_wr, n_rd);
        $display("Checks                          : %0d run, %0d failed", checks, errs);
        $display("Protocol monitor violations     : %0d", proto_errs);
        if (errs == 0 && proto_errs == 0) $display("RESULT: PASS");
        else                              $display("RESULT: FAIL");
        $finish;
    end

    // global watchdog
    initial begin
        #(64'd60_000_000_000);
        $display("RESULT: FAIL (global timeout)");
        $finish;
    end
endmodule
