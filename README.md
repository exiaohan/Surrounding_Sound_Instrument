# 声境 · 沉浸式空间音频合成系统

**基于高云 FPGA 的低延迟、多维交互、实时多音色电子乐器引擎**

<p align="center">
  <img src="docs/images/overview.jpg" alt="声境：基于高云 FPGA 的实时多音色合成电子乐器引擎功能概览" width="880">
</p>

<p align="center"><i>作品功能概览（图片取自《声境·沉浸式空间音频合成系统》竞赛技术报告 图 1）</i></p>

本项目面向实时演奏、音乐制作与现场音频展示，以高云 **GW5AST-138 FPGA** 为音源主控、**GW5AT-60 FPGA** 为显示端、**ESP32-S3** 为无线与音频采集桥接、**Android App** 为交互终端，并配合自制 **ES9081 八通道 DAC** 与 MIDI 接收电路，构成一套从 MIDI 输入、硬件实时合成、空间音频处理、多声道输出到 1080p 实时可视化的完整电子乐器系统。

系统以标准 MIDI 协议兼容键盘、打击垫、电吹管等演奏控制器，将六算子 DX7 风格 FM 合成与多重采样波表合成融合在同一硬件平台中，实现 64 路 FM + 128 路 PCM 的独立复音池、268 种音色、5.1 环绕声与独立耳机输出，并通过 Wi‑Fi 支持曲谱导入、音色编排、播放控制与录音回传。

> **代码包范围**
>
> 本仓库保存最终竞赛提交的**源代码、IDE 工程、构建与测试脚本、协议定义和必要的数据表**，不包含位流、固件镜像、APK、可执行文件等编译产物，也不包含原始采样素材库。`docs/images/` 中的图片由本地竞赛技术报告提取，用于说明系统设计与最终实测结果。
>
> **仓库布局**
>
> 竞赛源代码位于 [`submission_code/`](submission_code/README.md)，由五个可独立打开的工程组成：`138k_synth/`、`60k_display/`、`esp32_firmware/`、`android_app/`、`audio_library/`。根目录其余 `BACKUP_*` 文件为归档元数据，不是构建输入。

## 1. 作品概述

### 1.1 主要功能与性能指标

| 项目 | 最终竞赛系统指标 | 说明 |
| --- | ---: | --- |
| 复音数 | 64 + 128 | 64 路 FM + 128 路 PCM，两类声部池独立 |
| 音色数 | 268 | 最终竞赛版本内置音色 |
| FM 算子数 | 6 | DX7 风格六算子合成 |
| FM 振荡器总数 | 384 | 64 声 × 6 算子 |
| 采样率／位深 | 44.1 kHz / 24 bit | 音频链路规格 |
| 总音色通道数 | 16 | 可同时触发的音色通道 |
| 总输出声道数 | 8 | 5.1 环绕声 6 声道 + 独立双声道耳机 |
| 音频合成延迟 | 约 1.2 ms | 示波器实测，多次测试波动小于 100 µs |
| 最大音符触发速率 | 约 898 次/秒 | 《Rush E》高潮段压力测试 |
| 视频输出 | 1920×1080 @ 60 Hz | 60K 显示端 HDMI |
| 频谱分析 | 8192 点 FFT | 60K 显示端实时实现 |

### 1.2 核心亮点

- **硬件实时合成**：采样读取、四点拉格朗日插值、包络、FM 算子、通道处理、混音、混响和空间渲染均由 FPGA 逻辑完成，Cortex-M1 仅负责 MIDI、文件、音色与设备控制。
- **FM + PCM 混合音源**：FM 音色借鉴经典 Yamaha DX7，包含四套原厂 ROM 与 DX7 SysEx 用户音色库；PCM 引擎包含钢琴、12 种管弦乐与 6 种打击乐的 128 声部采样合成。
- **沉浸式空间音频**：集成表情低通、声像／平衡、立体声宽度、7 抽头早反射、预延迟与扩散、8 线 FDN 晚混响、5.1 场景渲染和约 100 Hz 低音管理。
- **双 FPGA 视听协同**：138K 主控通过百兆以太网将 PCM1 音频与 88 键盘状态发送给 60K 显示端，显示端完成 FFT、频谱、时域波形、钢琴卷帘与李萨如图形，不干扰主音频实时性。
- **无线演奏与录音**：ESP32-S3 提供 Wi‑Fi SoftAP、HTTP 服务、MIDI 调度和 I²S 录音；Android 端支持曲谱导入、音色路由、播放控制、实时录音与 WAV 导出。
- **自制外围硬件**：设计了 ES9081 八通道 DAC 与 MIDI 接收板、ESP32-S3 PMOD 模块、电池充放电管理与低纹波降压模块。

