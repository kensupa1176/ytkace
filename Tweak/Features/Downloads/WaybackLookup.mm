#import "WaybackLookup.h"
#import "../../Runtime/Preferences.h"
#import "../../YTKACE.h"
#import "DownloadLog.h"

// Recovers what the Wayback Machine kept of a video's watch page. The
// archive's availability API (or its CDX index, when that API gives up) is
// asked for a capture of the page, the earliest and then the newest; the
// capture is read as it was saved ("id_": no archive toolbar), and the
// title, channel, description and thumbnail address are taken from its
// HTML. Captures of consent, sign-in and "video isn't available" pages are
// passed over. Thumbnails are the archive's copies, never i.ytimg.com.
// Every request goes to archive.org or web.archive.org; a redirect that
// would leave the archive is stopped. Answers are kept in YTKACE's Cache
// folder (wayback.plist), so Clear Cache forgets them.

static NSString *const YTKACEWaybackRoot = @"https://web.archive.org/web/";
static NSString *const YTKACEWaybackEarliest = @"1996";
static const NSUInteger YTKACEWaybackParallel = 3;
static const NSUInteger YTKACEWaybackPageReads = 3;
static const NSUInteger YTKACEWaybackRequestLimit = 14;
static const NSUInteger YTKACEWaybackDescriptionLimit = 300;
static const NSUInteger YTKACEWaybackCacheLimit = 3000;
static const NSUInteger YTKACEWaybackPageLimit = 8 * 1024 * 1024;
static const NSTimeInterval YTKACEWaybackTimeout = 15.0;
static const NSTimeInterval YTKACEWaybackSpacing = 0.25;
static const NSTimeInterval YTKACEWaybackRetryAge = 7.0 * 24.0 * 60.0 * 60.0;
static const NSTimeInterval YTKACEWaybackFailureHold = 10.0 * 60.0;

typedef NS_ENUM(NSInteger, YTKACEWaybackPageKind) {
    // It names the video: a title at least.
    YTKACEWaybackPageUseful,
    // A consent, sign-in, captcha or "video isn't available" page, or one
    // the capture redirected away to: nothing worth opening.
    YTKACEWaybackPageError,
    // A page nothing could be read from (a layout not known here). It may
    // still be worth opening.
    YTKACEWaybackPageUnknown
};

// ---- Text

static BOOL YTKACEWaybackValidID(NSString *videoID) {
    if (videoID.length != 11) return NO;
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invalid = [[NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
    });
    return [videoID rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static NSRegularExpression *YTKACEWaybackRegex(NSString *pattern) {
    static NSMutableDictionary<NSString *, NSRegularExpression *> *compiled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        compiled = [NSMutableDictionary dictionary];
    });
    NSRegularExpression *expression = nil;
    @synchronized (compiled) {
        expression = compiled[pattern];
        if (expression == nil) {
            expression = [NSRegularExpression regularExpressionWithPattern:pattern
                options:NSRegularExpressionCaseInsensitive error:nil];
            if (expression != nil) compiled[pattern] = expression;
        }
    }
    return expression;
}

// The first group of the pattern's first match.
static NSString *YTKACEWaybackFind(NSString *text, NSString *pattern) {
    NSRegularExpression *expression = YTKACEWaybackRegex(pattern);
    if (expression == nil || text.length == 0) return nil;
    NSTextCheckingResult *match = [expression firstMatchInString:text options:0
                                                           range:NSMakeRange(0, text.length)];
    if (match == nil || match.numberOfRanges < 2) return nil;
    NSRange range = [match rangeAtIndex:1];
    return range.location == NSNotFound ? nil : [text substringWithRange:range];
}

static NSString *YTKACEWaybackReplace(NSString *text, NSString *pattern, NSString *replacement) {
    NSRegularExpression *expression = YTKACEWaybackRegex(pattern);
    if (expression == nil || text.length == 0) return text;
    return [expression stringByReplacingMatchesInString:text options:0
                                                  range:NSMakeRange(0, text.length)
                                           withTemplate:replacement];
}

static NSString *YTKACEWaybackCharacter(uint32_t point) {
    if (point == 0 || point > 0x10FFFF || (point >= 0xD800 && point <= 0xDFFF)) return nil;
    if (point <= 0xFFFF) {
        unichar single = (unichar)point;
        return [NSString stringWithCharacters:&single length:1];
    }
    point -= 0x10000;
    unichar pair[2] = {(unichar)(0xD800 + (point >> 10)), (unichar)(0xDC00 + (point & 0x3FF))};
    return [NSString stringWithCharacters:pair length:2];
}

static BOOL YTKACEWaybackNumber(NSString *digits, BOOL hex, uint32_t *value) {
    if (digits.length == 0 || digits.length > 8) return NO;
    uint32_t result = 0;
    for (NSUInteger index = 0; index < digits.length; index++) {
        unichar character = [digits characterAtIndex:index];
        uint32_t digit = 0;
        if (character >= '0' && character <= '9') {
            digit = (uint32_t)(character - '0');
        } else if (hex && character >= 'a' && character <= 'f') {
            digit = (uint32_t)(character - 'a' + 10);
        } else if (hex && character >= 'A' && character <= 'F') {
            digit = (uint32_t)(character - 'A' + 10);
        } else {
            return NO;
        }
        result = result * (hex ? 16 : 10) + digit;
    }
    *value = result;
    return YES;
}

// &amp;, &#39;, &#x2F; and the other entities YouTube's pages use.
static NSString *YTKACEWaybackDecodeEntities(NSString *text) {
    if (text.length == 0 || [text rangeOfString:@"&"].location == NSNotFound) return text;
    static NSDictionary<NSString *, NSNumber *> *named;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        named = @{@"amp": @(0x26), @"lt": @(0x3C), @"gt": @(0x3E), @"quot": @(0x22),
                  @"apos": @(0x27), @"nbsp": @(0xA0), @"hellip": @(0x2026),
                  @"mdash": @(0x2014), @"ndash": @(0x2013), @"lsquo": @(0x2018),
                  @"rsquo": @(0x2019), @"ldquo": @(0x201C), @"rdquo": @(0x201D),
                  @"laquo": @(0xAB), @"raquo": @(0xBB), @"middot": @(0xB7),
                  @"bull": @(0x2022), @"copy": @(0xA9), @"reg": @(0xAE),
                  @"trade": @(0x2122)};
    });
    NSUInteger length = text.length;
    NSMutableString *result = [NSMutableString stringWithCapacity:length];
    NSUInteger index = 0;
    while (index < length) {
        NSRange amp = [text rangeOfString:@"&" options:NSLiteralSearch
                                    range:NSMakeRange(index, length - index)];
        if (amp.location == NSNotFound) {
            [result appendString:[text substringFromIndex:index]];
            break;
        }
        [result appendString:[text substringWithRange:NSMakeRange(index, amp.location - index)]];
        NSUInteger limit = MIN(length, amp.location + 12);
        NSRange semicolon = [text rangeOfString:@";" options:NSLiteralSearch
            range:NSMakeRange(amp.location + 1, limit - amp.location - 1)];
        NSString *replacement = nil;
        if (semicolon.location != NSNotFound) {
            NSString *name = [text substringWithRange:
                NSMakeRange(amp.location + 1, semicolon.location - amp.location - 1)];
            if (name.length > 1 && [name characterAtIndex:0] == '#') {
                unichar marker = [name characterAtIndex:1];
                BOOL hex = marker == 'x' || marker == 'X';
                uint32_t point = 0;
                if (YTKACEWaybackNumber([name substringFromIndex:hex ? 2 : 1], hex, &point)) {
                    replacement = YTKACEWaybackCharacter(point);
                }
            } else if (name.length != 0) {
                NSNumber *point = named[name] ?: named[name.lowercaseString];
                if (point != nil) replacement = YTKACEWaybackCharacter(point.unsignedIntValue);
            }
        }
        if (replacement != nil) {
            [result appendString:replacement];
            index = semicolon.location + 1;
        } else {
            [result appendString:@"&"];
            index = amp.location + 1;
        }
    }
    return result;
}

