//
//  SCScheduleUtilities.h
//  SelfControl
//
//  Recurring scheduled blocks. Schedules are stored by the daemon in the secured
//  settings (key "Schedules") as an array of plist dictionaries, so they can travel
//  over XPC and be read (but not written) by the app and CLI.
//
//  This file depends only on Foundation so it can be shared by the app, CLI and daemon.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString* const SCScheduleErrorDomain;

extern NSString* const SCScheduleKeyID;            // NSString, unique (UUID)
extern NSString* const SCScheduleKeyName;          // NSString, optional label
extern NSString* const SCScheduleKeyEnabled;       // NSNumber (BOOL)
extern NSString* const SCScheduleKeyWeekdays;      // NSArray<NSNumber*>, 1 = Sunday ... 7 = Saturday (NSCalendar convention).
                                                   //   These are the days a window *starts* on.
extern NSString* const SCScheduleKeyStartMinute;   // NSNumber, minutes after local midnight, 0-1439
extern NSString* const SCScheduleKeyEndMinute;     // NSNumber, 0-1439. If <= start, the window ends the next day.
extern NSString* const SCScheduleKeyBlocklist;     // NSArray<NSString*>, the schedule's own copy of the sites to block
extern NSString* const SCScheduleKeyBlockSettings; // NSDictionary, same keys the app passes to startBlock (ClearCaches etc.)
extern NSString* const SCScheduleKeyDate;          // NSString "yyyy-MM-dd" (local). If present, this is a one-off schedule:
                                                   //   a single window starting on that date. Weekdays is ignored.
                                                   //   The daemon deletes one-offs once their window has ended.
extern NSString* const SCScheduleKeySkipDates;     // NSArray<NSString*> "yyyy-MM-dd", recurring schedules only: days whose
                                                   //   window (the one starting that day) is skipped.

extern NSUInteger const SCScheduleMaxCount;

// Changes that only make blocking stricter (start a block, extend it, add sites, add or enable a schedule)
// don't need an admin password, as long as the restriction they add lasts at most this long.
// Anything that loosens blocking, or adds a longer restriction, still needs the password.
extern NSInteger const SCPasswordlessMaxMinutes;

// Loosening a schedule (removing, disabling, shortening, skipping a day, removing sites) doesn't need the password
// as long as none of the restriction it takes away falls within this many minutes from now. Inside that window,
// or while the schedule is active, it's locked.
extern NSInteger const SCScheduleChangeNoticeMinutes;

// keys of the dictionaries occurrencesForSchedule: returns, one per window (oldest first, skipped ones included):
// start and end (NSDate), date ("yyyy-MM-dd", the day the window starts) and skipped (NSNumber, BOOL)
extern NSString* const SCOccurrenceKeyStart;
extern NSString* const SCOccurrenceKeyEnd;
extern NSString* const SCOccurrenceKeyDate;
extern NSString* const SCOccurrenceKeySkipped;

typedef NS_ENUM(NSInteger, SCScheduleRetimeScope) {
    SCScheduleRetimeOccurrence, // only the window starting on the given day. A recurring schedule skips that day
                                //   and gets a one-off copy at the new time.
    SCScheduleRetimeSeries      // every window of the schedule: its days and times shift by the same amount
};

@interface SCScheduleUtilities : NSObject

// Schedules are wall-clock times in the Mac's *current* time zone. Long-running processes (the daemon, the menu bar
// app) must not use a time zone cached from when they launched, or after travelling they read and write schedules an
// hour or more off. These pick up time zone changes on every call; use them instead of +[NSTimeZone systemTimeZone]
// or a calendar kept around from earlier.
+ (NSTimeZone*)currentTimeZone;
+ (NSCalendar*)currentCalendar; // Gregorian, in currentTimeZone

