// Bundled-data request/response mailbox. Payload remains stable until ack.
// Native DDR controller runs on its clk_out; the APB/AHB side runs at 50MHz.
module ddr_command_bridge(
    input clk, input resetn, input init_done,
    input request, input request_write,
    input [28:0] request_addr, input [255:0] request_data,
    output reg acknowledge, output reg [255:0] response_data,
    input cmd_ready, output [2:0] cmd, output cmd_en,
    output reg [28:0] addr,
    input wr_ready, output reg [255:0] wr_data,
    output wr_en, output wr_end,
    input [255:0] rd_data, input rd_valid
);
reg [1:0] req_sync;
reg seen, writing, cmd_sent, data_sent;
reg [1:0] state;
assign cmd=writing ? 3'b000 : 3'b001;
assign cmd_en=state==1 && !cmd_sent && init_done;
assign wr_en=state==1 && writing && !data_sent && init_done;
assign wr_end=wr_en;
always @(posedge clk or negedge resetn) begin
    if(!resetn) begin
        req_sync<=0; seen<=0; acknowledge<=0; state<=0;
        writing<=0; cmd_sent<=0; data_sent<=0;
        addr<=0; wr_data<=0; response_data<=0;
    end else begin
        req_sync<={req_sync[0],request};
        case(state)
        0: if(req_sync[1]!=seen && init_done) begin
            seen<=req_sync[1]; writing<=request_write;
            addr<=request_addr; wr_data<=request_data;
            cmd_sent<=0; data_sent<=0; state<=1;
        end
        1: begin
            if(cmd_en && cmd_ready) cmd_sent<=1;
            if(wr_en && wr_ready) data_sent<=1;
            if(writing && (cmd_sent || (cmd_en && cmd_ready)) &&
                (data_sent || (wr_en && wr_ready))) begin
                acknowledge<=seen; state<=0;
            end else if(!writing && cmd_en && cmd_ready) state<=2;
        end
        2: if(rd_valid) begin
            response_data<=rd_data; acknowledge<=seen; state<=0;
        end
        default: state<=0;
        endcase
    end
end
endmodule
