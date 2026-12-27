#ifndef HTTP_API_H
#define HTTP_API_H

#include "esp_err.h"

/* 注册设备信息与文件上传接口；启动时调用一次。 */
esp_err_t http_api_start(void);

#endif
