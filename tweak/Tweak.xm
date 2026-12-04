#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

@interface MPAVItem : NSObject
- (BOOL)isVideo;
- (float)defaultPlaybackRate;
- (void)setDefaultPlaybackRate:(float)rate;
@end

@interface MPAVController : NSObject
- (double)currentTime;
- (void)setCurrentTime:(double)time;
- (double)durationOfCurrentItemIfAvailable;
- (float)rate;
- (BOOL)setRate:(float)rate;
- (BOOL)isPlaying;
- (int)playbackMode;
- (MPAVItem *)currentItem;
@end

@interface MPTransportControls : UIView
- (MPAVController *)player;
- (MPAVItem *)item;
- (UIButton *)buttonForPart:(unsigned long long)part;
- (void)_updateButtonImageForPart:(unsigned long long)part;
- (UIImage *)buttonImageForPart:(unsigned long long)part;
@end

@interface MPFullScreenVideoOverlay : UIView
- (int)interfaceOrientation;
@end

static const float kSpeedRates[] = {0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 1.75f, 2.0f, 2.25f, 2.5f};
static NSString *const kSpeedLabels[] = {@"0.5x", @"0.75x", @"1x", @"1.25x", @"1.5x", @"1.75x", @"2x", @"2.25x", @"2.5x"};
static const NSUInteger kSpeedCount = sizeof(kSpeedRates) / sizeof(kSpeedRates[0]);

static UIImage *sSkipBack10 = nil;
static UIImage *sSkipForward10 = nil;
static NSMutableDictionary *sSpeedImages = nil;

static BOOL sTweakEnabled = YES;
static float sCurrentTargetRate = 1.0f;
static MPTransportControls *sActiveTransportControls = nil;

static void loadPreferences(void) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.noname122021.videocontrolsplus.plist"];
    id val = [prefs objectForKey:@"enabled"];
    sTweakEnabled = val ? [val boolValue] : YES;
}

static NSUInteger indexForRate(float rate) {
    NSUInteger best = 2; // 1x
    float bestDiff = fabsf(rate - kSpeedRates[best]);
    for (NSUInteger i = 0; i < kSpeedCount; i++) {
        float diff = fabsf(rate - kSpeedRates[i]);
        if (diff < bestDiff) {
            bestDiff = diff;
            best = i;
        }
    }
    return best;
}

static UIImage *loadImageNamed(NSString *name) {
    NSString *base = @"/Library/Application Support/VideoControlsPlus";
    if ([[UIScreen mainScreen] scale] > 1.5f) {
        NSString *path2x = [base stringByAppendingPathComponent:[NSString stringWithFormat:@"%@@2x.png", name]];
        UIImage *raw = [UIImage imageWithContentsOfFile:path2x];
        if (raw) {
            return [UIImage imageWithCGImage:[raw CGImage] scale:2.0f orientation:UIImageOrientationUp];
        }
    }
    NSString *path1x = [base stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", name]];
    return [UIImage imageWithContentsOfFile:path1x];
}

static void loadCustomImagesIfNeeded(void) {
    if (sSkipBack10) return;
    sSkipBack10 = [loadImageNamed(@"skip_back_10") retain];
    sSkipForward10 = [loadImageNamed(@"skip_forward_10") retain];
    sSpeedImages = [[NSMutableDictionary alloc] init];
    for (NSUInteger i = 0; i < kSpeedCount; i++) {
        UIImage *img = loadImageNamed([NSString stringWithFormat:@"speed_%@", kSpeedLabels[i]]);
        if (img) [sSpeedImages setObject:img forKey:kSpeedLabels[i]];
    }
}

static UIImage *renderSpeedBadgeImage(NSString *label) {
    CGSize size = CGSizeMake(32.0f, 24.0f);
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0f);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) {
        UIGraphicsEndImageContext();
        return nil;
    }

    UIFont *font = [UIFont boldSystemFontOfSize:11.0f];
    CGFloat actualSize = 11.0f;
    CGSize textSize = [label sizeWithFont:font
                              minFontSize:8.0f
                           actualFontSize:&actualSize
                                 forWidth:size.width - 2.0f
                            lineBreakMode:NSLineBreakByClipping];
    UIFont *drawFont = [UIFont boldSystemFontOfSize:actualSize];
    CGPoint pt = CGPointMake(floorf((size.width - textSize.width) * 0.5f),
                             floorf((size.height - textSize.height) * 0.5f));

    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0f, -1.0f), 0.5f, [[UIColor colorWithWhite:0.0f alpha:0.65f] CGColor]);
    [[UIColor whiteColor] set];
    [label drawAtPoint:pt withFont:drawFont];

    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