+ (NSMutableDictionary*)scheduleWithName:(nullable NSString*)name
                                weekdays:(NSArray<NSNumber*>*)weekdays
                             startMinute:(NSInteger)startMinute
                               endMinute:(NSInteger)endMinute
                               blocklist:(NSArray<NSString*>*)blocklist
                           blockSettings:(NSDictionary*)blockSettings;

// structural validation (types, ranges, non-empty lists, unique IDs)
+ (nullable NSError*)validateSchedule:(NSDictionary*)schedule;
+ (nullable NSError*)validateSchedules:(NSArray*)schedules;

// enforces "a schedule can't be removed, disabled or weakened while its window is active".
// adding sites to an active schedule is allowed.
+ (nullable NSError*)validateChangeFromSchedules:(nullable NSArray*)oldSchedules
                                     toSchedules:(NSArray*)newSchedules
                                          atDate:(NSDate*)date;

// if an enabled schedule has a window containing `date`, returns that window's end date, else nil
+ (nullable NSDate*)activeWindowEndForSchedule:(NSDictionary*)schedule atDate:(NSDate*)date;
+ (BOOL)scheduleIsActive:(NSDictionary*)schedule atDate:(NSDate*)date;
+ (NSArray<NSDictionary*>*)activeSchedules:(nullable NSArray*)schedules atDate:(NSDate*)date;
// next window start strictly after `date` for an enabled schedule, else nil
+ (nullable NSDate*)nextWindowStartForSchedule:(NSDictionary*)schedule afterDate:(NSDate*)date;
// windows of an enabled schedule that overlap [from, to), oldest first, each @[start, end]. Honors skip dates.
+ (NSArray<NSArray<NSDate*>*>*)windowsForSchedule:(NSDictionary*)schedule overlappingFrom:(NSDate*)from to:(NSDate*)to;
// when removing or loosening the whole schedule starts needing the password (its next window start minus the
// notice period; `date` itself if it's active). nil if it has no upcoming windows. A date <= `date` means locked now.
+ (nullable NSDate*)lockDateForSchedule:(NSDictionary*)schedule atDate:(NSDate*)date;
+ (BOOL)anyEnabledSchedules:(nullable NSArray*)schedules;

+ (nullable NSDictionary*)scheduleWithID:(NSString*)scheduleID inSchedules:(nullable NSArray*)schedules;

// one-off schedules
+ (NSMutableDictionary*)oneOffScheduleWithName:(nullable NSString*)name
                                          date:(NSString*)dateString
                                   startMinute:(NSInteger)startMinute
                                     endMinute:(NSInteger)endMinute
                                     blocklist:(NSArray<NSString*>*)blocklist
                                 blockSettings:(NSDictionary*)blockSettings;
+ (BOOL)isOneOffSchedule:(NSDictionary*)schedule;
+ (BOOL)oneOffScheduleIsExpired:(NSDictionary*)schedule atDate:(NSDate*)date;
+ (NSArray<NSDictionary*>*)schedulesByRemovingExpiredOneOffs:(nullable NSArray*)schedules atDate:(NSDate*)date;
// also drops skip dates whose window is long over
+ (NSArray<NSDictionary*>*)schedulesByPruningExpired:(nullable NSArray*)schedules atDate:(NSDate*)date;
+ (NSString*)dateStringForDate:(NSDate*)date;          // local "yyyy-MM-dd"
// a one-off for the window [start, end): its date and wall-clock minutes all come from one calendar in the current
// time zone, the same one the daemon reads them back with. Use this rather than converting dates by hand.
+ (NSMutableDictionary*)oneOffScheduleWithName:(nullable NSString*)name
                                         start:(NSDate*)start
                                           end:(NSDate*)end
                                     blocklist:(NSArray<NSString*>*)blocklist
                                 blockSettings:(NSDictionary*)blockSettings;
