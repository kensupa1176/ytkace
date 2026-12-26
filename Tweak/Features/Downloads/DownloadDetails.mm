#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "DownloadControl.h"
#import "DownloadProgressView.h"

#import <UIKit/UIKit.h>

// The download details: a Steam-like page with the network speed over the
// last five minutes, the download in progress and what's left of the queue.
// It opens from a tap on the download card.

static const NSUInteger YTKACESpeedHistoryLength = 300;

static UIColor *YTKACEDetailsColor(uint32_t hex) {
    return [UIColor colorWithRed:((hex >> 16) & 0xFF) / 255.0 green:((hex >> 8) & 0xFF) / 255.0
                            blue:(hex & 0xFF) / 255.0 alpha:1.0];
}

static NSString *YTKACEBytesText(double bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)MAX(0.0, bytes)
                                          countStyle:NSByteCountFormatterCountStyleFile];
}

// What a card is at and, for one that failed, why.
static NSString *YTKACEStageText(NSDictionary *job) {
    return [job[@"detail"] length] != 0
        ? [NSString stringWithFormat:@"%@ · %@", job[@"stage"], job[@"detail"]] : job[@"stage"];
}

static NSString *YTKACESpeedText(double bytesPerSecond) {
    return [YTKACEBytesText(bytesPerSecond) stringByAppendingString:@"/s"];
}

// MARK: - Speed

// Once a second while anything downloads: the bytes all downloads gained,
// kept for five minutes.
@interface YTKACEDownloadSpeedSampler : NSObject
@property(nonatomic, strong) NSMutableArray<NSNumber *> *history;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lastBytes;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, assign) CFTimeInterval lastTick;
@property(nonatomic, assign) NSUInteger idleTicks;
@property(nonatomic, assign) double current;
@property(nonatomic, assign) double peak;
@property(nonatomic, assign) double total;
@end

@implementation YTKACEDownloadSpeedSampler

+ (instancetype)shared {
    static YTKACEDownloadSpeedSampler *sampler;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sampler = [YTKACEDownloadSpeedSampler new];
        sampler.history = [NSMutableArray array];
        sampler.lastBytes = [NSMutableDictionary dictionary];
    });
    return sampler;
}

- (void)start {
    if (self.timer != nil) return;
    self.lastTick = CACurrentMediaTime();
    self.idleTicks = 0;
    self.timer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(tick)
                                       userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)tick {
    CFTimeInterval now = CACurrentMediaTime();
    double seconds = MAX(0.25, now - self.lastTick);
    self.lastTick = now;
    NSArray<NSDictionary *> *jobs = YTKACEDownloadProgressView.sharedView.jobSnapshot;
    NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
    double gained = 0.0;
    for (NSDictionary *job in jobs) {
        if ([job[@"failed"] boolValue]) continue;
        // Bytes start over when a download moves from video to audio.
        NSString *key = [NSString stringWithFormat:@"%@|%@", job[@"identifier"], job[@"stage"]];
        double bytes = [job[@"downloadedBytes"] doubleValue];
        NSNumber *last = self.lastBytes[key];
        if (last != nil && bytes > last.doubleValue) gained += bytes - last.doubleValue;
        seen[key] = @(bytes);
    }
    self.lastBytes = seen;
    double rate = YTKACEDownloadsPaused() ? 0.0 : gained / seconds;
    self.current = self.history.count == 0 ? rate : self.current * 0.4 + rate * 0.6;
    self.peak = MAX(self.peak, rate);
    self.total += gained;
    [self.history addObject:@(rate)];
    if (self.history.count > YTKACESpeedHistoryLength) [self.history removeObjectAtIndex:0];
    // Stops once nothing has downloaded for a minute; the history stays.
    const BOOL idle = jobs.count == 0 && !YTKACEPlaylistDownloadIsRunning() && !YTKACEResumingDownloads();
    self.idleTicks = idle ? self.idleTicks + 1 : 0;
    if (self.idleTicks > 60) {
        [self.timer invalidate];
        self.timer = nil;
    }
}

