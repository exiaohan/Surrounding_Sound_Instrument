// ---------------------------------------------------------------------------
// dx7_op_kernel.v - DX7 YM21280 operator kernel ("mkiSin" pipeline).
//
// Bit-exact hardware port of the golden model (Dexed EngineMkI::mkiSin):
//
//   expVal = sinLog(phase[23:12]) + env            (log-domain add)
//   sign   = expVal[15]                            (from quadrant fold)
//   mant   = 4096 + sinExp[(expVal[9:0]) ^ 10'h3FF]
//   mant >>= expVal[14:10]                         (barrel shift, exp integer)
//   out    = sign ? (~mant << 13) : (mant << 13)
//
// Logarithmic-domain math only: no multipliers, just LUTs, adds, shifts.
//
// Pipeline: 4-cycle latency, 1 result/clock throughput.
//   S1: quadrant fold + sin_log ROM address (sign delayed 1 extra cycle
//       so it stays aligned with the ROM data path)
//   S2: log add, exp ROM address / shift amount
//   S3: mantissa, barrel shift, sign apply
//
// Verilog-2001.
// ---------------------------------------------------------------------------
module dx7_op_kernel #(
    parameter SIN_LOG_FILE = "sin_log.mem",
    parameter SIN_EXP_FILE = "sin_exp.mem"
) (
    input  wire        clk,
    input  wire [23:0] phase,   // 24-bit phase (full cycle = 2^24)
    input  wire [13:0] env,     // log attenuation: 0 = max, 16383 = silence
    output reg  [31:0] out      // signed sample, two's complement
);

    // ---- Stage 1: quadrant fold, present sin_log ROM address ----------------
    // phase[23]   -> sign (quadrants 2,3)
    // phase[22]   -> reverse read (quadrants 1,3)
    // phase[21:12]-> 10-bit table index
    // NOTE: the ROM data path has one extra cycle of latency (registered ROM
    // read), so sign and env are delayed by one cycle to re-align at stage 2.
    reg        s1_sign, s1_sign_d;
    reg [13:0] s1_env,  s1_env_d;
    reg [9:0]  s1_index;

    always @(posedge clk) begin
        s1_sign   <= phase[23];
        s1_sign_d <= s1_sign;
        s1_index  <= phase[22] ? (phase[21:12] ^ 10'h3FF) : phase[21:12];
        s1_env    <= env;
        s1_env_d  <= s1_env;
    end

    // sin_log ROM: 1024 x 14, registered output -> valid at stage 2
    wire [13:0] s2_log;
    dx7_rom_sync #(
        .WIDTH     (14),
        .ADDR_BITS (10),
        .INIT_FILE (SIN_LOG_FILE)
    ) u_sin_log_rom (
        .clk  (clk),
        .addr (s1_index),
        .data (s2_log)
    );

    // ---- Stage 2: log-domain add, present exp ROM address -------------------
    // expVal = sinLog + env (14+14 bits, max 26983 -> 15 bits, no sign spill)
    reg        s2_sign;
    reg [4:0]  s2_shift;    // expVal[14:10]
    reg [9:0]  s2_eaddr;    // (expVal[9:0]) ^ 10'h3FF

    wire [14:0] exp_val = {1'b0, s2_log} + {1'b0, s1_env_d};

    always @(posedge clk) begin
        s2_sign  <= s1_sign_d;
        s2_shift <= exp_val[14:10];
        s2_eaddr <= exp_val[9:0] ^ 10'h3FF;
    end

    // sin_exp ROM: 1024 x 12, registered output -> valid at stage 3
    wire [11:0] s3_exp;
    dx7_rom_sync #(
        .WIDTH     (12),
        .ADDR_BITS (10),
        .INIT_FILE (SIN_EXP_FILE)
    ) u_sin_exp_rom (
        .clk  (clk),
        .addr (s2_eaddr),
        .data (s3_exp)
    );

    // ---- Stage 3: mantissa, barrel shift, sign apply ------------------------
    reg        s3_sign;
    reg [4:0]  s3_shift;

    always @(posedge clk) begin
        s3_sign  <= s2_sign;
        s3_shift <= s2_shift;
    end

    wire [12:0] mant    = {1'b0, s3_exp} + 13'd4096;       // 4096..8186
    wire [12:0] shifted = mant >> s3_shift;
    wire [31:0] wide    = {19'b0, shifted};

    // golden model: negative output = (-result-1) << 13 = (~result) << 13,
    // i.e. invert BEFORE the shift (low 13 bits become 0, not 1).
    always @(posedge clk) begin
        out <= s3_sign ? ((~wide) << 13) : (wide << 13);
    end

endmodule
