#ifndef SERIAL_COMMAND_H
#define SERIAL_COMMAND_H
#include <stdint.h>
typedef enum {
    CMD_NONE, CMD_INVALID, CMD_OVERFLOW, CMD_TOO_LONG,
    CMD_SELECT, CMD_VOLUME, CMD_UP, CMD_DOWN, CMD_PAUSE, CMD_RESUME,
    CMD_REPLAY, CMD_LIST, CMD_STATUS, CMD_HELP
} CommandKind;
typedef struct { CommandKind kind; uint32_t value; } PlayerCommand;
typedef struct { char line[48]; unsigned length; int discard; } CommandInput;
void serial_command_reset(CommandInput *input);
PlayerCommand serial_command_feed(CommandInput *input,int ch);
#endif
