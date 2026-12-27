`timescale 1ns/1ns
// Fixed-width note bars anchored to real key centers; keyboard geometry stays
// in the separate keyboard map. {valid[11], shade[10:9], group[8:7], lane[6:0]}.
module piano_bar_rom #(
    parameter INIT_FILE = "piano_bar_map.mem"
)(
    input wire clk,
    input wire [10:0] addr,
    output reg [15:0] data
);
    reg [15:0] mem [0:2047];
    initial $readmemh(INIT_FILE, mem);
    always @(posedge clk) data <= mem[addr];
endmodule