## 2. 系统架构

### 2.1 系统组成

<p align="center">
  <img src="docs/images/system_architecture.png" alt="系统整体架构框图" width="900">
</p>

<p align="center"><i>系统整体架构框图（图片取自竞赛技术报告 图 3）</i></p>

| 子系统 | 平台／目录 | 主要职责 |
| --- | --- | --- |
| 138K 音源主控 | 高云 GW5AST-138C（Tang Mega NEO Dock）；[`submission_code/138k_synth/`](submission_code/138k_synth/README.md) | Cortex-M1 控制 + FPGA 实时 FM／PCM 合成、效果处理、ES9081／I²S／UDP 输出 |
| 60K 显示端 | 高云 GW5AT-60B（Tang Mega NEO Dock 31004）；[`submission_code/60k_display/`](submission_code/60k_display/README.md) | 以太网接收 PCM 与键位，8192 点 FFT、频谱／波形／钢琴卷帘／李萨如显示，HDMI 输出 |
| ESP32-S3 固件 | ESP32-S3 N16R8，ESP-IDF 6.1；[`submission_code/esp32_firmware/`](submission_code/esp32_firmware/README.md) | SoftAP、HTTP 控制与上传、MIDI 曲目调度、UART 协议、I²S 录音采集 |
| Android 手机端 | Kotlin + Jetpack Compose；[`submission_code/android_app/`](submission_code/android_app/README.md) | MIDI 导入、音色路由与编排、播放控制、设备管理、录音接收与 WAV 导出 |
| 音频资源与协议库 | [`submission_code/audio_library/`](submission_code/audio_library/README.md) | MIDI 测试样本、catalog4 资源目录、演奏控制与资源准备协议 |

### 2.2 软硬件分工与数据通路

<p align="center">
  <img src="docs/images/fpga_architecture.png" alt="FPGA 混合音源系统软件架构图" width="900">
</p>

<p align="center"><i>FPGA 混合音源系统软件架构图（图片取自竞赛技术报告 图 13）</i></p>

- **控制侧（Cortex-M1 @ 50 MHz）**：解析三路 MIDI、管理声部分配、解析 FAT32／WAV 与循环点、从 SD 卡装载音源到 DDR3、解析 FM 音色、通过硬件 I²C 配置 ES9081。最终代码使用官方 Gowin EMPU M1 软核。
- **PCM 合成**：128 个硬件声部共享于钢琴、12 种管弦乐与 6 种打击乐，采用两个 64 声 lane 时分复用；钢琴和竖琴进行四点拉格朗日插值，持续音乐器使用循环采样，打击乐按力度选层并自然衰减。
- **FM 合成**：64 个六算子 FM 声部，通道 1、2 各 32 声并独立选择音色；四套 DX7 原厂 ROM 库与 SysEx 用户库由 M1 管理，FPGA 完成算子、反馈、包络和 LFO 运算。
- **混音与场景效果**：PCM 与 FM 干声和发送量按帧编号对齐，进入共享的 7 抽头早反射、预延迟、两级全通扩散与 8 线 FDN 晚混响，再完成 5.1 场景和低音管理。
- **输出分支**：512 帧 × 8 声道 S24 FIFO 后并行输出至 ES9081 四路 DATA 线、ESP32 PMOD I²S 和 60K 以太网 PCM1；DAC 初始化失败时可降级为仅网络输出。
- **存储路径**：SD 卡原生 4 位 High Speed 读取 → 接收缓冲与 CRC → 官方 AHB DMA → 1 GiB DDR3；正常演奏从 DDR3 取样，不持续读取 SD 卡。

### 2.3 软件工作流程

<p align="center">
  <img src="docs/images/software_flow.png" alt="软件流程总图" width="360">
</p>

<p align="center"><i>软件流程总图（图片取自竞赛技术报告 图 12）</i></p>

