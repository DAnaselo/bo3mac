// Workshop previews and descriptions through ImageIO and Foundation. The game's own loader goes
// through Aspyr's Windows Imaging Component, whose functions report success without a result.
// See workshop_media.h.

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>

#include "workshop_media.h"

#include <algorithm>
#include <stdlib.h>
#include <string.h>

// Workshop files come from strangers: bound what one of them can make the game allocate.
static const size_t kMaxTextureSide = 4096;
static const size_t kMaxImagePixels = 8192u * 8192u;
static const unsigned long long kMaxJsonBytes = 1u << 20;

static uint8_t *draw_bgrx(CGImageRef image, size_t width, size_t height, bool scaled) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!srgb) return nullptr;
    uint8_t *pixels = (uint8_t *)calloc(height, width * 4);
    CGContextRef ctx = pixels ? CGBitmapContextCreate(pixels, width, height, 8, width * 4, srgb,
                                                      (CGBitmapInfo)kCGImageAlphaNoneSkipFirst |
                                                          kCGBitmapByteOrder32Little)
                              : nullptr;
    CGColorSpaceRelease(srgb);
    if (!ctx) {
        free(pixels);
        return nullptr;
    }
    CGContextSetInterpolationQuality(ctx, scaled ? kCGInterpolationHigh : kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), image);
    CGContextRelease(ctx);
    return pixels;
}

extern "C" uint8_t *bo3_workshop_load_image(const char *path, uint32_t *width, uint32_t *height) {
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
        if (!source) return nullptr;
        NSDictionary *options = @{(__bridge NSString *)kCGImageSourceShouldCache : @NO};
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (!image) return nullptr;

        size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
        uint8_t *pixels = nullptr;
        if (w > 0 && h > 0 && w <= kMaxImagePixels / h) {
            size_t side = std::max(w, h);
            bool scaled = side > kMaxTextureSide;
            if (scaled) {
                w = std::max<size_t>(1, w * kMaxTextureSide / side);
                h = std::max<size_t>(1, h * kMaxTextureSide / side);
            }
            pixels = draw_bgrx(image, w, h, scaled);
        }
        CGImageRelease(image);
        if (pixels) {
            *width = (uint32_t)w;
            *height = (uint32_t)h;
        }
        return pixels;
    }
}

extern "C" char *bo3_workshop_read_description(const char *json_path) {
    @autoreleasepool {
        NSString *path = [NSFileManager.defaultManager stringWithFileSystemRepresentation:json_path
                                                                                   length:strlen(json_path)];
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if (!attributes || attributes.fileSize > kMaxJsonBytes) return nullptr;
        NSData *data = [NSData dataWithContentsOfFile:path];
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) return nullptr;
        id text = json[@"Description"];
        const char *utf8 = [text isKindOfClass:NSString.class] ? [text UTF8String] : nullptr;
        return utf8 ? strdup(utf8) : nullptr;
    }
}
