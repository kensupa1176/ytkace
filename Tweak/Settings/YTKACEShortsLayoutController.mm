#import "YTKACEShortsLayoutController.h"
#import "YTKACERootOptionsController.h"
#import "../Features/Shorts/ShortsButtonLayout.h"
#import "../Runtime/Preferences.h"
#import "../Runtime/Localization.h"

static CGFloat const YTKACEChipStep = 56.0;

@interface YTKACEShortsChip : UIView
@property(nonatomic, copy) NSString *identifier;
- (instancetype)initWithIdentifier:(NSString *)identifier;
@end

@implementation YTKACEShortsChip {
    UIImageView *_icon;
    UILabel *_title;
}

- (instancetype)initWithIdentifier:(NSString *)identifier {
    self = [super initWithFrame:CGRectMake(0.0, 0.0, 50.0, 50.0)];
    if (self) {
        _identifier = [identifier copy];
        self.backgroundColor = [UIColor colorWithWhite:0.24 alpha:1.0];
        self.layer.cornerRadius = 12.0;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        self.accessibilityLabel = YTKACELocalized(identifier);
        _icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:YTKACEShortsButtonSymbol(identifier)]];
        _icon.tintColor = UIColor.whiteColor;
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_icon];
        _title = [UILabel new];
        _title.text = YTKACELocalized(identifier);
        _title.textColor = [UIColor colorWithWhite:1.0 alpha:0.9];
        _title.font = [UIFont systemFontOfSize:9.0 weight:UIFontWeightSemibold];
        _title.textAlignment = NSTextAlignmentCenter;
        _title.adjustsFontSizeToFitWidth = YES;
        _title.minimumScaleFactor = 0.6;
        [self addSubview:_title];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat side = CGRectGetWidth(self.bounds);
    CGFloat icon = round(side * 0.4);
    _icon.frame = CGRectMake((side - icon) / 2.0, side * 0.16, icon, icon);
    _title.frame = CGRectMake(3.0, side * 0.62, side - 6.0, side * 0.28);
}

@end

@implementation YTKACEShortsLayoutController {
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *_zones;
    NSMutableDictionary<NSString *, YTKACEShortsChip *> *_chips;
    NSMutableDictionary<NSString *, UIView *> *_zoneViews;
    NSMutableDictionary<NSString *, UILabel *> *_zoneLabels;
    UIView *_phone;
    UIView *_playMark;
    NSArray<UIView *> *_titleBars;
    UILabel *_hint;
    YTKACEShortsChip *_dragging;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YTKACELocalized(@"Button Layout");
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:YTKACELocalized(@"Reset") style:UIBarButtonItemStylePlain
               target:self action:@selector(reset)];

    _phone = [UIView new];
    _phone.backgroundColor = UIColor.blackColor;
    _phone.layer.cornerRadius = 26.0;
    _phone.layer.borderWidth = 2.0;
    _phone.layer.borderColor = [UIColor colorWithWhite:0.35 alpha:1.0].CGColor;
    [self.view addSubview:_phone];
    _playMark = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.fill"]];
    _playMark.tintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    _playMark.contentMode = UIViewContentModeScaleAspectFit;
    [_phone addSubview:_playMark];
    NSMutableArray<UIView *> *bars = [NSMutableArray array];
    for (NSUInteger index = 0; index < 2; index++) {
        UIView *bar = [UIView new];
        bar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
        bar.layer.cornerRadius = 3.0;
        [_phone addSubview:bar];
        [bars addObject:bar];
    }
    _titleBars = bars;

    _zoneViews = [NSMutableDictionary dictionary];
    _zoneLabels = [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSString *> *captions = @{
        YTKACEShortsZoneTop: @"Top", YTKACEShortsZoneLeft: @"Left Side",
        YTKACEShortsZoneRight: @"Right Side", YTKACEShortsZoneHidden: @"Hidden"
    };
    for (NSString *zone in @[YTKACEShortsZoneTop, YTKACEShortsZoneLeft, YTKACEShortsZoneRight,
                             YTKACEShortsZoneHidden]) {
        UIView *area = [UIView new];
        area.layer.cornerRadius = 12.0;
        area.layer.borderWidth = 1.0;
        BOOL tray = [zone isEqualToString:YTKACEShortsZoneHidden];
        area.layer.borderColor = (tray ? UIColor.separatorColor
            : [UIColor colorWithWhite:1.0 alpha:0.25]).CGColor;
        area.backgroundColor = tray ? UIColor.secondarySystemFillColor
            : [UIColor colorWithWhite:1.0 alpha:0.05];
        [self.view addSubview:area];
        _zoneViews[zone] = area;
        UILabel *label = [UILabel new];
        label.text = YTKACELocalized(captions[zone]);
        label.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
        label.textColor = tray ? UIColor.secondaryLabelColor : [UIColor colorWithWhite:1.0 alpha:0.5];
        [self.view addSubview:label];
        _zoneLabels[zone] = label;
    }

    _hint = [UILabel new];
    _hint.text = YTKACELocalized(@"Drag a button to the right, left, top, or the hidden tray.");
    _hint.font = [UIFont systemFontOfSize:13.0];
    _hint.textColor = UIColor.secondaryLabelColor;
    _hint.numberOfLines = 0;
    _hint.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:_hint];

    _chips = [NSMutableDictionary dictionary];
    for (NSString *identifier in YTKACEShortsButtonIDs()) {
        YTKACEShortsChip *chip = [[YTKACEShortsChip alloc] initWithIdentifier:identifier];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(panned:)];
        [chip addGestureRecognizer:pan];
        [self.view addSubview:chip];
        _chips[identifier] = chip;
    }
    [self loadZones];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:NO];
    YTKACEApplyAppearance(self);
    self.view.backgroundColor = YTKACEInterfaceBackgroundColor(self.traitCollection);
    [self loadZones];
    [self.view setNeedsLayout];
}

