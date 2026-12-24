// Runs the custom map hooks of runtime/workshop_mac.c against stand-ins for the engine functions they
// call, with a map list at the game's real address. Built and run by test_workshop.py.

#include "shim_helpers.h"
#include "workshop_media.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

GuestRet g_100e4a26c(SHIM_PARAMS);
GuestRet g_100e48936(SHIM_PARAMS);
GuestRet g_101407f6f(SHIM_PARAMS);

static GuestContext g_ctx;
static _Alignas(16) uint8_t g_stack[64 * 1024];

static GuestRet call(GuestFn fn, uint64_t a0, uint64_t a1, uint64_t a2) {
    GuestXmm z = guest_xmm_zero();
    return fn(&g_ctx, (uint64_t)(uintptr_t)(g_stack + sizeof(g_stack) - 1024), a0, a1, a2, 0, 0, 0, z, z, z, z, z, z, z, z);
}

// ---- Views: COM references and the engine's own count must agree, and freed views are gone ----

typedef struct View { uint64_t *vtable; int refs, counted; uint32_t width; } View;
static uint64_t g_vtable[3] = { 0xF000, 0xF001, 0xF002 };
static View *g_live[64];
static int g_live_count, g_created, g_decoded;

static void view_release(View *v) {
    CHECK(v->refs > 0);
    if (--v->refs > 0) return;
    CHECK(v->counted == 0);
    for (int i = 0; i < g_live_count; i++)
        if (g_live[i] == v) g_live[i] = g_live[--g_live_count];
    free(v);
}
static GuestRet add_ref(SHIM_PARAMS) { SHIM_UNUSED_ALL(); ((View *)(uintptr_t)rdi)->refs++; return ret_void(); }
GuestFn bo3_resolve(uint64_t va, GuestContext *ctx) { (void)ctx; CHECK(va == g_vtable[1]); return add_ref; }

GuestRet g_100f97d97(SHIM_PARAMS) {
    SHIM_UNUSED_ALL();
    CHECK(rsp % 16 == 8 && r8 == rdx * 4 && r9 == 88 && rcx == 1);
    CHECK(*(const uint8_t *)(uintptr_t)rsi == 0xAB);
    View *v = calloc(1, sizeof(*v));
    *v = (View){ g_vtable, 1, 1, (uint32_t)rdx };
    g_live[g_live_count++] = v;
    g_created++;
    *(View **)(uintptr_t)rdi = v;
    return ret_void();
}
GuestRet g_10126dd76(SHIM_PARAMS) { SHIM_UNUSED_ALL(); CHECK(rsi == 0); ((View *)(uintptr_t)rdi)->counted++; return ret_void(); }
GuestRet g_100f97d69(SHIM_PARAMS) {
    SHIM_UNUSED_ALL();
    View *v = *(View **)(uintptr_t)rdi;
    if (v) { v->counted--; view_release(v); }
    return ret_void();
}

// A file's content stands for the image: its width, or 0 for one that cannot be decoded.
uint8_t *bo3_workshop_load_image(const char *path, uint32_t *w, uint32_t *h) {
    FILE *f = fopen(path, "r");
    CHECK(f && fscanf(f, "%u", w) == 1);
    fclose(f);
    *h = 1;
    g_decoded++;
    return *w ? memset(malloc(*w * 4), 0xAB, *w * 4) : NULL;
}
void bo3_resolve_path(const char *in, char *out, size_t n) { snprintf(out, n, "%s", in); }

static void write_file(const char *path, const char *text) {
    FILE *f = fopen(path, "w");
    CHECK(f && fputs(text, f) >= 0);
    fclose(f);
}
static View *load(const char *path) { return (View *)(uintptr_t)call(g_100e4a26c, (uint64_t)(uintptr_t)path, 0, 0).rax_rdx[0]; }

// What the game does with the result: it lets go of the shown view, then keeps the new one.
static View *g_shown;
static void show(const char *path) {
    View *v = load(path);
    if (g_shown) { g_shown->counted--; view_release(g_shown); }
    g_shown = v;
}

static void test_views(void) {
    char name[16], text[16];
    for (int i = 0; i < 8; i++) {
        snprintf(name, sizeof(name), "%d.png", i);
        snprintf(text, sizeof(text), "%d", 10 + i);
        write_file(name, text);
    }
    CHECK(load("missing.png") == NULL && load(".") == NULL && g_decoded == 0);
    write_file("bad.png", "0");
    CHECK(load("bad.png") == NULL && g_created == 0);

    show("0.png");
    CHECK(g_shown->width == 10 && g_shown->refs == 2 && g_shown->counted == 2);
    show("0.png"); // shown again: the same view, not decoded again
    CHECK(g_created == 1 && g_shown->refs == 2 && g_shown->counted == 2);

    for (int round = 0; round < 50; round++) {
        View *before = g_shown;
        snprintf(name, sizeof(name), "%d.png", rand() % 8);
        show(name);
        CHECK(g_shown->width == (uint32_t)(10 + name[0] - '0'));
        bool alive = false; // the view just let go of must outlive the switch
        for (int i = 0; i < g_live_count; i++) alive |= g_live[i] == before;
        CHECK(alive && g_live_count <= 4);
        for (int i = 0; i < g_live_count; i++) {
            CHECK(g_live[i]->refs == g_live[i]->counted);
            CHECK(g_live[i]->refs == (g_live[i] == g_shown ? 2 : 1));
        }
    }
    show("missing.png");
    CHECK(g_shown == NULL);
    show("0.png");
    write_file("0.png", "777"); // an updated map
    show("0.png");
    CHECK(g_shown->width == 777);
}

