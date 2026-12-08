#import "YTKACEBackupManager.h"
#import "DownloadLog.h"
#import "../../Runtime/Preferences.h"

#import <CoreText/CoreText.h>
#include <zlib.h>

static NSString * const YTKACEBackupErrorDomain = @"YTKACEBackup";

static NSError *YTKACEBackupError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:YTKACEBackupErrorDomain code:code
        userInfo:@{NSLocalizedDescriptionKey: message ?: @"Backup failed"}];
}

static NSError *YTKACEBackupException(NSException *exception) {
    NSString *message = exception.reason.length != 0
        ? exception.reason : @"The backup file could not be written";
    return YTKACEBackupError(13, message);
}

static NSData *YTKACEReadData(NSFileHandle *handle,
                              NSUInteger length,
                              NSError **error) {
    @try {
        return [handle readDataOfLength:length];
    } @catch (NSException *exception) {
        if (error != NULL) *error = YTKACEBackupException(exception);
        return nil;
    }
}

static BOOL YTKACEWriteData(NSFileHandle *handle,
                            NSData *data,
                            NSError **error) {
    @try {
        [handle writeData:data];
        return YES;
    } @catch (NSException *exception) {
        if (error != NULL) *error = YTKACEBackupException(exception);
        return NO;
    }
}

static void YTKACEAppend16(NSMutableData *data, uint16_t value) {
    uint8_t bytes[] = {(uint8_t)value, (uint8_t)(value >> 8)};
    [data appendBytes:bytes length:sizeof(bytes)];
}

static void YTKACEAppend32(NSMutableData *data, uint32_t value) {
    uint8_t bytes[] = {
        (uint8_t)value, (uint8_t)(value >> 8),
        (uint8_t)(value >> 16), (uint8_t)(value >> 24)
    };
    [data appendBytes:bytes length:sizeof(bytes)];
}

static void YTKACEAppend64(NSMutableData *data, uint64_t value) {
    uint8_t bytes[] = {
        (uint8_t)value, (uint8_t)(value >> 8),
        (uint8_t)(value >> 16), (uint8_t)(value >> 24),
        (uint8_t)(value >> 32), (uint8_t)(value >> 40),
        (uint8_t)(value >> 48), (uint8_t)(value >> 56)
    };
    [data appendBytes:bytes length:sizeof(bytes)];
}

static uint16_t YTKACERead16(const uint8_t *bytes) {
    return (uint16_t)(bytes[0] | (bytes[1] << 8));
}

static uint32_t YTKACERead32(const uint8_t *bytes) {
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8) |
        ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
}

static uint64_t YTKACERead64(const uint8_t *bytes) {
    return (uint64_t)YTKACERead32(bytes) |
        ((uint64_t)YTKACERead32(bytes + 4) << 32);
}

// The library sorts by when each file was saved, so backups carry the
// date: ZIP's own (two-second) field plus an extended timestamp (0x5455).
static NSDate *YTKACEModificationDate(NSURL *URL) {
    NSDate *date = nil;
    [URL getResourceValue:&date forKey:NSURLContentModificationDateKey error:nil];
    return date;
}

static void YTKACEDOSDateTime(NSDate *date, uint16_t *dosTime, uint16_t *dosDate) {
    *dosTime = 0;
    *dosDate = 0;
    if (date == nil) return;
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    NSDateComponents *parts = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth |
        NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond
        fromDate:date];
    if (parts.year < 1980 || parts.year > 2107) return;
    *dosTime = (uint16_t)((parts.hour << 11) | (parts.minute << 5) | (parts.second / 2));
    *dosDate = (uint16_t)(((parts.year - 1980) << 9) | (parts.month << 5) | parts.day);
}

static NSDate *YTKACEDateFromDOS(uint16_t dosTime, uint16_t dosDate) {
    if (dosDate == 0) return nil;
    NSDateComponents *parts = [NSDateComponents new];
    parts.year = 1980 + (dosDate >> 9);
    parts.month = (dosDate >> 5) & 0x0F;
    parts.day = dosDate & 0x1F;
    parts.hour = dosTime >> 11;
    parts.minute = (dosTime >> 5) & 0x3F;
    parts.second = (dosTime & 0x1F) * 2;
    return [[NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian]
        dateFromComponents:parts];
}

