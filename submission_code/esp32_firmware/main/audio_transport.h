#ifndef AUDIO_TRANSPORT_H
#define AUDIO_TRANSPORT_H

#include "esp_err.h"
#include "esp_http_server.h"

/* Starts the independent PCM block pull server on TCP port 8081. */
esp_err_t audio_transport_start(void);

/* Control-service metadata handler for GET /api/v2/recordings/{id}. */
esp_err_t audio_transport_http_metadata(httpd_req_t *request,
                                        const char *recording_id);

#endif
