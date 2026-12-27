# 构建与校验工具（138K 音源主控）

本目录包含 13 个构建/校验脚本。脚本以工程根目录 `138k_synth/` 为 ROOT
（`toolchain.ROOT` 取工具目录的上一级），要求 `fpga/`、`mcu/`、`tools/` 保持同级，
不要单独移动 `tools/`。

## 环境前置

- Windows + Python 3.10+
- Gowin EDA V1.9.12.04：`<IDE>/bin/gw_sh.exe`、`<IDE>/bin/GowinSynthesis.exe`；重生成 M1 还需
  安装目录内的 IP 数据与有效 license
- Keil MDK + ARM Compiler 5.06 update 7：`<Keil>/UV4/UV4.exe`、`<Keil>/ARM/ARMCC/bin/fromelf.exe`
- 工具位置发现顺序：`build/settings.local.json` → 环境变量 `GOWIN_IDE` / `KEIL_ROOT` → 内置候选
  安装路径。换机器时写 `build/settings.local.json`，键为 `gowin_ide`、`keil_root`；`build/` 由构建脚本创建。

## 脚本清单

| 脚本 | 用途 |
|---|---|
| `build.py` | 主构建入口：`--mcu`（Keil 编译 + fromelf 导出 BIN + 刷新 ITCM + 重生成 M1）、`--fpga`（Gowin 综合/布局布线，输出 `build/run_<时间戳>/`）、`--all` |
| `toolchain.py` | 发现 Gowin/Keil 安装路径，供其它脚本 import |
| `regenerate_m1.py` | 调用 Gowin IP 重新生成 M1 加密网表并写 `firmware_embed.json`；`--check` 只校验哈希 |
| `embed_itcm.py` | 把 `Objects/tang_sd_fat32.bin` 写入 `fpga/src/itcm/itcm0–3`，再调用 `regenerate_m1.py` |
| `verify_itcm_netlist.py` | 从 PNR 扁平网表 `.vo` 提取 64 KiB ITCM，与 BIN 逐字节核对 |
| `check_hclk_timing.py` | HCLK 时钟域专项审计（`.tr` → JSON） |
| `check_timing.py` | 全时钟域 setup/hold/recovery/removal/脉宽分类，不静默豁免 SD 域既有问题 |
| `check_scene_sdf.py` | 核对 SDF 延迟、SDC 约束与以太网采样时钟/CDC 数据锥 |
| `package_candidate.py` | 把一次完整构建 run 打包为本地候选目录（校验输入哈希、内嵌 M1、PMOD 管脚） |
| `gen_egs_static_rom.py` | 把 `egs_static_rom.v` 的静态表打包为 `egs_static_packed.mem` |
| `gen_fm_factory_banks.py` | 由 DX7 原厂 ROM 生成 M1 侧四套 factory bank 头文件 |
| `gen_fm_fidelity_tables.py` | 生成 FM/EGS 表（`mod_tables.h`、`egs_inc_rom.v`、RTL `*.mem`） |
| `gen_fm_packed_roms.py` | 生成 FPGA FM 侧 packed ROM 初始化文件（`*.mem`） |

## 典型命令（在本目录的上一级执行）

```powershell
# 只校验 M1 输入与已嵌入网表是否一致（不需要 license）
python tools/regenerate_m1.py --check
# 只改 M1 固件：Keil 编译 → 导出 BIN → 刷新 ITCM → 重生成 M1 IP
python tools/build.py --mcu
# 改 RTL 或 M1 后重建位流
python -u tools/build.py --fpga
# 布局布线后从实际 PNR 网表核对 ITCM
python tools/verify_itcm_netlist.py fpga/impl/pnr/tang_sd_fat32.vo mcu/project/apb_sd_host/mdk_v5/Objects/tang_sd_fat32.bin --report build/itcm_check.json
```

## M1 重生成注意事项

1. 必须使用本目录的 `regenerate_m1.py`，并通过 `embed_itcm.py` 或 `build.py --mcu` 触发；
   只改写 `fpga/src/itcm/itcm0–3` 文本不会更新已预综合的 M1 网表。
2. 重生成需要 Gowin 安装目录内的 `ipcore/GOWIN_EMPU_M1/data` 和有效 license；脚本会现场改写
   `generate.prj` 的路径，`.ipc` 中的旧路径无需手工处理。
3. `build/` 为运行生成目录（构建日志、输入哈希、M1 重生成中间文件），不随包提供。
4. 改固件后应检查 64 KiB ITCM 余量，并在布局布线后用 `verify_itcm_netlist.py` 核对嵌入结果。
5. Keil 工程未配置 After-Make 命令，`build.py --mcu` 会自行调用 fromelf 导出 BIN。

## 再生成脚本的输入数据

`gen_fm_factory_banks.py`、`gen_fm_fidelity_tables.py` 需要 DX7 原厂 ROM 与 MSFA 参考源码，
这些数据不随本包提供；使用前放入源码根目录下的 `reference/` 对应子目录。
