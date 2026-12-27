# 60K 网络音频与 HDMI 显示（60k_display）

本工程为 Gowin FPGA 工程：板卡通过以太网接收 PCM 音频与琴键位图，在 HDMI
上输出频谱、波形、钢琴瀑布、状态面板与莉萨如图。顶层模块为
`src/ethernet_hdmi_top.v`，目标内不含 CPU、合成器、DAC 或 USB 视频通路。

## 板卡与接口

- 板卡：Tang Mega NEO Dock 31004；器件 **GW5AT-LV60PG484AC1/I0**
  （`60k_show.gprj` 的 Device 字段为 GW5AT-60B / gw5at60b-002）。
- 板卡静态地址 192.168.1.60，MAC 02:00:00:00:00:60；主机需在同一网段。
- UDP 5004（PCM1）：44.1 kHz 双声道 S16LE，默认每包 128 帧；
  UDP 5005（MON1）：状态广播，主机可据此查看链路、FIFO 与计数器信息。
- PHY 仅在协商为 100 Mbps 全双工时放行应用数据；HDMI 输出 1920×1080。

## 目录结构

| 路径 | 内容 |
|---|---|
| 60k_show.gprj | Gowin 工程入口，47 个 File 引用，全部为工程内相对路径 |
| src/ | RTL、引脚约束 fm6_60k.cst、时序约束 fm6_60k.sdc、DDR/PLL IP、三速 MAC 等 |
| sim/ | ModelSim 测试台与主机端单元测试 |
| scripts/ | 构建、校验、仿真与板卡联调脚本 |
| piano_map.mem / piano_bar_map.mem | 钢琴键位 ROM 初值，RTL 以相对路径 `$readmemh` 读取 |
| src/hdmi_spectrum/fft/twiddle_pair.mem | FFT 旋转因子表，RTL 以相对路径读取 |

## Gowin 打开方式

- 用 Gowin FPGA Designer 打开 **60k_display/60k_show.gprj**。
- 47 个工程文件引用均为相对路径，整个 60k_display 目录可整体搬移；但构建
  工作目录必须是本目录，因为 `piano_map.mem`、`piano_bar_map.mem` 与
  `twiddle_pair.mem` 均由 RTL 按相对路径读取。
- 构建输出通过环境变量 `GOWIN_BUILD_OUT` 指定，且必须位于本工程内
  （推荐 `build/hdmi_only`）。

## 构建与验证命令（PowerShell，在本目录执行）

```powershell
# 1) 构建（记录输入哈希；构建前后输入必须一致）
$env:GOWIN_BUILD_OUT = Join-Path (Get-Location) 'build\hdmi_only'
$env:GOWIN_BUILD_STAGE = 'all'
python scripts\build_project.py

# 2) 校验构建结果（工程引用、网表、资源、完整时序；如存在 RGMII 探针
#    目录 build\rgmii_txc_sdf_probe 会追加转发时钟模型校验）
python scripts\verify_hdmi_build.py --build-dir build\hdmi_only

# 3) 九组 RTL 回归（HDMI 链路、FFT、DDR、显示质量、DDR 不可用等）
python scripts\run_hdmi_only_validation.py --output-dir build\validation
```

构建与校验产物（build_inputs.json、verification.json、各类日志）都写入
`build/` 下，不要与本工程源码混放。

## 脚本环境依赖

- Gowin IDE：用环境变量 `GOWIN_SH`（gw_sh.exe 路径）或 `GOWIN_HOME`
  （安装目录）指定；`scripts/gowin_toolchain.py` 按 `GOWIN_SH`、
  `GOWIN_HOME` 的顺序查找。
- ModelSim：用环境变量 `MODELSIM_BIN` 指定安装目录；未设置时脚本使用
  各自顶部的默认工具路径，换机后按需修改。
- Python 3：FFT 数值比对需要 numpy，钢琴瀑布预览需要 Pillow；板卡联调
  脚本（scripts/validate_board_network.py 等）需要 Npcap 与 psutil。
- 仿真脚本按宿主环境生成临时工作库，运行结束后自动删除。

## 验收边界

软件侧的构建、时序分析与仿真 PASS 不等于整机验收：HDMI 实板显示、
PHY/PCB 时序与长时间播放稳定性仍需实板复核。
