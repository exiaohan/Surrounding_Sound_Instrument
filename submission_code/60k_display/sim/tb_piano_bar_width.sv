`timescale 1ns/1ps
module tb_piano_bar_width;
    reg clk=0, reset=1;
    always #3.333 clk=~clk;
    reg [13:0] pixel_x=0,pixel_y=0;
    wire [10:0] map_addr;
    wire [31:0] map_data;
    wire [11:0] hist_addr_a,hist_addr_b;
    reg [7:0] hist_data_a=0,hist_data_b=0;
    reg [127:0] key_held={40'd0,{88{1'b1}}};
    reg [7:0] hist_now=0;
    wire [6:0] dsp_addr;
    reg [7:0] dsp_h_l=0,dsp_h_r=0;
    wire [9:0] wav_addr;
    reg [15:0] wav_l=0,wav_r=0;
    wire [12:0] lis_addr;
    reg [15:0] lis_new=0,lis_old=0;
    reg stream_active=0;
    reg [4:0] audio_level_l=0,audio_level_r=0; reg [7:0] peak_h_l=0, peak_h_r=0; reg [4:0] buf_level=0; reg underrun_recent=0, ddr_ok=0, ddr_fault=0;
    wire [23:0] video_pixel;
    spectrum_render dut(.*);
    piano_map_rom u_keys(.clk(clk),.addr(map_addr),.data(map_data));
    reg [31:0] original_keys[0:2047];
    integer center[0:87],count[0:87];
    integer active_lane=0,case_lane[0:8];
    reg [13:0] tx[0:8],ty[0:8];
    reg valid=0,tv[0:8];
    integer i,j,k,note,first_x,last_x,checked=0,black,expected_bar;
    function is_bar_color(input [23:0] c);
        begin
            // Bars now use a note-continuous RGB gradient, so classify the
            // rendered pixels by brightness instead of the former palette.
            is_bar_color = (c[23:16] > 8'd32) ||
                           (c[15:8] > 8'd38) || (c[7:0] > 8'd50);
        end
    endfunction
    always @(posedge clk) begin
        hist_data_a <= (hist_addr_a[11:5] == active_lane) ? 8'hff : 8'h00;
        tx[0]<=pixel_x; ty[0]<=pixel_y; tv[0]<=valid; case_lane[0]<=active_lane;
        for(k=1;k<9;k=k+1) begin
            tx[k]<=tx[k-1];ty[k]<=ty[k-1];tv[k]<=tv[k-1];case_lane[k]<=case_lane[k-1];
        end
        #1;
        if(tv[8] && ty[8]==500 && tx[8]>0 && tx[8]<1279) begin
            expected_bar=(tx[8]>=center[case_lane[8]]-5 && tx[8]<center[case_lane[8]]+5);
            if(is_bar_color(video_pixel) != expected_bar)
                $fatal(1,"equal-width bar mismatch note=%0d x=%0d center=%0d color=%h",
                       case_lane[8]+21,tx[8],center[case_lane[8]],video_pixel);
            if(is_bar_color(video_pixel)) count[case_lane[8]]=count[case_lane[8]]+1;
            checked=checked+1;
        end
        if(tv[8] && tx[8]==1919 && video_pixel!==24'h26364B)
            $fatal(1,"right-edge color leak at y=%0d color=%h",ty[8],video_pixel);
    end
    initial begin
        $readmemh("piano_map.mem",original_keys);
        for(i=0;i<88;i=i+1) begin
            note=i+21;count[i]=0; first_x=-1;last_x=-1;
            black=(note%12==1 || note%12==3 || note%12==6 || note%12==8 || note%12==10);
            for(j=0;j<1280;j=j+1) begin
                if(black ? (original_keys[j][6:0]==note && original_keys[j][7]) : (original_keys[j][15:9]==note)) begin
                    if(first_x<0) first_x=j;
                    last_x=j;
                end
            end
            if(first_x<0) $fatal(1,"missing real-key geometry note=%0d",note);
            center[i]=(first_x+last_x)/2;
        end
        repeat(12) @(negedge clk); reset=0;
        repeat(12) @(negedge clk);
        for(i=0;i<88;i=i+1) begin
            active_lane=i;
            for(j=0;j<1920;j=j+1) begin
                @(negedge clk);pixel_x=j;pixel_y=500;valid=1;
            end
        end
        @(negedge clk);valid=0;
        repeat(20) @(negedge clk);
        for(i=0;i<88;i=i+1)
            if(count[i]!=10) $fatal(1,"note %0d rendered %0d bar pixels, expected 10",i+21,count[i]);
        $display("TB_PIANO_BAR_WIDTH_PASS notes=88 width=10 geometry=real-key-centers checked=%0d",checked);
        $finish;
    end
endmodule
