//
//  SCBlockHistory.m
//  SelfControl
//

#import "SCBlockHistory.h"
#import "SCScheduleUtilities.h"

NSString* const SCHistoryKeySince = @"Since";
NSString* const SCHistoryKeyLastCheck = @"LastCheck";
NSString* const SCHistoryKeyWindows = @"Windows";
NSString* const SCHistoryKeyBlocks = @"Blocks";

NSString* const SCHistoryKeyStart = @"Start";
NSString* const SCHistoryKeyEnd = @"End";
NSString* const SCHistoryKeyScheduleID = @"ScheduleID";
NSString* const SCHistoryKeyName = @"Name";
NSString* const SCHistoryKeySiteCount = @"SiteCount";
NSString* const SCHistoryKeyWeekly = @"Weekly";
NSString* const SCHistoryKeyOpen = @"Open";

static NSString* const kVersionKey = @"Version";
static NSInteger const kVersion = 1;
static NSTimeInterval const kRetentionSeconds = 400 * 24 * 60 * 60;
static NSUInteger const kMaxEntries = 5000;
// how far back to look for windows that came around while the daemon wasn't running
static NSTimeInterval const kMaxLookbackSeconds = 8 * 24 * 60 * 60;

static BOOL SCIsDate(id value) { return [value isKindOfClass: [NSDate class]]; }

@implementation SCBlockHistory

+ (NSString*)filePath {
    return @"/usr/local/etc/.org.eyebeam.SelfControl.history.plist";
}

#pragma mark - Reading and writing

+ (NSDictionary*)readHistory {
    static NSDictionary* cached = nil;
    static NSDate* cachedModified = nil;
    static unsigned long long cachedSize = 0;
    @synchronized (self) {
        NSDictionary* attributes = [[NSFileManager defaultManager] attributesOfItemAtPath: self.filePath error: nil];
        if (attributes == nil) {
            cached = nil;
            cachedModified = nil;
            return nil;
        }
        NSDate* modified = attributes.fileModificationDate;
        unsigned long long size = attributes.fileSize;
        if (cached != nil && [modified isEqualToDate: cachedModified] && size == cachedSize) return cached;

        NSData* data = [NSData dataWithContentsOfFile: self.filePath];
        id plist = data ? [NSPropertyListSerialization propertyListWithData: data options: NSPropertyListImmutable format: NULL error: nil] : nil;
        cached = [plist isKindOfClass: [NSDictionary class]] ? plist : nil;
        cachedModified = modified;
        cachedSize = size;
        return cached;
    }
}

+ (BOOL)writeHistory:(NSDictionary*)history error:(NSError**)error {
    NSData* data = [NSPropertyListSerialization dataWithPropertyList: history format: NSPropertyListBinaryFormat_v1_0 options: 0 error: error];
    if (data == nil) return NO;
    NSFileManager* fileManager = [NSFileManager defaultManager];
    NSString* directory = [self.filePath stringByDeletingLastPathComponent];
    if (![fileManager fileExistsAtPath: directory]) {
        NSDictionary* attributes = @{ NSFilePosixPermissions: @0755, NSFileOwnerAccountID: @0, NSFileGroupOwnerAccountID: @0 };
        if (![fileManager createDirectoryAtPath: directory withIntermediateDirectories: YES attributes: attributes error: error]) return NO;
    }
    if (![data writeToFile: self.filePath options: NSDataWritingAtomic error: error]) return NO;
    // root-owned so only the daemon can change it, readable so the app can show it
    return [fileManager setAttributes: @{ NSFilePosixPermissions: @0644, NSFileOwnerAccountID: @0, NSFileGroupOwnerAccountID: @0 }
                         ofItemAtPath: self.filePath
                                error: error];
}

#pragma mark - Queries

+ (NSDate*)sinceDateInHistory:(NSDictionary*)history {
    id since = history[SCHistoryKeySince];
    return SCIsDate(since) ? since : nil;
}

