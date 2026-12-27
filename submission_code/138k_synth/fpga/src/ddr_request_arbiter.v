// HCLK arbitration between the existing loader/DMA bridge and piano reads.
// Each input and the DDR CDC mailbox use persistent request/ack toggles.
// Payload and owner remain stable until the synchronized DDR ack is observed.
module ddr_request_arbiter #(parameter SYNC_ACK=1)(
 input clk,input resetn,
 input a_request,input a_write,input [28:0] a_addr,input [255:0] a_data,
 output reg a_ack,output reg [255:0] a_response,
 input b_request,input [28:0] b_addr,
 output reg b_ack,output reg [255:0] b_response,
 output reg request,output reg request_write,output reg [28:0] request_addr,
 output reg [255:0] request_data,input acknowledge,input [255:0] response_data
);
reg [1:0] ack_sync;
reg busy,owner,last_owner,source_toggle;
wire pending_a=a_request!=a_ack;
wire pending_b=b_request!=b_ack;
wire returned_ack=SYNC_ACK ? ack_sync[1] : acknowledge;
always @(posedge clk or negedge resetn) begin
 if(!resetn) begin
  ack_sync<=0;busy<=0;owner<=0;last_owner<=1;source_toggle<=0;
  request<=0;request_write<=0;request_addr<=0;request_data<=0;
  a_ack<=0;b_ack<=0;a_response<=0;b_response<=0;
 end else begin
  ack_sync<={ack_sync[0],acknowledge};
  if(!busy) begin
   if(pending_a && (!pending_b || last_owner)) begin
    busy<=1;owner<=0;source_toggle<=a_request;
    request_write<=a_write;request_addr<=a_addr;request_data<=a_data;request<=!request;
   end else if(pending_b) begin
    busy<=1;owner<=1;source_toggle<=b_request;
    request_write<=0;request_addr<=b_addr;request_data<=0;request<=!request;
   end
  end else if(returned_ack==request) begin
   busy<=0;last_owner<=owner;
   if(owner) begin b_response<=response_data;b_ack<=source_toggle;end
   else begin a_response<=response_data;a_ack<=source_toggle;end
  end
 end
end
endmodule
