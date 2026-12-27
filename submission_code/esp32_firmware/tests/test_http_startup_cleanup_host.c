#include <stdio.h>
#include <stdlib.h>

#include "esp_http_server.h"
#include "../main/http_startup_cleanup.h"

static esp_err_t stop_result;
static int stop_calls;
static int expect(int condition, const char *message)
{
    if (!condition) fprintf(stderr, "FAIL: %s\n", message);
    return condition;
}

esp_err_t httpd_stop(httpd_handle_t server)
{
    if (server == NULL) return ESP_ERR_INVALID_ARG;
    ++stop_calls;
    return stop_result;
}

int main(void)
{
    void *cache = malloc(sizeof(int));
    if (!cache) return 1;
    *(int *)cache = 17;
    void *server_token = (void *)1;
    httpd_handle_t server = server_token;

    stop_result = ESP_FAIL;
    if (!expect(http_startup_stop_and_release(&server, &cache) == ESP_FAIL,
                "stop failure propagates")) return 1;
    if (!expect(server == server_token && cache != NULL && *(int *)cache == 17,
                "live server and its cache remain owned after stop failure")) return 1;
    if (!expect(http_startup_stop_and_release(&server, &cache) == ESP_FAIL &&
                server == server_token && cache != NULL,
                "retry path cannot clear resources while stop keeps failing")) return 1;

    stop_result = ESP_OK;
    if (!expect(http_startup_stop_and_release(&server, &cache) == ESP_OK,
                "successful stop succeeds")) return 1;
    if (!expect(server == NULL && cache == NULL && stop_calls == 3,
                "successful stop clears handle and releases cache")) return 1;
    puts("PASS: production HTTP startup cleanup retains cache until server stops");
    return 0;
}
