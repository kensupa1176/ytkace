#import "CustomFont.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"

#import <CoreText/CoreText.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

NSString * const YTKACEFontFamilyKey = @"YTKACE.Preference.Appearance.FontFamily";
NSString * const YTKACEFontScaleKey = @"YTKACE.Preference.Appearance.FontScale";

static IMP OriginalSystemFont;
static IMP OriginalBoldSystemFont;
static IMP OriginalItalicSystemFont;
static IMP OriginalWeightedSystemFont;
static IMP OriginalNamedFont;
static IMP OriginalDescriptorFont;
static IMP OriginalTextStyleFont;
static IMP OriginalTraitTextStyleFont;

// Read once at launch, so fonts YouTube already made stay consistent.
// With no font picked (or one that's missing) the family stays nil and only
// the size changes.
static NSString *YTKACEFontFamily;
static CGFloat YTKACEFontScale = 1.0;
static NSArray<NSDictionary *> *YTKACEFontFaces;
static NSCache<NSString *, UIFont *> *YTKACEFontCache;
static BOOL YTKACEFontHooksOn;
// Building a replacement goes through UIFont again; don't replace twice.
static __thread NSUInteger YTKACEFontDepth;

static NSURL *YTKACEFontsDirectory(void) {
    return [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Fonts"
                                                                isDirectory:YES];
}

static NSArray<NSURL *> *YTKACEFontFiles(void) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager
        contentsOfDirectoryAtURL:YTKACEFontsDirectory()
      includingPropertiesForKeys:nil
                         options:NSDirectoryEnumerationSkipsHiddenFiles
                           error:nil];
    return items ?: @[];
}

static NSArray<NSString *> *YTKACEFamiliesInFile(NSURL *URL) {
    NSArray *descriptors = CFBridgingRelease(
        CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)URL));
    NSMutableOrderedSet<NSString *> *families = [NSMutableOrderedSet orderedSet];
    for (id descriptor in descriptors) {
        NSString *family = CFBridgingRelease(CTFontDescriptorCopyAttribute(
            (__bridge CTFontDescriptorRef)descriptor, kCTFontFamilyNameAttribute));
        if ([family isKindOfClass:NSString.class] && family.length != 0) {
            [families addObject:family];
        }
    }
    return families.array;
}

NSArray<NSString *> *YTKACEImportedFontFamilies(void) {
    NSMutableOrderedSet<NSString *> *families = [NSMutableOrderedSet orderedSet];
    for (NSURL *URL in YTKACEFontFiles()) {
        [families addObjectsFromArray:YTKACEFamiliesInFile(URL)];
    }
    return families.array;
}

static NSArray<NSDictionary *> *YTKACELoadFontFaces(NSString *family) {
    NSMutableArray<NSDictionary *> *faces = [NSMutableArray array];
    for (NSString *name in [UIFont fontNamesForFamilyName:family]) {
        CTFontRef font = CTFontCreateWithName((__bridge CFStringRef)name, 12.0, NULL);
        if (font == NULL) continue;
        NSDictionary *traits = CFBridgingRelease(CTFontCopyTraits(font));
        CFRelease(font);
        uint32_t symbolic = [traits[(__bridge NSString *)kCTFontSymbolicTrait] unsignedIntValue];
        [faces addObject:@{
            @"name": name,
            @"weight": @([traits[(__bridge NSString *)kCTFontWeightTrait] doubleValue]),
            @"italic": @((symbolic & kCTFontItalicTrait) != 0)
        }];
    }
    return faces;
}

static NSString *YTKACEClosestFace(double weight, BOOL italic) {
    NSString *best = nil;
    double bestScore = DBL_MAX;
    for (NSDictionary *face in YTKACEFontFaces) {
        double score = fabs([face[@"weight"] doubleValue] - weight);
        if ([face[@"italic"] boolValue] != italic) score += 10.0;
        if (score < bestScore) {
            bestScore = score;
            best = face[@"name"];
        }
    }
    return best;
}

static BOOL YTKACEFontReplaceable(UIFont *font) {
    NSString *family = font.familyName;
    if (family.length == 0 || [family isEqualToString:YTKACEFontFamily]) return NO;
    if ([family rangeOfString:@"Mono"].location != NSNotFound) return NO;
    if ([family rangeOfString:@"Emoji"].location != NSNotFound) return NO;
    if ([family hasPrefix:@"."] || [font.fontName hasPrefix:@"."]) return YES;
    // YouTube's own text faces. "YouTube" covers Sans and Marquee, the
    // variable font video titles and headlines are drawn in. Shorts editor
    // fonts are left alone.
    for (NSString *prefix in @[@"YouTube", @"YT Sans", @"YTSans", @"Google Sans", @"Helvetica"]) {
        if ([family hasPrefix:prefix]) return YES;
    }
    return NO;
}

