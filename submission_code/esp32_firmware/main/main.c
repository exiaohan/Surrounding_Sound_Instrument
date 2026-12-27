#include "esp_heap_caps.h"
#include "esp_log.h"
#include "nvs_flash.h"

#include "fpga_uart.h"
#include "audio_capture.h"
#include "audio_transport.h"
#include "music_player.h"
#include "http_api.h"
#include "wifi_ap.h"

static const char *TAG = "APP";

static void init_nvs(void)
{
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES ||
        ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_ERROR_CHECK(nvs_flash_erase());
        ret = nvs_flash_init();
    }
    ESP_ERROR_CHECK(ret);
}

void app_main(void)
{
    init_nvs();
    fpga_uart_init();
    ESP_ERROR_CHECK(audio_capture_init());
    const music_player_audio_ops_t audio_ops = {
        .start = audio_capture_start,
        .pause = audio_capture_pause,
        .resume = audio_capture_resume,
        .finish = audio_capture_finish,
        .status = audio_capture_status,
    };
    ESP_ERROR_CHECK(music_player_init(&audio_ops, NULL));
    wifi_ap_init();
    ESP_ERROR_CHECK(http_api_start());
    ESP_ERROR_CHECK(audio_transport_start());

    ESP_LOGI(TAG, "Internal RAM free: %u bytes",
             (unsigned int)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    ESP_LOGI(TAG, "PSRAM free: %u bytes",
             (unsigned int)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
    ESP_LOGI(TAG, "System ready.");
}
