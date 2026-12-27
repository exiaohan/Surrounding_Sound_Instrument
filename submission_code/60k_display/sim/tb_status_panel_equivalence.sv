`timescale 1ns/1ps
module tb_status_panel_equivalence;
    reg clk=0, reset=1, active=0;
    reg [13:0] x=0, y=0;
    reg [4:0] left_level=0, right_level=0;
    reg [4:0] buf_level=0; reg urun=0, dok=0, dfault=0;
    integer level, seg, extra=0;
    reg [23:0] want;
    wire [23:0] actual, reference;
    integer checked=0, frame, row, col;
    always #3.333 clk=~clk;
    status_panel dut(.pixel_clk(clk),.reset(reset),.pixel_x(x),.pixel_y(y),
        .stream_active_async(active),.level_l(left_level),.level_r(right_level),
        .buf_level(buf_level),.underrun_recent(urun),.ddr_ok(dok),.ddr_fault(dfault),
        .panel_color(actual));
    status_panel_reference ref_dut(.pixel_clk(clk),.reset(reset),.pixel_x(x),.pixel_y(y),
        .stream_active_async(active),.level_l(left_level),.level_r(right_level),
        .panel_color(reference));
    // Pixel-to-colour latency is four clocks; delay the exclusion flag too.
    wire new_area = (y>=244 && y<260) ||
                    (y>=276 && y<283 && ((x>=1280+440 && x<1280+496) ||
                                         (x>=1280+216 && x<1280+280)));
    reg [4:0] new_area_q=0;
    always @(posedge clk) new_area_q <= {new_area_q[3:0], new_area};
    task hold_check(input [13:0] px, input [13:0] py, input [23:0] expect_color);
        begin
            x=px; y=py; repeat(6) @(posedge clk); #0.001;
            if(actual !== expect_color)
                $fatal(1,"New element mismatch x=%0d y=%0d actual=%h expected=%h",px,py,actual,expect_color);
            extra=extra+1;
        end
    endtask
    task tick;
        begin
            @(posedge clk); #0.001;
            // The BUFFER row and the DDR / UNDERRUN texts are new; every
            // other pixel must still match the pre-ROM reference exactly.
            if(!(|new_area_q[4:2]) && actual !== reference)
                $fatal(1,"Panel mismatch x=%0d y=%0d active=%0d actual=%h reference=%h",x,y,active,actual,reference);
            checked=checked+1;
            @(negedge clk);
        end
    endtask
    initial begin
        repeat(8) tick(); reset=0;
        for(frame=0;frame<4;frame=frame+1) begin
            active=frame[0];
            left_level=(frame==0)?0:(frame==1)?31:(frame==2)?14:23;
            right_level=(frame==0)?31:(frame==1)?0:(frame==2)?23:14;
            for(row=0;row<360;row=row+1)
                for(col=0;col<640;col=col+1) begin
                    x=1280+col; y=row; tick();
                end
            x=1920; y=0; repeat(8) tick();
            x=1279; y=359; repeat(8) tick();
            reset=1; repeat(8) tick(); reset=0; repeat(8) tick();
        end
        // BUFFER meter: segment k lit iff k < level; amber when level < 3 or
        // underrun_recent, cyan otherwise; unlit segments 253449.
        for(level=0;level<=16;level=level+1) begin
            buf_level=level;
            for(seg=0;seg<16;seg=seg+1) begin
                urun=(seg==3);
                want=(seg>=level) ? 24'h253449 :
                     ((level<3)||urun) ? 24'hFFB45E : 24'h42D9FF;
                hold_check(1280+112+seg*32+5, 250, want);
                hold_check(1280+112+seg*32+26, 250, 24'h0A111C); // gap
            end
        end
        urun=0;
        // DDR text: "DDR OK" green / "DDR ERR" amber / "DDR --" grey.
        // Pixel (x=440+8*4+0, y=276+0) is the top-left of the 5th glyph:
        // 'O' row 0 = 01110 -> col 0 dark; col 1 lit.
        dok=1; dfault=0; hold_check(1280+440+33, 276, 24'h35D6A4);
        dok=0; dfault=1; hold_check(1280+440+32, 276, 24'hFFB45E); // 'E' top row
        dok=0; dfault=0; hold_check(1280+440+32, 276, 24'h0A111C); // '-' top row blank
        hold_check(1280+440+32, 279, 24'h8DA2BC);                   // '-' bar
        // UNDERRUN only while flagged: 'U' row 0 col 0 lit.
        urun=0; hold_check(1280+216, 276, 24'h0A111C);
        urun=1; hold_check(1280+216, 276, 24'hFFB45E);
        $display("TB_STATUS_PANEL_NEW_ELEMENTS_PASS checks=%0d", extra);
        $display("TB_STATUS_PANEL_EQUIVALENCE_PASS pixels=%0d waiting/streaming, meter extremes, edge and reset exact parity",checked);
        $finish;
    end
endmodule
