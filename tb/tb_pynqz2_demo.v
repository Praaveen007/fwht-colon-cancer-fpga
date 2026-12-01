// Quick check of the PYNQ-Z2 demo top: press BTN0 a few times, print LEDs.
`timescale 1ns/1ps
module tb_pynqz2_demo;
    reg clk = 0;
    always #4 clk = ~clk;
    reg  [1:0] btn = 2'b00;
    wire [3:0] led;
    wire l4r, l4g, l4b, l5r, l5g, l5b;

    pynqz2_demo_top dut (.sysclk(clk), .btn(btn), .led(led),
        .led4_r(l4r), .led4_g(l4g), .led4_b(l4b),
        .led5_r(l5r), .led5_g(l5g), .led5_b(l5b));
    defparam dut.u_b0.CNT_W = 3;
    defparam dut.u_b1.CNT_W = 3;

    reg [131:0] expected [0:61];
    reg         lab [0:61];
    integer i, errs = 0;
    initial begin
        $readmemh("expected.mem", expected);
        $readmemh("labels.mem", lab);
        repeat (20) @(posedge clk);
        for (i = 0; i < 6; i = i + 1) begin
            btn[0] = 1; repeat (30) @(posedge clk); btn[0] = 0;
            @(negedge l5b);
            repeat (2) @(posedge clk);
            $display("press %0d: LED pred=%0d label=%0d correct=%0d test=%0d  RGB g=%0d r=%0d | golden pred=%0d",
                     i, led[0], led[1], led[2], led[3], l4g, l4r, expected[i][128]);
            if (led[0] !== expected[i][128] || led[1] !== lab[i]) errs = errs + 1;
            repeat (30) @(posedge clk);
        end
        if (errs == 0) $display("BOARD TOP: PASS");
        else           $display("BOARD TOP: FAIL (%0d)", errs);
        $finish;
    end
endmodule