// A variable font (YouTube Marquee) carries its weight in the 'wght' axis,
// and every weight of it shares one name, so the axes have to be read.
static NSDictionary *YTKACEFontVariation(UIFontDescriptor *descriptor) {
    id variation = descriptor.fontAttributes[(__bridge NSString *)kCTFontVariationAttribute];
    return [variation isKindOfClass:NSDictionary.class] ? (NSDictionary *)variation : nil;
}

// 100...900 as in CSS, on UIFont's -0.8...0.8 scale.
static double YTKACEWeightFromCSS(double css) {
    static const double steps[] = {100.0, 200.0, 300.0, 400.0, 500.0, 600.0, 700.0, 800.0, 900.0};
    static const double weights[] = {-0.8, -0.6, -0.4, 0.0, 0.23, 0.3, 0.4, 0.56, 0.62};
    const size_t count = sizeof(steps) / sizeof(steps[0]);
    if (css <= steps[0]) return weights[0];
    for (size_t index = 1; index < count; index++) {
        if (css > steps[index]) continue;
        double position = (css - steps[index - 1]) / (steps[index] - steps[index - 1]);
        return weights[index - 1] + position * (weights[index] - weights[index - 1]);
    }
    return weights[count - 1];
}

static double YTKACEVariationWeight(NSDictionary *variation) {
    // 'wght', the OpenType weight axis.
    const unsigned int axis = 0x77676874;
    for (id key in variation) {
        if (![key respondsToSelector:@selector(unsignedIntValue)]) continue;
        if ([key unsignedIntValue] != axis) continue;
        double css = [variation[key] doubleValue];
        return css >= 1.0 ? YTKACEWeightFromCSS(css) : 0.0;
    }
    return 0.0;
}

static UIFont *YTKACEBuildFont(UIFont *font) {
    UIFontDescriptor *descriptor = font.fontDescriptor;
    id features = descriptor.fontAttributes[UIFontDescriptorFeatureSettingsAttribute];
    NSDictionary *traits = [descriptor objectForKey:UIFontDescriptorTraitsAttribute];
    NSDictionary *variation = YTKACEFontVariation(descriptor);
    double weight = [traits[UIFontWeightTrait] doubleValue];
    if (fabs(weight) < 0.001 && variation != nil) weight = YTKACEVariationWeight(variation);
    // The name alone isn't enough: a variable font keeps one name for every
    // weight and width, so a bold title would be served the first face made.
    NSString *key = [NSString stringWithFormat:@"%@|%.3f|%lu|%.3f|%lu|%lu", font.fontName,
                     font.pointSize, (unsigned long)[[features description] hash], weight,
                     (unsigned long)descriptor.symbolicTraits,
                     (unsigned long)[[variation description] hash]];
    UIFont *cached = [YTKACEFontCache objectForKey:key];
    if (cached != nil) return cached;
    UIFont *result = font;
    if (YTKACEFontReplaceable(font)) {
        BOOL italic = (descriptor.symbolicTraits & UIFontDescriptorTraitItalic) != 0;
        NSString *name = YTKACEClosestFace(weight, italic);
        UIFont *custom = name == nil ? nil
            : ((UIFont *(*)(id, SEL, NSString *, CGFloat))OriginalNamedFont)(
                UIFont.class, @selector(fontWithName:size:), name,
                font.pointSize * YTKACEFontScale);
        if (custom != nil && features != nil) {
            UIFontDescriptor *featured = [custom.fontDescriptor fontDescriptorByAddingAttributes:@{
                UIFontDescriptorFeatureSettingsAttribute: features
            }];
            UIFont *withFeatures = ((UIFont *(*)(id, SEL, UIFontDescriptor *, CGFloat))
                OriginalDescriptorFont)(UIFont.class, @selector(fontWithDescriptor:size:),
                                        featured, 0.0);
            if (withFeatures != nil) custom = withFeatures;
        }
        if (custom != nil) result = custom;
    }
    [YTKACEFontCache setObject:result forKey:key];
    return result;
}

