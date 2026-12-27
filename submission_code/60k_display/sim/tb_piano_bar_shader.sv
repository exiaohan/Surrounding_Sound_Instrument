`timescale 1ns/1ps
module tb_piano_bar_shader;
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

    reg [31:0] key_map[0:2047];
    integer center[0:87];
    integer i,j,p,x0,x1,n,lum,prev_lum,delta,max_delta,active_lane=0;
    reg [23:0] rgb,prev_rgb;
    reg [23:0] sample_row[0:87];
    integer csv;

    task automatic sample(input integer x, input integer y, input integer lane,
                          output reg [23:0] color);
        begin
            @(negedge clk); active_lane=lane; pixel_x=x; pixel_y=y;
            repeat(12) @(posedge clk);
            #1 color=video_pixel;
        end
    endtask

    always @(posedge clk) begin
        hist_data_a <= (hist_addr_a[11:5] == active_lane) ? 8'hff : 8'h00;
        hist_data_b <= 8'h00;
    end

    initial begin
        $readmemh("piano_map.mem",key_map);
        for(i=0;i<88;i=i+1) begin
            n=i+21; x0=-1; x1=-1;
            for(j=0;j<1280;j=j+1) begin
                if(((n%12==1 || n%12==3 || n%12==6 || n%12==8 || n%12==10) && key_map[j][6:0]==n && key_map[j][7]) || ((n%12!=1 && n%12!=3 && n%12!=6 && n%12!=8 && n%12!=10) && key_map[j][15:9]==n)) begin
                    if(x0<0) x0=j;
                    x1=j;
                end
            end
            if(x0<0) $fatal(1,"missing real piano key note=%0d",n);
            center[i]=(x0+x1)/2;
        end
        csv=$fopen("piano_bar_shader.csv","w");
        if(!csv) $fatal(1,"could not open shader pixel export");
        repeat(12) @(negedge clk); reset=0;
        repeat(12) @(negedge clk);
        // Actual renderer pixels sampled at each of the 88 keyboard centers.
        // Sweep every in-track row to export the combined horizontal and
        // vertical shader response without synthesizing colors in this TB.
        for(i=0;i<88;i=i+1) begin
            prev_lum=-1;
            for(j=0;j<570;j=j+1) begin
                for(p=0;p<10;p=p+1) begin
                    sample(center[i]-5+p,360+j,i,rgb);
                    if((j==140) && (p==5)) begin
                        sample_row[i]=rgb;
                        if(rgb==24'h0B1019) $fatal(1,"missing note bar at note=%0d",i+21);
                    end
                    if(p==5) begin
                        lum=rgb[23:16]+rgb[15:8]+rgb[7:0];
                        if((j>1) && (lum<prev_lum)) $fatal(1,"vertical light fell at note=%0d row=%0d",i+21,j);
                        if((j>1) && (j<568) && (lum-prev_lum)>64) $fatal(1,"vertical step too large note=%0d row=%0d",i+21,j);
                        prev_lum=lum;
                    end
                    $fdisplay(csv,"%0d,%0d,%0d,%06x",i,j,p,rgb);
                end
            end
        end
        for(i=1;i<88;i=i+1) begin
            delta=sample_row[i][23:16]>sample_row[i-1][23:16] ? sample_row[i][23:16]-sample_row[i-1][23:16] : sample_row[i-1][23:16]-sample_row[i][23:16];
            if((sample_row[i][15:8]>sample_row[i-1][15:8] ? sample_row[i][15:8]-sample_row[i-1][15:8] : sample_row[i-1][15:8]-sample_row[i][15:8])>delta)
                delta=(sample_row[i][15:8]>sample_row[i-1][15:8] ? sample_row[i][15:8]-sample_row[i-1][15:8] : sample_row[i-1][15:8]-sample_row[i][15:8]);
            if((sample_row[i][7:0]>sample_row[i-1][7:0] ? sample_row[i][7:0]-sample_row[i-1][7:0] : sample_row[i-1][7:0]-sample_row[i][7:0])>delta)
                delta=(sample_row[i][7:0]>sample_row[i-1][7:0] ? sample_row[i][7:0]-sample_row[i-1][7:0] : sample_row[i-1][7:0]-sample_row[i][7:0]);
            if(delta>48) $fatal(1,"horizontal hue jump note=%0d delta=%0d",i+21,delta);
        end
        $fclose(csv);
        $display("TB_PIANO_BAR_SHADER_PASS notes=88 rows=570 samples=501600 hue=continuous vertical=monotonic export=piano_bar_shader.csv");
        $finish;
    end
endmodule