+ (NSArray<NSDictionary*>*)entries:(id)entries overlappingFrom:(NSDate*)from to:(NSDate*)to {
    if (![entries isKindOfClass: [NSArray class]]) return @[];
    NSMutableArray* result = [NSMutableArray array];
    for (NSDictionary* entry in entries) {
        if (![entry isKindOfClass: [NSDictionary class]]) continue;
        NSDate* start = entry[SCHistoryKeyStart];
        NSDate* end = entry[SCHistoryKeyEnd];
        if (!SCIsDate(start) || !SCIsDate(end)) continue;
        if ([end compare: from] == NSOrderedDescending && [start compare: to] == NSOrderedAscending) [result addObject: entry];
    }
    return result;
}

+ (NSArray<NSDictionary*>*)windowsInHistory:(NSDictionary*)history overlappingFrom:(NSDate*)from to:(NSDate*)to {
    return [self entries: history[SCHistoryKeyWindows] overlappingFrom: from to: to];
}

+ (NSArray<NSDictionary*>*)blocksInHistory:(NSDictionary*)history overlappingFrom:(NSDate*)from to:(NSDate*)to {
    return [self entries: history[SCHistoryKeyBlocks] overlappingFrom: from to: to];
}

#pragma mark - Recording

+ (NSMutableArray<NSDictionary*>*)validEntries:(id)entries {
    NSMutableArray* result = [NSMutableArray array];
    if (![entries isKindOfClass: [NSArray class]]) return result;
    for (NSDictionary* entry in entries) {
        if ([entry isKindOfClass: [NSDictionary class]] && SCIsDate(entry[SCHistoryKeyStart]) && SCIsDate(entry[SCHistoryKeyEnd])) {
            [result addObject: entry];
        }
    }
    return result;
}

// windows are identified by schedule and end: a window's start can be recorded later than it really was (see below),
// but no two windows of one schedule end at the same moment
static NSString* SCWindowKey(NSString* scheduleID, NSDate* end) {
    return [NSString stringWithFormat: @"%@|%.0f", scheduleID, floor(end.timeIntervalSinceReferenceDate)];
}

