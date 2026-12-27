#include <string.h>
#include <stdio.h>

#include "esp_event.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "esp_netif.h"
#include "esp_wifi.h"

#include "app_config.h"
#include "wifi_ap.h"

static const char *TAG = "WIFI_AP";
static char device_id[13];
static char device_name[33];
const char *wifi_ap_device_id(void) { return device_id; }
const char *wifi_ap_device_name(void) { return device_name; }

_Static_assert(sizeof(APP_WIFI_SSID) > 1 && sizeof(APP_WIFI_SSID) <= 33,
               "Wi-Fi SSID must contain 1 to 32 bytes");
_Static_assert(sizeof(APP_WIFI_PASSWORD) >= 9 && sizeof(APP_WIFI_PASSWORD) <= 64,
               "WPA2 password must contain 8 to 63 bytes");

static void wifi_event_handler(void *arg, esp_event_base_t event_base,
                               int32_t event_id, void *event_data)
{
    if (event_id == WIFI_EVENT_AP_STACONNECTED) {
        const wifi_event_ap_staconnected_t *event = event_data;
        ESP_LOGI(TAG, "Phone connected, AID=%d", event->aid);
    } else if (event_id == WIFI_EVENT_AP_STADISCONNECTED) {
        const wifi_event_ap_stadisconnected_t *event = event_data;
        ESP_LOGI(TAG, "Phone disconnected, AID=%d", event->aid);
    }
}

void wifi_ap_init(void)
{
    uint8_t mac[6];
    ESP_ERROR_CHECK(esp_read_mac(mac, ESP_MAC_WIFI_SOFTAP));
    snprintf(device_id, sizeof(device_id), "%02X%02X%02X%02X%02X%02X",
             mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
    snprintf(device_name, sizeof(device_name), "FPGA_DEVICE_%s", device_id);
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    esp_netif_create_default_wifi_ap();

    wifi_init_config_t config = WIFI_INIT_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_wifi_init(&config));
    ESP_ERROR_CHECK(esp_event_handler_instance_register(
        WIFI_EVENT, ESP_EVENT_ANY_ID, wifi_event_handler, NULL, NULL));

    wifi_config_t wifi_config = {
        .ap = {
            .channel = APP_WIFI_CHANNEL,
            .max_connection = APP_WIFI_MAX_CONNECTIONS,
            .authmode = WIFI_AUTH_WPA2_PSK,
        },
    };
    memcpy(wifi_config.ap.ssid, device_name, strlen(device_name));
    wifi_config.ap.ssid_len = strlen(device_name);
    memcpy(wifi_config.ap.password, APP_WIFI_PASSWORD, sizeof(APP_WIFI_PASSWORD));

    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_AP));
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_AP, &wifi_config));
    ESP_ERROR_CHECK(esp_wifi_start());

    ESP_LOGI(TAG, "SoftAP started, SSID: %s", device_name);
    ESP_LOGI(TAG, "IP: 192.168.4.1, Max STA: %d", APP_WIFI_MAX_CONNECTIONS);
}
