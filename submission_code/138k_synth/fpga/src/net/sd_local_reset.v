// Separate physical reset driver for the DDR bridge's100MHz SD endpoint.
module sd_local_reset(input clk,input async_resetn,output resetn);
(* async_reg="true",syn_keep=1,syn_preserve=1 *) reg [2:0] pipe=0;
always @(posedge clk or negedge async_resetn)begin
 if(!async_resetn)pipe<=0;else pipe<={pipe[1:0],1'b1};
end
assign resetn=pipe[2];
endmodule
