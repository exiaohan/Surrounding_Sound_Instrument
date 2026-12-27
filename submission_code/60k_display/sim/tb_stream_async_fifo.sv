`timescale 1ns/1ps

module tb_stream_async_fifo;
    localparam integer ADDR_BITS = 13;
    localparam integer DEPTH = 1 << ADDR_BITS;

    reg wr_clk = 1'b0;
    reg rd_clk = 1'b0;
    reg arst_n = 1'b0;
    reg [7:0] s_data = 8'h00;
    reg s_valid = 1'b0;
    wire s_ready;
    wire [7:0] m_data;
    wire m_valid;
    reg m_ready = 1'b0;
    integer errors = 0;
    integer accepted = 0;
    integer delivered = 0;
    reg [7:0] expected[$];
    reg [7:0] checked_byte;
    reg stalled_last = 1'b0;
    reg [7:0] stalled_data;

    always #5 wr_clk = ~wr_clk;
    // Offset phase and unrelated period: no coincident active clock edges.
    initial begin
        #1;
        forever #7 rd_clk = ~rd_clk;
    end

    stream_async_fifo #(.ADDR_BITS(ADDR_BITS)) dut (
        .wr_clk(wr_clk), .rd_clk(rd_clk), .arst_n(arst_n),
        .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .m_data(m_data), .m_valid(m_valid), .m_ready(m_ready)
    );

    always @(negedge arst_n) begin
        expected.delete();
        stalled_last = 1'b0;
    end

    always @(posedge wr_clk) begin
        if (arst_n && s_valid && s_ready) begin
            expected.push_back(s_data);
            accepted = accepted + 1;
        end
    end

    always @(posedge rd_clk) begin
        if (!arst_n) begin
            stalled_last = 1'b0;
        end else begin
            if (stalled_last && (!m_valid || m_data !== stalled_data)) begin
                $display("ERROR: output changed while stalled at %0t", $time);
                errors = errors + 1;
            end
            stalled_last = m_valid && !m_ready;
            if (stalled_last) stalled_data = m_data;
            if (m_valid && m_ready) begin
                if (expected.size() == 0) begin
                    $display("ERROR: unexpected output byte %02x at %0t", m_data, $time);
                    errors = errors + 1;
                end else begin
                    if (m_data !== expected[0]) begin
                        $display("ERROR: expected %02x, received %02x at %0t",
                                 expected[0], m_data, $time);
                        errors = errors + 1;
                    end
                    checked_byte = expected.pop_front();
                end
                delivered = delivered + 1;
            end
        end
    end

    task automatic send_byte(input reg [7:0] value);
        begin
            @(negedge wr_clk);
            s_data = value;
            s_valid = 1'b1;
            while (!s_ready) @(negedge wr_clk);
            @(posedge wr_clk);
            #1;
            @(negedge wr_clk);
            s_valid = 1'b0;
        end
    endtask

    task automatic drain_until_empty;
        integer guard;
        begin
            m_ready = 1'b1;
            guard = 0;
            while ((expected.size() != 0 || m_valid) && guard < 50000) begin
                @(negedge rd_clk);
                guard = guard + 1;
            end
            if (guard >= 50000) begin
                $display("ERROR: timeout waiting for FIFO drain");
                errors = errors + 1;
            end
            repeat (4) @(negedge rd_clk);
            m_ready = 1'b0;
        end
    endtask

    integer i, j, k;
    integer lfsr;
    initial begin
        repeat (4) @(negedge wr_clk);
        arst_n = 1'b1;
        repeat (5) @(negedge wr_clk);

        // Fill to the full boundary, prove all physical entries are usable.
        for (i = 0; i < DEPTH; i = i + 1)
            send_byte(i[7:0] ^ (i >> 5));
        #1;
        if (s_ready !== 1'b0) begin
            $display("ERROR: FIFO did not report full after %0d writes", DEPTH);
            errors = errors + 1;
        end
        drain_until_empty();

        // More than two full wraps, with deterministic output stalls.
        lfsr = 32'h13579bdf;
        fork
            begin
                for (j = 0; j < 20000; j = j + 1) begin
                    lfsr = (lfsr >> 1) ^ (-(lfsr & 1) & 32'hd0000001);
                    send_byte(lfsr[7:0] ^ j[7:0]);
                end
            end
            begin
                for (k = 0; k < 21000; k = k + 1) begin
                    @(negedge rd_clk);
                    m_ready = ((k % 11) > 3) && ((k % 37) != 0);
                end
                m_ready = 1'b1;
            end
        join
        drain_until_empty();

        // Reset while bytes remain in flight, then verify a clean new stream.
        m_ready = 1'b0;
        for (i = 0; i < 40; i = i + 1) send_byte(8'hA0 + i[7:0]);
        repeat (2) @(negedge wr_clk);
        arst_n = 1'b0;
        repeat (4) @(negedge wr_clk);
        repeat (4) @(negedge rd_clk);
        arst_n = 1'b1;
        repeat (5) @(negedge wr_clk);
        fork
            begin
                for (i = 0; i < 257; i = i + 1)
                    send_byte(8'h5A ^ i[7:0]);
            end
            begin
                m_ready = 1'b1;
            end
        join
        drain_until_empty();

        if (expected.size() != 0) begin
            $display("ERROR: scoreboard has %0d bytes left", expected.size());
            errors = errors + 1;
        end
        if (errors == 0)
            $display("PASS: stream_async_fifo accepted=%0d delivered=%0d", accepted, delivered);
        else
            $display("FAIL: stream_async_fifo errors=%0d accepted=%0d delivered=%0d",
                     errors, accepted, delivered);
        if (errors != 0) $fatal(1);
        $finish;
    end

    initial begin
        #5000000;
        $fatal(1, "watchdog timeout");
    end
endmodule

// Independent width check for ARP replies, where bit 8 is the final-byte flag.
module tb_stream_async_fifo_9bit;
    localparam integer ADDR_BITS = 4;
    localparam integer DEPTH = 1 << ADDR_BITS;
    reg wr_clk = 1'b0, rd_clk = 1'b0, arst_n = 1'b0;
    reg [8:0] s_data = 9'h000;
    reg s_valid = 1'b0, m_ready = 1'b0;
    wire s_ready, m_valid;
    wire [8:0] m_data;
    reg [8:0] expected[$];
    reg [8:0] held_data;
    reg was_stalled = 1'b0;
    integer errors = 0;
    integer i, j;

    always #5 wr_clk = ~wr_clk;
    initial begin
        #1;
        forever #7 rd_clk = ~rd_clk;
    end

    stream_async_fifo #(.ADDR_BITS(ADDR_BITS), .DATA_WIDTH(9)) dut (
        .wr_clk(wr_clk), .rd_clk(rd_clk), .arst_n(arst_n),
        .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .m_data(m_data), .m_valid(m_valid), .m_ready(m_ready)
    );

    always @(negedge arst_n) begin
        expected.delete();
        was_stalled = 1'b0;
    end
    always @(posedge wr_clk) begin
        if (arst_n && s_valid && s_ready) expected.push_back(s_data);
    end
    always @(posedge rd_clk) begin
        if (!arst_n) begin
            was_stalled = 1'b0;
        end else begin
            if (was_stalled && (!m_valid || m_data !== held_data)) begin
                $display("ERROR 9-bit: output changed under stall at %0t", $time);
                errors = errors + 1;
            end
            was_stalled = m_valid && !m_ready;
            if (was_stalled) held_data = m_data;
            if (m_valid && m_ready) begin
                if (expected.size() == 0 || m_data !== expected[0]) begin
                    if (expected.size() == 0)
                        $display("ERROR 9-bit: unexpected %03x", m_data);
                    else
                        $display("ERROR 9-bit: expected %03x got %03x",
                                 expected[0], m_data);
                    errors = errors + 1;
                end else begin
                    held_data = expected.pop_front();
                end
            end
        end
    end

    task automatic send_word(input reg [8:0] value);
        begin
            @(negedge wr_clk);
            s_data = value;
            s_valid = 1'b1;
            while (!s_ready) @(negedge wr_clk);
            @(posedge wr_clk);
            #1;
            @(negedge wr_clk);
            s_valid = 1'b0;
        end
    endtask

    initial begin
        repeat (4) @(negedge wr_clk);
        arst_n = 1'b1;
        repeat (5) @(negedge wr_clk);
        for (i = 0; i < DEPTH; i = i + 1)
            send_word({(i == DEPTH-1), i[7:0]});
        #1;
        if (s_ready !== 1'b0) begin
            $display("ERROR 9-bit: did not reach configured full capacity");
            errors = errors + 1;
        end
        m_ready = 1'b1;
        while (expected.size() != 0 || m_valid) @(negedge rd_clk);
        repeat (4) @(negedge rd_clk);
        m_ready = 1'b0;

        // Exercise pointer wrap and repeated transitions of the last flag.
        fork
            begin
                for (i = 0; i < 97; i = i + 1)
                    send_word({(i % 5 == 4), (i * 13) & 8'hff});
            end
            begin
                for (j = 0; j < 300; j = j + 1) begin
                    @(negedge rd_clk);
                    m_ready = ((j % 7) != 0);
                end
                m_ready = 1'b1;
            end
        join
        while (expected.size() != 0 || m_valid) @(negedge rd_clk);
        repeat (4) @(negedge rd_clk);
        if (errors == 0)
            $display("PASS: stream_async_fifo 9-bit width and last flag");
        else
            $fatal(1, "9-bit FIFO test errors=%0d", errors);
        $finish;
    end

    initial begin
        #500000;
        $fatal(1, "9-bit FIFO watchdog timeout");
    end
endmodule
