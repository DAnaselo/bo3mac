// Native ARM64 Steam Workshop, Custom Maps & Mod Compatibility Layer for bo3mac.
//
// Engine hook targets, patch offsets, and the "Mac!" build-int probe follow
// upstream BO3MacFix (InvoxiPlayGames, LGPL-2.1); the clean-room native Havok
// navigation converter and Roulette callback fix are shared with BO3MacFix-mawlicious.
//
// Wraps lifted Core BO3 functions (emitted as orig_g_* via bo3_lift --wrap-va):
//   1. g_100e09aa9 (HKAI_InitMapData): converts Windows x64 Havok navigation packfiles
//      (NavMeshData / NavVolumeData) natively in-process into macOS .hkt files cached in
//      ~/Library/Application Support/bo3mac/Physics/ whenever a custom map (or the broken
//      cp_mi_cairo_infection2 stock map) lacks valid macOS Physics/*.hkt data.
//   2. g_101345b12 (DB_FindXAssetHeader): applies the exact-hash Roulette V2 optional
//      event-flag callback repair when loading ScriptParseTree (asset type 54).
//   3. g_100f16d9a (Com_GetBuildIntField): responds to the Mac compatibility probe
//      0x4D616321 ("Mac!") with 0x00000102 so Workshop mods detect native Mac support.
//   4. g_100e4a26c (load_workshop_texture): loads a custom map's previewimage.png (map menu, lobby) and
//      loadingimage.png (loading screen) through ImageIO.
//   5. g_100e48936 (workshop.json reader) and g_101407f6f (Lua string field setter): show a custom
//      map's whole description as plain text; the game keeps 255 bytes of it, Steam markup included.

#include "shim_helpers.h"
#include "codhavoktypes.h"
#include "nav_convert.h"
#include "script_fixes.h"
#include "workshop_media.h"
#include "workshop_text.h"

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

// Verify LP64 ARM64 struct layouts match the x86_64 guest binary layouts exactly.
_Static_assert(sizeof(NavMeshData) == 104, "NavMeshData size must match x86_64 guest");
_Static_assert(offsetof(NavMeshData, navMeshSettingsBufferSize) == 8, "NavMeshData layout");
_Static_assert(offsetof(NavMeshData, navMeshSettingsBuffer) == 16, "NavMeshData layout");
_Static_assert(offsetof(NavMeshData, mediatorBuffer) == 64, "NavMeshData layout");
_Static_assert(sizeof(NavVolumeData) == 72, "NavVolumeData size must match x86_64 guest");
_Static_assert(offsetof(NavVolumeData, smallNavVolumeSettingsBuffer) == 16, "NavVolumeData layout");

typedef struct Bo3ScriptParseTree {
    const char *name;
    int32_t     length;
    int32_t     padding;
    void       *buffer;
} Bo3ScriptParseTree;

_Static_assert(sizeof(Bo3ScriptParseTree) == 24 &&
               offsetof(Bo3ScriptParseTree, length) == 8 &&
               offsetof(Bo3ScriptParseTree, buffer) == 16,
               "ScriptParseTree layout must match x86_64 guest");

// Original lifted Core BO3 functions emitted as @orig_g_* by bo3_lift --wrap-va.
extern GuestRet orig_g_100e09aa9(SHIM_PARAMS); // HKAI_InitMapData
extern GuestRet orig_g_101345b12(SHIM_PARAMS); // DB_FindXAssetHeader
extern GuestRet orig_g_100f16d9a(SHIM_PARAMS); // Com_GetBuildIntField
extern GuestRet orig_g_100e48936(SHIM_PARAMS); // void ReadWorkshopItem(bool maps, bool mods, uint64_t id)
extern GuestRet orig_g_101407f6f(SHIM_PARAMS); // void Lua_SetStringField(const char *key, const char *value, lua_State *)
extern GuestRet g_100e71e51(SHIM_PARAMS);      // Com_Error
extern GuestRet g_100e71737(SHIM_PARAMS);      // true in the frontend (assets live under maps/core/)
extern GuestRet g_100f97d97(SHIM_PARAMS);      // void CreateView(SRV **out, pixels, width, height, pitch, DXGI format)
extern GuestRet g_100f97d69(SHIM_PARAMS);      // void ReleaseView(SRV **)
extern GuestRet g_10126dd76(SHIM_PARAMS);      // void CountViewReference(SRV *, uint32_t category): memory statistics