- (void)loadZones {
    NSDictionary<NSString *, NSArray<NSString *> *> *stored = YTKACEShortsButtonZones();
    _zones = [NSMutableDictionary dictionary];
    for (NSString *zone in stored) _zones[zone] = [stored[zone] mutableCopy];
}

- (void)reset {
    YTKACESetShortsButtonZones(nil);
    [self loadZones];
    [UIView animateWithDuration:0.25 animations:^{
        [self layoutChips];
    }];
}

- (CGRect)phoneFrame {
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat available = CGRectGetHeight(bounds) - safe.top - safe.bottom - 230.0;
    CGFloat width = MIN(CGRectGetWidth(bounds) - 48.0, 300.0);
    CGFloat height = MIN(width * 1.78, MAX(available, 320.0));
    width = height / 1.78;
    return CGRectMake(round((CGRectGetWidth(bounds) - width) / 2.0), safe.top + 16.0, width, height);
}

- (CGRect)frameForZone:(NSString *)zone {
    CGRect phone = [self phoneFrame];
    CGFloat width = CGRectGetWidth(phone);
    CGFloat height = CGRectGetHeight(phone);
    CGFloat column = MIN(62.0, width * 0.24);
    if ([zone isEqualToString:YTKACEShortsZoneTop]) {
        return CGRectMake(CGRectGetMinX(phone) + 12.0, CGRectGetMinY(phone) + 30.0, width - 24.0, 58.0);
    }
    CGFloat top = CGRectGetMinY(phone) + 100.0;
    CGFloat columnHeight = height - 100.0 - 70.0;
    if ([zone isEqualToString:YTKACEShortsZoneLeft]) {
        return CGRectMake(CGRectGetMinX(phone) + 8.0, top, column, columnHeight);
    }
    if ([zone isEqualToString:YTKACEShortsZoneRight]) {
        return CGRectMake(CGRectGetMaxX(phone) - 8.0 - column, top, column, columnHeight);
    }
    CGFloat trayWidth = CGRectGetWidth(self.view.bounds) - 48.0;
    return CGRectMake(24.0, CGRectGetMaxY(phone) + 34.0, trayWidth, YTKACEChipStep * 2.0 + 8.0);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect phone = [self phoneFrame];
    _phone.frame = phone;
    CGFloat mark = CGRectGetWidth(phone) * 0.18;
    _playMark.frame = CGRectMake((CGRectGetWidth(phone) - mark) / 2.0,
                                 (CGRectGetHeight(phone) - mark) / 2.0, mark, mark);
    for (NSUInteger index = 0; index < _titleBars.count; index++) {
        _titleBars[index].frame = CGRectMake(14.0, CGRectGetHeight(phone) - 52.0 + 18.0 * index,
                                             CGRectGetWidth(phone) * (index == 0 ? 0.5 : 0.36), 7.0);
    }
    for (NSString *zone in _zoneViews) {
        CGRect frame = [self frameForZone:zone];
        _zoneViews[zone].frame = frame;
        BOOL tray = [zone isEqualToString:YTKACEShortsZoneHidden];
        _zoneLabels[zone].frame = tray
            ? CGRectMake(CGRectGetMinX(frame) + 2.0, CGRectGetMinY(frame) - 20.0, 200.0, 16.0)
            : CGRectMake(CGRectGetMinX(frame) + 4.0, CGRectGetMinY(frame) - 15.0, 120.0, 14.0);
    }
    CGRect tray = [self frameForZone:YTKACEShortsZoneHidden];
    _hint.frame = CGRectMake(24.0, CGRectGetMaxY(tray) + 10.0, CGRectGetWidth(self.view.bounds) - 48.0, 40.0);
    [self layoutChips];
}

