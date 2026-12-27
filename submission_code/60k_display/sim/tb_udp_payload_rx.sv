`timescale 1ns/1ps
module tb_udp_payload_rx;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst_n = 0;
    reg [7:0] rx_data = 0;
    reg rx_valid = 0, rx_last = 0, rx_error = 0;
    wire [7:0] payload_data;
    wire payload_valid;
    wire rx_ready;
    wire [15:0] payload_length;
    reg payload_ready = 1;
    wire packet_drop;
    reg [7:0] observed [0:4095];
    integer observed_count = 0;
    integer fails = 0;
    integer stall_errors = 0;
    reg stalled_last_cycle = 0;
    reg [7:0] stalled_data;
    reg [7:0] pkt [0:1100];
    integer frame_n;
    integer i, j, sum;
    integer payload_n;

    udp_payload_rx #(.MAX_PAYLOAD(1024)) dut (
        .clk(clk), .rst_n(rst_n), .rx_data(rx_data), .rx_valid(rx_valid),
        .rx_last(rx_last), .rx_error(rx_error), .payload_data(payload_data),
        .rx_ready(rx_ready),
        .payload_valid(payload_valid), .payload_ready(payload_ready), .packet_drop(packet_drop),
        .payload_length(payload_length), .payload_last()
    );

    always @(posedge clk)
        if (payload_valid && payload_ready) begin
            observed[observed_count] <= payload_data;
            observed_count <= observed_count + 1;
        end

    // A synchronous RAM output register must hold both valid and data through
    // any downstream stall; catch accidental re-reads while backpressured.
    always @(posedge clk) begin
        if (!rst_n) begin
            stalled_last_cycle <= 1'b0;
        end else begin
            if (stalled_last_cycle && (!payload_valid || payload_data !== stalled_data)) begin
                $display("FAIL PAYLOAD output changed while stalled at %0t", $time);
                stall_errors = stall_errors + 1;
            end
            stalled_last_cycle <= payload_valid && !payload_ready;
            if (payload_valid && !payload_ready) stalled_data <= payload_data;
        end
    end

    task automatic make_packet;
        input integer n;
        input integer bad_ip;
        input integer bad_udp;
        input integer foreign_mac;
        input integer fragmented;
        input integer zero_udp_sum;
        input integer pad_frame;
        reg [15:0] ipcs, udpcs;
        integer k, s;
        begin
            payload_n = n;
            for (k=0; k<1101; k=k+1) pkt[k]=0;
            pkt[0]=8'h02; pkt[1]=0; pkt[2]=0; pkt[3]=0; pkt[4]=0; pkt[5]=8'h60;
            if (foreign_mac) pkt[5]=8'h61;
            pkt[6]=8'h02; pkt[11]=1;
            pkt[12]=8'h08; pkt[13]=0;
            pkt[14]=8'h45; pkt[15]=0;
            pkt[16]=(28+n)>>8; pkt[17]=(28+n)&255;
            pkt[18]=0; pkt[19]=1;
            pkt[20]=fragmented ? 8'h20 : 0; pkt[21]=0;
            pkt[22]=64; pkt[23]=17;
            pkt[26]=192; pkt[27]=168; pkt[28]=1; pkt[29]=2;
            pkt[30]=192; pkt[31]=168; pkt[32]=1; pkt[33]=60;
            s=0;
            for(k=14;k<34;k=k+2) s=s+(pkt[k]<<8)+pkt[k+1];
            while(s>>16) s=(s&65535)+(s>>16);
            ipcs=(~s)&65535;
            if (bad_ip) ipcs=ipcs^16'h0001;
            pkt[24]=ipcs>>8; pkt[25]=ipcs&255;
            pkt[34]=12; pkt[35]=34;
            pkt[36]=19; pkt[37]=140; // 5004
            pkt[38]=(8+n)>>8; pkt[39]=(8+n)&255;
            pkt[40]=0; pkt[41]=0;
            for(k=0;k<n;k=k+1) pkt[42+k]=(8'h30+k)&8'h7f;
            if (!zero_udp_sum) begin
                s=192*256+168; // source address 192.168.1.2
                s=s+258;       // 1.2
                s=s+192*256+168; s=s+316; // destination 192.168.1.60
                s=s+17+(8+n);
                for(k=34;k<34+8+n;k=k+2)
                    s=s+(pkt[k]<<8)+((k+1<34+8+n)?pkt[k+1]:0);
                while(s>>16) s=(s&65535)+(s>>16);
                udpcs=(~s)&65535;
                if(udpcs==0) udpcs=16'hffff;
                if (bad_udp) udpcs=udpcs^16'h0001;
                pkt[40]=udpcs>>8; pkt[41]=udpcs&255;
            end
            frame_n=42+n;
            if (frame_n<60) begin
                for(k=frame_n;k<60;k=k+1) pkt[k]=0;
                frame_n=60;
            end
        end
    endtask

    task automatic send_frame;
        input integer truncate_one;
        input integer inject_error;
        integer k, nsend;
        begin
            nsend=frame_n-truncate_one;
            for(k=0;k<nsend;k=k+1) begin
                @(negedge clk); rx_valid=1; rx_data=pkt[k];
                rx_last=(k==nsend-1); rx_error=(inject_error && k==nsend-1);
            end
            @(negedge clk); rx_valid=0; rx_last=0; rx_error=0;
        end
    endtask

    task automatic repair_checksums;
        reg [15:0] c;
        integer k, s;
        begin
            pkt[24]=0; pkt[25]=0;
            s=0;
            for(k=14;k<34;k=k+2) s=s+(pkt[k]<<8)+pkt[k+1];
            while(s>>16) s=(s&65535)+(s>>16);
            c=(~s)&65535; pkt[24]=c>>8; pkt[25]=c&255;
            pkt[40]=0; pkt[41]=0;
            s=(pkt[26]<<8)+pkt[27]+(pkt[28]<<8)+pkt[29]+
              (pkt[30]<<8)+pkt[31]+(pkt[32]<<8)+pkt[33]+17+
              ((pkt[38]<<8)+pkt[39]);
            for(k=34;k<34+((pkt[38]<<8)+pkt[39]);k=k+2)
                s=s+(pkt[k]<<8)+((k+1<34+((pkt[38]<<8)+pkt[39]))?pkt[k+1]:0);
            while(s>>16) s=(s&65535)+(s>>16);
            c=(~s)&65535; if(c==0)c=16'hffff;
            pkt[40]=c>>8; pkt[41]=c&255;
        end
    endtask

    task automatic wait_cycles;
        input integer n;
        integer k;
        begin for(k=0;k<n;k=k+1) @(posedge clk); end
    endtask

    task automatic check_count;
        input integer expected;
        input [255:0] label;
        integer k;
        begin
            if (observed_count !== expected) begin
                $display("FAIL %0s: byte count %0d expected %0d", label, observed_count, expected);
                fails=fails+1;
            end else begin
                for(k=0;k<expected;k=k+1)
                    if(observed[k] !== ((8'h30+k)&8'h7f)) begin
                        $display("FAIL %0s: payload[%0d]=%02x", label,k,observed[k]);
                        fails=fails+1;
                    end
                if(fails==0) $display("PASS %0s",label);
            end
        end
    endtask

    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        make_packet(3,0,0,0,0,0,0); send_frame(0,0);
        if(rx_ready) begin $display("FAIL parser remained ready during validation"); fails=fails+1; end
        wait_cycles(1200);
        if(!rx_ready) begin $display("FAIL parser did not return ready after payload drain"); fails=fails+1; end
        check_count(3,"valid odd payload / verified UDP checksum");
        if(packet_drop) begin $display("FAIL unexpected drop flag"); fails=fails+1; end

        observed_count=0;
        make_packet(4,0,0,0,0,1,1); send_frame(0,0); wait_cycles(1200);
        check_count(4,"zero UDP checksum / Ethernet padding");

        observed_count=0;
        make_packet(5,1,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted bad IPv4 checksum"); fails=fails+1; end
        if(!packet_drop) begin $display("FAIL bad IPv4 checksum not counted"); fails=fails+1; end

        make_packet(5,0,1,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted bad UDP checksum"); fails=fails+1; end
        make_packet(5,0,0,1,0,0,0); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted foreign MAC"); fails=fails+1; end
        make_packet(5,0,0,0,1,0,0); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted fragmented IP"); fails=fails+1; end
        make_packet(5,0,0,0,0,0,0); pkt[33]=8'h3D; repair_checksums(); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted foreign IPv4 destination"); fails=fails+1; end
        make_packet(5,0,0,0,0,0,0); pkt[37]=8'h8B; repair_checksums(); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted foreign UDP port"); fails=fails+1; end
        make_packet(5,0,0,0,0,0,0); pkt[17]=8'd32; repair_checksums(); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted mismatched IP/UDP lengths"); fails=fails+1; end
        make_packet(5,0,0,0,0,0,0); send_frame(1,0); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted truncated frame"); fails=fails+1; end
        make_packet(5,0,0,0,0,0,0); send_frame(0,1); wait_cycles(1200);
        if(observed_count!=0) begin $display("FAIL accepted rx_error frame"); fails=fails+1; end

        observed_count=0;
        // The next frame begins during validation of the preceding frame.
        // RX has no ready signal, so it must be drained and dropped whole.
        make_packet(3,0,0,0,0,0,0); send_frame(0,0);
        make_packet(4,0,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        if(observed_count!=3) begin $display("FAIL validation-time frame handling, count=%0d",observed_count); fails=fails+1; end

        observed_count=0;
        // A full-size legal datagram exercises the exact payload capacity.
        // Validation needs three clocks/frame byte; the registered application
        // output needs two clocks/payload byte. Bound the complete 1066-byte
        // validation plus 1024-byte drain (about 5250 clocks) independently.
        make_packet(1024,0,0,0,0,0,0); send_frame(0,0); wait_cycles(6000);
        if(observed_count!=1024) begin $display("FAIL max payload count %0d",observed_count); fails=fails+1; end
        observed_count=0;
        make_packet(1025,0,0,0,0,0,0); send_frame(0,0); wait_cycles(2400);
        if(observed_count!=0) begin $display("FAIL accepted oversize payload"); fails=fails+1; end

        // While the prior datagram waits for downstream acceptance, drain and
        // discard the next complete frame rather than mixing the two payloads.
        payload_ready=0;
        make_packet(3,0,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        if(!payload_valid || payload_length!=3) begin
            $display("FAIL stalled payload initial length/valid: valid=%0d length=%0d",payload_valid,payload_length); fails=fails+1;
        end
        make_packet(4,0,0,0,0,0,0); send_frame(0,0); wait_cycles(4);
        if(!payload_valid || payload_length!=3) begin
            $display("FAIL incoming frame changed stalled payload length: valid=%0d length=%0d",payload_valid,payload_length); fails=fails+1;
        end
        observed_count=0; payload_ready=1; wait_cycles(8);
        if(observed_count!=3) begin $display("FAIL busy-buffer frame mixing, count=%0d",observed_count); fails=fails+1; end
        observed_count=0;
        make_packet(3,0,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        check_count(3,"valid frame after rejected frames");
        observed_count=0;
        // Irrelevant control traffic can share the NIC TX queue with PCM.
        // One complete ARP followed after the minimum12-byte-time IFG must
        // not monopolize the application validation engine.
        make_packet(5,0,0,0,0,0,0); pkt[13]=8'h06; send_frame(0,0);
        wait_cycles(12);
        make_packet(5,0,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        check_count(5,"ARP then UDP at minimumIFG");
        observed_count=0;
        make_packet(5,0,0,0,0,0,0); pkt[12]=8'h86; pkt[13]=8'hDD; send_frame(0,0);
        wait_cycles(12);
        make_packet(5,0,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        check_count(5,"IPv6 then UDP at minimumIFG");
        observed_count=0;
        make_packet(5,0,0,0,0,0,0); pkt[33]=8'h3D; repair_checksums(); send_frame(0,0);
        wait_cycles(12);
        make_packet(5,0,0,0,0,0,0); send_frame(0,0); wait_cycles(1200);
        check_count(5,"foreignIP then local UDP at minimumIFG");
        if(stall_errors) begin
            $display("FAIL %0d stalled-output stability errors", stall_errors);
            fails=fails+stall_errors;
        end
        if(fails) $fatal(1,"%0d test failures",fails);
        $display("ALL UDP PAYLOAD RX TESTS PASSED");
        $finish;
    end
endmodule
