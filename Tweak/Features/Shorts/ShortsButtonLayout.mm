#import "ShortsButtonLayout.h"
#import "../../Runtime/Preferences.h"

NSString *const YTKACEShortsZoneRight = @"right";
NSString *const YTKACEShortsZoneLeft = @"left";
NSString *const YTKACEShortsZoneTop = @"top";
NSString *const YTKACEShortsZoneHidden = @"hidden";

static NSString *const YTKACEShortsZonesKey = @"YTKACE.Preference.Shorts.ButtonZones";
static NSString *const YTKACEShortsDislikeKey = @"YTKACE.Preference.Shorts.DislikeCount";

NSArray<NSString *> *YTKACEShortsButtonIDs(void) {
    return @[@"Like", @"Dislike", @"Comments", @"Share", @"Save", @"Remix", @"Sound", @"Ask"];
}

NSString *YTKACEShortsButtonSymbol(NSString *identifier) {
    NSDictionary<NSString *, NSString *> *symbols = @{
        @"Like": @"hand.thumbsup", @"Dislike": @"hand.thumbsdown",
        @"Comments": @"text.bubble", @"Share": @"arrowshape.turn.up.right",
        @"Save": @"bookmark", @"Remix": @"arrow.triangle.2.circlepath",
        @"Sound": @"music.note", @"Ask": @"sparkles"
    };
    return symbols[identifier] ?: @"circle";
}

// Dislike is YTKACE's own count, shown by its toggle; the rest have Remove toggles.
static NSString *YTKACEShortsRemoveKey(NSString *identifier) {
    return @{
        @"Like": @"YTKACE.Preference.Shorts.LikeHidden",
        @"Comments": @"YTKACE.Preference.Shorts.CommentsHidden",
        @"Share": @"YTKACE.Preference.Shorts.ShareHidden",
        @"Save": @"YTKACE.Preference.Shorts.SaveHidden",
        @"Remix": @"YTKACE.Preference.Shorts.RemixHidden",
        @"Sound": @"YTKACE.Preference.Shorts.SoundHidden",
        @"Ask": @"YTKACE.Preference.Shorts.AskHidden"
    }[identifier];
}

static BOOL YTKACEShortsButtonHidden(NSString *identifier) {
    if ([identifier isEqualToString:@"Dislike"]) return !YTKACEFeatureEnabled(YTKACEShortsDislikeKey);
    NSString *key = YTKACEShortsRemoveKey(identifier);
    return key != nil && YTKACEFeatureEnabled(key);
}

static void YTKACESetShortsButtonHidden(NSString *identifier, BOOL hidden) {
    if (YTKACEShortsButtonHidden(identifier) == hidden) return;
    if ([identifier isEqualToString:@"Dislike"]) {
        YTKACESetPreference(YTKACEShortsDislikeKey, !hidden);
        return;
    }
    NSString *key = YTKACEShortsRemoveKey(identifier);
    if (key != nil) YTKACESetPreference(key, hidden);
}

BOOL YTKACEShortsButtonsCustomized(void) {
    id stored = YTKACEPreferenceObject(YTKACEShortsZonesKey);
    return [stored isKindOfClass:NSDictionary.class] && [stored count] != 0;
}

NSDictionary<NSString *, NSArray<NSString *> *> *YTKACEShortsButtonZones(void) {
    id stored = YTKACEPreferenceObject(YTKACEShortsZonesKey);
    if (![stored isKindOfClass:NSDictionary.class]) stored = @{};
    NSArray<NSString *> *ids = YTKACEShortsButtonIDs();
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *zones = [NSMutableDictionary dictionary];
    for (NSString *zone in @[YTKACEShortsZoneRight, YTKACEShortsZoneLeft, YTKACEShortsZoneTop,
                             YTKACEShortsZoneHidden]) {
        zones[zone] = [NSMutableArray array];
    }
    NSMutableSet<NSString *> *placed = [NSMutableSet set];
    for (NSString *zone in @[YTKACEShortsZoneRight, YTKACEShortsZoneLeft, YTKACEShortsZoneTop]) {
        id list = stored[zone];
        for (id identifier in [list isKindOfClass:NSArray.class] ? list : @[]) {
            if (![identifier isKindOfClass:NSString.class] || ![ids containsObject:identifier] ||
                [placed containsObject:identifier] || YTKACEShortsButtonHidden(identifier)) continue;
            [zones[zone] addObject:identifier];
            [placed addObject:identifier];
        }
    }
    for (NSString *identifier in ids) {
        if ([placed containsObject:identifier]) continue;
        [zones[YTKACEShortsButtonHidden(identifier) ? YTKACEShortsZoneHidden
                                                    : YTKACEShortsZoneRight] addObject:identifier];
    }
    return zones;
}

void YTKACESetShortsButtonZones(NSDictionary<NSString *, NSArray<NSString *> *> *zones) {
    NSArray<NSString *> *hidden = zones[YTKACEShortsZoneHidden] ?: @[];
    for (NSString *identifier in YTKACEShortsButtonIDs()) {
        YTKACESetShortsButtonHidden(identifier, zones != nil && [hidden containsObject:identifier]);
    }
    if (zones == nil) {
        YTKACESetPreferenceObject(YTKACEShortsZonesKey, nil);
        return;
    }
    YTKACESetPreferenceObject(YTKACEShortsZonesKey, @{
        YTKACEShortsZoneRight: zones[YTKACEShortsZoneRight] ?: @[],
        YTKACEShortsZoneLeft: zones[YTKACEShortsZoneLeft] ?: @[],
        YTKACEShortsZoneTop: zones[YTKACEShortsZoneTop] ?: @[]
    });
}
