#include "offline_workshop.h"
#include <cassert>
#include <cstdio>

static uint64_t query(GuestFn fn, uint64_t arg = 0, uint64_t size = 0, uint64_t folder = 0,
                      uint64_t capacity = 0, uint64_t timestamp = 0) {
    GuestRet result = fn(nullptr, 0, 0, arg, size, folder, capacity, timestamp,
                         {}, {}, {}, {}, {}, {}, {}, {});
    return result.rax_rdx[0];
}

int main(int argc, char **argv) {
    if (argc == 1) return (int)query(offline_ugc_count); // The helper hangs, so there are no items.
    assert(argc == 2);
    assert(query(offline_ugc_count) == 2);
    uint64_t ids[] = {0, 42};
    assert(query(offline_ugc_items, (uintptr_t)ids, 1) == 1);
    assert(ids[0] == 100 && ids[1] == 42);
    assert(query(offline_ugc_items, 0, 2) == 0);
    assert(query(offline_ugc_items, (uintptr_t)ids, 2) == 2 && ids[1] == 5000000000ULL);
    assert(query(offline_ugc_state, ids[1]) == 5);
    assert(query(offline_ugc_state, 404) == 0);

    char path[260] = "unchanged";
    uint64_t size = 0;
    uint32_t time = 0;
    auto info = [&](uint64_t id, size_t capacity) {
        return query(offline_ugc_install_info, id, (uintptr_t)&size, (uintptr_t)path, capacity, (uintptr_t)&time);
    };
    assert(!info(404, sizeof(path)));
    assert(!info(ids[1], strlen(argv[1])));
    assert(!strcmp(path, "unchanged") && !time && !size);
    assert(info(ids[1], strlen(argv[1]) + 1));
    assert(!strcmp(path, argv[1]) && size && time);
    assert(query(offline_ugc_install_info, ids[1], 0, (uintptr_t)path, sizeof(path)) == 1);
    assert(query(offline_ugc_install_info, ids[1], 0, 0, sizeof(path)) == 0);
    puts("Offline Workshop guest queries passed");
}