// The body of a JSON string (what's between its quotes), unescaped.
static NSString *YTKACEWaybackJSONText(NSString *body) {
    if (body == nil) return nil;
    NSData *data = [[NSString stringWithFormat:@"\"%@\"", body]
        dataUsingEncoding:NSUTF8StringEncoding];
    id value = data.length == 0 ? nil : [NSJSONSerialization JSONObjectWithData:data
        options:NSJSONReadingFragmentsAllowed error:nil];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

// A JSON string field found anywhere in the page, by its name.
static NSString *YTKACEWaybackJSONField(NSString *html, NSString *key) {
    NSString *pattern = [NSString stringWithFormat:
        @"\"%@\"\\s*:\\s*\"([^\"\\\\]*+(?:\\\\.[^\"\\\\]*+)*+)\"", key];
    return YTKACEWaybackJSONText(YTKACEWaybackFind(html, pattern));
}

static NSString *YTKACEWaybackSingleLine(NSString *text) {
    if (text.length == 0) return nil;
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:
             NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if (part.length != 0) [words addObject:part];
    }
    NSString *line = [words componentsJoinedByString:@" "];
    return line.length != 0 ? line : nil;
}

static NSString *YTKACEWaybackParagraphs(NSString *text) {
    if (text.length == 0) return nil;
    NSString *unified = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
        stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    unified = YTKACEWaybackReplace(unified, @"\\n[ \\t]*\\n(?:[ \\t]*\\n)+", @"\n\n");
    unified = [unified stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return unified.length != 0 ? unified : nil;
}

// At most `limit` characters, with an ellipsis when cut.
static NSString *YTKACEWaybackClip(NSString *text, NSUInteger limit) {
    if (text.length <= limit || limit < 2) return text;
    NSUInteger cut = [text rangeOfComposedCharacterSequenceAtIndex:limit - 1].location;
    NSString *head = [[text substringToIndex:cut] stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [head stringByAppendingString:@"…"];
}

// HTML (an old page's description) as plain text.
static NSString *YTKACEWaybackHTMLText(NSString *fragment) {
    if (fragment.length == 0) return nil;
    NSString *text = YTKACEWaybackReplace(fragment, @"<br\\s*/?>", @"\n");
    text = YTKACEWaybackReplace(text, @"<[^>]*>", @"");
    return YTKACEWaybackDecodeEntities(text);
}

static BOOL YTKACEWaybackHasAny(NSString *text, NSArray<NSString *> *markers) {
    if (text.length == 0) return NO;
    for (NSString *marker in markers) {
        if ([text rangeOfString:marker options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

// What YouTube shows when there's no real title or description.
static BOOL YTKACEWaybackGenericTitle(NSString *title) {
    static NSSet<NSString *> *generic;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        generic = [NSSet setWithArray:@[
            @"youtube", @"- youtube", @"youtube -", @"youtube - broadcast yourself",
            @"youtube - broadcast yourself.", @"broadcast yourself", @"broadcast yourself.",
            @"before you continue to youtube", @"before you continue", @"video unavailable",
            @"private video", @"deleted video", @"youtube music", @"untitled"
        ]];
    });
    return title.length == 0 || [generic containsObject:title.lowercaseString];
}

static BOOL YTKACEWaybackGenericDescription(NSString *description) {
    return description.length == 0 ||
        [description.lowercaseString hasPrefix:@"enjoy the videos and music you love"] ||
        [description.lowercaseString hasPrefix:@"share your videos with friends, family, and the world"];
}

// A title from a meta tag (already decoded) or the page's JSON: as it is,
// when it's real.
static NSString *YTKACEWaybackTitle(NSString *raw) {
    NSString *title = YTKACEWaybackSingleLine(raw);
    return YTKACEWaybackGenericTitle(title) ? nil : title;
}

// A title from <title>: without YouTube's " - YouTube" (or the old
// "YouTube - ") around it.
static NSString *YTKACEWaybackDocumentTitle(NSString *raw) {
    NSString *title = YTKACEWaybackSingleLine(YTKACEWaybackDecodeEntities(raw));
    if (YTKACEWaybackGenericTitle(title)) return nil;
    title = YTKACEWaybackReplace(title, @"\\s*[-–—]\\s*YouTube\\s*$", @"");
    title = YTKACEWaybackReplace(title, @"^\\s*YouTube\\s*[-–—]\\s*", @"");
    title = YTKACEWaybackSingleLine(title);
    return YTKACEWaybackGenericTitle(title) ? nil : title;
}

// ---- Page

// The attributes of every <meta> and <link> tag: names lowercased, values
// decoded.
static NSArray<NSDictionary<NSString *, NSString *> *> *YTKACEWaybackTags(NSString *html) {
    NSRegularExpression *tagPattern = YTKACEWaybackRegex(@"<(?:meta|link)\\b[^>]*>");
    NSRegularExpression *attributePattern = YTKACEWaybackRegex(
        @"([a-z_:][-a-z0-9_:.]*)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))");
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *tags = [NSMutableArray array];
    if (tagPattern == nil || attributePattern == nil || html.length == 0) return tags;
    [tagPattern enumerateMatchesInString:html options:0 range:NSMakeRange(0, html.length)
        usingBlock:^(NSTextCheckingResult *match, __unused NSMatchingFlags flags, BOOL *stop) {
        NSString *tag = [html substringWithRange:match.range];
        NSMutableDictionary<NSString *, NSString *> *attributes = [NSMutableDictionary dictionary];
        for (NSTextCheckingResult *attribute in [attributePattern matchesInString:tag options:0
                 range:NSMakeRange(0, tag.length)]) {
            NSString *name = [tag substringWithRange:[attribute rangeAtIndex:1]].lowercaseString;
            if (attributes[name] != nil) continue;
            for (NSUInteger group = 2; group <= 4; group++) {
                NSRange range = [attribute rangeAtIndex:group];
                if (range.location == NSNotFound) continue;
                attributes[name] = YTKACEWaybackDecodeEntities([tag substringWithRange:range]);
                break;
            }
        }
        if (attributes.count != 0) [tags addObject:attributes];
        if (tags.count >= 3000) *stop = YES;
    }];
    return tags;
}

// `value` of the first tag whose `attribute` is `name` (any case).
static NSString *YTKACEWaybackTagValue(NSArray<NSDictionary<NSString *, NSString *> *> *tags,
                                       NSString *attribute, NSString *name, NSString *value) {
    for (NSDictionary<NSString *, NSString *> *tag in tags) {
        NSString *key = tag[attribute];
        if (key == nil || [key caseInsensitiveCompare:name] != NSOrderedSame) continue;
        NSString *content = [tag[value] stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (content.length != 0) return content;
    }
    return nil;
}

// An og: or twitter: tag's content, whether the page names it with
// property= or name=.
static NSString *YTKACEWaybackOpenGraph(NSArray<NSDictionary<NSString *, NSString *> *> *tags,
                                        NSString *name) {
    return YTKACEWaybackTagValue(tags, @"property", name, @"content") ?:
        YTKACEWaybackTagValue(tags, @"name", name, @"content");
}

// The tags inside the page's itemprop="author" block (the channel).
static NSArray<NSDictionary<NSString *, NSString *> *> *YTKACEWaybackAuthorTags(NSString *html) {
    NSRegularExpression *expression = YTKACEWaybackRegex(@"itemprop\\s*=\\s*[\"']?author\\b[^>]*>");
    NSTextCheckingResult *match = html.length == 0 ? nil
        : [expression firstMatchInString:html options:0 range:NSMakeRange(0, html.length)];
    if (match == nil) return @[];
    NSUInteger start = NSMaxRange(match.range);
    NSString *scope = [html substringWithRange:
        NSMakeRange(start, MIN((NSUInteger)1500, html.length - start))];
    // Only up to the block's end, not the tags of what follows it.
    for (NSString *closing in @[@"</span>", @"</div>"]) {
        NSRange end = [scope rangeOfString:closing options:NSCaseInsensitiveSearch];
        if (end.location != NSNotFound) scope = [scope substringToIndex:end.location];
    }
    return YTKACEWaybackTags(scope);
}

// A name from a channel's address, when nothing better is found: "@handle",
// or the old /user/ and /c/ names. Channel IDs aren't names.
static NSString *YTKACEWaybackChannelFromAddress(NSString *address) {
    NSString *handle = YTKACEWaybackFind(address, @"/(@[^/?#\\s\"']+)");
    if (handle.length > 1) return handle.stringByRemovingPercentEncoding ?: handle;
    NSString *name = YTKACEWaybackFind(address, @"/(?:user|c)/([^/?#\\s\"']+)");
    return name.length != 0 ? (name.stringByRemovingPercentEncoding ?: name) : nil;
}

// Where a JSON object (or array) that starts at `start` ends, past its
// closing bracket. Strings are skipped, so brackets inside them don't count.
static NSUInteger YTKACEWaybackObjectEnd(const uint8_t *bytes, NSUInteger length, NSUInteger start) {
    NSUInteger depth = 0;
    BOOL quoted = NO;
    for (NSUInteger index = start; index < length; index++) {
        uint8_t byte = bytes[index];
        if (quoted) {
            if (byte == '\\') {
                index++;
            } else if (byte == '"') {
                quoted = NO;
            }
            continue;
        }
        if (byte == '"') {
            quoted = YES;
        } else if (byte == '{' || byte == '[') {
            depth++;
        } else if (byte == '}' || byte == ']') {
            if (depth == 0) return NSNotFound;
            depth--;
            if (depth == 0) return index + 1;
        }
    }
    return NSNotFound;
}

static BOOL YTKACEWaybackSpace(uint8_t byte) {
    return byte == ' ' || byte == '\t' || byte == '\n' || byte == '\r';
}

// The object assigned to `marker` in the page's scripts, as in
// `var ytInitialPlayerResponse = {...};` or
// `window["ytInitialPlayerResponse"] = {...};`. Only real JSON is taken.
static NSDictionary *YTKACEWaybackScriptObject(NSData *data, NSString *marker) {
    NSData *needle = [marker dataUsingEncoding:NSUTF8StringEncoding];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;
    NSUInteger from = 0;
    for (NSUInteger tries = 0; tries < 8 && needle.length != 0 && from < length; tries++) {
        NSRange found = [data rangeOfData:needle options:0 range:NSMakeRange(from, length - from)];
        if (found.location == NSNotFound) return nil;
        from = NSMaxRange(found);
        NSUInteger index = from;
        while (index < length && (bytes[index] == '"' || bytes[index] == '\'' ||
                                  bytes[index] == ']' || YTKACEWaybackSpace(bytes[index]))) {
            index++;
        }
        if (index >= length || bytes[index] != '=') continue;
        index++;
        while (index < length && YTKACEWaybackSpace(bytes[index])) index++;
        if (index >= length || bytes[index] != '{') continue;
        NSUInteger end = YTKACEWaybackObjectEnd(bytes, length, index);
        if (end == NSNotFound) continue;
        id object = [NSJSONSerialization JSONObjectWithData:
            [data subdataWithRange:NSMakeRange(index, end - index)] options:0 error:nil];
        if ([object isKindOfClass:NSDictionary.class]) return object;
    }
    return nil;
}

static id YTKACEWaybackDig(id object, NSArray<NSString *> *path) {
    id value = object;
    for (NSString *key in path) {
        if (![value isKindOfClass:NSDictionary.class]) return nil;
        value = ((NSDictionary *)value)[key];
    }
    return value;
}

static NSString *YTKACEWaybackDigString(id object, NSArray<NSString *> *path) {
    id value = YTKACEWaybackDig(object, path);
    return [value isKindOfClass:NSString.class] && [value length] != 0 ? value : nil;
}

static NSDictionary *YTKACEWaybackDigDictionary(id object, NSArray<NSString *> *path) {
    id value = YTKACEWaybackDig(object, path);
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

// The page as gzip, when the archive handed it over still compressed.
static NSData *YTKACEWaybackGunzip(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;
    if (length < 18 || bytes[0] != 0x1f || bytes[1] != 0x8b) return data;
    if (bytes[2] != 8) return nil;
    uint8_t flags = bytes[3];
    NSUInteger offset = 10;
    if (flags & 0x04) {
        NSUInteger extra = (NSUInteger)bytes[offset] | ((NSUInteger)bytes[offset + 1] << 8);
        offset += 2 + extra;
    }
    for (uint8_t flag = 0x08; flag <= 0x10; flag <<= 1) {
        if (!(flags & flag)) continue;
        while (offset < length && bytes[offset] != 0) offset++;
        offset++;
    }
    if (flags & 0x02) offset += 2;
    if (offset + 8 >= length) return nil;
    NSData *deflated = [data subdataWithRange:NSMakeRange(offset, length - offset - 8)];
    return [deflated decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmZlib error:nil];
}

static NSString *YTKACEWaybackAbsolute(NSString *address) {
    NSString *trimmed = [address stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed hasPrefix:@"//"]) trimmed = [@"https:" stringByAppendingString:trimmed];
    NSString *lower = trimmed.lowercaseString;
    return [lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"] ? trimmed : nil;
}

// What a capture's HTML says about the video: "kind" (a
// YTKACEWaybackPageKind) and any of "title", "channel", "description" and
// "image" (the og:image address, as YouTube gave it). `original` is the
// address the capture is of, after any redirects.
static NSDictionary *YTKACEWaybackReadPage(NSData *raw, NSString *original, NSString *videoID) {
    NSDictionary *error = @{@"kind": @(YTKACEWaybackPageError)};
    NSDictionary *unknown = @{@"kind": @(YTKACEWaybackPageUnknown)};
    // Redirected to a consent, sign-in or captcha page, or away from the
    // video altogether (the home page, for some removed videos). The ID is
    // compared as written: the archive's indexes ignore case, so they can
    // answer with another video whose ID differs only in case.
    if (original.length == 0 || [original rangeOfString:videoID].location == NSNotFound ||
        YTKACEWaybackHasAny(original, @[@"consent.youtube.com", @"consent.google.",
                                       @"accounts.google.com", @"google.com/sorry",
                                       @"/das_captcha"])) {
        return error;
    }
    NSData *data = YTKACEWaybackGunzip(raw);
    if (data.length == 0 || data.length > YTKACEWaybackPageLimit) return unknown;
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html == nil) {
        NSString *converted = nil;
        BOOL lossy = NO;
        [NSString stringEncodingForData:data
                        encodingOptions:@{
                            NSStringEncodingDetectionSuggestedEncodingsKey: @[@(NSUTF8StringEncoding)],
                            NSStringEncodingDetectionAllowLossyKey: @YES
                        }
                        convertedString:&converted
                    usedLossyConversion:&lossy];
        html = converted;
    }
    if (html.length == 0) return unknown;
    if ([html rangeOfString:videoID].location == NSNotFound) return error;

    NSArray<NSDictionary<NSString *, NSString *> *> *tags = YTKACEWaybackTags(html);
    NSArray<NSDictionary<NSString *, NSString *> *> *authorTags = YTKACEWaybackAuthorTags(html);
    // The player's JSON: ytInitialPlayerResponse since 2020, before that
    // ytplayer.config, whose "args" has it as a string ("player_response")
    // and, older still, "title" and "author" themselves.
    NSDictionary *player = YTKACEWaybackScriptObject(data, @"ytInitialPlayerResponse");
    NSDictionary *args = nil;
    if (player == nil) {
        args = YTKACEWaybackDigDictionary(YTKACEWaybackScriptObject(data, @"ytplayer.config"), @[@"args"]);
        NSData *json = [YTKACEWaybackDigString(args, @[@"player_response"])
            dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = json.length == 0 ? nil
            : [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
        if ([parsed isKindOfClass:NSDictionary.class]) player = parsed;
    }
    NSDictionary *details = YTKACEWaybackDigDictionary(player, @[@"videoDetails"]);
    NSString *detailsID = YTKACEWaybackDigString(details, @[@"videoId"]);
    if (detailsID != nil && ![detailsID isEqualToString:videoID]) {
        player = nil;
        details = nil;
    }
    NSDictionary *micro = YTKACEWaybackDigDictionary(player,
        @[@"microformat", @"playerMicroformatRenderer"]);

    NSString *title = YTKACEWaybackTitle(YTKACEWaybackOpenGraph(tags, @"og:title"));
    if (title == nil) {
        title = YTKACEWaybackTitle(YTKACEWaybackTagValue(tags, @"name", @"title", @"content"));
        // 2006-2007 pages wrote it with everything but letters and digits taken
        // out ("Meatthezoo"); their <title> has it as written.
        NSString *document = title == nil ? nil
            : YTKACEWaybackDocumentTitle(YTKACEWaybackFind(html, @"<title\\b[^>]*>([^<]{1,600})</title>"));
        NSCharacterSet *other = NSCharacterSet.alphanumericCharacterSet.invertedSet;
        if (document != nil && [[[document componentsSeparatedByCharactersInSet:other]
                componentsJoinedByString:@""] isEqualToString:title]) {
            title = document;
        }
    }
    if (title == nil) title = YTKACEWaybackTitle(YTKACEWaybackDigString(details, @[@"title"]));
    if (title == nil) title = YTKACEWaybackTitle(YTKACEWaybackDigString(micro, @[@"title", @"simpleText"]));
    if (title == nil) title = YTKACEWaybackTitle(YTKACEWaybackDigString(args, @[@"title"]));
    if (title == nil) title = YTKACEWaybackTitle(YTKACEWaybackOpenGraph(tags, @"twitter:title"));
    if (title == nil) {
        // Only <title> is left: not when the page says the video is gone or
        // asks for consent, whose own titles aren't the video's.
        NSString *status = YTKACEWaybackDigString(player, @[@"playabilityStatus", @"status"]);
        BOOL unplayable = status != nil && ![status isEqualToString:@"OK"] && details == nil;
        if (unplayable || YTKACEWaybackHasAny(html, @[
                @"action=\"https://consent.youtube.com", @"action=\"https://consent.google.",
                @"consent.youtube.com/save", @"This video isn't available",
                @"This video isn’t available", @"This video isn&#39;t available",
                @"This video is unavailable",
                @"This video is no longer available", @"This video has been removed",
                @"This video is private", @"Video unavailable", @"id=\"unavailable-message\""])) {
            return error;
        }
        title = YTKACEWaybackDocumentTitle(YTKACEWaybackFind(html, @"<title\\b[^>]*>([^<]{1,600})</title>"));
    }

    NSString *channel = YTKACEWaybackTagValue(authorTags, @"itemprop", @"name", @"content");
    if (channel == nil) channel = YTKACEWaybackDigString(micro, @[@"ownerChannelName"]);
    if (channel == nil) channel = YTKACEWaybackDigString(details, @[@"author"]);
    if (channel == nil) channel = YTKACEWaybackDigString(args, @[@"author"]);
    // The uploader's link in older layouts: 2014-2019, 2012-2013, 2010-2011
    // and 2009.
    for (NSString *pattern in @[
             @"class\\s*=\\s*\"yt-user-info\"[^>]*>\\s*<a\\b[^>]*>([^<]{1,200})</a>",
             @"id\\s*=\\s*\"watch7-user-header\"[\\s\\S]{0,1500}?class\\s*=\\s*\"[^\"]*yt-user-name[^\"]*\"[^>]*>([^<]{1,200})<",
             @"id\\s*=\\s*\"watch-username\"[^>]*>\\s*(?:<strong>)?\\s*([^<]{1,200})<",
             @"id\\s*=\\s*\"watch-channel-stats\"[^>]*>\\s*<a\\b[^>]*>([^<]{1,200})</a>"]) {
        if (channel != nil) break;
        channel = YTKACEWaybackSingleLine(YTKACEWaybackDecodeEntities(YTKACEWaybackFind(html, pattern)));
    }
    if (channel == nil) channel = YTKACEWaybackJSONField(html, @"ownerChannelName");
    // Anywhere in the page "author" can be someone else's; only when the
    // player's own details weren't there to say.
    if (channel == nil && details == nil) channel = YTKACEWaybackJSONField(html, @"author");
    if (channel == nil) {
        channel = YTKACEWaybackChannelFromAddress(
            YTKACEWaybackTagValue(authorTags, @"itemprop", @"url", @"href"));
    }
    channel = YTKACEWaybackSingleLine(channel);

    NSString *description = YTKACEWaybackDigString(details, @[@"shortDescription"]);
    if (description == nil) description = YTKACEWaybackDigString(micro, @[@"description", @"simpleText"]);
    if (description == nil && details == nil) {
        description = YTKACEWaybackJSONField(html, @"shortDescription");
    }
    if (description == nil) {
        description = YTKACEWaybackHTMLText(YTKACEWaybackFind(html,
            @"<p\\b[^>]*id\\s*=\\s*\"eow-description\"[^>]*>([\\s\\S]{0,30000}?)</p>"));
    }
    description = YTKACEWaybackParagraphs(description);
    if (YTKACEWaybackGenericDescription(description)) {
        description = YTKACEWaybackParagraphs(YTKACEWaybackOpenGraph(tags, @"og:description") ?:
            YTKACEWaybackTagValue(tags, @"name", @"description", @"content"));
    }
    if (YTKACEWaybackGenericDescription(description)) description = nil;
    description = YTKACEWaybackClip(description, YTKACEWaybackDescriptionLimit);

    NSString *image = YTKACEWaybackOpenGraph(tags, @"og:image");
    if (image == nil) image = YTKACEWaybackOpenGraph(tags, @"twitter:image");
    if (image == nil) image = YTKACEWaybackTagValue(tags, @"itemprop", @"thumbnailUrl", @"href");
    if (image == nil) {
        id thumbnails = YTKACEWaybackDig(micro, @[@"thumbnail", @"thumbnails"]);
        if ([thumbnails isKindOfClass:NSArray.class]) {
            image = YTKACEWaybackDigString([(NSArray *)thumbnails lastObject], @[@"url"]);
        }
    }
    image = YTKACEWaybackAbsolute(image);

    if (title == nil) return unknown;
    NSMutableDictionary *page = [NSMutableDictionary dictionary];
    page[@"kind"] = @(YTKACEWaybackPageUseful);
    page[@"title"] = title;
    if (channel != nil) page[@"channel"] = channel;
    if (description != nil) page[@"description"] = description;
    if (image != nil) page[@"image"] = image;
    return page;
}

// ---- Archive addresses

// The time and the archived address of a web.archive.org/web/ address.
static NSDictionary<NSString *, NSString *> *YTKACEWaybackSplitAddress(NSString *address) {
    NSRegularExpression *expression = YTKACEWaybackRegex(
        @"^https?://web\\.archive\\.org/web/([0-9]{4,14})(?:[a-z]{2}_)?/(.+)$");
    NSTextCheckingResult *match = address.length == 0 ? nil
        : [expression firstMatchInString:address options:0 range:NSMakeRange(0, address.length)];
    if (match == nil || match.numberOfRanges < 3) return nil;
    NSString *original = [address substringWithRange:[match rangeAtIndex:2]];
    NSString *lower = original.lowercaseString;
    if (![lower hasPrefix:@"http://"] && ![lower hasPrefix:@"https://"]) {
        original = [@"http://" stringByAppendingString:original];
    }
    return @{@"timestamp": [address substringWithRange:[match rangeAtIndex:1]], @"original": original};
}

// One capture however its address is written (scheme, www.).
static NSString *YTKACEWaybackCaptureKey(NSString *timestamp, NSString *original) {
    NSString *address = YTKACEWaybackReplace(original, @"^https?://(?:www\\.)?", @"");
    return [NSString stringWithFormat:@"%@|%@", timestamp, address];
}

static NSString *YTKACEWaybackArchived(NSString *timestamp, NSString *mode, NSString *original) {
    return [NSString stringWithFormat:@"%@%@%@/%@", YTKACEWaybackRoot, timestamp, mode, original];
}

static NSDate *YTKACEWaybackDate(NSString *timestamp) {
    static NSCharacterSet *nonDigits;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
    });
    if (timestamp.length < 4 || timestamp.length > 14 ||
        [timestamp rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
        return nil;
    }
    NSInteger values[6] = {0, 1, 1, 0, 0, 0};
    const NSUInteger widths[6] = {4, 2, 2, 2, 2, 2};
    NSUInteger offset = 0;
    for (NSUInteger part = 0; part < 6 && offset + widths[part] <= timestamp.length; part++) {
        values[part] = [timestamp substringWithRange:NSMakeRange(offset, widths[part])].integerValue;
        offset += widths[part];
    }
    NSDateComponents *components = [NSDateComponents new];
    components.year = values[0];
    components.month = MAX((NSInteger)1, values[1]);
    components.day = MAX((NSInteger)1, values[2]);
    components.hour = values[3];
    components.minute = values[4];
    components.second = values[5];
    NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone timeZoneWithSecondsFromGMT:0];
    return [calendar dateFromComponents:components];
}

// The index's answer: the closest capture, as "timestamp", "original" and
// "status" (the HTTP status the archive saw, maybe empty).
static NSDictionary<NSString *, NSString *> *YTKACEWaybackClosest(id json) {
    NSDictionary *closest = YTKACEWaybackDigDictionary(json, @[@"archived_snapshots", @"closest"]);
    if (closest == nil) return nil;
    id available = closest[@"available"];
    if ([available respondsToSelector:@selector(boolValue)] && ![available boolValue]) return nil;
    NSDictionary<NSString *, NSString *> *parts =
        YTKACEWaybackSplitAddress(YTKACEWaybackDigString(closest, @[@"url"]));
    if (parts == nil) return nil;
    NSString *timestamp = YTKACEWaybackDigString(closest, @[@"timestamp"]);
    if (YTKACEWaybackDate(timestamp) == nil) timestamp = parts[@"timestamp"];
    NSString *status = YTKACEWaybackDigString(closest, @[@"status"]) ?: @"";
    return @{@"timestamp": timestamp, @"original": parts[@"original"], @"status": status};
}

// The CDX index's answer (a header row, then the capture), the same way.
// Its status is "-" for a capture saved as "same as before": unknown.
static NSDictionary<NSString *, NSString *> *YTKACEWaybackIndexRow(id json) {
    NSArray *rows = [json isKindOfClass:NSArray.class] ? json : nil;
    if (rows.count < 2 || ![rows[0] isKindOfClass:NSArray.class] ||
        ![rows[1] isKindOfClass:NSArray.class]) {
        return nil;
    }
    NSArray *names = rows[0];
    NSArray *values = rows[1];
    NSMutableDictionary<NSString *, NSString *> *row = [NSMutableDictionary dictionary];
    for (NSUInteger index = 0; index < names.count && index < values.count; index++) {
        if ([names[index] isKindOfClass:NSString.class] && [values[index] isKindOfClass:NSString.class]) {
            row[names[index]] = values[index];
        }
    }
    NSString *timestamp = row[@"timestamp"];
    NSString *original = row[@"original"];
    if (YTKACEWaybackDate(timestamp) == nil || original.length == 0) return nil;
    NSString *lower = original.lowercaseString;
    if (![lower hasPrefix:@"http://"] && ![lower hasPrefix:@"https://"]) {
        original = [@"http://" stringByAppendingString:original];
    }
    NSString *status = row[@"statuscode"] ?: @"";
    if ([status isEqualToString:@"-"]) status = @"";
    return @{@"timestamp": timestamp, @"original": original, @"status": status};
}

static NSString *YTKACEWaybackQueryValue(NSString *value) {
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

// The availability API's address: the capture of `target` closest to
// `timestamp`, the newest without one.
static NSURL *YTKACEWaybackAvailabilityURL(NSString *target, NSString *timestamp) {
    NSMutableString *address = [NSMutableString stringWithFormat:
        @"https://archive.org/wayback/available?url=%@", YTKACEWaybackQueryValue(target)];
    if (timestamp.length != 0) [address appendFormat:@"&timestamp=%@", timestamp];
    return [NSURL URLWithString:address];
}

// The same question to the CDX index, for when the availability API gives
// up (it does for addresses with very many captures). Captures the archive
// saw fail (4xx, 5xx) are left out.
static NSURL *YTKACEWaybackIndexURL(NSString *target, NSString *timestamp) {
    NSMutableString *address = [NSMutableString stringWithFormat:
        @"https://web.archive.org/cdx/search/cdx?url=%@&output=json"
        @"&fl=timestamp,original,statuscode&filter=%%21statuscode%%3A%%5B45%%5D..",
        YTKACEWaybackQueryValue(target)];
    if (timestamp.length == 0) {
        [address appendString:@"&limit=-1"];
    } else if ([timestamp isEqualToString:YTKACEWaybackEarliest]) {
        [address appendString:@"&limit=1"];
    } else {
        [address appendFormat:@"&closest=%@&sort=closest&limit=1", YTKACEWaybackQueryValue(timestamp)];
    }
    return [NSURL URLWithString:address];
}

// ---- Network

static NSString *YTKACEWaybackUserAgent(void) {
    static NSString *agent;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        agent = [NSString stringWithFormat:
            @"YTKACE/%@ (iOS; looks up archived info for unavailable YouTube videos; "
            @"+https://github.com/itzzace/ytkace)", YTKACEVersion];
    });
    return agent;
}

static dispatch_queue_t YTKACEWaybackWorkQueue(void) {
    return dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
}

// Redirects are followed only inside the archive: a capture that redirects
// to a page the archive doesn't have must not end up at YouTube itself.
@interface YTKACEWaybackRedirects : NSObject <NSURLSessionTaskDelegate>
@end

@implementation YTKACEWaybackRedirects

- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *_Nullable))completionHandler {
    (void)session;
    (void)task;
    (void)response;
    NSString *host = request.URL.host.lowercaseString;
    BOOL archive = [host isEqualToString:@"archive.org"] || [host hasSuffix:@".archive.org"];
    if (!archive) {
        YTKACEDebugLog(@"wayback", @"redirect stopped at %@", request.URL.absoluteString ?: @"-");
    }
    completionHandler(archive ? request : nil);
}

@end

static NSURLSession *YTKACEWaybackSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *configuration =
            NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.timeoutIntervalForRequest = YTKACEWaybackTimeout;
        configuration.timeoutIntervalForResource = YTKACEWaybackTimeout * 2.0;
        configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        configuration.HTTPShouldSetCookies = NO;
        configuration.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        configuration.HTTPMaximumConnectionsPerHost = (NSInteger)YTKACEWaybackParallel;
        configuration.HTTPAdditionalHeaders = @{@"User-Agent": YTKACEWaybackUserAgent()};
        session = [NSURLSession sessionWithConfiguration:configuration
                                                delegate:[YTKACEWaybackRedirects new]
                                           delegateQueue:nil];
    });
    return session;
}

