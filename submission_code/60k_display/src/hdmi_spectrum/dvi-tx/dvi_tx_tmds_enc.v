// Three-stage TMDS pipeline (2026-10-05): input -> q_m -> {popcount,balance}
// -> TMDS.  Stage 1 does transition minimization, stage 2 registers the
// disparity inputs from the registered q_m, stage 3 does DC balance and
// output.  The symbol stream is bit-identical to the old two-stage form,
// delayed by one pixel clock (sim/tb_tmds_enc.v checks the equivalence).
module dvi_tx_tmds_enc #(
    parameter RD_BITS = 6
)(
    input clock,
    input reset,
    input den,
    input [7:0] data,
    input [1:0] ctrl,
    output reg [9:0] tmds
);
    function [3:0] count_ones;
        input [7:0] bits;
        reg [1:0] p0,p1,p2,p3;
        reg [2:0] h0,h1;
        begin
            p0={1'b0,bits[0]}+{1'b0,bits[1]};
            p1={1'b0,bits[2]}+{1'b0,bits[3]};
            p2={1'b0,bits[4]}+{1'b0,bits[5]};
            p3={1'b0,bits[6]}+{1'b0,bits[7]};
            h0={1'b0,p0}+{1'b0,p1};
            h1={1'b0,p2}+{1'b0,p3};
            count_ones={1'b0,h0}+{1'b0,h1};
        end
    endfunction

    wire [3:0] data_ones=count_ones(data);
    wire flip=(data_ones>4) || ((data_ones==4) && !data[0]);
    wire [8:0] q_m_next;
    assign q_m_next[0]=data[0];
    // Equivalent to the serial XOR/XNOR recurrence, but exposes independent
    // prefix reductions rather than eight chained conditional XOR stages.
    genvar k;
    generate for(k=1;k<8;k=k+1) begin: prefix
        assign q_m_next[k]=(^data[k:0]) ^ ((k%2)?flip:1'b0);
    end endgenerate
    assign q_m_next[8]=!flip;

    reg [8:0] q_m;
    reg den_reg;
    reg [1:0] ctrl_reg;
    reg signed [RD_BITS-1:0] cnt_q,cnt_d;
    reg [9:0] q_out;
    // 2026-10-03 timing fix: the disparity inputs are computed from q_m_next and
    // registered together with q_m, so the cnt_d path only sees registers plus a
    // small mux/adder instead of a popcount -> subtract -> mux -> add chain.
    // Registered one cycle earlier they hold exactly the same values, so the
    // TMDS mapping and the interface latency are unchanged (the bit-exact
    // equivalence test in tests/hdmi_20261003 still applies).
    // 2026-10-05 stage-2/3 split: the popcount of the (registered) q_m and
    // the symbol balance are now registered one cycle later, and q_m/den/ctrl
    // are carried one more cycle so stage 3 sees exactly the tuple the old
    // single-cycle form used.  The recurrence, the TMDS symbols and the reset
    // behaviour are unchanged; only the latency grows by one pixel clock, and
    // every lane (data, den, ctrl) grows with it, so the DVI stream shifts by
    // one pixel - invisible, but it removes 11 logic levels from
    // video_pixel_q -> balance_r (-0.681 ns at 150 MHz).
    reg [3:0] q_ones_r;
    reg signed [5:0] balance_r;
    reg [8:0] q_m2;
    reg den_reg2;
    reg [1:0] ctrl_reg2;
    wire neutral=(cnt_q==0) || (q_ones_r==4);
    wire invert=((cnt_q>0) && (q_ones_r>4)) ||
                ((cnt_q<0) && (q_ones_r<4));
    reg signed [5:0] delta;

    always @* begin
        delta=6'sd0;
        if(!den_reg2) begin
            case(ctrl_reg2)
                2'b00:q_out=10'b1101010100;
                2'b01:q_out=10'b0010101011;
                2'b10:q_out=10'b0101010100;
                2'b11:q_out=10'b1010101011;
            endcase
            cnt_d=0;
        end else begin
            if(neutral) begin
                q_out={~q_m2[8],q_m2[8],q_m2[8]?q_m2[7:0]:~q_m2[7:0]};
                delta=q_m2[8]?balance_r:-balance_r;
            end else if(invert) begin
                q_out={1'b1,q_m2[8],~q_m2[7:0]};
                delta=(q_m2[8]?6'sd2:6'sd0)-balance_r;
            end else begin
                q_out={1'b0,q_m2[8],q_m2[7:0]};
                delta=balance_r-(q_m2[8]?6'sd0:6'sd2);
            end
            cnt_d=cnt_q+delta;
        end
    end

    always @(posedge clock) begin
        if(reset) begin
            q_m<=0;
            q_m2<=0;
            den_reg<=0;
            den_reg2<=0;
            ctrl_reg<=0;
            ctrl_reg2<=0;
            cnt_q<=0;
            q_ones_r<=4'd0;
            // Reset value must equal what the pre-fix pipeline computed from the
            // reset value of q_m (popcount(0)-8 = -8), otherwise the very first
            // symbol after reset would pick a different DC-balance coding.
            balance_r<=-6'sd8;
            tmds<=0;
        end else begin
            q_m<=q_m_next;
            q_m2<=q_m;
            den_reg<=den;    den_reg2<=den_reg;
            ctrl_reg<=ctrl;  ctrl_reg2<=ctrl_reg;
            cnt_q<=cnt_d;
            //  Stage 2 registers the disparity inputs of the q_m loaded in
            //  this same edge: at the next edge stage 3 sees q_m2 (= that q_m)
            //  together with this popcount, exactly the tuple the old
            //  single-cycle form had.
            q_ones_r<=count_ones(q_m[7:0]);
            balance_r<=$signed({1'b0,count_ones(q_m[7:0]),1'b0})-6'sd8;
            tmds<=q_out;
        end
    end
endmodule
