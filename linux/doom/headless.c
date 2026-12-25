// Chocolate Doom without a screen, sound or keyboard, to measure a processor: linux/doom/doom.sh
//
// Each frame is drawn as always (320 x 200, 8 bits) and then converted with the palette to 32 bits per pixel in a frame buffer in RAM,
// as it would be for a display. FRAMES=<n>: stop after so many frames. LOG=<n>: a line every n frames. PICTURE=<file>: the last one, as PPM.
// Clock cycles: the `time` register counts them on our processor, whose time base is its clock. Instructions: `instret`, if Linux lets us.
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
#include "SDL.h"
#include "doomtype.h"
#include "d_loop.h"
#include "i_cdmus.h"
#include "i_input.h"
#include "i_joystick.h"
#include "i_sound.h"
#include "i_system.h"
#include "i_timer.h"
#include "i_video.h"
#include "net_sdl.h"
#include "tables.h"
#include "v_video.h"
#include "z_zone.h"

// ---- counters
static sigjmp_buf no_counter;
static void trap(int s) { (void)s; siglongjmp(no_counter, 1); }
static int have_instret;
static uint64_t cycles(void) {
#ifdef __riscv
    uint64_t v; __asm__ volatile("rdtime %0" : "=r"(v)); return v;
#else
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000000000ull + t.tv_nsec;
#endif
}
static uint64_t instructions(void) {
    uint64_t v = 0;
#ifdef __riscv
    if (have_instret) __asm__ volatile("rdinstret %0" : "=r"(v));
#endif
    return v;
}

// ---- picture
pixel_t *I_VideoBuffer;
boolean screenvisible = true, screensaver_mode = false;
int vanilla_keyboard_mapping = 1, usegamma, screen_width = SCREENWIDTH, screen_height = SCREENHEIGHT, fullscreen, aspect_ratio_correct,
    integer_scaling, vga_porch_flash, force_software_renderer, png_screenshots, usemouse;
char *video_driver = "", *window_position = "";
unsigned int joywait;
static uint32_t frame_buffer[SCREENWIDTH * SCREENHEIGHT], colour[256];

void I_InitGraphics(void) {
    I_VideoBuffer = Z_Malloc(SCREENWIDTH * SCREENHEIGHT, PU_STATIC, NULL);
    memset(I_VideoBuffer, 0, SCREENWIDTH * SCREENHEIGHT);
    V_RestoreBuffer();
    signal(SIGILL, trap);
    have_instret = 1;
    if (sigsetjmp(no_counter, 1)) have_instret = 0; else instructions();
    signal(SIGILL, SIG_DFL);
}
void I_SetPalette(byte *p) { for (int i = 0; i < 256; i++, p += 3) colour[i] = (uint32_t)p[0] << 16 | p[1] << 8 | p[2]; }
int I_GetPaletteIndex(int r, int g, int b) {
    int best = 0, d = 1 << 30;
    for (int i = 0; i < 256; i++) {
        int x = r - (colour[i] >> 16 & 255), y = g - (colour[i] >> 8 & 255), z = b - (colour[i] & 255), e = x * x + y * y + z * z;
        if (e < d) { d = e; best = i; }
    }
    return best;
}
static uint32_t picture_sum(void) {
    uint32_t h = 2166136261u;
    for (int i = 0; i < SCREENWIDTH * SCREENHEIGHT; i++) h = (h ^ frame_buffer[i]) * 16777619u;
    return h;
}
void I_FinishUpdate(void) {
    static int n, limit, every; static uint64_t c0, i0, cl, il;
    for (int i = 0; i < SCREENWIDTH * SCREENHEIGHT; i++) ((volatile uint32_t *)frame_buffer)[i] = colour[I_VideoBuffer[i]];
    uint64_t c = cycles(), k = instructions();
    if (!n++) {                                         // (the first frame isn't counted: it loads the level)
        c0 = cl = c; i0 = il = k;
        limit = getenv("FRAMES") ? atoi(getenv("FRAMES")) : 0; every = getenv("LOG") ? atoi(getenv("LOG")) : 0;
        return;
    }
    if (every && (n - 1) % every == 0) {
        printf("frame %d: %llu clocks, %llu instructions per frame\n", n - 1, (unsigned long long)(c - cl) / every, (unsigned long long)(k - il) / every);
        fflush(stdout); cl = cycles(); il = instructions();
    }
    if (n - 1 == limit) {
        printf("DOOM %d frames, %llu clocks, %llu instructions, picture %08x\n", limit, (unsigned long long)(c - c0), (unsigned long long)(k - i0), picture_sum());
        fflush(stdout);
        FILE *f = getenv("PICTURE") ? fopen(getenv("PICTURE"), "wb") : NULL;
        if (f) {
            fprintf(f, "P6 %d %d 255\n", SCREENWIDTH, SCREENHEIGHT);
            for (int i = 0; i < SCREENWIDTH * SCREENHEIGHT; i++) { putc(frame_buffer[i] >> 16, f); putc(frame_buffer[i] >> 8, f); putc(frame_buffer[i], f); }
            fclose(f);
        }
        _exit(0);
    }
}
void I_ReadScreen(pixel_t *s) { memcpy(s, I_VideoBuffer, SCREENWIDTH * SCREENHEIGHT); }
void I_GraphicsCheckCommandLine(void) {}
void I_ShutdownGraphics(void) {}
void I_UpdateNoBlit(void) {}
void I_SetWindowTitle(const char *t) { (void)t; }
void I_CheckIsScreensaver(void) {}
void I_SetGrabMouseCallback(grabmouse_callback_t f) { (void)f; }
void I_DisplayFPSDots(boolean on) { (void)on; }
void I_BindVideoVariables(void) {}
void I_InitWindowTitle(void) {}
void I_RegisterWindowIcon(const unsigned int *i, int w, int h) { (void)i; (void)w; (void)h; }
void I_InitWindowIcon(void) {}
void I_StartFrame(void) {}
void I_StartTic(void) {}
void I_EnableLoadingDisk(int x, int y) { (void)x; (void)y; }
void I_Endoom(byte *data) { (void)data; }