static NSObject *YTKACEWaybackLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
    });
    return lock;
}

static CFAbsoluteTime YTKACEWaybackNextStart = 0.0;
static CFAbsoluteTime YTKACEWaybackPausedUntil = 0.0;

static void YTKACEWaybackPause(NSTimeInterval seconds) {
    @synchronized (YTKACEWaybackLock()) {
        YTKACEWaybackPausedUntil = MAX(YTKACEWaybackPausedUntil,
                                       CFAbsoluteTimeGetCurrent() + seconds);
    }
}

// How long to wait before the next request may start: requests are spaced
// out, and none start while the archive has asked to slow down.
static NSTimeInterval YTKACEWaybackReserveStart(void) {
    NSTimeInterval wait = 0.0;
    @synchronized (YTKACEWaybackLock()) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        CFAbsoluteTime start = MAX(now, MAX(YTKACEWaybackNextStart, YTKACEWaybackPausedUntil));
        YTKACEWaybackNextStart = start + YTKACEWaybackSpacing;
        wait = start - now;
    }
    return wait;
}

static NSTimeInterval YTKACEWaybackRetryDelay(NSHTTPURLResponse *response) {
    NSInteger seconds = [[response valueForHTTPHeaderField:@"Retry-After"] integerValue];
    if (seconds <= 0) seconds = 60;
    return (NSTimeInterval)MIN((NSInteger)300, MAX((NSInteger)5, seconds));
}

