# Android App（FPGA 音乐控制器）

Android 手机端应用（Kotlin + Jetpack Compose）：连接 ESP32-S3 的 SoftAP，扫描并控制 138K 音源主控，
发送 MIDI 曲目、调节通道与音量，接收并导出 PCM 录音。

本目录是 Android Studio / Gradle 工程根，`settings.gradle.kts` 位于本目录。

## 用 Android Studio 打开

1. Android Studio → Open → 选择本目录
2. Android SDK 由 Android Studio 自动配置（`compileSdk 37`、`minSdk 26`、`targetSdk 37`）；工程不保存
   本机 SDK 路径，换机后按 IDE 提示安装对应的 SDK Platform 即可
3. Gradle JDK 使用 Android Studio 自带的 JDK 25（`gradle/gradle-daemon-jvm.properties` 要求 toolchain 25）
4. 首次打开等待 Gradle Sync 完成；Gradle 9.6.0 由 wrapper 自动下载，AGP 9.4.1、Kotlin 2.2.10 的版本
   定义见 `gradle/libs.versions.toml`

## 构建

在工程根执行：

    gradlew.bat assembleDebug
    gradlew.bat testDebugUnitTest

- debug 构建使用 Gradle 默认 debug 签名，可直接安装到测试手机，不能作为应用商店发布包
- 正式发布需在 `app/build.gradle.kts` 中配置 release 签名；当前 release 构建只开启代码优化，未配置签名
- 命令行环境的 `JAVA_HOME` 需指向 JDK 25 或 Android Studio 自带的 JBR 25

## 目录

- `app/src/main/`：生产源码（36 个 Kotlin 文件）
  - `Controller.kt`、`MainActivity.kt`、`UserFacingErrors.kt`：界面状态与用户可见错误
  - `network/`：ESP HTTP API 客户端与协议模型
  - `midi/`：SMF 解析（FPM2/FPM3）、音源资源计划、CC 转换、通道控制
  - `audio/`：录音接收、前台服务与 WAV 导出
  - `device/`：设备发现与连接
  - `ui/`：Compose 页面、组件与主题
  - `res/`：图标、主题、网络安全配置等资源
- `app/src/test/`：18 个 JUnit 单元测试（MIDI 解析、CRC、录音文件与 WAV 头、错误文案等）
- `gradle/`、`gradlew`、`gradlew.bat`、`gradle.properties`：Gradle 9.6.0 wrapper 与版本目录
- `tools/`：可选的构建与验证脚本
  - `build-app.ps1`：命令行构建；`-Offline`、`-LocalCompiler` 为无网络时的兜底流程
    （需 `JAVA_HOME` 与 Android SDK，兜底编译还需 `KOTLIN_HOME`）
  - `verify_android_sources.py`、`verify_jvm_tests.py`：兜底流程中的源码编译与 JVM 测试
  - `candidate-build.init.gradle`、`verification-classpath.init.gradle`：构建目录重定向与类路径导出

## 单元测试说明

`SmfParserTest` 等测试会从测试工作目录逐级向上查找 `audio_library/midi`，读取真实 MIDI 曲目，
因此需要保留与本工程同级的 `../audio_library/midi` 测试样本；缺少该目录时相关测试会报
"Could not locate required MIDI asset"。测试其余部分只依赖 JUnit 与 Gradle 缓存。

## 相关工程

- ESP32-S3 固件：`../esp32_firmware/`
- 音频资源库：`../audio_library/`（MIDI 样本与协议定义）
