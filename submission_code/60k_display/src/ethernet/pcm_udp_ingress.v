// PCM1 UDP payload decoder. The upstream UDP receiver supplies only complete,
// checksum-verified payload bytes and holds each byte until payload_ready.
// payload_length covers the 32-byte header and all interleaved stereo samples.
// pcm_data[15:0] is signed L; pcm_data[31:16] is signed R.
// key_bits0..2 are little-endian note bitmaps for notes 21..108; bits 95:88
// are reserved and must be zero. key_tgl changes only after a full keyed packet.
module pcm_udp_ingress (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [7:0]  payload_data,
    input  wire        payload_valid,
    output wire        payload_ready,
    input  wire [15:0] payload_length,
    input  wire        payload_last,
    output reg  [31:0] pcm_data,
    output reg         pcm_valid,
    input  wire        pcm_ready,
    output reg         pcm_gap,
    output reg         pcm_last,
    output reg  [31:0] key_bits0,
    output reg  [31:0] key_bits1,
    output reg  [31:0] key_bits2,
    output reg         key_tgl,
    // Sticky count of discontinuity events; saturates at 0xFFFFFFFF.
    output reg         seq_gap,
    output reg  [31:0] seq_gap_count
);
    localparam [1:0] ST_IDLE = 2'd0, ST_HEADER = 2'd1,
                     ST_PCM = 2'd2, ST_DROP = 2'd3;

    reg [1:0] state;
    reg [15:0] packet_length;
    reg [4:0] header_index;
    reg [7:0] frame_count_lo, frame_count_hi, flags_lo;
    reg [31:0] packet_seq, last_seq, expected_seq;
    reg seq_increment_carry, packet_seq_mismatch;
    reg seq_seen;
    reg packet_keys_valid;
    reg [31:0] packet_keys0, packet_keys1, packet_keys2;
    // Commit decoded keys one RX clock after the final payload byte.  Keep a
    // private snapshot so a following packet may begin immediately without
    // changing the bundle waiting to be published.
    reg key_commit_pending;
    reg [31:0] key_commit_bits0, key_commit_bits1, key_commit_bits2;
    reg [8:0] frames_left;
    reg [10:0] data_bytes_left;
    // Predecoded terminal-byte state avoids a wide decrement-counter compare
    // on the packet-end key snapshot enable path.
    reg data_bytes_final;
    reg [1:0] sample_byte_index;
    reg [15:0] sample_l, sample_r_lo;

    wire pcm_slot = !pcm_valid || pcm_ready;
    assign payload_ready = (state == ST_PCM) ? pcm_slot : 1'b1;
    wire payload_fire = payload_valid && payload_ready;
    wire [15:0] decoded_frame_count = {frame_count_hi, frame_count_lo};
    wire [16:0] decoded_length = 17'd32 + ({1'b0, decoded_frame_count} << 2);
    wire [31:0] decoded_pcm_word = {payload_data, sample_r_lo[7:0],
                                    sample_l[15:8], sample_l[7:0]};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_IDLE;
            packet_length <= 16'd0;
            header_index <= 5'd0;
            frame_count_lo <= 8'd0;
            frame_count_hi <= 8'd0;
            flags_lo <= 8'd0;
            packet_seq <= 32'd0;
            last_seq <= 32'd0;
            expected_seq <= 32'd0;
            seq_increment_carry <= 1'b1;
            packet_seq_mismatch <= 1'b0;
            seq_seen <= 1'b0;
            packet_keys_valid <= 1'b0;
            packet_keys0 <= 32'd0;
            packet_keys1 <= 32'd0;
            packet_keys2 <= 32'd0;
            key_commit_pending <= 1'b0;
            key_commit_bits0 <= 32'd0;
            key_commit_bits1 <= 32'd0;
            key_commit_bits2 <= 32'd0;
            frames_left <= 9'd0;
            data_bytes_left <= 11'd0;
            data_bytes_final <= 1'b0;
            sample_byte_index <= 2'd0;
            sample_l <= 16'd0;
            sample_r_lo <= 16'd0;
            pcm_data <= 32'd0;
            pcm_valid <= 1'b0;
            pcm_gap <= 1'b0;
            pcm_last <= 1'b0;
            key_bits0 <= 32'd0;
            key_bits1 <= 32'd0;
            key_bits2 <= 32'd0;
            key_tgl <= 1'b0;
            seq_gap <= 1'b0;
            seq_gap_count <= 32'd0;
        end else begin
            // Free-running copy: packet_keys* are final long before
            // payload_last and are only cleared by the next packet's first
            // byte (state ST_IDLE), at least one edge after the commit uses
            // this copy. No packet-end enable reaches these 96 flops.
            key_commit_bits0 <= packet_keys0;
            key_commit_bits1 <= packet_keys1;
            key_commit_bits2 <= packet_keys2;
            if (key_commit_pending) begin
                key_bits0 <= key_commit_bits0;
                key_bits1 <= key_commit_bits1;
                key_bits2 <= key_commit_bits2;
                key_tgl <= ~key_tgl;
                key_commit_pending <= 1'b0;
            end

            if (pcm_valid && pcm_ready) begin
                pcm_valid <= 1'b0;
                pcm_gap <= 1'b0;
            end

            if (payload_fire) begin
                case (state)
                ST_IDLE: begin
                    packet_length <= payload_length;
                    header_index <= 5'd1;
                    packet_seq <= 32'd0;
                    // Build last_seq + 1 a byte at a time during the header.
                    // The four 8-bit stages keep the old 32-bit incrementer
                    // off the packet-end sequence-counter enable path.
                    seq_increment_carry <= 1'b1;
                    packet_seq_mismatch <= 1'b0;
                    frame_count_lo <= 8'd0;
                    frame_count_hi <= 8'd0;
                    flags_lo <= 8'd0;
                    packet_keys0 <= 32'd0;
                    packet_keys1 <= 32'd0;
                    packet_keys2 <= 32'd0;
                    sample_byte_index <= 2'd0;
                    if (payload_length < 16'd36 || payload_last || payload_data != 8'h50) begin
                        state <= payload_last ? ST_IDLE : ST_DROP;
                    end else begin
                        state <= ST_HEADER;
                    end
                end
                ST_HEADER: begin
                    if (payload_last) begin
                        // A legal PCM1 header always has at least one sample.
                        state <= ST_IDLE;
                        header_index <= 5'd0;
                    end else begin
                        case (header_index)
                        5'd1: begin
                            if (payload_data != 8'h43) state <= ST_DROP;
                            expected_seq[7:0] <= last_seq[7:0] + 8'd1;
                            seq_increment_carry <= (last_seq[7:0] == 8'hFF);
                        end
                        5'd2: begin
                            if (payload_data != 8'h4D) state <= ST_DROP;
                            expected_seq[15:8] <= last_seq[15:8] + seq_increment_carry;
                            seq_increment_carry <= seq_increment_carry &&
                                                   (last_seq[15:8] == 8'hFF);
                        end
                        5'd3: begin
                            if (payload_data != 8'h31) state <= ST_DROP;
                            expected_seq[23:16] <= last_seq[23:16] + seq_increment_carry;
                            seq_increment_carry <= seq_increment_carry &&
                                                   (last_seq[23:16] == 8'hFF);
                        end
                        5'd4: packet_seq[7:0] <= payload_data;
                        5'd5: begin
                            packet_seq[15:8] <= payload_data;
                            expected_seq[31:24] <= last_seq[31:24] + seq_increment_carry;
                        end
                        5'd6: packet_seq[23:16] <= payload_data;
                        5'd7: begin
                            packet_seq[31:24] <= payload_data;
                            packet_seq_mismatch <=
                                ({payload_data, packet_seq[23:0]} != expected_seq);
                        end
                        5'd8: if (payload_data != 8'h44) state <= ST_DROP;
                        5'd9: if (payload_data != 8'hAC) state <= ST_DROP;
                        5'd10: if (payload_data != 8'h00) state <= ST_DROP;
                        5'd11: if (payload_data != 8'h00) state <= ST_DROP;
                        5'd12: frame_count_lo <= payload_data;
                        5'd13: frame_count_hi <= payload_data;
                        5'd14: flags_lo <= payload_data;
                        5'd15: if (payload_data != 8'h00 || flags_lo[7:1] != 0)
                                   state <= ST_DROP;
                        5'd16: packet_keys0[7:0] <= payload_data;
                        5'd17: packet_keys0[15:8] <= payload_data;
                        5'd18: packet_keys0[23:16] <= payload_data;
                        5'd19: packet_keys0[31:24] <= payload_data;
                        5'd20: packet_keys1[7:0] <= payload_data;
                        5'd21: packet_keys1[15:8] <= payload_data;
                        5'd22: packet_keys1[23:16] <= payload_data;
                        5'd23: packet_keys1[31:24] <= payload_data;
                        5'd24: packet_keys2[7:0] <= payload_data;
                        5'd25: packet_keys2[15:8] <= payload_data;
                        5'd26: packet_keys2[23:16] <= payload_data;
                        5'd27: if (payload_data != 8'h00) state <= ST_DROP;
                        5'd28, 5'd29, 5'd30, 5'd31:
                            if (payload_data != 8'h00) state <= ST_DROP;
                        default: state <= ST_DROP;
                        endcase

                        if (header_index == 5'd31) begin
                            if (state == ST_HEADER &&
                                decoded_frame_count >= 16'd1 &&
                                decoded_frame_count <= 16'd248 &&
                                decoded_length == {1'b0, packet_length} &&
                                flags_lo[7:1] == 0 && payload_data == 8'h00) begin
                                state <= ST_PCM;
                                frames_left <= decoded_frame_count[8:0];
                                data_bytes_left <= decoded_frame_count[10:0] << 2;
                                data_bytes_final <= 1'b0;
                                packet_keys_valid <= flags_lo[0];
                                sample_byte_index <= 2'd0;
                            end else begin
                                state <= ST_DROP;
                            end
                        end else begin
                            header_index <= header_index + 1'b1;
                        end
                    end
                end
                ST_PCM: begin
                    // payload_last must agree with the validated UDP length and
                    // the PCM frame count. Discard an incomplete current sample.
                    if (payload_last != data_bytes_final) begin
                        sample_byte_index <= 2'd0;
                        state <= payload_last ? ST_IDLE : ST_DROP;
                        data_bytes_left <= 11'd0;
                        data_bytes_final <= 1'b0;
                    end else begin
                        data_bytes_left <= data_bytes_left - 1'b1;
                        data_bytes_final <= (data_bytes_left == 11'd2);
                        case (sample_byte_index)
                        2'd0: begin
                            sample_l[7:0] <= payload_data;
                            sample_byte_index <= 2'd1;
                        end
                        2'd1: begin
                            sample_l[15:8] <= payload_data;
                            sample_byte_index <= 2'd2;
                        end
                        2'd2: begin
                            sample_r_lo[7:0] <= payload_data;
                            sample_byte_index <= 2'd3;
                        end
                        2'd3: begin
                            pcm_data <= decoded_pcm_word;
                            pcm_valid <= 1'b1;
                            pcm_gap <= (frames_left == decoded_frame_count) &&
                                       seq_seen && packet_seq_mismatch;
                            pcm_last <= (frames_left == 9'd1);
                            sample_byte_index <= 2'd0;
                            frames_left <= frames_left - 1'b1;
                            if (payload_last) begin
                                state <= ST_IDLE;
                                if (seq_seen && packet_seq_mismatch) begin
                                    seq_gap <= 1'b1;
                                    if (seq_gap_count != 32'hFFFF_FFFF)
                                        seq_gap_count <= seq_gap_count + 1'b1;
                                end
                                last_seq <= packet_seq;
                                seq_seen <= 1'b1;
                                if (packet_keys_valid)
                                    key_commit_pending <= 1'b1;
                            end
                        end
                        endcase
                    end
                end
                ST_DROP: begin
                    if (payload_last) state <= ST_IDLE;
                end
                default: state <= ST_IDLE;
                endcase
            end
        end
    end
endmodule
