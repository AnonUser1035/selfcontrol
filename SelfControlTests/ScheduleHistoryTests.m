//
//  ScheduleHistoryTests.m
//  SelfControl
//
//  fork: standalone tests for schedule time zone handling (SCScheduleUtilities) and block history recording
//  (SCBlockHistory). They're Foundation-only, so they build without Xcode. From the repo root:
//
//    clang -fobjc-arc -framework Foundation -ICommon/Utility Common/Utility/SCScheduleUtilities.m \
//          Common/Utility/SCBlockHistory.m SelfControlTests/ScheduleHistoryTests.m -o /tmp/schedule-history-tests \
//      && /tmp/schedule-history-tests
//
//  Time zone changes are simulated by changing TZ and resetting NSTimeZone's cached system zone.
//
#import <Foundation/Foundation.h>
#import "SCScheduleUtilities.h"
#import "SCBlockHistory.h"

static int failures = 0, checks = 0;
#define CHECK(cond, ...) do { checks++; if (!(cond)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void setZone(const char* name) {
    setenv("TZ", name, 1);
    [NSTimeZone resetSystemTimeZone];
}

static NSDate* at(NSString* zone, NSInteger y, NSInteger mo, NSInteger d, NSInteger h, NSInteger mi) {
    NSCalendar* cal = [[NSCalendar alloc] initWithCalendarIdentifier: NSCalendarIdentifierGregorian];
    cal.timeZone = [NSTimeZone timeZoneWithName: zone];
    NSDateComponents* c = [NSDateComponents new];
    c.year = y; c.month = mo; c.day = d; c.hour = h; c.minute = mi;
    return [cal dateFromComponents: c];
}

static NSArray<NSArray<NSDate*>*>* windowsNear(NSDictionary* schedule, NSDate* date) {
    return [SCScheduleUtilities windowsForSchedule: schedule overlappingFrom: [date dateByAddingTimeInterval: -86400] to: [date dateByAddingTimeInterval: 86400]];
}

static NSDictionary* weekly(NSString* name, NSArray* days, NSInteger start, NSInteger end) {
    return [SCScheduleUtilities scheduleWithName: name weekdays: days startMinute: start endMinute: end blocklist: @[@"a.com", @"b.com"] blockSettings: @{}];
}

static void testTimeZoneFollowsSystem(void) {
    setZone("America/Chicago");
    CHECK([[SCScheduleUtilities currentTimeZone].name isEqualToString: @"America/Chicago"], "zone is %s", [SCScheduleUtilities currentTimeZone].name.UTF8String);
    setZone("America/New_York");
    CHECK([[SCScheduleUtilities currentTimeZone].name isEqualToString: @"America/New_York"], "zone after change is %s", [SCScheduleUtilities currentTimeZone].name.UTF8String);
    CHECK([[SCScheduleUtilities currentCalendar].timeZone.name isEqualToString: @"America/New_York"], "calendar zone");
}

