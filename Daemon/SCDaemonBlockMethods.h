//
//  SCDaemonBlockMethods.h
//  org.eyebeam.selfcontrold
//
//  Created by Charlie Stigler on 7/4/20.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Top-level logic for different methods run by the SelfControl daemon
// these logics can be run by XPC methods, or elsewhere
@interface SCDaemonBlockMethods : NSObject

@property (class, readonly) NSLock* daemonMethodLock;

// Starts a block
+ (void)startBlockWithControllingUID:(uid_t)controllingUID blocklist:(NSArray<NSString*>*)blocklist isAllowlist:(BOOL)isAllowlist endDate:(NSDate*)endDate blockSettings:(NSDictionary*)blockSettings authorization:(NSData *)authData reply:(void(^)(NSError* error))reply;

// Checks whether the block is expired or compromised, and takes action to fix
+ (void)checkupBlock;

// updates the blocklist for the currently running block
// (i.e. adds new sites to the list)
+ (void)updateBlocklist:(NSArray<NSString*>*)newBlocklist authorization:(NSData *)authData reply:(void(^)(NSError* error))reply;

// updates the block end date for the currently running block
// (i.e. extends the block)
+ (void)updateBlockEndDate:(NSDate*)newEndDate authorization:(NSData *)authData reply:(void(^)(NSError* error))reply;

+ (void)checkBlockIntegrity;

// fork: recurring scheduled blocks
// requirePasswordlessChange: the caller was only authorized for a passwordless (stricter-only) change,
// so re-check that under the lock in case the schedules changed in between
+ (void)updateSchedules:(NSArray<NSDictionary*>*)schedules requirePasswordlessChange:(BOOL)requirePasswordless reply:(void(^)(NSError* error))reply;
// starts or extends a block if any schedule's window is active right now. Called on a timer by SCDaemon.
+ (void)checkSchedules;

// fork: brings the block history (SCBlockHistory) up to date with the schedules and the running block,
// writing it out if anything changed. Safe to call from any thread, with or without daemonMethodLock.
+ (void)recordHistory;

@end

NS_ASSUME_NONNULL_END
