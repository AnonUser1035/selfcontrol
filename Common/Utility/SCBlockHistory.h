//
//  SCBlockHistory.h
//  SelfControl
//
//  fork: a record of the blocks that actually happened, so the calendar can keep showing them once they're over
//  (one-off schedules are deleted when they end, and a weekly schedule can be edited or removed later).
//
//  The daemon writes it to a root-owned, world-readable plist next to the secured settings; the app only reads it.
//  It's kept out of SCSettings because it only grows, and settings changes are broadcast in full to every process.
//
//  Times are absolute dates, so unlike schedules (wall-clock times in the current time zone) they don't shift when
//  the Mac's time zone changes.
//
//  This file depends only on Foundation so it can be shared by the app and the daemon.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// top-level keys
extern NSString* const SCHistoryKeySince;     // NSDate: when recording started. Earlier than this there's no history.
extern NSString* const SCHistoryKeyLastCheck; // NSDate: windows active since then have been recorded
extern NSString* const SCHistoryKeyWindows;   // NSArray of window entries, oldest first
extern NSString* const SCHistoryKeyBlocks;    // NSArray of block entries, oldest first

// entry keys
extern NSString* const SCHistoryKeyStart;      // NSDate
extern NSString* const SCHistoryKeyEnd;        // NSDate
// window entries: a scheduled window that came around (whether or not the Mac was awake for it)
extern NSString* const SCHistoryKeyScheduleID; // NSString
extern NSString* const SCHistoryKeyName;       // NSString, the schedule's name, if it had one
extern NSString* const SCHistoryKeySiteCount;  // NSNumber
extern NSString* const SCHistoryKeyWeekly;     // NSNumber (BOOL), NO for one-offs
// block entries: when sites were actually blocked, however the block was started or extended
extern NSString* const SCHistoryKeyOpen;       // NSNumber (BOOL), YES while the block is still running (End is its current end)

@interface SCBlockHistory : NSObject

@property (class, nonatomic, readonly) NSString* filePath;

// The history on disk, or nil if there's none yet (e.g. the daemon is an older version). Cached until the file changes.
+ (nullable NSDictionary*)readHistory;
+ (BOOL)writeHistory:(NSDictionary*)history error:(NSError* _Nullable * _Nullable)error;

+ (nullable NSDate*)sinceDateInHistory:(nullable NSDictionary*)history;
// entries overlapping [from, to), oldest first
+ (NSArray<NSDictionary*>*)windowsInHistory:(nullable NSDictionary*)history overlappingFrom:(NSDate*)from to:(NSDate*)to;
+ (NSArray<NSDictionary*>*)blocksInHistory:(nullable NSDictionary*)history overlappingFrom:(NSDate*)from to:(NSDate*)to;

// The history updated for the state at `now`:
//  - every window of `schedules` that has started since the last check is added (once; recurring windows that were
//    skipped aren't), including ones that came and went while the daemon wasn't running
//  - the running block (if any) is opened or extended, and a block that's no longer running is closed
//  - entries older than about a year are dropped
// `changed` is set if anything other than the last-check date changed, i.e. if it's worth writing out.
+ (NSDictionary*)history:(nullable NSDictionary*)history
    byRecordingSchedules:(nullable NSArray*)schedules
            blockRunning:(BOOL)blockRunning
                blockEnd:(nullable NSDate*)blockEnd
                  atDate:(NSDate*)now
                 changed:(nullable BOOL*)changed;

@end

NS_ASSUME_NONNULL_END
