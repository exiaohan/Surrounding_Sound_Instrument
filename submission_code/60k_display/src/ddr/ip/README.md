# DDR3 IP 说明

本目录为 Gowin DDR3 控制器与 PLL IP 的生成文件及移植说明，面向器件
GW5AT-LV60PG484AC1/I0，由 Gowin 1.9.12.03 生成。在工程根目录执行
`gw_sh.exe scripts/generate_ddr_ip.tcl` 可重新生成控制器，并恢复板级 PLL
wrapper 与动态 PLL 适配器；PLL 配置参考 Sipeed TangMega-60K `cam_dvi`
参考设计。

## DDR 控制器

顶层模块 `Gowin_DDR3_Show`（`Gowin_DDR3_Show.v`）：400 MHz DDR 时钟、
1:4 比例、x16 DDR3，行/列/bank 位宽 15/10/3，BL8，CL/CWL 5，100 MHz 用户
时钟，自动刷新，BSRAM 缓冲。生成接口包含 128 位 `wr_data`/`rd_data`、
16 位写掩码、15 位行地址和 3 位 bank 地址。该 IP 单独综合约 2015 LUT、
3602 寄存器、8 BSRAM；整工程 PnR 结果可能不同。

使用约束：`init_calib_complete` 为高前不得发起控制器事务；仅在
`cmd_ready` 为高时提交命令，仅在 `wr_data_rdy` 为高时写数据，仅在
`rd_data_valid` 为高时取读数据。生成接口引出 `ref_req`/`ref_ack`，
自动刷新（`User_Refresh=false`）下应保持 `ref_req` 为低。Sipeed 参考
设计对 BL8 置 `burst=1`，并保持 `sr_req=0`。

## PLL 与动态重配置

顶层模块 `Gowin_DDR_PLL_Show`（`Gowin_DDR_PLL_Show.v`）：`clkin` 为
板卡 50 MHz 时钟；`clkout0`/`clkout1`/`clkout2` 分别为参考 24 MHz、
9 MHz 与 DDR 400 MHz 时钟。`lock`、`mdrdo[7:0]` 为输出；
`reset`、`mdclk`、`mdopc[1:0]`、`mdainc`、`mdwdi[7:0]` 为输入。
`pll_mDRP_intf.v` 为 Sipeed 适配器，保留原模块名。

DDR wrapper 的板级端口为 `O_ddr_addr`、`O_ddr_ba`、命令与时钟输出、
`O_ddr_dqm`，以及双向 `IO_ddr_dq`、`IO_ddr_dqs`、`IO_ddr_dqs_n`。
移植时需对齐板卡引脚映射，保留 DDR PHY 的 DDRDLL/fclkdiv 与 PLL 布局，
保留工程 CST 中的 `CLKIN_SEL=CLKIN5` 约束，并按当前顶层层次更新实例路径。

## 集成复位与时序

当前 HDMI 配置仅由位图客户端经 `ddr_request_bridge` 访问控制器；关闭的
FFT DDR 样本路径不再实例化第二个桥或仲裁器。可选双客户端配置中的仲裁器
在控制器时钟停止时也必须响应复位：异步置位复位状态，待 `clk_out` 恢复后
经过两级寄存器同步释放。`video_lock` 只参与公共复位，不能再次与
`init_calib_complete` 组合后直接门控原生接口命令，后者属于控制器用户
时钟域。

时钟域划分参考 Sipeed `cam_dvi` 的
[TMDS_60HZ.sdc](https://github.com/sipeed/TangMega-60K-example/blob/main/cam_dvi/src/TMDS_60HZ.sdc)，
该参考将各时钟域整体声明为异步。本工程保留应用路径检查，在
`src/fm6_60k.sdc` 中设置四组内部源引脚例外，以及一组仅覆盖 DLL 八个
校准寄存器 D 引脚的例外；各组同时限定不同的 DDR 时钟域。核对确认被覆盖
路径的源与终点都在 IP 内，未修改受保护的官方控制器核心。重新生成 IP、
修改层次或时钟后，必须重新审计这些例外，不能直接沿用现有源引脚列表。

`scripts/verify_hdmi_build.py` 只检查当前 HDMI 构建的静态一致性，不证明
DDR 校准/读写或 HDMI 显示验收。