// The reported bug: a calendar made while in Central, used after moving to Eastern, turns "now for 2 hours" into a
// window an hour early. The new constructor keeps the window where it was asked for.
static void testQuickBlockAfterTravel(void) {
    setZone("America/Chicago");
    NSCalendar* stale = [[NSCalendar alloc] initWithCalendarIdentifier: NSCalendarIdentifierGregorian];
    stale.timeZone = [NSTimeZone systemTimeZone]; // what the panel used to keep from launch
    setZone("America/New_York");

    NSDate* now = at(@"America/New_York", 2026, 11, 29, 14, 20);
    NSDate* end = [now dateByAddingTimeInterval: 2 * 3600];

    // old code path
    NSDateComponents* s = [stale components: NSCalendarUnitHour | NSCalendarUnitMinute fromDate: now];
    NSDateComponents* e = [stale components: NSCalendarUnitHour | NSCalendarUnitMinute fromDate: end];
    NSDictionary* old = [SCScheduleUtilities oneOffScheduleWithName: @"Quick block" date: [SCScheduleUtilities dateStringForDate: now]
                                                        startMinute: s.hour * 60 + s.minute endMinute: e.hour * 60 + e.minute
                                                          blocklist: @[@"a.com"] blockSettings: @{}];
    NSArray* oldWindows = windowsNear(old, now);
    CHECK(oldWindows.count == 1 && fabs([oldWindows[0][1] timeIntervalSinceDate: now] - 3600) < 1,
          "old path should reproduce the bug (ends 1h after start), got %s", [[oldWindows description] UTF8String]);

    // new code path
    NSDictionary* fixed = [SCScheduleUtilities oneOffScheduleWithName: @"Quick block" start: now end: end blocklist: @[@"a.com"] blockSettings: @{}];
    NSArray* windows = windowsNear(fixed, now);
    CHECK(windows.count == 1, "one window");
    CHECK(windows.count == 1 && fabs([windows[0][0] timeIntervalSinceDate: now]) < 1, "starts now: %s", [[windows description] UTF8String]);
    CHECK(windows.count == 1 && fabs([windows[0][1] timeIntervalSinceDate: end]) < 1, "ends 2h later: %s", [[windows description] UTF8String]);
    CHECK([fixed[SCScheduleKeyStartMinute] integerValue] == 14 * 60 + 20, "start minute %ld", (long)[fixed[SCScheduleKeyStartMinute] integerValue]);
    CHECK([fixed[SCScheduleKeyEndMinute] integerValue] == 16 * 60 + 20, "end minute");
    CHECK([fixed[SCScheduleKeyDate] isEqualToString: @"2026-11-29"], "date %s", [fixed[SCScheduleKeyDate] UTF8String]);
    CHECK([SCScheduleUtilities activeWindowEndForSchedule: fixed atDate: [now dateByAddingTimeInterval: 90 * 60]] != nil, "still active after 1.5h");

    // across midnight
    NSDate* late = at(@"America/New_York", 2026, 11, 29, 23, 30);
    NSDictionary* overnight = [SCScheduleUtilities oneOffScheduleWithName: nil start: late end: [late dateByAddingTimeInterval: 3600] blocklist: @[@"a.com"] blockSettings: @{}];
    NSArray* ow = windowsNear(overnight, late);
    CHECK(ow.count == 1 && fabs([ow[0][0] timeIntervalSinceDate: late]) < 1 && fabs([ow[0][1] timeIntervalSinceDate: late] - 3600) < 1,
          "overnight window: %s", [[ow description] UTF8String]);
}

static void testSubtract(void) {
    NSDate* t0 = [NSDate dateWithTimeIntervalSinceReferenceDate: 0];
    NSDate* (^t)(double) = ^NSDate*(double h) { return [t0 dateByAddingTimeInterval: h * 3600]; };
    NSArray* pieces = [SCScheduleUtilities windows: @[@[t(0), t(4)]] bySubtracting: @[@[t(1), t(2)], @[t(3), t(5)]]];
    CHECK(pieces.count == 2, "two pieces: %s", [[pieces description] UTF8String]);
    CHECK(pieces.count == 2 && [pieces[0][0] isEqual: t(0)] && [pieces[0][1] isEqual: t(1)] && [pieces[1][0] isEqual: t(2)] && [pieces[1][1] isEqual: t(3)], "piece bounds");
    NSArray* none = [SCScheduleUtilities windows: @[@[t(1), t(2)]] bySubtracting: @[@[t(0), t(3)]]];
    CHECK(none.count == 0, "fully covered");
}

static NSDictionary* record(NSDictionary* h, NSArray* schedules, BOOL running, NSDate* blockEnd, NSDate* now, BOOL* changed) {
    return [SCBlockHistory history: h byRecordingSchedules: schedules blockRunning: running blockEnd: blockEnd atDate: now changed: changed];
}

