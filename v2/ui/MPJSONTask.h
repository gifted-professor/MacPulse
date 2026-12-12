#import <Foundation/Foundation.h>

/* Called on the main queue. Each invocation owns its pipes and its decoder.
 * Events and completion arrive in order on main, completion exactly once. */
void MPLaunchJSONTask(NSTask *task, NSDictionary *snapshot,
                      void (^event)(NSDictionary *message),
                      void (^finish)(NSDictionary *result, NSString *problem));
