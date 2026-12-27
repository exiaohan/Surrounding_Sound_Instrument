#ifndef HOST_FREERTOS_TASK_H
#define HOST_FREERTOS_TASK_H
#include "FreeRTOS.h"
typedef void *TaskHandle_t;
BaseType_t xTaskCreate(void (*task)(void *), const char *name,
                       unsigned stack_size, void *arg, unsigned priority,
                       TaskHandle_t *out_task);
void vTaskDelay(TickType_t ticks);
#endif