Android App 连接 ESP32-S3 的 SoftAP，经 HTTP 导入 MIDI、编排音色并分块上传曲目；ESP32-S3 将 FPM2/FPM3 曲目解析为音源资源计划和按时序发送的 MIDI 事件，经 UART 驱动 138K 主控；138K 的 FPGA 完成实时合成后分别送往本地 DAC、ESP32 I²S 录音通道和 60K 显示端，最终由 HDMI 输出可视化画面。

## 3. 仓库结构

```text
.
├─ README.md                         # 本文件
├─ docs/
│  └─ images/                        # 从竞赛技术报告提取的图片
├─ submission_code/
│  ├─ README.md                      # 代码包总说明
│  ├─ 138k_synth/                    # 138K 音源主控
│  │  ├─ fpga/                       # Gowin 工程、RTL、IP、ROM、ITCM
│  │  ├─ mcu/                        # Cortex-M1 固件与 Keil 工程
│  │  └─ tools/                      # 构建、嵌入、校验与生成脚本
│  ├─ 60k_display/                   # 60K 显示端 Gowin 工程
│  ├─ esp32_firmware/                # ESP32-S3 ESP-IDF 工程
│  ├─ android_app/                   # Android Studio / Gradle 工程
│  └─ audio_library/                 # MIDI、catalog4 与协议定义
└─ BACKUP_*                          # 初始备份归档元数据
```

### 3.1 各工程入口

| 工程 | IDE／工具入口 | 构建环境 |
| --- | --- | --- |
| `138k_synth` | Gowin EDA：`submission_code/138k_synth/fpga/tang_sd_fat32.gprj`；Keil MDK：`submission_code/138k_synth/mcu/project/apb_sd_host/mdk_v5/tang_sd_fat32.uvprojx` | Gowin EDA V1.9.12.04、Keil MDK ARM Compiler 5.06 update 7、Python 3.10+ |
| `60k_display` | Gowin EDA：`submission_code/60k_display/60k_show.gprj`，顶层 `src/ethernet_hdmi_top.v` | Gowin EDA V1.9.12.04；仿真可选 ModelSim |
| `esp32_firmware` | VS Code ESP-IDF 打开 `submission_code/esp32_firmware/`，或直接 `idf.py build` | ESP-IDF 6.1，目标 ESP32-S3 N16R8（16 MB Flash + 8 MB Octal PSRAM） |
| `android_app` | Android Studio 打开 `submission_code/android_app/`，Gradle 工程根在该目录 | JDK 25、Gradle 9.6.0、AGP 9.4.1、Kotlin 2.2.10；compileSdk 37、minSdk 26 |
| `audio_library` | 资源与协议数据目录 | 无需单独构建；供其它工程构建与测试引用 |

### 3.2 详细工程说明

- [138K 音源主控说明](submission_code/138k_synth/README.md) · [构建与校验工具说明](submission_code/138k_synth/tools/README.md)
- [60K 显示端说明](submission_code/60k_display/README.md)
- [ESP32-S3 固件说明](submission_code/esp32_firmware/README.md) · [主机回归测试](submission_code/esp32_firmware/tests/README.md)
- [Android App 说明](submission_code/android_app/README.md)
- [音频资源与协议库说明](submission_code/audio_library/README.md)

## 4. 核心模块说明

### 4.1 138K 音源主控：控制与合成

- **音频参数**：44.1 kHz、24 bit 输出；内部使用 S24 定点标度，PCM 与 FM 汇入统一的场景渲染与共享混响。
- **MIDI 通道**：通道 1、2 为 FM 六算子音色；通道 3 为钢琴；通道 4～15 为小提琴、中提琴、大提琴、低音提琴、单簧管、双簧管、小号、长号、圆号、大号、长笛和竖琴；通道 16 为定音鼓、军鼓、大鼓、镲、锣、小镲。
- **SD/DDR 音源**：最终代码使用 catalog4 资源索引，包含 144 个资源、8052 条逻辑采样、10888 个 WAV，卡上目录为 `PIANO3/`、`ORCH/`、`DRUM/`，优先读取 `OPT4/` 索引。最终源码包不包含约 14 GB 的原始采样库。
- **音频效果**：表情低通、声道音量、声像／平衡、立体声宽度、早反射、扩散、8 线 FDN 晚混响、5.1 场景、低音管理，以及 DAC、网络与 PMOD 三路输出。
- **FM 控制**：四套 DX7 原厂 ROM（ROM1A／1B／2A／2B）与用户 SysEx bulk dump；CC0 选库、Program Change 选音色、CC1 调制轮、通道压力、弯音与 RPN0。
- **资源与代码约束**：Cortex-M1 程序预综合进 M1 加密网表，ITCM 为 64 KiB；只改 ITCM HEX 不会更新网表，必须通过 `tools/embed_itcm.py` 或 `build.py --mcu` 重新嵌入并生成 M1 IP。

