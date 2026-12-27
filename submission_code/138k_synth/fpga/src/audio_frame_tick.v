// Registered common tick: DDS arithmetic ends at this register, rather than
// propagating through the PCM descriptor address and FM scheduling logic.
module audio_frame_tick(
 input clk,input resetn,input enable,output reg tick
);
reg [25:0] phase;
wire [26:0] next_phase={1'b0,phase}+27'd44100;
wire carry=next_phase>=27'd50000000;
always @(posedge clk) begin
 if(!resetn || !enable) begin phase<=0;tick<=0;end
 else begin
  phase<=carry ? next_phase-27'd50000000 : next_phase;
  tick<=carry;
 end
end
endmodule
