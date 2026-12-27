// Store-and-forward bridge from the ARP reply FIFO to the Gowin MAC TX port.
// The complete frame is collected in the MAC clock domain before tx_valid is
// raised, so the MAC never sees FIFO read-latency gaps within a frame.
module mac_tx_frame #(
    parameter integer MAX_FRAME_BYTES = 64
) (
    input wire clk,
    input wire rst_n,
    input wire [8:0] s_data,       // {last, data}
    input wire s_valid,
    output wire s_ready,
    output reg [7:0] tx_data,
    output reg tx_valid,
    output reg tx_last,
    input wire tx_ready
);
    localparam integer COUNT_BITS = (MAX_FRAME_BYTES < 2) ? 1 : $clog2(MAX_FRAME_BYTES + 1);
    reg [7:0] frame_mem [0:MAX_FRAME_BYTES-1];
    reg [COUNT_BITS-1:0] rx_count;
    reg [COUNT_BITS-1:0] tx_pos;
    reg [COUNT_BITS-1:0] last_pos;
    reg prefetch;
    reg collecting;
    reg dropping;

    // There is one frame buffer. Do not start another frame while the current
    // one is being transmitted. An oversized frame is drained through EOF.
    assign s_ready = rst_n && !tx_valid && !prefetch;

    // Registered buffer read isolates the MAC CRC/control cone from the
    // 64:1 frame-buffer mux. Prefetch guarantees the first byte is ready.
    always @(posedge clk) begin
        if (prefetch) tx_data <= frame_mem[0];
        else if (tx_valid && tx_ready && !tx_last)
            tx_data <= frame_mem[tx_pos + 1'b1];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_count <= 0;
            tx_pos <= 0;
            last_pos <= 0;
            prefetch <= 0;
            tx_last <= 0;
            collecting <= 1'b0;
            dropping <= 1'b0;
            tx_valid <= 1'b0;
        end else begin
            if (prefetch) begin
                prefetch <= 0; tx_valid <= 1;
                tx_last <= (last_pos == 0);
            end
            if (s_valid && s_ready && dropping) begin
                if (s_data[8]) dropping <= 1'b0;
            end else if (s_valid && s_ready) begin
                if (rx_count < MAX_FRAME_BYTES) begin
                    frame_mem[rx_count] <= s_data[7:0];
                    rx_count <= rx_count + 1'b1;
                    collecting <= !s_data[8];
                    if (s_data[8]) begin
                        last_pos <= rx_count;
                        tx_pos <= 0;
                        prefetch <= 1'b1;
                    end
                end else begin
                    // This byte exceeds capacity. Abandon the partial frame,
                    // then consume/discard until its EOF before resyncing.
                    rx_count <= 0;
                    collecting <= 1'b0;
                    dropping <= !s_data[8];
                end
            end

            if (tx_valid && tx_ready) begin
                if (tx_last) begin
                    tx_valid <= 1'b0;
                    tx_last <= 1'b0;
                    rx_count <= 0;
                    tx_pos <= 0;
                end else begin
                    tx_pos <= tx_pos + 1'b1;
                    tx_last <= (tx_pos + 1'b1 == last_pos);
                end
            end
        end
    end
endmodule
