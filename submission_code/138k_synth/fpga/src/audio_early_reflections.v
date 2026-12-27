// Standalone early-reflection and late-input-diffusion candidate.
// Inputs/late outputs are S24; early returns are S32. Coefficients are Q1.15.
// One synchronous 48-bit history RAM stores stereo frames; serialized reads
// and one shared multiplier keep the implementation small.
module audio_early_reflections #(
    // All current taps are <=571 samples; 1024 retains the complete history.
    // HISTORY_DEPTH must be a power of two greater than the longest tap.
    parameter integer HISTORY_DEPTH = 1024,
    parameter integer ADDR_W = $clog2(HISTORY_DEPTH)
)(
    input wire clk,
    input wire resetn,
    input wire run_enable,
    input wire [1:0] preset_id,
    input wire in_valid,
    output wire in_ready,
    input wire [15:0] in_frame_id,
    input wire signed [23:0] in_send_l,
    input wire signed [23:0] in_send_r,
    output reg out_valid,
    input wire out_ready,
    output reg [15:0] out_frame_id,
    output reg signed [23:0] late_l,
    output reg signed [23:0] late_r,
    output reg signed [31:0] early_fl,
    output reg signed [31:0] early_c,
    output reg signed [31:0] early_fr,
    output reg signed [31:0] early_sl,
    output reg signed [31:0] early_sr,
    output reg signed [31:0] early_hp_l,
    output reg signed [31:0] early_hp_r,
    output reg preset_busy,
    output reg [31:0] saturation_count
);
    localparam [3:0] ST_CLEAR=0, ST_IDLE=1, ST_READ=2, ST_DRAIN=3,
                     ST_MAC=4, ST_DONE=5, ST_AP1=6, ST_AP2=7,
                     ST_AP1_CLIP=8, ST_AP2_CLIP=9,
                     ST_MAC_MUL=10, ST_MAC_ACC=11,
                     ST_AP1_SUM=12, ST_AP1_ROUND=13,
                     ST_AP2_SUM=14, ST_AP2_ROUND=15;
    localparam integer NTAPS=7;
    reg [3:0] state;
    reg signed [23:0] hist_l [0:HISTORY_DEPTH-1];
    reg signed [23:0] hist_r [0:HISTORY_DEPTH-1];
    reg signed [23:0] ram_l_q, ram_r_q;
    reg [ADDR_W-1:0] wr_ptr, clear_ptr;
    reg [1:0] active_preset, requested_preset;
    reg [15:0] saved_id;
    reg signed [23:0] saved_l, saved_r;
    reg [3:0] read_index;
    reg rd_pending;
    reg [3:0] rd_tag;
    reg signed [23:0] taps_l [0:NTAPS-1];
    reg signed [23:0] taps_r [0:NTAPS-1];
    reg [3:0] mac_tap, mac_bus;
    reg signed [31:0] early_acc [0:6];
    reg signed [23:0] ap_x1_l, ap_x1_r, ap_x2_l, ap_x2_r;
    reg signed [23:0] ap_y1_l, ap_y1_r, ap_y2_l, ap_y2_r;
    reg signed [23:0] ap_input_l, ap_input_r;
    reg signed [23:0] ap_stage1_l, ap_stage1_r;
    reg signed [23:0] ap_stage2_l, ap_stage2_r;
    reg signed [24:0] ap_raw1_l, ap_raw1_r, ap_raw2_l, ap_raw2_r;
    // Shared arithmetic registers separate each carry chain. S25 holds y-x;
    // S26 holds 2*x_prev+(y-x), including the full S24 input extremes.
    reg signed [24:0] ap_diff_l, ap_diff_r;
    reg signed [25:0] ap_numerator_l, ap_numerator_r;
    reg signed [23:0] late_calc_l, late_calc_r;
    reg signed [47:0] mac_product;
    // The center tap forms L+R before its gain, requiring one guard bit.
    reg signed [24:0] selected_sample;
    reg signed [15:0] selected_coeff;
    reg signed [33:0] rounded;
    reg signed [34:0] sat_value;
    integer i;

    assign in_ready = (state==ST_IDLE) && run_enable && !out_valid && !preset_busy;

    function [ADDR_W-1:0] tap_delay;
      input [1:0] p;
      input [3:0] t;
      begin
        case (p)
          0: case(t) 0:tap_delay=11'd31; 1:tap_delay=11'd47; 2:tap_delay=11'd67; 3:tap_delay=11'd89; 4:tap_delay=11'd113; 5:tap_delay=11'd139; default:tap_delay=11'd167; endcase
          1: case(t) 0:tap_delay=11'd53; 1:tap_delay=11'd79; 2:tap_delay=11'd109; 3:tap_delay=11'd149; 4:tap_delay=11'd191; 5:tap_delay=11'd239; default:tap_delay=11'd293; endcase
          default: case(t) 0:tap_delay=11'd83; 1:tap_delay=11'd127; 2:tap_delay=11'd181; 3:tap_delay=11'd251; 4:tap_delay=11'd337; 5:tap_delay=11'd443; default:tap_delay=11'd571; endcase
        endcase
      end
    endfunction

    function [ADDR_W-1:0] predelay;
      input [1:0] p;
      begin case(p) 0:predelay=11'd2; 1:predelay=11'd96; default:predelay=11'd220; endcase end
    endfunction

    function [ADDR_W-1:0] read_delay;
      input [1:0] p; input [3:0] idx;
      begin
        if(idx==7) read_delay=predelay(p);
        else read_delay=tap_delay(p,idx);
      end
    endfunction

    // Sparse reflection matrix. Each row is a history tap, each column is
    // FL,C,FR,SL,SR,HP_L,HP_R. Signed cross taps preserve stereo polarity.
    function signed [15:0] coeff;
      input [1:0] p; input [3:0] t; input [3:0] b;
      reg signed [15:0] coeff_small, coeff_med, coeff_low;
      begin
        case(p) 0: begin coeff_small=16'sd4096; coeff_med=16'sd2048; coeff_low=16'sd1024; end
                1: begin coeff_small=16'sd3072; coeff_med=16'sd1536; coeff_low=16'sd768; end
                default: begin coeff_small=16'sd2048; coeff_med=16'sd1024; coeff_low=16'sd512; end endcase
        coeff=0;
        case(t)
          0: if(b==0) coeff=coeff_small;
          1: if(b==1) coeff=coeff_med;
          2: if(b==2) coeff=coeff_small;
          3: if(b==3) coeff=coeff_small; else if(b==4) coeff=-coeff_low;
          4: if(b==4) coeff=coeff_small; else if(b==3) coeff=-coeff_low;
          5: if(b==5) coeff=coeff_low; else if(b==6) coeff=coeff_low;
          6: if(b==6) coeff=coeff_low; else if(b==5) coeff=coeff_low;
        endcase
      end
    endfunction

    function signed [23:0] sat24;
      input signed [63:0] x;
      begin
        if (x > 64'sd8388607) sat24=24'sh7fffff;
        else if (x < -64'sd8388608) sat24=24'sh800000;
        else sat24=x[23:0];
      end
    endfunction

    function signed [33:0] round15;
      input signed [47:0] x;
      reg signed [48:0] biased;
      begin
        // One guard bit also preserves rounding of the positive S48 limit.
        biased=$signed({x[47],x})+49'sd16384-(x[47]?49'sd1:49'sd0);
        round15=biased>>>15;
      end
    endfunction

    function signed [24:0] allpass_round;
      input signed [25:0] numerator;
      begin
        // Same ties-away-from-zero result as the original numerator+1
        // before shifting; only positive odd numerators need an increment.
        allpass_round=$signed(numerator[25:1])+
                      $signed({24'd0,(!numerator[25] && numerator[0])});
      end
    endfunction

    function clips24;
      input signed [24:0] x;
      begin clips24=(x>25'sd8388607)||(x< -25'sd8388608); end
    endfunction

    // Synchronous read port: address is issued in ST_READ, data is consumed
    // on the following clock. Input write is a separate port in the same clock.
    always @(posedge clk) begin
      if (state==ST_READ) begin
        // wr_ptr already points at the next slot after the accepted write;
        // subtract one to address relative to the just-accepted frame.
        ram_l_q <= hist_l[(wr_ptr-1'b1-read_delay(active_preset,read_index)) & (HISTORY_DEPTH-1)];
        ram_r_q <= hist_r[(wr_ptr-1'b1-read_delay(active_preset,read_index)) & (HISTORY_DEPTH-1)];
      end
    end

    always @(posedge clk) begin
      if (!resetn) begin
        state<=ST_CLEAR; clear_ptr<=0; wr_ptr<=0; active_preset<=0; requested_preset<=0;
        preset_busy<=1; out_valid<=0; out_frame_id<=0; late_l<=0; late_r<=0;
        early_fl<=0; early_c<=0; early_fr<=0; early_sl<=0; early_sr<=0; early_hp_l<=0; early_hp_r<=0;
        saved_id<=0; saved_l<=0; saved_r<=0; read_index<=0; rd_pending<=0; rd_tag<=0;
        ap_x1_l<=0; ap_x1_r<=0; ap_x2_l<=0; ap_x2_r<=0; ap_y1_l<=0; ap_y1_r<=0; ap_y2_l<=0; ap_y2_r<=0;
        ap_input_l<=0; ap_input_r<=0;
        saturation_count<=0; mac_tap<=0; mac_bus<=0;
        for(i=0;i<NTAPS;i=i+1) begin taps_l[i]<=0; taps_r[i]<=0; end
        for(i=0;i<7;i=i+1) early_acc[i]<=0;
      end else begin
        if (state==ST_CLEAR) begin
          hist_l[clear_ptr]<=0; hist_r[clear_ptr]<=0;
          if (clear_ptr==HISTORY_DEPTH-1) begin clear_ptr<=0; state<=ST_IDLE; preset_busy<=0; end
          else clear_ptr<=clear_ptr+1'b1;
        end
        if (!run_enable && state==ST_IDLE && !preset_busy && preset_id!=active_preset) begin
          requested_preset<=preset_id; active_preset<=preset_id; preset_busy<=1;
          state<=ST_CLEAR; clear_ptr<=0;
          wr_ptr<=0; rd_pending<=0;
          ap_x1_l<=0; ap_x1_r<=0; ap_x2_l<=0; ap_x2_r<=0; ap_y1_l<=0; ap_y1_r<=0; ap_y2_l<=0; ap_y2_r<=0;
        end
        if (in_valid && in_ready) begin
          hist_l[wr_ptr]<=in_send_l; hist_r[wr_ptr]<=in_send_r;
          saved_id<=in_frame_id; saved_l<=in_send_l; saved_r<=in_send_r;
          if (wr_ptr==HISTORY_DEPTH-1) wr_ptr<=0; else wr_ptr<=wr_ptr+1'b1;
          read_index<=0; rd_pending<=0; state<=ST_READ;
          for(i=0;i<7;i=i+1) early_acc[i]<=0;
        end
        if (state==ST_READ) begin
          if (rd_pending) begin
            if (rd_tag<NTAPS) begin taps_l[rd_tag]<=ram_l_q; taps_r[rd_tag]<=ram_r_q; end
          end
          rd_pending<=1; rd_tag<=read_index;
          if (read_index==NTAPS) begin state<=ST_DRAIN; rd_pending<=0; end
          else read_index<=read_index+1'b1;
        end
        if (state==ST_DRAIN) begin
          if (rd_tag<NTAPS) begin taps_l[rd_tag]<=ram_l_q; taps_r[rd_tag]<=ram_r_q; end
          // Register the predelay sample before evaluating the two allpasses.
          // Splitting their recurrence shortens the RAM-to-diagnostic path.
          ap_input_l<=ram_l_q; ap_input_r<=ram_r_q;
          state<=ST_AP1;
        end
        if (state==ST_AP1) begin
          ap_diff_l<=$signed({ap_y1_l[23],ap_y1_l})-$signed({ap_input_l[23],ap_input_l});
          ap_diff_r<=$signed({ap_y1_r[23],ap_y1_r})-$signed({ap_input_r[23],ap_input_r});
          state<=ST_AP1_SUM;
        end
        if (state==ST_AP1_SUM) begin
          ap_numerator_l<=$signed({ap_x1_l[23],ap_x1_l,1'b0})+$signed({ap_diff_l[24],ap_diff_l});
          ap_numerator_r<=$signed({ap_x1_r[23],ap_x1_r,1'b0})+$signed({ap_diff_r[24],ap_diff_r});
          state<=ST_AP1_ROUND;
        end
        if (state==ST_AP1_ROUND) begin
          ap_raw1_l<=allpass_round(ap_numerator_l);
          ap_raw1_r<=allpass_round(ap_numerator_r);
          state<=ST_AP1_CLIP;
        end
        if (state==ST_AP1_CLIP) begin
          // Separate the recurrence arithmetic from clipping and diagnostics.
          ap_stage1_l<=sat24($signed(ap_raw1_l));
          ap_stage1_r<=sat24($signed(ap_raw1_r));
          if (clips24(ap_raw1_l)||clips24(ap_raw1_r))
            saturation_count<=saturation_count+{30'd0,clips24(ap_raw1_l)}+{30'd0,clips24(ap_raw1_r)};
          state<=ST_AP2;
        end
        if (state==ST_AP2) begin
          // Second allpass consumes the registered first-stage results.
          ap_diff_l<=$signed({ap_y2_l[23],ap_y2_l})-$signed({ap_stage1_l[23],ap_stage1_l});
          ap_diff_r<=$signed({ap_y2_r[23],ap_y2_r})-$signed({ap_stage1_r[23],ap_stage1_r});
          state<=ST_AP2_SUM;
        end
        if (state==ST_AP2_SUM) begin
          ap_numerator_l<=$signed({ap_x2_l[23],ap_x2_l,1'b0})+$signed({ap_diff_l[24],ap_diff_l});
          ap_numerator_r<=$signed({ap_x2_r[23],ap_x2_r,1'b0})+$signed({ap_diff_r[24],ap_diff_r});
          state<=ST_AP2_ROUND;
        end
        if (state==ST_AP2_ROUND) begin
          ap_raw2_l<=allpass_round(ap_numerator_l);
          ap_raw2_r<=allpass_round(ap_numerator_r);
          state<=ST_AP2_CLIP;
        end
        if (state==ST_AP2_CLIP) begin
          ap_stage2_l = sat24($signed(ap_raw2_l));
          ap_stage2_r = sat24($signed(ap_raw2_r));
          ap_y2_l<=ap_stage2_l; ap_y2_r<=ap_stage2_r;
          ap_x1_l<=ap_input_l; ap_x1_r<=ap_input_r;
          ap_x2_l<=ap_stage1_l; ap_x2_r<=ap_stage1_r;
          ap_y1_l<=ap_stage1_l; ap_y1_r<=ap_stage1_r;
          late_calc_l<=ap_stage2_l; late_calc_r<=ap_stage2_r;
          if (clips24(ap_raw2_l)||clips24(ap_raw2_r))
            saturation_count<=saturation_count+{30'd0,clips24(ap_raw2_l)}+{30'd0,clips24(ap_raw2_r)};
          mac_tap<=0; mac_bus<=0; state<=ST_MAC;
        end
        if (state==ST_MAC) begin
          if(mac_bus<7) begin
            if(mac_tap==1) selected_sample<=$signed({taps_l[mac_tap][23],taps_l[mac_tap]})+
                $signed({taps_r[mac_tap][23],taps_r[mac_tap]});
            else if ((mac_tap==0) || (mac_tap==3 && mac_bus==3) ||
                     (mac_tap==4 && mac_bus==3) || (mac_tap==5 && mac_bus==5) ||
                     (mac_tap==6 && mac_bus==5)) selected_sample<=taps_l[mac_tap];
            else selected_sample<=taps_r[mac_tap];
            selected_coeff<=coeff(active_preset,mac_tap,mac_bus);
            state<=ST_MAC_MUL;
          end else begin
            state<=ST_DONE;
          end
        end
        if (state==ST_MAC_MUL) begin
          mac_product<=$signed(selected_sample)*$signed(selected_coeff);
          state<=ST_MAC_ACC;
        end
        if (state==ST_MAC_ACC) begin
          rounded=round15(mac_product);
          sat_value=$signed({{3{early_acc[mac_bus][31]}},early_acc[mac_bus]})+
                    $signed({rounded[33],rounded});
          if(sat_value>35'sd2147483647) begin early_acc[mac_bus]<=32'sh7fffffff; saturation_count<=saturation_count+1'b1; end
          else if(sat_value < -35'sd2147483648) begin early_acc[mac_bus]<=32'sh80000000; saturation_count<=saturation_count+1'b1; end
          else early_acc[mac_bus]<=sat_value[31:0];
          if(mac_tap==NTAPS-1) begin mac_tap<=0; mac_bus<=mac_bus+1'b1; end
          else mac_tap<=mac_tap+1'b1;
          state<=ST_MAC;
        end
        if (state==ST_DONE) begin
          out_frame_id<=saved_id; late_l<=late_calc_l; late_r<=late_calc_r;
          early_fl<=early_acc[0]; early_c<=early_acc[1]; early_fr<=early_acc[2];
          early_sl<=early_acc[3]; early_sr<=early_acc[4]; early_hp_l<=early_acc[5]; early_hp_r<=early_acc[6];
          out_valid<=1; state<=ST_IDLE;
        end
        if (out_valid && out_ready) out_valid<=0;
      end
    end
endmodule
