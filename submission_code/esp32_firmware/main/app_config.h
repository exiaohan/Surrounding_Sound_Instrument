#ifndef APP_CONFIG_H
#define APP_CONFIG_H

#include "driver/gpio.h"
#include "driver/uart.h"

/* 设备信息：由 GET /api/info 返回，设备名称默认跟随热点名称。 */
#define APP_DEVICE_ID                 "001"
#define APP_DEVICE_NAME               APP_WIFI_SSID
#define APP_PROTOCOL_VERSION          2

/* Wi-Fi SSID/password limits and the protocol single-client constraint. */
#define APP_WIFI_SSID                 "FPGA_DEVICE_001"
#define APP_WIFI_PASSWORD             "12345678"
#define APP_WIFI_CHANNEL              1
#define APP_WIFI_MAX_CONNECTIONS      1

/* V2 音乐容器最大文件及播放范围。 */
/* 2 MiB: the upload buffer becomes the song buffer (no copy), so the peak is the new and
 * the previous song (4 MiB) plus the 2 MiB recording ring, within the 8 MB PSRAM. */
#define APP_MAX_FILE_SIZE             (2 * 1024 * 1024)
#define APP_MUSIC_MAX_DURATION_US     (6ULL * 60ULL * 60ULL * 1000000ULL)
#define APP_PLAYER_COMMAND_TIMEOUT_MS 5000
#define APP_PLAYER_QUEUE_DEPTH        8
#define APP_PLAYER_TASK_STACK_SIZE    6144
#define APP_PLAYER_TASK_PRIORITY      6
#define APP_PLAYER_EVENT_WAKE_MS      20

/* FPGA 硬件固定要求：UART1，GPIO17/18，115200 8N1，无流控。
 * 以下端口、引脚及波特率不得当作性能优化参数修改。
 */
#define APP_FPGA_UART_NUM             UART_NUM_1
#define APP_FPGA_UART_TX_PIN          GPIO_NUM_17
#define APP_FPGA_UART_RX_PIN          GPIO_NUM_18
#define APP_FPGA_UART_BAUD_RATE       115200
#define APP_FPGA_UART_RX_BUFFER_SIZE  2048
#define APP_FPGA_UART_TX_BUFFER_SIZE  2048

/* 等待已入队数据发送完毕的超时，单位毫秒。 */
#define APP_FPGA_UART_TX_TIMEOUT_MS   60000

/* FPGA audio I2S contract: FPGA is master, ESP is slave RX; 44.1 kHz, 32-bit slots, PCM16. */
#define APP_AUDIO_BCLK_PIN             GPIO_NUM_4
#define APP_AUDIO_WS_PIN               GPIO_NUM_5
#define APP_AUDIO_DIN_PIN              GPIO_NUM_6
#define APP_AUDIO_SAMPLE_RATE_HZ       44100
#define APP_AUDIO_SAMPLE_BITS          16
#define APP_AUDIO_RX_WORD_BITS         32
#define APP_AUDIO_SLOT_BITS            32
#define APP_AUDIO_WS_WIDTH             32
#define APP_AUDIO_CHANNELS             2
#define APP_AUDIO_BCLK_HZ              2822400
#define APP_AUDIO_SLAVE_RX              1
#define APP_AUDIO_BIT_SHIFT             1
#define APP_AUDIO_WS_INVERT             0
#define APP_AUDIO_BCLK_INVERT           0

/* 后台 UART 任务：ESP-IDF 栈大小单位为字节。 */
#define APP_UART_WORKER_STACK_SIZE    4096
#define APP_UART_WORKER_PRIORITY      5

/* HTTP：收发超时单位为秒，栈大小单位为字节。 */
#define APP_HTTP_PORT                 80
#define APP_HTTP_STACK_SIZE           4096
#define APP_HTTP_RECV_TIMEOUT_SEC     5
#define APP_HTTP_SEND_TIMEOUT_SEC     5

/* 最多连续多少次 socket 接收超时才终止上传；默认约 15 秒无数据。
 * 与总接收时限共同限制慢速/停止发送的客户端。
 */
#define APP_HTTP_MAX_RECV_TIMEOUTS    3
#define APP_HTTP_UPLOAD_TIMEOUT_MS    120000
#define APP_UPLOAD_LOG_INTERVAL       (64 * 1024)

#if APP_WIFI_MAX_CONNECTIONS != 1 || APP_MAX_FILE_SIZE != 2097152
#error "V2 requires one Wi-Fi client and a 2097152-byte upload limit"
#endif
#if APP_FPGA_UART_BAUD_RATE != 115200
#error "FPGA requires a fixed 115200 baud rate"
#endif

_Static_assert(APP_FPGA_UART_NUM == UART_NUM_1 &&
               APP_FPGA_UART_TX_PIN == GPIO_NUM_17 &&
               APP_FPGA_UART_RX_PIN == GPIO_NUM_18,
               "FPGA requires UART1 TX GPIO17 / RX GPIO18");
_Static_assert(APP_HTTP_MAX_RECV_TIMEOUTS > 0 && APP_HTTP_UPLOAD_TIMEOUT_MS > 0,
               "Upload timeout limits must be positive");
_Static_assert(APP_AUDIO_BCLK_PIN != APP_AUDIO_WS_PIN &&
               APP_AUDIO_BCLK_PIN != APP_AUDIO_DIN_PIN &&
               APP_AUDIO_WS_PIN != APP_AUDIO_DIN_PIN,
               "Audio clock, WS and data pins must be distinct");
_Static_assert(APP_AUDIO_BCLK_HZ == APP_AUDIO_SAMPLE_RATE_HZ *
               APP_AUDIO_SLOT_BITS * APP_AUDIO_CHANNELS,
               "BCLK must equal sample rate times frame slot bits");
_Static_assert(APP_AUDIO_SAMPLE_BITS <= APP_AUDIO_RX_WORD_BITS &&
               APP_AUDIO_RX_WORD_BITS == APP_AUDIO_SLOT_BITS,
               "PCM valid bits must fit the RX word and slot");

#endif
