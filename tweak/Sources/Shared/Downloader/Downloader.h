#import <UIKit/UIKit.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SGDownloaderTrackProgressHandler)(NSString * _Nullable message, BOOL success, BOOL finished);

@interface SGDownloaderPageFactory : NSObject
+ (UIViewController *)makePage;
+ (UIViewController *)makeLibraryPage;
@end

FOUNDATION_EXPORT BOOL SGDownloaderIsDownloadsTabURI(NSString * _Nullable uri);
FOUNDATION_EXPORT UIViewController *SGDownloaderMakeTabPage(void);
FOUNDATION_EXPORT void SGDownloaderOpenDownloadsTabFromView(UIView *source);

@interface SGDownloaderBridge : NSObject
+ (instancetype)shared;
- (void)queueTrackWithURI:(NSString *)uri title:(NSString *)title artist:(NSString *)artist album:(NSString *)album durationMs:(int64_t)durationMs progress:(SGDownloaderTrackProgressHandler)progress;
@end

NS_ASSUME_NONNULL_END
