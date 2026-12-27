`timescale 1ns/1ps
module tb_ethernet_pcm_pipeline;
    localparam integer PAYLOAD_MAX = 1024;
    localparam integer MAX_FRAMES = 4;

    reg rx_clk = 0;
    reg pcm_clk = 0;
    reg rst_n = 0;
    always #4 rx_clk = ~rx_clk;   // 125 MHz MAC RX domain
    always #10 pcm_clk = ~pcm_clk; // 50 MHz sample/playout domain

    reg [7:0] rx_data = 0;
    reg rx_valid = 0, rx_last = 0, rx_error = 0;
    wire [7:0] payload_data;
    wire payload_valid, payload_ready, payload_last;
    wire udp_rx_ready;
    wire [15:0] payload_length;
    wire packet_drop;

    wire [31:0] ingress_data;
    wire ingress_valid, ingress_ready, ingress_last;
    wire [31:0] key_bits0, key_bits1, key_bits2;
    wire key_tgl, seq_gap;
    wire [31:0] seq_gap_count;

    wire fifo_wr_ready;
    wire [31:0] fifo_rd_data;
    wire fifo_rd_valid, fifo_rd_ready;
    wire [4:0] fifo_rd_occupancy;
    wire [31:0] pcm_l, pcm_r;
    wire pcm_valid, underrun, stream_active;

    integer fifo_pushes = 0;
    integer playout_pops = 0;
    integer pcm_strobes = 0;
    integer expected_count = 0;
    integer expected_index = 0;
    reg [31:0] expected_words [0:31];
    reg [7:0] frame [0:127];
    integer frame_length = 0;
    integer failures = 0;

    udp_payload_rx #(.MAX_PAYLOAD(PAYLOAD_MAX)) u_udp (
        .clk(rx_clk), .rst_n(rst_n), .rx_data(rx_data), .rx_valid(rx_valid),
        .rx_last(rx_last), .rx_error(rx_error), .payload_data(payload_data),
        .rx_ready(udp_rx_ready),
        .payload_valid(payload_valid), .payload_ready(payload_ready),
        .payload_length(payload_length), .payload_last(payload_last),
        .packet_drop(packet_drop)
    );

    pcm_udp_ingress u_ingress (
        .clk(rx_clk), .rst_n(rst_n), .payload_data(payload_data),
        .payload_valid(payload_valid), .payload_ready(payload_ready),
        .payload_length(payload_length), .payload_last(payload_last),
        .pcm_data(ingress_data), .pcm_valid(ingress_valid),
        .pcm_ready(fifo_wr_ready), .pcm_last(ingress_last),
        .key_bits0(key_bits0), .key_bits1(key_bits1), .key_bits2(key_bits2),
        .key_tgl(key_tgl), .seq_gap(seq_gap), .seq_gap_count(seq_gap_count)
    );

    stream_async_fifo #(.ADDR_BITS(4), .DATA_WIDTH(32)) u_pcm_fifo (
        .wr_clk(rx_clk), .rd_clk(pcm_clk), .arst_n(rst_n),
        .s_data(ingress_data), .s_valid(ingress_valid), .s_ready(fifo_wr_ready),
        .m_data(fifo_rd_data), .m_valid(fifo_rd_valid), .m_ready(fifo_rd_ready),
        .rd_occupancy(fifo_rd_occupancy)
    );

    pcm_playout #(
        .CLK_HZ(1000), .SAMPLE_RATE(100), .PREFILL_FRAMES(4),
        .LEVEL_WIDTH(5)
    ) u_playout (
        .clk(pcm_clk), .rst_n(rst_n), .m_data(fifo_rd_data),
        .m_valid(fifo_rd_valid), .m_ready(fifo_rd_ready),
        .fifo_level(fifo_rd_occupancy), .pcm_l(pcm_l), .pcm_r(pcm_r),
        .pcm_valid(pcm_valid), .underrun(underrun), .stream_active(stream_active)
    );

    function automatic [15:0] sample_left(input integer pattern, input integer index);
        begin
            case (pattern)
            0: case(index) 0:sample_left=16'h8000; 1:sample_left=16'hFFFF; 2:sample_left=16'h1234; default:sample_left=16'h0000; endcase
            1: case(index) 0:sample_left=16'h0001; 1:sample_left=16'h7FFE; 2:sample_left=16'h8002; default:sample_left=16'hDEAD; endcase
            default: case(index) 0:sample_left=16'hFEDC; 1:sample_left=16'h8000; 2:sample_left=16'h4567; default:sample_left=16'hA55A; endcase
            endcase
        end
    endfunction

    function automatic [15:0] sample_right(input integer pattern, input integer index);
        begin
            case (pattern)
            0: case(index) 0:sample_right=16'h7FFF; 1:sample_right=16'h8001; 2:sample_right=16'hFEDC; default:sample_right=16'h8000; endcase
            1: case(index) 0:sample_right=16'hFFFF; 1:sample_right=16'h0000; 2:sample_right=16'hFFFF; default:sample_right=16'h7FFF; endcase
            default: case(index) 0:sample_right=16'h1357; 1:sample_right=16'h2468; 2:sample_right=16'h8000; default:sample_right=16'hFFFF; endcase
            endcase
        end
    endfunction

    task automatic append_expected(input integer pattern, input integer count_frames);
        integer n;
        begin
            for (n=0; n<count_frames; n=n+1) begin
                expected_words[expected_count] = {sample_right(pattern,n),sample_left(pattern,n)};
                expected_count = expected_count + 1;
            end
        end
    endtask

    function automatic [15:0] ip_checksum;
        integer n;
        reg [31:0] sum;
        begin
            sum = 0;
            for (n=14; n<34; n=n+2)
                sum = sum + {frame[n],frame[n+1]};
            while (sum >> 16) sum = (sum & 32'hFFFF) + (sum >> 16);
            ip_checksum = ~sum[15:0];
        end
    endfunction

    function automatic [15:0] udp_checksum(input integer udp_bytes);
        integer n;
        reg [31:0] sum;
        reg [15:0] word_value;
        begin
            sum = 0;
            for (n=26; n<34; n=n+2)
                sum = sum + {frame[n],frame[n+1]};
            sum = sum + 16'h0011 + udp_bytes;
            for (n=0; n<udp_bytes; n=n+2) begin
                word_value = {frame[34+n], (n+1 < udp_bytes) ? frame[35+n] : 8'h00};
                sum = sum + word_value;
            end
            while (sum >> 16) sum = (sum & 32'hFFFF) + (sum >> 16);
            udp_checksum = ~sum[15:0];
            if (udp_checksum == 0) udp_checksum = 16'hFFFF;
        end
    endfunction

    task automatic build_packet(
        input integer sequence_number,
        input integer count_frames,
        input integer keys_enabled,
        input integer pattern,
        input integer corrupt_udp,
        input integer corrupt_header
    );
        integer payload_bytes, ip_bytes, udp_bytes, n, base;
        reg [15:0] csum;
        reg [15:0] lv, rv;
        begin
            payload_bytes = 32 + count_frames*4;
            ip_bytes = 20 + 8 + payload_bytes;
            udp_bytes = 8 + payload_bytes;
            frame_length = 14 + ip_bytes;
            for (n=0; n<128; n=n+1) frame[n] = 0;

            // Ethernet II destination/source and IPv4 type.
            frame[0]=8'h02; frame[1]=0; frame[2]=0; frame[3]=0; frame[4]=0; frame[5]=8'h60;
            frame[6]=8'h02; frame[7]=8'h11; frame[8]=8'h22; frame[9]=8'h33; frame[10]=8'h44; frame[11]=8'h55;
            frame[12]=8'h08; frame[13]=8'h00;

            // IPv4 v4/IHL5, total length, DF clear, TTL 64, UDP, addresses.
            frame[14]=8'h45; frame[15]=0;
            frame[16]=ip_bytes[15:8]; frame[17]=ip_bytes[7:0];
            frame[18]=0; frame[19]=sequence_number[7:0];
            frame[20]=0; frame[21]=0; frame[22]=64; frame[23]=17;
            frame[24]=0; frame[25]=0;
            frame[26]=192; frame[27]=168; frame[28]=1; frame[29]=10;
            frame[30]=192; frame[31]=168; frame[32]=1; frame[33]=60;

            // UDP source/destination ports and exact datagram length.
            frame[34]=8'h12; frame[35]=8'h34;
            frame[36]=8'h13; frame[37]=8'h8C;
            frame[38]=udp_bytes[15:8]; frame[39]=udp_bytes[7:0];
            frame[40]=0; frame[41]=0;

            // PCM1 header: sequence LE, 44100 Hz LE, frame count LE,
            // flags, three 32-bit note maps, and reserved bytes.
            base = 42;
            frame[base+0]=corrupt_header ? 8'h51 : 8'h50;
            frame[base+1]=8'h43; frame[base+2]=8'h4D; frame[base+3]=8'h31;
            frame[base+4]=sequence_number[7:0]; frame[base+5]=sequence_number[15:8];
            frame[base+6]=sequence_number[23:16]; frame[base+7]=sequence_number[31:24];
            frame[base+8]=8'h44; frame[base+9]=8'hAC; frame[base+10]=0; frame[base+11]=0;
            frame[base+12]=count_frames[7:0]; frame[base+13]=count_frames[15:8];
            frame[base+14]=keys_enabled ? 8'h01 : 8'h00; frame[base+15]=0;
            frame[base+16]=8'h21; frame[base+17]=0; frame[base+18]=0; frame[base+19]=8'h80;
            frame[base+20]=8'h02; frame[base+21]=0; frame[base+22]=8'h01; frame[base+23]=0;
            frame[base+24]=8'h80; frame[base+25]=0; frame[base+26]=0; frame[base+27]=0;
            frame[base+28]=0; frame[base+29]=0; frame[base+30]=0; frame[base+31]=0;
            for (n=0; n<count_frames; n=n+1) begin
                lv = sample_left(pattern,n);
                rv = sample_right(pattern,n);
                frame[base+32+n*4+0]=lv[7:0];
                frame[base+32+n*4+1]=lv[15:8];
                frame[base+32+n*4+2]=rv[7:0];
                frame[base+32+n*4+3]=rv[15:8];
            end

            csum = ip_checksum();
            frame[24]=csum[15:8]; frame[25]=csum[7:0];
            csum = udp_checksum(udp_bytes);
            if (corrupt_udp) csum = csum ^ 16'h0001;
            frame[40]=csum[15:8]; frame[41]=csum[7:0];
        end
    endtask

    task automatic send_mac_frame;
        integer n;
        begin
            for (n=0; n<frame_length; n=n+1) begin
                @(negedge rx_clk);
                rx_valid = 1;
                rx_data = frame[n];
                rx_last = (n == frame_length-1);
                rx_error = 0;
                @(posedge rx_clk); #1;
            end
            @(negedge rx_clk);
            rx_valid = 0; rx_last = 0; rx_error = 0; rx_data = 0;
        end
    endtask

    task automatic wait_rx_cycles(input integer cycles);
        repeat (cycles) @(posedge rx_clk);
    endtask

    task automatic wait_playout_pops(input integer target);
        integer guard;
        begin
            guard = 0;
            while (playout_pops < target && guard < 2000) begin
                @(negedge pcm_clk); guard = guard + 1;
            end
            if (playout_pops < target) $fatal(1, "timeout waiting for playout pop %0d", target);
        end
    endtask

    reg was_ready;
    reg [31:0] transferred_word;
    integer last_tick = -1;
    integer pcm_cycle = 0;
    always @(posedge pcm_clk) begin
        if (!rst_n) begin
            last_tick = -1;
        end else begin
            pcm_cycle = pcm_cycle + 1;
            was_ready = fifo_rd_ready && fifo_rd_valid;
            transferred_word = fifo_rd_data;
            if (was_ready) begin
                if (expected_index >= expected_count)
                    $fatal(1, "unexpected FIFO output %08x", transferred_word);
                if (transferred_word !== expected_words[expected_index])
                    $fatal(1, "FIFO order mismatch index=%0d got=%08x expected=%08x", expected_index, transferred_word, expected_words[expected_index]);
                expected_index = expected_index + 1;
                playout_pops = playout_pops + 1;
            end
            #1;
            if (pcm_valid) begin
                pcm_strobes = pcm_strobes + 1;
                if (last_tick >= 0 && pcm_cycle-last_tick != 10)
                    $fatal(1, "playout strobe cadence %0d clocks, expected 10", pcm_cycle-last_tick);
                last_tick = pcm_cycle;
                if (was_ready) begin
                    if (pcm_l !== {transferred_word[15:0],16'b0} ||
                        pcm_r !== {transferred_word[31:16],16'b0})
                        $fatal(1, "PCM sample mapping mismatch L=%08x R=%08x input=%08x", pcm_l, pcm_r, transferred_word);
                end else if (pcm_l !== 0 || pcm_r !== 0) begin
                    $fatal(1, "PCM was not silent without FIFO transfer");
                end
            end
        end
    end

    always @(posedge rx_clk)
        if (rst_n && ingress_valid && fifo_wr_ready)
            fifo_pushes = fifo_pushes + 1;

    integer initial_strobes, baseline_pushes, baseline_pops, saved_tgl;
    initial begin
        repeat (5) @(posedge rx_clk);
        @(negedge rx_clk); rst_n = 1;
        repeat (10) @(posedge rx_clk);

        // Full valid PCM1 packet with signed edge samples and note metadata.
        append_expected(0,4);
        build_packet(100,4,1,0,0,0);
        send_mac_frame();
        if (key_tgl !== 0) $fatal(1, "key metadata changed before a complete accepted PCM packet");
        wait_playout_pops(4);
        if (key_tgl !== 1 || key_bits0 !== 32'h8000_0021 ||
            key_bits1 !== 32'h0001_0002 || key_bits2 !== 32'h0000_0080)
            $fatal(1, "44100-header packet key metadata mismatch");
        wait_rx_cycles(100);
        if (stream_active) $fatal(1, "stream did not return to prefill after packet drain");
        initial_strobes = pcm_strobes;

        // A bad UDP checksum must be rejected before the PCM1 decoder sees it.
        baseline_pushes = fifo_pushes; baseline_pops = playout_pops; saved_tgl = key_tgl;
        build_packet(101,4,1,1,1,0);
        send_mac_frame(); wait_rx_cycles(600);
        if (fifo_pushes != baseline_pushes || playout_pops != baseline_pops || key_tgl != saved_tgl)
            $fatal(1, "bad UDP checksum leaked PCM or changed metadata");

        // Valid UDP checksum but invalid PCM1 magic is also all-or-nothing.
        build_packet(101,4,1,1,0,1);
        send_mac_frame(); wait_rx_cycles(600);
        if (fifo_pushes != baseline_pushes || playout_pops != baseline_pops ||
            key_tgl != saved_tgl || key_bits0 !== 32'h8000_0021)
            $fatal(1, "bad PCM1 header leaked samples or changed metadata");

        // Sequence 102 follows 100, so one gap must be marked. Flags are clear:
        // previously published note maps must remain unchanged.
        append_expected(1,4);
        build_packet(102,4,0,1,0,0);
        send_mac_frame();
        wait_playout_pops(baseline_pops+4);
        if (!seq_gap || seq_gap_count !== 1 || key_tgl != saved_tgl ||
            key_bits0 !== 32'h8000_0021 || key_bits1 !== 32'h0001_0002)
            $fatal(1, "sequence-gap marker or metadata hold failed");
        wait_rx_cycles(100);
        if (stream_active) $fatal(1, "post-gap stream did not return to prefill");
        if (pcm_strobes < initial_strobes + 10)
            $fatal(1, "zero PCM strobe cadence stopped during packet gaps");

        // Reset clears sequence/key state and FIFO contents, then fresh PCM
        // traffic must repopulate and play correctly.
        @(negedge rx_clk); rst_n = 0;
        repeat (5) @(posedge rx_clk);
        #1;
        if (seq_gap || seq_gap_count != 0 || key_tgl || key_bits0 != 0 ||
            fifo_rd_valid || stream_active || underrun)
            $fatal(1, "pipeline reset did not clear protocol/FIFO/playout state");
        @(negedge rx_clk); rst_n = 1;
        repeat (10) @(posedge rx_clk);
        append_expected(2,4);
        build_packet(1,4,1,2,0,0);
        send_mac_frame();
        wait_playout_pops(baseline_pops+8);
        if (!key_tgl || key_bits2 !== 32'h0000_0080)
            $fatal(1, "pipeline did not recover after reset");

        // With no more UDP frames, the sample strobe keeps running with zeros.
        begin : check_idle_strobes
            integer old_strobes;
            old_strobes = pcm_strobes;
            wait_rx_cycles(200);
            if (pcm_strobes < old_strobes + 5 || pcm_l !== 0 || pcm_r !== 0 || stream_active)
                $fatal(1, "idle pipeline did not continue zero PCM strobes");
        end

        $display("PASS tb_ethernet_pcm_pipeline UDP checksum/header, PCM1 order/44100, CDC prefill, seqgap/keys, reset recovery, zero cadence");
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1, "tb_ethernet_pcm_pipeline timeout");
    end
endmodule
