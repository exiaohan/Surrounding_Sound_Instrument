#ifndef HOST_DRIVER_I2S_STD_H
#define HOST_DRIVER_I2S_STD_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"
#include "freertos/FreeRTOS.h"
typedef void *i2s_chan_handle_t;
typedef int i2s_port_t;
typedef int i2s_role_t;
typedef int i2s_data_bit_width_t;
typedef int i2s_slot_mode_t;
typedef int i2s_slot_bit_width_t;
typedef struct { int unused; } i2s_event_data_t;
typedef struct { unsigned dma_desc_num, dma_frame_num; } i2s_chan_config_t;
typedef struct { bool mclk_inv, bclk_inv, ws_inv; } i2s_invert_flags_t;
typedef struct { int mclk, bclk, ws, dout, din; i2s_invert_flags_t invert_flags; } i2s_gpio_config_t;
typedef struct { i2s_data_bit_width_t data_bit_width; i2s_slot_bit_width_t slot_bit_width; i2s_slot_mode_t slot_mode; int slot_mask; unsigned ws_width; bool ws_pol, bit_shift, left_align, big_endian, bit_order_lsb; } i2s_slot_config_t;
typedef struct { i2s_slot_config_t slot_cfg; i2s_gpio_config_t gpio_cfg; int clk_cfg; } i2s_std_config_t;
typedef struct { bool (*on_recv)(i2s_chan_handle_t, i2s_event_data_t *, void *); bool (*on_recv_q_ovf)(i2s_chan_handle_t, i2s_event_data_t *, void *); bool (*on_sent)(i2s_chan_handle_t, i2s_event_data_t *, void *); bool (*on_send_q_ovf)(i2s_chan_handle_t, i2s_event_data_t *, void *); } i2s_event_callbacks_t;
#define I2S_NUM_AUTO 0
#define I2S_ROLE_SLAVE 0
#define I2S_GPIO_UNUSED (-1)
#define I2S_SLOT_MODE_STEREO 2
#define I2S_STD_SLOT_BOTH 3
#define I2S_CHANNEL_DEFAULT_CONFIG(port, role) ((i2s_chan_config_t){0})
#define I2S_STD_CLK_DEFAULT_CONFIG(rate) (0)
#define I2S_STD_PHILIPS_SLOT_DEFAULT_CONFIG(bits, mode) ((i2s_slot_config_t){0})
esp_err_t i2s_new_channel(const i2s_chan_config_t *, i2s_chan_handle_t *, i2s_chan_handle_t *);
esp_err_t i2s_del_channel(i2s_chan_handle_t);
esp_err_t i2s_channel_init_std_mode(i2s_chan_handle_t, const i2s_std_config_t *);
esp_err_t i2s_channel_register_event_callback(i2s_chan_handle_t, const i2s_event_callbacks_t *, void *);
esp_err_t i2s_channel_enable(i2s_chan_handle_t);
esp_err_t i2s_channel_disable(i2s_chan_handle_t);
esp_err_t i2s_channel_read(i2s_chan_handle_t, void *, size_t, size_t *, uint32_t);
#endif
