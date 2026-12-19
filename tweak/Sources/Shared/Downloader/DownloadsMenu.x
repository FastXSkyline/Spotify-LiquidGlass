// Adds a one-tap download action to Spotify's now-playing context menu.
#import <math.h>
#import <objc/runtime.h>
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Downloader/Downloader.h"

static char kSGDownloaderRow;
static char kSGDownloaderContainer;

@interface SGDownloaderPlayerRow : UIControl
@end

@implementation SGDownloaderPlayerRow {
    UIImageView *_icon;
    UILabel *_title;
    UILabel *_detail;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityLabel = @"Download currently playing track";
    _icon = [[UIImageView alloc] initWithImage:[[UIImage systemImageNamed:@"arrow.down.circle.fill"] imageWithTintColor:UIColor.whiteColor]];
    _icon.contentMode = UIViewContentModeScaleAspectFit;
    _title = [UILabel new];
    _title.text = @"Download current song";
    _title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _title.textColor = UIColor.whiteColor;
    _detail = [UILabel new];
    _detail.text = @"Uses YouTube Music · saves to Vitrine Downloads";
    _detail.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    _detail.textColor = [UIColor colorWithWhite:1 alpha:0.72];
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[_title, _detail]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2;
    [self addSubview:_icon];
    [self addSubview:labels];
    _icon.translatesAutoresizingMaskIntoConstraints = NO;
    labels.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.heightAnchor constraintEqualToConstant:60],
        [_icon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:20],
        [_icon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_icon.widthAnchor constraintEqualToConstant:24],
        [_icon.heightAnchor constraintEqualToConstant:24],
        [labels.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:16],
        [labels.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16],
        [labels.centerYAnchor constraintEqualToAnchor:self.centerYAnchor]
    ]];
    [self addTarget:self action:@selector(download) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)updateProgressMessage:(NSString *)message success:(BOOL)success finished:(BOOL)finished {
    if (message.length) _detail.text = message;
    _detail.textColor = finished
        ? (success ? UIColor.systemGreenColor : UIColor.systemRedColor)
        : UIColor.secondaryLabelColor;
    self.userInteractionEnabled = finished;
    self.accessibilityValue = message;
}

- (void)download {
    SPTPlayerState *state = SGPlayerState();
    SPTPlayerTrack *track = state.track;
    NSString *uri = track ? SGURIString(track.URI) : nil;
    if (!uri.length) {
        _detail.text = @"No Spotify track is playing";
        _detail.textColor = UIColor.systemRedColor;
        return;
    }
    NSString *title = track.trackTitle ?: @"Unknown track";
    NSString *album = track.metadata[@"album_name"] ?: track.metadata[@"album"] ?: @"";
    int64_t durationMs = (int64_t)llround(MAX(state.duration, 0) * 1000.0);
    _detail.text = @"Preparing extensions…";
    _detail.textColor = UIColor.secondaryLabelColor;
    self.userInteractionEnabled = NO;

    __weak typeof(self) weakSelf = self;
    [[SGDownloaderBridge shared] queueTrackWithURI:uri
                                             title:title
                                            artist:track.artistName ?: @""
                                             album:album
                                        durationMs:durationMs
                                          progress:^(NSString * _Nullable message, BOOL success, BOOL finished) {
        [weakSelf updateProgressMessage:message success:success finished:finished];
    }];
    SGLog(@"downloader: requested current track %@", title);
}
@end

static UITableView *SGDownloaderFindTable(UIView *root, NSUInteger depth) {
    if (!root || depth > 8) return nil;
    if ([root isKindOfClass:UITableView.class]) return (UITableView *)root;
    for (UIView *child in root.subviews) {
        UITableView *table = SGDownloaderFindTable(child, depth + 1);
        if (table) return table;
    }
    return nil;
}

static void SGDownloaderInstall(UIViewController *menu) {
    if (!menu || !menu.isViewLoaded || !menu.view.window) return;
    BOOL playerMenu = SGPlayerMenuIsPlayers(menu);
    static NSUInteger diagnosedMenus = 0;
    if (diagnosedMenus++ < 8) {
        SGLog(@"downloader menu: context sheet %@ · player menu=%d",
              NSStringFromClass(menu.class), playerMenu);
    }
    if (!playerMenu) return;

    UITableView *table = SGDownloaderFindTable(menu.view, 0);
    if (!table) {
        static NSUInteger missingTables = 0;
        if (missingTables++ < 4) SGLog(@"downloader menu: player context sheet has no UITableView");
        return;
    }
    SGDownloaderPlayerRow *row = objc_getAssociatedObject(menu, &kSGDownloaderRow);
    if (!row) {
        row = [[SGDownloaderPlayerRow alloc] initWithFrame:CGRectZero];
        objc_setAssociatedObject(menu, &kSGDownloaderRow, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIView *header = table.tableHeaderView;
    UIView *container = objc_getAssociatedObject(menu, &kSGDownloaderContainer);
    if (header == container && container) return;

    CGFloat width = CGRectGetWidth(table.bounds);
    CGFloat previousHeight = 0;
    if (header && header != row && header != container) {
        previousHeight = CGRectGetHeight(header.bounds);
        if (previousHeight <= 0) {
            CGSize measured = [header systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)];
            if (isfinite(measured.height) && measured.height > 0) previousHeight = measured.height;
        }
    }
    const CGFloat rowHeight = 64;
    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, previousHeight + rowHeight)];
    wrapper.backgroundColor = UIColor.clearColor;

    // Place the download action before Spotify's original header. Some player-menu versions
    // give their existing header a large measured height; appending our row after it made the
    // action appear below a long blank region.
    row.frame = CGRectMake(0, 0, width, rowHeight);
    [wrapper addSubview:row];

    if (header && header != row && header != container) {
        CGRect frame = header.frame;
        frame.origin = CGPointMake(0, rowHeight);
        frame.size.width = width;
        frame.size.height = previousHeight;
        header.frame = frame;
        [wrapper addSubview:header];
    }
    table.tableHeaderView = wrapper;
    objc_setAssociatedObject(menu, &kSGDownloaderContainer, wrapper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [table invalidateIntrinsicContentSize];
    SGLog(@"downloader menu: installed current-track action into %@ (%.0fpt table)",
          NSStringFromClass(table.class), width);
}

%hook _TtC24ContextMenu_InternalImpl25ContextMenuViewController
- (void)viewDidLayoutSubviews {
    %orig;
    SGDownloaderInstall((UIViewController *)self);
}
%end

%ctor {
    %init;
    Class contextMenu = NSClassFromString(@"_TtC24ContextMenu_InternalImpl25ContextMenuViewController");
    SGLog(@"downloader menu hook: %@",
          contextMenu ? @"ContextMenuViewController class found" : @"ContextMenuViewController class missing");
    SGRequireClasses(@[@"_TtC24ContextMenu_InternalImpl25ContextMenuViewController"]);
}
