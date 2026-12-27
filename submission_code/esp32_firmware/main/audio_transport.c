#include "audio_transport.h"

#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "audio_capture.h"
#include "http_startup_cleanup.h"
#include "esp_heap_caps.h"
#include "esp_http_server.h"
#include "esp_log.h"
#include "lwip/sockets.h"

#define AUDIO_STREAM_URI_PREFIX "/api/v2/recordings/"
#define AUDIO_STREAM_URI_SUFFIX "/stream"

static const char *TAG = "AUDIO_TRANSPORT";
static httpd_handle_t s_server;
static esp_err_t configure_socket(httpd_handle_t handle, int fd)
{
    (void)handle;
    int enabled = 1;
    return setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, sizeof(enabled)) == 0 ? ESP_OK : ESP_FAIL;
}

esp_err_t audio_transport_http_metadata(httpd_req_t *request,
                                        const char *recording_id)
{
    if (request == NULL || recording_id == NULL) return ESP_ERR_INVALID_ARG;
    audio_recording_metadata_t metadata;
    esp_err_t ret = audio_capture_get_metadata(recording_id, &metadata);
    if (ret == ESP_ERR_NOT_FOUND) {
        httpd_resp_set_status(request, "404 Not Found");
        return httpd_resp_send(request, "{\"error\":\"RECORDING_NOT_FOUND\"}",
                               HTTPD_RESP_USE_STRLEN);
    }
    if (ret != ESP_OK) {
        httpd_resp_set_status(request, "503 Service Unavailable");
        return httpd_resp_send(request, "{\"error\":\"RECORDING_BUSY\"}",
                               HTTPD_RESP_USE_STRLEN);
    }
    char json[512];
    int length = snprintf(json, sizeof(json),
        "{\"id\":\"%s\",\"state\":\"%s\",\"total_bytes\":%" PRIu64
        ",\"next_sequence\":%" PRIu64 ",\"first_sequence\":%" PRIu64
        ",\"crc32\":%" PRIu32 ",\"complete\":%s,\"finalized\":%s"
        ",\"sample_rate\":%u,\"sample_bits\":%u,\"channels\":%u"
        ",\"error\":\"%s\"}",
        metadata.id, audio_recording_state_name(metadata.state),
        metadata.total_bytes, metadata.next_sequence, metadata.first_sequence,
        metadata.crc32, metadata.complete ? "true" : "false",
        metadata.finalized ? "true" : "false",
        (unsigned)metadata.sample_rate, (unsigned)metadata.sample_bits,
        (unsigned)metadata.channels, metadata.error);
    if (length < 0 || (size_t)length >= sizeof(json)) return ESP_FAIL;
    httpd_resp_set_type(request, "application/json; charset=utf-8");
    return httpd_resp_send(request, json, length);
}

static esp_err_t send_status(httpd_req_t *request, const char *status)
{
    httpd_resp_set_status(request, status);
    httpd_resp_set_type(request, "text/plain; charset=utf-8");
    return httpd_resp_send(request, NULL, 0);
}

