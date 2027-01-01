// The little of SDL that Chocolate Doom's own files need when nothing is shown, played or typed (linux/doom/headless.c).
// SDL_mixer.h, SDL_endian.h, SDL_stdinc.h and SDL_filesystem.h just include this file. Little-endian processors only.
#ifndef SDL_H
#define SDL_H
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef uint8_t Uint8; typedef uint16_t Uint16; typedef uint32_t Uint32;
typedef union { int type; } SDL_Event;
#define SDL_LIL_ENDIAN 1234
#define SDL_BIG_ENDIAN 4321
#define SDL_BYTEORDER SDL_LIL_ENDIAN
#define SDL_SwapLE16(x) ((Uint16)(x))
#define SDL_SwapLE32(x) ((Uint32)(x))
#define SDL_SwapBE16(x) __builtin_bswap16(x)
#define SDL_SwapBE32(x) __builtin_bswap32(x)
#define SDL_qsort qsort
#define SDL_free free
#define SDL_GetPrefPath(org, app) strdup("/tmp/")
#define SDL_Quit() ((void)0)
#define SDL_MESSAGEBOX_ERROR 0
#define SDL_ShowSimpleMessageBox(flags, title, text, window) ((void)0)
#endif
