#import "WorkshopView.h"
#import <ImageIO/ImageIO.h>

static NSString *WorkshopID(NSString *input) {
    NSString *value = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURLComponents *url = [NSURLComponents componentsWithString:value];
    if ([url.host.lowercaseString isEqual:@"steamcommunity.com"] &&
        ([url.path isEqual:@"/sharedfiles/filedetails/"] || [url.path isEqual:@"/sharedfiles/filedetails"] ||
         [url.path isEqual:@"/workshop/filedetails/"])) {
        for (NSURLQueryItem *item in url.queryItems)
            if ([item.name isEqual:@"id"]) { value = item.value; break; }
    }
    if (!value.length || [value rangeOfString:@"^[1-9][0-9]{0,19}$" options:NSRegularExpressionSearch].location == NSNotFound)
        return nil;
    if (value.length == 20 && [value compare:@"18446744073709551615"] == NSOrderedDescending) return nil;
    return value;
}

// Decode at twice the 52 pt thumbnail width. A small file can hold a huge image.
static NSImage *Thumbnail(NSString *path) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], nullptr);
    if (!source) return nil;
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @104});
    CFRelease(source);
    NSImage *result = image ? [[NSImage alloc] initWithCGImage:image size:NSZeroSize] : nil;
    CGImageRelease(image);
    return result;
}

@interface WorkshopView () <NSTableViewDelegate, NSTableViewDataSource>
@end

@implementation WorkshopView {
    NSTableView *_table;
    NSTextField *_input, *_status, *_detail;
    NSButton *_toggle, *_remove, *_import, *_reveal, *_steam;
    NSArray<NSDictionary *> *_rows;
    BOOL _busy, _rescan, _failed;
}

- (NSButton *)button:(NSString *)title action:(SEL)action frame:(NSRect)frame {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.frame = frame;
    [self addSubview:button];
    return button;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _input = [NSTextField textFieldWithString:@""];
    _input.placeholderString = @"Steam Workshop URL or item ID";
    _input.frame = NSMakeRect(20, 467, 311, 25);
    _input.target = self;
    _input.action = @selector(openSteam:);
    [_input.cell setSendsActionOnEndEditing:NO];
    [self addSubview:_input];
    [self button:@"Open in Steam" action:@selector(openSteam:) frame:NSMakeRect(336,464,146,30)];
    _status = [NSTextField labelWithString:@"Drop a map folder or ZIP below"];
    _status.frame = NSMakeRect(20,435,460,22);
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:_status];
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20,166,460,265)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    _table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"maps"];
    col.width = 435;
    [_table addTableColumn:col];
    _table.headerView = nil;
    _table.rowHeight = 52;
    _table.usesAlternatingRowBackgroundColors = YES;
    _table.delegate = self;
    _table.dataSource = self;
    [_table registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    scroll.documentView = _table;
    [self addSubview:scroll];
    _detail = [NSTextField wrappingLabelWithString:@""];
    _detail.frame = NSMakeRect(20,103,460,56);
    _detail.font = [NSFont systemFontOfSize:12];
    _detail.selectable = YES;
    [self addSubview:_detail];
    _import = [self button:@"Import…" action:@selector(pick:) frame:NSMakeRect(16,65,110,30)];
    [self button:@"Refresh" action:@selector(refresh:) frame:NSMakeRect(127,65,102,30)];
    _reveal = [self button:@"Finder" action:@selector(reveal:) frame:NSMakeRect(230,65,94,30)];
    _steam = [self button:@"Workshop page" action:@selector(openSteam:) frame:NSMakeRect(325,65,158,30)];
    _toggle = [self button:@"Disable" action:@selector(change:) frame:NSMakeRect(16,26,110,30)];
    _remove = [self button:@"Remove…" action:@selector(change:) frame:NSMakeRect(127,26,110,30)];
    [self button:@"Browse BO3 Workshop" action:@selector(browse:) frame:NSMakeRect(265,26,218,30)];
    [self updateControls];
    return self;
}

- (NSDictionary *)selected {
    NSInteger index = _table.selectedRow;
    return index >= 0 && (NSUInteger)index < _rows.count ? _rows[index] : nil;
}

