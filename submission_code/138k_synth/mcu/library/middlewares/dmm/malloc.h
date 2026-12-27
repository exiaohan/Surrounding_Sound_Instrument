/*
 ******************************************************************************************
 * @file      malloc.h
 * @author    GowinSemicoductor
 * @device    Gowin_EMPU_M1
 * @brief     Dynamic memory management.
 ******************************************************************************************
 */

#ifndef __MALLOC_H__
#define __MALLOC_H__

/* Includes ------------------------------------------------------------------*/
#include "GOWIN_M1.h"


/* Definitions ---------------------------------------------------------------*/
#ifndef NULL
#define NULL 0
#endif

#define MEM_BLOCK_SIZE          8
#define MEM_MAX_SIZE            3296
#define MEM_ALLOC_TABLE_SIZE    MEM_MAX_SIZE/MEM_BLOCK_SIZE

struct _m_mallco_dev
{
  void (*init)(void);
  uint8_t (*perused)(void);
  uint8_t  *membase;
  uint8_t *memmap;
  uint8_t  memrdy;
};
extern struct _m_mallco_dev mallco_dev;

void mymemset(void *s,uint8_t c,uint32_t count);
void mymemcpy(void *des,void *src,uint32_t n);
int mymemcmp(void*des,void*src,uint32_t n);
void mem_init(void);
uint32_t mem_malloc(uint32_t size);
uint8_t mem_free(uint32_t offset);
uint8_t mem_perused(void);

void myfree(void *ptr);
void *mymalloc(uint32_t size);

#endif  /* __MALLOC_H__ */
