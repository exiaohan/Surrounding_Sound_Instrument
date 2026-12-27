#ifndef HOST_STRING_H
#define HOST_STRING_H
#include <stddef.h>
void *memcpy(void *destination, const void *source, size_t count);
void *memset(void *destination, int value, size_t count);
int strcmp(const char *left, const char *right);
size_t strnlen(const char *value, size_t maximum);
size_t strlen(const char *value);
char *strncat(char *destination, const char *source, size_t count);
int memcmp(const void *left, const void *right, size_t count);
#endif
