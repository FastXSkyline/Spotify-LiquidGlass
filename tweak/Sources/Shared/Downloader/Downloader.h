#import <UIKit/UIKit.h>
#include <stdint.h>

@interface SGDownloaderPageFactory : NSObject
+ (UIViewController *)makePage;
@end

@interface SGDownloaderBridge : NSObject
+ (instancetype)shared;
- (void)queueTrackWithURI:(NSString *)uri title:(NSString *)title artist:(NSString *)artist album:(NSString *)album durationMs:(int64_t)durationMs;
@end