### 4.2 60K 显示端

- 以太网接收 138K 发出的 **PCM1** 音频（UDP 5004）与 **MON1** 状态广播（UDP 5005）。
- 实现 8192 点原位 FFT、频谱、时域波形、钢琴卷帘瀑布、李萨如图形与状态面板，HDMI 输出 1920×1080。
- 板卡静态地址 `192.168.1.60`，PHY 在 100 Mbps 全双工下放行应用数据。
- 目标器件为 GW5AT-60B（`gw5at60b-002`），工程中不含 CPU、合成器、DAC 或 USB 视频通路。

### 4.3 ESP32-S3 固件

- **SoftAP + HTTP 服务**：手机连接热点后，通过 80 端口访问控制服务，通过 8081 端口拉取音频流。
- **曲目格式**：FPM2／FPM3，小端容器、24 字节头，最大 2 MiB、时长上限 6 小时；FPM2 为 12 字节定长记录，FPM3 为 16 字节索引 + 可变长 MIDI 字节区。
- **传输可靠性**：上传按 16 KiB 分块，校验分块与整文件 CRC32；请求携带 `request_id`，最近 64 项幂等，重启由 `boot_id` 区分会话。
- **UART**：GPIO17/18，115200 8N1，与 138K 主控连接；普通 MIDI 按字节流发送，资源准备使用专用 SysEx 请求／应答并核验 token、catalog、清单与校验和。
- **I²S 录音**：GPIO4/5/6，FPGA 为主、ESP32-S3 为从，44.1 kHz、32 位槽、16 位有效 PCM；ESP 侧使用 2 MiB 环形缓存，录音按序号、偏移和 CRC 拉取。

### 4.4 Android 控制端

- **核心功能**：设备发现与 Wi‑Fi 连接、MIDI 文件选择、音色路由与编排、播放／暂停／定位、通道与音量控制、录音管理与 WAV 导出。
- **工程形态**：Kotlin + Jetpack Compose，Android Studio / Gradle 工程；生产源码 36 个 Kotlin 文件，含 18 个 JUnit 单元测试。
- **资源校验**：App 内嵌 catalog4 索引哈希，与 M1／SD 卡资源核对；单段录音 PCM 保存上限 100 MiB。
- **测试依赖**：`SmfParserTest` 等测试会从 `../audio_library/midi` 读取真实 MIDI 样本，因此需保留同级 `audio_library/`。

| 播放与曲目管理 | 仪表盘与音色控制 | 录音管理 |
| --- | --- | --- |
| <img src="docs/images/app_music.jpg" alt="App 曲目播放界面" width="190"> | <img src="docs/images/app_dashboard.jpg" alt="App 仪表盘与音色控制界面" width="190"> | <img src="docs/images/app_recording.jpg" alt="App 录音管理界面" width="190"> |

<p align="center"><i>Android App 界面（图片取自竞赛技术报告 图 18）</i></p>

### 4.5 音频资源与协议库

| 文件／目录 | 内容 |
| --- | --- |
| `audio_library/midi/` | 22 首测试／演示 MIDI，供 App 导入、ESP32 调度与 138K 回放测试 |
| `audio_library/protocol/sample_catalog_v4.json` | 当前 catalog4：144 个资源、8052 条逻辑采样、10888 个 WAV |
| `sample_catalog_v2.json` | 历史 catalog2 兼容参考 |
| `performance_control_v1.h/.json` | 演奏控制协议 v1：SysEx、主控／键盘参数读写、状态码 |
| `resource_prepare_v1.json` | 资源准备协议 v1 报文与测试向量 |
| `resource_prepare_v2.json` / `resource_prepare_v2_vectors.json` | catalog4 稀疏 PCM 资源准备协议与编解码测试向量 |

## 5. 通信协议摘要