// "today", "tomorrow", a weekday ("fri", "friday": the next one, today included; "next fri": a week after that) or "yyyy-MM-dd"
+ (nullable NSString*)dateStringFromUserString:(NSString*)string atDate:(NSDate*)now;
+ (nullable NSDate*)dateForDateString:(NSString*)string; // local midnight of a "yyyy-MM-dd" string

// skip dates
+ (NSArray<NSString*>*)skipDatesForSchedule:(NSDictionary*)schedule; // sorted
// YES if the schedule has a window starting on that date (ignoring skips)
+ (BOOL)schedule:(NSDictionary*)schedule hasWindowOnDateString:(NSString*)dateString;

// length of one window in minutes (handles windows that cross midnight)
+ (NSInteger)windowMinutesForSchedule:(NSDictionary*)schedule;

// for calendars: every window of an enabled schedule that overlaps [from, to), including skipped ones (see SCOccurrenceKey*)
+ (NSArray<NSDictionary*>*)occurrencesForSchedule:(NSDictionary*)schedule overlappingFrom:(NSDate*)from to:(NSDate*)to;

// `schedules` with the window of `scheduleID` that starts on `dateString` moved and/or resized to [newStart, newEnd).
// One-offs ignore `scope`. Returns nil (and sets `error`) if the schedule is gone or the new window isn't
// between 1 minute and 1 day long. Doesn't check the change rules; the caller (and the daemon) do that.
+ (nullable NSArray<NSDictionary*>*)schedules:(NSArray<NSDictionary*>*)schedules
                         byRetimingScheduleID:(NSString*)scheduleID
                                 occurrenceOn:(NSString*)dateString
                                      toStart:(NSDate*)newStart
                                          end:(NSDate*)newEnd
                                        scope:(SCScheduleRetimeScope)scope
                                        error:(NSError* _Nullable * _Nullable)error;

// the parts of `windows` (each @[start, end]) that none of `cover` overlaps
+ (NSArray<NSArray<NSDate*>*>*)windows:(NSArray<NSArray<NSDate*>*>*)windows bySubtracting:(NSArray<NSArray<NSDate*>*>*)cover;

// adds or removes `dateString` from a recurring schedule's skip dates
+ (NSDictionary*)schedule:(NSDictionary*)schedule bySettingSkipped:(BOOL)skipped onDateString:(NSString*)dateString;

// YES if the change can be made without the admin password:
//  - nothing it takes away (a removed/disabled schedule, a shortened or skipped window, removed sites) falls within
//    the next SCScheduleChangeNoticeMinutes, and
//  - every schedule it adds restriction to has windows of at most SCPasswordlessMaxMinutes.
// `reason` says why not, as a phrase like "loosens \"Work\" while it's active".
+ (BOOL)changeIsPasswordlessFromSchedules:(nullable NSArray*)oldSchedules
                              toSchedules:(NSArray*)newSchedules
                                   atDate:(NSDate*)date
                                   reason:(NSString* _Nullable * _Nullable)reason;

// human-readable descriptions
+ (NSString*)daysDescriptionForSchedule:(NSDictionary*)schedule;  // "Weekdays", "Every day", "Mon, Wed, Fri"
+ (NSString*)timeDescriptionForSchedule:(NSDictionary*)schedule;  // "9:00 AM – 5:00 PM (next day)"
+ (NSString*)timeStringForMinute:(NSInteger)minute;
+ (NSString*)displayNameForSchedule:(NSDictionary*)schedule;      // name, or days + time if unnamed
+ (NSString*)skipDescriptionForSchedule:(NSDictionary*)schedule;  // "" or "skips Fri, Nov 14 and Mon, Nov 17"

// parsing helpers for the CLI
+ (nullable NSArray<NSNumber*>*)weekdaysFromString:(NSString*)string;  // "mon-fri", "weekdays", "sat,sun", "daily"
+ (NSInteger)minuteFromTimeString:(NSString*)string;                    // "09:00", "9:30", "21:15", "9pm"; -1 if invalid

@end

NS_ASSUME_NONNULL_END