// ---- The game's list of custom maps ----

#define LIST 0x103061440ULL
typedef struct Entry {
    char title[0x64], folder_name[0x20], ugc_name[0x20], description[0x100], unused[0x208], folder[0x104];
    int32_t version, never_written;
    uint64_t id;
    uint32_t hash;
    int32_t kind;
} Entry;
_Static_assert(sizeof(Entry) == 0x4c8 && offsetof(Entry, description) == 0xa4 && offsetof(Entry, folder) == 0x3ac &&
               offsetof(Entry, id) == 0x4b8, "map entry layout");
static int32_t *const g_count = (int32_t *)LIST;
static Entry   *const g_maps = (Entry *)(LIST + 8);

// The lobby asks for a Workshop map's icon by folder name, as if it were a local map.
static void test_lobby_icons(void) {
    char cwd[1024], path[0x104];
    CHECK(getcwd(cwd, sizeof(cwd)));
    CHECK(mkdir("7", 0755) == 0 && mkdir("usermaps", 0755) == 0 && mkdir("usermaps/zm_local", 0755) == 0);
    write_file("7/previewimage.png", "70");
    write_file("usermaps/zm_local/previewimage.png", "71");
    *g_count = 4;
    strcpy(g_maps[0].folder_name, "zm_local"); // the same name as a local map, whose own icon wins
    g_maps[0].id = 5;
    strcpy(g_maps[1].folder_name, "zm_banana"); // without an id: not from the Workshop
    strcpy(g_maps[2].folder_name, "zm_banana");
    g_maps[2].id = 7;
    memcpy(g_maps[3].folder_name, "zm_a_name_that_is_too_long_for_the_entry", 31);
    g_maps[3].id = 8;
    CHECK(snprintf(g_maps[2].folder, sizeof(g_maps[2].folder), "%s/7", cwd) < (int)sizeof(g_maps[2].folder));
    strcpy(g_maps[3].folder, g_maps[2].folder);

    const struct { const char *path; uint32_t width; } cases[] = {
        { "usermaps/zm_banana//previewimage.png", 70 }, { "x\\UserMaps\\ZM_Banana//previewimage.png", 70 },
        { "usermaps/zm_a_name_that_is_too_long_for_the_entry//previewimage.png", 70 },
        { "usermaps/zm_local//previewimage.png", 71 }, { "usermaps/zm_banana//loadingimage.png", 0 },
        { "usermaps/zm_bananas//previewimage.png", 0 }, { "usermaps/zm_banan//previewimage.png", 0 },
        { "mods/zm_banana//previewimage.png", 0 }, { "usermaps//previewimage.png", 0 },
        { "zm_banana/previewimage.png", 0 }, { "/previewimage.png", 0 }, { "previewimage.png", 0 }, { "", 0 },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        snprintf(path, sizeof(path), "%s", cases[i].path);
        show(path);
        if ((g_shown ? g_shown->width : 0) != cases[i].width) {
            fprintf(stderr, "%s: %u, not %u\n", path, g_shown ? g_shown->width : 0, cases[i].width);
            exit(1);
        }
    }
    memset((void *)LIST, 0, 0x26410);
}

// ---- Descriptions ----

static const char *g_json; // the description in the item's workshop.json; NULL: Foundation cannot read it
static const char *g_engine_text;
static const char *g_lua_value;

char *bo3_workshop_read_description(const char *path) {
    CHECK(strcmp(path, "/content/311210/7/workshop.json") == 0);
    return g_json ? strdup(g_json) : NULL;
}
GuestRet orig_g_100e48936(SHIM_PARAMS) {
    SHIM_UNUSED_ALL();
    if (!(rdi & 1) || *g_count >= 128) return ret_void();
    Entry *e = &g_maps[(*g_count)++];
    snprintf(e->description, sizeof(e->description), "%s", g_engine_text ? g_engine_text : "");
    strcpy(e->folder, "/content/311210/7");
    e->id = rdx;
    return ret_void();
}
GuestRet orig_g_101407f6f(SHIM_PARAMS) { SHIM_UNUSED_ALL(); g_lua_value = (const char *)(uintptr_t)rsi; return ret_void(); }

static const char *lua_value(const void *value) {
    call(g_101407f6f, (uint64_t)(uintptr_t)"key", (uint64_t)(uintptr_t)value, 0);
    return g_lua_value;
}
static void add(const char *json, const char *engine, uint64_t id) {
    g_json = json;
    g_engine_text = engine;
    call(g_100e48936, 1, 0, id);
}