typedef void (^YTKACEWaybackFetched)(NSData *data, NSHTTPURLResponse *response, BOOL failed);

// `failed`: the network or the archive failed (worth asking again later),
// as opposed to an answer. Asked to slow down, it waits and tries once more.
static void YTKACEWaybackFetch(NSURL *URL, NSUInteger attempt, YTKACEWaybackFetched completion) {
    NSTimeInterval wait = YTKACEWaybackReserveStart();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * (double)NSEC_PER_SEC)),
                   YTKACEWaybackWorkQueue(), ^{
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
            timeoutInterval:YTKACEWaybackTimeout];
        [request setValue:YTKACEWaybackUserAgent() forHTTPHeaderField:@"User-Agent"];
        [[YTKACEWaybackSession() dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
                ? (NSHTTPURLResponse *)response : nil;
            NSInteger status = http.statusCode;
            YTKACEDebugLog(@"wayback", @"GET %@ status=%ld bytes=%lu error=%@",
                           URL.absoluteString, (long)status, (unsigned long)data.length,
                           error.localizedDescription ?: @"-");
            if (status == 429 || status == 503) {
                YTKACEWaybackPause(YTKACEWaybackRetryDelay(http));
                if (attempt == 0) {
                    YTKACEDownloadLog(@"wayback", @"asked to slow down (%ld)", (long)status);
                    YTKACEWaybackFetch(URL, attempt + 1, completion);
                    return;
                }
            }
            BOOL failed = error != nil || status == 0 || status == 429 || status >= 500;
            NSData *body = failed ? nil : data;
            dispatch_async(YTKACEWaybackWorkQueue(), ^{
                completion(body, http, failed);
            });
        }] resume];
    });
}

