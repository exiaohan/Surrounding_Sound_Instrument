// Store-and-forward UDP/IPv4 receiver for application payloads.
// Ethernet input starts at destination MAC (preamble and FCS removed).
// Accepts untagged Ethernet II / IPv4 with IHL=5 only. ARP is handled elsewhere.
// IPv4 and nonzero UDP checksums are verified before any payload is exposed;
// UDP checksum zero is accepted per IPv4 UDP semantics. Ethernet padding is ignored.
module udp_payload_rx #(
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_00_00_60,
    parameter [31:0] LOCAL_IP = 32'hC0A8_013C,
    parameter [15:0] UDP_PORT = 16'd5004,
    parameter integer MAX_PAYLOAD = 1024
) (
    input wire clk,
    input wire rst_n,
    input wire [7:0] rx_data,
    input wire rx_valid,
    input wire rx_last,
    input wire rx_error,
    output wire rx_ready,
    output wire [7:0] payload_data,
    output wire payload_valid,
    input wire payload_ready,
    output wire [15:0] payload_length,
    output wire payload_last,
    output reg packet_drop
);
    localparam integer MAX_FRAME = (MAX_PAYLOAD + 42 < 60) ? 60 : (MAX_PAYLOAD + 42);
    localparam [2:0] ST_RX = 3'd0, ST_SCAN_REQ = 3'd1,
                     ST_SCAN_PARSE = 3'd2, ST_SUM = 3'd3, ST_FOLD = 3'd4,
                     ST_CHECK = 3'd5, ST_DONE = 3'd6, ST_SCAN_LATCH = 3'd7;

    reg [7:0] frame_mem [0:MAX_FRAME-1];
    reg [7:0] frame_mem_dout;
    reg [7:0] scan_byte;
    reg [2:0] state;
    reg frame_active, drop_current, frame_bad, rx_drain_busy;
    reg early_header_bad;
    reg [15:0] frame_len;
    reg [15:0] scan_pos;
    reg [15:0] ip_total_len, udp_len;
    reg [31:0] ip_sum, pseudo_sum, udp_sum;
    reg [7:0] ip_hi, pseudo_hi, udp_hi;
    reg [15:0] dest_port, udp_checksum;
    reg [7:0] protocol;
    reg [31:0] dest_ip;
    reg [47:0] dest_mac;
    reg [15:0] payload_left, payload_ptr;
    reg [15:0] committed_payload_length;
    reg payload_pending;
    // Registered equivalent of (payload_pending || payload_left != 0).
    // This keeps the application length counter off the upstream queue-ready
    // path while preserving the exact cycle on which another frame is allowed.
    reg payload_blocked;
    reg payload_prefetch_valid;
    reg payload_read_wait;
    reg [7:0] payload_byte;
    reg [31:0] combined_udp;
    reg [16:0] folded_ip, folded_udp;
    reg headers_ok, ip_ok, udp_ok;
    reg payload_last_flag;
    reg [16:0] udp_end_pos, udp_tail_pos;
    reg scan_ip_byte, scan_pseudo_byte, scan_udp_byte, scan_udp_tail_odd;

    assign payload_valid = payload_pending && payload_prefetch_valid;
    assign payload_data = payload_byte;
    assign payload_length = committed_payload_length;
    assign payload_last = payload_valid && payload_last_flag;
    // Frame-queue admission handshake. Keep readiness asserted for every byte
    // of an already admitted frame, then stop at EOF while validation and
    // payload delivery occupy the single parser buffer.
    assign rx_ready = rst_n && state == ST_RX && !rx_drain_busy &&
                      (frame_active || !payload_blocked);

    wire frame_write = rst_n && state == ST_RX && rx_valid && !rx_drain_busy &&
                       ((!frame_active && !(payload_pending || payload_left != 0)) ||
                        (frame_active && !drop_current && frame_len < MAX_FRAME));
    wire scan_read = state == ST_SCAN_REQ && scan_pos < frame_len;
    wire payload_read = payload_pending && payload_left != 0 && !payload_read_wait &&
                     (!payload_prefetch_valid ||
                      (payload_valid && payload_ready && payload_left > 1));
    wire frame_read = scan_read || payload_read;
    wire [15:0] frame_read_addr = scan_read ? scan_pos :
                                  ((payload_valid && payload_ready) ? payload_ptr + 1'b1 : payload_ptr);

    // Keep both memory ports in ordinary clocked processes with no reset.
    // This coding style is required for Gowin dual-port BSRAM inference.
    always @(posedge clk) begin
        if (frame_write)
            frame_mem[frame_active ? frame_len : 16'd0] <= rx_data;
    end
    always @(posedge clk) begin
        if (frame_read)
            frame_mem_dout <= frame_mem[frame_read_addr];
    end

    // Reject unrelated traffic while its fixed Ethernet/IPv4/UDP header is
    // arriving. Otherwise an ARP/IPv6/control frame monopolizes the single
    // validation RAM for hundreds of clocks and drops a following PCM frame
    // at the legal minimum inter-frame gap. This is only an early rejection;
    // every accepted packet still passes the complete checksum/length checks.
    // Expected header byte for the current frame offset, as {check, mask,
    // value}. The constant mux depends only on frame_len, so the queue RAM
    // output (rx_data) sees one 8-bit masked compare instead of a compare
    // per offset followed by an offset-selected mux.
    function [16:0] hdr_expect;
        input [15:0] idx;
        begin
            case (idx)
                16'd1:  hdr_expect = {1'b1, 8'hFF, LOCAL_MAC[39:32]};
                16'd2:  hdr_expect = {1'b1, 8'hFF, LOCAL_MAC[31:24]};
                16'd3:  hdr_expect = {1'b1, 8'hFF, LOCAL_MAC[23:16]};
                16'd4:  hdr_expect = {1'b1, 8'hFF, LOCAL_MAC[15:8]};
                16'd5:  hdr_expect = {1'b1, 8'hFF, LOCAL_MAC[7:0]};
                16'd12: hdr_expect = {1'b1, 8'hFF, 8'h08};
                16'd13: hdr_expect = {1'b1, 8'hFF, 8'h00};
                16'd14: hdr_expect = {1'b1, 8'hFF, 8'h45};
                16'd20: hdr_expect = {1'b1, 8'h3F, 8'h00};
                16'd21: hdr_expect = {1'b1, 8'hFF, 8'h00};
                16'd23: hdr_expect = {1'b1, 8'hFF, 8'd17};
                16'd30: hdr_expect = {1'b1, 8'hFF, LOCAL_IP[31:24]};
                16'd31: hdr_expect = {1'b1, 8'hFF, LOCAL_IP[23:16]};
                16'd32: hdr_expect = {1'b1, 8'hFF, LOCAL_IP[15:8]};
                16'd33: hdr_expect = {1'b1, 8'hFF, LOCAL_IP[7:0]};
                16'd36: hdr_expect = {1'b1, 8'hFF, UDP_PORT[15:8]};
                16'd37: hdr_expect = {1'b1, 8'hFF, UDP_PORT[7:0]};
                default: hdr_expect = 17'd0;
            endcase
        end
    endfunction
    wire [16:0] hdr_exp = frame_active ? hdr_expect(frame_len) :
                                         {1'b1, 8'hFF, LOCAL_MAC[47:40]};
    wire hdr_mismatch = hdr_exp[16] && (((rx_data ^ hdr_exp[7:0]) & hdr_exp[15:8]) != 8'd0);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) early_header_bad <= 1'b0;
        else if (state == ST_RX && rx_valid && !rx_drain_busy) begin
            if (!frame_active) early_header_bad <= hdr_mismatch;
            else if (hdr_mismatch) early_header_bad <= 1'b1;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_RX;
            frame_active <= 1'b0;
            drop_current <= 1'b0;
            frame_bad <= 1'b0;
            rx_drain_busy <= 1'b0;
            scan_byte <= 0;
            frame_len <= 0;
            scan_pos <= 0;
            ip_total_len <= 0;
            udp_len <= 0;
            ip_sum <= 0;
            pseudo_sum <= 0;
            udp_sum <= 0;
            ip_hi <= 0;
            pseudo_hi <= 0;
            udp_hi <= 0;
            dest_port <= 0;
            udp_checksum <= 0;
            protocol <= 0;
            dest_ip <= 0;
            dest_mac <= 0;
            payload_left <= 0;
            payload_ptr <= 0;
            committed_payload_length <= 0;
            payload_pending <= 1'b0;
            payload_blocked <= 1'b0;
            payload_prefetch_valid <= 1'b0;
            payload_read_wait <= 1'b0;
            payload_byte <= 8'd0;
            packet_drop <= 1'b0;
            payload_last_flag <= 1'b0;
            headers_ok <= 1'b0; ip_ok <= 1'b0; udp_ok <= 1'b0;
            combined_udp <= 0; folded_ip <= 0; folded_udp <= 0;
            udp_end_pos <= 0; udp_tail_pos <= 0;
            scan_ip_byte <= 0; scan_pseudo_byte <= 0; scan_udp_byte <= 0; scan_udp_tail_odd <= 0;
        end else begin
            // The synchronous BSRAM output feeds only this capture register.
            // A request takes one cycle; expose the captured byte afterwards,
            // so the PCM header decoder does not share the BSRAM access path.
            if (payload_read) begin
                payload_read_wait <= 1'b1;
            end else if (payload_read_wait) begin
                payload_byte <= frame_mem_dout;
                payload_prefetch_valid <= 1'b1;
                payload_read_wait <= 1'b0;
            end
            if (payload_valid && payload_ready) begin
                payload_prefetch_valid <= 1'b0;
                if (payload_left == 1) begin
                    payload_left <= 0;
                    payload_pending <= 1'b0;
                    payload_blocked <= 1'b0;
                    payload_prefetch_valid <= 1'b0;
                end else begin
                    payload_left <= payload_left - 1'b1;
                    payload_ptr <= payload_ptr + 1'b1;
                    payload_last_flag <= (payload_left == 2);
                end
            end else if (payload_pending && payload_left == 0) begin
                payload_pending <= 1'b0;
                payload_blocked <= 1'b0;
            end

            case (state)
            ST_RX: begin
                if (rx_valid) begin
                    if (rx_drain_busy) begin
                        packet_drop <= 1'b1;
                        if (rx_last) rx_drain_busy <= 1'b0;
                    end else if (!frame_active) begin
                        frame_active <= !rx_last;
                        frame_len <= 1;
                        drop_current <= payload_pending || (payload_left != 0);
                        frame_bad <= rx_error;
                        ip_total_len <= 0;
                        udp_len <= 0;
                        ip_sum <= 0;
                        pseudo_sum <= 0;
                        udp_sum <= 0;
                        ip_hi <= 0;
                        pseudo_hi <= 0;
                        udp_hi <= 0;
                        dest_port <= 0;
                        udp_checksum <= 0;
                        protocol <= 0;
                        dest_ip <= 0;
                        dest_mac <= 0;
                        if (payload_pending || (payload_left != 0)) packet_drop <= 1'b1;
                        if (rx_last) begin
                            frame_active <= 1'b0;
                            // A one-byte frame is below the Ethernet minimum.
                            packet_drop <= 1'b1;
                        end
                    end else begin
                        if (rx_error) frame_bad <= 1'b1;
                        if (drop_current || early_header_bad || frame_len >= MAX_FRAME) begin
                            drop_current <= 1'b1;
                            packet_drop <= 1'b1;
                        end
                        if (frame_len != 16'hFFFF) frame_len <= frame_len + 1'b1;
                        if (rx_last) begin
                            frame_active <= 1'b0;
                            if (!drop_current && !early_header_bad && frame_len >= 16'd59 &&
                                frame_len < MAX_FRAME && !frame_bad && !rx_error) begin
                                state <= ST_SCAN_REQ;
                                scan_pos <= 0;
                                ip_total_len <= 0;
                                udp_len <= 0;
                                ip_sum <= 0;
                                pseudo_sum <= 0;
                                udp_sum <= 0;
                                ip_hi <= 0;
                                pseudo_hi <= 0;
                                udp_hi <= 0;
                                dest_port <= 0;
                                udp_checksum <= 0;
                                protocol <= 0;
                                dest_ip <= 0;
                                dest_mac <= 0;
                            end else begin
                                packet_drop <= 1'b1;
                                drop_current <= 1'b0;
                                frame_bad <= 1'b0;
                            end
                        end
                    end
                end
            end
            ST_SCAN_REQ: begin
                // The frame RAM has a synchronous read port. Request one byte,
                // then latch the byte before header decoding/checksum arithmetic.
                scan_ip_byte <= scan_pos >= 14 && scan_pos <= 33;
                scan_pseudo_byte <= scan_pos >= 26 && scan_pos <= 33;
                scan_udp_byte <= scan_pos >= 34 && (scan_pos < 40 || {1'b0,scan_pos} < udp_end_pos);
                scan_udp_tail_odd <= {1'b0,scan_pos} == udp_tail_pos && udp_len[0];
                if (scan_pos < frame_len) state <= ST_SCAN_LATCH;
                else state <= ST_SUM;
            end
            ST_SCAN_LATCH: begin
                scan_byte <= frame_mem_dout;
                state <= ST_SCAN_PARSE;
            end
            ST_SCAN_PARSE: begin
                // Entry is possible only after ST_SCAN_REQ verified this
                // position. Frame length is stable throughout the scan.
                begin
                    if (scan_pos < 6) begin
                        dest_mac <= {dest_mac[39:0], scan_byte};
                    end
                    if (scan_pos == 12 && scan_byte != 8'h08) frame_bad <= 1'b1;
                    if (scan_pos == 13 && scan_byte != 8'h00) frame_bad <= 1'b1;
                    if (scan_pos == 14 && scan_byte != 8'h45) frame_bad <= 1'b1;
                    if (scan_pos == 16) ip_total_len[15:8] <= scan_byte;
                    if (scan_pos == 17) ip_total_len[7:0] <= scan_byte;
                    if (scan_pos == 20 && (scan_byte & 8'h3F) != 0) frame_bad <= 1'b1;
                    if (scan_pos == 21 && scan_byte != 0) frame_bad <= 1'b1;
                    if (scan_pos == 23) protocol <= scan_byte;
                    if (scan_pos >= 30 && scan_pos <= 33)
                        dest_ip <= {dest_ip[23:0], scan_byte};
                    if (scan_pos == 36) dest_port[15:8] <= scan_byte;
                    if (scan_pos == 37) dest_port[7:0] <= scan_byte;
                    if (scan_pos == 38) udp_len[15:8] <= scan_byte;
                    if (scan_pos == 39) begin
                        udp_len[7:0] <= scan_byte;
                        udp_end_pos <= {1'b0,udp_len[15:8],scan_byte} + 17'd34;
                        udp_tail_pos <= {1'b0,udp_len[15:8],scan_byte} + 17'd33;
                        pseudo_sum <= pseudo_sum + 32'h0000_0011 +
                                      {16'b0, udp_len[15:8], scan_byte};
                    end
                    if (scan_pos == 40) udp_checksum[15:8] <= scan_byte;
                    if (scan_pos == 41) udp_checksum[7:0] <= scan_byte;

                    if (scan_ip_byte) begin
                        if (!scan_pos[0]) ip_hi <= scan_byte;
                        else ip_sum <= ip_sum + {16'b0, ip_hi, scan_byte};
                    end
                    if (scan_pseudo_byte) begin
                        if (!scan_pos[0]) pseudo_hi <= scan_byte;
                        else pseudo_sum <= pseudo_sum + {16'b0, pseudo_hi, scan_byte};
                    end
                    // Include UDP source/destination ports and length while
                    // udp_len is still being decoded at offsets 38-39.
                    if (scan_udp_byte) begin
                        if (!scan_pos[0]) udp_hi <= scan_byte;
                        else udp_sum <= udp_sum + {16'b0, udp_hi, scan_byte};
                        if (scan_udp_tail_odd)
                            udp_sum <= udp_sum + {16'b0, scan_byte, 8'h00};
                    end
                    scan_pos <= scan_pos + 1'b1;
                    state <= ST_SCAN_REQ;
                end
            end
            ST_SUM: begin
                combined_udp <= pseudo_sum + udp_sum;
                folded_ip <= {1'b0,ip_sum[15:0]} + {1'b0,ip_sum[31:16]};
                headers_ok <= !frame_bad && dest_mac == LOCAL_MAC &&
                               frame_len >= 60 && ip_total_len >= 28 &&
                               ip_total_len <= (MAX_PAYLOAD + 28) &&
                               frame_len >= (14 + ip_total_len) &&
                               udp_len >= 8 && udp_len == (ip_total_len - 20) &&
                               protocol == 8'h11 && dest_ip == LOCAL_IP &&
                               dest_port == UDP_PORT;
                state <= ST_FOLD;
            end
            ST_FOLD: begin
                folded_udp <= {1'b0,combined_udp[15:0]} + {1'b0,combined_udp[31:16]};
                ip_ok <= (folded_ip[15:0] + {15'd0,folded_ip[16]}) == 16'hFFFF;
                state <= ST_CHECK;
            end
            ST_CHECK: begin
                udp_ok <= udp_checksum == 0 ||
                          (folded_udp[15:0] + {15'd0,folded_udp[16]}) == 16'hFFFF;
                state <= ST_DONE;
            end
            ST_DONE: begin
                if (headers_ok && ip_ok && udp_ok) begin
                    payload_ptr <= 16'd42;
                    payload_left <= udp_len - 16'd8;
                    committed_payload_length <= udp_len - 16'd8;
                    payload_last_flag <= (udp_len == 9);
                    payload_pending <= (udp_len != 8);
                    payload_blocked <= (udp_len != 8);
                    payload_prefetch_valid <= 1'b0;
                end else begin
                    packet_drop <= 1'b1;
                end
                state <= ST_RX;
                drop_current <= 1'b0;
                frame_bad <= 1'b0;
            end
            default: state <= ST_RX;
            endcase

            // The MAC has no ready signal. Any complete or partial frame
            // arriving while the single validation buffer is occupied is
            // consumed and marked for whole-frame discard.
            if (state != ST_RX && rx_valid) begin
                packet_drop <= 1'b1;
                if (rx_last) rx_drain_busy <= 1'b0;
                else rx_drain_busy <= 1'b1;
            end
        end
    end
endmodule
