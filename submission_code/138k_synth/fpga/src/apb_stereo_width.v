module apb_stereo_width(
 input pclk,input presetn,input frame_tick,input psel,input penable,input pwrite,
 input [7:0] paddr,input [3:0] pstrb,input [31:0] pwdata,
 output reg [31:0] prdata,output pready,output pslverr,
 output [143:0] coefficients,output [143:0] pcm_pan_l,pcm_pan_r,pcm_send
);
reg [3:0] selected;
reg [8:0] target[0:15],current[0:15];
reg [8:0] pan_l_target[0:15],pan_r_target[0:15];
(* syn_ramstyle="distributed_ram" *) reg [8:0] send_target[0:15];
reg [8:0] pan_l_current[0:15],pan_r_current[0:15],send_current[0:15];
wire access=psel&&penable;
wire aligned=paddr[1:0]==0;
assign pready=1;
assign pslverr=access&&(!aligned ||
 (pwrite&&(pstrb!=15 || (paddr!=4&&paddr!=8&&paddr!=16&&paddr!=20&&paddr!=24) ||
  (paddr==4&&pwdata>15) || ((paddr==8||paddr==16||paddr==20||paddr==24)&&pwdata>256) ||
  (paddr==8&&selected>14) ||
  ((paddr==16||paddr==20)&&(selected<2||selected>14)) ||
  (paddr==24&&((selected<2)||(selected>14&&selected!=15))))) ||
 (!pwrite&&(paddr!=0&&paddr!=4&&paddr!=8&&paddr!=12&&paddr!=16&&paddr!=20&&paddr!=24&&paddr!=28&&paddr!=32&&paddr!=36&&paddr!=40&&paddr!=44)));
genvar g;generate for(g=0;g<16;g=g+1)begin:w
 assign coefficients[9*g+:9]=current[g];
 assign pcm_pan_l[9*g+:9]=pan_l_current[g];assign pcm_pan_r[9*g+:9]=pan_r_current[g];
 assign pcm_send[9*g+:9]=send_current[g];
end endgenerate
integer i;
always @(posedge pclk)begin
 if(!presetn)begin selected<=0;for(i=0;i<16;i=i+1)begin target[i]<=128;current[i]<=128;pan_l_target[i]<=256;pan_r_target[i]<=256;send_target[i]<=0;pan_l_current[i]<=256;pan_r_current[i]<=256;send_current[i]<=0;end end
 else begin
  if(frame_tick)for(i=0;i<16;i=i+1)begin
   if(current[i]<target[i])current[i]<=current[i]+1'b1;
   else if(current[i]>target[i])current[i]<=current[i]-1'b1;
   if(pan_l_current[i]<pan_l_target[i])pan_l_current[i]<=pan_l_current[i]+1'b1;
   else if(pan_l_current[i]>pan_l_target[i])pan_l_current[i]<=pan_l_current[i]-1'b1;
   if(pan_r_current[i]<pan_r_target[i])pan_r_current[i]<=pan_r_current[i]+1'b1;
   else if(pan_r_current[i]>pan_r_target[i])pan_r_current[i]<=pan_r_current[i]-1'b1;
   if(send_current[i]<send_target[i])send_current[i]<=send_current[i]+1'b1;
   else if(send_current[i]>send_target[i])send_current[i]<=send_current[i]-1'b1;
  end
  if(access&&pwrite&&!pslverr)case(paddr)
   4:selected<=pwdata[3:0];8:target[selected]<=pwdata[8:0];
   16:pan_l_target[selected]<=pwdata[8:0];20:pan_r_target[selected]<=pwdata[8:0];24:send_target[selected]<=pwdata[8:0];
  endcase
 end
end
always @*case(paddr)
 0:prdata=32'h53545731;4:prdata=selected;8:prdata=target[selected];12:prdata=current[selected];
 16:prdata=pan_l_target[selected];20:prdata=pan_r_target[selected];24:prdata=send_target[selected];
 28:prdata=pan_l_current[selected];32:prdata=pan_r_current[selected];36:prdata=send_current[selected];
 40:prdata=32'h50465832;44:prdata=32'h50465832;default:prdata=0;
endcase
endmodule