void bo3_resolve_path(const char *win_path, char *out, size_t out_sz); // shim_aspyr_win32.c

// Guest global: sSessionModeState at 0x106939a14 (low 4 bits = game mode).
#define BO3_VA_SESSION_MODE_STATE 0x106939a14ULL
// Guest char[0x104]: absolute Assets path, stored at startup. HKAI_InitMapData opens Physics/ below it.
#define BO3_VA_BASE_PATH 0x104ae9c00ULL

static const char *bo3_gamemode_string(GuestContext *ctx, uint64_t rsp) {
    uint64_t call_sp = ((rsp - 128) & ~15ULL) - 8;
    *(uint64_t *)(uintptr_t)call_sp = 0;
    GuestRet frontend = g_100e71737(ctx, call_sp, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL,
                                    guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(),
                                    guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero());
    if (frontend.rax_rdx[0] & 0xFFu) return "core";
    uint32_t bits = *(const volatile uint32_t *)(uintptr_t)BO3_VA_SESSION_MODE_STATE;
    switch (bits & 0xFu) {
        case 0: return "zm";
        case 1: return "mp";
        case 2: return "cp";
        default: return "core";
    }
}

int bo3_workshop_physics_dir(char *out, size_t out_sz) {
    if (!out || out_sz == 0) return 0;
    const char *override = getenv("BO3MAC_PHYSICS_DIR");
    int n = 0;
    if (override && override[0]) {
        n = snprintf(out, out_sz, "%s", override);
    } else {
        const char *home = getenv("HOME");
        if (!home || !home[0]) home = "/tmp";
        n = snprintf(out, out_sz, "%s/Library/Application Support/bo3mac/Physics", home);
    }
    return (n > 0 && (size_t)n < out_sz) ? 1 : 0;
}

static int bo3_mkdir_p_physics(const char *dir) {
    if (!dir || !dir[0]) return 0;
    char tmp[PATH_MAX];
    if (strlcpy(tmp, dir, sizeof(tmp)) >= sizeof(tmp)) return 0;
    size_t len = strlen(tmp);
    while (len > 1 && tmp[len - 1] == '/') tmp[--len] = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return 0;
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return 0;
    return 1;
}

static void bo3_call_com_error(GuestContext *ctx, uint64_t rsp, int line, const char *msg) {
    uint64_t call_sp = ((rsp - 128) & ~15ULL) - 8;
    *(uint64_t *)(uintptr_t)call_sp = 0;
    static const char kFile[] = "workshop_mac.c";
    static const char kFmt[] = "%s";
    ctx->gpr[0] = 0; // SysV ABI: AL = 0 vector arguments for variadic Com_Error
    (void)g_100e71e51(ctx, call_sp,
                      (uint64_t)(uintptr_t)kFile, (uint64_t)(uint32_t)line, 2ULL,
                      (uint64_t)(uintptr_t)kFmt, (uint64_t)(uintptr_t)msg, 0ULL,
                      guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(),
                      guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero());
}

static void *bo3_find_xasset_header(GuestContext *ctx, uint64_t rsp, int type, const char *name,
                                    int error_if_missing, int wait_time) {
    uint64_t call_sp = ((rsp - 128) & ~15ULL) - 8;
    *(uint64_t *)(uintptr_t)call_sp = 0;
    GuestRet r = orig_g_101345b12(
        ctx, call_sp,
        (uint64_t)(uint32_t)type,
        (uint64_t)(uintptr_t)name,
        (uint64_t)(uint32_t)(error_if_missing ? 1 : 0),
        (uint64_t)(uint32_t)wait_time,
        0ULL, 0ULL,
        guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(),
        guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero());
    return (void *)(uintptr_t)r.rax_rdx[0];
}

// Called before a fatal navigation error: give a stock file that could not be seen a moment ago
// up to a second to come back. A file that is really missing still ends in the error.
static bool bo3_stock_nav_recovered(const char *path, int first_errno) {
    for (int i = 0; i < 10; i++) {
        if (access(path, F_OK) == 0) {
            fprintf(stderr, "[workshop] '%s' is available again (was: %s)\n", path, strerror(first_errno));
            fflush(stderr);
            return true;
        }
        usleep(100000);
    }
    return false;
}