// ---- time
static uint64_t ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000ull + t.tv_nsec / 1000000; }
int I_GetTimeMS(void) { static uint64_t base; if (!base) base = ms(); return ms() - base; }
int I_GetTime(void) { return I_GetTimeMS() * (uint64_t)TICRATE / 1000; }
void I_Sleep(int t) { usleep(t * 1000); }
void I_WaitVBL(int n) { I_Sleep(n * 1000 / 70); }
void I_InitTimer(void) {}

// ---- no keyboard, mouse, joystick, network, sound
float mouse_acceleration = 2.0f; int mouse_threshold = 10;
void I_BindInputVariables(void) {}
void I_ReadMouse(void) {}
void I_StartTextInput(int a, int b, int c, int d) { (void)a; (void)b; (void)c; (void)d; }
void I_StopTextInput(void) {}
void I_InitJoystick(void) {}
void I_ShutdownJoystick(void) {}
void I_UpdateJoystick(void) {}
void I_BindJoystickVariables(void) {}
static boolean no(void) { return false; }
net_module_t net_sdl_module = { .InitClient = no, .InitServer = no };

int snd_sfxdevice, snd_musicdevice, snd_samplerate, snd_cachesize, snd_maxslicetime_ms, snd_pitchshift;
char *snd_musiccmd = "", *snd_dmxoption = "";
void I_InitSound(boolean p) { (void)p; }
void I_ShutdownSound(void) {}
int I_GetSfxLumpNum(sfxinfo_t *s) { (void)s; return 0; }
void I_UpdateSound(void) {}
void I_UpdateSoundParams(int c, int v, int s) { (void)c; (void)v; (void)s; }
int I_StartSound(sfxinfo_t *s, int c, int v, int p, int q) { (void)s; (void)c; (void)v; (void)p; (void)q; return 0; }
void I_StopSound(int c) { (void)c; }
boolean I_SoundIsPlaying(int c) { (void)c; return false; }
void I_PrecacheSounds(sfxinfo_t *s, int n) { (void)s; (void)n; }
void I_InitMusic(void) {}
void I_ShutdownMusic(void) {}
void I_SetMusicVolume(int v) { (void)v; }
void I_PauseSong(void) {}
void I_ResumeSong(void) {}
void *I_RegisterSong(void *d, int n) { (void)n; return d; }
void I_UnRegisterSong(void *h) { (void)h; }
void I_PlaySong(void *h, boolean l) { (void)h; (void)l; }
void I_StopSong(void) {}
boolean I_MusicIsPlaying(void) { return false; }
void I_BindSoundVariables(void) {}
void I_SetOPLDriverVer(opl_driver_ver_t v) { (void)v; }
int I_CDMusInit(void) { return -1; }
void NET_WaitForLaunch(void) {}
void NET_DedicatedServer(void) {}
void I_OPL_DevMessages(char *s, size_t n) { if (n) *s = 0; }
