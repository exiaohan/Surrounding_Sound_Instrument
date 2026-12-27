// Two-stage prefix XOR:16 bits per125MHz cycle, coherent32-bit output.
module gray_count_decode(input clk,input reset,input [31:0] gray,output reg [31:0] binary);
reg [15:0] high,low_gray;
function [15:0] decode;
 input [15:0] g;reg [15:0] p;
 // Parallel prefix tree,not a serial16-XOR recurrence. Latency stays2 clocks.
 begin p=g^(g>>1);p=p^(p>>2);p=p^(p>>4);decode=p^(p>>8);end
endfunction
always @(posedge clk or posedge reset)begin
 if(reset)begin high<=0;low_gray<=0;binary<=0;end
 else begin
  high<=decode(gray[31:16]);low_gray<=gray[15:0];
  binary<={high,decode(low_gray)^{16{high[0]}}};
 end
end
endmodule