// ---- One lookup

// A thumbnail capture that holds an image (not YouTube's 404 for a removed
// video), as the address to load it from the archive. An unknown status
// (empty) is taken. The archive's indexes ignore case, and video IDs don't:
// a capture whose address doesn't have `videoID` as written is another
// video's. An empty `videoID` skips that check.
static NSString *YTKACEWaybackImageAddress(NSDictionary<NSString *, NSString *> *capture,
                                           NSString *videoID) {
    NSString *status = capture[@"status"];
    NSString *original = capture[@"original"];
    if (capture == nil || (status.length != 0 && ![status hasPrefix:@"2"]) ||
        original.length == 0 ||
        (videoID.length != 0 && [original rangeOfString:videoID].location == NSNotFound)) {
        return nil;
    }
    return YTKACEWaybackArchived(capture[@"timestamp"], @"id_", original);
}

// The steps for one video, one request at a time: for each address the
// video had, the index's earliest capture and then its newest, until a page
// names the video; then the thumbnail.
@interface YTKACEWaybackJob : NSObject
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic, copy) void (^done)(NSDictionary *info, BOOL failed, NSUInteger requests);
@property(nonatomic, assign) NSUInteger requests;
@property(nonatomic, assign) NSUInteger pageReads;
@property(nonatomic, assign) BOOL failed;
@property(nonatomic, assign) BOOL sawCapture;
@property(nonatomic, strong) NSMutableSet<NSString *> *seen;
// The page that named the video, and the first one nothing could be read
// from; each with the capture's "timestamp" and "original".
@property(nonatomic, copy) NSDictionary *page;
@property(nonatomic, copy) NSDictionary *unread;
@property(nonatomic, copy) NSString *thumbnail;
@end