@end

// MARK: - Graph

@interface YTKACESpeedGraphView : UIView
@property(nonatomic, copy) NSArray<NSNumber *> *samples;
@property(nonatomic, strong) UILabel *topLabel;
@property(nonatomic, strong) UILabel *leftLabel;
@property(nonatomic, strong) UILabel *rightLabel;
@end

@implementation YTKACESpeedGraphView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = YTKACEDetailsColor(0x10161D);
        self.layer.cornerRadius = 10.0;
        self.clipsToBounds = YES;
        self.contentMode = UIViewContentModeRedraw;
        _topLabel = [self axisLabel];
        _leftLabel = [self axisLabel];
        _leftLabel.text = YTKACELocalized(@"5 min ago");
        _rightLabel = [self axisLabel];
        _rightLabel.text = YTKACELocalized(@"Now");
        _rightLabel.textAlignment = NSTextAlignmentRight;
    }
    return self;
}

- (UILabel *)axisLabel {
    UILabel *label = [UILabel new];
    label.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightMedium];
    label.textColor = YTKACEDetailsColor(0x8F98A0);
    [self addSubview:label];
    return label;
}

- (void)setSamples:(NSArray<NSNumber *> *)samples {
    _samples = [samples copy];
    [self setNeedsDisplay];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    self.topLabel.frame = CGRectMake(8.0, 4.0, 160.0, 14.0);
    self.leftLabel.frame = CGRectMake(8.0, CGRectGetHeight(bounds) - 16.0, 100.0, 14.0);
    self.rightLabel.frame = CGRectMake(CGRectGetWidth(bounds) - 108.0, CGRectGetHeight(bounds) - 16.0, 100.0, 14.0);
}

// The scale steps through round numbers so the line doesn't jump around.
static double YTKACEGraphCeiling(double peak) {
    double ceiling = 256.0 * 1024.0;
    while (ceiling < peak * 1.1) ceiling *= 2.0;
    return ceiling;
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGRect plot = CGRectInset(self.bounds, 0.0, 20.0);
    CGContextRef context = UIGraphicsGetCurrentContext();
    [[YTKACEDetailsColor(0x2A3F5A) colorWithAlphaComponent:0.6] setStroke];
    for (NSUInteger line = 0; line <= 4; line++) {
        CGFloat y = CGRectGetMinY(plot) + CGRectGetHeight(plot) * line / 4.0;
        UIBezierPath *grid = [UIBezierPath bezierPath];
        [grid moveToPoint:CGPointMake(0.0, y)];
        [grid addLineToPoint:CGPointMake(CGRectGetMaxX(plot), y)];
        grid.lineWidth = 0.5;
        [grid stroke];
    }
    NSArray<NSNumber *> *samples = self.samples;
    double peak = 0.0;
    for (NSNumber *sample in samples) peak = MAX(peak, sample.doubleValue);
    double ceiling = YTKACEGraphCeiling(peak);
    self.topLabel.text = YTKACESpeedText(ceiling);
    if (samples.count < 2) return;
    CGFloat step = CGRectGetWidth(plot) / (CGFloat)(YTKACESpeedHistoryLength - 1);
    CGFloat startX = CGRectGetMaxX(plot) - step * (CGFloat)(samples.count - 1);
    UIBezierPath *line = [UIBezierPath bezierPath];
    for (NSUInteger index = 0; index < samples.count; index++) {
        CGFloat x = startX + step * (CGFloat)index;
        CGFloat y = CGRectGetMaxY(plot) - CGRectGetHeight(plot) * (CGFloat)(samples[index].doubleValue / ceiling);
        if (index == 0) [line moveToPoint:CGPointMake(x, y)];
        else [line addLineToPoint:CGPointMake(x, y)];
    }
    UIBezierPath *area = [line copy];
    [area addLineToPoint:CGPointMake(CGRectGetMaxX(plot), CGRectGetMaxY(plot))];
    [area addLineToPoint:CGPointMake(startX, CGRectGetMaxY(plot))];
    [area closePath];
    CGContextSaveGState(context);
    [area addClip];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    NSArray *colors = @[(__bridge id)[YTKACEDetailsColor(0x1A9FFF) colorWithAlphaComponent:0.55].CGColor,
                        (__bridge id)[YTKACEDetailsColor(0x1A9FFF) colorWithAlphaComponent:0.02].CGColor];
    CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)colors, NULL);
    CGContextDrawLinearGradient(context, gradient, CGPointMake(0.0, CGRectGetMinY(plot)),
                                CGPointMake(0.0, CGRectGetMaxY(plot)), 0);
    CGGradientRelease(gradient);
    CGColorSpaceRelease(space);
    CGContextRestoreGState(context);
    [YTKACEDetailsColor(0x66C0F4) setStroke];
    line.lineWidth = 2.0;
    line.lineJoinStyle = kCGLineJoinRound;
    [line stroke];
}

