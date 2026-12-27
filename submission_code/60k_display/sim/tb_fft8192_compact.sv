`timescale 1ns/1ps
module tb_fft8192_compact #(parameter USE_STALL=0);
    reg clk=0, rst=1, start=0;
    GSR GSR(.GSRI(~rst));
    reg [15:0] xn_re=0, xn_im=0;
    reg xn_valid=1;
    wire [12:0] idx;
    wire [15:0] xk_re,xk_im;
    wire sod,ipd,eod,busy,soud,opd,eoud;
    reg [31:0] input_vec [0:8191];
    integer in_fd,out_fd,sent,accepted,produced,cycles,done_cycle;
    integer i;
    reg [1023:0] in_path,out_path;
    FFT_8192_compact #(.INPUT_STALLABLE(USE_STALL)) dut(.*);
    always #6.666667 clk=~clk;
    always @(negedge clk) begin
        xn_valid=(!USE_STALL) || ((cycles%5)!=0);
        if(ipd && sent<8192) begin
            xn_re=input_vec[sent][31:16];
            xn_im=input_vec[sent][15:0];
            sent=sent+1;
        end
    end
    always @(posedge clk) begin
        cycles=cycles+1;
        if(ipd) accepted=accepted+1;
        if(opd) begin
            $fdisplay(out_fd,"%0d,%0d,%0d",idx,$signed(xk_re),$signed(xk_im));
            produced=produced+1;
        end
        if(cycles>420000) begin $display("FATAL timeout cycles=%0d",cycles); $fatal(1); end
    end
    initial begin
        sent=0;accepted=0;produced=0;cycles=0;done_cycle=-1;
        if(!$value$plusargs("INPUT=%s",in_path)) $fatal(1,"missing +INPUT");
        if(!$value$plusargs("OUTPUT=%s",out_path)) $fatal(1,"missing +OUTPUT");
        $readmemh(in_path,input_vec);
        out_fd=$fopen(out_path,"w");
        if(!out_fd) $fatal(1,"cannot open output file");
        repeat(5) @(posedge clk);
        @(negedge clk) rst=0;
        repeat(3) @(posedge clk);
        @(negedge clk) start=1;
        @(negedge clk) start=0;
        @(posedge eoud); done_cycle=cycles;
        @(posedge clk); #1;
        $fclose(out_fd);
        if(sent!=8192 || accepted!=8192 || produced!=8192 || done_cycle>420000) begin
            $display("FATAL counts sent=%0d accepted=%0d produced=%0d latency=%0d",sent,accepted,produced,done_cycle);
            $fatal(1);
        end
        $display("PASS accepted=%0d outputs=%0d latency=%0d",accepted,produced,done_cycle);
        $finish;
    end
endmodule