| 链路 | 协议与关键参数 |
| --- | --- |
| Android ↔ ESP32-S3 | Wi‑Fi SoftAP + HTTP 80（控制）／8081（音频拉取）；`GET /api/info` 协商协议、`max_file_size=2 MiB`；分块 16 KiB + CRC32；`request_id` 幂等 |
| ESP32-S3 ↔ 138K 主控 | UART1，115200 8N1，无流控；普通 MIDI 字节流 + 资源准备专用 SysEx；`PLAY/RESUME` 前等待资源状态 READY |
| 138K → ESP32-S3 | Philips I²S，FPGA 主机、ESP 从机接收；44.1 kHz、32 位槽，高 16 位为有效 PCM；BCLK/WS/DATA = GPIO4/5/6 |
| 138K → 60K 显示端 | 百兆以太网 IPv4／UDP；PCM1 = UDP 5004，32 字节头 + 128 帧双声道 S16LE 样本；MON1 = UDP 5005 状态广播 |
| 60K → 显示器 | HDMI 1920×1080 视频；显示端静态 IP 192.168.1.60，MAC 02:00:00:00:00:60 |
| SD 卡 ↔ 138K | FAT32，原生 4 位 SD High Speed（最高 50 MHz，非 SPI/QSPI）；catalog4 目录与 `OPT4/CATLG4.JSON` |

> 协议细节、数据表和测试向量见 [`submission_code/audio_library/README.md`](submission_code/audio_library/README.md) 以及 [`submission_code/138k_synth/README.md`](submission_code/138k_synth/README.md)。

## 6. 硬件系统设计

<p align="center">
  <img src="docs/images/hardware_overview.jpg" alt="作品硬件系统组成" width="520">
</p>

<p align="center"><i>硬件系统组成：充放电管理模块、八通道 DAC 板、FPGA 主板与 ESP32-S3（竞赛技术报告 图 4）</i></p>

<p align="center">
  <img src="docs/images/workspace_setup.jpg" alt="作品整体实物图" width="760">
</p>

<p align="center"><i>作品整体实物图：MIDI 控制器、环绕声音响与作品硬件系统（竞赛技术报告 图 14）</i></p>

除高云官方开发板外，作品还包含三块自制电路板：

| 自制八通道 DAC 与 MIDI 接收板 | 自制 ESP32-S3 PMOD 模块 | 自制充放电管理模块 |
| --- | --- | --- |
| <img src="docs/images/dac_midi_board.jpg" alt="ES9081 八通道 DAC 与 MIDI 接收 PCB" width="240"> | <img src="docs/images/esp32_pmod_board.jpg" alt="ESP32-S3 PMOD 模块" width="240"> | <img src="docs/images/power_board.jpg" alt="低纹波充放电管理模块" width="240"> |
| 使用 ESS ES9081：8 声道、32 位标称分辨率、120 dB 动态范围、THD+N −108 dB；经 4 路 I²S DATA 接收 5.1 + 耳机音频，并集成 MIDI 信号接收转换 | 将 ESP32-S3 集成到标准 PMOD 接口，实现 Wi‑Fi、MIDI 调度、录音采集与控制交互 | 电池充放电管理与低纹波降压，为便携演奏提供稳定电源 |

<p align="center"><i>三块自制电路板（图片取自竞赛技术报告 图 15～17）</i></p>

- 相比原板载 PT8211（2 声道、16 bit、典型动态范围 89 dB），ES9081 方案在声道数、分辨率和失真指标上均显著提升，是系统实现 5.1 环绕声与独立耳机监听的硬件基础。
- 138K 主控通过 PMOD1 与 ESP32-S3 连接，不仅传输 I²S 音频，还提供外部 MIDI UART；具体引脚以最终工程 README 为准。

## 7. 构建与运行

### 7.1 快速构建

```powershell
# 138K 音源主控（在 submission_code/138k_synth/ 下）
python tools/regenerate_m1.py --check   # 校验 M1 固件与 ITCM/网表一致
python tools/build.py --mcu             # Keil 编译 M1 + 导出 BIN + 刷新 ITCM + 重生成 M1 IP
python -u tools/build.py --fpga         # Gowin 综合/布局布线（耗时较长）
python tools/build.py --all             # 依次执行以上两步

# 60K 显示端（在 submission_code/60k_display/ 下）
$env:GOWIN_BUILD_OUT = Join-Path (Get-Location) 'build\hdmi_only'
python scripts\build_project.py
python scripts\verify_hdmi_build.py --build-dir build\hdmi_only
python scripts\run_hdmi_only_validation.py --output-dir build\validation

# ESP32-S3 固件（在 submission_code/esp32_firmware/ 下）
idf.py build

# Android App（在 submission_code/android_app/ 下）
.\gradlew.bat assembleDebug testDebugUnitTest
```