static void testHistoryWindows(void) {
    setZone("America/New_York");
    NSString* NY = @"America/New_York";
    // Sunday Nov 29 2026; schedule every day 13:00-15:00
    NSDictionary* daily = weekly(@"Work", @[@1, @2, @3, @4, @5, @6, @7], 13 * 60, 15 * 60);
    NSDate* now = at(NY, 2026, 11, 29, 14, 0);
    BOOL changed = NO;

    // first run: the active window is recorded as scheduled, Since = now
    NSDictionary* h = record(nil, @[daily], NO, nil, now, &changed);
    CHECK(changed, "first run changes");
    CHECK([[SCBlockHistory sinceDateInHistory: h] isEqual: now], "since = now");
    NSArray* w = h[SCHistoryKeyWindows];
    CHECK(w.count == 1, "one window recorded, got %lu", (unsigned long)w.count);
    CHECK(w.count == 1 && [w[0][SCHistoryKeyStart] isEqual: at(NY, 2026, 11, 29, 13, 0)], "true start on first run");
    CHECK(w.count == 1 && [w[0][SCHistoryKeyEnd] isEqual: at(NY, 2026, 11, 29, 15, 0)], "end");
    CHECK(w.count == 1 && [w[0][SCHistoryKeyName] isEqual: @"Work"] && [w[0][SCHistoryKeySiteCount] integerValue] == 2 && [w[0][SCHistoryKeyWeekly] boolValue], "metadata");

    // 15 s later nothing new
    NSDate* later = [now dateByAddingTimeInterval: 15];
    h = record(h, @[daily], NO, nil, later, &changed);
    CHECK(!changed, "no change on a quiet pass");
    CHECK([h[SCHistoryKeyLastCheck] isEqual: later], "last check moves");
    CHECK([h[SCHistoryKeyWindows] count] == 1, "still one window");

    // a schedule added mid-window: recorded from (about) when it was added, not its scheduled start
    NSDictionary* added = weekly(@"Evening", @[@1], 13 * 60 + 30, 16 * 60);
    NSDate* afterAdd = [later dateByAddingTimeInterval: 15];
    h = record(h, @[daily, added], NO, nil, afterAdd, &changed);
    CHECK(changed, "new window is a change");
    NSDictionary* eve = [h[SCHistoryKeyWindows] lastObject];
    CHECK([eve[SCHistoryKeyScheduleID] isEqual: added[SCScheduleKeyID]], "evening recorded");
    CHECK([eve[SCHistoryKeyStart] isEqual: later], "clamped to the last check, got %s", [[eve[SCHistoryKeyStart] description] UTF8String]);

    // the daemon is off for two days; a one-off yesterday and Monday's daily window come and go meanwhile
    NSDate* yesterday10 = at(NY, 2026, 11, 30, 10, 0);
    NSDictionary* oneOff = [SCScheduleUtilities oneOffScheduleWithName: @"Errand" start: yesterday10 end: [yesterday10 dateByAddingTimeInterval: 3600] blocklist: @[@"x.com"] blockSettings: @{}];
    NSDate* back = at(NY, 2026, 12, 1, 9, 0);
    h = record(h, @[daily, added, oneOff], NO, nil, back, &changed);
    CHECK(changed, "catch-up after downtime");
    NSArray<NSDictionary*>* all = h[SCHistoryKeyWindows];
    NSDictionary* errand = nil; NSDictionary* monday = nil;
    for (NSDictionary* e in all) {
        if ([e[SCHistoryKeyScheduleID] isEqual: oneOff[SCScheduleKeyID]]) errand = e;
        if ([e[SCHistoryKeyScheduleID] isEqual: daily[SCScheduleKeyID]] && [e[SCHistoryKeyEnd] isEqual: at(NY, 2026, 11, 30, 15, 0)]) monday = e;
    }
    CHECK(errand != nil && [errand[SCHistoryKeyStart] isEqual: yesterday10] && ![errand[SCHistoryKeyWeekly] boolValue], "one-off from downtime kept its real time: %s", [[errand description] UTF8String]);
    CHECK(monday != nil && [monday[SCHistoryKeyStart] isEqual: at(NY, 2026, 11, 30, 13, 0)], "daily window from downtime: %s", [[monday description] UTF8String]);
    // what one pass adds is in time order (the errand on Monday morning before Monday's daily window)
    CHECK([all indexOfObject: errand] < [all indexOfObject: monday], "added oldest first");

    // skipped and disabled windows aren't recorded
    NSMutableDictionary* skipping = [weekly(@"Skip", @[@3], 13 * 60, 14 * 60) mutableCopy]; // Tuesdays
    skipping[SCScheduleKeySkipDates] = @[@"2026-12-01"];
    NSMutableDictionary* disabled = [weekly(@"Off", @[@3], 13 * 60, 14 * 60) mutableCopy];
    disabled[SCScheduleKeyEnabled] = @NO;
    NSUInteger before = [h[SCHistoryKeyWindows] count];
    h = record(h, @[skipping, disabled], NO, nil, at(NY, 2026, 12, 1, 13, 30), &changed);
    CHECK([h[SCHistoryKeyWindows] count] == before, "skipped/disabled not recorded");

    // recorded windows are absolute: a time zone change doesn't move them
    setZone("America/Los_Angeles");
    NSArray* inRange = [SCBlockHistory windowsInHistory: h overlappingFrom: at(NY, 2026, 11, 30, 10, 0) to: at(NY, 2026, 11, 30, 10, 30)];
    CHECK(inRange.count == 1 && [inRange[0][SCHistoryKeyStart] isEqual: yesterday10], "query by absolute time after a zone change");
    setZone("America/New_York");
}

