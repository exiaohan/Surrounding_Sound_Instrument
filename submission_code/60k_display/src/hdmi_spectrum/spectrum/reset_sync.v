`timescale 1ns/1ps
// Assert asynchronously; release only after three rising edges in this domain.
module reset_sync (
    input wire clk,
    input wire async_reset,
    output wire reset
);
    (* async_reg = "true" *) reg [2:0] reset_pipe /* synthesis syn_preserve = 1 */ = 3'b111;
    always @(posedge clk or posedge async_reset) begin
        if (async_reset) reset_pipe <= 3'b111;
        else reset_pipe <= {reset_pipe[1:0], 1'b0};
    end
    assign reset = reset_pipe[2];
endmodule
