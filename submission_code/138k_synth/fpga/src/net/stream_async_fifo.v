// Streaming FIFO crossing independent Ethernet and consumer clocks.
// Both clock domains must be held in reset together before traffic starts.
// arst_n asserts asynchronously; reset deassertion is synchronized per domain.
module stream_async_fifo #(
    parameter integer ADDR_BITS = 13,
    parameter integer DATA_WIDTH = 8
) (
    input  wire       wr_clk,
    input  wire       rd_clk,
    input  wire       arst_n,
    input  wire [DATA_WIDTH-1:0] s_data,
    input  wire       s_valid,
    output wire       s_ready,
    output wire [DATA_WIDTH-1:0] m_data,
    output reg        m_valid,
    input  wire       m_ready,
    output wire [ADDR_BITS:0] rd_occupancy
);
    localparam integer PTR_BITS = ADDR_BITS + 1;
    localparam integer DEPTH = 1 << ADDR_BITS;

    // No reset is applied to the memory so it remains inferable as block RAM.
    reg [DATA_WIDTH-1:0] mem [0:DEPTH-1];
    reg [DATA_WIDTH-1:0] ram_dout;
    assign m_data = ram_dout;

    (* async_reg = "true", syn_preserve = 1, syn_keep = 1 *) reg [1:0] wr_release;
    (* async_reg = "true", syn_preserve = 1, syn_keep = 1 *) reg [1:0] rd_release;
    always @(posedge wr_clk or negedge arst_n) begin
        if (!arst_n) wr_release <= 2'b00;
        else         wr_release <= {wr_release[0], 1'b1};
    end
    always @(posedge rd_clk or negedge arst_n) begin
        if (!arst_n) rd_release <= 2'b00;
        else         rd_release <= {rd_release[0], 1'b1};
    end

    wire wr_rst_n = wr_release[1];
    wire rd_rst_n = rd_release[1];

    reg [PTR_BITS-1:0] wr_bin, wr_gray;
    reg [PTR_BITS-1:0] rd_bin, rd_gray;
    // The fetched pointer can lead the consumed pointer by the output byte.
    // Only the consumed pointer is returned to the writer, so total usable
    // capacity remains exactly DEPTH rather than DEPTH plus one.
    reg [PTR_BITS-1:0] rd_consume_bin, rd_consume_gray;
    (* async_reg = "true" *) reg [PTR_BITS-1:0] rd_gray_wsync1, rd_gray_wsync2;
    (* async_reg = "true" *) reg [PTR_BITS-1:0] wr_gray_rsync1, wr_gray_rsync2;
    reg full, empty;

    function [PTR_BITS-1:0] gray_to_binary;
        input [PTR_BITS-1:0] gray;
        integer n;
        begin
            gray_to_binary[PTR_BITS-1] = gray[PTR_BITS-1];
            for (n=PTR_BITS-2;n>=0;n=n-1)
                gray_to_binary[n] = gray_to_binary[n+1] ^ gray[n];
        end
    endfunction
    // Read-clock-domain estimate includes the prefetched, unconsumed word.
    // Writer synchronization can conservatively under-report available data.
    assign rd_occupancy = gray_to_binary(wr_gray_rsync2) - rd_consume_bin;

    wire do_write = s_valid && s_ready;
    wire do_read = (!m_valid || m_ready) && !empty;
    // Keep the next Gray pointer precomputed. The candidate does not depend on
    // do_write/full, so the full flag is outside the binary-increment/Gray-
    // encode/compare feedback loop.
    wire [PTR_BITS-1:0] wr_bin_plus1 = wr_bin + {{(PTR_BITS-1){1'b0}}, 1'b1};
    wire [PTR_BITS-1:0] wr_bin_plus2 = wr_bin + {{(PTR_BITS-2){1'b0}}, 2'b10};
    wire [PTR_BITS-1:0] wr_gray_plus2 = (wr_bin_plus2 >> 1) ^ wr_bin_plus2;
    reg  [PTR_BITS-1:0] wr_gray_plus1;
    // As with the writer,precompute the next pointer independently of
    // ready/valid. A registered candidate removes addition and Gray encode
    // from the do_read -> empty feedback path.
    wire [PTR_BITS-1:0] rd_bin_next = rd_bin + {{(PTR_BITS-1){1'b0}},1'b1};
    wire [PTR_BITS-1:0] rd_bin_plus2 = rd_bin + {{(PTR_BITS-2){1'b0}},2'b10};
    wire [PTR_BITS-1:0] rd_gray_plus2 = (rd_bin_plus2>>1)^rd_bin_plus2;
    reg [PTR_BITS-1:0] rd_gray_plus1;
    
    wire do_consume = m_valid && m_ready;
    wire [PTR_BITS-1:0] rd_consume_bin_next = rd_consume_bin + {{(PTR_BITS-1){1'b0}},1'b1};
    wire [PTR_BITS-1:0] rd_consume_gray_next =
        (rd_consume_bin_next >> 1) ^ rd_consume_bin_next;
    wire [PTR_BITS-1:0] full_compare = {
        ~rd_gray_wsync2[PTR_BITS-1:PTR_BITS-2],
         rd_gray_wsync2[PTR_BITS-3:0]
    };

    assign s_ready = wr_release[1] && !full;

    // Keep the memory ports in plain clocked processes, outside reset logic,
    // for Gowin dual-clock BSRAM inference. The output register is enabled so
    // the prefetched word remains stable while the consumer is stalled.
    always @(posedge wr_clk) begin
        if (wr_release[1] && do_write)
            mem[wr_bin[ADDR_BITS-1:0]] <= s_data;
    end
    always @(posedge rd_clk) begin
        if (rd_release[1] && do_read)
            ram_dout <= mem[rd_bin[ADDR_BITS-1:0]];
    end

    // Synchronize Gray pointers and derive full in the write domain.
    always @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            rd_gray_wsync1 <= {PTR_BITS{1'b0}};
            rd_gray_wsync2 <= {PTR_BITS{1'b0}};
            wr_bin <= {PTR_BITS{1'b0}};
            wr_gray <= {PTR_BITS{1'b0}};
            wr_gray_plus1 <= {{(PTR_BITS-1){1'b0}}, 1'b1};
            full <= 1'b0;
        end else if (!wr_release[1]) begin
            rd_gray_wsync1 <= {PTR_BITS{1'b0}};
            rd_gray_wsync2 <= {PTR_BITS{1'b0}};
            wr_bin <= {PTR_BITS{1'b0}};
            wr_gray <= {PTR_BITS{1'b0}};
            wr_gray_plus1 <= {{(PTR_BITS-1){1'b0}}, 1'b1};
            full <= 1'b0;
        end else begin
            rd_gray_wsync1 <= rd_consume_gray;
            rd_gray_wsync2 <= rd_gray_wsync1;
            if (do_write) begin
                wr_bin <= wr_bin_plus1;
                wr_gray <= wr_gray_plus1;
                wr_gray_plus1 <= wr_gray_plus2;
            end
            // The two comparisons run in parallel. The feedback from full only
            // selects whether the current or candidate pointer is tested.
            full <= do_write ? (wr_gray_plus1 == full_compare) :
                                (wr_gray == full_compare);
        end
    end

    // Synchronous read with an output/prefetch register. The read pointer
    // advances only when the output register can accept the fetched byte.
    // Holding m_valid while m_ready is low also holds m_data stable.
    always @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            wr_gray_rsync1 <= {PTR_BITS{1'b0}};
            wr_gray_rsync2 <= {PTR_BITS{1'b0}};
            rd_bin <= {PTR_BITS{1'b0}};
            rd_gray <= {PTR_BITS{1'b0}};
            rd_gray_plus1 <= {{(PTR_BITS-1){1'b0}},1'b1};
            rd_consume_bin <= {PTR_BITS{1'b0}};
            rd_consume_gray <= {PTR_BITS{1'b0}};
            empty <= 1'b1;
            m_valid <= 1'b0;
        end else if (!rd_release[1]) begin
            wr_gray_rsync1 <= {PTR_BITS{1'b0}};
            wr_gray_rsync2 <= {PTR_BITS{1'b0}};
            rd_bin <= {PTR_BITS{1'b0}};
            rd_gray <= {PTR_BITS{1'b0}};
            rd_gray_plus1 <= {{(PTR_BITS-1){1'b0}},1'b1};
            rd_consume_bin <= {PTR_BITS{1'b0}};
            rd_consume_gray <= {PTR_BITS{1'b0}};
            empty <= 1'b1;
            m_valid <= 1'b0;
        end else begin
            wr_gray_rsync1 <= wr_gray;
            wr_gray_rsync2 <= wr_gray_rsync1;
            if (do_read) begin
                m_valid <= 1'b1;
                rd_bin <= rd_bin_next;
                rd_gray <= rd_gray_plus1;
                rd_gray_plus1 <= rd_gray_plus2;
            end else if (m_valid && m_ready) begin
                m_valid <= 1'b0;
            end
            if (do_consume) begin
                rd_consume_bin <= rd_consume_bin_next;
                rd_consume_gray <= rd_consume_gray_next;
            end
            empty <= do_read ? (rd_gray_plus1 == wr_gray_rsync2) : (rd_gray == wr_gray_rsync2);
        end
    end
endmodule

// Two-entry elastic boundary between a packet decoder and an async FIFO.
// It keeps downstream FIFO ready out of the decoder's ready/valid cone while
// preserving one-word-per-clock throughput and backpressure without loss.
module pcm_elastic_buffer2 #(
    parameter integer DATA_WIDTH = 32
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [DATA_WIDTH-1:0] s_data,
    input  wire        s_valid,
    output wire        s_ready,
    output wire [DATA_WIDTH-1:0] m_data,
    output wire        m_valid,
    input  wire        m_ready
);
    reg [DATA_WIDTH-1:0] data0, data1;
    reg wr_ptr, rd_ptr;
    reg [1:0] count;

    assign s_ready = (count != 2'd2);
    assign m_valid = (count != 2'd0);
    assign m_data = rd_ptr ? data1 : data0;

    wire push = s_valid && s_ready;
    wire pop = m_valid && m_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            data0 <= 32'd0;
            data1 <= 32'd0;
            wr_ptr <= 1'b0;
            rd_ptr <= 1'b0;
            count <= 2'd0;
        end else begin
            if (push) begin
                if (wr_ptr) data1 <= s_data;
                else        data0 <= s_data;
                wr_ptr <= ~wr_ptr;
            end
            if (pop) rd_ptr <= ~rd_ptr;
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
        end
    end
endmodule