@end

// MARK: - Screen

@interface YTKACEDownloadDetailsController : UIViewController
@property(nonatomic, strong) UIScrollView *scroll;
@property(nonatomic, strong) UIStackView *stack;
@property(nonatomic, strong) UILabel *statusLabel;
@property(nonatomic, strong) UILabel *speedLabel;
@property(nonatomic, strong) UILabel *peakLabel;
@property(nonatomic, strong) YTKACESpeedGraphView *graph;
@property(nonatomic, strong) UIImageView *thumbnail;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *stageLabel;
@property(nonatomic, strong) UIProgressView *itemBar;
@property(nonatomic, strong) UILabel *itemLabel;
@property(nonatomic, strong) UILabel *positionValue;
@property(nonatomic, strong) UILabel *remainingValue;
@property(nonatomic, strong) UILabel *finishValue;
@property(nonatomic, strong) UIProgressView *overallBar;
@property(nonatomic, strong) UILabel *failedHeader;
@property(nonatomic, strong) UILabel *failedLabel;
@property(nonatomic, strong) UILabel *queueHeader;
@property(nonatomic, strong) UILabel *queueLabel;
@property(nonatomic, strong) UIButton *pauseButton;
@property(nonatomic, strong) UIButton *stopButton;
@property(nonatomic, strong) NSTimer *timer;
@end

@implementation YTKACEDownloadDetailsController

- (UILabel *)label:(CGFloat)size weight:(UIFontWeight)weight color:(uint32_t)color {
    UILabel *label = [UILabel new];
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = YTKACEDetailsColor(color);
    label.numberOfLines = 0;
    return label;
}

- (UIView *)panel {
    UIView *panel = [UIView new];
    panel.backgroundColor = YTKACEDetailsColor(0x1B2838);
    panel.layer.cornerRadius = 12.0;
    panel.layoutMargins = UIEdgeInsetsMake(14.0, 14.0, 14.0, 14.0);
    return panel;
}

- (void)fill:(UIView *)panel with:(UIView *)content {
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:content];
    UILayoutGuide *margins = panel.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:margins.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:margins.bottomAnchor]
    ]];
}

- (UIStackView *)column:(NSArray<UIView *> *)views spacing:(CGFloat)spacing {
    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:views];
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = spacing;
    return column;
}

- (UIView *)statWithTitle:(NSString *)title value:(UILabel *)value {
    UILabel *caption = [self label:11.0 weight:UIFontWeightSemibold color:0x8F98A0];
    caption.text = title;
    value.font = [UIFont monospacedDigitSystemFontOfSize:17.0 weight:UIFontWeightBold];
    value.textColor = YTKACEDetailsColor(0xFFFFFF);
    value.adjustsFontSizeToFitWidth = YES;
    value.minimumScaleFactor = 0.7;
    value.numberOfLines = 1;
    return [self column:@[caption, value] spacing:2.0];
}

