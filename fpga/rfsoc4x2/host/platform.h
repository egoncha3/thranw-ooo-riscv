/* What rv64host.c needs from the machine it runs on: platform_arm.c on the board, linux/board_sim.cpp in simulation */
#ifndef PLATFORM_H
#define PLATFORM_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

uint32_t reg_rd(uint32_t off);                                  /* control registers (rv64_board_ctl.sv) */
void     reg_wr(uint32_t off, uint32_t v);
void     mem_rd(uint32_t addr, void *to, size_t n);             /* the processor's RAM, by its own addresses */
void     mem_wr(uint32_t addr, const void *from, size_t n);
void     idle(int busy);                                        /* nothing to do: wait a moment. busy: there was, just now */
int      wait_event(int net, double max);                        /* sleep until the processor raises its interrupt (1), a key or (net) a frame
                                                                   is there (2) or `max` seconds are over (0). -1: this machine has no interrupt */
int      mem_dma(int on);                                       /* big copies by a DMA engine from now on. 0: fine. Else it has said why not */
double   seconds(void);
uint64_t today(void);                                           /* the date: microseconds since 1970 */

int      key(void);                                             /* a byte typed, -1: none, -2: the user wants to leave */
void     put(const void *text, size_t n);                       /* console output of the processor */

int      net_open(const char *name);                            /* TAP interface; 0: fine */
int      net_rd(void *frame, size_t max);                       /* a frame from outside, 0: none */
void     net_wr(const void *frame, size_t n);

int      host_main(int argc, char **argv);

#ifdef __cplusplus
}
#endif
#endif