static void YTKACEAppendTimestamp(NSMutableData *extra, NSDate *date) {
    double seconds = date.timeIntervalSince1970;
    if (date == nil || seconds < 0.0 || seconds > (double)UINT32_MAX) return;
    YTKACEAppend16(extra, 0x5455);
    YTKACEAppend16(extra, 5);
    const uint8_t flags = 0x01;
    [extra appendBytes:&flags length:1];
    YTKACEAppend32(extra, (uint32_t)seconds);
}

static NSDate *YTKACEExtraTimestamp(NSData *extra) {
    const uint8_t *bytes = (const uint8_t *)extra.bytes;
    NSUInteger cursor = 0;
    while (cursor + 4 <= extra.length) {
        uint16_t identifier = YTKACERead16(bytes + cursor);
        uint16_t length = YTKACERead16(bytes + cursor + 2);
        cursor += 4;
        if (cursor + length > extra.length) break;
        if (identifier == 0x5455 && length >= 5 && (bytes[cursor] & 0x01) != 0) {
            return [NSDate dateWithTimeIntervalSince1970:YTKACERead32(bytes + cursor + 1)];
        }
        cursor += length;
    }
    return nil;
}

static NSString *YTKACERelativePath(NSURL *URL, NSURL *baseURL) {
    NSString *path = URL.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    NSString *base = baseURL.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    NSString *prefix = [base stringByAppendingString:@"/"];
    if (![path hasPrefix:prefix]) return nil;
    return [path substringFromIndex:prefix.length];
}

static NSDictionary *YTKACEBackupSettings(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier;
    // dictionaryRepresentation is the reliable source: preferences are written
    // through standardUserDefaults, and persistentDomainForName: returns nil for
    // the app's own domain here, which produced an empty backup plist.
    NSMutableDictionary *domain =
        [[defaults dictionaryRepresentation] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (bundleID.length != 0) {
        NSDictionary *persistent = [defaults persistentDomainForName:bundleID];
        if ([persistent isKindOfClass:NSDictionary.class]) {
            [domain addEntriesFromDictionary:persistent];
        }
    }
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    NSSet *named = [NSSet setWithArray:@[
        @"YTKACE.Preference.Playback.WiFiQuality", @"YTKACE.Preference.Playback.CellularQuality", @"YTKACE.Preference.SponsorBlock.Mode",
        @"YTKACE.Preference.SponsorBlock.Enabled", @"YTKACE.Preference.Downloads.ClearOnStartup",
        @"YTKACE.Preference.SponsorBlock.AudioFeedback"
    ]];
    [domain enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        (void)stop;
        if (![key isKindOfClass:NSString.class]) return;
        if (![key hasPrefix:@"YTKACE.Preference."] &&
            ![named containsObject:key]) {
            return;
        }
        if (![NSPropertyListSerialization propertyList:value
                                     isValidForFormat:NSPropertyListXMLFormat_v1_0]) {
            return;
        }
        settings[key] = value;
    }];
    YTKACEDownloadLog(@"backup", @"captured %lu settings",
                      (unsigned long)settings.count);
    return settings;
}

static void YTKACEApplyBackupSettings(NSDictionary *settings) {
    if (![settings isKindOfClass:NSDictionary.class]) {
        YTKACEDownloadLog(@"backup", @"restore skipped: no settings in backup");
        return;
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    // A restore replaces YTKACE's settings: ones the backup doesn't have go
    // back to their defaults instead of staying as they were.
    NSUInteger cleared = 0;
    for (NSString *key in [defaults dictionaryRepresentation].allKeys) {
        if ([key hasPrefix:@"YTKACE.Preference."] && settings[key] == nil) {
            [defaults removeObjectForKey:key];
            cleared++;
        }
    }
    __block NSUInteger applied = 0;
    [settings enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        (void)stop;
        if ([key isKindOfClass:NSString.class] && value != nil) {
            [defaults setObject:value forKey:key];
            applied++;
        }
    }];
    [defaults synchronize];
    YTKACEDownloadLog(@"backup", @"restored %lu of %lu settings, cleared %lu",
                      (unsigned long)applied, (unsigned long)settings.count, (unsigned long)cleared);
}

