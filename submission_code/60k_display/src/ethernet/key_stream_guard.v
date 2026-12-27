// Keep keyboard metadata through short PCM playout underruns. A sustained
// inactive stream clears the published keys after GRACE_CYCLES sys_clk edges.
// Key-map changes are forwarded immediately, including note-off updates while
// playout is inactive; the watchdog itself is driven only by stream_active.
module key_stream_guard #(
    parameter integer GRACE_CYCLES = 2500000 // 50 ms at 50 MHz
) (
    input  wire         clk,
    input  wire         reset,
    input  wire         stream_active,
    input  wire [127:0] key_bits,
    output reg  [127:0] guarded_key_bits
);
    localparam integer COUNT_WIDTH = (GRACE_CYCLES < 2) ? 1 : $clog2(GRACE_CYCLES);
    reg [COUNT_WIDTH-1:0] idle_count;
    reg stream_seen;
    reg [127:0] previous_key_bits;

    always @(posedge clk) begin
        if (reset) begin
            idle_count <= 0;
            stream_seen <= 1'b0;
            previous_key_bits <= 0;
            guarded_key_bits <= 0;
        end else begin
            // key_bits changes only after a complete, validated PCM1 key
            // update has crossed into this clock domain. Do not debounce it:
            // note-off must be visible on the next clock edge.
            if (key_bits != previous_key_bits) begin
                guarded_key_bits <= key_bits;
                previous_key_bits <= key_bits;
            end

            if (stream_active) begin
                stream_seen <= 1'b1;
                idle_count <= 0;
                guarded_key_bits <= key_bits;
                previous_key_bits <= key_bits;
            end else if (!stream_seen) begin
                idle_count <= 0;
            end else if (idle_count >= GRACE_CYCLES-1) begin
                idle_count <= GRACE_CYCLES-1;
                guarded_key_bits <= 0;
            end else begin
                idle_count <= idle_count + 1'b1;
            end
        end
    end
endmodule