// A resized system font is still one of YouTube's fonts, so a bold copy made
// from it would be resized again. Sizes made here sit 1/4096 pt past a
// 1/16 pt step, where no size YouTube asks for does, and are let through.
static CGFloat YTKACEMarkedFontSize(CGFloat size) {
    return (CGFloat)(round((double)size * 16.0) / 16.0 + 1.0 / 4096.0);
}

static BOOL YTKACEFontSizeMarked(CGFloat size) {
    double units = (double)size * 4096.0;
    return fabs(units - round(units)) < 0.01 && llround(units) % 256 == 1;
}

// No font of its own: YouTube's fonts keep their face and only change size.
static UIFont *YTKACEResizeFont(UIFont *font) {
    CGFloat size = font.pointSize;
    if (size <= 0.0 || YTKACEFontSizeMarked(size) || !YTKACEFontReplaceable(font)) return font;
    return [font fontWithSize:YTKACEMarkedFontSize(size * YTKACEFontScale)] ?: font;
}

static UIFont *YTKACEReplaceFont(UIFont *font) {
    if (font == nil || !YTKACEFontHooksOn || YTKACEFontDepth != 0) return font;
    YTKACEFontDepth++;
    UIFont *result = YTKACEFontFamily != nil ? YTKACEBuildFont(font) : YTKACEResizeFont(font);
    YTKACEFontDepth--;
    return result ?: font;
}

static UIFont *YTKACESystemFont(id receiver, SEL selector, CGFloat size) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, CGFloat))OriginalSystemFont)(
        receiver, selector, size));
}

static UIFont *YTKACEBoldSystemFont(id receiver, SEL selector, CGFloat size) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, CGFloat))OriginalBoldSystemFont)(
        receiver, selector, size));
}

static UIFont *YTKACEItalicSystemFont(id receiver, SEL selector, CGFloat size) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, CGFloat))OriginalItalicSystemFont)(
        receiver, selector, size));
}

static UIFont *YTKACEWeightedSystemFont(id receiver, SEL selector,
                                        CGFloat size, UIFontWeight weight) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, CGFloat, UIFontWeight))
        OriginalWeightedSystemFont)(receiver, selector, size, weight));
}

static UIFont *YTKACENamedFont(id receiver, SEL selector, NSString *name, CGFloat size) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, NSString *, CGFloat))OriginalNamedFont)(
        receiver, selector, name, size));
}

static UIFont *YTKACEDescriptorFont(id receiver, SEL selector,
                                    UIFontDescriptor *descriptor, CGFloat size) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, UIFontDescriptor *, CGFloat))
        OriginalDescriptorFont)(receiver, selector, descriptor, size));
}

static UIFont *YTKACETextStyleFont(id receiver, SEL selector, UIFontTextStyle style) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, UIFontTextStyle))OriginalTextStyleFont)(
        receiver, selector, style));
}

static UIFont *YTKACETraitTextStyleFont(id receiver, SEL selector, UIFontTextStyle style,
                                        UITraitCollection *traits) {
    return YTKACEReplaceFont(((UIFont *(*)(id, SEL, UIFontTextStyle, UITraitCollection *))
        OriginalTraitTextStyleFont)(receiver, selector, style, traits));
}

@interface YTKACEFontPickerDelegate : NSObject <UIFontPickerViewControllerDelegate,
                                                UIDocumentPickerDelegate>
@property(nonatomic, copy) void (^completion)(void);
@end

static YTKACEFontPickerDelegate *YTKACEActiveFontPicker;

@implementation YTKACEFontPickerDelegate

- (void)fontPickerViewControllerDidPickFont:(UIFontPickerViewController *)viewController {
    UIFontDescriptor *descriptor = viewController.selectedFontDescriptor;
    NSString *family = descriptor.fontAttributes[UIFontDescriptorFamilyAttribute] ?:
        [descriptor objectForKey:UIFontDescriptorFamilyAttribute];
    [viewController dismissViewControllerAnimated:YES completion:nil];
    void (^completion)(void) = self.completion;
    YTKACEActiveFontPicker = nil;
    if (![family isKindOfClass:NSString.class] || family.length == 0) return;
    YTKACESetPreferenceObject(YTKACEFontFamilyKey, family);
    if (completion != nil) completion();
}