static uint32_t YTKACECRCAndSize(NSURL *URL, uint64_t *size, NSError **error) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:URL error:error];
    if (handle == nil) return 0;
    uLong crc = crc32(0L, Z_NULL, 0);
    uint64_t total = 0;
    while (true) {
        @autoreleasepool {
            NSData *chunk = YTKACEReadData(handle, 4 * 1024 * 1024, error);
            if (chunk == nil || chunk.length == 0) break;
            crc = crc32(crc, (const Bytef *)chunk.bytes, (uInt)chunk.length);
            total += chunk.length;
        }
        if (error != NULL && *error != nil) break;
    }
    [handle closeFile];
    if (error != NULL && *error != nil) return 0;
    *size = total;
    return (uint32_t)crc;
}

static BOOL YTKACECopyFileToHandle(NSURL *URL, NSFileHandle *output, NSError **error) {
    NSFileHandle *input = [NSFileHandle fileHandleForReadingFromURL:URL error:error];
    if (input == nil) return NO;
    while (true) {
        @autoreleasepool {
            NSData *chunk = YTKACEReadData(input, 4 * 1024 * 1024, error);
            if (chunk == nil || chunk.length == 0) break;
            if (!YTKACEWriteData(output, chunk, error)) break;
        }
        if (error != NULL && *error != nil) break;
    }
    [input closeFile];
    return error == NULL || *error == nil;
}

