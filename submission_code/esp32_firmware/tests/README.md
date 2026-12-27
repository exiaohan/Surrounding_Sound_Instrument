# ESP 主机回归测试

测试在开发 PC 上直接编译并运行生产 C 代码，不依赖 ESP-IDF 与开发板：
Python 通过 `ctypes` 加载 MinGW GCC 编译出的 DLL/EXE，ESP-IDF 接口由 `tests/stubs/` 中的桩函数替代。

从 `esp32_firmware` 工程根逐项运行：

```powershell
python tests\test_music_format_host.py
python tests\test_music_player_uart_host.py
python tests\test_audio_capture_init_host.py
python tests\test_http_startup_cleanup_host.py
python tests\test_resource_plan_parse_host.py
```

gcc 解析顺序：环境变量 `HOST_GCC`（指向 gcc.exe）→ 环境变量 `GCC` → `PATH` 中的 `gcc`；
都找不到时脚本会给出明确报错。例如：

```powershell
$env:HOST_GCC = '<MinGW 安装目录>\bin\gcc.exe'
```

- `test_music_format_host.py`：编译 `main/music_format.c`，检查 FPM2 回归、FPM3 索引/长度边界、长 SysEx、
  单字节实时消息及系统公共消息。
- `test_music_player_uart_host.py`：直接包含生产播放器，验证音量/静音/全局混响状态、资源准备报文、
  Token/校验和、BUSY 后查询恢复、固定总超时，以及播放/恢复前先向 138K 查询确认再启动录音和发送音符；
  测试向量由 `..\audio_library\protocol\resource_prepare_v2_vectors.json` 生成。
- `test_audio_capture_init_host.py`：直接包含生产采集代码，注入 I²S enable、任务创建和驱动清理失败，
  验证资源释放与重试；另覆盖 16 KiB 块在 2 MiB 环缓冲溢出后的排空、批量回传确认和短尾块，以及
  60 秒连续采集的序号/偏移/CRC 与最终完整性。
- `test_http_startup_cleanup_host.py`：运行生产 HTTP 清理 helper，验证服务停止失败时保留句柄与缓存，
  只有停止成功才释放。
- `test_resource_plan_parse_host.py`：编译 `main/resource_plan_parse.c`，验证采样 ID CSV 与 CRC32 文本的
  解析（空表、边界、顺序、分配失败与最大列表）。

中间文件生成到 `build/host-tests/`，属于构建产物。测试模拟 SDK 边界，不验证真实中断调度、无线吞吐或电气行为。