@implementation YTKACEWaybackJob

- (NSArray<NSString *> *)addresses {
    return @[[@"youtube.com/watch?v=" stringByAppendingString:self.videoID],
             [@"www.youtube.com/watch?v=" stringByAppendingString:self.videoID],
             [@"youtu.be/" stringByAppendingString:self.videoID]];
}

- (void)start {
    self.seen = [NSMutableSet set];
    [self tryAddress:0];
}

// The archive's capture of `target` closest to `timestamp` (the newest
// without one). `failed`: no answer could be had.
- (void)captureOf:(NSString *)target
             near:(NSString *)timestamp
       completion:(void (^)(NSDictionary<NSString *, NSString *> *capture, BOOL failed))completion {
    NSURL *URL = YTKACEWaybackAvailabilityURL(target, timestamp);
    if (URL == nil || self.requests >= YTKACEWaybackRequestLimit) {
        completion(nil, NO);
        return;
    }
    self.requests += 1;
    YTKACEWaybackFetch(URL, 0, ^(NSData *data, NSHTTPURLResponse *response, BOOL failed) {
        if (failed) {
            self.failed = YES;
            completion(nil, YES);
            return;
        }
        id json = response.statusCode != 200 || data.length == 0 ? nil
            : [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        // It says {"archived_snapshots": {}, "error": {...}} when its own
        // lookup timed out: no answer, so the CDX index is asked.
        if ([json isKindOfClass:NSDictionary.class] && ((NSDictionary *)json)[@"error"] == nil) {
            completion(YTKACEWaybackClosest(json), NO);
            return;
        }
        YTKACEDebugLog(@"wayback", @"availability gave no answer for %@ (%ld)", target,
                       (long)response.statusCode);
        [self indexCaptureOf:target near:timestamp completion:completion];
    });
}

- (void)indexCaptureOf:(NSString *)target
                  near:(NSString *)timestamp
            completion:(void (^)(NSDictionary<NSString *, NSString *> *capture, BOOL failed))completion {
    NSURL *URL = YTKACEWaybackIndexURL(target, timestamp);
    if (URL == nil || self.requests >= YTKACEWaybackRequestLimit) {
        self.failed = YES;
        completion(nil, YES);
        return;
    }
    self.requests += 1;
    YTKACEWaybackFetch(URL, 0, ^(NSData *data, NSHTTPURLResponse *response, BOOL failed) {
        id json = failed || response.statusCode != 200 || data.length == 0 ? nil
            : [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSArray.class]) {
            self.failed = YES;
            completion(nil, YES);
            return;
        }
        completion(YTKACEWaybackIndexRow(json), NO);
    });
}