// 0x100e09aa9: HKAI_InitMapData(const char *mapname, char restart)
SHIM_DEF(g_100e09aa9) {
    const char *mapname = (const char *)(uintptr_t)rdi;
    if (!mapname || !mapname[0] || strlen(mapname) > 128 ||
        strspn(mapname, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") != strlen(mapname)) {
        bo3_call_com_error(ctx, rsp, __LINE__, "^7[^6bo3mac^7] Invalid navigation map name.");
        return ret_void();
    }

    // Look where the original will open the file. A relative path would depend on the working
    // directory, which any thread or system library can change for the whole process.
    const char *base = (const char *)(uintptr_t)BO3_VA_BASE_PATH;
    char stock_path[512];
    if (snprintf(stock_path, sizeof(stock_path), "%s%sPhysics/%s_navmesh.hkt",
                 base, base[0] ? "/" : "", mapname) >= (int)sizeof(stock_path)) {
        bo3_call_com_error(ctx, rsp, __LINE__, "^7[^6bo3mac^7] Navigation path is too long.");
        return ret_void();
    }

    bool force_convert = (strcmp(mapname, "cp_mi_cairo_infection2") == 0);
    int stock_errno = access(stock_path, F_OK) == 0 ? 0 : errno;
    if (stock_errno || force_convert) {
        const char *mode_str = bo3_gamemode_string(ctx, rsp);
        char asset_path[512];
        snprintf(asset_path, sizeof(asset_path), "maps/%s/%s_navmesh", mode_str, mapname);
        NavMeshData *mesh = (NavMeshData *)bo3_find_xasset_header(ctx, rsp, ASSET_TYPE_NAVMESH, asset_path, 1, -1);
        if (!mesh) {
            if (stock_errno && bo3_stock_nav_recovered(stock_path, stock_errno)) goto load;
            fprintf(stderr, "[workshop] No navigation data for '%s': no asset '%s'; '%s': %s\n", mapname, asset_path,
                    stock_path, stock_errno ? strerror(stock_errno) : "present, but must be converted");
            fflush(stderr);
            char err_msg[512];
            snprintf(err_msg, sizeof(err_msg),
                     "^7[^6bo3mac^7] Failed to load navigation data for '^2%s^7'.", mapname);
            bo3_call_com_error(ctx, rsp, __LINE__, err_msg);
            return ret_void();
        }
        snprintf(asset_path, sizeof(asset_path), "maps/%s/%s_navvolume", mode_str, mapname);
        NavVolumeData *volume = (NavVolumeData *)bo3_find_xasset_header(ctx, rsp, ASSET_TYPE_NAVVOLUME, asset_path, 0, -1);

        char physics_dir[PATH_MAX];
        char output_prefix[PATH_MAX];
        char conv_err[256];
        if (!bo3_workshop_physics_dir(physics_dir, sizeof(physics_dir)) ||
            snprintf(output_prefix, sizeof(output_prefix), "%s/%s", physics_dir, mapname) >= (int)sizeof(output_prefix)) {
            bo3_call_com_error(ctx, rsp, __LINE__, "^7[^6bo3mac^7] Navigation cache path is too long.");
            return ret_void();
        }

        if (!bo3_nav_cache_valid(output_prefix, mesh, volume)) {
            if (!bo3_mkdir_p_physics(physics_dir)) {
                char err_msg[512];
                snprintf(err_msg, sizeof(err_msg),
                         "^7[^6bo3mac^7] Could not create navigation cache: %s", strerror(errno));
                bo3_call_com_error(ctx, rsp, __LINE__, err_msg);
                return ret_void();
            }
            fprintf(stderr, "[workshop] Converting Havok navigation data for '%s' (native ARM64)...\n", mapname);
            fflush(stderr);
            if (!bo3_convert_nav(mesh, volume, output_prefix, conv_err, sizeof(conv_err))) {
                fprintf(stderr, "[workshop] Havok nav conversion failed for '%s': %s\n", mapname, conv_err);
                fflush(stderr);
                if (stock_errno && bo3_stock_nav_recovered(stock_path, stock_errno)) goto load;
                char err_msg[512];
                snprintf(err_msg, sizeof(err_msg),
                         "^7[^6bo3mac^7] Native navigation conversion failed for '^2%s^7': %s", mapname, conv_err);
                bo3_call_com_error(ctx, rsp, __LINE__, err_msg);
                return ret_void();
            }
            fprintf(stderr, "[workshop] Native Havok navigation conversion complete for '%s'\n", mapname);
            fflush(stderr);
        }
    }

load:
    return orig_g_100e09aa9(ctx, rsp, rdi, rsi, rdx, rcx, r8, r9,
                            xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7);
}

// 0x101345b12: DB_FindXAssetHeader(int type, char *name, bool errorIfMissing, int waitTime)
SHIM_DEF(g_101345b12) {
    GuestRet ret = orig_g_101345b12(ctx, rsp, rdi, rsi, rdx, rcx, r8, r9,
                                    xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7);
    if ((int32_t)rdi == 54 && ret.rax_rdx[0] != 0) {
        static pthread_mutex_t s_script_fix_mtx = PTHREAD_MUTEX_INITIALIZER;
        static int s_warned = 0;
        Bo3ScriptParseTree *script = (Bo3ScriptParseTree *)(uintptr_t)ret.rax_rdx[0];
        pthread_mutex_lock(&s_script_fix_mtx);
        int res = fix_roulette_callbacks(script->name, script->buffer,
                                         script->length > 0 ? (size_t)script->length : 0);
        if (res > 0) {
            fprintf(stderr, "[workshop] Patched One Barrier Roulette V2 optional event-flag checks\n");
            fflush(stderr);
        } else if (res < 0 && !s_warned) {
            fprintf(stderr, "[workshop] Roulette script revision unrecognized; callback fix skipped\n");
            fflush(stderr);
            s_warned = 1;
        }
        pthread_mutex_unlock(&s_script_fix_mtx);
    }
    return ret;
}

// 0x100f16d9a: Com_GetBuildIntField(int field)
SHIM_DEF(g_100f16d9a) {
    if ((uint32_t)rdi == 0x4D616321u) {
        SHIM_UNUSED_ALL();
        return ret_u64(0x00000102ULL);
    }
    return orig_g_100f16d9a(ctx, rsp, rdi, rsi, rdx, rcx, r8, r9,
                            xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7);
}

static GuestRet bo3_call(GuestFn fn, GuestContext *ctx, uint64_t rsp,
                         uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
    uint64_t call_sp = ((rsp - 128) & ~15ULL) - 8;
    *(uint64_t *)(uintptr_t)call_sp = 0;
    return fn(ctx, call_sp, a0, a1, a2, a3, a4, a5,
              guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(),
              guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero(), guest_xmm_zero());
}

// ---- Custom maps ----

// The game's list of custom maps: an int32 count, then the entries at +8. A rebuild clears it and
// adds the Workshop maps first; entries do not move afterwards.
#define BO3_VA_USERMAPS         0x103061440ULL
#define BO3_USERMAPS_MAX        128u
#define BO3_USERMAP_SIZE        0x4c8u
#define BO3_USERMAP_FOLDER_NAME 0x064u // char[0x20], such as "zm_example"; cut if longer
#define BO3_USERMAP_DESCRIPTION 0x0a4u // char[0x100]
#define BO3_USERMAP_FOLDER      0x3acu // char[0x104]
#define BO3_USERMAP_ID          0x4b8u // uint64_t, 0 for a map that is not from the Workshop

static uint8_t *bo3_usermap(uint32_t index) {
    return (uint8_t *)(uintptr_t)(BO3_VA_USERMAPS + 8 + (uint64_t)index * BO3_USERMAP_SIZE);
}

static uint32_t bo3_usermap_count(void) {
    return *(const uint32_t *)(uintptr_t)BO3_VA_USERMAPS;
}

// ---- Custom map icons ----

// The menu asks for the same icon again and again, and the game frees the old view just before it
// stores the new one, where its render thread could still be reading it. Holding a reference to the
// last few views answers both.
typedef struct Bo3WorkshopView {
    char            path[1024];
    struct timespec modified;
    off_t           size;
    void           *srv; // ID3D11ShaderResourceView *
    uint64_t        used;
} Bo3WorkshopView;

static Bo3WorkshopView g_views[4];
static uint64_t        g_view_uses;
static pthread_mutex_t g_views_lock = PTHREAD_MUTEX_INITIALIZER;

static void bo3_retain_view(GuestContext *ctx, uint64_t rsp, void *srv) {
    uint64_t view = (uint64_t)(uintptr_t)srv;
    uint64_t add_ref = (*(uint64_t **)srv)[1];
    (void)bo3_call(g_10126dd76, ctx, rsp, view, 0, 0, 0, 0, 0);
    (void)bo3_call(bo3_resolve(add_ref, ctx), ctx, rsp, view, 0, 0, 0, 0, 0);
}

static void *bo3_create_view(GuestContext *ctx, uint64_t rsp, const char *path) {
    uint32_t width = 0, height = 0;
    uint8_t *pixels = bo3_workshop_load_image(path, &width, &height);
    if (!pixels) {
        fprintf(stderr, "[workshop] Could not read image %s\n", path);
        return NULL;
    }
    void *srv = NULL;
    (void)bo3_call(g_100f97d97, ctx, rsp, (uint64_t)(uintptr_t)&srv, (uint64_t)(uintptr_t)pixels,
                   width, height, width * 4u, 88 /* DXGI_FORMAT_B8G8R8X8_UNORM */);
    free(pixels);
    return srv;
}

// The game knows a Workshop map by its number, but the lobby asks for the icon of "zm_example" and
// so gets the path of a local map, usermaps/zm_example//previewimage.png. Point that at the Workshop
// map with this folder name. Returns false if `path` is no such path or there is no such map.
static bool bo3_workshop_image_path(const char *path, char *out, size_t out_size) {
    const char *file = strrchr(path, '/');
    if (!file) return false;
    const char *end = file;
    while (end > path && end[-1] == '/') end--;
    const char *name = end;
    while (name > path && name[-1] != '/' && name[-1] != '\\') name--;
    static const char parent[] = "usermaps";
    const size_t parent_len = sizeof(parent) - 1;
    if (name == end || (size_t)(name - path) < parent_len + 1 ||
        strncasecmp(name - 1 - parent_len, parent, parent_len) != 0) return false;

    char wanted[0x20];
    snprintf(wanted, sizeof(wanted), "%.*s", (int)(end - name), name); // cut like the entry's
    uint32_t count = bo3_usermap_count();
    for (uint32_t i = 0; i < count && i < BO3_USERMAPS_MAX; i++) {
        const char *map = (const char *)bo3_usermap(i);
        uint64_t id;
        memcpy(&id, map + BO3_USERMAP_ID, sizeof(id));
        if (id != 0 && strncasecmp(map + BO3_USERMAP_FOLDER_NAME, wanted, sizeof(wanted)) == 0)
            return snprintf(out, out_size, "%.*s%s", 0x104, map + BO3_USERMAP_FOLDER, file) < (int)out_size;
    }
    return false;
}

// 0x100e4a26c: ID3D11ShaderResourceView *load_workshop_texture(const char *path)
// The caller owns one reference to the result, and shows black for NULL.
SHIM_DEF(g_100e4a26c) {
    (void)rsi; (void)rdx; (void)rcx; (void)r8; (void)r9;
    (void)xmm0; (void)xmm1; (void)xmm2; (void)xmm3; (void)xmm4; (void)xmm5; (void)xmm6; (void)xmm7;
    const char *asked = (const char *)(uintptr_t)rdi;
    char path[PATH_MAX], workshop[PATH_MAX];
    struct stat st;
    bo3_resolve_path(asked, path, sizeof(path));
    if (stat(path, &st) != 0) {
        if (!bo3_workshop_image_path(asked, workshop, sizeof(workshop))) return ret_ptr(NULL);
        bo3_resolve_path(workshop, path, sizeof(path));
        if (stat(path, &st) != 0) return ret_ptr(NULL);
    }
    if (!S_ISREG(st.st_mode)) return ret_ptr(NULL);

    pthread_mutex_lock(&g_views_lock);
    void *srv = NULL;
    Bo3WorkshopView *slot = &g_views[0];
    for (size_t i = 0; i < sizeof(g_views) / sizeof(g_views[0]); i++) {
        Bo3WorkshopView *v = &g_views[i];
        if (v->srv && v->size == st.st_size && v->modified.tv_sec == st.st_mtimespec.tv_sec &&
            v->modified.tv_nsec == st.st_mtimespec.tv_nsec && strcmp(v->path, path) == 0) {
            slot = v;
            srv = v->srv;
            break;
        }
        if (v->used < slot->used) slot = v;
    }
    if (!srv) {
        srv = bo3_create_view(ctx, rsp, path);
        if (srv && strlen(path) < sizeof(slot->path)) {
            if (slot->srv) (void)bo3_call(g_100f97d69, ctx, rsp, (uint64_t)(uintptr_t)&slot->srv, 0, 0, 0, 0, 0);
            strlcpy(slot->path, path, sizeof(slot->path));
            slot->modified = st.st_mtimespec;
            slot->size = st.st_size;
            slot->srv = srv;
        }
    }
    if (srv && slot->srv == srv) {
        slot->used = ++g_view_uses;
        bo3_retain_view(ctx, rsp, srv); // a new view's first reference goes to the slot, this one to the caller
    }
    pthread_mutex_unlock(&g_views_lock);
    return ret_ptr(srv);
}

// ---- Custom map descriptions ----

// The menu draws the whole text every frame, 84 bytes a letter out of a command list of 640 KB, and
// keeps every map's text in a 768 KB heap that crashes when full. These limits leave most of both free.
#define BO3_DESCRIPTION_MAX     2500u
#define BO3_DESCRIPTIONS_BUDGET (200u * 1024u)

static struct {
    uint64_t id;
    size_t   length;
    char     text[BO3_DESCRIPTION_MAX + 1];
} g_descriptions[BO3_USERMAPS_MAX];

static void bo3_import_description(uint32_t index) {
    uint8_t *map = bo3_usermap(index);
    char *shown = (char *)map + BO3_USERMAP_DESCRIPTION;
    char json[PATH_MAX], path[PATH_MAX], original[0x100];
    snprintf(json, sizeof(json), "%.*s/workshop.json", 0x104, (const char *)map + BO3_USERMAP_FOLDER);
    bo3_resolve_path(json, path, sizeof(path));
    strlcpy(original, shown, sizeof(original));

    // The game's reader accepts some files that Foundation does not; those keep the game's 255 bytes.
    char *whole = bo3_workshop_read_description(path);
    const char *source = whole ? whole : original;
    (void)bo3_workshop_plain_text(source, shown, sizeof(original));

    size_t others = 0;
    for (uint32_t i = 0; i < index; i++) others += g_descriptions[i].length + 1;
    size_t length = bo3_workshop_plain_text(source, g_descriptions[index].text, sizeof(g_descriptions[index].text));
    bool fits = others + length + 1 <= BO3_DESCRIPTIONS_BUDGET;
    g_descriptions[index].length = fits ? length : 0;
    memcpy(&g_descriptions[index].id, map + BO3_USERMAP_ID, sizeof(uint64_t));
    free(whole);
}

// 0x100e48936: void ReadWorkshopItem(bool maps, bool mods, uint64_t id), appends at most one entry
SHIM_DEF(g_100e48936) {
    uint32_t before = bo3_usermap_count();
    GuestRet ret = orig_g_100e48936(ctx, rsp, rdi, rsi, rdx, rcx, r8, r9,
                                    xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7);
    if (before < BO3_USERMAPS_MAX && bo3_usermap_count() == before + 1) bo3_import_description(before);
    return ret;
}

// 0x101407f6f: void Lua_SetStringField(const char *key, const char *value, lua_State *)
// Lua copies the value, so the menu gets the whole text in place of the entry's 255 bytes.
SHIM_DEF(g_101407f6f) {
    uint64_t offset = rsi - (BO3_VA_USERMAPS + 8 + BO3_USERMAP_DESCRIPTION);
    if (offset < (uint64_t)BO3_USERMAPS_MAX * BO3_USERMAP_SIZE && offset % BO3_USERMAP_SIZE == 0) {
        uint32_t index = (uint32_t)(offset / BO3_USERMAP_SIZE);
        uint64_t id;
        memcpy(&id, bo3_usermap(index) + BO3_USERMAP_ID, sizeof(id));
        if (id != 0 && id == g_descriptions[index].id && g_descriptions[index].length > 0)
            rsi = (uint64_t)(uintptr_t)g_descriptions[index].text;
    }
    return orig_g_101407f6f(ctx, rsp, rdi, rsi, rdx, rcx, r8, r9,
                            xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7);
}