- (UIProgressView *)bar {
    UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    bar.progressTintColor = YTKACEDetailsColor(0x1A9FFF);
    bar.trackTintColor = YTKACEDetailsColor(0x2A3F5A);
    [bar.heightAnchor constraintEqualToConstant:6.0].active = YES;
    bar.layer.cornerRadius = 3.0;
    bar.clipsToBounds = YES;
    return bar;
}

- (UIButton *)button:(NSString *)title color:(uint32_t)color action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.backgroundColor = YTKACEDetailsColor(color);
    button.layer.cornerRadius = 8.0;
    button.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [button setTitle:title forState:UIControlStateNormal];
    [button.heightAnchor constraintEqualToConstant:44.0].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = YTKACEDetailsColor(0x171D25);

    UILabel *title = [self label:24.0 weight:UIFontWeightHeavy color:0xFFFFFF];
    title.text = YTKACELocalized(@"Downloads");
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.tintColor = YTKACEDetailsColor(0xC7D5E0);
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    [close setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:24.0]
                           forImageInState:UIControlStateNormal];
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [close setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[title, close]];
    top.alignment = UIStackViewAlignmentCenter;

    self.statusLabel = [self label:13.0 weight:UIFontWeightSemibold color:0x66C0F4];

    // network
    self.speedLabel = [UILabel new];
    self.peakLabel = [UILabel new];
    UILabel *totalLabel = [UILabel new];
    totalLabel.tag = 7;
    UIStackView *speeds = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self statWithTitle:YTKACELocalized(@"NETWORK") value:self.speedLabel],
        [self statWithTitle:YTKACELocalized(@"PEAK") value:self.peakLabel],
        [self statWithTitle:YTKACELocalized(@"DOWNLOADED") value:totalLabel]]];
    speeds.distribution = UIStackViewDistributionFillEqually;
    speeds.spacing = 8.0;
    self.speedLabel.textColor = YTKACEDetailsColor(0x66C0F4);
    self.graph = [[YTKACESpeedGraphView alloc] initWithFrame:CGRectZero];
    [self.graph.heightAnchor constraintEqualToConstant:150.0].active = YES;
    UIView *network = [self panel];
    [self fill:network with:[self column:@[speeds, self.graph] spacing:12.0]];

    // the download in progress
    self.thumbnail = [UIImageView new];
    self.thumbnail.contentMode = UIViewContentModeScaleAspectFill;
    self.thumbnail.clipsToBounds = YES;
    self.thumbnail.layer.cornerRadius = 6.0;
    self.thumbnail.backgroundColor = YTKACEDetailsColor(0x10161D);
    [NSLayoutConstraint activateConstraints:@[
        [self.thumbnail.widthAnchor constraintEqualToConstant:112.0],
        [self.thumbnail.heightAnchor constraintEqualToConstant:63.0]]];
    self.titleLabel = [self label:15.0 weight:UIFontWeightBold color:0xFFFFFF];
    self.titleLabel.numberOfLines = 2;
    self.stageLabel = [self label:12.0 weight:UIFontWeightMedium color:0x8F98A0];
    UIStackView *texts = [self column:@[self.titleLabel, self.stageLabel] spacing:4.0];
    UIStackView *item = [[UIStackView alloc] initWithArrangedSubviews:@[self.thumbnail, texts]];
    item.spacing = 12.0;
    item.alignment = UIStackViewAlignmentTop;
    self.itemBar = [self bar];
    self.itemLabel = [self label:12.0 weight:UIFontWeightMedium color:0xC7D5E0];
    self.itemLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
    UIView *current = [self panel];
    [self fill:current with:[self column:@[item, self.itemBar, self.itemLabel] spacing:10.0]];

    // the queue
    self.positionValue = [UILabel new];
    self.remainingValue = [UILabel new];
    self.finishValue = [UILabel new];
    UIStackView *counts = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self statWithTitle:YTKACELocalized(@"NOW ON") value:self.positionValue],
        [self statWithTitle:YTKACELocalized(@"LEFT") value:self.remainingValue],
        [self statWithTitle:YTKACELocalized(@"DONE AROUND") value:self.finishValue]]];
    counts.distribution = UIStackViewDistributionFillEqually;
    counts.spacing = 8.0;
    self.overallBar = [self bar];
    self.failedHeader = [self label:11.0 weight:UIFontWeightSemibold color:0x8F98A0];
    self.failedHeader.textColor = UIColor.systemRedColor;
    self.failedLabel = [self label:13.0 weight:UIFontWeightMedium color:0xC7D5E0];
    self.queueHeader = [self label:11.0 weight:UIFontWeightSemibold color:0x8F98A0];
    self.queueHeader.text = YTKACELocalized(@"UP NEXT");
    self.queueLabel = [self label:13.0 weight:UIFontWeightMedium color:0xC7D5E0];
    UIView *queue = [self panel];
    [self fill:queue with:[self column:@[counts, self.overallBar, self.failedHeader, self.failedLabel,
                                         self.queueHeader, self.queueLabel] spacing:10.0]];

    self.pauseButton = [self button:YTKACELocalized(@"Pause") color:0x2A475E action:@selector(pauseTapped)];
    self.stopButton = [self button:YTKACELocalized(@"Stop All") color:0x8B2E2E action:@selector(stopTapped)];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.pauseButton, self.stopButton]];
    buttons.distribution = UIStackViewDistributionFillEqually;
    buttons.spacing = 10.0;

    self.stack = [self column:@[top, self.statusLabel, network, current, queue, buttons] spacing:12.0];
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll = [UIScrollView new];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = YES;
    [self.view addSubview:self.scroll];
    [self.scroll addSubview:self.stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.leadingAnchor constant:16.0],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.trailingAnchor constant:-16.0],
        [self.stack.topAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.topAnchor constant:16.0],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scroll.contentLayoutGuide.bottomAnchor constant:-24.0]
    ]];
    [self refresh];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.timer invalidate];
    self.timer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(refresh)
                                       userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}