- (void)fontPickerViewControllerDidCancel:(UIFontPickerViewController *)viewController {
    [viewController dismissViewControllerAnimated:YES completion:nil];
    YTKACEActiveFontPicker = nil;
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    void (^completion)(void) = self.completion;
    YTKACEActiveFontPicker = nil;
    NSURL *source = urls.firstObject;
    if (source == nil) return;
    NSArray<NSString *> *families = YTKACEFamiliesInFile(source);
    if (families.count == 0) {
        YTKACEShowNotice(YTKACELocalized(@"That file isn't a font YTKACE can use."));
        return;
    }
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *directory = YTKACEFontsDirectory();
    [manager createDirectoryAtURL:directory withIntermediateDirectories:YES
                       attributes:nil error:nil];
    NSURL *destination = [directory URLByAppendingPathComponent:source.lastPathComponent];
    if ([manager fileExistsAtPath:destination.path]) {
        CTFontManagerUnregisterFontsForURL((__bridge CFURLRef)destination,
                                           kCTFontManagerScopeProcess, NULL);
        [manager removeItemAtURL:destination error:nil];
    }
    if (![manager copyItemAtURL:source toURL:destination error:nil]) {
        YTKACEShowNotice(YTKACELocalized(@"That file isn't a font YTKACE can use."));
        return;
    }
    CTFontManagerRegisterFontsForURL((__bridge CFURLRef)destination,
                                     kCTFontManagerScopeProcess, NULL);
    YTKACESetPreferenceObject(YTKACEFontFamilyKey, families.firstObject);
    YTKACEShowNotice([NSString stringWithFormat:YTKACELocalized(@"Font added: %@"),
                      families.firstObject]);
    if (completion != nil) completion();
}

- (void)documentPickerWasCancelled:(__unused UIDocumentPickerViewController *)controller {
    YTKACEActiveFontPicker = nil;
}

@end

void YTKACEImportFontFile(UIViewController *controller, void (^completion)(void)) {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeFont] asCopy:YES];
    YTKACEActiveFontPicker = [YTKACEFontPickerDelegate new];
    YTKACEActiveFontPicker.completion = completion;
    picker.delegate = YTKACEActiveFontPicker;
    picker.allowsMultipleSelection = NO;
    [controller presentViewController:picker animated:YES completion:nil];
}

void YTKACEPickInstalledFont(UIViewController *controller, void (^completion)(void)) {
    UIFontPickerViewControllerConfiguration *configuration =
        [UIFontPickerViewControllerConfiguration new];
    configuration.includeFaces = NO;
    UIFontPickerViewController *picker =
        [[UIFontPickerViewController alloc] initWithConfiguration:configuration];
    YTKACEActiveFontPicker = [YTKACEFontPickerDelegate new];
    YTKACEActiveFontPicker.completion = completion;
    picker.delegate = YTKACEActiveFontPicker;
    [controller presentViewController:picker animated:YES completion:nil];
}

static void YTKACEInstallFontHook(NSString *selector, IMP replacement, IMP *original) {
    YTKACEInstallClassHook(@"UIFont", selector, replacement, original);
}

// A font picked from the ones installed on the iPhone is an app's to use only
// after it asks, which a new install with restored settings hasn't. Asking
// makes it usable from the next launch; if the iPhone doesn't have it (a
// font file that wasn't in the backup), say how to bring it back.
static void YTKACERequestMissingFont(NSString *family) {
    UIFontDescriptor *descriptor = [UIFontDescriptor fontDescriptorWithFontAttributes:@{
        UIFontDescriptorFamilyAttribute: family}];
    CTFontManagerRequestFonts((__bridge CFArrayRef)@[descriptor], ^(CFArrayRef unresolved) {
        BOOL found = (unresolved == NULL || CFArrayGetCount(unresolved) == 0) &&
            [UIFont fontNamesForFamilyName:family].count != 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEShowNotice([NSString stringWithFormat:found
                ? YTKACELocalized(@"The font %@ can be used now. Open YouTube again to see it.")
                : YTKACELocalized(@"The font %@ isn't on this iPhone. Add it again in Appearance with Import Font File."),
                family]);
        });
    });
}

