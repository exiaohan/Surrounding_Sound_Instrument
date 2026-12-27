#ifndef HTTP_STARTUP_CLEANUP_H
#define HTTP_STARTUP_CLEANUP_H

#include <stdlib.h>

#include "esp_http_server.h"

/* Release startup state only after the server confirms it has stopped. */
static inline esp_err_t http_startup_stop_and_release(httpd_handle_t *server,
                                                      void **cache)
{
    if (server == NULL || *server == NULL) return ESP_OK;
    esp_err_t ret = httpd_stop(*server);
    if (ret != ESP_OK) return ret;
    *server = NULL;
    if (cache != NULL && *cache != NULL) {
        free(*cache);
        *cache = NULL;
    }
    return ESP_OK;
}

#endif
