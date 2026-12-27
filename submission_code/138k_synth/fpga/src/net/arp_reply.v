// ARP responder plus optional single-peer resolver. The 100M RX user clock
// is25MHz. Request/reply frames share the existing complete-frame TX path.
module arp_reply #(
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_00_00_60,
    parameter [31:0] LOCAL_IP = 32'hC0A8_013C,
    parameter RESOLVE=0,
    parameter [31:0] PEER_IP=32'hc0a8013c,
    parameter integer CLK_HZ=25000000,
    parameter integer RETRY_MS=1000, REFRESH_MS=10000, EXPIRE_MS=30000
) (
    input wire clk, input wire rst_n,
    input wire [7:0] rx_data, input wire rx_valid,
    input wire rx_last, input wire rx_error,
    output reg [7:0] tx_data, output reg tx_valid, output reg tx_last,
    input wire tx_ready,
    output reg [47:0] peer_mac,output reg peer_valid,output reg peer_commit
);
    (* syn_ramstyle="distributed_ram" *) reg [7:0] rx_mem [0:41];
    (* syn_ramstyle="distributed_ram" *) reg [7:0] reply_mem [0:59];
    reg [6:0] rx_count;
    reg rx_active,rx_bad,pending;
    reg [5:0] tx_pos;
    integer i;
    localparam integer MS_CYCLES=CLK_HZ/1000;
    localparam integer MS_BITS=MS_CYCLES>1 ? $clog2(MS_CYCLES):1;
    reg [MS_BITS-1:0] ms_count;
    reg [15:0] age_ms,retry_ms;
    reg request_due;
    wire ms_tick=(ms_count==MS_CYCLES-1);
    wire [47:0] dst_mac={rx_mem[0],rx_mem[1],rx_mem[2],rx_mem[3],rx_mem[4],rx_mem[5]};
    wire [47:0] src_mac={rx_mem[6],rx_mem[7],rx_mem[8],rx_mem[9],rx_mem[10],rx_mem[11]};
    wire [47:0] arp_sha={rx_mem[22],rx_mem[23],rx_mem[24],rx_mem[25],rx_mem[26],rx_mem[27]};
    wire [31:0] arp_spa={rx_mem[28],rx_mem[29],rx_mem[30],rx_mem[31]};
    wire [47:0] arp_tha={rx_mem[32],rx_mem[33],rx_mem[34],rx_mem[35],rx_mem[36],rx_mem[37]};
    wire [31:0] arp_tpa={rx_mem[38],rx_mem[39],rx_mem[40],rx_mem[41]};
    wire request_opcode=(rx_mem[20]==0 && rx_mem[21]==1);
    wire reply_opcode=(rx_mem[20]==0 && rx_mem[21]==2);
    reg request_ok,peer_ok;
    wire common_ok=(src_mac==arp_sha) && src_mac!=0 && src_mac!=LOCAL_MAC && !src_mac[40] &&
       rx_mem[12]==8'h08 && rx_mem[13]==8'h06 &&
       rx_mem[14]==0 && rx_mem[15]==1 && rx_mem[16]==8'h08 && rx_mem[17]==0 &&
       rx_mem[18]==6 && rx_mem[19]==4 && arp_tpa==LOCAL_IP;
    wire addressed_request=request_opcode && (dst_mac==48'hffffffffffff || dst_mac==LOCAL_MAC);
    wire addressed_reply=reply_opcode && dst_mac==LOCAL_MAC && arp_tha==LOCAL_MAC;

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n)begin
            rx_count<=0;rx_active<=0;rx_bad<=0;pending<=0;tx_pos<=0;
            tx_valid<=0;tx_data<=0;tx_last<=0;request_ok<=0;peer_ok<=0;
            peer_mac<=0;peer_valid<=0;peer_commit<=0;ms_count<=0;age_ms<=0;retry_ms<=0;request_due<=RESOLVE;
        end else begin
            peer_commit<=0;
            // Header checks are registered while Ethernet minimum padding is
            // received. Short/malformed/error frames never update the cache.
            request_ok<=common_ok && addressed_request && arp_spa!=0 && arp_spa!=LOCAL_IP;
            peer_ok<=common_ok && (addressed_reply || addressed_request) && arp_spa==PEER_IP;
            if(RESOLVE)begin
                if(ms_tick)begin
                    ms_count<=0;
                    if(peer_valid && age_ms<EXPIRE_MS)begin
                        age_ms<=age_ms+1'b1;
                        if(age_ms==EXPIRE_MS-1)begin peer_valid<=0;peer_commit<=1;request_due<=1;end
                    end
                    if(retry_ms==RETRY_MS-1)begin
                        retry_ms<=0;
                        if(!peer_valid || age_ms>=REFRESH_MS)request_due<=1;
                    end else retry_ms<=retry_ms+1'b1;
                end else ms_count<=ms_count+1'b1;
            end
            if(tx_valid && tx_ready)begin
                if(tx_pos==59)begin tx_valid<=0;tx_last<=0;pending<=0;tx_pos<=0;end
                else begin tx_pos<=tx_pos+1'b1;tx_data<=reply_mem[tx_pos+1'b1];tx_last<=(tx_pos==58);end
            end
            if(!tx_valid && pending)begin tx_valid<=1;tx_pos<=0;tx_data<=reply_mem[0];tx_last<=0;end

            // Queue a broadcast ARP request only while no reply/frame is in
            // flight. reply_mem stays immutable for the full60-byte handshake.
            if(RESOLVE && request_due && !pending && !tx_valid && !rx_active && !rx_valid)begin
                for(i=0;i<6;i=i+1)begin reply_mem[i]<=8'hff;reply_mem[6+i]<=LOCAL_MAC[47-i*8-:8];end
                reply_mem[12]<=8'h08;reply_mem[13]<=8'h06;reply_mem[14]<=0;reply_mem[15]<=1;
                reply_mem[16]<=8'h08;reply_mem[17]<=0;reply_mem[18]<=6;reply_mem[19]<=4;reply_mem[20]<=0;reply_mem[21]<=1;
                for(i=0;i<6;i=i+1)begin reply_mem[22+i]<=LOCAL_MAC[47-i*8-:8];reply_mem[32+i]<=0;end
                for(i=0;i<4;i=i+1)begin reply_mem[28+i]<=LOCAL_IP[31-i*8-:8];reply_mem[38+i]<=PEER_IP[31-i*8-:8];end
                for(i=42;i<60;i=i+1)reply_mem[i]<=0;
                pending<=1;request_due<=0;retry_ms<=0;
            end
            if(rx_valid)begin
                if(!rx_active)begin rx_active<=1;rx_count<=1;rx_bad<=rx_error;rx_mem[0]<=rx_data;end
                else begin
                    if(rx_count<42)rx_mem[rx_count]<=rx_data;
                    if(rx_error)rx_bad<=1;
                    if(rx_count<127)rx_count<=rx_count+1'b1;
                end
                if(rx_last)begin
                    if(rx_active && rx_count>=59 && !rx_bad && !rx_error)begin
                        if(RESOLVE && peer_ok)begin
                            peer_mac<=arp_sha;peer_valid<=1;peer_commit<=1;age_ms<=0;
                        end
                        if(request_ok && !pending && !tx_valid)begin
                            for(i=0;i<6;i=i+1)begin reply_mem[i]<=src_mac[47-i*8-:8];reply_mem[6+i]<=LOCAL_MAC[47-i*8-:8];end
                            reply_mem[12]<=8'h08;reply_mem[13]<=8'h06;reply_mem[14]<=0;reply_mem[15]<=1;
                            reply_mem[16]<=8'h08;reply_mem[17]<=0;reply_mem[18]<=6;reply_mem[19]<=4;reply_mem[20]<=0;reply_mem[21]<=2;
                            for(i=0;i<6;i=i+1)begin reply_mem[22+i]<=LOCAL_MAC[47-i*8-:8];reply_mem[32+i]<=arp_sha[47-i*8-:8];end
                            for(i=0;i<4;i=i+1)begin reply_mem[28+i]<=LOCAL_IP[31-i*8-:8];reply_mem[38+i]<=arp_spa[31-i*8-:8];end
                            for(i=42;i<60;i=i+1)reply_mem[i]<=0;
                            pending<=1;
                        end
                    end
                    rx_active<=0;rx_count<=0;rx_bad<=0;request_ok<=0;peer_ok<=0;
                end
            end
        end
    end
endmodule