static void testHistoryBlocks(void) {
    setZone("America/New_York");
    NSString* NY = @"America/New_York";
    NSDate* start = at(NY, 2026, 11, 29, 14, 20);
    NSDate* end = [start dateByAddingTimeInterval: 2 * 3600];
    BOOL changed = NO;

    NSDictionary* h = record(nil, @[], YES, end, start, &changed);
    NSArray* blocks = h[SCHistoryKeyBlocks];
    CHECK(blocks.count == 1 && [blocks[0][SCHistoryKeyOpen] boolValue] && [blocks[0][SCHistoryKeyStart] isEqual: start] && [blocks[0][SCHistoryKeyEnd] isEqual: end], "opened: %s", [[blocks description] UTF8String]);

    // extended by 30 minutes
    NSDate* extended = [end dateByAddingTimeInterval: 1800];
    h = record(h, @[], YES, extended, [start dateByAddingTimeInterval: 600], &changed);
    blocks = h[SCHistoryKeyBlocks];
    CHECK(changed && blocks.count == 1 && [blocks[0][SCHistoryKeyEnd] isEqual: extended], "extended");

    // quiet pass
    h = record(h, @[], YES, extended, [start dateByAddingTimeInterval: 700], &changed);
    CHECK(!changed, "running block unchanged");

    // ends on time; the daemon notices a second later
    NSDate* noticed = [extended dateByAddingTimeInterval: 1];
    h = record(h, @[], NO, nil, noticed, &changed);
    blocks = h[SCHistoryKeyBlocks];
    CHECK(changed && blocks.count == 1 && ![blocks[0][SCHistoryKeyOpen] boolValue] && [blocks[0][SCHistoryKeyEnd] isEqual: extended], "closed at its end: %s", [[blocks description] UTF8String]);

    // a block that's cut short (settings removed) closes now
    NSDate* s2 = at(NY, 2026, 11, 30, 9, 0);
    h = record(h, @[], YES, [s2 dateByAddingTimeInterval: 3600], s2, &changed);
    NSDate* cut = [s2 dateByAddingTimeInterval: 600];
    h = record(h, @[], NO, nil, cut, &changed);
    blocks = h[SCHistoryKeyBlocks];
    CHECK(blocks.count == 2 && [[blocks lastObject][SCHistoryKeyEnd] isEqual: cut], "cut short");

    // an expired block still flagged as running is treated as over
    NSDate* s3 = at(NY, 2026, 12, 1, 9, 0);
    h = record(h, @[], YES, [s3 dateByAddingTimeInterval: 60], s3, &changed);
    h = record(h, @[], YES, [s3 dateByAddingTimeInterval: 60], [s3 dateByAddingTimeInterval: 120], &changed);
    CHECK(![[h[SCHistoryKeyBlocks] lastObject][SCHistoryKeyOpen] boolValue], "expired -> closed");
    CHECK([[h[SCHistoryKeyBlocks] lastObject][SCHistoryKeyEnd] isEqual: [s3 dateByAddingTimeInterval: 60]], "closed at its end date");

    // queries
    NSArray* q = [SCBlockHistory blocksInHistory: h overlappingFrom: at(NY, 2026, 11, 29, 0, 0) to: at(NY, 2026, 11, 30, 0, 0)];
    CHECK(q.count == 1, "one block on the 29th");

    // retention
    NSDate* farFuture = [extended dateByAddingTimeInterval: 410 * 86400];
    h = record(h, @[], NO, nil, farFuture, &changed);
    CHECK(changed && [h[SCHistoryKeyBlocks] count] == 0, "old blocks dropped");
}

static void testWriteRead(void) {
    // round trip through a plist (the real path needs root, so just check serialization)
    BOOL changed;
    NSDictionary* h = record(nil, @[weekly(nil, @[@1], 0, 60)], YES, [NSDate dateWithTimeIntervalSinceNow: 600], [NSDate date], &changed);
    NSError* err = nil;
    NSData* data = [NSPropertyListSerialization dataWithPropertyList: h format: NSPropertyListBinaryFormat_v1_0 options: 0 error: &err];
    CHECK(data != nil, "serializes: %s", err.description.UTF8String);
    CHECK([SCBlockHistory readHistory] == nil || [[SCBlockHistory readHistory] isKindOfClass: [NSDictionary class]], "read tolerates the real file");
}

int main(void) {
    @autoreleasepool {
        testTimeZoneFollowsSystem();
        testQuickBlockAfterTravel();
        testSubtract();
        testHistoryWindows();
        testHistoryBlocks();
        testWriteRead();
        printf("%d checks, %d failures\n", checks, failures);
    }
    return failures == 0 ? 0 : 1;
}
