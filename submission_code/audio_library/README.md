# 音频资源与协议库（audio_library）

本目录保存各工程共用的测试音频与通信协议定义。原始采样音频库（约 14 GB）与下载源素材体积较大，不在代码包内；SD 卡成品按 `protocol/sample_catalog_v4.json` 描述，由 138K 音源主控加载。

## 目录

| 路径 | 内容 |
| --- | --- |
| `midi/` | 22 首测试/演示 MIDI，用于 Android App 导入 → ESP32-S3 发送 → 138K 回放的软件链路测试；Android 单元测试 `SmfParserTest` 使用其中样本 |
| `protocol/` | 资源目录与通信协议定义（见下） |

## 协议与目录文件

| 文件 | 说明 |
| --- | --- |
| `sample_catalog_v4.json` | catalog4 资源目录清单（当前使用）：144 个资源、8052 条逻辑采样、10888 个 WAV；含每个资源的键位/根音/采样 ID、循环与包络参数、单声道/立体声与存储路径 |
| `sample_catalog_v2.json` | catalog2 资源目录（历史版本，保留作兼容参考） |
| `performance_control_v1.h` / `.json` | 演奏控制协议 v1：MIDI SysEx 帧格式、主控/键盘参数读写命令与状态码 |
| `resource_prepare_v1.json` | 资源准备协议 v1 的报文与测试向量 |
| `resource_prepare_v2.json` | 资源准备协议 v2（catalog4 稀疏 PCM 计划）：请求/响应布局、校验与状态定义 |
| `resource_prepare_v2_vectors.json` | 资源准备协议 v2 的编解码测试向量 |

## 与其它工程的关系

- 138K 音源主控（`138k_synth/mcu/`）实现资源准备、MIDI 回放、SD 卡与 WAV/FM 音源加载；其 M1 源码中的资源目录生成头文件与 `sample_catalog_v4.json` 一致。
- ESP32-S3 固件（`esp32_firmware/main/sample_catalog_v4_generated.h`）与 Android App（`Catalog4SampleIndex.kt`）内嵌 catalog4 索引哈希，用于与 M1/SD 卡资源核对。
- Android App 单元测试使用 `midi/` 下的样本；ESP32 主机回归使用 `protocol/` 下的协议测试向量。