- (void)tryAddress:(NSUInteger)index {
    NSArray<NSString *> *addresses = [self addresses];
    if (self.page != nil || index >= addresses.count) {
        [self findThumbnail];
        return;
    }
    // To the archive, www. is the same address as the first one: asked only
    // when the first had no capture, as the index's answers are uneven.
    if (index == 1 && self.sawCapture) {
        [self tryAddress:index + 1];
        return;
    }
    NSString *target = addresses[index];
    [self captureOf:target near:YTKACEWaybackEarliest
         completion:^(NSDictionary<NSString *, NSString *> *earliest, __unused BOOL failed) {
        if (earliest != nil) self.sawCapture = YES;
        [self readCapture:earliest then:^{
            if (self.page != nil || earliest == nil) {
                [self tryAddress:index + 1];
                return;
            }
            [self captureOf:target near:nil
                 completion:^(NSDictionary<NSString *, NSString *> *newest, __unused BOOL failedAgain) {
                [self readCapture:newest then:^{
                    [self tryAddress:index + 1];
                }];
            }];
        }];
    }];
}

- (void)readCapture:(NSDictionary<NSString *, NSString *> *)capture then:(void (^)(void))next {
    NSString *timestamp = capture[@"timestamp"];
    NSString *original = capture[@"original"];
    // A capture the archive saw fail (4xx, 5xx) has nothing to read.
    BOOL broken = [capture[@"status"] hasPrefix:@"4"] || [capture[@"status"] hasPrefix:@"5"];
    if (timestamp == nil || original == nil || broken ||
        self.pageReads >= YTKACEWaybackPageReads || self.requests >= YTKACEWaybackRequestLimit) {
        next();
        return;
    }
    NSString *key = YTKACEWaybackCaptureKey(timestamp, original);
    NSURL *URL = [NSURL URLWithString:YTKACEWaybackArchived(timestamp, @"id_", original)];
    if ([self.seen containsObject:key] || URL == nil) {
        next();
        return;
    }
    [self.seen addObject:key];
    self.pageReads += 1;
    self.requests += 1;
    NSString *videoID = self.videoID;
    YTKACEWaybackFetch(URL, 0, ^(NSData *data, NSHTTPURLResponse *response, BOOL failed) {
        if (failed) {
            self.failed = YES;
            next();
            return;
        }
        // Where the archive's redirects ended: the capture that was read.
        NSDictionary<NSString *, NSString *> *landed =
            YTKACEWaybackSplitAddress(response.URL.absoluteString) ?:
            @{@"timestamp": timestamp, @"original": original};
        NSDictionary *page = response.statusCode == 200
            ? YTKACEWaybackReadPage(data, landed[@"original"], videoID)
            : @{@"kind": @(YTKACEWaybackPageError)};
        NSMutableDictionary *found = [page mutableCopy];
        [found addEntriesFromDictionary:landed];
        YTKACEWaybackPageKind kind = (YTKACEWaybackPageKind)[page[@"kind"] integerValue];
        if (kind == YTKACEWaybackPageUseful) {
            self.page = found;
        } else if (kind == YTKACEWaybackPageUnknown && self.unread == nil) {
            self.unread = found;
        }
        YTKACEDebugLog(@"wayback", @"%@ capture %@ kind=%ld status=%ld", videoID,
                       landed[@"timestamp"], (long)kind, (long)response.statusCode);
        next();
    });
}

- (void)findThumbnail {
    NSString *standard = [NSString stringWithFormat:@"i.ytimg.com/vi/%@/hqdefault.jpg", self.videoID];
    NSString *pageImage = self.page[@"image"];
    NSString *pageTime = self.page[@"timestamp"] ?: @"2";
    BOOL noOtherImage = pageImage == nil || [YTKACEWaybackCaptureKey(@"", pageImage)
        isEqualToString:YTKACEWaybackCaptureKey(@"", [@"https://" stringByAppendingString:standard])];
    // The earliest copy: once a video is removed, YouTube answers its
    // thumbnail with a placeholder and a 404.
    [self captureOf:standard near:YTKACEWaybackEarliest
         completion:^(NSDictionary<NSString *, NSString *> *capture, BOOL failed) {
        NSString *address = YTKACEWaybackImageAddress(capture, self.videoID);
        if (address != nil) {
            self.thumbnail = address;
            [self finish];
            return;
        }
        if (noOtherImage) {
            // The index didn't answer: the usual address, unchecked.
            if (failed && self.page != nil) {
                self.thumbnail = YTKACEWaybackArchived(@"2", @"id_",
                    [@"https://" stringByAppendingString:standard]);
            }
            [self finish];
            return;
        }
        // The page's og:image (another size or host), near the page's time.
        [self captureOf:pageImage near:pageTime
             completion:^(NSDictionary<NSString *, NSString *> *imageCapture, BOOL imageFailed) {
            BOOL named = [pageImage rangeOfString:self.videoID].location != NSNotFound;
            self.thumbnail = YTKACEWaybackImageAddress(imageCapture, named ? self.videoID : @"");
            if (self.thumbnail == nil && imageFailed) {
                self.thumbnail = YTKACEWaybackArchived(pageTime, @"id_", pageImage);
            }
            [self finish];
        }];
    }];
}

- (void)finish {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSDictionary *capture = self.page ?: self.unread;
    for (NSString *key in @[@"title", @"channel", @"description"]) {
        if ([self.page[key] isKindOfClass:NSString.class]) info[key] = self.page[key];
    }
    if (capture != nil) {
        info[@"snapshotURL"] = YTKACEWaybackArchived(capture[@"timestamp"], @"", capture[@"original"]);
        NSDate *date = YTKACEWaybackDate(capture[@"timestamp"]);
        if (date != nil) info[@"date"] = date;
    }
    if (self.thumbnail != nil) info[@"thumbnailURL"] = self.thumbnail;
    self.done(info.count != 0 ? info : nil, self.failed, self.requests);
}

@end

// ---- Answers: memory, disk and who's waiting
//
// Everything below runs on YTKACEWaybackQueue().

static NSMutableDictionary<NSString *, NSDictionary *> *YTKACEWaybackEntries;
static NSMutableDictionary<NSString *, NSDictionary *> *YTKACEWaybackFailures;
static NSMutableDictionary<NSString *, NSMutableArray *> *YTKACEWaybackWaiting;
static NSMutableArray<NSString *> *YTKACEWaybackPending;
static NSUInteger YTKACEWaybackRunning = 0;
static BOOL YTKACEWaybackSaveScheduled = NO;

static dispatch_queue_t YTKACEWaybackQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.ytkace.wayback", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static dispatch_queue_t YTKACEWaybackDiskQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.ytkace.wayback-disk", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSURL *YTKACEWaybackCacheURL(void) {
    return [[YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"Cache"
                                                                 isDirectory:YES]
        URLByAppendingPathComponent:@"wayback.plist" isDirectory:NO];
}

// Only the keys this file writes, of the types it writes them as.
static NSDictionary *YTKACEWaybackCleanInfo(id info) {
    if (![info isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *clean = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"title", @"channel", @"description", @"thumbnailURL", @"snapshotURL"]) {
        id value = ((NSDictionary *)info)[key];
        if ([value isKindOfClass:NSString.class] && [value length] != 0) clean[key] = value;
    }
    id date = ((NSDictionary *)info)[@"date"];
    if ([date isKindOfClass:NSDate.class]) clean[@"date"] = date;
    return clean;
}