static void test_descriptions(void) {
    static char lengthy[9001];
    for (size_t i = 0; i < sizeof(lengthy) - 1; i++) lengthy[i] = i % 6 == 5 ? ' ' : 'a';

    add("[h1]Title[/h1]\r\ntext [{+x}]", "[h1]Title", 11);
    CHECK(strcmp(lua_value(g_maps[0].description), "Title\ntext [+x}]") == 0);
    CHECK(strcmp(g_maps[0].description, "Title\ntext [+x}]") == 0);

    add(lengthy, "aaaaa", 12);
    CHECK(strlen(g_maps[1].description) <= 255 && strlen(lua_value(g_maps[1].description)) > 2400);
    CHECK(strlen(lua_value(g_maps[1].description)) <= 2500);

    add(NULL, "[b]only the engine[/b] can read this \xc3", 13); // also cut inside a character
    CHECK(strcmp(lua_value(g_maps[2].description), "only the engine can read this") == 0);
    add("", "", 14);
    CHECK(strcmp(lua_value(g_maps[3].description), "") == 0);

    // Everything else passes through untouched.
    CHECK(lua_value(g_maps[1].title) == g_maps[1].title);
    CHECK(lua_value(g_maps[1].description + 1) == g_maps[1].description + 1);
    const char *past_the_end = (const char *)(uintptr_t)(LIST + 8 + 128 * sizeof(Entry) + 0xa4);
    CHECK(lua_value(past_the_end) == past_the_end);
    CHECK(lua_value(NULL) == NULL && lua_value("x")[0] == 'x');
    call(g_100e48936, 0, 1, 15); // a mod: no map was added
    CHECK(*g_count == 4);

    // Rebuilt with a local map where a Workshop map was: it must not inherit that map's text.
    memset((void *)LIST, 0, 0x26410);
    add("new", "new", 20);
    *g_count = 2;
    CHECK(strcmp(lua_value(g_maps[0].description), "new") == 0);
    CHECK(lua_value(g_maps[1].description) == g_maps[1].description);

    // A full list of long texts stays inside the menu's memory; the rest fall back to the short text.
    memset((void *)LIST, 0, 0x26410);
    for (uint64_t i = 0; i < 130; i++) add(lengthy, "aaaaa", 100 + i);
    CHECK(*g_count == 128);
    size_t total = 0;
    for (int i = 0; i < 128; i++) {
        const char *text = lua_value(g_maps[i].description);
        CHECK(strlen(text) > 200);
        if (text != g_maps[i].description) total += strlen(text) + 1;
    }
    CHECK(total > 190 * 1024 && total <= 200 * 1024);
    CHECK(lua_value(g_maps[0].description) != g_maps[0].description);
    CHECK(lua_value(g_maps[127].description) == g_maps[127].description);
}

// The other hooks in the file are not under test.
GuestRet orig_g_100e09aa9(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet orig_g_101345b12(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet orig_g_100f16d9a(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet g_100e71e51(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
GuestRet g_100e71737(SHIM_PARAMS) { SHIM_UNUSED_ALL(); abort(); }
int bo3_nav_cache_valid(const char *p, const void *m, const void *v) { (void)p; (void)m; (void)v; abort(); }
int bo3_convert_nav(const void *m, const void *v, const char *p, char *e, size_t n) { (void)m; (void)v; (void)p; (void)e; (void)n; abort(); }
int fix_roulette_callbacks(const char *n, void *d, size_t s) { (void)n; (void)d; (void)s; abort(); }

// Make the pages at LIST writable. macOS usually refuses other mappings there but always loads
// programs just below it, so there an array of this program covers it, as in loader/bo3_loader.c.
// That needs the program at its link address, without address randomisation.
#ifdef __APPLE__
#include <mach-o/dyld.h>
#include <spawn.h>
#define DISABLE_ASLR 0x0100 // _POSIX_SPAWN_DISABLE_ASLR, not in the public headers
extern char **environ;
static uint8_t g_window[64 * 1024 * 1024];

static void map_list(char **argv) {
    if (_dyld_get_image_vmaddr_slide(0) != 0) {
        CHECK(getenv("HOOKS_TEST_RESTARTED") == NULL);
        setenv("HOOKS_TEST_RESTARTED", "1", 1);
        posix_spawnattr_t attr;
        CHECK(posix_spawnattr_init(&attr) == 0);
        CHECK(posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETEXEC | DISABLE_ASLR) == 0);
        posix_spawn(NULL, argv[0], NULL, &attr, argv, environ); // returns only if it failed
        CHECK(!"restart without address randomisation");
    }
    uint64_t start = (uint64_t)(uintptr_t)g_window;
    CHECK(start <= LIST && LIST + 0x26410 <= start + sizeof(g_window));
}
#else
static void map_list(char **argv) {
    (void)argv;
    void *page = mmap((void *)0x103060000ULL, 0x30000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(page == (void *)0x103060000ULL);
}
#endif

int main(int argc, char **argv) {
    map_list(argv);
    CHECK(argc == 2 && chdir(argv[1]) == 0);
    test_views();
    test_lobby_icons();
    test_descriptions();
    return 0;
}