- (void)updateControls {
    NSDictionary *r = self.selected;
    BOOL disabled = [r[@"source"] isEqual:@"Disabled"];
    BOOL local = [r[@"folder"] isEqual:[r[@"path"] lastPathComponent]] &&
                 ![r[@"source"] isEqual:@"Steam"] && ![r[@"warnings"] containsObject:@"Check folder layout"];
    _toggle.title = disabled ? @"Enable" : @"Disable";
    _toggle.enabled = _remove.enabled = local && !_busy && !_playing;
    _import.enabled = !_busy && !_playing && _gamePath.length;
    _reveal.enabled = r != nil;
    _steam.enabled = [r[@"item"] length] > 0;
    NSString *warnings = [r[@"warnings"] componentsJoinedByString:@" · "];
    _detail.stringValue = warnings.length ? warnings : (_playing ?
        @"Library refreshed. Restart BO3 to load new maps. Local changes are locked during play." :
        (r ? r[@"path"] : @"Drop one trusted map folder or ZIP into the list. For Steam maps, subscribe in Steam, wait for the download, then refresh."));
    _detail.toolTip = _detail.stringValue;
}

- (void)setPlaying:(BOOL)playing {
    _playing = playing;
    [self updateControls];
}

// A failed change stays visible until the user acts. Automatic scans must not replace it.
- (void)showStatus:(NSString *)text {
    if (!_failed) _status.stringValue = _status.toolTip = text;
}

- (void)run:(NSString *)command value:(NSString *)value {
    BOOL scan = [command isEqual:@"scan"];
    if (_busy) { if (scan) _rescan = YES; return; }
    if (_playing && !scan) return;
    _busy = YES;
    _mutating = !scan;
    if (!scan) _failed = NO;
    [self updateControls];
    [self showStatus:scan ? @"Scanning libraries…" : @"Updating local maps…"];
    NSString *game = _gamePath ?: @"";
    NSString *helper = [NSBundle.mainBundle pathForResource:@"workshop" ofType:@"py"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSTask *task = [NSTask new];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
        task.arguments = @[@"-IB", helper ?: @"", game, command, value ?: @""];
        NSPipe *pipe = [NSPipe pipe];
        task.standardOutput = pipe;
        NSError *error = nil;
        NSDictionary *result = nil;
        if (helper && [task launchAndReturnError:&error]) {
            NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
            [task waitUntilExit];
            result = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
            if (![result isKindOfClass:NSDictionary.class]) result = nil;
        }
        NSString *failure = result[@"error"] ?: (result[@"rows"] ? nil : error.localizedDescription ?: @"Workshop helper unavailable");
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_busy = self->_mutating = NO;
            if ([game isEqual:self->_gamePath]) {
                if (failure) {
                    [self showStatus:failure];
                    if (!scan) self->_failed = YES;
                    if (self.window && [command isEqual:@"import"]) {
                        NSAlert *alert = [NSAlert new];
                        alert.messageText = @"The map was not imported";
                        alert.informativeText = failure;
                        [alert beginSheetModalForWindow:self.window completionHandler:nil];
                    }
                } else {
                    NSMutableDictionary *old = [NSMutableDictionary dictionary];
                    for (NSDictionary *r in self->_rows) old[r[@"path"]] = r;
                    NSUInteger changed = 0;
                    NSString *selection = result[@"destination"] ?: self.selected[@"path"];
                    self->_rows = result[@"rows"];
                    [self->_table reloadData];
                    [self->_table deselectAll:nil];
                    for (NSUInteger i = 0; i < self->_rows.count; ++i) {
                        NSDictionary *r = self->_rows[i];
                        if (![old[r[@"path"]] isEqual:r]) ++changed;
                        if ([r[@"path"] isEqual:selection]) {
                            [self->_table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
                            [self->_table scrollRowToVisible:i];
                        }
                    }
                    [self showStatus:[command hasPrefix:@"remove"] ? @"Moved to .bo3mac-removed in the game folder" :
                        [NSString stringWithFormat:@"%lu items  ·  %lu new or updated  ·  %@",
                         (unsigned long)self->_rows.count, (unsigned long)changed,
                         [result[@"errors"] firstObject] ?: @"Drop a folder or ZIP"]];
                }
            }
            [self updateControls];
            if (self->_rescan) { self->_rescan = NO; [self refresh:nil]; }
        });
    });
}

- (void)setGamePath:(NSString *)path {
    if ([_gamePath isEqual:path]) return;
    _gamePath = [path copy];
    _failed = NO;
    _rows = @[];
    [_table reloadData];
    [self refresh:nil];
}

