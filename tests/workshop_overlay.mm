// Exercise the actual overlay action without creating a game window.
#import "../metal/settings_mac.mm"

void bo3_win_get_physical_screen_size(int32_t *w, int32_t *h) {
    *w = 1920;
    *h = 1080;
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        Bo3OverlayController *overlay = [Bo3OverlayController new];
        [overlay ensurePanel];
        for (NSView *v in overlay.panel.contentView.subviews) {
            if ([v isKindOfClass:NSButton.class] && [[(NSButton *)v title] isEqual:@"Refresh Maps"]) {
                [(NSButton *)v performClick:nil];
                return 0;
            }
        }
        return 1;
    }
}
