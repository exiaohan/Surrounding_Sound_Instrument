// Standalone source-aware candidate. One shared (SOURCE_BITS+1)x17 multiplier
// is reused for dry FL/FR/C products. Wider source containers preserve summed
// PCM channel headroom before the common master. Frame outputs are S32.
// Q15 products intentionally use arithmetic >>>15 (floor for negative values).
module audio_scene_renderer #(parameter MAX_SOURCES=64, parameter SOURCE_BITS=24,
                              parameter WET_BITS=24) (
    input wire clk, input wire resetn,
    input wire in_valid, output wire in_ready,
    input wire [15:0] in_frame_id, input wire [7:0] in_source_id,
    input wire signed [SOURCE_BITS-1:0] dry_l, input wire signed [SOURCE_BITS-1:0] dry_r,
    input wire [15:0] k_q15, input wire [15:0] b_q15, input wire frame_end,
    // Seven independent shared-FDN projections, sampled with the last source.
    input wire signed [WET_BITS-1:0] wet_fl, wet_c, wet_fr, wet_sl, wet_sr, wet_hp_l, wet_hp_r,
    output reg out_valid, input wire out_ready,
    output reg [15:0] out_frame_id,
    output reg signed [31:0] out_fl, out_c, out_fr, out_sl, out_sr, out_hp_l, out_hp_r,
    output reg [31:0] saturation_count,
    output reg protocol_error, output reg coefficient_error
);
    localparam IDLE=3'd0,MUL_FL=3'd1,MUL_FR=3'd2,MUL_C=3'd3,FINISH=3'd4;
    reg [2:0] state;
    reg active;
    reg [15:0] active_frame;
    reg [6:0] source_count;
    reg [255:0] seen_source;
    reg signed [39:0] acc_fl,acc_c,acc_fr,acc_hpl,acc_hpr;
    reg signed [SOURCE_BITS-1:0] s_l,s_r;
    reg [15:0] s_frame,s_k,s_b;
    reg [7:0] s_source;
    reg s_end;
    reg signed [WET_BITS-1:0] s_wfl,s_wc,s_wfr,s_wsl,s_wsr,s_whpl,s_whpr;
    reg signed [SOURCE_BITS+17:0] product_q,p_fl,p_fr,p_c;
    reg signed [SOURCE_BITS:0] mult_a;
    reg signed [16:0] mult_b;
    wire signed [SOURCE_BITS+17:0] mult_product=mult_a*mult_b;
    wire signed [SOURCE_BITS:0] dry_sum=$signed(s_l)+$signed(s_r);
    reg [15:0] k_limit;
    reg b_valid;
    wire coeff_ok=b_valid&&(s_k<=k_limit);
    wire signed [SOURCE_BITS+2:0] term_fl=p_fl>>>15;
    wire signed [SOURCE_BITS+2:0] term_fr=p_fr>>>15;
    wire signed [SOURCE_BITS+2:0] term_c=p_c>>>15;
    wire signed [39:0] hp_l_term=$signed(s_l)+$signed(s_whpl);
    wire signed [39:0] hp_r_term=$signed(s_r)+$signed(s_whpr);
    wire signed [39:0] frame_fl=acc_fl+term_fl+s_wfl;
    wire signed [39:0] frame_c=acc_c+term_c+s_wc;
    wire signed [39:0] frame_fr=acc_fr+term_fr+s_wfr;
    wire signed [39:0] frame_sl=s_wsl;
    wire signed [39:0] frame_sr=s_wsr;
    wire signed [39:0] frame_hpl=acc_hpl+hp_l_term;
    wire signed [39:0] frame_hpr=acc_hpr+hp_r_term;
    assign in_ready=(state==IDLE)&&!out_valid&&(source_count<MAX_SOURCES);

    // Exact safe subset of k^2+2*b^2<=2^30. This small b table replaces two
    // coefficient-square multipliers while preserving an explicit bound.
    always @* begin
      case(s_b)
        16'd0: begin k_limit=16'd32768;b_valid=1'b1;end
        16'd8192: begin k_limit=16'd30651;b_valid=1'b1;end
        16'd16384: begin k_limit=16'd23170;b_valid=1'b1;end
        16'd23170: begin k_limit=16'd209;b_valid=1'b1;end
        default: begin k_limit=16'd0;b_valid=1'b0;end
      endcase
    end

    always @* begin
      mult_a=0;mult_b=0;
      case(state)
        MUL_FL:begin mult_a={s_l[SOURCE_BITS-1],s_l};mult_b=$signed({1'b0,s_k});end
        MUL_FR:begin mult_a={s_r[SOURCE_BITS-1],s_r};mult_b=$signed({1'b0,s_k});end
        MUL_C:begin mult_a=dry_sum;mult_b=$signed({1'b0,s_b});end
        default:begin mult_a=0;mult_b=0;end
      endcase
    end
    function signed [31:0] sat32;
      input signed [39:0] x;
      begin
        if(x>40'sd2147483647)sat32=32'sh7fffffff;
        else if(x< -40'sd2147483648)sat32=32'sh80000000;
        else sat32=x[31:0];
      end
    endfunction

    always @(posedge clk or negedge resetn) begin
      if(!resetn) begin
        state<=IDLE;active<=0;active_frame<=0;source_count<=0;seen_source<=0;
        out_valid<=0;out_frame_id<=0;product_q<=0;p_fl<=0;p_fr<=0;p_c<=0;
        acc_fl<=0;acc_c<=0;acc_fr<=0;acc_hpl<=0;acc_hpr<=0;
        out_fl<=0;out_c<=0;out_fr<=0;out_sl<=0;out_sr<=0;out_hp_l<=0;out_hp_r<=0;
        saturation_count<=0;protocol_error<=0;coefficient_error<=0;
      end else begin
        if(out_valid&&out_ready)out_valid<=0;
        if(state==IDLE && in_valid && in_ready) begin
          if((active&&seen_source[in_source_id])||(active&&(in_frame_id!=active_frame))) begin
            active<=0;source_count<=0;seen_source<=0;protocol_error<=1;
            acc_fl<=0;acc_c<=0;acc_fr<=0;acc_hpl<=0;acc_hpr<=0;
          end else begin
            s_l<=dry_l;s_r<=dry_r;s_frame<=in_frame_id;s_source<=in_source_id;s_k<=k_q15;s_b<=b_q15;s_end<=frame_end;
            s_wfl<=wet_fl;s_wc<=wet_c;s_wfr<=wet_fr;s_wsl<=wet_sl;s_wsr<=wet_sr;s_whpl<=wet_hp_l;s_whpr<=wet_hp_r;
            state<=MUL_FL;
          end
        end else begin
          case(state)
            MUL_FL:begin product_q<=mult_product;p_fl<=mult_product;state<=MUL_FR;end
            MUL_FR:begin product_q<=mult_product;p_fr<=mult_product;state<=MUL_C;end
            MUL_C:begin product_q<=mult_product;p_c<=mult_product;state<=FINISH;end
            FINISH:begin
              if(!coeff_ok) begin
                active<=0;source_count<=0;seen_source<=0;coefficient_error<=1;
                acc_fl<=0;acc_c<=0;acc_fr<=0;acc_hpl<=0;acc_hpr<=0;
              end else if(s_end) begin
                out_frame_id<=s_frame;out_fl<=sat32(frame_fl);out_c<=sat32(frame_c);out_fr<=sat32(frame_fr);
                out_sl<=sat32(frame_sl);out_sr<=sat32(frame_sr);out_hp_l<=sat32(frame_hpl);out_hp_r<=sat32(frame_hpr);
                out_valid<=1;active<=0;source_count<=0;seen_source<=0;
                if((frame_fl>40'sd2147483647)||(frame_fl< -40'sd2147483648)||(frame_c>40'sd2147483647)||(frame_c< -40'sd2147483648)||
                   (frame_fr>40'sd2147483647)||(frame_fr< -40'sd2147483648)||(frame_sl>40'sd2147483647)||(frame_sl< -40'sd2147483648)||
                   (frame_sr>40'sd2147483647)||(frame_sr< -40'sd2147483648)||(frame_hpl>40'sd2147483647)||(frame_hpl< -40'sd2147483648)||
                   (frame_hpr>40'sd2147483647)||(frame_hpr< -40'sd2147483648))saturation_count<=saturation_count+1'b1;
                acc_fl<=0;acc_c<=0;acc_fr<=0;acc_hpl<=0;acc_hpr<=0;
              end else begin
                if(!active)begin active<=1;active_frame<=s_frame;source_count<=1;seen_source<=(256'b1<<s_source);end
                else source_count<=source_count+1'b1;
                if(active)seen_source[s_source]<=1'b1;
                acc_fl<=acc_fl+term_fl;acc_c<=acc_c+term_c;acc_fr<=acc_fr+term_fr;
                acc_hpl<=acc_hpl+s_l;acc_hpr<=acc_hpr+s_r;
              end
              state<=IDLE;
            end
            default:state<=IDLE;
          endcase
        end
      end
    end
endmodule
