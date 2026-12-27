// Periodic, store-free Ethernet/IPv4/UDP status frame source.
// All counters/flags are expected to be synchronized into clk before entry.
// The frame contains 74 bytes from destination MAC through UDP payload; the
// MAC adds preamble, padding (not needed at this length), and FCS as usual.
module udp_status_tx #(
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_00_00_60,
    parameter [31:0] LOCAL_IP  = 32'hC0A8_013C,
    parameter [31:0] BROADCAST_IP = 32'hFFFF_FFFF,
    parameter [15:0] UDP_PORT = 16'd5005,
    parameter integer CLK_HZ = 125_000_000,
    parameter integer PERIOD_MS = 100,
    parameter integer TELEMETRY_VERSION = 1
) (
    input wire clk,
    input wire rst_n,
    input wire [31:0] rx_packet_count,
    input wire [31:0] seq_gap_count,
    input wire [31:0] playout_underrun_count,
    input wire [15:0] fifo_level,
    input wire [31:0] rx_queue_drop_count,
    // v3: lowest PCM FIFO level in the latest 200 ms window while streaming
    // (0xFFFF = not streaming during that window).
    input wire [15:0] fifo_level_min,
    input wire [7:0] status_flags, // v1 bits0..4: active/link/PLL/PCM overflow/watchdog; v2 adds DDR ready/error and RX queue overflow at bits5..7
    output wire [7:0] tx_data,
    output wire tx_valid,
    output wire tx_last,
    input wire tx_ready
);
    localparam integer PERIOD_CYCLES = (CLK_HZ / 1000) * PERIOD_MS;
    localparam integer TIMER_W = (PERIOD_CYCLES < 2) ? 1 : $clog2(PERIOD_CYCLES + 1);
    localparam [7:0] FRAME_LAST = 8'd73;

    reg [TIMER_W-1:0] period_count;
    // Registered (period_count == 0): keeps the wide compare off due's CE.
    reg period_hit;
    reg due;
    reg source_active;
    reg [6:0] pos;
    reg [15:0] frame_seq;
    reg [7:0] snap_flags;
    reg [31:0] snap_rx_count, snap_gap_count, snap_underrun_count;
    reg [15:0] snap_fifo_level;
    reg [31:0] snap_rx_queue_drop_count;
    reg [15:0] snap_fifo_level_min;
    // Two-entry shift queue with thermometer occupancy: 00=empty, 10=one,
    // 11=full.  The head validity/data stay local to the MAC side; tail_valid
    // alone backpressures the packet source.  The source never uses tx_ready.
    reg fifo_head_valid, fifo_tail_valid;
    reg [7:0] fifo_head_data, fifo_tail_data;
    reg fifo_head_last, fifo_tail_last;
    // Split the 74-byte lookup into ten registered 8-byte banks.  Each bank
    // gets a constant high address and only the low three position bits, so
    // synthesis builds parallel short muxes before these registers.  The
    // registered group tag selects the completed byte after this stage.
    reg prefetch_valid;
    reg [3:0] prefetch_group;
    reg prefetch_last;
    reg [7:0] prefetch_b0, prefetch_b1, prefetch_b2, prefetch_b3, prefetch_b4;
    reg [7:0] prefetch_b5, prefetch_b6, prefetch_b7, prefetch_b8, prefetch_b9;
    wire queue_space = !fifo_tail_valid;
    wire queue_push = prefetch_valid && queue_space;
    wire prefetch_load = source_active && (!prefetch_valid || queue_space);
    wire fifo_pop = fifo_head_valid && tx_ready;
    reg [7:0] prefetch_data;
    always @* begin
        case (prefetch_group)
          4'd0: prefetch_data = prefetch_b0;
          4'd1: prefetch_data = prefetch_b1;
          4'd2: prefetch_data = prefetch_b2;
          4'd3: prefetch_data = prefetch_b3;
          4'd4: prefetch_data = prefetch_b4;
          4'd5: prefetch_data = prefetch_b5;
          4'd6: prefetch_data = prefetch_b6;
          4'd7: prefetch_data = prefetch_b7;
          4'd8: prefetch_data = prefetch_b8;
          4'd9: prefetch_data = prefetch_b9;
          default: prefetch_data = 8'h00;
        endcase
    end
    assign tx_valid = fifo_head_valid;
    assign tx_data = fifo_head_data;
    assign tx_last = fifo_head_last;
    // Compute the header checksum before byte 24 is sent. Splitting carry
    // folding across two clocks keeps it out of the MAC's CRC input cone.
    localparam [31:0] BASE_RAW = 32'h4500 + 32'h003C + 32'h4000 + 32'h4011 +
        LOCAL_IP[31:16] + LOCAL_IP[15:0] + BROADCAST_IP[31:16] + BROADCAST_IP[15:0];
    localparam [31:0] BASE_FOLD = BASE_RAW[15:0] + BASE_RAW[31:16];
    localparam [15:0] BASE_SUM = BASE_FOLD[15:0] + BASE_FOLD[31:16];
    reg [16:0] checksum_sum;
    reg [15:0] checksum_fold;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin checksum_sum <= 0; checksum_fold <= 0; end
        else begin
            checksum_sum <= {1'b0,BASE_SUM} + {1'b0,frame_seq};
            checksum_fold <= checksum_sum[15:0] + checksum_sum[16];
        end
    end

    function [7:0] frame_byte;
        input [6:0] index;
        reg [15:0] ip_sum;
        begin
            ip_sum = ~checksum_fold;
            case (index)
              0,1,2,3,4,5: frame_byte = 8'hFF;
              6: frame_byte = LOCAL_MAC[47:40]; 7: frame_byte = LOCAL_MAC[39:32];
              8: frame_byte = LOCAL_MAC[31:24]; 9: frame_byte = LOCAL_MAC[23:16];
              10: frame_byte = LOCAL_MAC[15:8]; 11: frame_byte = LOCAL_MAC[7:0];
              12: frame_byte = 8'h08; 13: frame_byte = 8'h00;
              14: frame_byte = 8'h45; 15: frame_byte = 8'h00;
              16: frame_byte = 8'h00; 17: frame_byte = 8'd60;
              18: frame_byte = frame_seq[15:8]; 19: frame_byte = frame_seq[7:0];
              20: frame_byte = 8'h40; 21: frame_byte = 8'h00;
              22: frame_byte = 8'h40; 23: frame_byte = 8'h11;
              24: frame_byte = ip_sum[15:8]; 25: frame_byte = ip_sum[7:0];
              26: frame_byte = LOCAL_IP[31:24]; 27: frame_byte = LOCAL_IP[23:16];
              28: frame_byte = LOCAL_IP[15:8]; 29: frame_byte = LOCAL_IP[7:0];
              30: frame_byte = BROADCAST_IP[31:24]; 31: frame_byte = BROADCAST_IP[23:16];
              32: frame_byte = BROADCAST_IP[15:8]; 33: frame_byte = BROADCAST_IP[7:0];
              34: frame_byte = UDP_PORT[15:8]; 35: frame_byte = UDP_PORT[7:0];
              36: frame_byte = UDP_PORT[15:8]; 37: frame_byte = UDP_PORT[7:0];
              38: frame_byte = 8'h00; 39: frame_byte = 8'd40;
              40: frame_byte = 8'h00; 41: frame_byte = 8'h00; // legal IPv4 UDP zero checksum
              42: frame_byte = "M"; 43: frame_byte = "O";
              44: frame_byte = "N"; 45: frame_byte = "1";
              46: frame_byte = TELEMETRY_VERSION[7:0]; 47: frame_byte = snap_flags;
              48: frame_byte = frame_seq[15:8]; 49: frame_byte = frame_seq[7:0];
              50: frame_byte = snap_rx_count[31:24]; 51: frame_byte = snap_rx_count[23:16];
              52: frame_byte = snap_rx_count[15:8]; 53: frame_byte = snap_rx_count[7:0];
              54: frame_byte = snap_gap_count[31:24]; 55: frame_byte = snap_gap_count[23:16];
              56: frame_byte = snap_gap_count[15:8]; 57: frame_byte = snap_gap_count[7:0];
              58: frame_byte = snap_underrun_count[31:24]; 59: frame_byte = snap_underrun_count[23:16];
              60: frame_byte = snap_underrun_count[15:8]; 61: frame_byte = snap_underrun_count[7:0];
              62: frame_byte = snap_fifo_level[15:8]; 63: frame_byte = snap_fifo_level[7:0];
              64: frame_byte = (TELEMETRY_VERSION >= 2) ? snap_rx_queue_drop_count[31:24] : 8'h00;
              65: frame_byte = (TELEMETRY_VERSION >= 2) ? snap_rx_queue_drop_count[23:16] : 8'h00;
              66: frame_byte = (TELEMETRY_VERSION >= 2) ? snap_rx_queue_drop_count[15:8] : 8'h00;
              67: frame_byte = (TELEMETRY_VERSION >= 2) ? snap_rx_queue_drop_count[7:0] : 8'h00;
              68: frame_byte = (TELEMETRY_VERSION >= 3) ? snap_fifo_level_min[15:8] : 8'h00;
              69: frame_byte = (TELEMETRY_VERSION >= 3) ? snap_fifo_level_min[7:0] : 8'h00;
              default: frame_byte = 8'h00; // reserved: v1 22..31, v2 26..31, v3 28..31
            endcase
        end
    endfunction

    // Data banks are overwritten before prefetch_valid becomes visible.
    // Reset the valid/control path only, keeping unused data registers off the
    // high-fanout asynchronous reset net. No stale bank can enter the queue.
    always @(posedge clk) begin
        if (prefetch_load) begin
            prefetch_b0 <= frame_byte({4'd0,pos[2:0]});
            prefetch_b1 <= frame_byte({4'd1,pos[2:0]});
            prefetch_b2 <= frame_byte({4'd2,pos[2:0]});
            prefetch_b3 <= frame_byte({4'd3,pos[2:0]});
            prefetch_b4 <= frame_byte({4'd4,pos[2:0]});
            prefetch_b5 <= frame_byte({4'd5,pos[2:0]});
            prefetch_b6 <= frame_byte({4'd6,pos[2:0]});
            prefetch_b7 <= frame_byte({4'd7,pos[2:0]});
            prefetch_b8 <= frame_byte({4'd8,pos[2:0]});
            prefetch_b9 <= frame_byte({4'd9,pos[2:0]});
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            period_count <= PERIOD_CYCLES - 1;
            period_hit <= (PERIOD_CYCLES == 1);
            due <= 1'b0;
            source_active <= 1'b0;
            pos <= 0;
            fifo_head_valid <= 1'b0;
            fifo_tail_valid <= 1'b0;
            fifo_head_data <= 0;
            fifo_tail_data <= 0;
            fifo_head_last <= 1'b0;
            fifo_tail_last <= 1'b0;
            prefetch_valid <= 1'b0;
            prefetch_group <= 0;
            prefetch_last <= 1'b0;
            frame_seq <= 0;
            snap_flags <= 0;
            snap_rx_count <= 0;
            snap_gap_count <= 0;
            snap_underrun_count <= 0;
            snap_fifo_level <= 0;
            snap_rx_queue_drop_count <= 0;
            snap_fifo_level_min <= 0;
        end else begin
            if (period_hit) begin
                period_count <= PERIOD_CYCLES - 1;
                period_hit <= (PERIOD_CYCLES == 1);
                due <= 1'b1;
            end else begin
                period_count <= period_count - 1'b1;
                period_hit <= (period_count == 1);
            end

            // Move a completed prefetch byte into the elastic queue.  Stage 1
            // can refill on the same edge, but holds every field when full.
            case ({prefetch_load, queue_push})
              2'b10, 2'b11: begin
                  prefetch_valid <= 1'b1;
                  prefetch_group <= pos[6:3];
                  prefetch_last <= (pos == FRAME_LAST[6:0]);
              end
              2'b01: prefetch_valid <= 1'b0;
              default: begin end
            endcase

            case ({fifo_head_valid, fifo_tail_valid})
              2'b00: begin
                  if (queue_push) begin
                      fifo_head_data <= prefetch_data;
                      fifo_head_last <= prefetch_last;
                      fifo_head_valid <= 1'b1;
                  end
              end
              2'b10: begin
                  case ({queue_push, fifo_pop})
                    2'b10: begin
                        fifo_tail_data <= prefetch_data;
                        fifo_tail_last <= prefetch_last;
                        fifo_tail_valid <= 1'b1;
                    end
                    2'b01: fifo_head_valid <= 1'b0;
                    // Refill the head on a simultaneous one-item pop/push.
                    2'b11: begin
                        fifo_head_data <= prefetch_data;
                        fifo_head_last <= prefetch_last;
                    end
                    default: begin end
                  endcase
              end
              2'b11: begin
                  // Producer is deliberately held while full.  On a pop,
                  // shift the queued tail into the head; the next cycle can
                  // perform a normal one-item simultaneous pop/push.
                  if (fifo_pop) begin
                      fifo_head_data <= fifo_tail_data;
                      fifo_head_last <= fifo_tail_last;
                      fifo_tail_valid <= 1'b0;
                  end
              end
              default: begin
                  fifo_head_valid <= 1'b0;
                  fifo_tail_valid <= 1'b0;
              end
            endcase

            // Do not begin another status frame until the previous frame's
            // last byte has been accepted and the elastic queue is empty.
            // A pending due remains latched across a long MAC stall.
            if (!source_active && !prefetch_valid && due &&
                !fifo_head_valid && !fifo_tail_valid) begin
                due <= 1'b0;
                source_active <= 1'b1;
                pos <= 0;
                frame_seq <= frame_seq + 1'b1;
                snap_flags <= status_flags;
                snap_rx_count <= rx_packet_count;
                snap_gap_count <= seq_gap_count;
                snap_underrun_count <= playout_underrun_count;
                snap_fifo_level <= fifo_level;
                snap_rx_queue_drop_count <= rx_queue_drop_count;
                snap_fifo_level_min <= fifo_level_min;
            end else if (prefetch_load) begin
                if (pos == FRAME_LAST[6:0]) begin
                    source_active <= 1'b0;
                    pos <= 0;
                end else begin
                    pos <= pos + 1'b1;
                end
            end
        end
    end
endmodule
