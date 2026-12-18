#import <Foundation/Foundation.h>

BOOL MPScanPackagePath(NSString *path);
BOOL MPScanMatchesVolume(NSDictionary *result, NSString *volume);
BOOL MPScanItemUnchanged(NSDictionary *item);
BOOL MPScanAllowsAction(NSDictionary *item, NSString *action);
BOOL MPAppendTrashEvent(NSString *logPath, NSDictionary *event);
