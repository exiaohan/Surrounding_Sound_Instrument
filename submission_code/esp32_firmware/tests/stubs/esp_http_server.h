#ifndef HOST_ESP_HTTP_SERVER_H
#define HOST_ESP_HTTP_SERVER_H
#include "esp_err.h"
typedef void *httpd_handle_t;
esp_err_t httpd_stop(httpd_handle_t server);
#endif
