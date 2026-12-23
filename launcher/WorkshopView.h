#import <Cocoa/Cocoa.h>

@interface WorkshopView : NSView
@property(nonatomic, copy) NSString *gamePath;
@property(nonatomic) BOOL playing;
@property(nonatomic, readonly) BOOL mutating;
- (void)refresh:(id)sender;
@end
