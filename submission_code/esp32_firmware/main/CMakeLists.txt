idf_component_register(
    SRCS "main.c" "wifi_ap.c" "http_api.c" "fpga_uart.c"
         "music_format.c" "music_player.c" "resource_plan_parse.c" "audio_capture.c" "audio_transport.c"
    INCLUDE_DIRS "."
    PRIV_REQUIRES esp_wifi esp_event esp_netif esp_http_server nvs_flash
                  esp_driver_uart esp_driver_gpio esp_driver_i2s esp_timer
                  esp_hw_support heap freertos log lwip
)
