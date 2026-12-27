// Store-and-forward bridge from the ARP reply FIFO to the Gowin MAC TX port.
// The complete frame is collected in the MAC clock domain before tx_valid is
// raised, so the MAC never sees FIFO read-latency gaps within a frame.
module pcm_frame_buffer #(
    parameter integer MAX_FRAME_BYTES = 600
) (
    input wire clk,
    input wire rst_n,
    input wire abort_frame,
    input wire [8:0] s_data,       // {last, data}
    input wire s_valid,
    output wire s_ready,
    output reg [7:0] tx_data,
    output reg tx_valid,
    output reg tx_last,
    input wire tx_ready
);
    localparam integer COUNT_BITS = (MAX_FRAME_BYTES < 2) ? 1 : $clog2(MAX_FRAME_BYTES + 1);
    (* syn_ramstyle="block_ram" *) reg [7:0] frame_mem [0:MAX_FRAME_BYTES-1];
    reg [COUNT_BITS-1:0] rx_count;
    reg [COUNT_BITS-1:0] tx_pos;
    reg [COUNT_BITS-1:0] last_pos;
    reg prefetch;
    reg collecting;
    reg dropping;

    // There is one frame buffer. Do not start another frame while the current
    // one is being transmitted. An oversized frame is drained through EOF.
    assign s_ready = rst_n && !tx_valid && !prefetch;

    // One common read address and one synchronous write port infer native SDP.
    wire read_enable=prefetch || (tx_valid && tx_ready && !tx_last);
    wire [COUNT_BITS-1:0] read_address=prefetch ? {COUNT_BITS{1'b0}} : tx_pos+1'b1;
    always @(posedge clk)begin
        if(read_enable)tx_data<=frame_mem[read_address];
        if(s_valid && s_ready && !dropping && !abort_frame && rx_count<MAX_FRAME_BYTES)
            frame_mem[rx_count]<=s_data[7:0];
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
        end else if(abort_frame) begin
            rx_count<=0;tx_pos<=0;last_pos<=0;prefetch<=0;
            collecting<=0;dropping<=0;tx_valid<=0;tx_last<=0;
        end else begin
            if (prefetch) begin
                prefetch <= 0; tx_valid <= 1;
                tx_last <= (last_pos == 0);
            end
            if (s_valid && s_ready && dropping) begin
                if (s_data[8]) dropping <= 1'b0;
            end else if (s_valid && s_ready) begin
                if (rx_count < MAX_FRAME_BYTES) begin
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