static BOOL YTKACEWriteZip(NSURL *outputURL,
                           NSArray<NSDictionary *> *entries,
                           NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    [manager removeItemAtURL:outputURL error:nil];
    [manager createFileAtPath:outputURL.path contents:nil attributes:nil];
    NSFileHandle *output = [NSFileHandle fileHandleForWritingToURL:outputURL error:error];
    if (output == nil) return NO;
    NSMutableArray<NSDictionary *> *central = [NSMutableArray array];
    for (NSDictionary *entry in entries) {
        NSURL *URL = entry[@"url"];
        NSData *name = [entry[@"name"] dataUsingEncoding:NSUTF8StringEncoding];
        if (name.length > UINT16_MAX) {
            if (error != NULL) *error = YTKACEBackupError(3, @"A backup path is too long");
            [output closeFile];
            return NO;
        }
        uint64_t size = 0;
        uint32_t crc = YTKACECRCAndSize(URL, &size, error);
        if (error != NULL && *error != nil) {
            [output closeFile];
            return NO;
        }
        uint64_t offset64 = output.offsetInFile;
        BOOL largeFile = size >= UINT32_MAX;
        NSDate *modified = YTKACEModificationDate(URL);
        uint16_t dosTime = 0;
        uint16_t dosDate = 0;
        YTKACEDOSDateTime(modified, &dosTime, &dosDate);
        NSMutableData *extra = [NSMutableData data];
        if (largeFile) {
            YTKACEAppend16(extra, 0x0001);
            YTKACEAppend16(extra, 16);
            YTKACEAppend64(extra, size);
            YTKACEAppend64(extra, size);
        }
        YTKACEAppendTimestamp(extra, modified);
        NSMutableData *header = [NSMutableData data];
        YTKACEAppend32(header, 0x04034b50);
        YTKACEAppend16(header, largeFile ? 45 : 20);
        YTKACEAppend16(header, 0x0800);
        YTKACEAppend16(header, 0);
        YTKACEAppend16(header, dosTime);
        YTKACEAppend16(header, dosDate);
        YTKACEAppend32(header, crc);
        YTKACEAppend32(header, largeFile ? UINT32_MAX : (uint32_t)size);
        YTKACEAppend32(header, largeFile ? UINT32_MAX : (uint32_t)size);
        YTKACEAppend16(header, (uint16_t)name.length);
        YTKACEAppend16(header, (uint16_t)extra.length);
        [header appendData:name];
        [header appendData:extra];
        if (!YTKACEWriteData(output, header, error)) {
            [output closeFile];
            return NO;
        }
        if (!YTKACECopyFileToHandle(URL, output, error)) {
            [output closeFile];
            return NO;
        }
        [central addObject:@{
            @"name": name, @"crc": @(crc), @"size": @(size),
            @"offset": @(offset64), @"time": @(dosTime), @"date": @(dosDate),
            @"modified": modified ?: NSNull.null
        }];
    }
    uint64_t centralOffset = output.offsetInFile;
    BOOL needsZip64 = central.count >= UINT16_MAX || centralOffset >= UINT32_MAX;
    for (NSDictionary *entry in central) {
        NSData *name = entry[@"name"];
        uint64_t size = [entry[@"size"] unsignedLongLongValue];
        uint64_t offset = [entry[@"offset"] unsignedLongLongValue];
        BOOL largeFile = size >= UINT32_MAX;
        BOOL largeOffset = offset >= UINT32_MAX;
        BOOL largeEntry = largeFile || largeOffset;
        needsZip64 = needsZip64 || largeEntry;
        NSMutableData *extra = [NSMutableData data];
        if (largeEntry) {
            NSMutableData *values = [NSMutableData data];
            if (largeFile) {
                YTKACEAppend64(values, size);
                YTKACEAppend64(values, size);
            }
            if (largeOffset) YTKACEAppend64(values, offset);
            YTKACEAppend16(extra, 0x0001);
            YTKACEAppend16(extra, (uint16_t)values.length);
            [extra appendData:values];
        }
        id modified = entry[@"modified"];
        if ([modified isKindOfClass:NSDate.class]) YTKACEAppendTimestamp(extra, modified);
        NSMutableData *record = [NSMutableData data];
        YTKACEAppend32(record, 0x02014b50);
        YTKACEAppend16(record, largeEntry ? 45 : 20);
        YTKACEAppend16(record, largeEntry ? 45 : 20);
        YTKACEAppend16(record, 0x0800);
        YTKACEAppend16(record, 0);
        YTKACEAppend16(record, [entry[@"time"] unsignedShortValue]);
        YTKACEAppend16(record, [entry[@"date"] unsignedShortValue]);
        YTKACEAppend32(record, [entry[@"crc"] unsignedIntValue]);
        YTKACEAppend32(record, largeFile ? UINT32_MAX : (uint32_t)size);
        YTKACEAppend32(record, largeFile ? UINT32_MAX : (uint32_t)size);
        YTKACEAppend16(record, (uint16_t)name.length);
        YTKACEAppend16(record, (uint16_t)extra.length);
        YTKACEAppend16(record, 0);
        YTKACEAppend16(record, 0);
        YTKACEAppend16(record, 0);
        YTKACEAppend32(record, 0);
        YTKACEAppend32(record, largeOffset ? UINT32_MAX : (uint32_t)offset);
        [record appendData:name];
        [record appendData:extra];
        if (!YTKACEWriteData(output, record, error)) {
            [output closeFile];
            return NO;
        }
    }
    uint64_t centralSize = output.offsetInFile - centralOffset;
    needsZip64 = needsZip64 || centralSize >= UINT32_MAX;
    if (needsZip64) {
        uint64_t zip64Offset = output.offsetInFile;
        NSMutableData *zip64 = [NSMutableData data];
        YTKACEAppend32(zip64, 0x06064b50);
        YTKACEAppend64(zip64, 44);
        YTKACEAppend16(zip64, 45);
        YTKACEAppend16(zip64, 45);
        YTKACEAppend32(zip64, 0);
        YTKACEAppend32(zip64, 0);
        YTKACEAppend64(zip64, central.count);
        YTKACEAppend64(zip64, central.count);
        YTKACEAppend64(zip64, centralSize);
        YTKACEAppend64(zip64, centralOffset);
        if (!YTKACEWriteData(output, zip64, error)) {
            [output closeFile];
            return NO;
        }
        NSMutableData *locator = [NSMutableData data];
        YTKACEAppend32(locator, 0x07064b50);
        YTKACEAppend32(locator, 0);
        YTKACEAppend64(locator, zip64Offset);
        YTKACEAppend32(locator, 1);
        if (!YTKACEWriteData(output, locator, error)) {
            [output closeFile];
            return NO;
        }
    }
    NSMutableData *end = [NSMutableData data];
    YTKACEAppend32(end, 0x06054b50);
    YTKACEAppend16(end, 0);
    YTKACEAppend16(end, 0);
    YTKACEAppend16(end, needsZip64 ? UINT16_MAX : (uint16_t)central.count);
    YTKACEAppend16(end, needsZip64 ? UINT16_MAX : (uint16_t)central.count);
    YTKACEAppend32(end, needsZip64 ? UINT32_MAX : (uint32_t)centralSize);
    YTKACEAppend32(end, needsZip64 ? UINT32_MAX : (uint32_t)centralOffset);
    YTKACEAppend16(end, 0);
    if (!YTKACEWriteData(output, end, error)) {
        [output closeFile];
        return NO;
    }
    [output closeFile];
    return YES;
}

