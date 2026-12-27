// Standalone fixed-latency candidate. One shared signed 50x17 multiplier is
// time-multiplexed over three LP updates and eight common-gain products.
// Samples are integer containers; Q15 products use arithmetic floor shift.
// The uncalibrated LFE projection is a fixed quarter per front low-pass input.
// The existing *_hp_l/r identifiers mean full-band headphone L/R program.
// MASTER_SLEW_Q15 is supported in [1,32768]; default is 128.
module bass_management #(parameter MASTER_SLEW_Q15=128) (
    input wire clk, input wire resetn,
    input wire in_valid, output wire in_ready, input wire [15:0] in_frame_id,
    input wire signed [31:0] in_fl, in_c, in_fr, in_sl, in_sr, in_hp_l, in_hp_r,
    input wire bass_bypass, input wire [15:0] alpha_q15,
    input wire [15:0] master_target_q15, input wire mute,
    output reg out_valid, input wire out_ready, output reg [15:0] out_frame_id,
    output reg signed [31:0] out_fl, out_fr, out_c, out_lfe, out_sl, out_sr, out_hp_l, out_hp_r,
    output wire [255:0] out_frame,
    output reg [31:0] saturation_count,
    output reg [31:0] frame_count, output reg config_error
);
    localparam IDLE=5'd0, LP_FL_MUL=5'd1, LP_FL_USE=5'd2,
      LP_C_MUL=5'd3, LP_C_USE=5'd4, LP_FR_MUL=5'd5, LP_FR_USE=5'd6,
      G_FL_MUL=5'd7, G_FL_USE=5'd8, G_FR_MUL=5'd9, G_FR_USE=5'd10,
      G_C_MUL=5'd11, G_C_USE=5'd12, G_LFE_MUL=5'd13, G_LFE_USE=5'd14,
      G_SL_MUL=5'd15, G_SL_USE=5'd16, G_PUBLISH=5'd17;
    reg [4:0] state;
    reg [2:0] gain_index;
    reg signed [47:0] lp_fl, lp_c, lp_fr;
    reg signed [31:0] s_fl,s_fr,s_c,s_sl,s_sr,s_hpl,s_hpr;
    reg [15:0] s_frame, s_gain;
    reg s_bypass;
    reg [15:0] s_alpha;
    reg signed [48:0] front_fl,front_fr,front_c;
    reg signed [49:0] front_lfe;
    reg signed [50:0] gain_fl,gain_fr,gain_c,gain_lfe,gain_sl,gain_sr,gain_hpl,gain_hpr;
    reg signed [47:0] lp_next_fl,lp_next_c,lp_next_fr;
    reg signed [66:0] product_q;
    reg signed [49:0] mult_a;
    reg signed [16:0] mult_b;
    wire signed [66:0] mult_product = mult_a * mult_b;
    reg [15:0] master_gain_q15;
    wire [15:0] alpha_snapshot = bass_bypass ? 16'd32768 : (alpha_q15>16'd32768 ? 16'd32768 : alpha_q15);
    wire [15:0] master_goal = mute ? 16'd0 : (master_target_q15>16'd32768 ? 16'd32768 : master_target_q15);
    wire [16:0] gain_delta = master_goal>=master_gain_q15 ? ({1'b0,master_goal}-{1'b0,master_gain_q15}) : ({1'b0,master_gain_q15}-{1'b0,master_goal});
    wire [15:0] gain_next = gain_delta<=MASTER_SLEW_Q15 ? master_goal :
      (master_goal>master_gain_q15 ? master_gain_q15+MASTER_SLEW_Q15 : master_gain_q15-MASTER_SLEW_Q15);
    wire signed [47:0] lp_fr_candidate = lp_fr+(product_q>>>15);
    wire signed [49:0] sum_lp_candidate = {{2{lp_next_fl[47]}},lp_next_fl}+{{2{lp_next_c[47]}},lp_next_c}+{{2{lp_fr_candidate[47]}},lp_fr_candidate};
    assign in_ready = (state==IDLE) && !out_valid;

    always @* begin
      mult_a=0; mult_b=0;
      case(state)
        LP_FL_MUL: begin mult_a=$signed({s_fl,15'b0})-lp_fl; mult_b=$signed({1'b0,s_alpha}); end
        LP_C_MUL:  begin mult_a=$signed({s_c,15'b0})-lp_c; mult_b=$signed({1'b0,s_alpha}); end
        LP_FR_MUL: begin mult_a=$signed({s_fr,15'b0})-lp_fr; mult_b=$signed({1'b0,s_alpha}); end
        G_FL_MUL: begin mult_a=front_fl; mult_b=$signed({1'b0,s_gain}); end
        G_FR_MUL: begin mult_a=front_fr; mult_b=$signed({1'b0,s_gain}); end
        G_C_MUL: begin mult_a=front_c; mult_b=$signed({1'b0,s_gain}); end
        G_LFE_MUL: begin mult_a=front_lfe; mult_b=$signed({1'b0,s_gain}); end
        G_SL_MUL: begin mult_a=$signed(s_sl); mult_b=$signed({1'b0,s_gain}); end
        default: begin
          if(state==G_SL_USE && gain_index==1) begin mult_a=$signed(s_sr);mult_b=$signed({1'b0,s_gain});end
          else if(state==G_SL_USE && gain_index==2) begin mult_a=$signed(s_hpl);mult_b=$signed({1'b0,s_gain});end
          else if(state==G_SL_USE && gain_index==3) begin mult_a=$signed(s_hpr);mult_b=$signed({1'b0,s_gain});end
        end
      endcase
    end

    function signed [31:0] sat24ext;
      input signed [50:0] x;
      begin
        if (x>51'sd8388607) sat24ext=32'h007fffff;
        else if (x< -51'sd8388608) sat24ext=32'hff800000;
        else sat24ext={{8{x[23]}},x[23:0]};
      end
    endfunction
    assign out_frame = {out_hp_r,out_hp_l,out_sr,out_sl,out_lfe,out_c,out_fr,out_fl};

    always @(posedge clk or negedge resetn) begin
      if(!resetn) begin
        state<=IDLE;gain_index<=0;lp_fl<=0;lp_c<=0;lp_fr<=0;lp_next_fl<=0;lp_next_c<=0;lp_next_fr<=0;
        product_q<=0;master_gain_q15<=0;s_gain<=0;
        out_valid<=0;out_frame_id<=0;saturation_count<=0;frame_count<=0;config_error<=0;
        out_fl<=0;out_fr<=0;out_c<=0;out_lfe<=0;out_sl<=0;out_sr<=0;out_hp_l<=0;out_hp_r<=0;
        front_fl<=0;front_fr<=0;front_c<=0;front_lfe<=0;
      end else begin
        if(out_valid && out_ready) out_valid<=0;
        case(state)
          IDLE: if(in_valid && in_ready) begin
            s_frame<=in_frame_id;s_fl<=in_fl;s_fr<=in_fr;s_c<=in_c;s_sl<=in_sl;s_sr<=in_sr;s_hpl<=in_hp_l;s_hpr<=in_hp_r;
            s_bypass<=bass_bypass;s_alpha<=alpha_snapshot;s_gain<=gain_next;
            master_gain_q15<=gain_next;state<=LP_FL_MUL;
            if((alpha_q15>16'd32768)||(master_target_q15>16'd32768)) config_error<=1;
          end
          LP_FL_MUL: begin product_q<=mult_product;state<=LP_FL_USE;end
          LP_FL_USE: begin lp_next_fl<=lp_fl+(product_q>>>15);lp_fl<=lp_fl+(product_q>>>15);state<=LP_C_MUL;end
          LP_C_MUL: begin product_q<=mult_product;state<=LP_C_USE;end
          LP_C_USE: begin lp_next_c<=lp_c+(product_q>>>15);lp_c<=lp_c+(product_q>>>15);state<=LP_FR_MUL;end
          LP_FR_MUL: begin product_q<=mult_product;state<=LP_FR_USE;end
          LP_FR_USE: begin
            lp_next_fr<=lp_fr+(product_q>>>15);lp_fr<=lp_fr+(product_q>>>15);
            front_fl<=s_bypass?$signed({{17{s_fl[31]}},s_fl}):($signed({{17{s_fl[31]}},s_fl})-(lp_next_fl>>>15));
            front_fr<=s_bypass?$signed({{17{s_fr[31]}},s_fr}):($signed({{17{s_fr[31]}},s_fr})-(lp_fr_candidate>>>15));
            front_c<=s_bypass?$signed({{17{s_c[31]}},s_c}):($signed({{17{s_c[31]}},s_c})-(lp_next_c>>>15));
            front_lfe<=s_bypass?50'sd0:(sum_lp_candidate>>>17);
            state<=G_FL_MUL;
          end
          G_FL_MUL: begin product_q<=mult_product;state<=G_FL_USE;end
          G_FL_USE: begin gain_fl<=product_q>>>15;state<=G_FR_MUL;end
          G_FR_MUL: begin product_q<=mult_product;state<=G_FR_USE;end
          G_FR_USE: begin gain_fr<=product_q>>>15;state<=G_C_MUL;end
          G_C_MUL: begin product_q<=mult_product;state<=G_C_USE;end
          G_C_USE: begin gain_c<=product_q>>>15;state<=G_LFE_MUL;end
          G_LFE_MUL: begin product_q<=mult_product;state<=G_LFE_USE;end
          G_LFE_USE: begin gain_lfe<=product_q>>>15;gain_index<=0;state<=G_SL_MUL;end
          G_SL_MUL: begin product_q<=mult_product;state<=G_SL_USE;end
          G_SL_USE: begin
            case(gain_index)
              0: begin gain_sl<=product_q>>>15;gain_index<=1;end
              1: begin gain_sr<=mult_product>>>15;gain_index<=2;end
              2: begin gain_hpl<=mult_product>>>15;gain_index<=3;end
              default: begin gain_hpr<=mult_product>>>15;gain_index<=0;state<=G_PUBLISH;end
            endcase
          end
          // Publish from registered gains only; the DSP output is not
          // compared and saturated in the cycle it is produced.
          G_PUBLISH: begin
            out_frame_id<=s_frame;out_valid<=1;frame_count<=frame_count+1'b1;state<=IDLE;
            out_fl<=sat24ext(gain_fl);out_fr<=sat24ext(gain_fr);out_c<=sat24ext(gain_c);out_lfe<=sat24ext(gain_lfe);
            out_sl<=sat24ext(gain_sl);out_sr<=sat24ext(gain_sr);out_hp_l<=sat24ext(gain_hpl);out_hp_r<=sat24ext(gain_hpr);
            if((gain_fl>51'sd8388607)||(gain_fl< -51'sd8388608)||(gain_fr>51'sd8388607)||(gain_fr< -51'sd8388608)||
               (gain_c>51'sd8388607)||(gain_c< -51'sd8388608)||(gain_lfe>51'sd8388607)||(gain_lfe< -51'sd8388608)||
               (gain_sl>51'sd8388607)||(gain_sl< -51'sd8388608)||(gain_sr>51'sd8388607)||(gain_sr< -51'sd8388608)||
               (gain_hpl>51'sd8388607)||(gain_hpl< -51'sd8388608)||
               (gain_hpr>51'sd8388607)||(gain_hpr< -51'sd8388608)) saturation_count<=saturation_count+1'b1;
          end
          default: state<=IDLE;
        endcase
      end
    end
endmodule
