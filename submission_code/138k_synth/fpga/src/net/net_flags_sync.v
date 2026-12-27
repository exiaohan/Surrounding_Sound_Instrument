// Status-only HCLK -> GTX crossing, with reset in the destination domain.
module net_flags_sync(input clk,input reset,input [1:0] source,output reg [1:0] bits);
(* async_reg="true",syn_preserve=1,syn_keep=1 *) reg [1:0] meta;
always @(posedge clk or posedge reset)begin
 if(reset)begin meta<=0;bits<=0;end
 else begin meta<=source;bits<=meta;end
end
endmodule
