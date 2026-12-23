// Exercise the bundled helper and AppKit view against a disposable game directory.
#import "../launcher/WorkshopView.mm"
#include <cassert>

static void waitForScan(WorkshopView *view) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15];
    while ([[view valueForKey:@"busy"] boolValue] && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    assert(![[view valueForKey:@"busy"] boolValue]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 4);
        [NSApplication sharedApplication];
        assert([WorkshopID(@" 123 ") isEqual:@"123"]);
        assert([WorkshopID(@"https://steamcommunity.com/sharedfiles/filedetails/?id=456&x=2") isEqual:@"456"]);
        assert(!WorkshopID(@"https://example.com/?id=123"));
        assert(!WorkshopID(@"18446744073709551616"));
        assert(!WorkshopID(@"12?other"));
        WorkshopView *view = [[WorkshopView alloc] initWithFrame:NSMakeRect(0,0,500,515)];
        view.gamePath = @(argv[1]);
        waitForScan(view);
        NSTableView *table = [view valueForKey:@"table"];
        assert(table.numberOfRows == 0);
        assert(![[[view valueForKey:@"input"] cell] sendsActionOnEndEditing]);
        NSTextField *status = [view valueForKey:@"status"];
        assert([status.stringValue containsString:@"Folder not found"]); // SteamLibrary comes later.
        [view run:@"import" value:@(argv[2])];
        assert(view.mutating);
        waitForScan(view);
        assert(table.numberOfRows == 1);
        assert([view.selected[@"folder"] isEqual:@"zm_fixture"]);
        NSButton *toggle = [view valueForKey:@"toggle"];
        assert(toggle.enabled);
        // A failed change stays visible until the user acts.
        [view run:@"import" value:@(argv[2])];
        [view refresh:toggle];
        waitForScan(view);
        assert([status.stringValue containsString:@"already exists"]);
        [view refresh:toggle];
        waitForScan(view);
        assert([status.stringValue hasPrefix:@"1 items"]);
        view.playing = YES;
        assert(!toggle.enabled);
        [view run:@"disable" value:@"zm_fixture"];
        assert(!view.mutating);
        view.playing = NO;
        [view change:toggle];
        waitForScan(view);
        assert([view.selected[@"source"] isEqual:@"Disabled"]);
        [view change:toggle];
        waitForScan(view);
        assert([view.selected[@"source"] isEqual:@"Local"]);
        // Simulate a Steam download between scans in the disposable second library.
        NSString *home = NSProcessInfo.processInfo.environment[@"HOME"];
        NSString *item = [home stringByAppendingPathComponent:@"SteamLibrary/steamapps/workshop/content/311210/123"];
        assert([NSFileManager.defaultManager createDirectoryAtPath:item withIntermediateDirectories:YES
                                                       attributes:nil error:nil]);
        assert([@"fixture" writeToFile:[item stringByAppendingPathComponent:@"zm_download.ff"]
                            atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        NSBitmapImageRep *preview = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:1000
            pixelsHigh:500 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
            colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        assert([[preview representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
            writeToFile:[item stringByAppendingPathComponent:@"preview.png"] atomically:YES]);
        NSString *name = NSUUID.UUID.UUIDString;
        __block BOOL received = NO;
        NSDistributedNotificationCenter *center = NSDistributedNotificationCenter.defaultCenter;
        id token = [center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) { (void)note; received = YES; [view refresh:nil]; }];
        NSTask *sender = [NSTask new];
        sender.executableURL = [NSURL fileURLWithPath:@(argv[3])];
        sender.environment = @{@"BO3MAC_REFRESH_NAME": name, @"HOME": NSProcessInfo.processInfo.environment[@"HOME"]};
        assert([sender launchAndReturnError:nil]);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
        while (!received && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        [sender waitUntilExit];
        assert(sender.terminationStatus == 0 && received);
        [center removeObserver:token];
        waitForScan(view);
        assert(table.numberOfRows == 2);
        assert([view.selected[@"folder"] isEqual:@"zm_fixture"]);
        [table selectRowIndexes:[NSIndexSet indexSetWithIndex:1] byExtendingSelection:NO];
        assert([view.selected[@"item"] isEqual:@"123"] && !toggle.enabled);
        NSImageView *thumbnail = [view tableView:table viewForTableColumn:table.tableColumns[0] row:1].subviews[0];
        deadline = [NSDate dateWithTimeIntervalSinceNow:8];
        while (thumbnail.image.size.width != 104 && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        assert(NSEqualSizes(thumbnail.image.size, NSMakeSize(104, 52)));
        puts("Workshop view, bundled helper and cross-process overlay refresh passed");
    }
}
