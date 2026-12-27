#ifndef WIFI_AP_H
#define WIFI_AP_H

/* 初始化网络与事件循环并启动热点；启动时调用一次。 */
void wifi_ap_init(void);
const char *wifi_ap_device_id(void);
const char *wifi_ap_device_name(void);

#endif
