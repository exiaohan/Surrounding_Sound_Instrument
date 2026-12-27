`timescale 1ns/1ps
module tb_mac_tx_frame;
    localparam integer N = 60;
    reg clk = 0;
    reg rst_n = 0;
    always #4 clk = ~clk;

    reg [8:0] s_data = 0;
    reg s_valid = 0;
    wire s_ready;
    wire [7:0] tx_data;
    wire tx_valid, tx_last;
    reg tx_ready = 0;

    mac_tx_frame #(.MAX_FRAME_BYTES(64)) dut (
        .clk(clk), .rst_n(rst_n), .s_data(s_data), .s_valid(s_valid),
        .s_ready(s_ready), .tx_data(tx_data), .tx_valid(tx_valid),
        .tx_last(tx_last), .tx_ready(tx_ready)
    );

    reg [7:0] expected [0:N-1];
    integer errors = 0;
    integer received = 0;
    integer cycle_number = 0;
    integer last_accept_cycle = -1;
    reg check_no_gaps = 0;
    reg stalled = 0;
    reg [8:0] stalled_word;

    always @(posedge clk) begin
        if (rst_n) begin
            cycle_number = cycle_number + 1;
            if (tx_valid && !tx_ready) begin
                if (stalled && {tx_last,tx_data} !== stalled_word) begin
                    $display("ERROR: TX changed under backpressure"); errors = errors + 1;
                end
                stalled = 1;
                stalled_word = {tx_last,tx_data};
            end else stalled = 0;

            if (tx_valid && tx_ready) begin
                if (tx_data !== expected[received % N]) begin
                    $display("ERROR: byte %0d got %02x expected %02x", received, tx_data, expected[received % N]);
                    errors = errors + 1;
                end
                if (tx_last !== ((received % N) == N-1)) begin
                    $display("ERROR: last marker at byte %0d", received % N); errors = errors + 1;
                end
                if (check_no_gaps && received % N != 0 && cycle_number - last_accept_cycle != 1) begin
                    $display("ERROR: TX gap before byte %0d (%0d cycles)", received % N, cycle_number-last_accept_cycle);
                    errors = errors + 1;
                end
                received = received + 1;
                last_accept_cycle = cycle_number;
            end
        end else stalled = 0;
    end

    task automatic push(input reg [7:0] value, input reg last_bit);
        begin
            @(negedge clk);
            while (!s_ready) @(negedge clk);
            s_data = {last_bit,value};
            s_valid = 1;
            @(posedge clk); #1;
            @(negedge clk); s_valid = 0;
            if (tx_valid && !last_bit) begin
                $display("ERROR: TX started before EOF"); errors = errors + 1;
            end
        end
    endtask

    task automatic push_frame;
        integer i;
        begin
            for (i=0; i<N; i=i+1) push(expected[i], i==N-1);
        end
    endtask

    integer i;
    initial begin
        for (i=0; i<N; i=i+1) expected[i] = (i * 13 + 7) & 8'hff;
        repeat (3) @(posedge clk);
        rst_n = 1;

        // Entire frame must be staged before first output; then prove a
        // ready-high MAC sees an uninterrupted stream.
        tx_ready = 1;
        push_frame();
        check_no_gaps = 1;
        wait (received == N);
        @(negedge clk); check_no_gaps = 0; tx_ready = 0;

        // Stalled output must hold the first byte and last flag stable.
        push_frame();
        repeat (4) begin
            @(posedge clk); #1;
            if (!tx_valid || tx_data !== expected[0] || tx_last) begin
                $display("ERROR: first byte not held during stall"); errors = errors + 1;
            end
        end
        tx_ready = 1;
        wait (received == 2*N);
        @(negedge clk); tx_ready = 0;

        // Oversized frame is discarded through EOF, and the following frame
        // must realign and transfer normally.
        for (i=0; i<65; i=i+1) push((i ^ 8'h5a), 0);
        push(8'hff, 1);
        repeat (3) @(posedge clk);
        if (tx_valid) begin $display("ERROR: oversized frame was transmitted"); errors = errors + 1; end
        tx_ready = 1;
        push_frame();
        wait (received == 3*N);
        @(negedge clk); tx_ready = 0;

        // Reset during collection aborts the partial frame cleanly.
        push(8'h11, 0);
        @(negedge clk); rst_n = 0; s_valid = 0;
        repeat (2) @(posedge clk);
        @(negedge clk); rst_n = 1;
        tx_ready = 1;
        push_frame();
        wait (received == 4*N);
        repeat (2) @(posedge clk);

        if (errors == 0) $display("PASS tb_mac_tx_frame");
        else $display("FAIL tb_mac_tx_frame errors=%0d", errors);
        $finish;
    end

    initial begin
        #200000;
        $display("ERROR: timeout");
        $finish;
    end
endmodule
