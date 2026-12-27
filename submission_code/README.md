# 综合音频与显示系统

本系统由五个可独立打开的工程组成：138K 音源主控、60K 显示端、ESP32-S3 固件、Android 手机端、音频资源与协议库。本文档说明代码包结构、IDE 入口、构建方式与系统连接关系。

## 目录与 IDE 入口

| 目录 | 内容 | 打开 / 使用入口 |
| --- | --- | --- |
| `138k_synth/` | Gowin GW5AST-138C 音源主控：FPGA RTL + Cortex-M1 固件 + 构建/校验工具 | Gowin EDA 打开 `138k_synth/fpga/tang_sd_fat32.gprj`；Keil MDK 打开 `138k_synth/mcu/project/apb_sd_host/mdk_v5/tang_sd_fat32.uvprojx` |
| `60k_display/` | Gowin GW5AT-60B 显示端：以太网 PCM1 接收 + HDMI 频谱/钢琴卷帘显示 | Gowin EDA 打开 `60k_display/60k_show.gprj` |
| `esp32_firmware/` | ESP32-S3 固件：Wi-Fi/HTTP、MIDI 调度、I2S 录音（ESP-IDF 6.1） | VS Code ESP-IDF 打开 `esp32_firmware/`，或 `idf.py build` |
| `android_app/` | Android 手机端：MIDI 导入/编排、播放控制、录音管理 | Android Studio 打开 `android_app/` |
| `audio_library/` | 音频资源与协议库：测试 MIDI、catalog4 资源目录、通信协议定义 | 资源与协议数据，供其它工程构建/测试使用 |

各工程内部的目录结构、构建命令与注意事项见各自目录下的 `README.md`。

## 系统连接

- Android 手机通过 Wi-Fi 连接 ESP32-S3 热点；ESP32-S3 通过 UART（115200 8N1）向 138K 音源主控发送 MIDI。
- 138K 音源主控向 ESP32 输出 Philips I2S（约 44.1 kHz、双声道、32 位槽、高 16 位有效）；ESP32 侧 BCLK/WS/DATA 接 GPIO4/5/6，FPGA 为 I2S 主机。
- 显示板通过以太网接收 PCM1 音频与琴键位图，经 HDMI 输出画面；板卡地址 `192.168.1.60`，接收要求 100 Mbps 全双工，PC 使用同网段其它地址。
- 138K 默认向 `192.168.1.60:5004` 发送 PCM1 音频；UDP 5005 为 MON1 状态广播。PCM1 为 44.1 kHz 双声道 S16LE，默认每包 128 帧。

## 构建环境

| 工程 | 需要安装 |
| --- | --- |
| 138K | Gowin EDA V1.9.12.04、Keil MDK（ARM Compiler 5.06 update 7）、Python 3.10+ |
| 60K | Gowin EDA V1.9.12.04；仿真脚本另需 ModelSim（可选） |
| ESP32 | ESP-IDF 6.1，目标 ESP32-S3 N16R8（16 MB Flash + 8 MB Octal PSRAM） |
| Android | Android Studio（Gradle 9.6、AGP 9.4.1、Kotlin 2.2.10、JDK 25） |

工具安装位置通过环境变量或 IDE 设置指定，各工程 README 给出具体变量名。

## 快速构建

```powershell
# 138K 音源主控（在 138k_synth/ 下）
python tools/regenerate_m1.py --check   # 校验 M1 固件与 ITCM/网表一致
python tools/build.py --mcu             # Keil 编译 M1 + 导出 BIN + 刷新 ITCM + 重生成 M1 IP
python -u tools/build.py --fpga         # Gowin 综合/布局布线（耗时较长）

# 60K 显示端（在 60k_display/ 下）
$env:GOWIN_BUILD_OUT = Join-Path (Get-Location) 'build\hdmi_only'
python scripts/build_project.py

# ESP32-S3 固件（在 esp32_firmware/ 下）
idf.py build

# Android App（在 android_app/ 下）
.\gradlew.bat assembleDebug testDebugUnitTest
```

## 代码包范围

本包只包含源代码、IDE 工程文件、构建与测试脚本，以及构建所需的数据表/协议定义；编译产物（位流、固件镜像、APK、可执行文件）与设计文档不在包内，可按各工程 README 重新构建。

## SD 卡资源目录

138K 音源主控按 catalog4 目录从 SD 卡装载 PCM/FM 采样：资源清单见 `audio_library/protocol/sample_catalog_v4.json`（144 个资源、8052 条逻辑采样、10888 个 WAV），卡上目录为 `PIANO3/`、`ORCH/`、`DRUM/`，优先读取 `OPT4/` 索引 `OPT4/CATLG4.JSON`；SD 卡为 FAT32，最高 50 MHz High Speed。App 或 ESP 播放前会向 M1 下发资源清单，M1 从 SD 卡装载 DDR3 并校验。