static uint64_t YTKACEBackupSize(NSArray<NSDictionary *> *entries) {
    uint64_t total = 0;
    for (NSDictionary *entry in entries) {
        @autoreleasepool {
            NSNumber *size = nil;
            [entry[@"url"] getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
            uint64_t value = size.unsignedLongLongValue;
            if (UINT64_MAX - total < value) return UINT64_MAX;
            total += value;
        }
    }
    return total;
}

static BOOL YTKACEHasBackupSpace(NSURL *URL,
                                 uint64_t required,
                                 NSError **error) {
    NSNumber *available = nil;
    [URL getResourceValue:&available
                   forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                    error:nil];
    if (available == nil) return YES;
    uint64_t reserve = 128ULL * 1024ULL * 1024ULL;
    if (required <= UINT64_MAX - reserve &&
        available.unsignedLongLongValue >= required + reserve) return YES;
    if (error != NULL) {
        *error = YTKACEBackupError(14, @"Not enough free space to create the backup");
    }
    return NO;
}

static NSArray<NSDictionary *> *YTKACEBackupEntries(BOOL includeDownloads, NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *root = YTKACEApplicationSupportDirectory();
    NSURL *settingsURL = [root URLByAppendingPathComponent:@"SettingsBackup.plist"];
    if (![YTKACEBackupSettings() writeToURL:settingsURL atomically:YES]) {
        if (error != NULL) *error = YTKACEBackupError(6, @"Settings could not be saved");
        return nil;
    }
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray arrayWithObject:@{
        @"url": settingsURL, @"name": @"SettingsBackup.plist"
    }];
    // Files the settings point at: the background picture and imported fonts.
    NSURL *background = [root URLByAppendingPathComponent:@"Background.jpg"];
    if ([manager fileExistsAtPath:background.path]) {
        [entries addObject:@{@"url": background, @"name": @"Assets/Background.jpg"}];
    }
    NSURL *fonts = [root URLByAppendingPathComponent:@"Fonts" isDirectory:YES];
    for (NSURL *font in [manager contentsOfDirectoryAtURL:fonts includingPropertiesForKeys:nil
                                                  options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        [entries addObject:@{@"url": font,
                             @"name": [@"Assets/Fonts" stringByAppendingPathComponent:font.lastPathComponent]}];
    }
    if (!includeDownloads) return entries;
    NSURL *downloads = [root URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    NSDirectoryEnumerator<NSURL *> *items = [manager enumeratorAtURL:downloads
        includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                           options:NSDirectoryEnumerationSkipsHiddenFiles
                      errorHandler:nil];
    for (NSURL *URL in items) {
        NSNumber *regular = nil;
        [URL getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
        if (!regular.boolValue) continue;
        NSString *relative = YTKACERelativePath(URL, downloads);
        if (relative.length == 0) continue;
        [entries addObject:@{
            @"url": URL,
            @"name": [@"Downloads" stringByAppendingPathComponent:relative]
        }];
    }
    return entries;
}

static BOOL YTKACEExtractStoredZip(NSURL *URL, NSURL *destination, NSError **error) {
    NSFileHandle *input = [NSFileHandle fileHandleForReadingFromURL:URL error:error];
    if (input == nil) return NO;
    NSFileManager *manager = NSFileManager.defaultManager;
    while (true) {
        NSData *fixed = [input readDataOfLength:30];
        if (fixed.length == 0) break;
        if (fixed.length < 4) {
            if (error != NULL) *error = YTKACEBackupError(7, @"The backup is incomplete");
            [input closeFile];
            return NO;
        }
        const uint8_t *bytes = (const uint8_t *)fixed.bytes;
        uint32_t signature = YTKACERead32(bytes);
        if (signature == 0x02014b50 || signature == 0x06054b50) break;
        if (signature != 0x04034b50 || fixed.length != 30) {
            if (error != NULL) *error = YTKACEBackupError(8, @"This is not a YTKACE backup");
            [input closeFile];
            return NO;
        }
        uint16_t flags = YTKACERead16(bytes + 6);
        uint16_t method = YTKACERead16(bytes + 8);
        uint16_t dosTime = YTKACERead16(bytes + 10);
        uint16_t dosDate = YTKACERead16(bytes + 12);
        uint32_t expectedCRC = YTKACERead32(bytes + 14);
        uint32_t compressedSize32 = YTKACERead32(bytes + 18);
        uint32_t size32 = YTKACERead32(bytes + 22);
        uint16_t nameLength = YTKACERead16(bytes + 26);
        uint16_t extraLength = YTKACERead16(bytes + 28);
        if ((flags & 0x0008) != 0 || method != 0) {
            if (error != NULL) *error = YTKACEBackupError(9, @"Unsupported ZIP compression");
            [input closeFile];
            return NO;
        }
        NSData *nameData = YTKACEReadData(input, nameLength, error);
        if (nameData == nil || nameData.length != nameLength) {
            if (error != NULL && *error == nil) {
                *error = YTKACEBackupError(11, @"The backup is incomplete");
            }
            [input closeFile];
            return NO;
        }
        NSString *name = [[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding];
        NSData *extra = extraLength == 0 ? NSData.data :
            YTKACEReadData(input, extraLength, error);
        if (extra == nil || extra.length != extraLength) {
            if (error != NULL && *error == nil) {
                *error = YTKACEBackupError(11, @"The backup is incomplete");
            }
            [input closeFile];
            return NO;
        }
        uint64_t compressedSize = compressedSize32;
        uint64_t size = size32;
        if (compressedSize32 == UINT32_MAX || size32 == UINT32_MAX) {
            const uint8_t *extraBytes = (const uint8_t *)extra.bytes;
            NSUInteger cursor = 0;
            BOOL parsedSize = size32 != UINT32_MAX;
            BOOL parsedCompressedSize = compressedSize32 != UINT32_MAX;
            while (cursor + 4 <= extra.length) {
                uint16_t identifier = YTKACERead16(extraBytes + cursor);
                uint16_t length = YTKACERead16(extraBytes + cursor + 2);
                cursor += 4;
                if (cursor + length > extra.length) break;
                if (identifier == 0x0001) {
                    NSUInteger valueCursor = cursor;
                    if (size32 == UINT32_MAX && valueCursor + 8 <= cursor + length) {
                        size = YTKACERead64(extraBytes + valueCursor);
                        valueCursor += 8;
                        parsedSize = YES;
                    }
                    if (compressedSize32 == UINT32_MAX &&
                        valueCursor + 8 <= cursor + length) {
                        compressedSize = YTKACERead64(extraBytes + valueCursor);
                        valueCursor += 8;
                        parsedCompressedSize = YES;
                    }
                    break;
                }
                cursor += length;
            }
            if (!parsedSize || !parsedCompressedSize) {
                if (error != NULL) *error = YTKACEBackupError(9, @"Invalid ZIP64 backup");
                [input closeFile];
                return NO;
            }
        }
        if (compressedSize != size) {
            if (error != NULL) *error = YTKACEBackupError(9, @"Unsupported ZIP compression");
            [input closeFile];
            return NO;
        }
        NSString *clean = name.stringByStandardizingPath;
        BOOL allowed = [clean isEqualToString:@"SettingsBackup.plist"] ||
            [clean hasPrefix:@"Downloads/"] || [clean hasPrefix:@"Assets/"];
        if (!allowed || [clean isEqualToString:@".."] ||
            [clean hasPrefix:@"/"] || [clean containsString:@"../"]) {
            if (error != NULL) *error = YTKACEBackupError(10, @"The backup contains an unsafe path");
            [input closeFile];
            return NO;
        }
        NSURL *outputURL = [destination URLByAppendingPathComponent:clean];
        [manager createDirectoryAtURL:outputURL.URLByDeletingLastPathComponent
          withIntermediateDirectories:YES attributes:nil error:nil];
        [manager createFileAtPath:outputURL.path contents:nil attributes:nil];
        NSFileHandle *output = [NSFileHandle fileHandleForWritingToURL:outputURL error:error];
        if (output == nil) {
            [input closeFile];
            return NO;
        }
        uint64_t remaining = size;
        uLong crc = crc32(0L, Z_NULL, 0);
        while (remaining != 0) {
            @autoreleasepool {
                NSUInteger amount = (NSUInteger)MIN((uint64_t)(1024 * 1024), remaining);
                NSData *chunk = YTKACEReadData(input, amount, error);
                if (chunk.length != amount) {
                    [output closeFile];
                    [input closeFile];
                    if (error != NULL && *error == nil) {
                        *error = YTKACEBackupError(11, @"The backup is incomplete");
                    }
                    return NO;
                }
                if (!YTKACEWriteData(output, chunk, error)) {
                    [output closeFile];
                    [input closeFile];
                    return NO;
                }
                crc = crc32(crc, (const Bytef *)chunk.bytes, (uInt)chunk.length);
                remaining -= chunk.length;
            }
        }
        [output closeFile];
        if ((uint32_t)crc != expectedCRC) {
            [input closeFile];
            if (error != NULL) *error = YTKACEBackupError(12, @"A backup file is damaged");
            return NO;
        }
        // Backups made before dates were saved have none; those files keep
        // the time they were restored.
        NSDate *modified = YTKACEExtraTimestamp(extra) ?: YTKACEDateFromDOS(dosTime, dosDate);
        if (modified != nil) {
            [outputURL setResourceValue:modified forKey:NSURLContentModificationDateKey error:nil];
        }
    }
    [input closeFile];
    return YES;
}

static void YTKACERestoreDownloads(NSURL *source, NSURL *destination) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSDirectoryEnumerator<NSURL *> *items = [manager enumeratorAtURL:source
        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                           options:0 errorHandler:nil];
    for (NSURL *URL in items) {
        NSNumber *directory = nil;
        [URL getResourceValue:&directory forKey:NSURLIsDirectoryKey error:nil];
        if (directory.boolValue) continue;
        NSString *relative = YTKACERelativePath(URL, source);
        NSArray<NSString *> *components = relative.pathComponents;
        NSUInteger categoryIndex = NSNotFound;
        NSString *category = nil;
        for (NSUInteger index = 0; index < components.count; index++) {
            for (NSString *candidate in @[@"Video", @"Audio", @"Shorts"]) {
                if ([components[index] caseInsensitiveCompare:candidate] == NSOrderedSame) {
                    categoryIndex = index;
                    category = candidate;
                    break;
                }
            }
            if (categoryIndex != NSNotFound) break;
        }
        if (categoryIndex == NSNotFound || categoryIndex + 1 >= components.count) continue;
        NSURL *target = [destination URLByAppendingPathComponent:category isDirectory:YES];
        for (NSUInteger index = categoryIndex + 1; index < components.count; index++) {
            target = [target URLByAppendingPathComponent:components[index]];
        }
        [manager createDirectoryAtURL:target.URLByDeletingLastPathComponent
          withIntermediateDirectories:YES attributes:nil error:nil];
        [manager removeItemAtURL:target error:nil];
        NSDate *modified = YTKACEModificationDate(URL);
        if ([manager copyItemAtURL:URL toURL:target error:nil] && modified != nil) {
            [target setResourceValue:modified forKey:NSURLContentModificationDateKey error:nil];
        }
    }
}

// The background picture and the imported fonts go back where YTKACE keeps
// them; the fonts are registered so they can be used without a restart.
static void YTKACERestoreAssets(NSURL *assets) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *root = YTKACEApplicationSupportDirectory();
    NSURL *background = [assets URLByAppendingPathComponent:@"Background.jpg"];
    BOOL restoredBackground = NO;
    if ([manager fileExistsAtPath:background.path]) {
        NSURL *target = [root URLByAppendingPathComponent:@"Background.jpg"];
        [manager removeItemAtURL:target error:nil];
        restoredBackground = [manager copyItemAtURL:background toURL:target error:nil];
    }
    NSURL *fonts = [assets URLByAppendingPathComponent:@"Fonts" isDirectory:YES];
    NSURL *fontsTarget = [root URLByAppendingPathComponent:@"Fonts" isDirectory:YES];
    NSUInteger restoredFonts = 0;
    for (NSURL *font in [manager contentsOfDirectoryAtURL:fonts includingPropertiesForKeys:nil
                                                  options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        [manager createDirectoryAtURL:fontsTarget withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *target = [fontsTarget URLByAppendingPathComponent:font.lastPathComponent];
        if ([manager fileExistsAtPath:target.path]) {
            CTFontManagerUnregisterFontsForURL((__bridge CFURLRef)target, kCTFontManagerScopeProcess, NULL);
            [manager removeItemAtURL:target error:nil];
        }
        if ([manager copyItemAtURL:font toURL:target error:nil]) {
            CTFontManagerRegisterFontsForURL((__bridge CFURLRef)target, kCTFontManagerScopeProcess, NULL);
            restoredFonts++;
        }
    }
    YTKACEDownloadLog(@"backup", @"restored background=%d fonts=%lu", restoredBackground,
                      (unsigned long)restoredFonts);
}

@implementation YTKACEBackupManager

+ (void)createBackupWithCompletion:(YTKACEBackupCreationCompletion)completion {
    [self createBackupIncludingDownloads:YES completion:completion];
}

+ (void)createBackupIncludingDownloads:(BOOL)includeDownloads
                            completion:(YTKACEBackupCreationCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSError *error = nil;
            NSFileManager *manager = NSFileManager.defaultManager;
            NSURL *URL = nil;
            @try {
                NSURL *backups = [[NSURL fileURLWithPath:NSTemporaryDirectory()
                                              isDirectory:YES]
                    URLByAppendingPathComponent:@"YTKACEBackups" isDirectory:YES];
                [manager removeItemAtURL:backups error:nil];
                [manager createDirectoryAtURL:backups
                  withIntermediateDirectories:YES attributes:nil error:&error];
                NSDateFormatter *formatter = [NSDateFormatter new];
                formatter.dateFormat = @"yyyyMMdd-HHmmss";
                NSString *name = [NSString stringWithFormat:@"YTPRO-%@-%@.zip",
                    includeDownloads ? @"Backup" : @"Settings", [formatter stringFromDate:NSDate.date]];
                URL = error == nil ? [backups URLByAppendingPathComponent:name] : nil;
                NSArray *entries = error == nil ? YTKACEBackupEntries(includeDownloads, &error) : nil;
                uint64_t size = entries == nil ? 0 : YTKACEBackupSize(entries);
                if (entries != nil && !YTKACEHasBackupSpace(backups, size, &error)) {
                    entries = nil;
                }
                if (entries != nil && !YTKACEWriteZip(URL, entries, &error)) {
                    [manager removeItemAtURL:URL error:nil];
                    URL = nil;
                }
            } @catch (NSException *exception) {
                error = YTKACEBackupException(exception);
                if (URL != nil) [manager removeItemAtURL:URL error:nil];
                URL = nil;
            }
            if (error != nil) URL = nil;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(URL, error); });
        }
    });
}

