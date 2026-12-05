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
- (void)queuePlaylistWithURI:(NSString *)uri title:(NSString *)title;
- (BOOL)isTrackDownloadedURI:(NSString *)uri;
- (NSURL * _Nullable)localFileURLForTrackURI:(NSString *)uri;
@end

// Playlist header and row helpers. They discover Spotify URIs from the live playlist view model/cell.
FOUNDATION_EXPORT BOOL SGDownloaderQueuePlaylistFromView(UIView *source);
FOUNDATION_EXPORT NSString * _Nullable SGDownloaderTrackURIForView(UIView *view);
FOUNDATION_EXPORT void SGDownloaderApplyDownloadedTrackBadge(UIView *row, UIView *cell);
FOUNDATION_EXPORT void SGDownloaderRefreshVisiblePlaylistBadges(void);
FOUNDATION_EXPORT void SGDownloaderAttachOfflinePlaybackToCell(UIView *cell);

NS_ASSUME_NONNULL_END
