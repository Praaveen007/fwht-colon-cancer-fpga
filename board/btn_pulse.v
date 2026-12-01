// Button synchroniser + debouncer, one-clock pulse on press.
`timescale 1ns/1ps
module btn_pulse #(
    parameter CNT_W = 21               // 2^21 / 125 MHz ~ 16.8 ms
)(
    input  wire clk,
    input  wire btn,
    output reg  level,
    output reg  pulse
);
    reg [1:0]       sync = 2'b00;
    reg [CNT_W-1:0] cnt  = {CNT_W{1'b0}};
    initial begin level = 1'b0; pulse = 1'b0; end

    always @(posedge clk) begin
        sync  <= {sync[0], btn};
        pulse <= 1'b0;
        if (sync[1] == level) begin
            cnt <= 0;
        end else begin
            cnt <= cnt + 1'b1;
            if (&cnt) begin
                level <= sync[1];
                pulse <= sync[1];      // rising edge only
            end
        end
    end
endmodule