+ (NSDictionary*)history:(NSDictionary*)history
    byRecordingSchedules:(NSArray*)schedules
            blockRunning:(BOOL)blockRunning
                blockEnd:(NSDate*)blockEnd
                  atDate:(NSDate*)now
                 changed:(BOOL*)changedOut {
    BOOL changed = NO;
    NSMutableDictionary* updated = [history isKindOfClass: [NSDictionary class]] ? [history mutableCopy] : [NSMutableDictionary dictionary];
    if (![updated[kVersionKey] isKindOfClass: [NSNumber class]]) {
        updated[kVersionKey] = @(kVersion);
        changed = YES;
    }
    if (!SCIsDate(updated[SCHistoryKeySince])) {
        updated[SCHistoryKeySince] = now;
        changed = YES;
    }

    // scheduled windows
    NSMutableArray<NSDictionary*>* windows = [self validEntries: updated[SCHistoryKeyWindows]];
    NSDate* lastCheck = SCIsDate(updated[SCHistoryKeyLastCheck]) ? updated[SCHistoryKeyLastCheck] : nil;
    if (lastCheck != nil && [lastCheck compare: now] == NSOrderedDescending) lastCheck = now; // the clock went back
    NSDate* from = [(lastCheck ?: now) laterDate: [now dateByAddingTimeInterval: -kMaxLookbackSeconds]];

    NSMutableSet<NSString*>* recorded = [NSMutableSet set];
    for (NSDictionary* entry in windows) {
        if ([entry[SCHistoryKeyScheduleID] isKindOfClass: [NSString class]]) [recorded addObject: SCWindowKey(entry[SCHistoryKeyScheduleID], entry[SCHistoryKeyEnd])];
    }
    NSMutableArray<NSDictionary*>* added = [NSMutableArray array];
    for (NSDictionary* schedule in [schedules isKindOfClass: [NSArray class]] ? schedules : @[]) {
        if (![schedule isKindOfClass: [NSDictionary class]] || ![schedule[SCScheduleKeyID] isKindOfClass: [NSString class]]) continue;
        // windowsForSchedule leaves out disabled schedules and skipped days
        for (NSArray<NSDate*>* window in [SCScheduleUtilities windowsForSchedule: schedule overlappingFrom: from to: [now dateByAddingTimeInterval: 0.001]]) {
            if ([window[0] compare: now] == NSOrderedDescending) continue;
            NSString* key = SCWindowKey(schedule[SCScheduleKeyID], window[1]);
            if ([recorded containsObject: key]) continue;
            [recorded addObject: key];

            // A window that was already under way at the last check but wasn't recorded then didn't exist yet: its
            // schedule was just added or turned on, so blocking only started now (well, somewhere since that check).
            // With no last check (the very first run) we can't tell, so take the window as it was scheduled.
            NSDate* start = lastCheck != nil ? [window[0] laterDate: lastCheck] : window[0];
            NSMutableDictionary* entry = [@{
                SCHistoryKeyStart: start,
                SCHistoryKeyEnd: window[1],
                SCHistoryKeyScheduleID: schedule[SCScheduleKeyID],
                SCHistoryKeySiteCount: @([schedule[SCScheduleKeyBlocklist] isKindOfClass: [NSArray class]] ? [schedule[SCScheduleKeyBlocklist] count] : 0),
                SCHistoryKeyWeekly: @(![SCScheduleUtilities isOneOffSchedule: schedule]),
            } mutableCopy];
            NSString* name = schedule[SCScheduleKeyName];
            if ([name isKindOfClass: [NSString class]] && name.length > 0) entry[SCHistoryKeyName] = name;
            [added addObject: entry];
        }
    }
    if (added.count > 0) {
        [added sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
            return [a[SCHistoryKeyStart] compare: b[SCHistoryKeyStart]];
        }];
        [windows addObjectsFromArray: added];
        changed = YES;
    }
    updated[SCHistoryKeyLastCheck] = now;

    // the block itself
    NSMutableArray<NSDictionary*>* blocks = [self validEntries: updated[SCHistoryKeyBlocks]];
    NSUInteger openIndex = [blocks indexOfObjectWithOptions: NSEnumerationReverse passingTest:^BOOL(NSDictionary* entry, NSUInteger i, BOOL* stop) {
        return [entry[SCHistoryKeyOpen] boolValue];
    }];
    BOOL running = blockRunning && SCIsDate(blockEnd) && [blockEnd compare: now] == NSOrderedDescending;
    if (running) {
        if (openIndex == NSNotFound) {
            [blocks addObject: @{ SCHistoryKeyStart: now, SCHistoryKeyEnd: blockEnd, SCHistoryKeyOpen: @YES }];
            changed = YES;
        } else if (fabs([blocks[openIndex][SCHistoryKeyEnd] timeIntervalSinceDate: blockEnd]) >= 1) {
            NSMutableDictionary* entry = [blocks[openIndex] mutableCopy];
            entry[SCHistoryKeyEnd] = blockEnd;
            blocks[openIndex] = entry;
            changed = YES;
        }
    } else if (openIndex != NSNotFound) {
        // it ended when it was due to, or now if it was cut short (or we only noticed now that its settings are gone)
        NSMutableDictionary* entry = [blocks[openIndex] mutableCopy];
        NSDate* end = [entry[SCHistoryKeyEnd] earlierDate: now];
        entry[SCHistoryKeyEnd] = [end laterDate: entry[SCHistoryKeyStart]];
        [entry removeObjectForKey: SCHistoryKeyOpen];
        blocks[openIndex] = entry;
        changed = YES;
    }

    // forget what's long over
    NSDate* cutoff = [now dateByAddingTimeInterval: -kRetentionSeconds];
    for (NSMutableArray<NSDictionary*>* list in @[windows, blocks]) {
        NSIndexSet* old = [list indexesOfObjectsPassingTest:^BOOL(NSDictionary* entry, NSUInteger i, BOOL* stop) {
            return ![entry[SCHistoryKeyOpen] boolValue] && [entry[SCHistoryKeyEnd] compare: cutoff] == NSOrderedAscending;
        }];
        if (old.count > 0) {
            [list removeObjectsAtIndexes: old];
            changed = YES;
        }
        if (list.count > kMaxEntries) {
            [list removeObjectsInRange: NSMakeRange(0, list.count - kMaxEntries)];
            changed = YES;
        }
    }
    updated[SCHistoryKeyWindows] = windows;
    updated[SCHistoryKeyBlocks] = blocks;

    if (changedOut != NULL) *changedOut = changed;
    return updated;
}

@end