static UIImage *speedImageForRate(float rate) {
    loadCustomImagesIfNeeded();
    NSString *key = kSpeedLabels[indexForRate(rate)];
    UIImage *img = [sSpeedImages objectForKey:key];
    if (!img) {
        img = renderSpeedBadgeImage(key);
        if (img) [sSpeedImages setObject:img forKey:key];
    }
    return img ?: [sSpeedImages objectForKey:@"1x"];
}

static UIImage *customImageForPart(unsigned long long part) {
    loadCustomImagesIfNeeded();
    if ((part == 0x2 || part == 0x2000000) && sSkipBack10) return sSkipBack10;
    if ((part == 0x4 || part == 0x4000000) && sSkipForward10) return sSkipForward10;
    if (part == 0x80) return speedImageForRate(sCurrentTargetRate);
    return nil;
}

static BOOL isVideoTransport(MPTransportControls *self) {
    if ([self isKindOfClass:objc_getClass("MPInlineTransportControls")]) {
        return NO;
    }
    if ([self isKindOfClass:objc_getClass("MPFullScreenTransportControls")] ||
        [self isKindOfClass:objc_getClass("MPPadFullScreenTransportControls")]) {
        return YES;
    }
    MPAVItem *item = [self item];
    return (item && [item respondsToSelector:@selector(isVideo)] && [item isVideo]);
}

static BOOL canPlayerFastForward(MPAVController *player) {
    MPAVItem *item = [player respondsToSelector:@selector(currentItem)] ? [player currentItem] : nil;
    id avItem = (item && [item respondsToSelector:@selector(playerItem)]) ? [item performSelector:@selector(playerItem)] : nil;
    if (avItem && [avItem respondsToSelector:@selector(canPlayFastForward)]) {
        return [[avItem valueForKey:@"canPlayFastForward"] boolValue];
    }
    return YES;
}

static void updateSpeedButtonUI(void) {
    if (!sActiveTransportControls || ![sActiveTransportControls window]) return;
    UIButton *btn = [sActiveTransportControls buttonForPart:0x80];
    if (btn) {
        [btn setImage:speedImageForRate(sCurrentTargetRate) forState:UIControlStateNormal];
    }
    if ([sActiveTransportControls respondsToSelector:@selector(_updateButtonImageForPart:)]) {
        [sActiveTransportControls _updateButtonImageForPart:0x80];
    }
}

// Coalesces rapid +/-10s taps to respect A4/A5 hardware demux turnaround (~0.5s)
@interface VCPSeekDispatcher : NSObject {
    double _targetTime;
    double _committedTime;
    NSTimeInterval _lastCommit;
    NSTimeInterval _lastTap;
    BOOL _timerScheduled;
    MPAVController *_player;
}
+ (instancetype)sharedInstance;
- (void)handleSeekDelta:(double)delta withPlayer:(MPAVController *)player;
- (void)reset;
@end

@implementation VCPSeekDispatcher

+ (instancetype)sharedInstance {
    static VCPSeekDispatcher *sInstance = nil;
    if (!sInstance) {
        sInstance = [[VCPSeekDispatcher alloc] init];
        sInstance->_targetTime = -1.0;
        sInstance->_committedTime = -1.0;
    }
    return sInstance;
}

