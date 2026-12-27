# ESP32-S3 固件

ESP32-S3 固件（ESP-IDF 6.1，目标 ESP32-S3 N16R8：16 MB Flash + 8 MB Octal PSRAM），负责把手机端下发的
曲目和控制在本地调度，并通过 UART 驱动 138K 音源主控。主要功能：

- SoftAP 热点：手机连接后访问板内 HTTP 服务，完成控制、曲目上传与录音下载
- HTTP 服务：设备信息/状态查询、MIDI 曲目上传、音源资源准备、录音文件下载
- MIDI 调度：校验并解析 FPM2/FPM3 曲目，生成音源资源计划，按时间轴向 138K 主控发送 MIDI 事件
- UART1：TX17/RX18，115200 8N1，无流控，与 138K 主控通信
- I²S 录音采集：GPIO4/5/6，FPGA 为主、ESP 为从（RX，44.1 kHz、32 bit slot、PCM16）

本目录是 ESP-IDF 工程根：顶层 `CMakeLists.txt`，工程名 `FPGA2026`。

## 工程结构

- `CMakeLists.txt`：ESP-IDF 工程入口
- `main/`（22 个文件）：生产代码，包括 `http_api`（HTTP 接口）、`music_player`（播放调度）、
  `music_format`（FPM2/FPM3 校验）、`fpga_uart`（UART 协议）、`audio_capture`/`audio_transport`
  （I²S 采集与回传）、`wifi_ap`（热点）、`app_config.h`（硬件引脚与常量）等
- `sdkconfig`：完整构建配置；`sdkconfig.defaults`：N16R8 硬件前提。两者都保留，实际以 `sdkconfig` 为准
- `tests/`：主机回归测试（Python ctypes 调用 MinGW GCC 编译出的生产 C 代码），说明见 `tests/README.md`
- `tools/build-firmware.ps1`：命令行构建脚本；`activate-idf.ps1`：在 PowerShell 中激活 ESP-IDF 环境

## 用 ESP-IDF 打开与构建

1. VS Code 安装 Espressif ESP-IDF 扩展，Open Folder 选择本目录
2. 在扩展设置中选择本机安装的 ESP-IDF（6.1）目录与 IDF 工具目录，对应环境变量 `IDF_PATH`、
   `IDF_TOOLS_PATH`；工程内不保存本机 IDE 配置
3. 在扩展面板执行 Build / Flash；烧录串口以本机设备管理器枚举到的端口为准
4. 命令行：在 ESP-IDF 终端中进入本目录执行 `idf.py build`；首次构建缺少 `sdkconfig` 时
   先执行 `idf.py set-target esp32s3`
5. 也可先 `. .\activate-idf.ps1` 激活环境（需已设置 `IDF_PATH`、`IDF_TOOLS_PATH`），再执行
   `.\tools\build-firmware.ps1`
6. Git Bash 下构建前需清除 `MSYSTEM` 环境变量，否则 ESP-IDF 拒绝配置

## 主机回归

从本目录运行（需要 MinGW GCC，中间文件写入 `build/host-tests/`）：

    python tests\test_music_format_host.py
    python tests\test_music_player_uart_host.py
    python tests\test_audio_capture_init_host.py
    python tests\test_http_startup_cleanup_host.py
    python tests\test_resource_plan_parse_host.py

gcc.exe 通过环境变量 `HOST_GCC`（或 `GCC`）指定，或把 gcc 加入 `PATH`；协议测试向量位于
`..\audio_library\protocol\`，详见 `tests/README.md`。

## 注意事项

- 分区：默认 single-app 分区表，工厂 app 分区约 1 MiB，当前应用镜像约 88%，继续增加代码前需评估
  容量，或改用自定义分区表
- 重新构建的镜像会写入构建日期与 ELF SHA256，因此与上一次构建的 `.bin` 不会逐字节相同，属正常现象
- 与 Android App 的配套：App 通过 `GET /api/info` 协商协议版本与单曲上限（protocol_version=2，
  max_file_size=2 MiB），固件与 App 需同批更新
