#include <stdbool.h>
#include "freertos/FreeRTOS.h"
#include "esp_log.h"

#include "app_config.h"
#include "fpga_uart.h"

static const char *TAG = "FPGA_UART";
/* 启动初始化后，只有单个 UART worker 使用此驱动。 */
static bool uart_ready;

static esp_err_t install_uart(void)
{
    uart_config_t config = {
        .baud_rate = APP_FPGA_UART_BAUD_RATE,
        .data_bits = UART_DATA_8_BITS,
        .parity = UART_PARITY_DISABLE,
        .stop_bits = UART_STOP_BITS_1,
        .flow_ctrl = UART_HW_FLOWCTRL_DISABLE,
        .source_clk = UART_SCLK_DEFAULT,
    };
    esp_err_t ret = uart_driver_install(
        APP_FPGA_UART_NUM, APP_FPGA_UART_RX_BUFFER_SIZE,
        APP_FPGA_UART_TX_BUFFER_SIZE, 0, NULL, 0);
    if (ret != ESP_OK) {
        return ret;
    }
    /* v6.1 的 param_config 会重置 RX/TX FIFO；完成后才重新连接引脚。 */
    ret = uart_param_config(APP_FPGA_UART_NUM, &config);
    if (ret == ESP_OK) {
        ret = uart_set_pin(
            APP_FPGA_UART_NUM, APP_FPGA_UART_TX_PIN, APP_FPGA_UART_RX_PIN,
            UART_PIN_NO_CHANGE, UART_PIN_NO_CHANGE);
    }
    if (ret != ESP_OK) {
        ESP_ERROR_CHECK(uart_driver_delete(APP_FPGA_UART_NUM));
        return ret;
    }
    uart_ready = true;

    ESP_LOGI(TAG, "Initialized: TX=GPIO%d, RX=GPIO%d, baud=%d",
             APP_FPGA_UART_TX_PIN, APP_FPGA_UART_RX_PIN, APP_FPGA_UART_BAUD_RATE);
    return ESP_OK;
}

void fpga_uart_init(void)
{
    ESP_ERROR_CHECK(install_uart());
}

static void discard_failed_tx(void)
{
    uart_ready = false;
    /* uart_flush()/uart_flush_input() 只清 RX，不能清 TX。
     * 删除驱动断开引脚并释放旧 TX ring buffer；重新配置重置 FIFO。
     * 此时设备仍为 UART_SENDING，不允许另一个 worker 访问驱动。
     * 删除失败时不能证明 TX 已停止，必须 fail-fast，不能开放下一次上传。
     */
    ESP_ERROR_CHECK(uart_driver_delete(APP_FPGA_UART_NUM));
    esp_err_t ret = install_uart();
    if (ret != ESP_OK) {
        /* 旧驱动已删除，没有旧数据可继续发送。下一次任务可重试初始化。 */
        ESP_LOGE(TAG, "UART recovery failed: %s", esp_err_to_name(ret));
    } else {
        ESP_LOGW(TAG, "Failed UART TX discarded; driver reinitialized");
    }
}

static esp_err_t send_bytes_timeout(const uint8_t *data, size_t size,
                                    TickType_t timeout_ticks)
{
    if (data == NULL || size == 0 || size > APP_MAX_FILE_SIZE) {
        return ESP_ERR_INVALID_ARG;
    }
    if (!uart_ready) {
        esp_err_t ret = install_uart();
        if (ret != ESP_OK) {
            return ret;
        }
    }
    /* Debug level: SysEx is sent in 128-byte chunks from the player task, and
     * console output at 115200 would stall MIDI dispatch on every chunk. */
    if (size > 64) {
        ESP_LOGD(TAG, "Starting raw UART transmission: %u bytes", (unsigned int)size);
    }
    int written = uart_write_bytes(APP_FPGA_UART_NUM, data, size);
    if (written < 0 || (size_t)written != size) {
        ESP_LOGE(TAG, "UART write size mismatch: %d / %u",
                 written, (unsigned int)size);
        discard_failed_tx();
        return ESP_FAIL;
    }

    esp_err_t ret = uart_wait_tx_done(APP_FPGA_UART_NUM, timeout_ticks);
    if (ret != ESP_OK) {
        ESP_LOGE(TAG, "UART transmission timeout/error: %s", esp_err_to_name(ret));
        discard_failed_tx();
        return ret;
    }
    if (size > 64) ESP_LOGD(TAG, "Raw UART transmission completed");
    return ESP_OK;
}

esp_err_t fpga_uart_send_bytes(const uint8_t *data, size_t size)
{
    return send_bytes_timeout(data, size,
                              pdMS_TO_TICKS(APP_FPGA_UART_TX_TIMEOUT_MS));
}

esp_err_t fpga_uart_send_message(const uint8_t *message, size_t length)
{
    if (message == NULL || length == 0 || length > 3) {
        return ESP_ERR_INVALID_ARG;
    }
    /* A complete MIDI message takes under 0.3 ms at 115200 8N1. Keep failure
     * recovery bounded so pause/stop cannot wait for the legacy 60 s timeout. */
    return send_bytes_timeout(message, length, pdMS_TO_TICKS(20));
}

esp_err_t fpga_uart_send_sysex(const uint8_t *data, size_t size)
{
    enum { SYSEX_CHUNK_SIZE = 128 };
    if (data == NULL || size == 0 || size > APP_MAX_FILE_SIZE) return ESP_ERR_INVALID_ARG;
    size_t offset = 0;
    while (offset < size) {
        size_t chunk = size - offset;
        if (chunk > SYSEX_CHUNK_SIZE) chunk = SYSEX_CHUNK_SIZE;
        esp_err_t err = send_bytes_timeout(data + offset, chunk,
                                            pdMS_TO_TICKS(100));
        if (err != ESP_OK) return err;
        offset += chunk;
    }
    return ESP_OK;
}

esp_err_t fpga_uart_send_file(const uint8_t *data, size_t size)
{
    return fpga_uart_send_bytes(data, size);
}

esp_err_t fpga_uart_receive(uint8_t *data, size_t capacity, size_t *received,
                            uint32_t timeout_ms)
{
    if (data == NULL || capacity == 0 || received == NULL) return ESP_ERR_INVALID_ARG;
    *received = 0;
    if (!uart_ready) return ESP_ERR_INVALID_STATE;
    int n = uart_read_bytes(APP_FPGA_UART_NUM, data, capacity,
                            pdMS_TO_TICKS(timeout_ms));
    if (n < 0) return ESP_FAIL;
    *received = (size_t)n;
    return n == 0 ? ESP_ERR_TIMEOUT : ESP_OK;
}
