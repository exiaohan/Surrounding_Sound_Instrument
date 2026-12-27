`timescale 1ns/1ps
// One-entry bundled-data mailbox. The producer never backpressures the
// audio/DAC path: it holds a copy until acknowledged by the DSP clock.
// At42.335766MHz/960 source clocks and92.8125MHz DSP clocks, a complete
// transfer takes <0.3us versus22.676us between PCM samples.
// Reset of EITHER endpoint clears BOTH handshake halves asynchronously;
// each half releases in its own clock domain. This intentionally discards
// display-only samples during reset, but cannot create a stale/phantom one.
module pcm_cdc (
    input wire src_clk,
    input wire src_reset_n,
    input wire src_valid,
    input wire [31:0] src_l,
    input wire [31:0] src_r,
    input wire src_gap,
    input wire dst_clk,
    input wire dst_reset_n,
    output reg dst_valid,
    output reg [15:0] dst_l,
    output reg [15:0] dst_r,
    output reg dst_gap,
    output reg src_overflow
);
    wire link_reset = !(src_reset_n && dst_reset_n);
    wire src_reset, dst_reset;
    reset_sync u_src_reset(.clk(src_clk),.async_reset(link_reset),.reset(src_reset));
    reset_sync u_dst_reset(.clk(dst_clk),.async_reset(link_reset),.reset(dst_reset));

    reg req_toggle;
    reg ack_toggle;
    reg [15:0] hold_l, hold_r;
    reg hold_gap;
    (* async_reg = "true" *) reg [2:0] req_sync;
    (* async_reg = "true" *) reg [1:0] ack_sync;
    (* async_reg = "true" *) reg [1:0] dst_ready_sync;

    always @(posedge src_clk or posedge src_reset) begin
        if (src_reset) begin
            ack_sync <= 2'b00;
            dst_ready_sync <= 2'b00;
        end else begin
            ack_sync <= {ack_sync[0], ack_toggle};
            dst_ready_sync <= {dst_ready_sync[0], !dst_reset};
        end
    end
    always @(posedge dst_clk or posedge dst_reset) begin
        if (dst_reset)
            req_sync <= 3'b000;
        else
            req_sync <= {req_sync[1:0], req_toggle};
    end

    always @(posedge src_clk or posedge src_reset) begin
        if (src_reset) begin
            req_toggle <= 1'b0;
            hold_l <= 16'd0;
            hold_r <= 16'd0;
            hold_gap <= 1'b0;
            src_overflow <= 1'b0;
        end else if (src_valid && dst_ready_sync[1]) begin
            if (req_toggle == ack_sync[1]) begin
                hold_l <= src_l[31:16];
                hold_r <= src_r[31:16];
                hold_gap <= src_gap;
                req_toggle <= !req_toggle;
            end else begin
                // Diagnostic only: never modifies or stalls source audio.
                src_overflow <= 1'b1;
            end
        end
    end
    always @(posedge dst_clk or posedge dst_reset) begin
        if (dst_reset) begin
            ack_toggle <= 1'b0;
            dst_valid <= 1'b0;
            dst_l <= 16'd0;
            dst_r <= 16'd0;
            dst_gap <= 1'b0;
        end else begin
            dst_valid <= 1'b0;
            dst_gap <= 1'b0;
            if (req_sync[2] != ack_toggle) begin
                // Payload has been stable since BEFORE the request crossed
                // three synchronizer stages, and stays stable until ack
                // returns; the third stage buys a full extra DSP clock of
                // payload routing slack (see the 40 ns max_delay in fm6.sdc).
                dst_l <= hold_l;
                dst_r <= hold_r;
                dst_gap <= hold_gap;
                dst_valid <= 1'b1;
                ack_toggle <= req_sync[2];
            end
        end
    end
endmodule