- (void)handleSeekDelta:(double)delta withPlayer:(MPAVController *)player {
    if (!player) return;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    double dur = [player durationOfCurrentItemIfAvailable];

    if (_targetTime < 0.0 || (now - _lastTap) > 1.5 || _player != player) {
        _targetTime = [player currentTime] + delta;
        _committedTime = -1.0;
    } else {
        _targetTime += delta;
    }

    if (_targetTime < 0.0) _targetTime = 0.0;
    if (dur > 0.0 && _targetTime > dur) _targetTime = dur;

    _lastTap = now;
    if (_player != player) {
        [_player release];
        _player = [player retain];
    }

    NSTimeInterval elapsed = now - _lastCommit;
    if (elapsed >= 0.50) {
        [self dispatchSeekNow];
    } else if (!_timerScheduled) {
        _timerScheduled = YES;
        NSTimeInterval remaining = 0.50 - elapsed;
        if (remaining < 0.01) remaining = 0.01;
        [self performSelector:@selector(flushPendingSeek) withObject:nil afterDelay:remaining];
    }
}

- (void)dispatchSeekNow {
    if (_player && _targetTime >= 0.0) {
        _committedTime = _targetTime;
        _lastCommit = [NSDate timeIntervalSinceReferenceDate];
        [_player setCurrentTime:_targetTime];
    }
}

- (void)flushPendingSeek {
    _timerScheduled = NO;
    if (_player && _targetTime >= 0.0 && fabs(_targetTime - _committedTime) > 0.01) {
        [self dispatchSeekNow];
    }
}

- (void)reset {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(flushPendingSeek) object:nil];
    _timerScheduled = NO;
    _targetTime = -1.0;
    _committedTime = -1.0;
    _lastCommit = 0.0;
    _lastTap = 0.0;
    [_player release];
    _player = nil;
}

@end

@interface VCPSpeedHUD : UIView {
    UISegmentedControl *_segmentedControl;
}
@property (nonatomic, assign) MPAVController *player;
+ (instancetype)sharedHUD;
+ (void)dismissIfVisible;
- (void)toggleInView:(UIView *)parentView withPlayer:(MPAVController *)player;
- (void)dismissAnimated;
@end

static VCPSpeedHUD *sSharedHUD = nil;

@implementation VCPSpeedHUD

+ (instancetype)sharedHUD {
    if (!sSharedHUD) {
        sSharedHUD = [[VCPSpeedHUD alloc] initWithFrame:CGRectMake(0, 0, 310, 40)];
    }
    return sSharedHUD;
}

+ (void)dismissIfVisible {
    if (sSharedHUD && sSharedHUD.superview) {
        [sSharedHUD dismissAnimated];
    }
}

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.75f];
        self.layer.cornerRadius = 8.0f;
        self.layer.borderColor = [[UIColor colorWithWhite:1.0f alpha:0.25f] CGColor];
        self.layer.borderWidth = 1.0f;
        self.layer.masksToBounds = YES;
        self.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;

        NSArray *items = [NSArray arrayWithObjects:kSpeedLabels count:kSpeedCount];
        _segmentedControl = [[UISegmentedControl alloc] initWithItems:items];
        _segmentedControl.segmentedControlStyle = UISegmentedControlStyleBar;
        _segmentedControl.tintColor = [UIColor darkGrayColor];
        if ([_segmentedControl respondsToSelector:@selector(setTitleTextAttributes:forState:)]) {
            NSDictionary *attrs = [NSDictionary dictionaryWithObject:[UIFont boldSystemFontOfSize:11.0f]
                                                              forKey:UITextAttributeFont];
            [_segmentedControl setTitleTextAttributes:attrs forState:UIControlStateNormal];
        }
        _segmentedControl.frame = CGRectMake(5, 5, frame.size.width - 10, frame.size.height - 10);
        _segmentedControl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_segmentedControl addTarget:self action:@selector(speedChanged:) forControlEvents:UIControlEventValueChanged];
        [self addSubview:_segmentedControl];
    }
    return self;
}

