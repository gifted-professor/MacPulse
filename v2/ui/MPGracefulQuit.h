#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, MPQuitResult) {
    MPQuitReady = 0,   /* every process of every bundle is gone and the item has no holder */
    MPQuitTimedOut,    /* still running or still held when the time was up */
    MPQuitRefused,     /* not an ordinary application, nothing was sent */
    MPQuitCancelled,
};

/* What the flow needs from the system. Tests substitute their own. */
@interface MPQuitHost : NSObject
/* An application the user opened, with a normal user interface. False for system components,
 * MacPulse, protected remote access and studio services and anything owned by another user. */
- (BOOL)canQuitBundle:(NSString *)bundle;
/* The ordinary quit request, as sent by Command-Q. The application may ask to save, or decline. */
- (BOOL)requestQuit:(NSString *)bundle;
/* Processes whose executable lies inside the bundle, helpers included. */
- (NSSet<NSNumber *> *)processesInBundle:(NSString *)bundle;
/* Single-pass lookup across multiple bundles. */
- (NSSet<NSNumber *> *)processesInBundles:(NSArray<NSString *> *)bundles;
/* Still the process it was when first seen. */
- (BOOL)isAlive:(NSNumber *)pid;
@end

/* Asks applications to quit and waits without blocking the main thread. There is no second,
 * stronger step: when the time is up the operation is abandoned. Main thread only. */
@interface MPGracefulQuit : NSObject
@property (nonatomic) NSTimeInterval interval;   /* 0.4 s, kept within 0.25 to 0.5 s */
@property (nonatomic) NSTimeInterval limit;      /* 10 s, never more */
@property (nonatomic, readonly) BOOL running;

- (instancetype)initWithHost:(nullable MPQuitHost *)host;
- (BOOL)canQuit:(NSArray<NSString *> *)bundles;

/* verify reports whether the item is free. It runs only once all processes are gone and may
 * be repeated. done is called exactly once, on the main queue. */
- (void)quit:(NSArray<NSString *> *)bundles
      verify:(void (^)(void (^reply)(BOOL idle)))verify
    progress:(nullable void (^)(NSTimeInterval left))progress
        done:(void (^)(MPQuitResult result))done;
- (void)cancel;
@end

NS_ASSUME_NONNULL_END
