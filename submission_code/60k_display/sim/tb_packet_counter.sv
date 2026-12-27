`timescale 1ns/1ps
module tb_packet_counter;
    reg clk=0, reset=1, increment=0;
    wire [31:0] count;
    reg [31:0] expected;
    integer i;
    always #5 clk=~clk;
    packet_counter dut(.clk(clk),.reset(reset),.increment(increment),.count(count));
    task step(input bit event_on);
        begin
            @(negedge clk); increment=event_on;
            if(event_on) expected=expected+1;
            @(posedge clk); #1;
            if(count !== expected) $fatal(1,"counter mismatch %h expected %h",count,expected);
        end
    endtask
    task seed(input [31:0] value);
        begin
            @(negedge clk); increment=0;
            dut.count=value;
            dut.carry8=(value[7:0]==8'hff);
            dut.carry16=(value[15:0]==16'hffff);
            dut.carry24=(value[23:0]==24'hffffff);
            expected=value;
        end
    endtask
    initial begin
        expected=0;
        repeat(3) @(negedge clk);
        reset=0;
        for(i=0;i<1000;i=i+1) step(i%3!=0);
        seed(32'h000000fd); repeat(8) step(1);
        seed(32'h0000fffd); repeat(8) step(1);
        seed(32'h00fffffd); repeat(8) step(1);
        seed(32'hfffffffd); repeat(8) step(1);
        step(0); step(0);
        @(negedge clk); reset=1; increment=1;
        @(posedge clk); #1;
        if(count!==0) $fatal(1,"reset priority failed");
        $display("PASS packet counter consecutive events, stalls, 8/16/24/32-bit wrap and reset");
        $finish;
    end
endmodule
