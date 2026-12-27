`timescale 1ns/1ps
// Candidate shared-FDN wet-output gain tuning; the production top instantiates this module.
// Input/output samples and delay/filter state are signed Q1.23; sends are Q1.15.
// The shared ring memory is synchronously read/written and cleared at runtime.
module fdn_reverb (
    input wire clk, input wire resetn,
    input wire in_valid, output wire in_ready,
    input wire [15:0] in_frame_id,
    input wire signed [23:0] in_l, in_r,
    input wire [15:0] send_q15,
    input wire [1:0] preset_id,
    output reg out_valid, input wire out_ready,
    output reg [15:0] out_frame_id,
    output reg signed [23:0] wet_fl, wet_c, wet_fr, wet_sl, wet_sr, wet_hp_l, wet_hp_r,
    output reg preset_busy,
    output reg preset_error,
    output reg send_error,
    output reg [31:0] saturation_count,
    output reg [31:0] frame_count,
    output reg [7:0] last_frame_cycles
);
    localparam integer N=8;
    localparam integer TOTAL=13754;
    localparam [23:0] DELAY0=1259, DELAY1=1399, DELAY2=1531, DELAY3=1663,
                      DELAY4=1789, DELAY5=1913, DELAY6=2039, DELAY7=2161;
    localparam signed [31:0] UNIT_Q30=32'sd379625062; // round(2^30/sqrt(8))
    localparam [22:0] POLE_Q23=23'd6039798; // round(.72 * 2^23)
    localparam [22:0] ONE_MINUS_POLE_Q23=23'd2348810;
    // +6 dB wet output relative to baseline; feedback/damping and scheduling
    // stay unchanged so decay time and frame deadlines remain identical.
    localparam signed [31:0] WET0=32'sd472446402, WET1=32'sd429496730, WET2=32'sd386547057;

    // A single 24-bit synchronous memory avoids eight replicated RAM ports.
    reg [23:0] ring [0:TOTAL-1];
    reg [23:0] rd_data;
    reg [13:0] clear_addr;
    reg [2:0] clear_lane;
    reg [23:0] pos [0:7];
    reg signed [23:0] tap [0:7];
    reg signed [23:0] filt [0:7];
    reg signed [23:0] filt_state [0:7];
    reg signed [23:0] in_l_q, in_r_q;
    reg [15:0] send_q15_q;
    reg [1:0] preset_q, requested_preset;
    reg [15:0] frame_q;
    reg [7:0] cycle_count;
    reg [2:0] lane;
    reg [3:0] proj;
    reg signed [63:0] acc;
    reg signed [63:0] projection_q;
    reg signed [31:0] scatter_sum_q, ring_value_q;
    reg ring_overflow_q;
    reg signed [24:0] projection_tap_q;
    reg signed [63:0] projection_sum_q;
    reg signed [23:0] projected [0:6];
    reg signed [31:0] ghi_q23, delta_q23;
    reg signed [31:0] wet_gain_q30;
    reg signed [63:0] product;
    reg signed [63:0] output_product;
    reg signed [63:0] filter_product_q, output_product_q;
    reg signed [63:0] projection_product;
    reg signed [63:0] wet_product_q;
    reg signed [31:0] wet_value_q;
    reg signed [31:0] filtered_value;
    reg signed [31:0] projection_value;
    reg signed [63:0] pole_ext, one_minus_pole_ext, state_ext, tap_ext;
    reg signed [63:0] rd_ext, ghi_ext, delta_ext, filter_ext;
    reg signed [63:0] input_l_ext, input_r_ext, send_ext, injection_ext, unit_ext, wet_ext;
    reg signed [63:0] inj_l_product, inj_r_product, injection_product_q;
    reg signed [31:0] inj_l_q, inj_r_q, injection_q;
    reg signed [31:0] injection_input_q;
    reg signed [31:0] next_filter;
    reg signed [31:0] next_filter_q;
    reg signed [31:0] scatter_sum;
    reg signed [31:0] ring_value;
    reg signed [27:0] householder_numerator;
    reg signed [24:0] projection_tap_d;
    reg [4:0] state;
    localparam ST_CLEAR=0, ST_IDLE=1, ST_READ=2, ST_FILTER=3,
               ST_SCATTER=4, ST_WRITE=5, ST_PROJECT=6, ST_PUBLISH=7,
               ST_OUTPUT=8, ST_WET=9, ST_INJ_INPUT=10,
               ST_INJ_INPUT_ROUND=11, ST_INJ_MUL=12, ST_INJ_ROUND=13,
               ST_INJ_SUM=14, ST_RING=15, ST_PROJECT_TAP=16,
               ST_PROJECT_NORM=17, ST_WET_MUL=18, ST_WET_ROUND=19,
               ST_FILTER_MUL=20, ST_OUTPUT_MUL=21;

    function [13:0] base_for;
      input [2:0] i;
      begin case(i)
        0:base_for=0; 1:base_for=1259; 2:base_for=2658; 3:base_for=4189;
        4:base_for=5852; 5:base_for=7641; 6:base_for=9554; default:base_for=11593;
      endcase end
    endfunction
    function [23:0] delay_for;
      input [2:0] i;
      begin case(i)
        0:delay_for=DELAY0; 1:delay_for=DELAY1; 2:delay_for=DELAY2; 3:delay_for=DELAY3;
        4:delay_for=DELAY4; 5:delay_for=DELAY5; 6:delay_for=DELAY6; default:delay_for=DELAY7;
      endcase end
    endfunction
    function signed [31:0] ghi_for;
      input [1:0] p; input [2:0] i;
      begin case(p)
        0: case(i) 0:ghi_for=5055892;1:ghi_for=4777391;2:ghi_for=4528442;3:ghi_for=4292060;4:ghi_for=4077575;5:ghi_for=3876620;6:ghi_for=3682226;default:ghi_for=3502980;endcase
        1: case(i) 0:ghi_for=6478337;1:ghi_for=6294859;2:ghi_for=6126503;3:ghi_for=5962529;4:ghi_for=5809993;5:ghi_for=5663585;6:ghi_for=5518491;default:ghi_for=5381446;endcase
        default: case(i) 0:ghi_for=7072303;1:ghi_for=6939736;2:ghi_for=6816952;3:ghi_for=6696275;4:ghi_for=6583015;5:ghi_for=6473365;6:ghi_for=6363759;default:ghi_for=6259345;endcase
      endcase end
    endfunction
    function signed [31:0] delta_for;
      input [1:0] p; input [2:0] i;
      begin case(p)
        0: case(i) 0:delta_for=1131276;1:delta_for=1204519;2:delta_for=1266181;3:delta_for=1321138;4:delta_for=1367747;5:delta_for=1408393;6:delta_for=1444726;default:delta_for=1475435;endcase
        1: case(i) 0:delta_for=678785;1:delta_for=737796;2:delta_for=790782;3:delta_for=841278;4:delta_for=887231;5:delta_for=930378;6:delta_for=972178;default:delta_for=1010748;endcase
        default: case(i) 0:delta_for=521027;1:delta_for=570790;2:delta_for=616329;3:delta_for=660556;4:delta_for=701574;5:delta_for=740822;6:delta_for=779587;default:delta_for=816071;endcase
      endcase end
    endfunction
    function signed [23:0] sat24;
      input signed [63:0] x;
      begin if(x>64'sd8388607) sat24=24'sh7fffff; else if(x < -64'sd8388608) sat24=24'sh800000; else sat24=x[23:0]; end
    endfunction
    function signed [63:0] round_shift;
      input signed [63:0] x; input integer bits;
      reg signed [63:0] ax;
      begin
        if (x>=0) round_shift=(x+(64'sd1 <<< (bits-1))) >>> bits;
        else begin ax=-x; round_shift=-((ax+(64'sd1 <<< (bits-1))) >>> bits); end
      end
    endfunction
    function signed [2:0] walsh;
      input [2:0] row; input [2:0] col;
      reg [2:0] v;
      begin v=row & col; walsh=(^v) ? -3'sd1 : 3'sd1; end
    endfunction
    assign in_ready = (state==ST_IDLE) && !out_valid && !preset_busy && (preset_id==preset_q);

    always @(posedge clk) begin
      // Synchronous read: address is registered in ST_READ, consumed in ST_FILTER.
      if (state==ST_READ) rd_data <= ring[base_for(lane)+pos[lane]];
      if ((state==ST_CLEAR) && preset_busy) ring[base_for(clear_lane)+clear_addr] <= 24'd0;
      if ((state==ST_WRITE) && (lane<8)) ring[base_for(lane)+pos[lane]] <= sat24($signed(ring_value_q));
    end

    always @* begin
      ghi_q23=ghi_for(preset_q,lane); delta_q23=delta_for(preset_q,lane);
      wet_gain_q30=(preset_q==0)?WET0:(preset_q==1)?WET1:WET2;
      pole_ext=$signed({1'b0,POLE_Q23}); one_minus_pole_ext=$signed({1'b0,ONE_MINUS_POLE_Q23});
      state_ext=$signed(filt_state[lane]); rd_ext=$signed(rd_data);
      ghi_ext=$signed(ghi_q23); delta_ext=$signed(delta_q23);
      input_l_ext=$signed(in_l_q); input_r_ext=$signed(in_r_q); send_ext=$signed({1'b0,send_q15_q});
      unit_ext=$signed(UNIT_Q30); wet_ext=$signed(wet_gain_q30); tap_ext=$signed(tap[lane]);
      // Q1.23 one-pole state s[n]=p*s[n-1]+(1-p)*x[n], ties away from zero.
      product=pole_ext*state_ext + one_minus_pole_ext*rd_ext;
      next_filter=round_shift(filter_product_q,23);
      filter_ext=$signed(next_filter_q);
      output_product=ghi_ext*rd_ext+delta_ext*filter_ext;
      filtered_value=round_shift(output_product_q,23);
      scatter_sum=0;
      for(integer k=0;k<8;k=k+1) scatter_sum=scatter_sum+$signed(filt[k]);
      // Householder A=I-11'/4. The numerator is bounded by +/-3*2^25,
      // so a signed 28-bit ties-away divide avoids a 64-bit round chain.
      householder_numerator=$signed({filt[lane][23],filt[lane],2'b00})-
                            $signed({{4{scatter_sum_q[31]}},scatter_sum_q});
      if(householder_numerator>=0)
        ring_value=$signed((householder_numerator+28'sd2)>>>2);
      else
        ring_value=-$signed(((-householder_numerator+28'sd2)>>>2));
      ring_value=ring_value+injection_q;
      // Keep the two quantized input sends independent; their Q15 ties-away
      // rounding occurs before the per-lane Walsh sign and Q30 normalization.
      injection_ext=$signed(injection_input_q)*unit_ext;
      projection_tap_d=$signed({tap[lane][23],tap[lane]});
      if(walsh(proj,lane)<0) projection_tap_d=-projection_tap_d;
      projection_product=$signed(projection_tap_q)*unit_ext;
      projection_value=wet_value_q;
    end

    always @(posedge clk or negedge resetn) begin
      if(!resetn) begin
        state<=ST_CLEAR; preset_busy<=1; clear_addr<=0; clear_lane<=0;
        requested_preset<=0; preset_q<=0; out_valid<=0; out_frame_id<=0;
        saturation_count<=0; frame_count<=0; last_frame_cycles<=0; cycle_count<=0;
        lane<=0; proj<=0; acc<=0;
        wet_product_q<=0;wet_value_q<=0;filter_product_q<=0;output_product_q<=0;
        scatter_sum_q<=0;ring_value_q<=0;ring_overflow_q<=0;projection_tap_q<=0;projection_sum_q<=0;
        in_l_q<=0; in_r_q<=0; send_q15_q<=0; frame_q<=0; preset_error<=0; send_error<=0;
        inj_l_product<=0; inj_r_product<=0; inj_l_q<=0; inj_r_q<=0;
        injection_product_q<=0; injection_q<=0; injection_input_q<=0;
        wet_fl<=0;wet_c<=0;wet_fr<=0;wet_sl<=0;wet_sr<=0;wet_hp_l<=0;wet_hp_r<=0;
        for(integer j=0;j<8;j=j+1) begin pos[j]<=0;tap[j]<=0;filt[j]<=0;filt_state[j]<=0; end
        for(integer j=0;j<7;j=j+1) projected[j]<=0;
      end else begin
        if(out_valid && out_ready) out_valid<=0;
        case(state)
          ST_CLEAR: begin
            preset_busy<=1;
            if(clear_addr+1>=delay_for(clear_lane)) begin
              clear_addr<=0;
              if(clear_lane==7) begin
                clear_lane<=0; preset_q<=requested_preset; preset_busy<=0;
                state<=ST_IDLE;
                for(integer j=0;j<8;j=j+1) begin pos[j]<=0;filt_state[j]<=0; end
              end else clear_lane<=clear_lane+1'b1;
            end else clear_addr<=clear_addr+1'b1;
          end
          ST_IDLE: begin
            cycle_count<=0;
            if(preset_id>2) begin
              preset_error<=1;
            end else if(preset_id!=preset_q && !out_valid) begin
              requested_preset<=preset_id;
              clear_addr<=0;clear_lane<=0;preset_busy<=1;state<=ST_CLEAR;
              for(integer j=0;j<8;j=j+1) begin pos[j]<=0;filt_state[j]<=0; end
            end else if(in_valid && in_ready) begin
              in_l_q<=in_l;in_r_q<=in_r;send_q15_q<=(send_q15>16'd32768)?16'd32768:send_q15;frame_q<=in_frame_id;
              if(send_q15>16'd32768) send_error<=1;
              lane<=0;state<=ST_INJ_INPUT;cycle_count<=1;
            end
          end
          ST_INJ_INPUT: begin
            cycle_count<=cycle_count+1'b1;
            inj_l_product<=input_l_ext*send_ext;
            inj_r_product<=input_r_ext*send_ext;
            state<=ST_INJ_INPUT_ROUND;
          end
          ST_INJ_INPUT_ROUND: begin
            cycle_count<=cycle_count+1'b1;
            inj_l_q<=round_shift(inj_l_product,15);
            inj_r_q<=round_shift(inj_r_product,15);
            state<=ST_READ;
          end
          ST_READ: begin cycle_count<=cycle_count+1'b1;state<=ST_FILTER_MUL; end
          // Register each Q23 multiply-add before its rounding/saturation so
          // the DSP outputs do not drive filter state and counters directly.
          ST_FILTER_MUL: begin
            cycle_count<=cycle_count+1'b1;
            filter_product_q<=product;
            state<=ST_FILTER;
          end
          ST_FILTER: begin
            cycle_count<=cycle_count+1'b1;tap[lane]<=rd_data;
            next_filter_q<=next_filter;
            filt_state[lane]<=sat24(next_filter);
            if((next_filter>8388607)||(next_filter < -8388608)) saturation_count<=saturation_count+1'b1;
            state<=ST_OUTPUT_MUL;
          end
          ST_OUTPUT_MUL: begin
            cycle_count<=cycle_count+1'b1;
            output_product_q<=output_product;
            state<=ST_OUTPUT;
          end
          ST_OUTPUT: begin
            cycle_count<=cycle_count+1'b1;
            filt[lane]<=filtered_value[23:0];
            if(lane==7) begin lane<=0;state<=ST_SCATTER; end
            else begin lane<=lane+1'b1;state<=ST_READ; end
          end
          ST_SCATTER: begin scatter_sum_q<=scatter_sum;lane<=0;state<=ST_INJ_SUM;cycle_count<=cycle_count+1'b1; end
          ST_INJ_SUM: begin
            cycle_count<=cycle_count+1'b1;
            injection_input_q<=((walsh(6,lane)<0)?-inj_l_q:inj_l_q)+
                               ((walsh(7,lane)<0)?-inj_r_q:inj_r_q);
            state<=ST_INJ_MUL;
          end
          ST_INJ_MUL: begin
            cycle_count<=cycle_count+1'b1;
            injection_product_q<=injection_ext;
            state<=ST_INJ_ROUND;
          end
          ST_INJ_ROUND: begin
            cycle_count<=cycle_count+1'b1;
            injection_q<=round_shift(injection_product_q,30);
            state<=ST_RING;
          end
          ST_RING: begin
            cycle_count<=cycle_count+1'b1;
            ring_value_q<=ring_value;
            ring_overflow_q<=(ring_value>8388607)||(ring_value < -8388608);
            state<=ST_WRITE;
          end
          ST_WRITE: begin
            cycle_count<=cycle_count+1'b1;
            if(ring_overflow_q) saturation_count<=saturation_count+1'b1;
            if(pos[lane]+1>=delay_for(lane)) pos[lane]<=0; else pos[lane]<=pos[lane]+1'b1;
            if(lane==7) begin lane<=0;proj<=0;acc<=0;projection_q<=0;next_filter_q<=0;state<=ST_PROJECT_TAP; end else begin lane<=lane+1'b1;state<=ST_INJ_SUM; end
          end
          ST_PROJECT_TAP: begin
            cycle_count<=cycle_count+1'b1;
            projection_tap_q<=projection_tap_d;
            state<=ST_PROJECT;
          end
          ST_PROJECT: begin
            cycle_count<=cycle_count+1'b1;
            // Seven mutually distinct Walsh rows (2..8) provide fixed output projections.
            if(lane==7) begin
              projection_sum_q<=acc+projection_product;
              acc<=0;lane<=0;state<=ST_PROJECT_NORM;
            end else begin acc<=acc+projection_product;lane<=lane+1'b1;state<=ST_PROJECT_TAP; end
          end
          ST_PROJECT_NORM: begin
            cycle_count<=cycle_count+1'b1;
            projection_q<=round_shift(projection_sum_q,30);
            state<=ST_WET_MUL;
          end
          ST_WET_MUL: begin
            cycle_count<=cycle_count+1'b1;
            wet_product_q<=projection_q*wet_ext;
            state<=ST_WET_ROUND;
          end
          ST_WET_ROUND: begin
            cycle_count<=cycle_count+1'b1;
            wet_value_q<=round_shift(wet_product_q,30);
            state<=ST_WET;
          end
          ST_WET: begin
            cycle_count<=cycle_count+1'b1;
            projected[proj]<=sat24(projection_value);
            if((projection_value>8388607)||(projection_value < -8388608)) saturation_count<=saturation_count+1'b1;
            if(proj==6) state<=ST_PUBLISH;
            else begin proj<=proj+1'b1;lane<=0;acc<=0;state<=ST_PROJECT_TAP; end
          end
          ST_PUBLISH: begin
            out_frame_id<=frame_q;out_valid<=1;frame_count<=frame_count+1'b1;
            last_frame_cycles<=cycle_count+1'b1;
            wet_fl<=projected[0];wet_c<=projected[1];wet_fr<=projected[2];wet_sl<=projected[3];
            wet_sr<=projected[4];wet_hp_l<=projected[5];wet_hp_r<=projected[6];
            cycle_count<=0;state<=ST_IDLE;
          end
          default: state<=ST_IDLE;
        endcase
      end
    end
endmodule