- (void)speedChanged:(UISegmentedControl *)sender {
    if (!self.player) return;
    NSInteger idx = sender.selectedSegmentIndex;
    if (idx < 0 || (NSUInteger)idx >= kSpeedCount) return;

    float rate = kSpeedRates[idx];
    if (rate > 1.0f && !canPlayerFastForward(self.player)) {
        sender.selectedSegmentIndex = (NSInteger)indexForRate(sCurrentTargetRate);
        return;
    }
    sCurrentTargetRate = rate;

    MPAVItem *item = [self.player respondsToSelector:@selector(currentItem)] ? [self.player currentItem] : nil;
    if (item && [item respondsToSelector:@selector(setDefaultPlaybackRate:)]) {
        [item setDefaultPlaybackRate:rate];
    }
    if ([self.player isPlaying]) {
        [self.player setRate:rate];
    }

    updateSpeedButtonUI();
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(dismissAnimated) object:nil];
    [self performSelector:@selector(dismissAnimated) withObject:nil afterDelay:0.3];
}

- (void)toggleInView:(UIView *)parentView withPlayer:(MPAVController *)player {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(dismissAnimated) object:nil];
    if (self.superview && self.alpha > 0.0f) {
        [self dismissAnimated];
        return;
    }

    self.player = player;
    BOOL canFF = canPlayerFastForward(player);
    for (NSUInteger i = 0; i < kSpeedCount; i++) {
        [_segmentedControl setEnabled:(kSpeedRates[i] <= 1.0f || canFF) forSegmentAtIndex:i];
    }
    _segmentedControl.selectedSegmentIndex = (NSInteger)indexForRate(sCurrentTargetRate);

    UIView *container = nil;
    UIWindow *win = [parentView window] ?: [[UIApplication sharedApplication] keyWindow];
    if (win && [win respondsToSelector:@selector(rootViewController)] && win.rootViewController) {
        UIViewController *rvc = win.rootViewController;
        while ([rvc respondsToSelector:@selector(presentedViewController)] && rvc.presentedViewController) {
            rvc = rvc.presentedViewController;
        }
        container = rvc.view;
    }
    if (!container) {
        for (UIView *v = parentView; v; v = [v superview]) {
            if ([v isKindOfClass:objc_getClass("MPVideoOverlay")] ||
                [v isKindOfClass:objc_getClass("MPFullScreenVideoOverlay")] ||
                [v isKindOfClass:objc_getClass("MPSwipableView")]) {
                container = v;
                break;
            }
        }
    }
    if (!container) container = win;
    if (!container) return;

    CGRect pFrame = [parentView convertRect:parentView.bounds toView:container];
    CGFloat hudW = MIN(container.bounds.size.width - 20.0f, 450.0f);
    CGFloat hudH = 40.0f;
    CGFloat hudX = (container.bounds.size.width - hudW) / 2.0f;
    CGFloat hudY = (pFrame.origin.y < container.bounds.size.height / 2.0f)
        ? CGRectGetMaxY(pFrame) + 10.0f
        : pFrame.origin.y - hudH - 10.0f;

    if (hudY < 10.0f) hudY = 10.0f;
    if (hudY + hudH > container.bounds.size.height - 10.0f) {
        hudY = container.bounds.size.height - hudH - 10.0f;
    }

    self.frame = CGRectMake(hudX, hudY, hudW, hudH);
    self.alpha = 0.0f;
    [container addSubview:self];

    [UIView animateWithDuration:0.25 animations:^{
        self.alpha = 1.0f;
    }];
    [self performSelector:@selector(dismissAnimated) withObject:nil afterDelay:4.0];
}

- (void)dismissAnimated {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(dismissAnimated) object:nil];
    [UIView animateWithDuration:0.25 animations:^{
        self.alpha = 0.0f;
    } completion:^(BOOL finished) {
        if (self.alpha == 0.0f) {
            [self removeFromSuperview];
            self.player = nil;
        }
    }];
}

@end

