// One outstanding 128-bit BL8 operation, with stable bundled-data CDC.
// Both domains share arst_n. Payloads remain held until the return toggle.
// Writes complete after BOTH controller command and write-data acceptance.
// The Gowin controller orders subsequent commands, including read-after-write.
module ddr_request_bridge #(
    parameter integer TIMEOUT_BITS = 20
)(
    input wire pixel_clk, mem_clk, arst_n,
    input wire calibration_ready,
    output wire pixel_calibrated,
    input wire req_valid, req_write,
    output wire req_ready,
    input wire [27:0] req_addr,
    input wire [127:0] req_wdata,
    input wire [15:0] req_wmask,
    output reg rsp_valid,
    output reg [127:0] rsp_data,
    output wire fault,
    input wire cmd_ready, wr_data_rdy,
    output wire cmd_en,
    output wire [2:0] cmd,
    output wire [27:0] addr,
    output wire wr_data_en, wr_data_end,
    output wire [127:0] wr_data,
    output wire [15:0] wr_data_mask,
    input wire [127:0] rd_data,
    input wire rd_data_valid, rd_data_end,
    output wire mem_fault_out
);
    reg request_toggle, response_toggle;
    reg [172:0] request_hold;
    reg [127:0] response_hold;
    reg pixel_busy;
    (* async_reg="true", syn_preserve=1 *) reg [2:0] response_sync;
    (* async_reg="true", syn_preserve=1 *) reg [2:0] request_sync;
    (* async_reg="true", syn_preserve=1 *) reg [2:0] calibrated_sync;
    (* async_reg="true", syn_preserve=1 *) reg [2:0] fault_sync;
    reg response_seen, request_seen;
    reg [1:0] response_settle;
    reg [1:0] request_settle;
    reg mem_fault;
    wire pixel_reset, mem_reset;
    reset_sync u_pixel_reset(.clk(pixel_clk),.async_reset(!arst_n),.reset(pixel_reset));
    reset_sync u_mem_reset(.clk(mem_clk),.async_reset(!arst_n),.reset(mem_reset));
    assign pixel_calibrated = calibrated_sync[2] && !pixel_reset && !fault_sync[2];
    assign fault = fault_sync[2];
    // Same-memory-clock fault output for the native DDR arbiter. `fault`
    // remains synchronized for pixel-domain status and control logic.
    assign mem_fault_out = mem_fault;
    assign req_ready = pixel_calibrated && !pixel_busy;
    always @(posedge pixel_clk) begin
        if (pixel_reset) begin
            request_toggle <= 0; request_hold <= 0; pixel_busy <= 0;
            response_sync <= 0; response_seen <= 0; response_settle <= 0;
            calibrated_sync <= 0; fault_sync <= 0; rsp_valid <= 0; rsp_data <= 0;
        end else begin
            response_sync <= {response_sync[1:0],response_toggle};
            calibrated_sync <= {calibrated_sync[1:0],calibration_ready};
            fault_sync <= {fault_sync[1:0],mem_fault};
            rsp_valid <= 0;
            if (req_valid && req_ready) begin
                request_hold <= {req_write,req_addr,req_wmask,req_wdata};
                request_toggle <= !request_toggle;
                pixel_busy <= 1;
            end
            if (response_sync[2] != response_seen) begin
                if (response_settle == 2) begin
                    rsp_data <= response_hold;
                    rsp_valid <= 1;
                    pixel_busy <= 0;
                    response_seen <= response_sync[2];
                    response_settle <= 0;
                end else response_settle <= response_settle + 1'b1;
            end else response_settle <= 0;
        end
    end
    localparam IDLE=0, WRITE_DATA=1, COMMAND=2, READ_WAIT=3;
    reg [1:0] state;
    reg transaction_write;
    reg [27:0] transaction_addr;
    reg [127:0] transaction_data;
    reg [15:0] transaction_mask;
    reg [TIMEOUT_BITS-1:0] watchdog;
    assign cmd = transaction_write ? 3'b000 : 3'b001;
    assign addr = transaction_addr;
    assign cmd_en = (state == COMMAND) && calibration_ready && !mem_fault;
    assign wr_data_en = (state == WRITE_DATA) && calibration_ready && !mem_fault;
    assign wr_data_end = wr_data_en;
    assign wr_data = transaction_data;
    assign wr_data_mask = transaction_mask;
    always @(posedge mem_clk) begin
        if (mem_reset) begin
            request_sync <= 0; request_seen <= 0; request_settle <= 0;
            response_toggle <= 0; response_hold <= 0;
            state <= IDLE; transaction_write <= 0; transaction_addr <= 0;
            transaction_data <= 0; transaction_mask <= 0; watchdog <= 0; mem_fault <= 0;
        end else begin
            request_sync <= {request_sync[1:0],request_toggle};
            if (state != IDLE) begin
                if (&watchdog) mem_fault <= 1;
                else watchdog <= watchdog + 1'b1;
                if (!calibration_ready) mem_fault <= 1;
            end else watchdog <= 0;
            case (state)
            IDLE: if (request_sync[2] != request_seen && calibration_ready && !mem_fault) begin
                if (request_settle == 2) begin
                    {transaction_write,transaction_addr,transaction_mask,transaction_data} <= request_hold;
                    request_seen <= request_sync[2];
                    request_settle <= 0;
                    // IPUG281 4.4.7: submit command/address before write data.
                    // A controller may withhold wr_data_rdy until this command.
                    state <= COMMAND;
                    // All requests are aligned to a full x16 BL8 transaction.
                    if (request_hold[144 +: 3] != 0) mem_fault <= 1;
                end else request_settle <= request_settle + 1'b1;
            end
            WRITE_DATA: if (wr_data_en && wr_data_rdy) begin
                response_hold <= 0;
                response_toggle <= !response_toggle;
                state <= IDLE;
            end
            COMMAND: if (cmd_en && cmd_ready) begin
                if (transaction_write) begin
                    state <= WRITE_DATA;
                end else state <= READ_WAIT;
            end
            READ_WAIT: if (rd_data_valid) begin
                if (!rd_data_end) mem_fault <= 1;
                response_hold <= rd_data;
                response_toggle <= !response_toggle;
                state <= IDLE;
            end
            endcase
            // A response without a matching read indicates a protocol fault.
            if (rd_data_valid && state != READ_WAIT) mem_fault <= 1;
        end
    end
endmodule
