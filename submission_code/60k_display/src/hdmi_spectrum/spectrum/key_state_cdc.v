`timescale 1ns/1ns
//=============================================================================
//  key_state_cdc.v --- stable snapshot into a destination clock domain
//
//  The source publishes an 88-bit keyboard bitmap by default
//  (bit n-21 = note n down, notes 21..108) into three words and then
//  flips a toggle.  The display captures the three words a few pixel clocks
//  after the synchronized toggle changes, so no key edge can be lost or
//  torn: the bitmap is a *level*, every capture is a complete snapshot, and a
//  dropped or repeated publish self-corrects on the next one.
//
//  Protocol: publish data and toggle together, then hold the complete bundle
//  stable until the next publish. The receiver takes two synchronizer and six
//  settling clocks before capture; bus delays are bounded explicitly in SDC.
//  PAYLOAD_BITS=96 also retains the complete third word for monitor counters.
//=============================================================================
module key_state_cdc #(
    parameter integer PAYLOAD_BITS = 88
) (
    input  wire        src_toggle,        // flips on every publish
    input  wire [31:0] src_bits0,         // notes 21..52
    input  wire [31:0] src_bits1,         // notes 53..84
    input  wire [31:0] src_bits2,         // notes 85..108 (bits 23:0)

    input  wire        dst_clk,
    input  wire        dst_reset_n,
    output reg [127:0] dst_bits          // lanes 88..127 unused (kept 0)
);
    (* async_reg = "true" *) reg [1:0] tgl_sync;
    reg        tgl_seen;
    reg  [3:0] wait_cnt;
    localparam [127:0] PAYLOAD_MASK = (128'hffffffffffffffffffffffffffffffff >> (128-PAYLOAD_BITS));

    always @(posedge dst_clk or negedge dst_reset_n) begin
        if (!dst_reset_n) begin
            tgl_sync <= 2'b00;
            tgl_seen <= 1'b0;
            wait_cnt <= 4'd0;
            dst_bits <= 128'd0;
        end else begin
            tgl_sync <= {tgl_sync[0], src_toggle};
            if (wait_cnt != 4'd0) begin
                wait_cnt <= wait_cnt - 4'd1;
                if (wait_cnt == 4'd1) begin
                    dst_bits <= {32'd0, src_bits2, src_bits1, src_bits0} & PAYLOAD_MASK;
                    tgl_seen <= tgl_sync[1];
                end
            end else if (tgl_sync[1] != tgl_seen) begin
                wait_cnt <= 4'd6;
            end
        end
    end
endmodule