static void YTKACEWaybackLoad(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        YTKACEWaybackEntries = [NSMutableDictionary dictionary];
        YTKACEWaybackFailures = [NSMutableDictionary dictionary];
        YTKACEWaybackWaiting = [NSMutableDictionary dictionary];
        YTKACEWaybackPending = [NSMutableArray array];
        NSData *data = [NSData dataWithContentsOfURL:YTKACEWaybackCacheURL()];
        id stored = data.length == 0 ? nil : [NSPropertyListSerialization
            propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
        NSDictionary *entries = YTKACEWaybackDigDictionary(stored, @[@"entries"]);
        for (id videoID in entries) {
            NSDictionary *entry = [entries[videoID] isKindOfClass:NSDictionary.class]
                ? entries[videoID] : nil;
            NSDictionary *info = YTKACEWaybackCleanInfo(entry[@"info"]);
            id checked = entry[@"checked"];
            if (![videoID isKindOfClass:NSString.class] || !YTKACEWaybackValidID(videoID) ||
                info == nil || ![checked isKindOfClass:NSDate.class]) {
                continue;
            }
            YTKACEWaybackEntries[videoID] = @{@"checked": checked, @"info": info};
        }
        YTKACEDebugLog(@"wayback", @"cache loaded %lu", (unsigned long)YTKACEWaybackEntries.count);
    });
}

// The answer to give without asking the archive, or nil to ask it.
static NSDictionary *YTKACEWaybackKnown(NSString *videoID) {
    NSDictionary *entry = YTKACEWaybackEntries[videoID];
    NSDictionary *info = entry[@"info"];
    NSDate *checked = entry[@"checked"];
    if (info != nil && checked != nil &&
        (info[@"title"] != nil || fabs(checked.timeIntervalSinceNow) < YTKACEWaybackRetryAge)) {
        return info;
    }
    NSDictionary *failure = YTKACEWaybackFailures[videoID];
    NSDate *failed = failure[@"date"];
    if (failed != nil && fabs(failed.timeIntervalSinceNow) < YTKACEWaybackFailureHold) {
        return failure[@"info"] ?: @{};
    }
    return nil;
}

// The oldest answers go once there are too many.
static void YTKACEWaybackPrune(void) {
    if (YTKACEWaybackEntries.count <= YTKACEWaybackCacheLimit) return;
    NSArray<NSString *> *oldest = [YTKACEWaybackEntries keysSortedByValueUsingComparator:
        ^NSComparisonResult(id first, id second) {
        NSDate *firstDate = ((NSDictionary *)first)[@"checked"];
        NSDate *secondDate = ((NSDictionary *)second)[@"checked"];
        return [firstDate compare:secondDate];
    }];
    NSUInteger excess = YTKACEWaybackEntries.count - YTKACEWaybackCacheLimit;
    [YTKACEWaybackEntries removeObjectsForKeys:[oldest subarrayWithRange:NSMakeRange(0, excess)]];
}

static void YTKACEWaybackScheduleSave(void) {
    if (YTKACEWaybackSaveScheduled) return;
    YTKACEWaybackSaveScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   YTKACEWaybackQueue(), ^{
        YTKACEWaybackSaveScheduled = NO;
        YTKACEWaybackPrune();
        NSDictionary *snapshot = @{@"version": @1, @"entries": [YTKACEWaybackEntries copy]};
        dispatch_async(YTKACEWaybackDiskQueue(), ^{
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            if (data.length == 0) return;
            NSURL *URL = YTKACEWaybackCacheURL();
            [NSFileManager.defaultManager createDirectoryAtURL:URL.URLByDeletingLastPathComponent
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:nil];
            if (![data writeToURL:URL atomically:YES]) {
                YTKACEDownloadLog(@"wayback", @"cache write failed");
            }
        });
    });
}

// The manual Clear Cache: what's in memory goes too, or the next save would
// write it back.
void YTKACEWaybackForgetAll(void) {
    dispatch_async(YTKACEWaybackQueue(), ^{
        [YTKACEWaybackEntries removeAllObjects];
        [YTKACEWaybackFailures removeAllObjects];
        // After any save already on its way.
        dispatch_async(YTKACEWaybackDiskQueue(), ^{
            [NSFileManager.defaultManager removeItemAtURL:YTKACEWaybackCacheURL() error:nil];
        });
    });
}

static void YTKACEWaybackPump(void);

static void YTKACEWaybackFinish(NSString *videoID, NSDictionary *info, BOOL failed,
                                NSUInteger requests) {
    YTKACEWaybackRunning -= 1;
    NSDictionary *answer = info;
    NSString *outcome = info[@"title"] != nil ? @"found" : (info != nil ? @"partial" : @"none");
    if (failed && info[@"title"] == nil) {
        // Not kept: asked again after a while. What was known before stands.
        NSDictionary *before = YTKACEWaybackEntries[videoID][@"info"];
        if (answer == nil && before.count != 0) answer = before;
        YTKACEWaybackFailures[videoID] = @{@"date": NSDate.date, @"info": answer ?: @{}};
        outcome = [outcome stringByAppendingString:@", failed"];
    } else {
        YTKACEWaybackEntries[videoID] = @{@"checked": NSDate.date, @"info": info ?: @{}};
        [YTKACEWaybackFailures removeObjectForKey:videoID];
        YTKACEWaybackScheduleSave();
    }
    YTKACEDownloadLog(@"wayback", @"%@ %@ requests=%lu%@", videoID, outcome,
                      (unsigned long)requests,
                      info[@"snapshotURL"] != nil ? [@" " stringByAppendingString:info[@"snapshotURL"]] : @"");
    NSArray *waiting = YTKACEWaybackWaiting[videoID] ?: @[];
    [YTKACEWaybackWaiting removeObjectForKey:videoID];
    YTKACEWaybackPump();
    NSDictionary *result = answer.count != 0 ? answer : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (id completion in waiting) ((void (^)(NSDictionary *))completion)(result);
    });
}

static void YTKACEWaybackPump(void) {
    while (YTKACEWaybackRunning < YTKACEWaybackParallel && YTKACEWaybackPending.count != 0) {
        NSString *videoID = YTKACEWaybackPending.firstObject;
        [YTKACEWaybackPending removeObjectAtIndex:0];
        YTKACEWaybackRunning += 1;
        YTKACEWaybackJob *job = [YTKACEWaybackJob new];
        job.videoID = videoID;
        job.done = ^(NSDictionary *info, BOOL failed, NSUInteger requests) {
            dispatch_async(YTKACEWaybackQueue(), ^{
                YTKACEWaybackFinish(videoID, info, failed, requests);
            });
        };
        dispatch_async(YTKACEWaybackWorkQueue(), ^{
            [job start];
        });
    }
}

void YTKACEWaybackLookup(NSString *videoID, void (^completion)(NSDictionary *_Nullable info)) {
    void (^answer)(NSDictionary *) = completion;
    if (answer == nil) return;
    NSString *key = [videoID copy];
    if (!YTKACEWaybackValidID(key)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            answer(nil);
        });
        return;
    }
    dispatch_async(YTKACEWaybackQueue(), ^{
        YTKACEWaybackLoad();
        NSDictionary *known = YTKACEWaybackKnown(key);
        if (known != nil) {
            NSDictionary *result = known.count != 0 ? known : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                answer(result);
            });
            return;
        }
        // Already being looked up: the same answer for both.
        NSMutableArray *waiting = YTKACEWaybackWaiting[key];
        if (waiting != nil) {
            [waiting addObject:answer];
            return;
        }
        YTKACEWaybackWaiting[key] = [NSMutableArray arrayWithObject:answer];
        [YTKACEWaybackPending addObject:key];
        YTKACEWaybackPump();
    });
}

NSDictionary *YTKACEWaybackCachedInfo(NSString *videoID) {
    NSString *key = [videoID copy];
    if (!YTKACEWaybackValidID(key)) return nil;
    __block NSDictionary *known = nil;
    dispatch_sync(YTKACEWaybackQueue(), ^{
        YTKACEWaybackLoad();
        known = YTKACEWaybackKnown(key);
    });
    return known;
}
