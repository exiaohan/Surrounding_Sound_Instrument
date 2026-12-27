// Small fixed-function network/audio panel. Pixel inputs are the renderer's
// input coordinates; panel_color is registered/decode-pipelined to line up with
// renderer stage 5, keeping the existing nine-cycle video path unchanged.
module status_panel (
    input  wire        pixel_clk,
    input  wire        reset,
    input  wire [13:0] pixel_x,
    input  wire [13:0] pixel_y,
    input  wire        stream_active_async,
    input  wire [4:0]  level_l,
    input  wire [4:0]  level_r,
    // Pixel-domain playout status (snapshot published every 1 ms):
    // buf_level = PCM FIFO frames / 256 (0..16), plus a 2 s sticky
    // underrun flag and the DDR bitmap ready / fault flags.
    input  wire [4:0]  buf_level,
    input  wire        underrun_recent,
    input  wire        ddr_ok,
    input  wire        ddr_fault,
    output wire [23:0] panel_color
);
    (* async_reg = "true" *) reg stream_meta, stream_sync;
    always @(posedge pixel_clk or posedge reset) begin
        if (reset) begin
            stream_meta <= 1'b0;
            stream_sync <= 1'b0;
        end else begin
            stream_meta <= stream_active_async;
            stream_sync <= stream_meta;
        end
    end

    function [34:0] glyph5x7;
        input [7:0] c;
        begin
            case (c)
            "B": glyph5x7={5'b11110,5'b10001,5'b10001,5'b11110,5'b10001,5'b10001,5'b11110};
            "F": glyph5x7={5'b11111,5'b10000,5'b10000,5'b11110,5'b10000,5'b10000,5'b10000};
            "-": glyph5x7={5'b00000,5'b00000,5'b00000,5'b11111,5'b00000,5'b00000,5'b00000};
            "A": glyph5x7={5'b01110,5'b10001,5'b10001,5'b11111,5'b10001,5'b10001,5'b10001};
            "D": glyph5x7={5'b11110,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b11110};
            "E": glyph5x7={5'b11111,5'b10000,5'b10000,5'b11110,5'b10000,5'b10000,5'b11111};
            "G": glyph5x7={5'b01111,5'b10000,5'b10000,5'b10111,5'b10001,5'b10001,5'b01111};
            "H": glyph5x7={5'b10001,5'b10001,5'b10001,5'b11111,5'b10001,5'b10001,5'b10001};
            "I": glyph5x7={5'b11111,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100,5'b11111};
            "K": glyph5x7={5'b10001,5'b10010,5'b10100,5'b11000,5'b10100,5'b10010,5'b10001};
            "L": glyph5x7={5'b10000,5'b10000,5'b10000,5'b10000,5'b10000,5'b10000,5'b11111};
            "M": glyph5x7={5'b10001,5'b11011,5'b10101,5'b10101,5'b10001,5'b10001,5'b10001};
            "N": glyph5x7={5'b10001,5'b11001,5'b10101,5'b10011,5'b10001,5'b10001,5'b10001};
            "O": glyph5x7={5'b01110,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b01110};
            "R": glyph5x7={5'b11110,5'b10001,5'b10001,5'b11110,5'b10100,5'b10010,5'b10001};
            "S": glyph5x7={5'b01111,5'b10000,5'b10000,5'b01110,5'b00001,5'b00001,5'b11110};
            "T": glyph5x7={5'b11111,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100};
            "U": glyph5x7={5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b01110};
            "W": glyph5x7={5'b10001,5'b10001,5'b10001,5'b10101,5'b10101,5'b10101,5'b01010};
            "Z": glyph5x7={5'b11111,5'b00001,5'b00010,5'b00100,5'b01000,5'b10000,5'b11111};
            "/": glyph5x7={5'b00001,5'b00010,5'b00100,5'b01000,5'b10000,5'b00000,5'b00000};
            "1": glyph5x7={5'b00100,5'b01100,5'b00100,5'b00100,5'b00100,5'b00100,5'b01110};
            "4": glyph5x7={5'b00010,5'b00110,5'b01010,5'b10010,5'b11111,5'b00010,5'b00010};
            ".": glyph5x7={5'b00000,5'b00000,5'b00000,5'b00000,5'b00000,5'b00110,5'b00110};
            default: glyph5x7=35'd0;
            endcase
        end
    endfunction

    function [7:0] header_char;
        input [3:0] i;
        begin case(i)
            0:header_char="N"; 1:header_char="E"; 2:header_char="T";
            3:header_char="W"; 4:header_char="O"; 5:header_char="R";
            6:header_char="K"; 8:header_char="A"; 9:header_char="U";
            10:header_char="D"; 11:header_char="I"; 12:header_char="O";
            default:header_char=8'd0;
        endcase end
    endfunction

    function [7:0] sub_char;
        input [3:0] i;
        input       rate;
        begin
            if (rate) begin case(i)
                0:sub_char="/"; 2:sub_char="4"; 3:sub_char="4"; 4:sub_char=".";
                5:sub_char="1"; 7:sub_char="K"; 8:sub_char="H"; 9:sub_char="Z";
                default:sub_char=8'd0;
            endcase end
            else begin case(i)
                0:sub_char="S"; 1:sub_char="T"; 2:sub_char="E";
                3:sub_char="R"; 4:sub_char="E"; 5:sub_char="O";
                default:sub_char=8'd0;
            endcase end
        end
    endfunction

    function [7:0] status_char;
        input [3:0] i;
        input       active;
        begin
            if(active) begin case(i)
                0:status_char="S"; 1:status_char="T"; 2:status_char="R";
                3:status_char="E"; 4:status_char="A"; 5:status_char="M";
                6:status_char="I"; 7:status_char="N"; 8:status_char="G";
                default:status_char=8'd0;
            endcase end
            else begin case(i)
                0:status_char="W"; 1:status_char="A"; 2:status_char="I";
                3:status_char="T"; 4:status_char="I"; 5:status_char="N";
                6:status_char="G";
                default:status_char=8'd0;
            endcase end
        end
    endfunction

    // BUFFER label, DDR state and UNDERRUN warning texts.
    function [7:0] buf_char;
        input [3:0] i;
        begin case(i)
            0:buf_char="B"; 1:buf_char="U"; 2:buf_char="F";
            3:buf_char="F"; 4:buf_char="E"; 5:buf_char="R";
            default:buf_char=8'd0;
        endcase end
    endfunction
    function [7:0] ddr_char;
        input [3:0] i;
        input       ok;
        input       fault;
        begin
            case(i)
            0:ddr_char="D"; 1:ddr_char="D"; 2:ddr_char="R";
            4:ddr_char=ok ? "O" : fault ? "E" : "-";
            5:ddr_char=ok ? "K" : fault ? "R" : "-";
            6:ddr_char=(!ok && fault) ? "R" : 8'd0;
            default:ddr_char=8'd0;
            endcase
        end
    endfunction
    function [7:0] urun_char;
        input [3:0] i;
        begin case(i)
            0:urun_char="U"; 1:urun_char="N"; 2:urun_char="D";
            3:urun_char="E"; 4:urun_char="R"; 5:urun_char="R";
            6:urun_char="U"; 7:urun_char="N";
            default:urun_char=8'd0;
        endcase end
    endfunction

    reg        in1;
    // Element-local offsets, registered from the raw pixel with x1/y1
    // (x1 = pixel_x - 1280, y1 = pixel_y[8:0]): identical values, one
    // subtractor less in front of the stage-2 glyph/character select.
    reg  [10:0] head_dx;
    reg  [10:0] sub_l_dx;
    reg  [10:0] sub_r_dx;
    reg  [10:0] big_dx;
    reg  [10:0] status_dx;
    reg  [10:0] meter_dx;
    reg  [8:0] head_dy;
    reg  [8:0] sub_dy;
    reg  [8:0] status_dy;
    reg  [10:0] buf_dx;
    reg  [10:0] bufm_dx;
    reg  [10:0] ddr_dx;
    reg  [10:0] urun_dx;
    reg  [8:0] buf_dy;
    reg  [10:0] big_dy_l;
    reg  [10:0] big_dy_r;
    reg [10:0] x1;
    reg [8:0]  y1;
    reg        stream1;
    reg [4:0]  lev_l1,lev_r1;
    reg [4:0]  buf1;
    reg        urun1, ddr_ok1, ddr_fault1;

    // Stage 2: inexpensive coordinate buckets, character selection and meter
    // segment address. Variable ROM-like glyph selection is deferred to T3.
    reg        in2, text2, meter2, meter_body2, rule2, accent2, dot2;
    reg [7:0]  char2;
    reg [2:0]  glyph_col2, glyph_row2;
    reg [1:0]  text_color2;
    reg [3:0]  seg2;
    reg        seg_lit2, seg_peak2;
    reg        stream2;
    reg        buf_meter2, buf_lit2, buf_low2, urun2;
    wire [4:0] meter_level = (y1 < 9'd160) ? lev_l1 : lev_r1;
    wire [3:0] meter_seg = meter_dx[8:5];
    wire meter_segment_hit = (x1 >= 11'd112) && (x1 < 11'd624) &&
                             ((y1 >= 9'd136 && y1 < 9'd156) ||
                              (y1 >= 9'd184 && y1 < 9'd204));
    wire meter_row_l = (y1 >= 9'd136) && (y1 < 9'd156);
    // Buffer row: label at y 248..254, 16 x 32 px segments at y 244..259.
    wire buf_meter_hit = (y1 >= 9'd244) && (y1 < 9'd260) &&
                         (x1 >= 11'd112) && (x1 < 11'd624);
    wire [3:0] header_index = head_dx[7:4];
    wire [3:0] stereo_index = sub_l_dx[5:3];
    wire [3:0] rate_index = sub_r_dx[6:3];
    wire [3:0] status_index = status_dx[6:3];

    // Text-area hits are decoded from the raw input pixel and registered
    // with x1/y1, so stage 2 only runs the priority select and glyph pick.
    wire header_hit_c = (pixel_y >= 14'd28) && (pixel_y < 14'd42) &&
                      (pixel_x >= 14'd1308) && (pixel_x < 14'd1516);
    wire stereo_hit_c = (pixel_y >= 14'd76) && (pixel_y < 14'd83) &&
                      (pixel_x >= 14'd1312) && (pixel_x < 14'd1360);
    wire rate_hit_c = (pixel_y >= 14'd76) && (pixel_y < 14'd83) &&
                    (pixel_x >= 14'd1720) && (pixel_x < 14'd1800);
    wire channel_hit_c = (pixel_y >= 14'd132) && (pixel_y < 14'd146) &&
                       (pixel_x >= 14'd1312) && (pixel_x < 14'd1328) ||
                       (pixel_y >= 14'd180) && (pixel_y < 14'd194) &&
                       (pixel_x >= 14'd1312) && (pixel_x < 14'd1328);
    wire status_hit_c = (pixel_y >= 14'd276) && (pixel_y < 14'd283) &&
                      (pixel_x >= 14'd1336) && (pixel_x < 14'd1408);
    wire buf_label_hit_c = (pixel_y >= 14'd248) && (pixel_y < 14'd255) &&
                         (pixel_x >= 14'd1312) && (pixel_x < 14'd1360);
    wire ddr_hit_c = (pixel_y >= 14'd276) && (pixel_y < 14'd283) &&
                   (pixel_x >= 14'd1720) && (pixel_x < 14'd1776);
    wire urun_hit_c = (pixel_y >= 14'd276) && (pixel_y < 14'd283) &&
                    (pixel_x >= 14'd1496) && (pixel_x < 14'd1560);
    reg  header_hit1, stereo_hit1, rate_hit1, channel_hit1, status_hit1, buf_label_hit1, ddr_hit1, urun_hit1;
    always @(posedge pixel_clk or posedge reset) begin
        if(reset) begin
            in1<=1'b0; x1<=11'd0; y1<=9'd0; stream1<=1'b0;
            lev_l1<=5'd0;lev_r1<=5'd0;
            header_hit1<=1'b0; stereo_hit1<=1'b0; rate_hit1<=1'b0; channel_hit1<=1'b0; status_hit1<=1'b0; buf_label_hit1<=1'b0; ddr_hit1<=1'b0; urun_hit1<=1'b0;
            buf1<=5'd0;urun1<=1'b0;ddr_ok1<=1'b0;ddr_fault1<=1'b0;
        end else begin
            in1 <= (pixel_x >= 14'd1280) && (pixel_x < 14'd1920) && (pixel_y < 14'd360);
            x1 <= pixel_x[10:0] - 11'd1280;
            y1 <= pixel_y[8:0];
            stream1 <= stream_sync;
            lev_l1 <= level_l;
            lev_r1 <= level_r;
            buf1 <= buf_level;
            head_dx <= pixel_x[10:0] - 11'd1308;
            sub_l_dx <= pixel_x[10:0] - 11'd1312;
            sub_r_dx <= pixel_x[10:0] - 11'd1720;
            big_dx <= pixel_x[10:0] - 11'd1312;
            status_dx <= pixel_x[10:0] - 11'd1336;
            meter_dx <= pixel_x[10:0] - 11'd1392;
            head_dy <= pixel_y[8:0] - 9'd28;
            sub_dy <= pixel_y[8:0] - 9'd76;
            status_dy <= pixel_y[8:0] - 9'd276;
            buf_dx <= pixel_x[10:0] - 11'd1312;
            bufm_dx <= pixel_x[10:0] - 11'd1392;
            ddr_dx <= pixel_x[10:0] - 11'd1720;
            urun_dx <= pixel_x[10:0] - 11'd1496;
            buf_dy <= pixel_y[8:0] - 9'd248;
            big_dy_l <= {2'b00, pixel_y[8:0]} - 11'd132;
            big_dy_r <= {2'b00, pixel_y[8:0]} - 11'd180;
            header_hit1 <= header_hit_c;
            stereo_hit1 <= stereo_hit_c;
            rate_hit1 <= rate_hit_c;
            channel_hit1 <= channel_hit_c;
            status_hit1 <= status_hit_c;
            buf_label_hit1 <= buf_label_hit_c;
            ddr_hit1 <= ddr_hit_c;
            urun_hit1 <= urun_hit_c;
            urun1 <= underrun_recent;
            ddr_ok1 <= ddr_ok;
            ddr_fault1 <= ddr_fault;
        end
    end

    always @(posedge pixel_clk or posedge reset) begin
        if(reset) begin
            in2<=1'b0;text2<=1'b0;meter2<=1'b0;meter_body2<=1'b0;
            rule2<=1'b0;accent2<=1'b0;dot2<=1'b0;char2<=8'd0;
            glyph_col2<=3'd0;glyph_row2<=3'd0;text_color2<=2'd0;
            seg2<=4'd0;seg_lit2<=1'b0;seg_peak2<=1'b0;stream2<=1'b0;
            buf_meter2<=1'b0;buf_lit2<=1'b0;buf_low2<=1'b0;urun2<=1'b0;
        end else begin
            in2<=in1;
            text2<=1'b0;char2<=8'd0;glyph_col2<=3'd0;glyph_row2<=3'd0;text_color2<=2'd0;
            if(header_hit1) begin
                text2<=header_index<4'd13;
                char2<=header_char(header_index);
                glyph_col2<=head_dx[3:1];glyph_row2<=head_dy[3:1];
                text_color2<=2'd0;
            end else if(stereo_hit1) begin
                text2<=stereo_index<4'd6;
                char2<=sub_char(stereo_index,1'b0);
                glyph_col2<=sub_l_dx[2:0];glyph_row2<=sub_dy[2:0];text_color2<=2'd1;
            end else if(rate_hit1) begin
                text2<=rate_index<4'd10;
                char2<=sub_char(rate_index,1'b1);
                glyph_col2<=sub_r_dx[2:0];glyph_row2<=sub_dy[2:0];text_color2<=2'd1;
            end else if(channel_hit1) begin
                text2<=1'b1;
                char2<=(y1<9'd160)?"L":"R";
                if(y1<9'd160) begin glyph_col2<=big_dx[3:1];glyph_row2<=big_dy_l[3:1];end
                else begin glyph_col2<=big_dx[3:1];glyph_row2<=big_dy_r[3:1];end
                text_color2<=(y1<9'd160)?2'd2:2'd3;
            end else if(status_hit1) begin
                text2<=status_index<(stream1?4'd9:4'd7);
                char2<=status_char(status_index,stream1);
                glyph_col2<=status_dx[2:0];glyph_row2<=status_dy[2:0];text_color2<=stream1?2'd2:2'd3;
            end else if(buf_label_hit1) begin
                text2<=1'b1;
                char2<=buf_char(buf_dx[6:3]);
                glyph_col2<=buf_dx[2:0];glyph_row2<=buf_dy[2:0];text_color2<=2'd1;
            end else if(ddr_hit1) begin
                text2<=1'b1;
                char2<=ddr_char(ddr_dx[6:3],ddr_ok1,ddr_fault1);
                glyph_col2<=ddr_dx[2:0];glyph_row2<=status_dy[2:0];
                text_color2<=ddr_ok1?2'd2:ddr_fault1?2'd3:2'd1;
            end else if(urun_hit1 && urun1) begin
                text2<=1'b1;
                char2<=urun_char(urun_dx[6:3]);
                glyph_col2<=urun_dx[2:0];glyph_row2<=status_dy[2:0];text_color2<=2'd3;
            end
            buf_meter2<=buf_meter_hit && (bufm_dx[4:0]<5'd22);
            buf_lit2<={1'b0,bufm_dx[8:5]}<buf1;
            buf_low2<=(buf1<5'd3);
            urun2<=urun1;

            meter2<=meter_segment_hit;
            meter_body2<=meter_dx[4:0]<5'd22;
            seg2<=meter_seg;
            seg_lit2<=meter_row_l ? (meter_seg<lev_l1) : (meter_seg<lev_r1);
            seg_peak2<=meter_row_l ? (({1'b0,meter_seg}+5'd1)==lev_l1) :
                                   (({1'b0,meter_seg}+5'd1)==lev_r1);
            rule2<=((y1==9'd112)||(y1==9'd232)) && (x1>=11'd28) && (x1<11'd612);
            accent2<=(x1>=11'd22)&&(x1<11'd25)&&(y1>=9'd28)&&(y1<9'd58);
            dot2<=(x1>=11'd32)&&(x1<11'd42)&&(y1>=9'd275)&&(y1<9'd285);
            stream2<=stream1;
        end
    end

    reg in3,glyph3,meter3,meter_body3,meter_lit3,meter_peak3,rule3,accent3,dot3;
    reg [3:0] seg3;
    reg [1:0] text_color3;
    reg stream3;
    reg buf_meter3,buf_lit3,buf_low3,urun3;
    reg [34:0] glyph_bits3;
    reg [5:0] glyph_index3;
    // Preserve the existing T2 -> T3 read latency, using dedicated block ROM
    // instead of a wide ASCII decode tree. T3 qualification masks the ROM
    // output during reset, so the ROM output register needs no async reset.
    reg [34:0] glyph_rom [0:255] /* synthesis syn_romstyle = "block_rom" */;
    integer glyph_init;
    initial begin
        for (glyph_init=0; glyph_init<256; glyph_init=glyph_init+1)
            glyph_rom[glyph_init] = glyph5x7(glyph_init[7:0]);
    end
    always @(posedge pixel_clk) glyph_bits3 <= glyph_rom[char2];
    wire [5:0] glyph_row5 = ({3'd0,glyph_row2} << 2) + {3'd0,glyph_row2};
    wire [5:0] glyph_bit_index = 6'd34 - glyph_row5 - {3'd0,glyph_col2};
    always @(posedge pixel_clk or posedge reset) begin
        if(reset) begin
            in3<=1'b0;glyph3<=1'b0;meter3<=1'b0;meter_body3<=1'b0;
            meter_lit3<=1'b0;meter_peak3<=1'b0;rule3<=1'b0;accent3<=1'b0;dot3<=1'b0;
            seg3<=4'd0;text_color3<=2'd0;stream3<=1'b0;
            glyph_index3<=0;
            buf_meter3<=0;buf_lit3<=0;buf_low3<=0;urun3<=0;
        end else begin
            in3<=in2;
            glyph3<=text2 && (glyph_col2<3'd5) && (glyph_row2<3'd7);
            glyph_index3<=glyph_bit_index;
            meter3<=meter2;meter_body3<=meter_body2;meter_lit3<=seg_lit2;
            meter_peak3<=seg_peak2;seg3<=seg2;rule3<=rule2;accent3<=accent2;
            dot3<=dot2;text_color3<=text_color2;stream3<=stream2;
            buf_meter3<=buf_meter2;buf_lit3<=buf_lit2;buf_low3<=buf_low2;urun3<=urun2;
        end
    end

    // Stage4 separates the glyph ROM decode from its variable bit selector.
    reg in4,glyph4,meter4,meter_body4,meter_lit4,meter_peak4,rule4,accent4,dot4;
    reg [3:0] seg4;
    reg [1:0] text_color4;
    reg stream4;
    reg buf_meter4;
    reg [23:0] buf_color4;
    always @(posedge pixel_clk or posedge reset) begin
        if (reset) begin
            in4<=0;glyph4<=0;meter4<=0;meter_body4<=0;meter_lit4<=0;
            meter_peak4<=0;rule4<=0;accent4<=0;dot4<=0;seg4<=0;text_color4<=0;stream4<=0;
            buf_meter4<=0;buf_color4<=24'h0;
        end else begin
            buf_meter4<=buf_meter3;
            // Lit buffer segments are cyan; amber while the fill is low
            // (< 768 frames, the half-rate guard threshold) or within
            // 2 s of an underrun.
            buf_color4<=!buf_lit3 ? 24'h253449 :
                        (buf_low3 || urun3) ? 24'hFFB45E : 24'h42D9FF;
            in4<=in3;glyph4<=glyph3 && glyph_bits3[glyph_index3];
            meter4<=meter3;meter_body4<=meter_body3;meter_lit4<=meter_lit3;
            meter_peak4<=meter_peak3;rule4<=rule3;accent4<=accent3;dot4<=dot3;
            seg4<=seg3;text_color4<=text_color3;stream4<=stream3;
        end
    end

    wire [23:0] glyph_color = (text_color4==2'd0)?24'hEAF2FF:
                              (text_color4==2'd1)?24'h8DA2BC:
                              (text_color4==2'd2)?24'h35D6A4:24'hFFB45E;
    wire [23:0] bar_color = seg4>=4'd14 ? 24'hFF5E70 :
                            seg4>=4'd10 ? 24'hFFBE55 : 24'h35D6A4;
    assign panel_color = !in4 ? 24'h0A111C :
                         accent4 ? 24'h35D6A4 :
                         dot4 ? (stream4?24'h35D6A4:24'hFFB45E) :
                         glyph4 ? glyph_color :
                         buf_meter4 ? buf_color4 :
                         (meter4 && meter_body4) ?
                            (meter_lit4 ? (meter_peak4?24'hF3F6FF:bar_color) : 24'h253449) :
                         rule4 ? 24'h1D2C3E : 24'h0A111C;
endmodule
