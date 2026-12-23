// Read-only ISteamUGC008 queries for installed BO3 downloads, offline only.
#import <Foundation/Foundation.h>
#include "offline_workshop.h"
#include <algorithm>
#include <string>
#include <vector>

// Seconds. A scan takes a few at most, plus the spin-up of a sleeping external drive.
#ifndef WORKSHOP_TIMEOUT
#define WORKSHOP_TIMEOUT 60
#endif

namespace {
struct Item {
    uint64_t id, size;
    uint32_t updated;
    std::string path;
};

std::vector<Item> loadItems() {
    std::vector<Item> result;
    @autoreleasepool {
        NSString *helper = [NSBundle.mainBundle pathForResource:@"workshop" ofType:@"py"];
        if (!helper) helper = NSProcessInfo.processInfo.environment[@"BO3MAC_WORKSHOP_HELPER"];
        if (!helper.isAbsolutePath) {
            fprintf(stderr, "[workshop] Offline inventory helper unavailable\n");
            return result;
        }
        // The loader runs in <game>/CoDBlkOps3.app/Contents/Assets.
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
        task.arguments = @[@"-I", @"-B", helper, @"../../..", @"installed"];
        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        NSError *error = nil;
        if (![task launchAndReturnError:&error]) {
            fprintf(stderr, "[workshop] %s\n", error.localizedDescription.UTF8String);
            return result;
        }
        // Read on another thread: a helper stuck on a dead volume may not even exit when killed.
        __block NSData *data = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            data = [pipe.fileHandleForReading readDataToEndOfFile];
            dispatch_semaphore_signal(done);
        });
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, WORKSHOP_TIMEOUT * NSEC_PER_SEC))) {
            fprintf(stderr, "[workshop] Offline inventory timed out after %d s\n", WORKSHOP_TIMEOUT);
            [task terminate];
            return result;
        }
        [task waitUntilExit];
        id rows = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
        if (task.terminationStatus || ![rows isKindOfClass:NSArray.class]) {
            fprintf(stderr, "[workshop] Offline inventory failed\n");
            return result;
        }
        for (NSDictionary *row in rows) {
            if (![row isKindOfClass:NSDictionary.class] ||
                ![row[@"id"] isKindOfClass:NSNumber.class] ||
                ![row[@"size"] isKindOfClass:NSNumber.class] ||
                ![row[@"updated"] isKindOfClass:NSNumber.class] ||
                ![row[@"path"] isKindOfClass:NSString.class] || ![row[@"path"] isAbsolutePath]) continue;
            // fileSystemRepresentation would decompose accents and outgrow the helper's length check.
            result.push_back({[row[@"id"] unsignedLongLongValue], [row[@"size"] unsignedLongLongValue],
                              [row[@"updated"] unsignedIntValue], [row[@"path"] UTF8String]});
        }
        fprintf(stderr, "[workshop] Offline Steam inventory: %zu installed items\n", result.size());
    }
    return result;
}

const std::vector<Item>& items() {
    // BO3 reads the count and IDs separately, then looks up each ID twice
    // (maps and mods). Keep one immutable snapshot for this game process.
    static const auto snapshot = loadItems();
    return snapshot;
}

const Item *lookup(uint64_t id) {
    for (const auto& item : items()) if (item.id == id) return &item;
    return nullptr;
}
}

SHIM_DEF(offline_ugc_count) {
    SHIM_UNUSED_ALL();
    return ret_u64(items().size());
}

SHIM_DEF(offline_ugc_items) {
    SHIM_UNUSED_ALL();
    auto *ids = reinterpret_cast<uint64_t *>(rsi);
    if (!ids) return ret_u64(0);
    const auto& snapshot = items();
    const size_t count = std::min<size_t>(snapshot.size(), (uint32_t)rdx);
    for (size_t i = 0; i < count; ++i) ids[i] = snapshot[i].id;
    return ret_u64(count);
}

SHIM_DEF(offline_ugc_state) {
    SHIM_UNUSED_ALL();
    constexpr unsigned subscribed = 1, installed = 4;
    return ret_u64(lookup(rsi) ? subscribed | installed : 0);
}

SHIM_DEF(offline_ugc_install_info) {
    SHIM_UNUSED_ALL();
    const Item *item = lookup(rsi);
    if (!item || !rcx || item->path.size() >= (uint32_t)r8) return ret_u64(0);
    memcpy((void *)rcx, item->path.c_str(), item->path.size() + 1);
    if (rdx) memcpy((void *)rdx, &item->size, sizeof(item->size));
    if (r9) memcpy((void *)r9, &item->updated, sizeof(item->updated));
    return ret_u64(1);
}
