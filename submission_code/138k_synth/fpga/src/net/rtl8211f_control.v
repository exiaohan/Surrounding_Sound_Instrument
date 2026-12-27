// RTL8211F reset, 100BASE-TX-only full-duplex negotiation and PHYSR polling.
// MIIM signals are native Gowin TSE MIIM-master request/data pins; this module
// does not implement an MDIO/MDC bit-bang engine.
module rtl8211f_control #(
    parameter integer CLK_HZ = 50000000,
    parameter integer RESET_HOLD_CYCLES = CLK_HZ / 100, // 10 ms
    parameter integer SETTLE_CYCLES = CLK_HZ / 20,      // 50 ms
    parameter integer MIIM_TIMEOUT_CYCLES = CLK_HZ / 5, // 200 ms
    parameter integer POLL_INTERVAL_CYCLES = CLK_HZ / 100 // 10 ms
) (
    input wire sys_clk50,
    input wire arst_n,
    output reg phy_rst_n,
    output wire [4:0] miim_phyad,
    output reg [4:0] miim_regad,
    output reg [15:0] miim_wrdata,
    output reg miim_wren,
    output reg miim_rden,
    input wire [15:0] miim_rddata,
    input wire miim_rddata_valid,
    input wire miim_busy,
    output reg speedis1000,
    output reg speedis10,
    output reg duplex_status,
    output reg link_up,
    output reg ready
);
    assign miim_phyad = 5'd1;

    localparam [4:0] REG_BMCR=5'h00, REG_ANAR=5'h04, REG_GBCR=5'h09,
                     REG_PAGE=5'h1F, REG_PHYSR=5'h1A;
    localparam [15:0] PAGE_DEFAULT=16'h0000, PAGE_STATUS=16'h0A43,
                      ADV_100_FULL=16'h0101, ADV_NO_1000=16'h0000,
                      BMCR_RESTART_AN=16'h1200;
    localparam [4:0]
        S_RESET=0, S_SETTLE=1,
        S_ISSUE_PAGE0=2, S_WWAIT_HIGH=3, S_WWAIT_LOW=4,
        S_ISSUE_ANAR=5, S_ISSUE_GBCR=6, S_ISSUE_BMCR=7,
        S_ISSUE_STATUS_PAGE=8, S_ISSUE_STATUS_READ=9, S_RWAIT=10,
        S_POLL_WAIT=11;
    reg [4:0] state;
    reg [31:0] timer;
    reg [3:0] write_return_state;
    reg [4:0] write_reg;
    reg [15:0] write_value;
    reg [31:0] timeout_count;
    reg [1:0] write_stage;
    // Registered look-ahead carries break the 32-bit increment path at each
    // byte. A flag predicts carry for the CURRENT counter, so stalls retain
    // both counter and carry, and every zero-load clears all carries.
    reg [2:0] timer_carry,timeout_carry;
    task advance_timer;
        begin
            timer <= {timer[31:24]+timer_carry[2],timer[23:16]+timer_carry[1],
                      timer[15:8]+timer_carry[0],timer[7:0]+8'd1};
            timer_carry <= {timer[23:0]==24'hfffffe,timer[15:0]==16'hfffe,timer[7:0]==8'hfe};
        end
    endtask
    task advance_timeout;
        begin
            timeout_count <= {timeout_count[31:24]+timeout_carry[2],timeout_count[23:16]+timeout_carry[1],
                              timeout_count[15:8]+timeout_carry[0],timeout_count[7:0]+8'd1};
            timeout_carry <= {timeout_count[23:0]==24'hfffffe,timeout_count[15:0]==16'hfffe,timeout_count[7:0]==8'hfe};
        end
    endtask

    task start_write;
        input [4:0] regno;
        input [15:0] value;
        input [3:0] next_state;
        begin
            write_reg <= regno;
            write_value <= value;
            write_return_state <= next_state;
            state <= S_WWAIT_HIGH;
            timeout_count <= 0; timeout_carry <= 0;
            write_stage <= 0;
            miim_wren <= 1'b1;
        end
    endtask

    task recover_phy;
        begin
            phy_rst_n <= 1'b0;
            ready <= 1'b0;
            link_up <= 1'b0;
            speedis1000 <= 1'b0;
            speedis10 <= 1'b0;
            duplex_status <= 1'b0;
            timer <= 0; timer_carry <= 0;
            state <= S_RESET;
            timeout_count <= 0; timeout_carry <= 0;
        end
    endtask

    always @(posedge sys_clk50 or negedge arst_n) begin
        if (!arst_n) begin
            phy_rst_n <= 1'b0;
            miim_regad <= 0;
            miim_wrdata <= 0;
            miim_wren <= 0;
            miim_rden <= 0;
            speedis1000 <= 0;
            speedis10 <= 0;
            duplex_status <= 0;
            link_up <= 0;
            ready <= 0;
            state <= S_RESET;
            timer <= 0; timer_carry <= 0;
            timeout_count <= 0; timeout_carry <= 0;
            write_return_state <= S_ISSUE_ANAR;
            write_reg <= 0;
            write_value <= 0;
            write_stage <= 0;
        end else begin
            miim_wren <= 1'b0;
            miim_rden <= 1'b0;
            case (state)
                S_RESET: begin
                    if (timer >= RESET_HOLD_CYCLES-1) begin
                        timer <= 0; timer_carry <= 0;
                        phy_rst_n <= 1'b1;
                        state <= S_SETTLE;
                    end else advance_timer();
                end
                S_SETTLE: begin
                    if (timer >= SETTLE_CYCLES-1) begin
                        timer <= 0; timer_carry <= 0;
                        state <= S_ISSUE_PAGE0;
                    end else advance_timer();
                end
                S_ISSUE_PAGE0: begin
                    if (!miim_busy) begin
                        miim_regad <= REG_PAGE; miim_wrdata <= PAGE_DEFAULT;
                        start_write(REG_PAGE, PAGE_DEFAULT, S_ISSUE_ANAR);
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_ISSUE_ANAR: begin
                    if (!miim_busy) begin
                        // IEEE selector bit 0 plus 100BASE-TX full-duplex bit 8.
                        // Do not advertise 10M or half-duplex operation.
                        miim_regad <= REG_ANAR; miim_wrdata <= ADV_100_FULL;
                        start_write(REG_ANAR, ADV_100_FULL, S_ISSUE_GBCR);
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_ISSUE_GBCR: begin
                    if (!miim_busy) begin
                        // Disable both gigabit advertisement bits before
                        // restarting negotiation; the PC can remain on auto.
                        miim_regad <= REG_GBCR; miim_wrdata <= ADV_NO_1000;
                        start_write(REG_GBCR, ADV_NO_1000, S_ISSUE_BMCR);
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_ISSUE_BMCR: begin
                    if (!miim_busy) begin
                        miim_regad <= REG_BMCR; miim_wrdata <= BMCR_RESTART_AN;
                        start_write(REG_BMCR, BMCR_RESTART_AN, S_ISSUE_STATUS_PAGE);
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_ISSUE_STATUS_PAGE: begin
                    if (!miim_busy) begin
                        miim_regad <= REG_PAGE; miim_wrdata <= PAGE_STATUS;
                        start_write(REG_PAGE, PAGE_STATUS, S_ISSUE_STATUS_READ);
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_WWAIT_HIGH: begin
                    if (miim_busy) begin state <= S_WWAIT_LOW; timeout_count <= 0; timeout_carry <= 0; end
                    else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_WWAIT_LOW: begin
                    if (!miim_busy) begin state <= write_return_state; timeout_count <= 0; timeout_carry <= 0; end
                    else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_ISSUE_STATUS_READ: begin
                    if (!miim_busy) begin
                        miim_regad <= REG_PHYSR;
                        miim_rden <= 1'b1;
                        timeout_count <= 0; timeout_carry <= 0;
                        state <= S_RWAIT;
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_RWAIT: begin
                    if (miim_rddata_valid) begin
                        link_up <= miim_rddata[2];
                        // Gowin TSE MAC-facing polarity is 1=half, 0=full.
                        duplex_status <= miim_rddata[2] && !miim_rddata[3];
                        speedis1000 <= miim_rddata[2] && (miim_rddata[5:4] == 2'b10);
                        speedis10 <= miim_rddata[2] && (miim_rddata[5:4] == 2'b00);
                        ready <= 1'b1;
                        timer <= 0; timer_carry <= 0;
                        state <= S_POLL_WAIT;
                    end else if (timeout_count >= MIIM_TIMEOUT_CYCLES-1) recover_phy();
                    else advance_timeout();
                end
                S_POLL_WAIT: begin
                    if (timer >= POLL_INTERVAL_CYCLES-1) begin
                        timer <= 0; timer_carry <= 0;
                        state <= S_ISSUE_STATUS_PAGE;
                    end else advance_timer();
                end
                default: recover_phy();
            endcase
        end
    end
endmodule
