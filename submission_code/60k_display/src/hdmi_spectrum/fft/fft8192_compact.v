// Low-BSRAM radix-2 FFT for the HDMI spectrum analyzer.
// Natural-order input/output, fixed-point result is approximately FFT(x)/8192.
module FFT_8192_compact #(
    parameter INPUT_STALLABLE=0
) (
    input wire clk, input wire rst, input wire start,
    input wire [15:0] xn_re, input wire [15:0] xn_im,
    input wire xn_valid,
    output wire [12:0] idx,
    output wire [15:0] xk_re, output wire [15:0] xk_im,
    output wire sod, output wire ipd, output wire eod, output wire busy,
    output wire soud, output wire opd, output wire eoud
);
    localparam [3:0] IDLE=0, INPUT=1, READ_A=2, READ_B=3, CALC_BF=4,
                     WRITE_A=5, WRITE_B=6, OUT_READ=7, OUT_VALID=8,
                     ROTATE=9, TW_CAPTURE=10;
    reg [3:0] state;
    reg [12:0] in_count, out_count;
    reg [3:0] stage;
    reg [12:0] bf_count;
    reg [12:0] addr_a, addr_b;
    wire [31:0] mem_q;
    reg signed [15:0] qa_re, qa_im;
    wire signed [15:0] qb_re=mem_q[31:16], qb_im=mem_q[15:0];
    reg signed [31:0] p1, p2, p3, p4;
    reg signed [16:0] rotated_re,rotated_im;
    reg signed [15:0] tw_re, tw_im;
    reg signed [15:0] tw_re_q, tw_im_q;
    reg [12:0] tw_phase;
    reg [10:0] tw_addr_q;
    reg tw_fold_q;
    reg [31:0] tw_pair_q;
    wire signed [15:0] cos_q=tw_fold_q ? tw_pair_q[15:0] : tw_pair_q[31:16];
    wire signed [15:0] sin_q=tw_fold_q ? tw_pair_q[31:16] : tw_pair_q[15:0];
    reg [31:0] tw_mem [0:1023];
    initial $readmemh("src/hdmi_spectrum/fft/twiddle_pair.mem",tw_mem);
    always @* begin
        case(tw_phase[12:11])
            2'b00: begin tw_re=cos_q;       tw_im=-sin_q; end
            2'b01: begin tw_re=-sin_q;      tw_im=-cos_q; end
            2'b10: begin tw_re=-cos_q;      tw_im= sin_q; end
            default:begin tw_re= sin_q;     tw_im= cos_q; end
        endcase
    end
    wire [12:0] half_size = 13'd1 << stage;
    wire [12:0] group_base = (bf_count >> stage) << (stage + 1'b1);
    wire [12:0] butterfly_j = bf_count & (half_size - 1'b1);
    wire [12:0] a_addr = group_base + butterfly_j;
    wire [12:0] b_addr = a_addr + half_size;
    wire [12:0] calc_phase = butterfly_j << (12-stage);
    wire [11:0] calc_tw_full = calc_phase[10] ? (12'd2048-{1'b0,calc_phase[10:0]}) : {1'b0,calc_phase[10:0]};
    wire [10:0] calc_tw_addr = calc_tw_full[10:0];
    wire [12:0] in_bitrev={in_count[0],in_count[1],in_count[2],in_count[3],in_count[4],in_count[5],in_count[6],in_count[7],in_count[8],in_count[9],in_count[10],in_count[11],in_count[12]};
    wire signed [32:0] rot_re={p1[31],p1}-{p2[31],p2};
    // Four parallel products avoid the 17-bit pre-adders of Gauss's
    // three-multiply form. DSP capacity is available; retain the same
    // butterfly schedule and full-precision complex result at 75 MHz.
    wire signed [32:0] rot_im={p3[31],p3}+{p4[31],p4};
    wire signed [16:0] rot_re_q=(tw_phase==0) ? {qb_re[15],qb_re} : rot_re[31:15];
    wire signed [16:0] rot_im_q=(tw_phase==0) ? {qb_im[15],qb_im} : rot_im[31:15];
    wire signed [17:0] sum_re=$signed(qa_re)+rotated_re;
    wire signed [17:0] sum_im=$signed(qa_im)+rotated_im;
    wire signed [17:0] dif_re=$signed(qa_re)-rotated_re;
    wire signed [17:0] dif_im=$signed(qa_im)-rotated_im;
    wire [31:0] result_a={sum_re[16:1],sum_im[16:1]};
    wire [31:0] result_b={dif_re[16:1],dif_im[16:1]};
    assign busy=(state!=IDLE);
    assign ipd=(state==INPUT) && (!INPUT_STALLABLE || xn_valid);
    assign sod=ipd && (in_count==0);
    assign eod=ipd && (in_count==8191);
    assign opd=(state==OUT_VALID);
    assign soud=(state==OUT_VALID && out_count==0);
    assign eoud=(state==OUT_VALID && out_count==8191);
    assign idx=out_count;
    assign xk_re=mem_q[31:16];
    assign xk_im=mem_q[15:0];
    // One write port and one synchronous read port serve every state.
    wire mem_we=(state==INPUT && ipd) || (state==WRITE_A) || (state==WRITE_B);
    wire [12:0] mem_waddr=(state==INPUT) ? in_bitrev :
                           (state==WRITE_A) ? addr_a : addr_b;
    wire [31:0] mem_wdata=(state==INPUT) ? {xn_re,xn_im} :
                           (state==WRITE_A) ? result_a : result_b;
    wire mem_re=(state==READ_A) || (state==READ_B) || (state==OUT_READ);
    wire [12:0] mem_raddr=(state==READ_A) ? a_addr :
                           (state==READ_B) ? addr_b : out_count;
    // Explicit physical banks prevent synthesis from cloning a behavioral
    // RAM for the three state-dependent read addresses. Each bank stores
    // 8192 x 2 bits; all 16 banks share one muxed synchronous read port.
    genvar bank;
    generate for(bank=0;bank<16;bank=bank+1) begin: g_memory
        wire [31:0] bank_q;
        SDPB #(.BIT_WIDTH_0(2),.BIT_WIDTH_1(2),.READ_MODE(1'b0),
            .RESET_MODE("SYNC"),.BLK_SEL_0(3'b000),.BLK_SEL_1(3'b000)) u_ram(
            .CLKA(clk),.CEA(mem_we),.CLKB(clk),.CEB(mem_re),.OCE(1'b0),
            .RESET(1'b0),.ADA({mem_waddr,1'b0}),.ADB({mem_raddr,1'b0}),
            .DI({30'd0,mem_wdata[bank*2+:2]}),.DO(bank_q),
            .BLKSELA(3'b000),.BLKSELB(3'b000));
        assign mem_q[bank*2+:2]=bank_q[1:0];
    end endgenerate
    always @(posedge clk) begin
        if (rst) begin
            state<=IDLE; in_count<=0; out_count<=0; stage<=0; bf_count<=0;
            addr_a<=0; addr_b<=0; tw_phase<=0; tw_addr_q<=0; tw_fold_q<=0; tw_pair_q<=0;
            qa_re<=0; qa_im<=0; p1<=0; p2<=0; p3<=0; p4<=0;rotated_re<=0;rotated_im<=0;
            tw_re_q<=0; tw_im_q<=0;
        end else begin
            case(state)
                IDLE: if(start) begin state<=INPUT; in_count<=0; end
                INPUT: if(ipd) begin
                    if(in_count==8191) begin stage<=0; bf_count<=0; state<=READ_A; end
                    else in_count<=in_count+1'b1;
                end
                READ_A: begin
                    addr_a<=a_addr; addr_b<=b_addr; tw_phase<=calc_phase;
                    tw_addr_q<=calc_tw_addr; tw_fold_q<=calc_phase[10];
                    state<=READ_B;
                end
                READ_B: begin
                    qa_re<=mem_q[31:16]; qa_im<=mem_q[15:0];
                    // Use the address registered in READ_A. The ROM output is
                    // captured in its block-RAM output register here.
                    // pi/4 is the sole extra endpoint; storing it as a
                    // constant avoids rounding 1025 ROM entries up to 2048.
                    tw_pair_q<=(tw_addr_q==1024) ? 32'h5a825a82 : tw_mem[tw_addr_q[9:0]];
                    state<=TW_CAPTURE;
                end
                TW_CAPTURE: begin
                    // Register the quadrant-selected coefficient separately
                    // from the BRAM output. Without this boundary, Gowin can
                    // absorb the ROM output register and leave its DO path
                    // feeding the multiplier/DSP cascade in the same cycle.
                    // This one-cycle stage isolates ROM/phase decode from the
                    // complex multiply while preserving one result per pair.
                    tw_re_q<=tw_re;
                    tw_im_q<=tw_im;
                    state<=CALC_BF;
                end
                CALC_BF: begin
                    p1<=qb_re*tw_re_q;
                    p2<=qb_im*tw_im_q;
                    p3<=qb_re*tw_im_q;
                    p4<=qb_im*tw_re_q;
                    state<=ROTATE;
                end
                ROTATE: begin rotated_re<=rot_re_q;rotated_im<=rot_im_q;state<=WRITE_A;end
                WRITE_A: state<=WRITE_B;
                WRITE_B: begin
                    if(bf_count==4095) begin
                        if(stage==12) begin out_count<=0; state<=OUT_READ; end
                        else begin stage<=stage+1'b1; bf_count<=0; state<=READ_A; end
                    end else begin bf_count<=bf_count+1'b1; state<=READ_A; end
                end
                OUT_READ: begin state<=OUT_VALID; end
                OUT_VALID: begin
                    if(out_count==8191) state<=IDLE;
                    else begin out_count<=out_count+1'b1; state<=OUT_READ; end
                end
                default: state<=IDLE;
            endcase
        end
    end
endmodule
