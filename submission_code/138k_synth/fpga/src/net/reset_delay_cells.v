// Opaque SD IP has both50/100MHz consumers of one native-phase reset.
// Keep that phase and add physical delay to protect100MHz removal.
// Each even chain is logically transparent; all endpoints remain STA checked.
module reset_delay_cells(input resetn_in,output resetn_out);
(* syn_keep=1 *) wire [8:0] tap;
assign tap[0]=resetn_in;assign resetn_out=tap[8];
genvar i;
generate for(i=0;i<8;i=i+1)begin:g
 (* syn_keep=1,syn_preserve=1 *) LUT4 #(.INIT(16'h5555)) delay_cell(
  .I0(tap[i]),.I1(1'b0),.I2(1'b0),.I3(1'b0),.F(tap[i+1]));
end endgenerate
endmodule
