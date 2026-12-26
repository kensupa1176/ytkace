#import "ClipPlayerFit.h"
#import "ClipRangePicker.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <string.h>

id YTKACESponsorActiveController(void);

// Less room than this shows nothing worth seeing: a phone on its side, or the
// sheet pulled all the way up.
static const CGFloat YTKACEClipFitLeast = 110.0;
static const CGFloat YTKACEClipFitGap = 6.0;
static const double YTKACEClipFitDuration = 0.3;

// The watch page has a small size for a tall video, which YouTube uses with its
// own panels. Returns what makes the player tall again.
static id YTKACEShrinkTallPlayer(UIViewController *player) {
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone ||
        !YTKACEYouTubeWatchExpanded() || YTKACEYouTubeWatchFullscreen()) return nil;
    SEL sizeSelector = NSSelectorFromString(@"playerViewSize");
    SEL shrink = NSSelectorFromString(@"compressPlayerHeightAnimated:");
    UIViewController *page = player;
    while (page != nil && ![page respondsToSelector:shrink]) page = page.parentViewController;
    if (![page respondsToSelector:sizeSelector]) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(page), "_flexyController");
    id flexy = ivar != NULL ? object_getIvar(page, ivar) : nil;
    if (![flexy respondsToSelector:NSSelectorFromString(@"resetPlayerHeightAnimated:")]) return nil;
    // A wider one would lose its top and bottom to the small size.
    const CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(page, sizeSelector);
    if (size.height <= size.width * 0.85) return nil;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(page, shrink, YES);
    return flexy;
}

// Where the player draws its picture, when that isn't all of the player. With a
// Short's comments open YouTube draws it in what's left above them.
static BOOL YTKACEPictureFrame(UIView *player, CGRect *frame) {
    Ivar ivar = class_getInstanceVariable(object_getClass(player), "_renderingViewCustomFrame");
    if (ivar == NULL || ![player respondsToSelector:
            NSSelectorFromString(@"setRenderingViewCustomFrame:animated:duration:")]) return NO;
    memcpy(frame, (const char *)(__bridge const void *)player + ivar_getOffset(ivar), sizeof(CGRect));
    return YES;
}

static void YTKACESetPictureFrame(UIView *player, CGRect frame) {
    ((void (*)(id, SEL, CGRect, BOOL, double))objc_msgSend)(
        player, NSSelectorFromString(@"setRenderingViewCustomFrame:animated:duration:"),
        frame, YES, YTKACEClipFitDuration);
}

@interface YTKACEClipPlayerFit ()
@property(nonatomic, weak) id tallPlayer;
@property(nonatomic, assign) CFTimeInterval shrunkAt;
@property(nonatomic, weak) UIView *shortPlayer;
@property(nonatomic, assign) CGRect frameBefore;
@property(nonatomic, assign) CGRect fittedFrame;
@end

@implementation YTKACEClipPlayerFit

- (void)fitAbove:(CGFloat)top {
    UIViewController *controller = YTKACESponsorActiveController();
    if (![controller isKindOfClass:UIViewController.class]) return;
    if (![YTKACEPlayerPurpose(controller) containsString:@".reel."]) {
        // Once more when YouTube has made it tall itself, as it does after
        // fullscreen; not while it's still on its way.
        const CFTimeInterval now = CACurrentMediaTime();
        if (now - self.shrunkAt < 1.0) return;
        id tall = YTKACEShrinkTallPlayer(controller);
        if (tall == nil) return;
        self.tallPlayer = tall;
        self.shrunkAt = now;
        return;
    }
    UIView *player = controller.viewIfLoaded;
    UIWindow *window = player.window;
    CGRect now = CGRectNull;
    if (window == nil || !YTKACEPictureFrame(player, &now)) return;
    const CGFloat edge = window.safeAreaInsets.top;
    const CGFloat height = top - edge - YTKACEClipFitGap;
    if (height < YTKACEClipFitLeast) return;
    const CGRect room = [player convertRect:CGRectMake(0.0, edge, CGRectGetWidth(window.bounds), height)
                                   fromView:nil];
    if (self.shortPlayer != player || !CGRectEqualToRect(now, self.fittedFrame)) self.frameBefore = now;
    self.shortPlayer = player;
    self.fittedFrame = room;
    YTKACESetPictureFrame(player, room);
}

- (void)restore {
    id tall = self.tallPlayer;
    self.tallPlayer = nil;
    if (tall != nil) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(
            tall, NSSelectorFromString(@"resetPlayerHeightAnimated:"), YES);
    }
    UIView *player = self.shortPlayer;
    self.shortPlayer = nil;
    CGRect now = CGRectNull;
    // The next Short has got a frame of its own by now.
    if (player != nil && YTKACEPictureFrame(player, &now) && CGRectEqualToRect(now, self.fittedFrame)) {
        YTKACESetPictureFrame(player, self.frameBefore);
    }
}

@end

static IMP OriginalWatchFlexyTap;

// A tap on a tall video makes it tall again, half of it behind the sheet.
static void YTKACEWatchFlexyTap(id receiver, SEL selector, id gesture) {
    if (YTKACEClipRangeSheetVisible()) return;
    if (OriginalWatchFlexyTap != NULL) {
        ((void (*)(id, SEL, id))OriginalWatchFlexyTap)(receiver, selector, gesture);
    }
}

void YTKACEInstallClipPlayerFitHooks(void) {
    YTKACEInstallInstanceHook(@"YTWatchFlexyController", @"onTapGesture:",
                              (IMP)YTKACEWatchFlexyTap, &OriginalWatchFlexyTap);
}
