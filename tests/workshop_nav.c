// HKAI_InitMapData wrapper: when it loads the stock file, converts, or stops with an error.
// Links runtime/workshop_mac.c against stand-ins for the lifted game functions.
#include "shim_helpers.h"
#include "codhavoktypes.h"
#include <pthread.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern char **environ;
GuestRet g_100e09aa9(SHIM_PARAMS);
static int loads, converts, convert_ok, frontend, failed;
static char error[512], asset[128];
static const char *known_asset = "";
static NavMeshData mesh;
static char game_memory[0x7000000];

GuestRet orig_g_100e09aa9(SHIM_PARAMS) { SHIM_UNUSED_ALL(); loads++; return ret_void(); }
GuestRet orig_g_101345b12(SHIM_PARAMS) {
    SHIM_UNUSED_ALL();
    if (rdi != ASSET_TYPE_NAVMESH) return ret_u64(0);
    strlcpy(asset, (const char *)rsi, sizeof(asset));
    return ret_ptr(strcmp(asset, known_asset) ? NULL : &mesh);
}
GuestRet orig_g_100f16d9a(SHIM_PARAMS) { SHIM_UNUSED_ALL(); return ret_void(); }
GuestRet g_100e71e51(SHIM_PARAMS) { SHIM_UNUSED_ALL(); strlcpy(error, (const char *)r8, sizeof(error)); return ret_void(); }
GuestRet g_100e71737(SHIM_PARAMS) { SHIM_UNUSED_ALL(); return ret_u64((uint64_t)frontend); }
int bo3_nav_cache_valid(const char *p, const NavMeshData *m, const NavVolumeData *v) { (void)p; (void)m; (void)v; return 0; }
int bo3_convert_nav(const NavMeshData *m, const NavVolumeData *v, const char *p, char *e, size_t n) {
    (void)m; (void)v; (void)p; converts++; snprintf(e, n, "stand-in"); return convert_ok;
}
// The icon and description hooks in the same file; nothing here calls them (tests/workshop does).
GuestRet orig_g_100e48936(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet orig_g_101407f6f(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet g_100f97d97(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet g_100f97d69(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet g_10126dd76(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestFn bo3_resolve(uint64_t va, GuestContext *ctx) { (void)va; (void)ctx; abort(); }
void bo3_resolve_path(const char *in, char *out, size_t n) { (void)in; (void)out; (void)n; abort(); }
uint8_t *bo3_workshop_load_image(const char *p, uint32_t *w, uint32_t *h) { (void)p; (void)w; (void)h; abort(); }
char *bo3_workshop_read_description(const char *p) { (void)p; abort(); }
size_t bo3_workshop_plain_text(const char *s, char *d, size_t n) { (void)s; (void)d; (void)n; abort(); }

int fix_roulette_callbacks(const char *n, void *b, size_t l) { (void)n; (void)b; (void)l; return 0; }

static double seconds;
static void init(const char *map) {
    static _Alignas(16) char stack[4096];
    static GuestContext ctx;
    GuestXmm z = guest_xmm_zero();
    loads = converts = 0; error[0] = asset[0] = 0;
    double start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    g_100e09aa9(&ctx, (uint64_t)(stack + sizeof(stack)), (uint64_t)map, 0, 0, 0, 0, 0, z, z, z, z, z, z, z, z);
    seconds = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9 - start;
}
static void check(const char *what, int ok) {
    printf("%s %s (loads=%d converts=%d asset='%s' error='%s' %.2fs)\n", ok ? "ok  " : "FAIL", what, loads, converts, asset, error, seconds);
    failed |= !ok;
}
static void touch(const char *path) { FILE *f = fopen(path, "w"); if (f) fclose(f); }
static void *leave(void *dir) { return (void *)(intptr_t)chdir(dir); }
static void *later(void *path) { usleep(300000); touch(path); return NULL; }
static void *unlock(void *dir) { usleep(300000); chmod(dir, 0755); return NULL; }

int main(int argc, char **argv) {
    (void)argc;
    // The wrapper reads two game globals at their fixed addresses. As in bo3_loader, an array in
    // this program covers them once address randomization is off.
    if (!getenv("WORKSHOP_NAV_CHILD")) {
        setenv("WORKSHOP_NAV_CHILD", "1", 1);
        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETEXEC | 0x0100 /* _POSIX_SPAWN_DISABLE_ASLR */);
        posix_spawn(NULL, argv[0], NULL, &attr, argv, environ);
        return 2;
    }
    if ((uintptr_t)game_memory > 0x104ae9c00 || (uintptr_t)game_memory + sizeof(game_memory) < 0x106939a18) {
        puts("game globals are not covered");
        return 2;
    }
    char dir[] = "/private/tmp/bo3nav.XXXXXX";
    if (!mkdtemp(dir) || chdir(dir)) return 2;
    setenv("BO3MAC_PHYSICS_DIR", "cache", 1);
    strcpy((char *)0x104ae9c00, dir);
    mkdir("Physics", 0755);
    touch("Physics/core_frontend_navmesh.hkt"); touch("Physics/cp_mi_cairo_infection2_navmesh.hkt");
    pthread_t t;
    frontend = 1;
    init("core_frontend"); check("stock map loads its own file", loads == 1 && !converts && !error[0] && !asset[0]);
    pthread_create(&t, NULL, leave, "/"); pthread_join(t, NULL);
    init("core_frontend"); check("stock map loads after another thread changed the working directory", loads == 1 && !error[0]);
    if (chdir(dir)) return 2;
    unlink("Physics/core_frontend_navmesh.hkt");
    pthread_create(&t, NULL, later, "Physics/core_frontend_navmesh.hkt");
    init("core_frontend"); check("stock file that comes back is loaded", loads == 1 && !error[0]); pthread_join(t, NULL);
    chmod("Physics", 0);
    pthread_create(&t, NULL, unlock, "Physics");
    init("core_frontend"); check("passing error other than 'not found' is survived", loads == 1 && !error[0]); pthread_join(t, NULL);
    unlink("Physics/core_frontend_navmesh.hkt");
    init("core_frontend"); check("missing stock file is still an error", !loads && strstr(error, "Failed to load navigation data") && seconds < 10);
    check("frontend asset has the game's own name", !strcmp(asset, "maps/core/core_frontend_navmesh"));
    known_asset = "maps/core/core_frontend_navmesh"; convert_ok = 1;
    init("core_frontend"); check("frontend asset can replace the missing file", loads == 1 && converts == 1 && !error[0]);
    frontend = 0; known_asset = "maps/zm/zm_custom_navmesh";
    init("zm_custom"); check("Workshop map is converted at once", loads == 1 && converts == 1 && !error[0] && seconds < 0.9);
    convert_ok = 0;
    init("zm_custom"); check("failed Workshop conversion is an error", !loads && strstr(error, "conversion failed"));
    init("zm_other"); check("Workshop map without data is an error", !loads && !converts && strstr(error, "Failed to load"));
    *(char *)0x106939a14 = 2; convert_ok = 1; known_asset = "maps/cp/cp_mi_cairo_infection2_navmesh";
    init("cp_mi_cairo_infection2"); check("infection2 is still always converted", loads == 1 && converts == 1 && !error[0]);
    known_asset = "";
    init("cp_mi_cairo_infection2"); check("infection2 never falls back to its broken file", !loads && error[0]);
    unlink("Physics/cp_mi_cairo_infection2_navmesh.hkt"); rmdir("Physics"); rmdir("cache");
    if (chdir("/") == 0) rmdir(dir);
    return failed;
}