### 7.2 138K 主控构建细节

- 工具链：Windows + Python 3.10+、Gowin EDA V1.9.12.04、Keil MDK + ARM Compiler 5.06 update 7。
- 工具位置通过环境变量 `GOWIN_IDE` / `KEIL_ROOT` 指定，或写入 `build/settings.local.json`；脚本也会按内置候选路径查找。
- `build.py --mcu` 会完成 Keil 编译 → `fromelf` 导出 BIN → 刷新 ITCM → 重新生成 M1 IP。M1 BIN 受 64 KiB ITCM 限制，修改固件后应检查 Keil map 并用 `verify_itcm_netlist.py` 核对 PNR 网表。
- Gowin 工程入口：`fpga/tang_sd_fat32.gprj`，顶层 `tang_sd_fat32_top`；Keil 目标 `Tang_M1_SD32_FAT32`。
- 重新生成 M1 需要本机 Gowin 安装目录内的 IP 数据及有效 license；`generate.prj` / `.ipc` 中旧机器的绝对路径由脚本现场改写。

### 7.3 60K 显示端构建细节

- PowerShell 请在 `submission_code/60k_display/` 下执行，并将 `GOWIN_BUILD_OUT` 指向工程目录内的构建输出目录。
- Gowin IDE 通过环境变量 `GOWIN_SH` 或 `GOWIN_HOME` 查找；仿真可通过 `MODELSIM_BIN` 指定 ModelSim 路径，FFT 数值比对需要 NumPy，钢琴瀑布预览需要 Pillow，板卡联调需要 Npcap 与 psutil。
- 验证脚本包括工程引用、网表、资源、完整时序以及九组 RTL 回归（HDMI 链路、FFT、DDR、显示质量、DDR 不可用等）。
- 软件侧构建与仿真 PASS 不等于整机验收：HDMI 实板显示、PHY/PCB 时序与长时间播放稳定性仍需上板复核。

### 7.4 ESP32-S3 主机回归

在 `submission_code/esp32_firmware/` 下执行，需要 MinGW GCC（`HOST_GCC` 或 `GCC` 环境变量，或加入 PATH）：

```powershell
python tests\test_music_format_host.py
python tests\test_music_player_uart_host.py
python tests\test_audio_capture_init_host.py
python tests\test_http_startup_cleanup_host.py
python tests\test_resource_plan_parse_host.py
```

- 默认 single-app 分区表中工厂 app 分区约 1 MiB，当前应用镜像约占 88%，增加功能前需评估容量或使用自定义分区表。
- 重新编译的镜像会写入构建日期与 ELF SHA256，与旧镜像不会逐字节相同，属于正常现象。
- App 与固件需同批更新：`GET /api/info` 协商协议版本与单曲上限（protocol_version=2，max_file_size=2 MiB）。

### 7.5 Android 构建细节

- Android Studio 自带 JDK 25 或设置 `JAVA_HOME` 指向 JDK 25；`compileSdk 37`、`minSdk 26`、`targetSdk 37`。
- debug 构建使用默认调试签名，仅用于测试；release 签名需在 `app/build.gradle.kts` 中另行配置。
- `SmfParserTest` 等测试会从 `../audio_library/midi` 读取真实 MIDI 资源；缺少该目录会导致测试查找失败。

## 8. 验证结果与当前状态

### 8.1 最终竞赛实测结果

| 延迟实测 | 显示端演奏可视化 |
| --- | --- |
| <img src="docs/images/latency_test.png" alt="示波器实测：I2S 数据与键盘 UART 时序" width="420"> | <img src="docs/images/display_demo.jpg" alt="显示端钢琴卷帘与频谱画面" width="520"> |
| 示波器实测 I²S 数据（上）与键盘 UART 控制信号（下）之间约 1.2 ms，波动小于 100 µs | 高密度播放《Rush E》时的钢琴卷帘、频谱与键位显示，最大音符触发速率约 898 次/秒 |

<p align="center"><i>实测截图取自竞赛技术报告 图 19～20</i></p>