// A list under its header, or neither with nothing in it. `more` is how many
// it leaves out.
- (void)show:(NSArray<NSString *> *)lines more:(NSUInteger)more in:(UILabel *)label under:(UILabel *)header {
    if (more != 0) {
        lines = [lines arrayByAddingObject:[NSString stringWithFormat:YTKACELocalized(@"and %lu more"),
                                            (unsigned long)more]];
    }
    header.hidden = lines.count == 0;
    label.hidden = lines.count == 0;
    label.text = [lines componentsJoinedByString:@"\n"];
}

- (void)refresh {
    YTKACEDownloadSpeedSampler *sampler = YTKACEDownloadSpeedSampler.shared;
    NSDictionary *overview = YTKACEDownloadOverview();
    NSDictionary *job = overview[@"current"];
    BOOL paused = [overview[@"paused"] boolValue];
    BOOL active = job != nil || YTKACEPlaylistDownloadIsRunning() || YTKACEResumingDownloads();
    const BOOL held = YTKACEPlaylistDownloadIsHeld() || (job == nil && YTKACEResumedDownloadIsHeld());
    NSUInteger index = 0;
    NSArray<NSDictionary *> *queue = YTKACECurrentPlaylistQueue(&index);
    self.statusLabel.text = !active ? YTKACELocalized(@"Nothing is downloading")
        : (paused ? YTKACELocalized(@"Paused")
        : (held ? YTKACELocalized(@"Waiting for a connection") : YTKACELocalized(@"Downloading")));
    self.statusLabel.textColor = YTKACEDetailsColor(paused || held ? 0xE5B143 : 0x66C0F4);
    self.speedLabel.text = YTKACESpeedText(paused ? 0.0 : sampler.current);
    self.peakLabel.text = YTKACESpeedText(sampler.peak);
    ((UILabel *)[self.view viewWithTag:7]).text = YTKACEBytesText(sampler.total);
    self.graph.samples = sampler.history;

    // With nothing going, the last one that failed: its card, which opens this,
    // has room for the first few words of why.
    NSDictionary *failed = nil;
    if (!active) {
        for (NSDictionary *entry in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
            if ([entry[@"failed"] boolValue]) failed = entry;
        }
    }
    NSDictionary *shown = job ?: failed;
    UIImage *image = [shown[@"thumbnail"] isKindOfClass:UIImage.class] ? shown[@"thumbnail"] : nil;
    self.thumbnail.image = image;
    // Between two of a playlist's videos, the one it's about to start.
    self.titleLabel.text = shown[@"title"] ?: (index < queue.count ? queue[index][@"title"]
        : active ? @"" : YTKACELocalized(@"Nothing is downloading"));
    self.stageLabel.text = shown != nil ? YTKACEStageText(shown) : @"";
    self.stageLabel.textColor = failed != nil ? UIColor.systemRedColor : YTKACEDetailsColor(0x8F98A0);
    double progress = [overview[@"progress"] doubleValue];
    [self.itemBar setProgress:(float)progress animated:YES];
    double bytes = [job[@"downloadedBytes"] doubleValue];
    double totalBytes = [job[@"totalBytes"] doubleValue];
    NSString *percent = [NSString stringWithFormat:@"%ld%%", (long)(progress * 100.0)];
    self.itemLabel.text = job == nil ? @"" : totalBytes > 0.0
        ? [NSString stringWithFormat:@"%@  ·  %@ / %@", percent, YTKACEBytesText(bytes), YTKACEBytesText(totalBytes)]
        : bytes > 0.0 ? [NSString stringWithFormat:@"%@  ·  %@", percent, YTKACEBytesText(bytes)] : percent;

    NSUInteger total = [overview[@"total"] unsignedIntegerValue];
    NSUInteger done = [overview[@"done"] unsignedIntegerValue];
    NSUInteger running = 0;
    // Nothing to pause when all that's left is taking songs apart.
    BOOL pausable = YTKACEPlaylistDownloadIsRunning();
    for (NSDictionary *entry in YTKACEDownloadProgressView.sharedView.jobSnapshot) {
        if (YTKACEJobIsOver(entry)) continue;
        running++;
        if (!YTKACEStageIsSeparating(entry[@"stage"]) && !YTKACEStageIsSettled(entry[@"stage"])) pausable = YES;
    }
    if (![overview[@"batch"] boolValue]) {
        total = running;
        done = 0;
    }
    NSUInteger position = MIN(done + 1, MAX(total, (NSUInteger)1));
    self.positionValue.text = total > 0
        ? [NSString stringWithFormat:YTKACELocalized(@"%lu of %lu"), (unsigned long)position, (unsigned long)total]
        : @"-";
    NSUInteger left = total > done ? total - done : 0;
    self.remainingValue.text = [NSString stringWithFormat:YTKACELocalized(@"%lu videos"), (unsigned long)left];
    double seconds = [overview[@"left"] doubleValue];
    if (seconds >= 0.0 && active && !paused) {
        NSString *clock = [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSinceNow:seconds]
                                                         dateStyle:NSDateFormatterNoStyle
                                                         timeStyle:NSDateFormatterShortStyle];
        long minutes = lround(seconds / 60.0);
        self.finishValue.text = minutes >= 60
            ? [NSString stringWithFormat:YTKACELocalized(@"%@ (%ldh %ldm)"), clock, minutes / 60, minutes % 60]
            : [NSString stringWithFormat:YTKACELocalized(@"%@ (%ld min)"), clock, MAX(minutes, 1L)];
    } else {
        self.finishValue.text = paused ? YTKACELocalized(@"Paused") : @"-";
    }
    [self.overallBar setProgress:(float)[overview[@"overall"] doubleValue] animated:YES];

    // The rest of the cards: what else is going, and what failed, the last of
    // it first.
    static const NSUInteger most = 30;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    NSUInteger failedCount = 0;
    for (NSDictionary *entry in YTKACEDownloadProgressView.sharedView.jobSnapshot.reverseObjectEnumerator) {
        if ([entry[@"identifier"] isEqual:shown[@"identifier"]]) continue;
        if ([entry[@"failed"] boolValue]) {
            failedCount += 1;
            if (failures.count < most) {
                [failures addObject:[NSString stringWithFormat:@"%@  ·  %@", entry[@"title"],
                    [entry[@"detail"] length] != 0 ? entry[@"detail"] : entry[@"stage"]]];
            }
        } else if (!YTKACEJobIsOver(entry)) {
            [lines insertObject:[NSString stringWithFormat:@"%@  ·  %ld%%", entry[@"title"],
                                 (long)([entry[@"progress"] doubleValue] * 100.0)] atIndex:0];
        }
    }
    self.failedHeader.text = [NSString stringWithFormat:YTKACELocalized(@"%lu failed"), (unsigned long)failedCount];
    [self show:failures more:failedCount - failures.count in:self.failedLabel under:self.failedHeader];
    // A playlist that waits for a download from before it still has its first one
    // ahead.
    const BOOL ahead = job != nil && ![overview[@"begun"] boolValue];
    const NSUInteger next = MIN(index + (ahead ? 0 : 1), queue.count);
    const NSUInteger listed = MIN(queue.count - next, most);
    for (NSDictionary *entry in [queue subarrayWithRange:NSMakeRange(next, listed)]) {
        [lines addObject:[NSString stringWithFormat:@"%ld.  %@", (long)[entry[@"position"] integerValue],
                          entry[@"title"] ?: entry[@"videoId"] ?: @""]];
    }
    // The playlists waiting for this one to end.
    NSMutableArray<NSString *> *waiting = [NSMutableArray array];
    for (NSDictionary *batch in YTKACEWaitingPlaylists()) {
        [waiting addObject:[NSString stringWithFormat:@"%@  ·  %@", batch[@"folder"],
            [NSString stringWithFormat:YTKACELocalized(@"%lu videos"), (unsigned long)[batch[@"items"] count]]]];
    }
    if (queue.count - next > listed) {
        [waiting insertObject:[NSString stringWithFormat:YTKACELocalized(@"and %lu more"),
                               (unsigned long)(queue.count - next - listed)] atIndex:0];
    }
    [lines addObjectsFromArray:waiting];
    [self show:lines more:0 in:self.queueLabel under:self.queueHeader];
    [self.pauseButton setTitle:paused ? YTKACELocalized(@"Resume") : YTKACELocalized(@"Pause")
                      forState:UIControlStateNormal];
    self.pauseButton.enabled = pausable;
    self.stopButton.enabled = active;
    self.pauseButton.alpha = pausable ? 1.0 : 0.5;
    self.stopButton.alpha = active ? 1.0 : 0.5;
}

- (void)pauseTapped {
    if (YTKACEDownloadsPaused()) YTKACEResumeDownloads();
    else YTKACEPauseDownloads();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refresh];
    });
}

- (void)stopTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Stop All")
        message:YTKACELocalized(@"Stop every download and the playlist. They won't be offered for resume.")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel") style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Stop All") style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        YTKACEStopAllDownloads();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

void YTKACEPresentDownloadDetails(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController != nil) top = top.presentedViewController;
    if (top == nil || [top isKindOfClass:YTKACEDownloadDetailsController.class]) return;
    YTKACEDownloadDetailsController *details = [YTKACEDownloadDetailsController new];
    details.modalPresentationStyle = UIModalPresentationPageSheet;
    [top presentViewController:details animated:YES completion:nil];
}

void YTKACEInstallDownloadDetails(void) {
    // The speed is sampled whenever something downloads, so the graph has
    // the last few minutes when the details open.
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEDownloadJobsDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        if (YTKACEDownloadProgressView.sharedView.jobSnapshot.count != 0) {
            [YTKACEDownloadSpeedSampler.shared start];
        }
    }];
}
