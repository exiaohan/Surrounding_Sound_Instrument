// The two measured hold tables share one read port; the high address bit
// selects attack. Read at sub7, consume at sub8; no envelope-frame delay.
module egs_static_rom_sync #(
 parameter FILE="src/fm6/egs_static_packed.mem"
)(input clk,input [7:0] addr,output reg [21:0] count);
(* syn_romstyle="block_rom" *) reg [21:0] table_data[0:255];
initial $readmemh(FILE,table_data);
always @(posedge clk)count<=table_data[addr];
endmodule
