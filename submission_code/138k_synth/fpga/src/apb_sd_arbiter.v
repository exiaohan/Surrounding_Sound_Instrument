// Two APB masters share the official SD Host. Forward SETUP immediately while
// idle, then lock the selected master through ACCESS and slave wait states.
// CPU-only traffic retains its original APB timing (no added SETUP/wait cycle).
// A waiting master already in ACCESS still receives a physical SETUP first.
module apb_sd_arbiter(
    input clk,input resetn,input bypass,
    input csel,input cen,input cwrite,input [7:0] caddr,
    input [31:0] cwdata,input [3:0] cstrb,
    output [31:0] crdata,output cready,output cerr,
    input dsel,input den,input [7:0] daddr,
    output [31:0] drdata,output dready,output derr,
    output psel,output penable,output pwrite,output [7:0] paddr,
    output [31:0] pwdata,output [3:0] pstrb,
    input [31:0] prdata,input pready,input pslverr
);
reg [1:0] owner;
reg last_cpu;
wire [1:0] choice=csel && (!dsel || !last_cpu) ? 2'd1 : dsel ? 2'd2 : 2'd0;
wire [1:0] route=bypass ? 2'd1 : owner==0 ? choice : owner;
wire selected=route==1 ? csel : route==2 ? dsel : 1'b0;
assign psel=selected;
assign penable=bypass ? cen : selected && owner!=0 && (route==1 ? cen : den);
assign paddr=route==1 ? caddr : daddr;
assign pwrite=route==1 && cwrite;
assign pwdata=cwdata;
assign pstrb=route==1 ? cstrb : 4'hf;
assign crdata=prdata;
assign drdata=prdata;
assign cready=bypass ? pready : owner==1 && csel && cen && pready;
assign dready=!bypass && owner==2 && dsel && den && pready;
assign cerr=bypass ? pslverr : cready && pslverr;
assign derr=dready && pslverr;
always @(posedge clk or negedge resetn) begin
    if(!resetn) begin owner<=0;last_cpu<=0;end
    else if(bypass) owner<=0;
    else if(owner==0) begin
        owner<=choice;
    end
    else if(!selected || (penable && pready)) begin
        last_cpu<=owner==1;owner<=0;
    end
end
endmodule