void YTKACEInstallCustomFontHooks(void) {
    for (NSURL *URL in YTKACEFontFiles()) {
        CTFontManagerRegisterFontsForURL((__bridge CFURLRef)URL,
                                         kCTFontManagerScopeProcess, NULL);
    }
    double scale = [YTKACEPreferenceObject(YTKACEFontScaleKey) doubleValue];
    YTKACEFontScale = scale >= 50.0 && scale <= 200.0 ? (CGFloat)(scale / 100.0) : 1.0;
    id family = YTKACEPreferenceObject(YTKACEFontFamilyKey);
    NSArray<NSDictionary *> *faces = nil;
    if ([family isKindOfClass:NSString.class] && [family length] != 0) {
        faces = YTKACELoadFontFaces(family);
        if (faces.count == 0) YTKACERequestMissingFont(family);
    }
    // Without a font of its own only the size changes; at 100% that's nothing.
    if (faces.count == 0 && fabs(YTKACEFontScale - 1.0) < 0.001) return;
    if (faces.count != 0) {
        YTKACEFontFaces = faces;
        YTKACEFontCache = [NSCache new];
        YTKACEFontFamily = [family copy];
    }
    YTKACEInstallFontHook(@"fontWithName:size:", (IMP)YTKACENamedFont, &OriginalNamedFont);
    YTKACEInstallFontHook(@"fontWithDescriptor:size:", (IMP)YTKACEDescriptorFont,
                          &OriginalDescriptorFont);
    if (OriginalNamedFont == NULL || OriginalDescriptorFont == NULL) return;
    YTKACEFontHooksOn = YES;
    YTKACEInstallFontHook(@"systemFontOfSize:", (IMP)YTKACESystemFont, &OriginalSystemFont);
    YTKACEInstallFontHook(@"boldSystemFontOfSize:", (IMP)YTKACEBoldSystemFont,
                          &OriginalBoldSystemFont);
    YTKACEInstallFontHook(@"italicSystemFontOfSize:", (IMP)YTKACEItalicSystemFont,
                          &OriginalItalicSystemFont);
    YTKACEInstallFontHook(@"systemFontOfSize:weight:", (IMP)YTKACEWeightedSystemFont,
                          &OriginalWeightedSystemFont);
    YTKACEInstallFontHook(@"preferredFontForTextStyle:", (IMP)YTKACETextStyleFont,
                          &OriginalTextStyleFont);
    YTKACEInstallFontHook(@"preferredFontForTextStyle:compatibleWithTraitCollection:",
                          (IMP)YTKACETraitTextStyleFont, &OriginalTraitTextStyleFont);
}

// The font list shows every choice in its own face, so the one set now
// doesn't make them all look alike.
static UIFont *YTKACEPreviewFont(NSString *family, CGFloat size) {
    if (family.length == 0) {
        // Core Text's system font: the UIFont hooks never see it.
        return (__bridge_transfer UIFont *)CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL);
    }
    NSArray<NSString *> *faces = [UIFont fontNamesForFamilyName:family];
    NSString *face = faces.firstObject;
    for (NSString *name in faces) {
        if ([name containsString:@"W3"] || [name containsString:@"Regular"] || [name hasSuffix:@"-W4"]) {
            face = name;
            break;
        }
    }
    UIFont *font = face != nil ? [UIFont fontWithName:face size:size] : nil;
    return font ?: (__bridge_transfer UIFont *)CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL);
}

@interface YTKACEFontChoiceController : UITableViewController
@property(nonatomic, copy) NSArray<NSString *> *titles;
@property(nonatomic, copy) NSArray<NSString *> *values;
@property(nonatomic, copy) dispatch_block_t changed;
@end

@implementation YTKACEFontChoiceController

- (NSInteger)tableView:(__unused UITableView *)tableView numberOfRowsInSection:(__unused NSInteger)section {
    return (NSInteger)self.titles.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"font"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"font"];
    NSString *family = self.values[(NSUInteger)indexPath.row];
    cell.textLabel.text = YTKACELocalized(self.titles[(NSUInteger)indexPath.row]);
    cell.textLabel.font = YTKACEPreviewFont(family, 19.0);
    cell.detailTextLabel.text = @"あいうえお アイウエオ 永 Aa 123";
    cell.detailTextLabel.font = YTKACEPreviewFont(family, 15.0);
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    id chosen = YTKACEPreferenceObject(YTKACEFontFamilyKey);
    NSString *current = [chosen isKindOfClass:NSString.class] ? chosen : @"";
    cell.accessoryType = [current isEqualToString:family]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    YTKACESetPreferenceObject(YTKACEFontFamilyKey, self.values[(NSUInteger)indexPath.row]);
    [tableView reloadData];
    if (self.changed != nil) self.changed();
}

@end

UIViewController *YTKACEMakeFontChoiceController(NSString *title, NSArray<NSString *> *titles,
                                                 NSArray<NSString *> *values, dispatch_block_t changed) {
    YTKACEFontChoiceController *controller =
        [[YTKACEFontChoiceController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    controller.title = title;
    controller.titles = titles;
    controller.values = values;
    controller.changed = changed;
    return controller;
}