| FM 音色随力度变化仿真 | FDN 混响效果仿真 |
| --- | --- |
| <img src="docs/images/fm_simulation.png" alt="不同力度下的 FM 音色仿真波形" width="500"> | <img src="docs/images/reverb_simulation.png" alt="8 线 FDN 混响效果仿真波形" width="500"> |
| 四组不同力度下的 FM 输出波形，反映力度对音色亮度与包络的影响 | `wet_l` / `wet_r` 与 `wet_hp` 后级残差信号，展示共享 FDN 混响的尾音与高频衰减特性 |

<p align="center"><i>效果仿真截图取自竞赛技术报告 图 21、图 25</i></p>

### 8.2 FPGA 资源占用

| 138K FPGA 资源表 | 60K FPGA 资源表 |
| --- | --- |
| <img src="docs/images/resource_138k.png" alt="138K FPGA 资源利用率表" width="520"> | <img src="docs/images/resource_60k.png" alt="60K FPGA 资源利用率表" width="520"> |
| 竞赛技术报告 表 4 | 竞赛技术报告 表 5 |

### 8.3 当前源码的验证边界

以下状态来自各工程 README 和验证脚本的现有记录，与第 8.1 节的最终竞赛报告板测结果属于不同证据来源：

| 工程 | 已有验证／检查 | 当前限制与待办 |
| --- | --- | --- |
| 138K 音源主控 | Gowin EDA V1.9.12.04 工程；M1 固件校验、ITCM 嵌入校验、HCLK 专项时序检查、SDF/约束审计、包候选生成 | HCLK 50.003 MHz setup/hold 已通过；但 SD 卡时钟域仍有既有恢复路径违规（约 1000 条，最差约 −7.289 ns）、SD FIFO 读出 hold 1 条（约 −0.006 ns）、最小脉宽 10 条，整工程时序检查仍判 fail；未通过放宽约束掩盖 |
| 60K 显示端 | 构建与校验脚本、九组 RTL 回归、网表与资源检查 | 软件侧 PASS 不等于 HDMI 实板、PHY/PCB 时序与长时间播放稳定性验收 |
| ESP32-S3 | 五个主机回归测试、ESP-IDF 6.1 工程 | 单应用分区余量有限；设备端需重新构建并刷写验证 |
| Android App | 18 个 JUnit 单元测试、源码与 JVM 测试脚本 | 依赖同级 `audio_library/midi`；debug 签名仅用于测试，发布需配置签名 |
| 音频资源与协议库 | catalog4 清单、协议定义与编解码测试向量 | 约 14 GB 原始采样库不在代码包内；SD 卡成品需另行生成或准备 |

> 本仓库是**源代码包**：不包含编译生成的位流、固件镜像、APK、可执行文件等产物，也不包含约 14 GB 的原始音频素材。`BACKUP_MANIFEST.jsonl` 等文件为初始备份元数据，不参与构建。

## 9. 相关资料

- **图片与设计指标来源**：本地竞赛技术报告 `D:\2026_FPGA嵌赛\报告.pdf`（26 页，标题《声境·沉浸式空间音频合成系统》）。本 README 使用其中的功能概览、系统框图、FPGA 架构、软件流程、实物、App、示波器、显示端、效果仿真与资源占用图片；原始报告未复制进本仓库。
- **最终竞赛代码包原始位置**：`D:\2026_FPGA嵌赛\代码包\submission_code\`。
- **各工程说明**：
  - [`submission_code/README.md`](submission_code/README.md)
  - [`submission_code/138k_synth/README.md`](submission_code/138k_synth/README.md)
  - [`submission_code/60k_display/README.md`](submission_code/60k_display/README.md)
  - [`submission_code/esp32_firmware/README.md`](submission_code/esp32_firmware/README.md)
  - [`submission_code/android_app/README.md`](submission_code/android_app/README.md)
  - [`submission_code/audio_library/README.md`](submission_code/audio_library/README.md)
- **相关仓库**：
  - 早期 138K 主控交接工程：[`exiaohan/fpga-gowin-scene_5_1`](https://github.com/exiaohan/fpga-gowin-scene_5_1)
  - ES9081 仅 BCLK 配置与测试音参考：[`exiaohan/gowin-es9081_bclk_only`](https://github.com/exiaohan/gowin-es9081_bclk_only)
- **本地开发资料**：`D:\2026_FPGA嵌赛\` 还包含开题宣讲 PPT、器件手册、硬件原理图、演示视频和扩展模块资料等，供进一步查阅。

---

**声境 · 沉浸式空间音频合成系统**  
基于高云 FPGA 的低延迟、多维交互、实时多音色电子乐器引擎
