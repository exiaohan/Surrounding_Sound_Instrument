// Shared pipelined M/S matrix. Q7 width:0=mono,128=unity,256=double.
// One multiply per stereo pair; preserve one headroom bit until caller clips.
module stereo_width_processor #(parameter WIDTH=33)(
 input clk,input resetn,input clear,input input_valid,output input_ready,
 input signed [WIDTH-1:0] input_l,input_r,input [8:0] coefficient,
 output output_valid,input output_ready,
 output reg signed [WIDTH:0] output_l,output_r
);
localparam P=WIDTH+12;
reg [2:0] state;
reg signed [WIDTH:0] sum,difference;
reg [8:0] width_q;
reg signed [P-1:0] product,left_n,right_n;
wire signed [P-1:0] mid_scaled=$signed(sum)<<<7;
assign input_ready=state==0;
assign output_valid=state==4;
function signed [WIDTH:0] rounded;
 input signed [P-1:0] value;
 reg signed [P-1:0] adjusted;
 begin
  // Arithmetic right shift floors negatives. A sign-dependent half-LSB bias
  // gives symmetric nearest rounding with one adder, without abs/neg chains.
  adjusted=value+(value<0 ? 127 : 128);
  rounded=adjusted>>>8;
 end
endfunction
always @(posedge clk)begin
 if(!resetn)begin state<=0;sum<=0;difference<=0;width_q<=128;product<=0;left_n<=0;right_n<=0;output_l<=0;output_r<=0;end
 else if(clear)state<=0;
 else case(state)
  0:if(input_valid)begin
   sum<=$signed({input_l[WIDTH-1],input_l})+$signed({input_r[WIDTH-1],input_r});
   difference<=$signed({input_l[WIDTH-1],input_l})-$signed({input_r[WIDTH-1],input_r});
   width_q<=coefficient;state<=1;
  end
  1:begin product<=difference*$signed({1'b0,width_q});state<=2;end
  2:begin left_n<=mid_scaled+product;right_n<=mid_scaled-product;state<=3;end
  3:begin output_l<=rounded(left_n);output_r<=rounded(right_n);state<=4;end
  4:if(output_ready)state<=0;
 endcase
end
endmodule