+ (void)restoreBackupFromURL:(NSURL *)URL
                  completion:(YTKACEBackupRestoreCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *manager = NSFileManager.defaultManager;
        NSError *error = nil;
        NSURL *temporary = [YTKACEApplicationSupportDirectory()
            URLByAppendingPathComponent:[@"Restore-" stringByAppendingString:NSUUID.UUID.UUIDString]
                             isDirectory:YES];
        [manager createDirectoryAtURL:temporary withIntermediateDirectories:YES
                           attributes:nil error:nil];
        if (YTKACEExtractStoredZip(URL, temporary, &error)) {
            NSURL *restoredDownloads = [temporary URLByAppendingPathComponent:@"Downloads"
                                                                   isDirectory:YES];
            NSURL *downloads = [YTKACEApplicationSupportDirectory()
                URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
            if ([manager fileExistsAtPath:restoredDownloads.path]) {
                [manager createDirectoryAtURL:downloads withIntermediateDirectories:YES
                                   attributes:nil error:nil];
                YTKACERestoreDownloads(restoredDownloads, downloads);
            }
            NSDictionary *settings = [NSDictionary dictionaryWithContentsOfURL:
                [temporary URLByAppendingPathComponent:@"SettingsBackup.plist"]];
            YTKACEApplyBackupSettings(settings);
            YTKACERestoreAssets([temporary URLByAppendingPathComponent:@"Assets" isDirectory:YES]);
        }
        [manager removeItemAtURL:temporary error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error == nil) {
                [NSNotificationCenter.defaultCenter
                    postNotificationName:@"YTKACEDownloadLibraryChanged" object:nil];
            }
            completion(error);
        });
    });
}

@end