static esp_err_t stream_handler(httpd_req_t *request)
{
    char uri[160];
    size_t uri_len = strnlen(request->uri, sizeof(uri));
    if (uri_len == 0 || uri_len >= sizeof(uri)) {
        return send_status(request, "400 Bad Request");
    }
    memcpy(uri, request->uri, uri_len + 1);
    char *query_mark = strchr(uri, '?');
    if (query_mark != NULL) *query_mark = '\0';

    size_t prefix_len = strlen(AUDIO_STREAM_URI_PREFIX);
    size_t suffix_len = strlen(AUDIO_STREAM_URI_SUFFIX);
    size_t path_len = strlen(uri);
    if (path_len <= prefix_len + suffix_len ||
        strncmp(uri, AUDIO_STREAM_URI_PREFIX, prefix_len) != 0 ||
        strcmp(uri + path_len - suffix_len, AUDIO_STREAM_URI_SUFFIX) != 0) {
        return send_status(request, "404 Not Found");
    }
    size_t id_len = path_len - prefix_len - suffix_len;
    if (id_len == 0 || id_len >= AUDIO_RECORDING_ID_MAX ||
        memchr(uri + prefix_len, '/', id_len) != NULL) {
        return send_status(request, "404 Not Found");
    }
    char recording_id[AUDIO_RECORDING_ID_MAX];
    memcpy(recording_id, uri + prefix_len, id_len);
    recording_id[id_len] = '\0';

    char query[64];
    if (httpd_req_get_url_query_str(request, query, sizeof(query)) != ESP_OK) {
        return send_status(request, "400 Bad Request");
    }
    char sequence_text[24];
    if (httpd_query_key_value(query, "seq", sequence_text,
                              sizeof(sequence_text)) != ESP_OK ||
        sequence_text[0] == '\0' || sequence_text[0] == '-') {
        return send_status(request, "400 Bad Request");
    }
    errno = 0;
    char *end = NULL;
    unsigned long long parsed_sequence = strtoull(sequence_text, &end, 10);
    if (errno != 0 || end == sequence_text || *end != '\0') {
        return send_status(request, "400 Bad Request");
    }

    uint8_t max_blocks = 1;
    char blocks_text[8];
    if (httpd_query_key_value(query, "blocks", blocks_text,
                              sizeof(blocks_text)) == ESP_OK) {
        errno = 0;
        unsigned long parsed_blocks = strtoul(blocks_text, &end, 10);
        if (errno != 0 || end == blocks_text || *end != '\0' ||
            parsed_blocks < 1 || parsed_blocks > AUDIO_PCM_MAX_BATCH_BLOCKS) {
            return send_status(request, "400 Bad Request");
        }
        max_blocks = (uint8_t)parsed_blocks;
    }

    /* The 16 KiB network block must not depend on a large contiguous internal
     * heap allocation after Wi-Fi starts. Socket sends copy from this buffer,
     * so PSRAM is safe and keeps internal RAM available to the network stack. */
    size_t capacity = (size_t)max_blocks * AUDIO_PCM_BLOCK_BYTES;
    uint8_t *block = heap_caps_malloc(capacity,
                                      MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (block == NULL) return send_status(request, "503 Service Unavailable");
    audio_pcm_chunk_metadata_t metadata = {0};
    uint8_t block_count = 0;
    audio_chunk_result_t result = audio_capture_fetch_blocks(
        recording_id, (uint64_t)parsed_sequence, max_blocks, block, capacity,
        &metadata, &block_count);
    if (result == AUDIO_CHUNK_NOT_FOUND) {
        heap_caps_free(block);
        return send_status(request, "404 Not Found");
    }
    if (result == AUDIO_CHUNK_EXPIRED) {
        heap_caps_free(block);
        return send_status(request, "410 Gone");
    }
    if (result == AUDIO_CHUNK_INVALID) {
        heap_caps_free(block);
        return send_status(request, "400 Bad Request");
    }
    if (result == AUDIO_CHUNK_NOT_READY) {
        heap_caps_free(block);
        httpd_resp_set_status(request, "204 No Content");
        return httpd_resp_send(request, NULL, 0);
    }

    char sequence_header[24];
    char offset_header[24];
    char crc_header[16];
    char block_count_header[4];
    snprintf(sequence_header, sizeof(sequence_header), "%" PRIu64,
             metadata.sequence);
    snprintf(offset_header, sizeof(offset_header), "%" PRIu64, metadata.offset);
    snprintf(crc_header, sizeof(crc_header), "%" PRIu32, metadata.crc32);
    httpd_resp_set_type(request, "application/octet-stream");
    httpd_resp_set_hdr(request, "X-Sequence", sequence_header);
    httpd_resp_set_hdr(request, "X-Offset", offset_header);
    httpd_resp_set_hdr(request, "X-CRC32", crc_header);
    if (max_blocks > 1) {
        snprintf(block_count_header, sizeof(block_count_header), "%u",
                 (unsigned)block_count);
        httpd_resp_set_hdr(request, "X-Block-Count", block_count_header);
    }
    esp_err_t ret = httpd_resp_send(request, (const char *)block,
                                    (ssize_t)metadata.length);
    heap_caps_free(block);
    return ret;
}

esp_err_t audio_transport_start(void)
{
    if (s_server != NULL) return ESP_ERR_INVALID_STATE;
    httpd_config_t config = HTTPD_DEFAULT_CONFIG();
    config.server_port = 8081;
    config.ctrl_port = 32769;
    config.max_uri_handlers = 4;
    config.stack_size = 6144;
    config.lru_purge_enable = true;
    config.keep_alive_enable = true;
    config.open_fn = configure_socket;
    config.uri_match_fn = httpd_uri_match_wildcard;
    esp_err_t ret = httpd_start(&s_server, &config);
    if (ret != ESP_OK) return ret;

    httpd_uri_t stream_uri = {
        /* IDF's wildcard matcher accepts a wildcard only at the end. The
         * handler verifies the required /{id}/stream suffix itself. */
        .uri = "/api/v2/recordings/*",
        .method = HTTP_GET,
        .handler = stream_handler,
        .user_ctx = NULL,
    };
    ret = httpd_register_uri_handler(s_server, &stream_uri);
    if (ret != ESP_OK) {
        esp_err_t stop_ret = http_startup_stop_and_release(&s_server, NULL);
        if (stop_ret != ESP_OK) {
            ESP_LOGE(TAG, "Failed to stop partially registered audio server: %s",
                     esp_err_to_name(stop_ret));
        }
        return ret;
    }
    ESP_LOGI(TAG, "PCM stream server listening on TCP port 8081");
    return ESP_OK;
}
