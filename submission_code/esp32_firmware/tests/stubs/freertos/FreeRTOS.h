#ifndef HOST_FREERTOS_H
#define HOST_FREERTOS_H
typedef int BaseType_t;
typedef unsigned TickType_t;
typedef int portMUX_TYPE;
#define portMUX_INITIALIZER_UNLOCKED 0
#define portENTER_CRITICAL(lock) ((void)(lock))
#define portEXIT_CRITICAL(lock) ((void)(lock))
#define portENTER_CRITICAL_ISR(lock) ((void)(lock))
#define portEXIT_CRITICAL_ISR(lock) ((void)(lock))
#define pdTRUE 1
#define pdPASS 1
#define portMAX_DELAY ((TickType_t)~0U)
#define pdMS_TO_TICKS(ms) ((TickType_t)(ms))
#endif