- (void)refresh:(id)sender {
    if (sender) _failed = NO; // The Refresh button, not an automatic scan.
    [self run:@"scan" value:nil];
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return _rows.count; }
- (void)tableViewSelectionDidChange:(NSNotification *)note { [self updateControls]; }

- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)col row:(NSInteger)i {
    NSDictionary *r = _rows[i];
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0,0,col.width,52)];
    NSImageView *thumbnail = [NSImageView imageViewWithImage:[NSImage imageNamed:NSImageNameFolder]];
    thumbnail.frame = NSMakeRect(4,4,52,44);
    [view addSubview:thumbnail];
    if ([r[@"preview"] length])
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSImage *image = Thumbnail(r[@"preview"]);
            if (image) dispatch_async(dispatch_get_main_queue(), ^{ thumbnail.image = image; });
        });
    NSTextField *name = [NSTextField labelWithString:r[@"name"]];
    name.font = [NSFont boldSystemFontOfSize:13];
    name.frame = NSMakeRect(64,26,362,20);
    name.lineBreakMode = NSLineBreakByTruncatingTail;
    [view addSubview:name];
    NSString *size = [NSByteCountFormatter stringFromByteCount:[r[@"size"] longLongValue] countStyle:NSByteCountFormatterCountStyleFile];
    NSString *info = [NSString stringWithFormat:@"%@  ·  %@  ·  %@%@", r[@"source"], r[@"kind"] ?: r[@"folder"] ?: @"Unknown",
                      size, [r[@"warnings"] count] ? @"  ·  ⚠" : @""];
    NSTextField *sub = [NSTextField labelWithString:info];
    sub.font = [NSFont systemFontOfSize:11];
    sub.frame = NSMakeRect(64,6,365,18);
    [view addSubview:sub];
    return view;
}

- (NSURL *)dropURL:(id<NSDraggingInfo>)info {
    NSArray *files = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    return files.count == 1 ? files.firstObject : nil;
}
- (NSDragOperation)tableView:(NSTableView *)table validateDrop:(id<NSDraggingInfo>)info
                  proposedRow:(NSInteger)row proposedDropOperation:(NSTableViewDropOperation)op {
    [table setDropRow:-1 dropOperation:NSTableViewDropOn];
    return _import.enabled && [self dropURL:info] ? NSDragOperationCopy : NSDragOperationNone;
}
- (BOOL)tableView:(NSTableView *)table acceptDrop:(id<NSDraggingInfo>)info row:(NSInteger)row
      dropOperation:(NSTableViewDropOperation)op {
    NSURL *url = [self dropURL:info];
    if (!_import.enabled || !url) return NO;
    [self run:@"import" value:url.path];
    return YES;
}
- (void)pick:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.prompt = @"Import";
    if ([panel runModal] == NSModalResponseOK) [self run:@"import" value:panel.URL.path];
}
- (void)change:(id)sender {
    NSDictionary *r = self.selected;
    BOOL disabled = [r[@"source"] isEqual:@"Disabled"];
    NSString *action = disabled ? @"enable" : @"disable";
    if (sender == _remove) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = [NSString stringWithFormat:@"Remove %@?", r[@"name"]];
        alert.informativeText = @"The local folder will move to .bo3mac-removed in your game directory. You can restore it in Finder.";
        [alert addButtonWithTitle:@"Cancel"];
        [alert addButtonWithTitle:@"Remove"];
        if ([alert runModal] != NSAlertSecondButtonReturn) return;
        action = disabled ? @"remove-disabled" : @"remove";
    }
    [self run:action value:[r[@"path"] lastPathComponent]];
}
- (void)reveal:(id)sender {
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:self.selected[@"path"]]]];
}
- (void)browse:(id)sender {
    [self openSteamPage:@"https://steamcommunity.com/app/311210/workshop/"];
}
- (void)openSteamPage:(NSString *)url {
    if (![NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[@"steam://openurl/" stringByAppendingString:url]]])
        [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}
- (void)openSteam:(id)sender {
    NSString *item = WorkshopID(sender == _steam ? self.selected[@"item"] : _input.stringValue);
    _failed = NO;
    if (!item) { [self showStatus:@"Enter a numeric item ID or a Steam Workshop link."]; return; }
    NSString *url = [@"https://steamcommunity.com/sharedfiles/filedetails/?id=" stringByAppendingString:item];
    [self openSteamPage:url];
}
@end
