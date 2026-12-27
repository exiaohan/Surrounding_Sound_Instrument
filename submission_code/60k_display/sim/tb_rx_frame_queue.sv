`timescale 1ns/1ps
module tb_rx_frame_queue;
    localparam integer DEPTH = 4;
    localparam integer MAX_BYTES = 8;
    reg clk = 0;
    reg rst_n = 0;
    always #5 clk = ~clk;

    reg [7:0] s_data = 0;
    reg s_valid = 0, s_last = 0, s_error = 0;
    wire [7:0] m_data;
    wire m_valid, m_last, m_error;
    reg m_ready = 0;
    wire [31:0] dropped_frame_count;
    wire [$clog2(DEPTH+1)-1:0] queued_frames;
    rx_frame_queue #(.DEPTH(DEPTH), .MAX_FRAME_BYTES(MAX_BYTES)) dut (
        .clk(clk), .rst_n(rst_n), .s_data(s_data), .s_valid(s_valid),
        .s_last(s_last), .s_error(s_error), .m_data(m_data),
        .m_valid(m_valid), .m_last(m_last), .m_error(m_error),
        .m_ready(m_ready), .dropped_frame_count(dropped_frame_count),
        .queued_frames(queued_frames)
    );

    reg [7:0] expected_data [0:63];
    reg expected_last [0:63], expected_error [0:63];
    integer expected_count = 0, received_count = 0, errors = 0;
    reg was_stalled = 0;
    reg [9:0] held_word;

    always @(posedge clk) begin
        if (!rst_n) was_stalled = 0;
        else begin
            if (was_stalled && ({m_last,m_error,m_data} !== held_word)) begin
                $display("FAIL output changed during backpressure"); errors = errors + 1;
            end
            was_stalled = m_valid && !m_ready;
            if (was_stalled) held_word = {m_last,m_error,m_data};
            if (m_valid && m_ready) begin
                if (received_count >= expected_count ||
                    m_data !== expected_data[received_count] ||
                    m_last !== expected_last[received_count] ||
                    m_error !== expected_error[received_count]) begin
                    $display("FAIL output[%0d] data=%02x last=%0d error=%0d",
                        received_count,m_data,m_last,m_error);
                    errors = errors + 1;
                end
                received_count = received_count + 1;
            end
        end
    end

    task automatic append_expected(input integer id, input integer n, input integer err_index);
        integer k;
        begin
            for (k=0;k<n;k=k+1) begin
                expected_data[expected_count] = (id*16+k) & 8'hff;
                expected_last[expected_count] = (k==n-1);
                expected_error[expected_count] = (k==err_index);
                expected_count = expected_count + 1;
            end
        end
    endtask

    task automatic send_frame(input integer id, input integer n, input integer err_index);
        integer k;
        begin
            for (k=0;k<n;k=k+1) begin
                @(negedge clk);
                s_valid=1; s_data=(id*16+k)&8'hff;
                s_last=(k==n-1); s_error=(k==err_index);
            end
            @(negedge clk); s_valid=0; s_last=0; s_error=0;
        end
    endtask

    task automatic wait_for_count(input integer n);
        integer timeout;
        begin
            timeout=0;
            while (received_count<n && timeout<200) begin
                @(posedge clk); #1; timeout=timeout+1;
            end
            if (received_count != n) begin
                $display("FAIL timeout waiting for %0d bytes, got %0d",n,received_count);
                errors=errors+1;
            end
        end
    endtask

    integer k;
    initial begin
        repeat(3) @(negedge clk); rst_n=1;

        // Fill all four banks while the consumer is stalled, then overflow a
        // complete fifth frame. The stalled head must remain unchanged.
        append_expected(1,3,-1); send_frame(1,3,-1);
        append_expected(2,4,2);  send_frame(2,4,2);
        append_expected(3,2,-1); send_frame(3,2,-1);
        append_expected(4,5,-1); send_frame(4,5,-1);
        send_frame(5,3,-1);
        repeat(3) @(posedge clk);
        if (queued_frames != DEPTH || dropped_frame_count != 1 || !m_valid ||
            m_data != 8'h10 || m_last || m_error) begin
            $display("FAIL full queue status count=%0d dropped=%0d valid=%0d data=%02x",
                queued_frames,dropped_frame_count,m_valid,m_data);
            errors=errors+1;
        end
        repeat(4) @(posedge clk);
        if (!m_valid || m_data != 8'h10) begin
            $display("FAIL stalled head was not retained"); errors=errors+1;
        end

        m_ready=1;
        wait_for_count(expected_count);
        @(negedge clk); m_ready=0;
        repeat(2) @(posedge clk);
        if (queued_frames != 0) begin $display("FAIL queue did not drain"); errors=errors+1; end

        // Exact bank capacity is legal. One byte beyond capacity is discarded
        // as a whole frame, and the following frame must start at byte zero.
        append_expected(6,MAX_BYTES,-1); send_frame(6,MAX_BYTES,-1);
        send_frame(7,MAX_BYTES+1,-1);
        append_expected(8,1,0); send_frame(8,1,0);
        if (dropped_frame_count != 2) begin
            $display("FAIL drop count after oversize=%0d",dropped_frame_count); errors=errors+1;
        end
        m_ready=1;
        wait_for_count(expected_count);
        @(negedge clk); m_ready=0;
        repeat(2) @(posedge clk);
        if (queued_frames != 0) begin $display("FAIL final queue not empty"); errors=errors+1; end

        if (errors==0)
            $display("PASS tb_rx_frame_queue four-bank atomic publish, overflow, oversize, error and stall");
        else $display("FAIL tb_rx_frame_queue errors=%0d",errors);
        $finish;
    end

    initial begin
        #100000;
        $display("FAIL tb_rx_frame_queue timeout");
        $finish;
    end
endmodule
