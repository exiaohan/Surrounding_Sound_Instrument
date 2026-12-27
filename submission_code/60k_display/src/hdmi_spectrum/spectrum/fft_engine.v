`timescale 1ns/1ns
// Stereo8192-point analyzer: alternating L/R, HOP128, unsigned Q0.16 Hann.
// Sample/FFT/post processing uses clk; height-table reads use clk_pix.
// 2026-10-04: the low 48 columns (C0..B3) are now filled by interpolating the
// log spectrum at each column's exact note frequency instead of giving a whole
// bin to one column and copying it into the starved neighbours (sticky bass).
// See the LCFG block below; sim/gen_lerp_cfg.py regenerates/checks the table.
module fft_engine #(
 parameter integer USE_DDR_SAMPLE_STORE=0,
 parameter integer USE_REGISTER_TABLES=1
)(
 input wire clk,clk_pix,reset,pixel_reset,
 input wire [15:0] samp_l,samp_r,input wire samp_we,input wire samp_gap,
 output reg [11:0] hann_addr,input wire [15:0] hann_data,
 output reg [11:0] bnote_addr,input wire [6:0] bnote_data,
 output wire [5:0] l2_addr,input wire [5:0] l2_data,
 output reg fft_start,output wire [15:0] fft_xn_re,fft_xn_im,
 input wire [12:0] fft_idx,input wire [15:0] fft_xk_re,fft_xk_im,
 input wire fft_ipd,fft_opd,fft_busy,fft_eoud,
 input wire [6:0] dsp_addr,output reg [7:0] dsp_h_l,dsp_h_r, // display heights, pre-scaled
 // Diagnostics (MMIO 0x30 bit1): sticky 'the FFT IP watchdog fired'.
 // It is only cleared by FPGA configuration/reset, because a timeout is
 // a fatal (if self-recovering) event worth remembering.
 output reg wdog_hit,
 // Optional variable-latency external stereo ring. A stallable FFT input
 // is required when enabled; the default on-chip path keeps old behavior.
 output wire sample_write_valid,
 output wire [12:0] sample_write_index,
 output wire [15:0] sample_write_l,sample_write_r,
 input wire sample_store_fault,
 output wire sample_read_valid,
 input wire sample_read_ready,
 output wire [12:0] sample_read_index,
 input wire sample_read_rsp_valid,
 input wire [31:0] sample_read_rsp_data,
 output wire fft_input_valid
);
 // HOP = FFT frame period in audio samples. 512 -> 128 on 2026-10-03 after
 // measuring the shipped FFT_8192 IP in simulation (sim/tb_fft_latency.v):
 // start->eoud = 69,659 DSP clocks = 0.93 ms, input consumed at 1 sample/clk,
 // so a frame costs ~0.93 ms of the 2.9 ms that 128 samples span (3.1x
 // margin). Each channel is now re-analysed every 5.8 ms instead of every
 // 23.2 ms. frame_pend is sticky, so if a transform ever overran the hop the
 // engine coalesces frames instead of corrupting data: HOP is a floor only.
 // Sample RAM depth: exactly one window (was two windows of dead margin,
 // 21 extra BSRAM; halved 2026-10-03). frame_base = wptr+1 (mod 2^13) so the
 // burst reads the 8192 live samples in order and ENDS on the address the
 // frame-start sample was just written to. Every read therefore happens
 // strictly AFTER the write of that address (reads run 1/clock, writes land
 // one sample per 960 clocks), so no read/write ever collide in the same
 // cycle: the window is the same on hardware regardless of the BSRAM's
 // read-during-write mode. Reading from wptr instead would make the first
 // read share a cycle with the frame-start write in 1 frame per 960.
 localparam integer N=8192,HOP=128,DEPTH=8192;
 // Column height window: FLOOR controls the relative peak-normalisation range;
 // the absolute lmin keeps the vendor FFT's amplitude-dependent truncation floor
 // from rising into visible bars. A full engine + table + Gowin FFT_8192 model
 // characterization found nonzero-input idle-bin levels from 240 through 545.
 // With 512, the upper 33 counts drew 1..14 px of grass on a 440/659 Hz test
 // stream. Use 546, the first integer above that measured model ceiling. This
 // global floor preserves low-note columns whenever their energy clears the same
 // baseline; it is a model limit, not physical-board calibration. The activity
 // gate below handles actual input silence and clears heights within ~46 ms.
 localparam [10:0] FLOOR=11'd1024;

 localparam [10:0] SILENCE_FLOOR=11'd546;
 // 440 px full scale = FLOOR * 55 / 2^HSCALE, HSCALE=log2(FLOOR/8)=7.
 localparam integer HSCALE=7;
 // Peak-normalisation decay: preserve the 1 LSB per frame rate of the old
 // 512-hop build (86 LSB/s) now that frames arrive 4x faster, otherwise the
 // level window follows decaying notes 4x quicker and the display pumps.
 localparam integer PEAK_DEC_DIV=4;
 // Low-band interpolation (2026-10-04 sticky-bass fix).  One FFT bin spans
 // fs/8192 = 5.383 Hz, i.e. 2.7 semitone columns at C0 and 1.0 at B3, so below
 // ~250 Hz the plain bin-to-nearest-column mapping left 16 columns with no bin
 // at all; the old hold fill copied the previous column value into them, so
 // runs of 2..5 adjacent bars carried the same number and moved in lockstep.
 // Columns 0..47 are instead the log-domain spectrum linearly interpolated at
 // the column's exact note frequency:
 //     value = binsnap[k] + (binsnap[k+1]-binsnap[k]) * w / 256
 // with {k,w} = LCFG[c] (w = 0 at the lower bin).  Bins 0..63 arrive first in
 // the output stream, so they are snapshotted on the fly; a 4-clock-per-column
 // serial pass between the FFT drain and POST writes the 48 low columns of
 // ftbl before POST reads them.  Columns 48..119 each own >= 3 disjoint bins
 // and keep the plain per-column max, so nothing else changes.
 // Regenerate / verify LCFG with:  python sim/gen_lerp_cfg.py
 localparam integer SNAP_BINS=64;      // bins 0..63 (<= 344 Hz) snapshotted
 localparam integer LERP_COLS=48;      // columns 0..47 = C0..B3 interpolated
 reg [14:0] lcfg[0:LERP_COLS-1];
 initial begin
  lcfg[0]=15'h30A;   //   16.35 Hz = bin  3 +  10/256
 lcfg[ 1]=15'h338;  //   17.32 Hz = bin  3 +  56/256
 lcfg[ 2]=15'h369;  //   18.35 Hz = bin  3 + 105/256
 lcfg[ 3]=15'h39D;  //   19.45 Hz = bin  3 + 157/256
 lcfg[ 4]=15'h3D4;  //   20.60 Hz = bin  3 + 212/256
 lcfg[ 5]=15'h40E;  //   21.83 Hz = bin  4 +  14/256
 lcfg[ 6]=15'h44C;  //   23.12 Hz = bin  4 +  76/256
 lcfg[ 7]=15'h48D;  //   24.50 Hz = bin  4 + 141/256
 lcfg[ 8]=15'h4D2;  //   25.96 Hz = bin  4 + 210/256
 lcfg[ 9]=15'h51C;  //   27.50 Hz = bin  5 +  28/256
 lcfg[10]=15'h56A;  //   29.14 Hz = bin  5 + 106/256
 lcfg[11]=15'h5BC;  //   30.87 Hz = bin  5 + 188/256
 lcfg[12]=15'h613;  //   32.70 Hz = bin  6 +  19/256
 lcfg[13]=15'h670;  //   34.65 Hz = bin  6 + 112/256
 lcfg[14]=15'h6D2;  //   36.71 Hz = bin  6 + 210/256
 lcfg[15]=15'h739;  //   38.89 Hz = bin  7 +  57/256
 lcfg[16]=15'h7A7;  //   41.20 Hz = bin  7 + 167/256
 lcfg[17]=15'h81C;  //   43.65 Hz = bin  8 +  28/256
 lcfg[18]=15'h897;  //   46.25 Hz = bin  8 + 151/256
 lcfg[19]=15'h91A;  //   49.00 Hz = bin  9 +  26/256
 lcfg[20]=15'h9A5;  //   51.91 Hz = bin  9 + 165/256
 lcfg[21]=15'hA38;  //   55.00 Hz = bin 10 +  56/256
 lcfg[22]=15'hAD3;  //   58.27 Hz = bin 10 + 211/256
 lcfg[23]=15'hB78;  //   61.74 Hz = bin 11 + 120/256
 lcfg[24]=15'hC26;  //   65.41 Hz = bin 12 +  38/256
 lcfg[25]=15'hCDF;  //   69.30 Hz = bin 12 + 223/256
 lcfg[26]=15'hDA3;  //   73.42 Hz = bin 13 + 163/256
 lcfg[27]=15'hE73;  //   77.78 Hz = bin 14 + 115/256
 lcfg[28]=15'hF4F;  //   82.41 Hz = bin 15 +  79/256
 lcfg[29]=15'h1038;  //   87.31 Hz = bin 16 +  56/256
 lcfg[30]=15'h112F;  //   92.50 Hz = bin 17 +  47/256
 lcfg[31]=15'h1234;  //   98.00 Hz = bin 18 +  52/256
 lcfg[32]=15'h1349;  //  103.83 Hz = bin 19 +  73/256
 lcfg[33]=15'h146F;  //  110.00 Hz = bin 20 + 111/256
 lcfg[34]=15'h15A6;  //  116.54 Hz = bin 21 + 166/256
 lcfg[35]=15'h16F0;  //  123.47 Hz = bin 22 + 240/256
 lcfg[36]=15'h184D;  //  130.81 Hz = bin 24 +  77/256
 lcfg[37]=15'h19BF;  //  138.59 Hz = bin 25 + 191/256
 lcfg[38]=15'h1B47;  //  146.83 Hz = bin 27 +  71/256
 lcfg[39]=15'h1CE6;  //  155.56 Hz = bin 28 + 230/256
 lcfg[40]=15'h1E9E;  //  164.81 Hz = bin 30 + 158/256
 lcfg[41]=15'h2070;  //  174.61 Hz = bin 32 + 112/256
 lcfg[42]=15'h225D;  //  185.00 Hz = bin 34 +  93/256
 lcfg[43]=15'h2469;  //  196.00 Hz = bin 36 + 105/256
 lcfg[44]=15'h2693;  //  207.65 Hz = bin 38 + 147/256
 lcfg[45]=15'h28DE;  //  220.00 Hz = bin 40 + 222/256
 lcfg[46]=15'h2B4C;  //  233.08 Hz = bin 43 +  76/256
 lcfg[47]=15'h2DDF;  //  246.94 Hz = bin 45 + 223/256
 end
 localparam [2:0] S_IDLE=0,S_PRIME=1,S_RUN=2,S_DRAIN=3,S_LERP=4,S_POST=5;
 reg [15:0] ram_l[0:DEPTH-1],ram_r[0:DEPTH-1];
 reg [12:0] wptr,raddr,frame_base;
 wire [15:0] rdat_l,rdat_r;
 wire store_bad=(USE_DDR_SAMPLE_STORE!=0) && sample_store_fault;
 assign sample_write_valid=(USE_DDR_SAMPLE_STORE!=0) && samp_we && !reset && !store_bad;
 assign sample_write_index=wptr;
 assign sample_write_l=samp_l; assign sample_write_r=samp_r;
 generate if(USE_DDR_SAMPLE_STORE==0) begin:g_sample_bram
  reg [15:0] rd_l,rd_r;
  always @(posedge clk)begin
   if(samp_we && !reset)begin ram_l[wptr]<=samp_l;ram_r[wptr]<=samp_r;end
   rd_l<=ram_l[raddr];rd_r<=ram_r[raddr];
  end
  assign rdat_l=rd_l;assign rdat_r=rd_r;
 end else begin:g_sample_ddr
  assign rdat_l=sample_read_rsp_data[15:0];
  assign rdat_r=sample_read_rsp_data[31:16];
 end endgenerate
 reg [9:0] hop_cnt;
 reg [14:0] fill_cnt;
 reg hop_pulse,fill_done;
 always @(posedge clk)begin
  if(reset || store_bad)begin wptr<=0;hop_cnt<=0;hop_pulse<=0;fill_cnt<=0;fill_done<=0;end
  else begin
   hop_pulse<=0;
   if(samp_we)begin
    wptr<=wptr+13'd1;
    if(hop_cnt==HOP-1)begin hop_cnt<=0;hop_pulse<=1;end
    else hop_cnt<=hop_cnt+10'd1;
    // samp_gap tags the first real sample after a transport discontinuity.
    // Treat it as the first sample of a new continuous run; no FFT window is
    // eligible until a complete N-sample run has replaced the old ring.
    if(samp_gap)begin fill_cnt<=15'd1;fill_done<=0;end
    else if(!fill_done)begin
     if(fill_cnt==N-1)fill_done<=1;else fill_cnt<=fill_cnt+15'd1;
    end
   end
  end
 end
 // Input-activity gate (2026-10-05): the display must clear when the input
 // goes quiet even though the FFT window still holds the last 186 ms and the
 // vendor IP keeps its truncation floor lit for any non-zero input.  in_pk is
 // the largest |sample| of the last hop; >= 64 LSB (-54 dBFS) marks the input
 // live.  act_cnt releases 16 per hop, i.e. the display blanks ~46 ms after
 // the input stops; the override is applied at the height-table write below
 // and the peak trackers are cleared while the gate is shut.
 //  The comparator/update live in the main sequential block below: a second
 //  always block driving in_pk/act_cnt made GowinSynthesis abort with
 //  "EX2000: net in_pk[15] is constantly driven from multiple places"
 //  (ModelSim had accepted it silently), so keep all writes here and in the
 //  main block only.
 reg [15:0] in_pk;
 reg [7:0]  act_cnt;
 wire [15:0] ain_l = samp_l[15] ? (16'd0 - samp_l) : samp_l;
 wire [15:0] ain_r = samp_r[15] ? (16'd0 - samp_r) : samp_r;
 wire [15:0] ain   = (ain_l > ain_r) ? ain_l : ain_r;
 // Register mapping saves five BSRAMs. When the selected video encoder
 // leaves RAM headroom, block mapping removes large read muxes and fabric
 // registers without changing the one-cycle memory ports.
 localparam TABLE_RAM_STYLE=USE_REGISTER_TABLES ? "registers" : "block_ram";
 (* syn_ramstyle = TABLE_RAM_STYLE *) reg [10:0] ftbl[0:119];
 reg [10:0] ftbl_rd,ft_wdata;
 reg [6:0] ft_waddr,dt_waddr;
 reg [9:0] dt_wdata;
 (* syn_ramstyle = TABLE_RAM_STYLE *) reg [9:0] dtbl_l[0:119],dtbl_r[0:119];
 reg [9:0] dt_rd_l,dt_rd_r;
 //  Display height tables: the same 120 columns per channel, but holding
 //  the FINAL 8-bit bar height (49*h>>7) the renderer used to compute in
 //  its own output stage.  Written with the same dt_we as dtbl, so they
 //  always describe the same frame; dt_rd/dtbl keep the raw 10-bit value
 //  the POST decay and the peak tracker work in.  Two plain 120x8 arrays
 //  read exactly like dtbl used to be (build 16 first tried one banked
 //  248x8 array, but gwsynthesis mapped that to a 1294-LUT read mux
 //  instead of a BSRAM; the per-bank arrays land in SDPB again).
 (* syn_ramstyle = TABLE_RAM_STYLE *) reg [7:0] stbl_l[0:119],stbl_r[0:119];
 reg [10:0] binsnap[0:SNAP_BINS-1];
 reg [77:0] bpi_p;                 // fft_idx[12:0] delayed 6 stages: [77:65]
 reg [6:0]  lp_col;                // serial interpolator column counter
 reg [1:0]  lp_ph;                 // 4-phase micro sequencer
 reg [14:0] lp_cfg;                // {k,w} of the current column
 reg [10:0] lp_b0,lp_b1;           // binsnap[k], binsnap[k+1]
 reg [19:0] lp_p0,lp_p1;           // b0*(256-w), b1*w
 reg ft_we,dt_we,height_clear;
 reg [6:0] height_clear_addr;
 integer init_i;
 initial for(init_i=0;init_i<120;init_i=init_i+1)begin
  ftbl[init_i]=0;dtbl_l[init_i]=0;dtbl_r[init_i]=0;
 end
 initial for(init_i=0;init_i<120;init_i=init_i+1)begin stbl_l[init_i]=0;stbl_r[init_i]=0;end
 reg [2:0] state;
 reg frame_pend,ch_sel,ch,clr_run,flush_done,str_started;
 reg gap_frame_bad;
 reg [6:0] clr_cnt,cur_note;
 reg [10:0] cur_max,peak_acc,peak_l,peak_r;
 reg [1:0] pk_div_l,pk_div_r;   // peak-decay time-constant dividers
 reg [7:0] pc,pc_d,pcd_r;
 reg [19:0] wdog;
 reg [9:0] h10_r,dtr_r,post_dtr;
 reg [10:0] frame_lmin,post_diff;
 reg [7:0] post_pcd;
 reg pv_r,post_valid;
 wire post_rd=(state==S_POST) && (pc<120);
 wire [9:0] dt_rd=ch?dt_rd_r:dt_rd_l;
 wire [10:0] peak_ch=ch?peak_r:peak_l;
 // Snapshot the old peak before POST so its update cannot affect trailing
 // columns. Separate diff from slope/clip and carry all column metadata.
 wire [10:0] lmin_raw=(peak_ch>=FLOOR)?(peak_ch-FLOOR):11'd0;
 wire [10:0] lmin=(lmin_raw>SILENCE_FLOOR)?lmin_raw:SILENCE_FLOOR;
 // Every column now carries its own measurement: the low 48 come from the
 // interpolator, the rest own >= 3 bins each.  The old hold-last-non-zero
 // staircase fill (and its 2..5 column plateaus) is gone.
 wire [10:0] diff=(ftbl_rd>frame_lmin)?ftbl_rd-frame_lmin:11'd0;
 wire [21:0] h10f=(post_diff*12'd55)>>HSCALE;
 wire [9:0] h10=(h10f>22'd440)?10'd440:h10f[9:0];
 wire [9:0] dec0=(dtr_r-h10_r)>>3;
 wire [9:0] dec=(dec0==0)?10'd1:dec0;
 wire [9:0] nxt=(h10_r>=dtr_r)?h10_r:dtr_r-dec;

 // Quarter-table plus complementary middle quadrants reconstructs a true
 // Hann: 0,1/2,~1,1/2 at indices0,2048,4096,6144. Never Q1.15.
 function [11:0] win_index;
  input [12:0] w;
  begin
   case(w[12:11])
    2'b00:win_index={1'b0,w[10:0]};
    2'b01:win_index=13'd4096-{1'b0,w};
    2'b10:win_index=w-13'd4096;
    default:win_index=14'd8192-{1'b0,w};
   endcase
  end
 endfunction
 reg [13:0] prefetch_cnt,rd_cnt;
 reg [2:0] in_pipe;
 reg external_pending,external_prod_valid;
 reg hann_complement_issue,hann_complement_rd;
 reg signed [31:0] prod;
 wire [15:0] rd_ch=ch?rdat_r:rdat_l;
 // 1-x as one's complement + carry: 0xFFFF for x=0/1, else 0x10000-x.  The old
 // 17-bit subtract plus the ">= 65535" clamp was 7 LUT levels from the hann ROM
 // DO into the multiplier input register (u_tab_dsp/hann_tab DO ->
 // u_eng/n1050_s, -1.000 ns).  ~x + (x != 0) is the same value with one carry
 // chain and one 16-input OR.
 wire [15:0] hann_comp=~hann_data+{15'b0,(hann_data!=16'd0)};
 wire [15:0] hann_coeff=hann_complement_rd?hann_comp:hann_data;
 wire signed [31:0] rounded_input=(prod+32'sd32768)>>>16;
 // ipd marks the edge consuming xn. Advancing synchronous RAM only on
 // ipd repeats initial data and omits final samples. Prefetch into an8-word
 // elastic queue; the first input is ready before starting the IP.
 reg [15:0] input_fifo[0:7];
 reg [2:0] input_wptr,input_rptr;
 reg [3:0] input_count;
 wire [3:0] reserved=(USE_DDR_SAMPLE_STORE!=0) ?
     input_count+external_pending+external_prod_valid :
     input_count+in_pipe[0]+in_pipe[1]+in_pipe[2];
 wire issue_allow=((state==S_PRIME)||(state==S_RUN)) && (prefetch_cnt<N) && (reserved<8);
 assign sample_read_valid=(USE_DDR_SAMPLE_STORE!=0) && issue_allow && !external_pending && !store_bad && !reset;
 assign sample_read_index=frame_base+prefetch_cnt[12:0];
 wire issue=issue_allow && ((USE_DDR_SAMPLE_STORE==0) || (!external_pending && sample_read_ready));
 wire external_return=(USE_DDR_SAMPLE_STORE!=0) && external_pending && sample_read_rsp_valid;
 wire fifo_push=(USE_DDR_SAMPLE_STORE!=0) ? external_prod_valid : in_pipe[2];
 wire fifo_pop=(state==S_RUN) && fft_ipd;
 assign fft_xn_re=(input_count!=0)?input_fifo[input_rptr]:16'd0;
 assign fft_xn_im=16'd0;
 assign fft_input_valid=(input_count!=0);
 // Registered bin address + synchronous ROM takes twoedges. Delay note,
 // exponent and zero metadata together with their matching power sample.
 reg [5:0] vpipe,mir_p;
 reg [31:0] sq_re,sq_im,pw,pw_d,pw_s;
 reg [4:0] msb_r,msb3,msb4,msbc;
 reg zero2,zero3,zero4;
 reg [5:0] m6_r;
 reg [10:0] lev_r;
 reg [6:0] note2,note3,note4,note5;
 integer ii;
 always @(*)begin
  msbc=0;for(ii=0;ii<32;ii=ii+1)if(pw[ii])msbc=ii[4:0];
 end
 assign l2_addr=m6_r;
 always @(posedge clk)begin
  if(reset || store_bad)begin
   state<=S_IDLE;frame_pend<=0;ch_sel<=0;ch<=0;gap_frame_bad<=0;
   raddr<=0;frame_base<=0;prefetch_cnt<=0;rd_cnt<=0;
   in_pipe<=0;hann_complement_issue<=0;hann_complement_rd<=0;prod<=0;
   external_pending<=0;external_prod_valid<=0;
   input_wptr<=0;input_rptr<=0;input_count<=0;
   hann_addr<=0;bnote_addr<=0;fft_start<=0;
   clr_cnt<=0;clr_run<=0;flush_done<=0;cur_note<=0;cur_max<=0;str_started<=0;
   pc<=0;pc_d<=0;wdog<=0;wdog_hit<=0;peak_acc<=0;peak_l<=0;peak_r<=0;
   in_pk<=0;act_cnt<=0;
   pk_div_l<=0;pk_div_r<=0;
   vpipe<=0;mir_p<=0;sq_re<=0;sq_im<=0;pw<=0;pw_d<=0;pw_s<=0;
   msb_r<=0;msb3<=0;msb4<=0;zero2<=1;zero3<=1;zero4<=1;
   m6_r<=0;lev_r<=0;note2<=127;note3<=127;note4<=127;note5<=127;
   ft_we<=0;dt_we<=0;ft_waddr<=0;ft_wdata<=0;dt_waddr<=0;dt_wdata<=0;
   h10_r<=0;dtr_r<=0;pcd_r<=0;pv_r<=0;
    frame_lmin<=0;post_diff<=0;post_dtr<=0;post_pcd<=0;post_valid<=0;
    bpi_p<=0;lp_col<=0;lp_ph<=0;lp_cfg<=0;lp_b0<=0;lp_b1<=0;lp_p0<=0;lp_p1<=0;
   height_clear<=1;height_clear_addr<=0;
  end else begin
   fft_start<=0;ft_we<=0;dt_we<=0;pv_r<=0;post_valid<=0;
   if(height_clear)begin
    if(height_clear_addr==119)height_clear<=0;
    else height_clear_addr<=height_clear_addr+7'd1;
   end
   if(hop_pulse)frame_pend<=1;
   // The input RAM is a live ring, and its N-word read overlaps later sample
   // writes by a few addresses. If a gap arrives before all N inputs have
   // been accepted by the FFT, invalidate this snapshot. Once rd_cnt reaches
   // N, the FFT owns a complete pre-gap snapshot and may finish/commit it.
   if(samp_we && samp_gap &&
      (((state==S_PRIME)||(state==S_RUN)) && (rd_cnt<N)))
    gap_frame_bad<=1'b1;
   //  saturating release: 255 -> 0 in 16 hops (~46 ms).  The plain
   //  "act_cnt - 16" would wrap 15 -> 255 and never close the gate.
   if(samp_we && (ain>in_pk))in_pk<=ain;
   if(hop_pulse)begin
    if(in_pk>=16'd64)act_cnt<=8'hff;
    else if(act_cnt>8'd16)act_cnt<=act_cnt-8'd16;
    else act_cnt<=8'd0;
    in_pk<=16'd0;
   end
   in_pipe<=(USE_DDR_SAMPLE_STORE==0) ? {in_pipe[1:0],issue} : 3'd0;
   external_prod_valid<=external_return;
   if(USE_DDR_SAMPLE_STORE!=0)begin
    if(issue)external_pending<=1;
    if(external_return)external_pending<=0;
   end
   hann_complement_rd<=hann_complement_issue;
   if(issue)begin
    raddr<=frame_base+prefetch_cnt[12:0];hann_addr<=win_index(prefetch_cnt[12:0]);
    hann_complement_issue<=prefetch_cnt[12]^prefetch_cnt[11];
    prefetch_cnt<=prefetch_cnt+14'd1;
   end
   if(((USE_DDR_SAMPLE_STORE==0) && in_pipe[1]) || external_return)
    prod<=$signed(rd_ch)*$signed({1'b0,hann_coeff});
   if(fifo_push)begin input_fifo[input_wptr]<=rounded_input[15:0];input_wptr<=input_wptr+3'd1;end
   if(fifo_pop)begin input_rptr<=input_rptr+3'd1;rd_cnt<=rd_cnt+14'd1;end
   case({fifo_push,fifo_pop})
    2'b10:input_count<=input_count+4'd1;
    2'b01:input_count<=input_count-4'd1;
    default:;
   endcase
   if(fft_opd && ((state==S_RUN)||(state==S_DRAIN)))begin
    bnote_addr<=fft_idx[11:0];
    sq_re<=$signed(fft_xk_re)*$signed(fft_xk_re);
    sq_im<=$signed(fft_xk_im)*$signed(fft_xk_im);
   end
   vpipe<={vpipe[4:0],fft_opd && ((state==S_RUN)||(state==S_DRAIN))};
   mir_p<={mir_p[4:0],fft_idx[12]};
   bpi_p<={bpi_p[64:0],fft_idx[12:0]};
   if(vpipe[0])pw<=sq_re+sq_im;
   if(vpipe[1])begin msb_r<=msbc;zero2<=(pw==0);pw_d<=pw;note2<=bnote_data;end
   if(vpipe[2])begin pw_s<=pw_d<<(5'd31-msb_r);msb3<=msb_r;zero3<=zero2;note3<=note2;end
   if(vpipe[3])begin m6_r<=pw_s[30:25];msb4<=msb3;zero4<=zero3;note4<=note3;end
   if(vpipe[4])begin lev_r<=zero4?11'd0:({msb4,6'b0}+{5'd0,l2_data});note5<=note4;end
   // Snapshot the low bins while they stream (the interpolator needs them
   // after the transform, when only per-column maxima are left).
   // Snapshot the raw levels of the first 64 bins (<= 344 Hz).  The delayed
   // index must be matched on fft_idx[12:6]==0: a 6-bit slice would alias bins
   // k, k+128, k+256 ... into the same entry, so the tone's own bin would be
   // overwritten by the highest aliasing bin of the frame.
   if(!gap_frame_bad && vpipe[5] && bpi_p[77:71]==7'd0)
    binsnap[bpi_p[70:65]]<=lev_r;
   if(!gap_frame_bad && vpipe[5] && !mir_p[5] && note5<120)begin
    if(!str_started)begin cur_note<=note5;cur_max<=lev_r;str_started<=1;end
    else if(note5==cur_note)begin if(lev_r>cur_max)cur_max<=lev_r;end
    else begin ft_waddr<=cur_note;ft_wdata<=cur_max;ft_we<=1;cur_note<=note5;cur_max<=lev_r;end
   end
   if(clr_run)begin
    ft_waddr<=clr_cnt;ft_wdata<=0;ft_we<=1;
    if(clr_cnt==119)clr_run<=0;else clr_cnt<=clr_cnt+7'd1;
   end
   if(state==S_LERP && !gap_frame_bad && lp_ph==2'd3)begin
    ft_waddr<=lp_col;ft_wdata<=(lp_p0+lp_p1)>>8;ft_we<=1;
   end
   if(post_rd)begin ftbl_rd<=ftbl[pc];dt_rd_l<=dtbl_l[pc];dt_rd_r<=dtbl_r[pc];end
   if(ft_we)ftbl[ft_waddr]<=ft_wdata;
   if(pv_r)begin dt_waddr<=pcd_r[6:0];dt_wdata<=(act_cnt!=8'd0)?nxt:10'd0;dt_we<=1;end
   if(post_valid)begin h10_r<=h10;dtr_r<=post_dtr;pcd_r<=post_pcd;pv_r<=1;end
   if(state==S_POST && pc!=0)begin
    if(pc_d<120)begin
      if(ftbl_rd>peak_acc)peak_acc<=ftbl_rd;
     post_diff<=diff;post_dtr<=dt_rd;post_pcd<=pc_d;post_valid<=1;
    end else if(pc_d==120)begin
     // Instant attack, time-constant-preserved decay (PEAK_DEC_DIV).
     if(ch)begin
      if(peak_acc>peak_r)begin peak_r<=peak_acc;pk_div_r<=0;end
      else if(pk_div_r==PEAK_DEC_DIV-1)begin pk_div_r<=0;if(peak_r!=0)peak_r<=peak_r-11'd1;end
      else pk_div_r<=pk_div_r+2'd1;
     end else begin
      if(peak_acc>peak_l)begin peak_l<=peak_acc;pk_div_l<=0;end
      else if(pk_div_l==PEAK_DEC_DIV-1)begin pk_div_l<=0;if(peak_l!=0)peak_l<=peak_l-11'd1;end
      else pk_div_l<=pk_div_l+2'd1;
     end
    end
   end
   case(state)
    S_IDLE:if(frame_pend && fill_done && !fft_busy && !height_clear)begin
     state<=S_PRIME;frame_pend<=0;ch<=ch_sel;ch_sel<=~ch_sel;
     // A gap-tagged sample written on this launch edge is the newest word in
     // the live ring snapshot, so this frame must also be discarded.
     gap_frame_bad<=samp_we && samp_gap;
     frame_base<=wptr+13'd1;raddr<=wptr+13'd1;
     prefetch_cnt<=0;rd_cnt<=0;in_pipe<=0;input_wptr<=0;input_rptr<=0;input_count<=0;
     external_pending<=0;external_prod_valid<=0;
     hann_addr<=0;hann_complement_issue<=0;hann_complement_rd<=0;
     clr_cnt<=0;clr_run<=1;flush_done<=0;cur_note<=0;cur_max<=0;str_started<=0;
     vpipe<=0;mir_p<=0;wdog<=0;
     if(act_cnt==8'd0)begin peak_l<=0;peak_r<=0;end
    end
    S_PRIME:if(!clr_run && input_count>=4 && !fft_busy)begin fft_start<=1;state<=S_RUN;end
    S_RUN:begin
     wdog<=wdog+20'd1;
     if(fft_eoud || wdog==20'hfffff)begin
      if(wdog==20'hfffff)wdog_hit<=1'b1; // 20'hfffff ~ 11 ms without eoud
      state<=S_DRAIN;flush_done<=0;pc<=0;pc_d<=0;peak_acc<=0;end
    end
    // Drain all FFT output stages, flush the final column, then wait for its
    // registered ft_we to commit before allowing post-process RAM reads.
     S_DRAIN:if(vpipe==0 && !ft_we)begin
      if(gap_frame_bad)begin
       // Leave displayed heights untouched. The next frame is delayed until
       // N post-gap samples have filled the window.
       state<=S_IDLE;flush_done<=0;str_started<=0;
      end else if(!flush_done)begin
       if(str_started)begin ft_waddr<=cur_note;ft_wdata<=cur_max;ft_we<=1;end
       flush_done<=1;
       end else begin state<=S_LERP;lp_col<=0;lp_ph<=0;frame_lmin<=lmin;end
     end
     // Serial low-band interpolation: LCFG read, two binsnap reads, two
     // products, then the weighted average is written by the ftbl port above
     // (4 clocks/column = 192 clocks per frame, ~0.3% of the 128-sample hop).
     S_LERP:begin
      lp_ph<=lp_ph+2'd1;
      case(lp_ph)
       2'd0:lp_cfg<=lcfg[lp_col];
       2'd1:begin lp_b0<=binsnap[lp_cfg[14:8]];
                  lp_b1<=binsnap[lp_cfg[14:8]+7'd1];end
       2'd2:begin lp_p0<=lp_b0*(9'd256-{1'b0,lp_cfg[7:0]});
                  lp_p1<=lp_b1*{1'b0,lp_cfg[7:0]};end
       default:begin
        if(lp_col==LERP_COLS-1)begin state<=S_POST;pc<=0;pc_d<=0;end
        else lp_col<=lp_col+7'd1;
        lp_ph<=2'd0;
       end
      endcase
     end
    S_POST:begin
     pc<=pc+8'd1;pc_d<=pc;
     if(pc==124)begin state<=S_IDLE;pc<=0;pc_d<=0;end
    end
    default:state<=S_IDLE;
   endcase
  end
 end
 //  49*h>>7 exactly as the renderer used to compute it (3h>>3 + h>>7),
 //  rewritten as 3*(h>>3) + ((3*h[2:0])>>3) + h[9:7]: bit-exact, but two
 //  small adders in the 75 MHz domain instead of an 11-bit carry chain in
 //  the 150 MHz pixel path.  (3*r)>>3 for r=0..7 is (r>=3)+(r>=6).
 wire [7:0] stbl_wd = hscale(dt_wdata);
 function [7:0] hscale;
  input [9:0] h;
  reg [6:0] q;reg [1:0] sr;
  begin
   q  = h[9:3];
   sr = {1'b0,(h[2:0]>=3'd3)}+{1'b0,(h[2:0]>=3'd6)};
   hscale = {1'b0,q}+{q,1'b0}+{5'b0,sr}+{5'b0,h[9:7]};
  end
 endfunction
 // Reset uses the same DSP write ports over 120 cycles, no cross-domain reset.
 always @(posedge clk)begin
  if(height_clear)begin
   dtbl_l[height_clear_addr]<=0;dtbl_r[height_clear_addr]<=0;
   stbl_l[height_clear_addr]<=8'd0;stbl_r[height_clear_addr]<=8'd0;
  end else if(dt_we)begin
   if(ch)begin dtbl_r[dt_waddr]<=dt_wdata;stbl_r[dt_waddr]<=stbl_wd;end
   else begin dtbl_l[dt_waddr]<=dt_wdata;stbl_l[dt_waddr]<=stbl_wd;end
  end
 end
 //  One cycle behind the renderer's isr2 mux, as if the mux sat between the
 //  table output registers and hcl_r: the renderer only adds a 1-LUT select.
 always @(posedge clk_pix)begin
  if(pixel_reset)begin dsp_h_l<=8'd0;dsp_h_r<=8'd0;end
  else if(dsp_addr<120)begin dsp_h_l<=stbl_l[dsp_addr];dsp_h_r<=stbl_r[dsp_addr];end
  else begin dsp_h_l<=8'd0;dsp_h_r<=8'd0;end
 end
endmodule