// Chip centers for a zone in order; YouTube's column fills from the bottom
// like the real one.
- (NSArray<NSValue *> *)pointsForZone:(NSString *)zone count:(NSUInteger)count side:(CGFloat *)side {
    CGRect frame = [self frameForZone:zone];
    NSMutableArray<NSValue *> *points = [NSMutableArray array];
    if ([zone isEqualToString:YTKACEShortsZoneHidden]) {
        NSUInteger perRow = MAX((NSUInteger)1, (NSUInteger)(CGRectGetWidth(frame) / YTKACEChipStep));
        for (NSUInteger index = 0; index < count; index++) {
            [points addObject:[NSValue valueWithCGPoint:CGPointMake(
                CGRectGetMinX(frame) + 6.0 + YTKACEChipStep * ((CGFloat)(index % perRow) + 0.5),
                CGRectGetMinY(frame) + 4.0 + YTKACEChipStep * ((CGFloat)(index / perRow) + 0.5))]];
        }
        *side = YTKACEChipStep - 6.0;
        return points;
    }
    BOOL row = [zone isEqualToString:YTKACEShortsZoneTop];
    CGFloat length = row ? CGRectGetWidth(frame) : CGRectGetHeight(frame);
    CGFloat step = MIN(YTKACEChipStep, length / (CGFloat)MAX(count, (NSUInteger)1));
    CGFloat across = row ? CGRectGetHeight(frame) : CGRectGetWidth(frame);
    *side = MIN(step - 6.0, across - 8.0);
    for (NSUInteger index = 0; index < count; index++) {
        CGPoint point;
        if (row) {
            point = CGPointMake(CGRectGetMaxX(frame) - step * ((CGFloat)(count - index) - 0.5),
                                CGRectGetMidY(frame));
        } else if ([zone isEqualToString:YTKACEShortsZoneRight]) {
            point = CGPointMake(CGRectGetMidX(frame),
                                CGRectGetMaxY(frame) - step * ((CGFloat)(count - index) - 0.5));
        } else {
            point = CGPointMake(CGRectGetMidX(frame),
                                CGRectGetMinY(frame) + step * ((CGFloat)index + 0.5));
        }
        [points addObject:[NSValue valueWithCGPoint:point]];
    }
    return points;
}

- (void)layoutChips {
    for (NSString *zone in _zones) {
        NSArray<NSString *> *items = _zones[zone];
        CGFloat side = 50.0;
        NSArray<NSValue *> *points = [self pointsForZone:zone count:items.count side:&side];
        for (NSUInteger index = 0; index < items.count; index++) {
            YTKACEShortsChip *chip = _chips[items[index]];
            if (chip == nil || chip == _dragging) continue;
            chip.bounds = CGRectMake(0.0, 0.0, side, side);
            chip.center = points[index].CGPointValue;
            [chip setNeedsLayout];
        }
    }
}

- (NSString *)zoneAtPoint:(CGPoint)point {
    for (NSString *zone in @[YTKACEShortsZoneTop, YTKACEShortsZoneLeft, YTKACEShortsZoneRight,
                             YTKACEShortsZoneHidden]) {
        if (CGRectContainsPoint(CGRectInset([self frameForZone:zone], -18.0, -18.0), point)) return zone;
    }
    return nil;
}

- (NSUInteger)insertionIndexInZone:(NSString *)zone atPoint:(CGPoint)point {
    NSArray<NSString *> *items = _zones[zone];
    if ([zone isEqualToString:YTKACEShortsZoneHidden]) return items.count;
    BOOL row = [zone isEqualToString:YTKACEShortsZoneTop];
    NSUInteger index = 0;
    for (NSString *identifier in items) {
        CGPoint center = _chips[identifier].center;
        if (row ? center.x < point.x : center.y < point.y) index++;
    }
    return index;
}

- (void)panned:(UIPanGestureRecognizer *)pan {
    YTKACEShortsChip *chip = (YTKACEShortsChip *)pan.view;
    if (pan.state == UIGestureRecognizerStateBegan) {
        _dragging = chip;
        [self.view bringSubviewToFront:chip];
        [UIView animateWithDuration:0.15 animations:^{
            chip.transform = CGAffineTransformMakeScale(1.15, 1.15);
        }];
        return;
    }
    if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [pan translationInView:self.view];
        chip.center = CGPointMake(chip.center.x + translation.x, chip.center.y + translation.y);
        [pan setTranslation:CGPointZero inView:self.view];
        return;
    }
    if (pan.state != UIGestureRecognizerStateEnded && pan.state != UIGestureRecognizerStateCancelled) return;
    NSString *target = pan.state == UIGestureRecognizerStateEnded ? [self zoneAtPoint:chip.center] : nil;
    if (target != nil) {
        for (NSString *zone in _zones) [_zones[zone] removeObject:chip.identifier];
        NSUInteger index = [self insertionIndexInZone:target atPoint:chip.center];
        [_zones[target] insertObject:chip.identifier atIndex:MIN(index, _zones[target].count)];
        YTKACESetShortsButtonZones(_zones);
    }
    _dragging = nil;
    [UIView animateWithDuration:0.25 animations:^{
        chip.transform = CGAffineTransformIdentity;
        [self layoutChips];
    }];
}

@end
