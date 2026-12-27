// MSFA-compatible log2 frequency -> phase increment. One packed base/delta ROM port and a
// pipelined interpolation fit inside the unchanged ten-clock operator slot.
module dx7_frequency #(parameter COMPACT=0,parameter FILE="fpga/src/fm6/frequency_packed.mem")(
 input clk,input start,input signed [31:0] logfreq,output reg [23:0] increment
);
(* syn_romstyle="block_rom" *) reg [49:0] table_data[0:1023];
initial $readmemh(FILE,table_data);
wire [31:0] bounded=logfreq<0?32'd0:logfreq;
wire [9:0] index=bounded[23:14];
reg [49:0] lookup_q;
reg [31:0] base;
reg [13:0] fraction;
reg [4:0] octave0,octave1,octave2;
reg [45:0] product;
reg [31:0] interpolated;
reg [3:0] pending;
wire [31:0] final_sum=base+(product>>14);
always @(posedge clk)begin
 pending<={pending[2:0],start};
 if(start)begin
  lookup_q<=table_data[index];
  fraction<=bounded[13:0];octave0<=bounded[31:24]>19?5'd19:bounded[28:24];
 end
 if(pending[0])begin product<=lookup_q[19:0]*fraction;base<={2'd0,lookup_q[49:20]};octave1<=octave0;end
 if(COMPACT)begin
  if(pending[1])increment<=final_sum>>(20-octave1);
 end else begin
  if(pending[1])begin interpolated<=final_sum;octave2<=octave1;end
  if(pending[2])increment<=interpolated>>(20-octave2);
 end
end
endmodule