static void resetPlaybackState(void) {
    sCurrentTargetRate = 1.0f;
    [[VCPSeekDispatcher sharedInstance] reset];
    updateSpeedButtonUI();
}

%hook MPAVController

- (void)_itemDidChange:(id)item {
    resetPlaybackState();
    %orig;
}

- (void)_itemPlaybackDidEndNotification:(id)notification {
    resetPlaybackState();
    %orig;
}

%end

%hook MPFullScreenVideoOverlay

- (void)setAlpha:(CGFloat)alpha {
    %orig;
    if (alpha <= 0.05f) [VCPSpeedHUD dismissIfVisible];
}

- (unsigned long long)_visiblePartsForTransportControlsWithParts:(unsigned long long)parts {
    unsigned long long orig = %orig(parts);
    if (!sTweakEnabled) return orig;
    return UIInterfaceOrientationIsLandscape([self interfaceOrientation]) ? (orig | 0x80) : (orig & ~0x80);
}

%end

%hook MPPadFullScreenVideoOverlay

- (void)setAlpha:(CGFloat)alpha {
    %orig;
    if (alpha <= 0.05f) [VCPSpeedHUD dismissIfVisible];
}

- (unsigned long long)_convertedPartsMask:(unsigned long long)parts {
    unsigned long long orig = %orig(parts);
    return sTweakEnabled ? (orig | 0x80) : orig;
}

%end

%hook MPTransportControls

- (void)dealloc {
    if (sActiveTransportControls == self) sActiveTransportControls = nil;
    %orig;
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (!newWindow && sActiveTransportControls == self) sActiveTransportControls = nil;
}

- (void)didMoveToWindow {
    %orig;
    if (isVideoTransport(self)) sActiveTransportControls = self;
}

- (void)_handleTapForPart:(unsigned long long)part {
    if (sTweakEnabled && isVideoTransport(self)) {
        sActiveTransportControls = self;
        if (part == 0x2 || part == 0x2000000) {
            [[VCPSeekDispatcher sharedInstance] handleSeekDelta:-10.0 withPlayer:[self player]];
            return;
        }
        if (part == 0x4 || part == 0x4000000) {
            [[VCPSeekDispatcher sharedInstance] handleSeekDelta:10.0 withPlayer:[self player]];
            return;
        }
        if (part == 0x80) {
            [[VCPSpeedHUD sharedHUD] toggleInView:self withPlayer:[self player]];
            return;
        }
    }
    %orig;
}

- (void)_handleHoldForPart:(unsigned long long)part {
    if (sTweakEnabled && isVideoTransport(self) &&
        (part == 0x2 || part == 0x4 || part == 0x80 || part == 0x2000000 || part == 0x4000000)) {
        return;
    }
    %orig;
}

- (void)setAlpha:(CGFloat)alpha {
    %orig;
    if (alpha <= 0.05f) [VCPSpeedHUD dismissIfVisible];
}

- (void)setHidden:(BOOL)hidden {
    %orig;
    if (hidden) [VCPSpeedHUD dismissIfVisible];
}

- (UIImage *)buttonImageForPart:(unsigned long long)part {
    if (sTweakEnabled && isVideoTransport(self)) {
        UIImage *img = customImageForPart(part);
        if (img) return img;
    }
    return %orig;
}

%end

// MPPadFullScreenTransportControls overrides buttonImageForPart: for 0x2 and 0x4
%hook MPPadFullScreenTransportControls

- (UIImage *)buttonImageForPart:(unsigned long long)part {
    if (sTweakEnabled && (part == 0x2 || part == 0x4)) {
        UIImage *img = customImageForPart(part);
        if (img) return img;
    }
    return %orig;
}

%end

static void preferencesChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    loadPreferences();
}

%ctor {
    loadPreferences();
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        preferencesChangedCallback,
        CFSTR("com.noname122021.videocontrolsplus/settingschanged"),
        NULL,
        CFNotificationSuspensionBehaviorCoalesce
    );
}
