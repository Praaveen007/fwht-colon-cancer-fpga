// -----------------------------------------------------------------------------
// tb_colon_axil_ip.v  -  Self-checking testbench for IP 1 (AXI4-Lite only)
//
//  An AXI4-Lite master BFM (tasks axil_write / axil_read) plays the role of the
//  Zynq PS. It loads every sample through DATA_IN, polls STATUS.DONE, reads the
//  result registers and compares them bit-for-bit with the Python golden model.
//
//  Tests
//    T1  register reset values, VERSION, NGENES
//    T2  all 62 samples (class + both 64-bit scores), with random AW/W/B/R
//        channel delays on a subset ("stress")
//    T3  explicit AW-before-W, W-before-AW and late-BREADY orderings
//    T4  interrupt: irq rises with DONE, falls on W1C
//    T5  SOFT_RESET in the middle of loading and in the middle of computing
//    T6  DATA_IN write while the core is busy (bus stalls, word is not lost)
//    T7  DATA_IN timeout on a second DUT with a short limit (ERR_OVERRUN)
//  Protocol monitors check that BVALID / RVALID / RDATA hold until accepted.
//
//  Run from the mem/ directory (see sim/run_axi_sims.sh). Icarus, XSim, Questa.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module tb_colon_axil_ip;
    localparam NS    = 62;
    localparam NG    = 2000;
    localparam CLK_P = 10;                 // 100 MHz (PS FCLK_CLK0)

    // register offsets
    localparam [7:0] A_CTRL = 8'h00, A_STATUS = 8'h04, A_DATA = 8'h08, A_RESULT = 8'h0C,
                     A_SN_LO = 8'h10, A_SN_HI = 8'h14, A_ST_LO = 8'h18, A_ST_HI = 8'h1C,
                     A_WCNT = 8'h20, A_LATC = 8'h24, A_LATT = 8'h28, A_SCNT = 8'h2C,
                     A_VER = 8'h30, A_NG = 8'h34;

    reg clk = 1'b0, rstn = 1'b0;
    always #(CLK_P/2) clk = ~clk;

    // ---------------- AXI4-Lite master signals
    reg  [7:0]  awaddr = 0;  reg awvalid = 0;
    reg  [31:0] wdata  = 0;  reg [3:0] wstrb = 0; reg wvalid = 0;
    reg         bready = 0;
    reg  [7:0]  araddr = 0;  reg arvalid = 0;
    reg         rready = 0;

    reg         sel = 1'b0;                // 0 = main DUT, 1 = short-timeout DUT
    wire        awready0, wready0, bvalid0, arready0, rvalid0, irq0;
    wire        awready1, wready1, bvalid1, arready1, rvalid1, irq1;
    wire [1:0]  bresp0, rresp0, bresp1, rresp1;
    wire [31:0] rdata0, rdata1;

    wire        awready = sel ? awready1 : awready0;
    wire        wready  = sel ? wready1  : wready0;
    wire        bvalid  = sel ? bvalid1  : bvalid0;
    wire [1:0]  bresp   = sel ? bresp1   : bresp0;
    wire        arready = sel ? arready1 : arready0;
    wire        rvalid  = sel ? rvalid1  : rvalid0;
    wire [1:0]  rresp   = sel ? rresp1   : rresp0;
    wire [31:0] rdata   = sel ? rdata1   : rdata0;

    colon_axil_ip #(.TIMEOUT_W(16)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b000), .s_axi_awvalid(awvalid & ~sel), .s_axi_awready(awready0),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid & ~sel), .s_axi_wready(wready0),
        .s_axi_bresp(bresp0), .s_axi_bvalid(bvalid0), .s_axi_bready(bready & ~sel),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b000), .s_axi_arvalid(arvalid & ~sel), .s_axi_arready(arready0),
        .s_axi_rdata(rdata0), .s_axi_rresp(rresp0), .s_axi_rvalid(rvalid0), .s_axi_rready(rready & ~sel),
        .irq(irq0));

    colon_axil_ip #(.TIMEOUT_W(8)) dut_to (
        .s_axi_aclk(clk), .s_axi_aresetn(rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b000), .s_axi_awvalid(awvalid & sel), .s_axi_awready(awready1),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid & sel), .s_axi_wready(wready1),
        .s_axi_bresp(bresp1), .s_axi_bvalid(bvalid1), .s_axi_bready(bready & sel),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b000), .s_axi_arvalid(arvalid & sel), .s_axi_arready(arready1),
        .s_axi_rdata(rdata1), .s_axi_rresp(rresp1), .s_axi_rvalid(rvalid1), .s_axi_rready(rready & sel),
        .irq(irq1));

    // ---------------- golden data
    reg [15:0]  samples  [0:NS*NG-1];
    reg [0:0]   labels   [0:NS-1];
    reg [0:0]   split    [0:NS-1];
    reg [131:0] expected [0:NS-1];         // {class[3:0], score_n[63:0], score_t[63:0]}

    // ---------------- scoreboard
    integer errs = 0, checks = 0, proto_errs = 0;
    integer mism = 0, tp = 0, tn = 0, fp = 0, fn = 0, tr_n = 0, tr_ok = 0;
    integer n_wr = 0, n_rd = 0;

    task check(input cond, input [8*64-1:0] msg);
        begin
            checks = checks + 1;
            if (!cond) begin
                errs = errs + 1;
                $display("  ** FAIL @%0t: %0s", $time, msg);
            end
        end
    endtask

    // ---------------- protocol monitors (slave must hold VALID and data until READY)
    reg        bvalid_d = 0, bready_d = 0, rvalid_d = 0, rready_d = 0;
    reg [31:0] rdata_d = 0;
    always @(posedge clk) begin
        if (rstn) begin
            if (bvalid_d && !bready_d && !bvalid) proto_errs = proto_errs + 1;
            if (rvalid_d && !rready_d && (!rvalid || rdata !== rdata_d)) proto_errs = proto_errs + 1;
            if (bvalid && bresp !== 2'b00) proto_errs = proto_errs + 1;
            if (rvalid && rresp !== 2'b00) proto_errs = proto_errs + 1;
        end
        bvalid_d <= bvalid; bready_d <= bready;
        rvalid_d <= rvalid; rready_d <= rready; rdata_d <= rdata;
    end

    // ---------------- AXI4-Lite master BFM
    //  Signals are driven on the falling edge and READY/VALID are sampled on the
    //  falling edge, so every handshake completes on the next rising edge.
    integer seed = 32'h0C01_0A11;
    reg     stress = 1'b0;                 // random channel delays when 1
    integer f_aw = -1, f_w = -1, f_b = -1; // >= 0 forces a delay (in cycles)

    function integer rdly(input integer max);
        begin
            rdly = stress ? ({$random(seed)} % (max + 1)) : 0;
        end
    endfunction

    task axil_write(input [7:0] addr, input [31:0] data);
        integer d_aw, d_w, d_b;
        begin
            d_aw = (f_aw >= 0) ? f_aw : rdly(2);
            d_w  = (f_w  >= 0) ? f_w  : rdly(2);
            d_b  = (f_b  >= 0) ? f_b  : rdly(2);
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

    // ---------------- helpers
    reg [31:0] rd, st, lo, hi;
    reg [63:0] hw_sn, hw_st;
    reg        hw_class;
    integer    lat_c, lat_t, lat_c0;

    task send_words(input integer s, input integer g0, input integer g1);
        integer g;
        begin
            for (g = g0; g < g1; g = g + 1)
                axil_write(A_DATA, {16'd0, samples[s*NG + g]});
        end
    endtask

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

    task run_sample(input integer s, input tally);
        begin
            send_words(s, 0, NG);
            wait_done;
            read_result;
            check_result(s, tally);
        end
    endtask

    // ---------------- main
    integer s, n, base;
    initial begin
        $readmemh("samples.mem",  samples);
        $readmemh("labels.mem",   labels);
        $readmemh("split.mem",    split);
        $readmemh("expected.mem", expected);

        repeat (5) @(posedge clk);
        @(negedge clk); rstn = 1'b1;
        repeat (3) @(negedge clk);

        // ---- T1: reset values
        $display("T1  reset values");
        axil_read(A_VER, rd);    check(rd === 32'h434C_0001, "VERSION");
        axil_read(A_NG, rd);     check(rd === NG, "NGENES");
        axil_read(A_STATUS, rd); check(rd === 32'h4, "STATUS after reset (IN_READY only)");
        axil_read(A_CTRL, rd);   check(rd === 32'h0, "CTRL after reset");
        axil_read(A_WCNT, rd);   check(rd === 32'h0, "WORD_CNT after reset");
        axil_read(A_SCNT, rd);   check(rd === 32'h0, "SAMPLE_CNT after reset");
        axil_read(8'h3C, rd);    check(rd === 32'h0, "unmapped register reads 0");

        // ---- T2: all samples
        $display("T2  all %0d samples through DATA_IN", NS);
        lat_c0 = -1;
        for (s = 0; s < NS; s = s + 1) begin
            stress = (s < 3) || (s % 20 == 7);
            // first word, then confirm DONE auto-clear and WORD_CNT
            send_words(s, 0, 1);
            if (s == 1) begin
                axil_read(A_STATUS, rd); check(rd[0] === 1'b0, "DONE auto-clears on first word");
                axil_read(A_WCNT, rd);   check(rd === 32'd1, "WORD_CNT = 1 after first word");
            end
            send_words(s, 1, NG);
            axil_read(A_WCNT, rd);   check(rd === NG, "WORD_CNT = NG after last word");
            axil_read(A_STATUS, rd); check(rd[2:0] === 3'b010, "STATUS = BUSY while computing");
            wait_done;
            read_result;
            check_result(s, 1'b1);
            axil_read(A_SCNT, rd); check(rd === s + 1, "SAMPLE_CNT");
            axil_read(A_LATC, rd); lat_c = rd;
            axil_read(A_LATT, rd); lat_t = rd;
            if (lat_c0 < 0) lat_c0 = lat_c;
            check(lat_c == lat_c0, "LAT_COMPUTE is the same for every sample");
            check(lat_t >= lat_c + NG - 1, "LAT_TOTAL covers the load phase");
            $display("  sample %2d %s label %-6s pred %-6s %s  compute %0d cyc, total %0d cyc%s", s,
                     split[s] ? "TEST " : "train",
                     labels[s][0] ? "TUMOR" : "NORMAL", hw_class ? "TUMOR" : "NORMAL",
                     (hw_class == labels[s][0]) ? "ok   " : "WRONG", lat_c, lat_t,
                     stress ? "  [stress]" : "");
        end
        stress = 1'b0;

        // ---- T3: channel orderings
        $display("T3  AW/W ordering and late BREADY");
        f_aw = 0; f_w = 4; f_b = 0; axil_write(A_CTRL, 32'h2);
        axil_read(A_CTRL, rd); check(rd === 32'h2, "AW before W");
        f_aw = 4; f_w = 0; f_b = 0; axil_write(A_CTRL, 32'h0);
        axil_read(A_CTRL, rd); check(rd === 32'h0, "W before AW");
        f_aw = 0; f_w = 0; f_b = 6; axil_write(A_CTRL, 32'h2);
        axil_read(A_CTRL, rd); check(rd === 32'h2, "late BREADY");
        f_aw = -1; f_w = -1; f_b = -1;
        axil_write(A_CTRL, 32'h0);

        // ---- T4: interrupt
        $display("T4  interrupt");
        axil_write(A_STATUS, 32'h1);                    // W1C DONE
        axil_read(A_STATUS, rd); check(rd[0] === 1'b0, "DONE cleared by W1C");
        axil_write(A_CTRL, 32'h2);                      // IRQ_EN
        check(irq0 === 1'b0, "irq low before result");
        send_words(0, 0, NG);
        n = 0;
        while (!irq0 && n < 100000) begin @(negedge clk); n = n + 1; end
        check(irq0 === 1'b1, "irq rises with DONE");
        read_result; check_result(0, 1'b0);
        axil_write(A_STATUS, 32'h1);
        check(irq0 === 1'b0, "irq falls after W1C");
        axil_write(A_CTRL, 32'h0);

        // ---- T5: soft reset
        $display("T5  soft reset while loading and while computing");
        send_words(5, 0, 700);
        axil_read(A_WCNT, rd);   check(rd === 32'd700, "WORD_CNT = 700 before soft reset");
        axil_write(A_CTRL, 32'h1);
        axil_read(A_WCNT, rd);   check(rd === 32'd0, "WORD_CNT cleared by soft reset");
        axil_read(A_SCNT, rd);   check(rd === 32'd0, "SAMPLE_CNT cleared by soft reset");
        axil_read(A_STATUS, rd); check(rd === 32'h4, "STATUS after soft reset");
        run_sample(9, 1'b0);
        axil_read(A_SCNT, rd);   check(rd === 32'd1, "one result after soft reset");
        send_words(5, 0, NG);
        repeat (3000) @(negedge clk);
        axil_read(A_STATUS, rd); check(rd[1] === 1'b1, "BUSY before soft reset");
        axil_write(A_CTRL, 32'h1);
        repeat (2) @(negedge clk);                      // core is held in reset for 2 cycles
        axil_read(A_STATUS, rd); check(rd === 32'h4, "STATUS after soft reset while computing");
        run_sample(12, 1'b0);

        // ---- T6: write while busy
        $display("T6  DATA_IN write while the core is busy");
        axil_read(A_SCNT, rd); base = rd;
        send_words(3, 0, NG);
        send_words(4, 0, 1);                            // stalls until the core is free
        axil_read(A_SCNT, rd);   check(rd === base + 1, "result of sample 3 produced during the stall");
        read_result; check_result(3, 1'b0);
        axil_read(A_STATUS, rd); check(rd[3] === 1'b0, "no overrun: the word was kept");
        axil_read(A_WCNT, rd);   check(rd === 32'd1, "stalled word became word 1 of the next sample");
        send_words(4, 1, NG);
        wait_done; read_result; check_result(4, 1'b0);

        // ---- T7: DATA_IN timeout (second DUT, limit = 256 cycles)
        $display("T7  DATA_IN timeout / ERR_OVERRUN");
        @(negedge clk); sel = 1'b1; @(negedge clk);
        axil_read(A_VER, rd); check(rd === 32'h434C_0001, "VERSION (DUT 2)");
        send_words(6, 0, NG);
        send_words(7, 0, 1);                            // core busy for ~11.5k cycles -> dropped
        axil_read(A_STATUS, rd); check(rd[3] === 1'b1, "ERR_OVERRUN set");
        wait_done; read_result; check_result(6, 1'b0);
        axil_write(A_STATUS, 32'h8);
        axil_read(A_STATUS, rd); check(rd[3] === 1'b0, "ERR_OVERRUN cleared by W1C");
        run_sample(7, 1'b0);                            // dropped word left no trace
        @(negedge clk); sel = 1'b0; @(negedge clk);

        // ---- summary
        $display("--------------------------------------------------------------");
        $display("IP 1 (AXI4-Lite only)");
        $display("Bit-exact vs golden model (T2)  : %0d / %0d samples match", NS - mism, NS);
        $display("Held-out TEST accuracy          : %0d / %0d  (TP %0d TN %0d FP %0d FN %0d)",
                 tp + tn, tp + tn + fp + fn, tp, tn, fp, fn);
        $display("Train accuracy                  : %0d / %0d", tr_ok, tr_n);
        $display("Compute latency (LAT_COMPUTE)   : %0d cycles = %0d ns @ 100 MHz", lat_c0, lat_c0 * CLK_P);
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
