#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/* Called on the main queue. Each invocation owns its pipes and its decoder.
 * Events and completion arrive in order on main, completion exactly once. */
void MPLaunchJSONTask(NSTask *task, NSDictionary * _Nullable snapshot,
                      void (^ _Nullable event)(NSDictionary *message),
                      void (^finish)(NSDictionary * _Nullable result, NSString * _Nullable problem));

/* Cancels a running JSON task: wakes and closes parent read handles so orphaned
 * grandchildren cannot hang draining, then sends SIGTERM to the child's process
 * group, or to the child alone if it does not lead one. A child still running
 * 2.5 s later gets SIGKILL. NSTask stays the only one that reaps it. */
void MPCancelJSONTask(NSTask * _Nullable task);

/* Resolves an executable python3 without triggering Apple's interactive CLT popup. */
NSString * _Nullable MPResolvePythonPath(void);

NS_ASSUME_NONNULL_END
