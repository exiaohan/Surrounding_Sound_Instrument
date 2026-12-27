`timescale 1ns/1ps
module tb_rx_queue_udp_pcm #(
    parameter integer QUEUE_DEPTH = 4
);
    localparam integer FRAME_BYTES = 78;
    reg clk=0, rst_n=0;
    always #5 clk=~clk;

    reg [7:0] mac_data=0;
    reg mac_valid=0, mac_last=0, mac_error=0;
    wire [7:0] q_data, q_payload, raw_payload;
    wire q_valid, q_last, q_error, q_ready, q_fire;
    wire q_payload_valid, q_payload_ready, q_payload_last;
    wire raw_valid, raw_last;
    wire [15:0] q_payload_length;
    wire [31:0] dropped_frames;
    wire [$clog2(QUEUE_DEPTH+1)-1:0] queued_frames;
    reg pcm_ready=0;
    wire [31:0] pcm_data;
    wire pcm_valid, pcm_gap, pcm_last;
    wire [31:0] key0,key1,key2,gap_count;
    wire key_tgl, seq_gap;

    reg [7:0] frame [0:FRAME_BYTES-1];
    reg [31:0] expected_pcm [0:31];
    integer expected_count=0, pcm_count=0, raw_payload_count=0;
    integer errors=0, seq_number, timeout, i, raw_before, raw_burst;
    reg pcm_stalled=0;
    reg [31:0] held_pcm;

    rx_frame_queue #(.DEPTH(QUEUE_DEPTH),.MAX_FRAME_BYTES(1536)) u_queue (
        .clk(clk),.rst_n(rst_n),.s_data(mac_data),.s_valid(mac_valid),
        .s_last(mac_last),.s_error(mac_error),.m_data(q_data),
        .m_valid(q_valid),.m_last(q_last),.m_error(q_error),
        .m_ready(q_ready),.dropped_frame_count(dropped_frames),
        .queued_frames(queued_frames)
    );
    assign q_fire=q_valid && q_ready;
    udp_payload_rx u_queued_udp (
        .clk(clk),.rst_n(rst_n),.rx_data(q_data),.rx_valid(q_fire),
        .rx_last(q_last),.rx_error(q_error),.rx_ready(q_ready),
        .payload_data(q_payload),.payload_valid(q_payload_valid),
        .payload_ready(q_payload_ready),.payload_length(q_payload_length),
        .payload_last(q_payload_last),.packet_drop()
    );
    pcm_udp_ingress u_ingress (
        .clk(clk),.rst_n(rst_n),.payload_data(q_payload),
        .payload_valid(q_payload_valid),.payload_ready(q_payload_ready),
        .payload_length(q_payload_length),.payload_last(q_payload_last),
        .pcm_data(pcm_data),.pcm_valid(pcm_valid),.pcm_ready(pcm_ready),
        .pcm_gap(pcm_gap),.pcm_last(pcm_last),.key_bits0(key0),
        .key_bits1(key1),.key_bits2(key2),.key_tgl(key_tgl),
        .seq_gap(seq_gap),.seq_gap_count(gap_count)
    );

    // Direct-path reference: same MAC bytes with the original single-frame
    // parser and no queue. Count only fully accepted payload bytes.
    udp_payload_rx u_direct_udp (
        .clk(clk),.rst_n(rst_n),.rx_data(mac_data),.rx_valid(mac_valid),
        .rx_last(mac_last),.rx_error(mac_error),.rx_ready(),
        .payload_data(raw_payload),.payload_valid(raw_valid),
        .payload_ready(1'b1),.payload_length(),.payload_last(raw_last),
        .packet_drop()
    );

    always @(posedge clk) begin
        if (rst_n) begin
            if (raw_valid) raw_payload_count=raw_payload_count+1;
            if (pcm_stalled && (!pcm_valid || pcm_data !== held_pcm)) begin
                $display("FAIL PCM changed under output backpressure"); errors=errors+1;
            end
            pcm_stalled = pcm_valid && !pcm_ready;
            if (pcm_stalled) held_pcm=pcm_data;
            if (pcm_valid && pcm_ready) begin
                if (pcm_count >= expected_count || pcm_data !== expected_pcm[pcm_count] ||
                    pcm_last !== 1'b1) begin
                    $display("FAIL PCM[%0d] got=%08x expected=%08x last=%0d",
                        pcm_count,pcm_data,expected_pcm[pcm_count],pcm_last);
                    errors=errors+1;
                end
                pcm_count=pcm_count+1;
            end
        end else begin
            pcm_stalled=0;
        end
    end

    function automatic [15:0] fold_sum(input integer value);
        integer v;
        begin
            v=value;
            while (v >> 16) v=(v & 16'hffff)+(v >> 16);
            fold_sum=v[15:0];
        end
    endfunction

    task automatic build_frame(input integer seq, input integer bad_udp);
        integer k, sum;
        reg [15:0] csum;
        reg [31:0] udp_sum;
        reg [15:0] udp_csum;
        begin
            for(k=0;k<FRAME_BYTES;k=k+1) frame[k]=0;
            frame[0]=8'h02; frame[1]=0; frame[2]=0; frame[3]=0; frame[4]=0; frame[5]=8'h60;
            frame[6]=8'h02; frame[7]=8'h11; frame[8]=8'h22; frame[9]=8'h33; frame[10]=8'h44; frame[11]=8'h55;
            frame[12]=8'h08; frame[13]=8'h00;
            frame[14]=8'h45; frame[15]=0; frame[16]=0; frame[17]=64;
            frame[18]=seq[15:8]; frame[19]=seq[7:0]; frame[20]=0; frame[21]=0;
            frame[22]=64; frame[23]=17; frame[26]=192; frame[27]=168; frame[28]=1; frame[29]=2;
            frame[30]=192; frame[31]=168; frame[32]=1; frame[33]=60;
            sum=0;
            for(k=14;k<34;k=k+2) sum=sum+(frame[k]<<8)+frame[k+1];
            csum=~fold_sum(sum); frame[24]=csum[15:8]; frame[25]=csum[7:0];

            frame[34]=8'h04; frame[35]=8'hD2; // source port 1234
            frame[36]=8'h13; frame[37]=8'h8C; // destination port 5004
            frame[38]=0; frame[39]=44; frame[40]=0; frame[41]=0;
            frame[42]=8'h50; frame[43]=8'h43; frame[44]=8'h4D; frame[45]=8'h31;
            frame[46]=seq[7:0]; frame[47]=seq[15:8]; frame[48]=seq[23:16]; frame[49]=seq[31:24];
            frame[50]=8'h44; frame[51]=8'hAC; frame[52]=0; frame[53]=0;
            frame[54]=1; frame[55]=0; frame[56]=0; frame[57]=0;
            // One signed stereo sample, unique for each sequence number.
            frame[74]=seq[7:0]; frame[75]=seq[15:8];
            frame[76]=~seq[7:0]; frame[77]=~seq[15:8];
            udp_sum=(192*256+168)+(1*256+2)+(192*256+168)+(1*256+60)+17+44;
            for(k=34;k<FRAME_BYTES;k=k+2)
                udp_sum=udp_sum+(frame[k]<<8)+((k+1<FRAME_BYTES)?frame[k+1]:0);
            udp_csum=~fold_sum(udp_sum);
            if(udp_csum==0) udp_csum=16'hffff;
            if(bad_udp) udp_csum=udp_csum^16'h0001;
            frame[40]=udp_csum[15:8]; frame[41]=udp_csum[7:0];
        end
    endtask

    task automatic append_expected(input integer seq);
        begin
            expected_pcm[expected_count]={~seq[15:0],seq[15:0]};
            expected_count=expected_count+1;
        end
    endtask

    task automatic send_current_frame;
        integer k;
        begin
            for(k=0;k<FRAME_BYTES;k=k+1) begin
                @(negedge clk);
                mac_data=frame[k]; mac_valid=1; mac_last=(k==FRAME_BYTES-1); mac_error=0;
            end
            @(negedge clk); mac_valid=0; mac_last=0; mac_error=0;
            // 12 idle byte clocks model the minimum inter-frame gap in this
            // byte-per-cycle stress model.
            repeat(12) @(negedge clk);
        end
    endtask

    task automatic wait_pcm(input integer count);
        begin
            timeout=0;
            while(pcm_count<count && timeout<4000) begin @(posedge clk); #1; timeout=timeout+1; end
            if(pcm_count!=count) begin
                $display("FAIL timeout pcm=%0d expected=%0d queued=%0d dropped=%0d ready=%0d",
                    pcm_count,count,queued_frames,dropped_frames,q_ready);
                $display("DEBUG UDP state=%0d pending=%0d left=%0d prefetch=%0d ingress=%0d pcm_valid=%0d data_left=%0d",
                    u_queued_udp.state,u_queued_udp.payload_pending,u_queued_udp.payload_left,
                    u_queued_udp.payload_prefetch_valid,u_ingress.state,u_ingress.pcm_valid,
                    u_ingress.data_bytes_left);
                errors=errors+1;
            end
        end
    endtask

    initial begin
        repeat(4) @(negedge clk); rst_n=1;
        repeat(2) @(negedge clk);

        // With the original direct parser, the second and third minimum-IFG
        // frames arrive while validation is busy. The queue stores all three.
        pcm_ready=0;
        raw_before=raw_payload_count;
        for(i=0;i<3;i=i+1) begin
            seq_number=100+i; build_frame(seq_number,0); append_expected(seq_number); send_current_frame();
        end
        repeat(500) @(posedge clk);
        raw_burst=raw_payload_count-raw_before;
        timeout=0;
        while((!pcm_valid || queued_frames<1) && timeout<1000) begin @(posedge clk); #1; timeout=timeout+1; end
        if(!pcm_valid || queued_frames<1) begin
            $display("FAIL queue did not buffer frames behind stalled PCM output"); errors=errors+1;
        end
        if(raw_burst>=3*36) begin
            $display("FAIL direct parser unexpectedly accepted full burst (%0d bytes)",raw_burst); errors=errors+1;
        end
        pcm_ready=1;
        wait_pcm(3);
        repeat(40) @(posedge clk);

        // A bad UDP checksum must not publish a PCM word; a later valid frame
        // must still recover and preserve its sample boundary.
        build_frame(103,1); send_current_frame();
        repeat(500) @(posedge clk);
        if(pcm_count!=3) begin $display("FAIL bad UDP checksum emitted PCM"); errors=errors+1; end
        seq_number=104; build_frame(seq_number,0); append_expected(seq_number); send_current_frame();
        wait_pcm(4);
        repeat(40) @(posedge clk);

        // Hold one PCM sample. The parser may already have admitted one more
        // frame before its own payload stage blocks; QUEUE_DEPTH more frames
        // fit in the queue and the next one is dropped whole and counted.
        pcm_ready=0;
        seq_number=200; build_frame(seq_number,0); append_expected(seq_number); send_current_frame();
        timeout=0;
        while(!pcm_valid && timeout<1000) begin @(posedge clk); #1; timeout=timeout+1; end
        if(!pcm_valid) begin $display("FAIL did not reach deliberate PCM stall"); errors=errors+1; end
        for(i=0;i<QUEUE_DEPTH+2;i=i+1) begin
            seq_number=201+i; build_frame(seq_number,0);
            if(i<QUEUE_DEPTH+1) append_expected(seq_number);
            send_current_frame();
        end
        if(dropped_frames!=1 || queued_frames!=QUEUE_DEPTH) begin
            $display("FAIL overflow telemetry/drop policy queued=%0d dropped=%0d",queued_frames,dropped_frames);
            errors=errors+1;
        end
        pcm_ready=1;
        wait_pcm(QUEUE_DEPTH+6);
        repeat(100) @(posedge clk);
        if(queued_frames!=0) begin $display("FAIL buffered frames did not drain"); errors=errors+1; end
        seq_number=203+QUEUE_DEPTH; build_frame(seq_number,0); append_expected(seq_number); send_current_frame();
        wait_pcm(QUEUE_DEPTH+7);
        if(dropped_frames!=1) begin $display("FAIL drop counter changed unexpectedly"); errors=errors+1; end

        if(errors==0)
            $display("PASS tb_rx_queue_udp_pcm queued burst, UDP checksum, PCM backpressure, overflow and recovery; direct_bytes=%0d",raw_burst);
        else $display("FAIL tb_rx_queue_udp_pcm errors=%0d direct_bytes=%0d",errors,raw_burst);
        $finish;
    end
    initial begin #500000; $display("FAIL tb_rx_queue_udp_pcm watchdog"); $finish; end
endmodule
