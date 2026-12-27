# 138K 音源主控（138k_synth）

Gowin GW5AST-138C（Tang Mega NEO Dock，器件 GW5AST-LV138PG484AC1/I0）上的综合音源主控，
由 Cortex-M1 软核与 FPGA 逻辑协同实现：M1 负责 MIDI 解析、复音分配、FAT32/WAV 读取、SD 卡资源
加载、FM 音色解析与 DAC 配置；FPGA 负责 PCM/FM 合成、插值、包络、混音、混响、立体声处理、I2S
输出与 PCM1 网络封包。PCM 采样在开机或按曲目播放前从 SD 卡装入 DDR3，正常演奏不访问 SD 卡；
FM 为 DX7 风格 6 算子，MIDI 通道 1/2 各 32 复音；PCM1 音频包经 RGMII 以太网发给 60K 显示端。

## 目录结构

```
138k_synth/
├─ fpga/     Gowin 工程：tang_sd_fat32.gprj、src/（RTL、.cst/.sdc、IP 网表、ITCM 初值、ROM .mem）
├─ mcu/      Cortex-M1 工程：project/apb_sd_host/（源码、inc、fm6、mdk_v5）、library/、host_tests/、tests/
└─ tools/    构建与校验脚本 13 个，说明见 tools/README.md
```

## IDE 入口

| IDE | 入口文件 |
|---|---|
| Gowin EDA V1.9.12.04 | `fpga/tang_sd_fat32.gprj`（顶层 `tang_sd_fat32_top`） |
| Keil MDK（ARMCC V5.06u7） | `mcu/project/apb_sd_host/mdk_v5/tang_sd_fat32.uvprojx`（目标 `Tang_M1_SD32_FAT32`） |

Gowin 工程的 75 个 `File path` 与 Keil 工程的 39 个 `FilePath`、7 个 include 目录均为相对路径，
工程目录可整体拷贝后用 IDE 打开。改动 M1 源码后必须重新嵌入 ITCM 并重生成 M1 IP（见下）。

## 构建前置

- Windows + Python 3.10+；Keil MDK + ARM Compiler 5.06 update 7；Gowin EDA V1.9.12.04（重生成
  M1 IP 需要安装目录内的 IP 数据与有效 license）。
- 工具安装位置通过环境变量 `GOWIN_IDE` / `KEIL_ROOT` 指定，或写入 `build/settings.local.json`
  （键 `gowin_ide` / `keil_root`）；脚本也会按内置候选安装位置查找。

## 构建命令（在 138k_synth/ 下执行）

```powershell
# 校验 M1 输入与已嵌入网表的哈希是否一致（不需要 license）
python tools/regenerate_m1.py --check

# 只更新 M1 固件：Keil 编译 → fromelf 导出 BIN → 刷新 ITCM → 重生成 M1 IP
python tools/build.py --mcu

# 重建位流：Gowin 综合 + 布局布线（耗时较长），结果写入 build/run_<时间戳>/
python -u tools/build.py --fpga
```

`python tools/build.py --all` 依次执行上述两项构建；构建日志、输入哈希、时序/网表与 ITCM 核对结果写入运行时目录 `build/`，不随源码包提供。

## M1 固件与 ITCM 注意事项

1. M1 程序已预综合进 `fpga/src/gowin_empu_m1/gowin_empu_m1.v`；只改 `fpga/src/itcm/itcm0–3`
   不会改变网表中的程序，必须用 `tools/embed_itcm.py`（内部调用 `tools/regenerate_m1.py`）
   写 ITCM 并重生成 M1 IP。
2. 重生成需要本机 Gowin 安装中的 `ipcore/GOWIN_EMPU_M1/data` 与有效 license；脚本会现场改写
   `generate.prj` 的路径，`.ipc` 中工具写入的绝对路径不影响构建。
3. M1 BIN 受 64 KiB ITCM 限制（当前约 64,008 B，余量很小）；改固件后应检查 Keil map，布局
   布线后用 `tools/verify_itcm_netlist.py` 从 PNR 网表核对嵌入的 ITCM。
4. `firmware_embed.json` 记录 ITCM 输入哈希与 M1 网表哈希，`regenerate_m1.py --check` 以它为准。
5. `main.c` 使用 `__DATE__`/`__TIME__`，重新编译后 BIN 中的日期字符串不同属正常现象。

## SD 卡资源（catalog4）

- 资源目录：144 个资源、8052 条逻辑采样、10888 个 WAV；卡上目录为 `PIANO3/`、`ORCH/`、`DRUM/`，
  优先读取 `OPT4/`，索引为 `OPT4/CATLG4.JSON`。
- SD 卡为 FAT32，最高 50 MHz High Speed（SD 模式，非 SPI）。播放前 App/ESP 下发音色清单，
  M1 从 SD 卡装载 DDR3 并校验。

## 已知时序状态

- HCLK 50.003 MHz：setup/hold 均无违规（`tools/check_hclk_timing.py` 判通过）。
- SD 卡时钟域仍存在既有违规：复位恢复路径约 1000 条（最差约 −7.289 ns）、SD FIFO 读出 hold
  1 条（约 −0.006 ns）、最小脉宽 10 条，未通过放宽约束掩盖。
- 因此整工程时序检查（`tools/check_timing.py`）仍判 fail。

## 其它说明

- `mcu/library/` 为 Gowin 官方库；`fpga/src` 中的 M1、AHB DMA、APB SD Host、DDR3、PLL 网表
  为 Gowin IP 工具生成，不要手工修改。Gowin IP 的 `generate.prj`/`.ipc` 保留工具写入的本机
  绝对路径，重生成时由脚本改写；`fpga/src` 中少数 RTL 参数默认路径由顶层覆盖，不影响综合。
