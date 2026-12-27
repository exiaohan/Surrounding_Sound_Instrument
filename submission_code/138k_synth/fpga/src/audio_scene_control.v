// Independent APB scene configuration block for later FDN/5.1 integration.
// This file is intentionally not yet added to the production GPRJ or top.
// Runtime settings become active together on frame_tick. A stopped-only boot
// preset settles without frame_tick so the tank initializes before start.
// Writes coincident
// with frame_tick take effect at the following tick (nonblocking semantics).
`timescale 1ns/1ps
module audio_scene_control (
    input wire clk, input wire resetn,
    input wire psel, input wire penable, input wire pwrite,
    input wire [7:0] paddr, input wire [3:0] pstrb, input wire [31:0] pwdata,
    output reg [31:0] prdata, output wire pready, output wire pslverr,
    input wire frame_tick, input wire running,
    input wire scene_busy, input wire scene_fault,
    output reg [15:0] active_master_target_q15,
    output reg active_mute,
    output reg [1:0] active_boot_preset,
    output reg active_bass_bypass,
    output reg [15:0] active_bass_alpha_q15,
    output reg [1:0] active_front_mode,
    output reg [15:0] active_front_k_q15,
    output reg [15:0] active_front_b_q15,
    output reg [31:0] frame_count,
    output reg config_error,
    output reg [3:0] last_error
);
    localparam [7:0] R_ID          = 8'h00;
    localparam [7:0] R_CAP         = 8'h04;
    localparam [7:0] R_MASTER      = 8'h08;
    localparam [7:0] R_MUTE        = 8'h0c;
    localparam [7:0] R_PRESET      = 8'h10;
    localparam [7:0] R_BASS_ALPHA  = 8'h14;
    localparam [7:0] R_BASS_CTRL   = 8'h18;
    localparam [7:0] R_FRONT_MODE  = 8'h1c;
    localparam [7:0] R_STATUS      = 8'h20;
    localparam [7:0] R_CLEAR       = 8'h24;
    localparam [7:0] R_FRAME_COUNT = 8'h28;
    localparam [7:0] R_ACTIVE_M    = 8'h2c;
    localparam [7:0] R_ACTIVE_CTL  = 8'h30;
    localparam [7:0] R_ACTIVE_A    = 8'h34;
    localparam [7:0] R_ACTIVE_F    = 8'h38;
    localparam [7:0] R_ACTIVE_K    = 8'h3c;
    localparam [7:0] R_ACTIVE_B    = 8'h40;
    localparam [7:0] R_ACTIVE_P   = 8'h44;

    reg [15:0] master_target_q15;
    reg mute;
    reg [1:0] boot_preset;
    reg [15:0] bass_alpha_q15;
    reg bass_bypass;
    reg [1:0] front_mode;
    reg apb_error;

    wire access = psel && penable;
    wire aligned = (paddr[1:0] == 2'b00);
    wire write_access = access && pwrite;
    wire known_addr = (paddr==R_ID) || (paddr==R_CAP) ||
        (paddr==R_MASTER) || (paddr==R_MUTE) || (paddr==R_PRESET) ||
        (paddr==R_BASS_ALPHA) || (paddr==R_BASS_CTRL) ||
        (paddr==R_FRONT_MODE) || (paddr==R_STATUS) || (paddr==R_CLEAR) ||
        (paddr==R_FRAME_COUNT) || (paddr==R_ACTIVE_M) ||
        (paddr==R_ACTIVE_CTL) || (paddr==R_ACTIVE_A) ||
        (paddr==R_ACTIVE_F) || (paddr==R_ACTIVE_K) ||
        (paddr==R_ACTIVE_B) || (paddr==R_ACTIVE_P);
    wire writable_addr = (paddr==R_MASTER) || (paddr==R_MUTE) ||
        (paddr==R_PRESET) || (paddr==R_BASS_ALPHA) ||
        (paddr==R_BASS_CTRL) || (paddr==R_FRONT_MODE) ||
        (paddr==R_CLEAR);
    wire range_error =
        ((paddr==R_MASTER) && (pwdata>32'd32768)) ||
        ((paddr==R_MUTE) && (pwdata>32'd1)) ||
        ((paddr==R_PRESET) && (pwdata>32'd2)) ||
        ((paddr==R_BASS_ALPHA) && (pwdata>32'd32768)) ||
        ((paddr==R_BASS_CTRL) && (pwdata>32'd1)) ||
        ((paddr==R_FRONT_MODE) && (pwdata>32'd3)) ||
        ((paddr==R_CLEAR) && ((pwdata & 32'hffff_fffc)!=0));
    wire preset_while_running = (paddr==R_PRESET) && running;
    wire invalid_access = !aligned || !known_addr ||
        (pwrite && (!writable_addr || (pstrb!=4'hf))) ||
        (pwrite && writable_addr && range_error) ||
        (pwrite && preset_while_running);
    assign pready = 1'b1;
    assign pslverr = access && invalid_access;
    wire write_ok = write_access && !invalid_access;

    // The front modes are the renderer's exact accepted coefficient pairs:
    // 0=(32768,0), 1=(30651,8192), 2=(23170,16384), 3=(0,23170).
    // Each satisfies k^2 + 2*b^2 <= 2^30.
    function [15:0] front_k;
        input [1:0] mode;
        begin case(mode)
            2'd0: front_k=16'd32768;
            2'd1: front_k=16'd30651;
            2'd2: front_k=16'd23170;
            default: front_k=16'd0;
        endcase end
    endfunction
    function [15:0] front_b;
        input [1:0] mode;
        begin case(mode)
            2'd0: front_b=16'd0;
            2'd1: front_b=16'd8192;
            2'd2: front_b=16'd16384;
            default: front_b=16'd23170;
        endcase end
    endfunction

    always @* begin
        prdata=32'd0;
        case(paddr)
            R_ID:          prdata=32'h53434e31; // SCN1
            R_CAP:         prdata=32'h0000007f;
            R_MASTER:      prdata={16'd0,master_target_q15};
            R_MUTE:        prdata={31'd0,mute};
            R_PRESET:      prdata={30'd0,boot_preset};
            R_BASS_ALPHA:  prdata={16'd0,bass_alpha_q15};
            R_BASS_CTRL:   prdata={31'd0,bass_bypass};
            R_FRONT_MODE:  prdata={30'd0,front_mode};
            R_STATUS:      prdata={27'd0,config_error,apb_error,scene_fault,scene_busy,frame_tick};
            R_CLEAR:       prdata={28'd0,last_error};
            R_FRAME_COUNT: prdata=frame_count;
            R_ACTIVE_M:    prdata={16'd0,active_master_target_q15};
            R_ACTIVE_CTL:  prdata={26'd0,active_boot_preset,active_bass_bypass,active_mute,active_front_mode};
            R_ACTIVE_A:    prdata={16'd0,active_bass_alpha_q15};
            R_ACTIVE_F:    prdata={30'd0,active_front_mode};
            R_ACTIVE_K:    prdata={16'd0,active_front_k_q15};
            R_ACTIVE_B:    prdata={16'd0,active_front_b_q15};
            R_ACTIVE_P:    prdata={30'd0,active_boot_preset};
            default:       prdata=32'd0;
        endcase
    end

    always @(posedge clk or negedge resetn) begin
        if(!resetn) begin
            master_target_q15<=16'd32768; mute<=1'b0; boot_preset<=2'd0;
            // 44.1kHz first-order crossover: alpha=464/32768, Fc=100.10Hz.
            bass_alpha_q15<=16'd464; bass_bypass<=1'b0; front_mode<=2'd1;
            active_master_target_q15<=16'd32768; active_mute<=1'b0;
            active_boot_preset<=2'd0; active_bass_bypass<=1'b0;
            active_bass_alpha_q15<=16'd464; active_front_mode<=2'd1;
            active_front_k_q15<=16'd30651; active_front_b_q15<=16'd8192;
            frame_count<=0; config_error<=0; apb_error<=0; last_error<=0;
        end else begin
            if(write_access && invalid_access) begin
                if(!aligned || !known_addr || (pwrite && (!writable_addr || pstrb!=4'hf))) begin
                    apb_error<=1'b1;
                    if(last_error==0) last_error<=4'd1;
                end else begin
                    config_error<=1'b1;
                    if(preset_while_running) begin
                        if(last_error==0) last_error<=4'd3;
                    end else if(last_error==0) last_error<=4'd2;
                end
            end
            if(write_ok) case(paddr)
                R_MASTER: master_target_q15<=pwdata[15:0];
                R_MUTE: mute<=pwdata[0];
                R_PRESET: boot_preset<=pwdata[1:0];
                R_BASS_ALPHA: bass_alpha_q15<=pwdata[15:0];
                R_BASS_CTRL: bass_bypass<=pwdata[0];
                R_FRONT_MODE: front_mode<=pwdata[1:0];
                R_CLEAR: begin
                    if(pwdata[0]) apb_error<=1'b0;
                    if(pwdata[1]) config_error<=1'b0;
                    if((!apb_error || pwdata[0]) && (!config_error || pwdata[1])) last_error<=0;
                end
                default: begin end
            endcase
            if(!running) active_boot_preset<=boot_preset;
            if(frame_tick) begin
                active_master_target_q15<=master_target_q15;
                active_mute<=mute;
                active_boot_preset<=boot_preset;
                active_bass_bypass<=bass_bypass;
                active_bass_alpha_q15<=bass_alpha_q15;
                active_front_mode<=front_mode;
                active_front_k_q15<=front_k(front_mode);
                active_front_b_q15<=front_b(front_mode);
                frame_count<=frame_count+1'b1;
            end
        end
    end
endmodule
