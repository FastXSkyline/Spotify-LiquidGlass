#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Shared/Downloader/Downloader.h"
#import <objc/message.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import "Shared/Player/PlayerState.h"

static NSArray<UIWindow *> *SGDownloaderAllWindows(void) {
    UIApplication *application = UIApplication.sharedApplication;
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in application.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    return windows;
}

// Spotify's playlist header keeps its model behind headerController.defaultHeaderViewModel.
// Model property names have moved between Spotify builds, so this reads only a small allow-list of
// URL/identity accessors and recursively checks their object values.
static NSString *SGDownloaderNormalizeURI(NSString *value, NSString *hint, NSString *kind) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *candidate = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!candidate.length) return nil;

    NSString *scheme = [NSString stringWithFormat:@"spotify:%@:", kind];
    if ([candidate hasPrefix:scheme]) return candidate;
    if ([kind isEqualToString:@"playlist"] && [candidate hasPrefix:@"spotify:user:"]) {
        NSArray *parts = [candidate componentsSeparatedByString:@":"];
        if (parts.count == 5 && [parts[3] isEqualToString:@"playlist"]) return [NSString stringWithFormat:@"spotify:playlist:%@", parts[4]];
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:candidate];
    NSString *host = components.host.lowercaseString;
    if ([host isEqualToString:@"open.spotify.com"] || [host isEqualToString:@"play.spotify.com"]) {
        NSArray *parts = [components.path componentsSeparatedByString:@"/"];
        for (NSUInteger i = 0; i + 1 < parts.count; i++) {
            if ([parts[i] isEqualToString:kind] && [(NSString *)parts[i + 1] length] > 0) {
                return [NSString stringWithFormat:@"spotify:%@:%@", kind, parts[i + 1]];
            }
        }
    }
    if (candidate.length == 22 && [hint.lowercaseString containsString:kind]) {
        NSCharacterSet *valid = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"];
        if ([candidate rangeOfCharacterFromSet:valid.invertedSet].location == NSNotFound) {
            return [NSString stringWithFormat:@"spotify:%@:%@", kind, candidate];
        }
    }
    return nil;
}

static id SGDownloaderObjectGetter(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSString *SGDownloaderFindURIInObject(id object, NSString *kind, NSMutableSet<NSValue *> *visited, NSUInteger depth, NSString *hint) {
    if (!object || depth > 9 || object == NSNull.null) return nil;
    if ([object isKindOfClass:NSString.class]) return SGDownloaderNormalizeURI(object, hint ?: @"", kind);
    if ([object isKindOfClass:NSURL.class]) return SGDownloaderNormalizeURI([object absoluteString], hint ?: @"url", kind);

    NSValue *identity = [NSValue valueWithNonretainedObject:object];
    if ([visited containsObject:identity]) return nil;
    [visited addObject:identity];

    if ([object isKindOfClass:NSDictionary.class]) {
        NSDictionary *dictionary = object;
        NSArray *preferred = @[@"uri", @"spotify_uri", @"spotifyUri", @"track_uri", @"playlist_uri", @"url", @"external_urls", @"track", @"playlist", @"entity", @"item", @"data", @"id"];
        for (NSString *key in preferred) {
            id value = dictionary[key];
            if (!value) continue;
            NSString *nestedHint = hint.length ? [NSString stringWithFormat:@"%@.%@", hint, key] : key;
            NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, nestedHint);
            if (result) return result;
        }
        for (id key in dictionary) {
            NSString *nestedHint = hint.length ? [NSString stringWithFormat:@"%@.%@", hint, [key description]] : [key description];
            NSString *result = SGDownloaderFindURIInObject(dictionary[key], kind, visited, depth + 1, nestedHint);
            if (result) return result;
        }
        return nil;
    }
    if ([object isKindOfClass:NSArray.class]) {
        NSUInteger checked = 0;
        for (id value in (NSArray *)object) {
            if (checked++ >= 250) break;
            NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, hint);
            if (result) return result;
        }
        return nil;
    }

    if ([object isKindOfClass:UIView.class]) {
        UIView *view = object;
        NSString *viewHint = hint.length ? hint : @"uri";
        NSString *identifier = view.accessibilityIdentifier ?: @"";
        NSString *result = SGDownloaderNormalizeURI(identifier, viewHint, kind)
            ?: SGDownloaderNormalizeURI(view.accessibilityLabel, viewHint, kind);

        // Spotify's row context-menu button sometimes carries its item identity as the identifier suffix.
        // Treat that suffix as a track ID only when it matches the exact downloaded-track index below.
        NSString *contextPrefix = @"Components.UI.ContextMenuButton-";
        if (!result && [kind isEqualToString:@"track"] && [identifier hasPrefix:contextPrefix]) {
            NSString *suffix = [identifier substringFromIndex:contextPrefix.length];
            NSString *nestedHint = [NSString stringWithFormat:@"%@.contextMenuButton", viewHint];
            result = SGDownloaderNormalizeURI(suffix, nestedHint, kind);
        }
        if (result) return result;

        // Spotify can keep a track identity on a nested row/content view, not the collection cell.
        NSUInteger checked = 0;
        for (UIView *child in view.subviews) {
            if (checked++ >= 250) break;
            result = SGDownloaderFindURIInObject(child, kind, visited, depth + 1, hint);
            if (result) return result;
        }
    }

    NSArray<NSString *> *accessors = @[
        @"playlistURI", @"playlistUri", @"trackURI", @"trackUri", @"spotifyURI", @"spotifyUri",
        @"canonicalURI", @"canonicalUri", @"contextURI", @"contextUri", @"entityURI", @"entityUri",
        @"externalURL", @"externalUrl", @"shareURL", @"shareUrl", @"uri", @"url", @"playlistId",
        @"playlistID", @"trackId", @"trackID", @"identifier", @"id", @"track", @"playlist",
        @"item", @"entity", @"content", @"model", @"viewModel", @"data"
    ];
    for (NSString *name in accessors) {
        id value = SGDownloaderObjectGetter(object, name);
        if (!value || value == object) continue;
        NSString *nestedHint = hint.length ? [NSString stringWithFormat:@"%@.%@", hint, name] : name;
        NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, nestedHint);
        if (result) return result;
    }

    // Swift model wrappers often expose their payload through an @property rather than one of
    // the common selectors above. Only inspect URI/track/playlist-related object properties.
    Class cls = object_getClass(object);
    for (NSUInteger level = 0; cls && level < 4; level++, cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        objc_property_t *properties = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *rawName = property_getName(properties[i]);
            const char *attributes = property_getAttributes(properties[i]);
            if (!rawName || !attributes || attributes[0] != 'T' || attributes[1] != '@') continue;
            NSString *name = [NSString stringWithUTF8String:rawName];
            NSString *lower = name.lowercaseString;
            if (![lower containsString:@"uri"] && ![lower containsString:@"url"]
                && ![lower containsString:@"track"] && ![lower containsString:@"playlist"]
                && ![lower containsString:@"entity"] && ![lower containsString:@"item"]
                && ![lower containsString:@"model"] && ![lower containsString:@"data"]
                && ![lower isEqualToString:@"id"]) continue;
            id value = SGDownloaderObjectGetter(object, name);
            if (!value || value == object) continue;
            NSString *nestedHint = hint.length ? [NSString stringWithFormat:@"%@.%@", hint, name] : name;
            NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, nestedHint);
            if (result) { free(properties); return result; }
        }
        free(properties);

        // Spotify's Swift playlist cells sometimes keep their row model in stored ivars
        // without exposing an Objective-C property. Inspect only identity-bearing object ivars.
        unsigned int ivarCount = 0;
        Ivar *ivars = class_copyIvarList(cls, &ivarCount);
        for (unsigned int i = 0; i < ivarCount; i++) {
            const char *rawName = ivar_getName(ivars[i]);
            const char *rawType = ivar_getTypeEncoding(ivars[i]);
            if (!rawName || !rawType || rawType[0] != '@') continue;
            NSString *name = [NSString stringWithUTF8String:rawName];
            NSString *lower = name.lowercaseString;
            if (![lower containsString:@"uri"] && ![lower containsString:@"url"]
                && ![lower containsString:@"track"] && ![lower containsString:@"playlist"]
                && ![lower containsString:@"entity"] && ![lower containsString:@"item"]
                && ![lower containsString:@"model"] && ![lower containsString:@"data"]
                && ![lower containsString:@"content"] && ![lower isEqualToString:@"id"]) continue;
            id value = object_getIvar(object, ivars[i]);
            if (!value || value == object) continue;
            NSString *nestedHint = hint.length ? [NSString stringWithFormat:@"%@.%@", hint, name] : name;
            NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, nestedHint);
            if (result) { free(ivars); return result; }
        }
        free(ivars);
    }
    return nil;
}

static id SGDownloaderPlaylistModelFromView(UIView *source) {
    for (UIResponder *responder = source; responder; responder = responder.nextResponder) {
        if (![responder isKindOfClass:UIViewController.class]) continue;
        UIViewController *controller = (UIViewController *)responder;
        NSString *className = NSStringFromClass(controller.class);
        if (![className containsString:@"FreeTierPlaylist"] && ![className containsString:@"FTPViewController"]) continue;
        id headerController = SGDownloaderObjectGetter(controller, @"headerController");
        id model = SGDownloaderObjectGetter(headerController, @"defaultHeaderViewModel");
        if (model) return model;
    }
    return nil;
}

static void SGDownloaderInstallBadgeObserver(void);

BOOL SGDownloaderQueuePlaylistFromView(UIView *source) {
    SGDownloaderInstallBadgeObserver();
    if (!source) return NO;
    id model = SGDownloaderPlaylistModelFromView(source);
    NSMutableSet *visited = [NSMutableSet set];
    NSString *uri = SGDownloaderFindURIInObject(model, @"playlist", visited, 0, @"playlist");
    NSString *title = SGDownloaderObjectGetter(model, @"playlistName");
    if (![title isKindOfClass:NSString.class] || ![title length]) title = @"Playlist";
    if (!uri.length) {
        SGLog(@"downloader: could not locate a Spotify playlist URI in %@", model ? NSStringFromClass([model class]) : @"the playlist model");
        return NO;
    }
    [[SGDownloaderBridge shared] queuePlaylistWithURI:uri title:title];
    SGLog(@"downloader: queued playlist %@ (%@)", title, uri);
    return YES;
}

NSString *SGDownloaderTrackURIForView(UIView *view) {
    SGDownloaderInstallBadgeObserver();
    return SGDownloaderFindURIInObject(view, @"track", [NSMutableSet set], 0, @"track");
}

@interface SGDownloaderTabPage : SGPage
@end

@implementation SGDownloaderTabPage {
    UIViewController *_library;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Vitrine Downloads";
    self.tableView.scrollEnabled = NO;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.backgroundColor = UIColor.clearColor;

    _library = [SGDownloaderPageFactory makeLibraryPage];
    [self addChildViewController:_library];
    _library.view.frame = self.view.bounds;
    _library.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_library.view];
    [_library didMoveToParentViewController:self];
}

@end

BOOL SGDownloaderIsDownloadsTabURI(NSString *uri) {
    return [uri.lowercaseString isEqualToString:@"vitrine:downloads"];
}

static char kSGDownloaderLocalPlaybackViewKey;
static char kSGDownloaderLocalPlaybackAgentKey;
static char kSGDownloaderPreserveInteractionKey;
static char kSGDownloaderPreserveAppearanceKey;

// Spotify can disable its playlist cell/list after connectivity is lost. Re-enabling those
// views only during layout is insufficient: the next setter call disables them again.
// Keep only the ancestor chain of a downloaded row interactive, leaving row controls untouched.
@interface UIView (SGDownloaderOfflineInteractionGuard)
- (void)sg_downloader_setUserInteractionEnabled:(BOOL)enabled;
@end

@implementation UIView (SGDownloaderOfflineInteractionGuard)
- (void)sg_downloader_setUserInteractionEnabled:(BOOL)enabled {
    if (!enabled && [objc_getAssociatedObject(self, &kSGDownloaderPreserveInteractionKey) boolValue]) {
        enabled = YES;
    }
    [self sg_downloader_setUserInteractionEnabled:enabled];
}

- (void)sg_downloader_setAlpha:(CGFloat)alpha {
    if (alpha < 0.95 && [objc_getAssociatedObject(self, &kSGDownloaderPreserveAppearanceKey) boolValue]) {
        alpha = 1.0;
    }
    [self sg_downloader_setAlpha:alpha];
}
@end

static void SGDownloaderInstallOfflineInteractionGuard(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method interactionOriginal = class_getInstanceMethod(UIView.class, @selector(setUserInteractionEnabled:));
        Method interactionReplacement = class_getInstanceMethod(UIView.class, @selector(sg_downloader_setUserInteractionEnabled:));
        if (interactionOriginal && interactionReplacement) {
            method_exchangeImplementations(interactionOriginal, interactionReplacement);
        } else {
            NSLog(@"[VitrineDownloader] Could not install offline interaction guard.");
        }

        Method alphaOriginal = class_getInstanceMethod(UIView.class, @selector(setAlpha:));
        Method alphaReplacement = class_getInstanceMethod(UIView.class, @selector(sg_downloader_setAlpha:));
        if (alphaOriginal && alphaReplacement) {
            method_exchangeImplementations(alphaOriginal, alphaReplacement);
        } else {
            NSLog(@"[VitrineDownloader] Could not install offline appearance guard.");
        }
    });
}

static void SGDownloaderPreserveOfflineInteraction(UIView *view) {
    if (!view) return;
    SGDownloaderInstallOfflineInteractionGuard();
    objc_setAssociatedObject(view, &kSGDownloaderPreserveInteractionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!view.userInteractionEnabled) view.userInteractionEnabled = YES;
}

// Spotify may disable a playlist container above the collection/scroll view when it
// enters offline mode. UIKit will not deliver touches to the downloaded row if any
// ancestor in that chain remains non-interactive, so preserve the complete chain.
static void SGDownloaderPreserveOfflineAppearanceTree(UIView *view, NSUInteger depth) {
    if (!view || depth > 12) return;
    SGDownloaderInstallOfflineInteractionGuard();
    objc_setAssociatedObject(view, &kSGDownloaderPreserveAppearanceKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (view.alpha < 0.95) view.alpha = 1.0;
    for (UIView *child in view.subviews) {
        SGDownloaderPreserveOfflineAppearanceTree(child, depth + 1);
    }
}

static void SGDownloaderPreserveOfflineInteractionChain(UIView *view) {
    NSUInteger depth = 0;
    for (UIView *current = view; current && depth < 32; current = current.superview, depth++) {
        SGDownloaderPreserveOfflineInteraction(current);
        // Spotify also fades the playlist content when offline. Preserve opacity on this
        // row's ancestor chain, while recursively protecting the row's own subviews below.
        objc_setAssociatedObject(current, &kSGDownloaderPreserveAppearanceKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (current.alpha < 0.95) current.alpha = 1.0;
        if ([current isKindOfClass:UIWindow.class]) break;
    }
}

static UIView *SGDownloaderFindNowPlayingBar(UIView *root, NSUInteger depth) {
    if (!root || depth > 12) return nil;
    if ([NSStringFromClass(root.class) containsString:@"NowPlaying_BarPageImpl"]) return root;
    for (UIView *child in root.subviews) {
        UIView *found = SGDownloaderFindNowPlayingBar(child, depth + 1);
        if (found) return found;
    }
    return nil;
}

@interface SGDownloaderLocalPlayback : NSObject
+ (instancetype)shared;
- (void)playFile:(NSURL *)file title:(NSString *)title artist:(NSString *)artist album:(NSString *)album;
@end

@implementation SGDownloaderLocalPlayback {
    AVPlayer *_player;
    AVPlayerItem *_item;
    id _periodicObserver;
    id _finishedObserver;
    id _playCommandTarget;
    id _pauseCommandTarget;
    id _toggleCommandTarget;
    UIVisualEffectView *_bar;
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIButton *_playButton;
    __weak UIView *_spotifyBar;
    CGFloat _spotifyBarAlpha;
    NSString *_trackTitle;
    NSString *_trackArtist;
    NSString *_trackAlbum;
    NSURL *_currentFile;
    BOOL _resumeSpotifyOnClose;
}

+ (instancetype)shared {
    static SGDownloaderLocalPlayback *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [SGDownloaderLocalPlayback new]; });
    return instance;
}

- (void)playFile:(NSURL *)file title:(NSString *)title artist:(NSString *)artist album:(NSString *)album {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self playFile:file title:title artist:artist album:album]; });
        return;
    }
    if (!file || ![[NSFileManager defaultManager] fileExistsAtPath:file.path]) return;

    // Spotify's core only accepts Spotify track/context items. Pause it, then play the Vitrine-owned
    // local audio through AVPlayer while the user continues browsing the same playlist screen.
    id spotifyPlayer = SGPlayer();
    if (!_player) _resumeSpotifyOnClose = SGPlayerState().isPlaying;
    if ([spotifyPlayer respondsToSelector:@selector(pause:)]) [(id<SPTPlayer>)spotifyPlayer pause:nil];

    [self stopCurrentItemKeepingBar:YES];
    _trackTitle = title.length ? title : [[file URLByDeletingPathExtension] lastPathComponent];
    _trackArtist = artist ?: @"";
    _trackAlbum = album ?: @"";
    _currentFile = file;

    NSError *sessionError = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:AVAudioSessionCategoryOptionAllowAirPlay error:&sessionError];
    if (sessionError) NSLog(@"[VitrineDownloader] Audio session: %@", sessionError.localizedDescription);
    [session setActive:YES error:nil];

    _item = [AVPlayerItem playerItemWithURL:file];
    [_item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NULL];
    _player = [AVPlayer playerWithPlayerItem:_item];
    _player.automaticallyWaitsToMinimizeStalling = YES;

    [self installBar];
    _titleLabel.text = _trackTitle;
    _subtitleLabel.text = _trackArtist.length ? [NSString stringWithFormat:@"Vitrine Offline · %@", _trackArtist] : @"Vitrine Offline";
    [_playButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
    [self updateNowPlayingInfo:0 duration:0 rate:1];

    __weak typeof(self) weakSelf = self;
    _finishedObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:_item
        queue:NSOperationQueue.mainQueue
        usingBlock:^(__unused NSNotification *note) {
            SGDownloaderLocalPlayback *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf->_player pause];
            [strongSelf->_playButton setImage:[UIImage systemImageNamed:@"arrow.counterclockwise"] forState:UIControlStateNormal];
            strongSelf->_subtitleLabel.text = @"Finished · Vitrine Offline";
            [strongSelf updatePlaybackState:0];
        }];

    _periodicObserver = [_player addPeriodicTimeObserverForInterval:CMTimeMake(1, 1)
                                                               queue:dispatch_get_main_queue()
                                                          usingBlock:^(CMTime time) {
        SGDownloaderLocalPlayback *strongSelf = weakSelf;
        if (!strongSelf) return;
        double elapsed = CMTimeGetSeconds(time);
        double duration = CMTimeGetSeconds(strongSelf->_item.duration);
        [strongSelf updateNowPlayingInfo:elapsed duration:isfinite(duration) ? duration : 0 rate:strongSelf->_player.rate];
    }];

    [_player play];
    [self installRemoteCommands];
    [self updatePlaybackState:1];
    NSLog(@"[VitrineDownloader] Playing offline file: %@", file.lastPathComponent);
}

- (void)installBar {
    NSArray<UIWindow *> *windows = SGDownloaderAllWindows();
    UIWindow *window = nil;
    for (UIWindow *candidate in windows) {
        if (candidate.isKeyWindow) { window = candidate; break; }
    }
    if (!window) window = windows.firstObject;
    if (!window) return;

    UIView *sourceBar = SGDownloaderFindNowPlayingBar(window, 0);
    if (sourceBar) {
        if (_spotifyBar != sourceBar) {
            if (_spotifyBar) _spotifyBar.alpha = _spotifyBarAlpha;
            _spotifyBar = sourceBar;
            _spotifyBarAlpha = sourceBar.alpha;
        }
        sourceBar.alpha = 0;
    }

    if (!_bar) {
        _bar = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
        _bar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        _bar.clipsToBounds = YES;
        _bar.layer.cornerRadius = 20;
        _bar.layer.cornerCurve = kCACornerCurveContinuous;
        _bar.layer.borderWidth = 1;
        _bar.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.13].CGColor;

        UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform"]];
        icon.tintColor = UIColor.systemGreenColor;
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.translatesAutoresizingMaskIntoConstraints = NO;

        UIStackView *labels = [UIStackView new];
        labels.axis = UILayoutConstraintAxisVertical;
        labels.spacing = 2;
        labels.translatesAutoresizingMaskIntoConstraints = NO;

        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.whiteColor;
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        _subtitleLabel = [UILabel new];
        _subtitleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _subtitleLabel.textColor = [UIColor colorWithWhite:1 alpha:0.6];
        _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;

        [labels addArrangedSubview:_titleLabel];
        [labels addArrangedSubview:_subtitleLabel];

        _playButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_playButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
        _playButton.tintColor = UIColor.whiteColor;
        _playButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_playButton addTarget:self action:@selector(togglePlayback) forControlEvents:UIControlEventTouchUpInside];

        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
        close.tintColor = [UIColor colorWithWhite:1 alpha:0.65];
        close.translatesAutoresizingMaskIntoConstraints = NO;
        [close addTarget:self action:@selector(closePlayback) forControlEvents:UIControlEventTouchUpInside];

        [_bar.contentView addSubview:icon];
        [_bar.contentView addSubview:labels];
        [_bar.contentView addSubview:_playButton];
        [_bar.contentView addSubview:close];
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:_bar.contentView.leadingAnchor constant:15],
            [icon.centerYAnchor constraintEqualToAnchor:_bar.contentView.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:25],
            [icon.heightAnchor constraintEqualToConstant:25],
            [labels.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:12],
            [labels.centerYAnchor constraintEqualToAnchor:_bar.contentView.centerYAnchor],
            [labels.trailingAnchor constraintLessThanOrEqualToAnchor:_playButton.leadingAnchor constant:-8],
            [_playButton.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-8],
            [_playButton.centerYAnchor constraintEqualToAnchor:_bar.contentView.centerYAnchor],
            [_playButton.widthAnchor constraintEqualToConstant:42],
            [_playButton.heightAnchor constraintEqualToConstant:42],
            [close.trailingAnchor constraintEqualToAnchor:_bar.contentView.trailingAnchor constant:-12],
            [close.centerYAnchor constraintEqualToAnchor:_bar.contentView.centerYAnchor],
            [close.widthAnchor constraintEqualToConstant:30],
            [close.heightAnchor constraintEqualToConstant:36]
        ]];
    }

    CGRect frame;
    if (sourceBar) {
        frame = [sourceBar.superview convertRect:sourceBar.frame toView:window];
        frame.size.height = MAX(58, frame.size.height);
    } else {
        CGFloat bottom = window.safeAreaInsets.bottom;
        frame = CGRectMake(12, window.bounds.size.height - bottom - 72, window.bounds.size.width - 24, 58);
    }
    _bar.frame = CGRectIntegral(frame);
    if (_bar.superview != window) [window addSubview:_bar];
    [window bringSubviewToFront:_bar];
}

- (void)installRemoteCommands {
    MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
    [self removeRemoteCommands];
    __weak typeof(self) weakSelf = self;
    center.playCommand.enabled = YES;
    center.pauseCommand.enabled = YES;
    center.togglePlayPauseCommand.enabled = YES;
    _playCommandTarget = [center.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        SGDownloaderLocalPlayback *strongSelf = weakSelf;
        if (!strongSelf) return MPRemoteCommandHandlerStatusCommandFailed;
        [strongSelf->_player play];
        [strongSelf updatePlaybackState:1];
        [strongSelf->_playButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    _pauseCommandTarget = [center.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        SGDownloaderLocalPlayback *strongSelf = weakSelf;
        if (!strongSelf) return MPRemoteCommandHandlerStatusCommandFailed;
        [strongSelf->_player pause];
        [strongSelf updatePlaybackState:0];
        [strongSelf->_playButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    _toggleCommandTarget = [center.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(__unused MPRemoteCommandEvent *event) {
        [weakSelf togglePlayback];
        return MPRemoteCommandHandlerStatusSuccess;
    }];
}

- (void)removeRemoteCommands {
    MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
    if (_playCommandTarget) [center.playCommand removeTarget:_playCommandTarget];
    if (_pauseCommandTarget) [center.pauseCommand removeTarget:_pauseCommandTarget];
    if (_toggleCommandTarget) [center.togglePlayPauseCommand removeTarget:_toggleCommandTarget];
    _playCommandTarget = nil;
    _pauseCommandTarget = nil;
    _toggleCommandTarget = nil;
}

- (void)updateNowPlayingInfo:(double)elapsed duration:(double)duration rate:(float)rate {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = _trackTitle ?: @"Downloaded track";
    if (_trackArtist.length) info[MPMediaItemPropertyArtist] = _trackArtist;
    if (_trackAlbum.length) info[MPMediaItemPropertyAlbumTitle] = _trackAlbum;
    if (duration > 0) info[MPMediaItemPropertyPlaybackDuration] = @(duration);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(MAX(0, elapsed));
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(rate);
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = info;
}

- (void)updatePlaybackState:(double)rate {
    MPNowPlayingInfoCenter.defaultCenter.playbackState = rate > 0 ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
}

- (void)togglePlayback {
    if (!_player) return;
    if (_player.rate > 0) {
        [_player pause];
        [_playButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
        [self updatePlaybackState:0];
    } else {
        double duration = CMTimeGetSeconds(_item.duration);
        double elapsed = CMTimeGetSeconds(_player.currentTime);
        if (duration > 0 && elapsed >= duration - 0.25) [_player seekToTime:kCMTimeZero];
        [_player play];
        [_playButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
        [self updatePlaybackState:1];
    }
}

- (void)closePlayback {
    [self stopCurrentItemKeepingBar:NO];
    if (_spotifyBar) _spotifyBar.alpha = _spotifyBarAlpha;
    _spotifyBar = nil;
    _bar = nil;
    id spotifyPlayer = SGPlayer();
    if (_resumeSpotifyOnClose && [spotifyPlayer respondsToSelector:@selector(resume:)]) {
        [(id<SPTPlayer>)spotifyPlayer resume:nil];
    }
    _resumeSpotifyOnClose = NO;
}

- (void)stopCurrentItemKeepingBar:(BOOL)keepBar {
    if (_player) [_player pause];
    if (_periodicObserver && _player) [_player removeTimeObserver:_periodicObserver];
    _periodicObserver = nil;
    if (_finishedObserver) [NSNotificationCenter.defaultCenter removeObserver:_finishedObserver];
    _finishedObserver = nil;
    if (_item) {
        @try { [_item removeObserver:self forKeyPath:@"status"]; } @catch (__unused NSException *exception) {}
    }
    _item = nil;
    _player = nil;
    [self removeRemoteCommands];
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil;
    [self updatePlaybackState:0];
    if (!keepBar) [_bar removeFromSuperview];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if ([keyPath isEqualToString:@"status"] && object == _item) {
        if (_item.status == AVPlayerItemStatusFailed) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSString *message = self->_item.error.localizedDescription ?: @"This audio format could not be played on this iOS version.";
                self->_subtitleLabel.text = message;
                [self->_playButton setImage:[UIImage systemImageNamed:@"exclamationmark.triangle.fill"] forState:UIControlStateNormal];
                [self updatePlaybackState:0];
            });
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

@end

@interface SGDownloaderOfflineTapAgent : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIView *cell;
@end

@implementation SGDownloaderOfflineTapAgent
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    UIView *cell = self.cell;
    NSString *uri = SGDownloaderTrackURIForView(cell);
    if (!uri.length || ![[SGDownloaderBridge shared] isTrackDownloadedURI:uri]) return NO;
    SGDownloaderPreserveOfflineInteraction(cell);
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // Spotify implements some playlist rows as UIControls. Rejecting every UIControl
    // also rejects the track row itself, preventing the offline player from receiving
    // taps. Exclude only the explicit context-menu affordance so downloaded rows remain
    // locally playable while preserving the three-dot action.
    for (UIView *view = touch.view; view && view != self.cell; view = view.superview) {
        NSString *className = NSStringFromClass(view.class);
        NSString *identifier = view.accessibilityIdentifier ?: @"";
        if ([className containsString:@"ContextMenuButton"]
            || [identifier containsString:@"ContextMenuButton"]) return NO;
    }
    return YES;
}

- (void)tap:(UITapGestureRecognizer *)gesture {
    UIView *cell = self.cell;
    if (!cell) return;
    NSString *uri = SGDownloaderTrackURIForView(cell);
    NSURL *file = uri.length ? [[SGDownloaderBridge shared] localFileURLForTrackURI:uri] : nil;
    if (!file) return;

    __block NSMutableArray<NSString *> *labels = [NSMutableArray array];
    SGForEachView(cell, ^(UIView *view) {
        if (![view isKindOfClass:UILabel.class]) return;
        NSString *text = ((UILabel *)view).text;
        if (text.length) [labels addObject:text];
    });
    NSString *title = labels.firstObject ?: [[file URLByDeletingPathExtension] lastPathComponent];
    NSString *artist = labels.count > 1 ? labels[1] : @"";
    NSString *album = @"";
    [[SGDownloaderLocalPlayback shared] playFile:file title:title artist:artist album:album];
}
@end

static UIView *SGDownloaderFindLocalTrackRow(UIView *root, NSString *token, NSUInteger depth) {
    if (!root || depth > 8) return nil;
    NSString *identifier = root.accessibilityIdentifier ?: @"";
    NSString *className = NSStringFromClass(root.class);
    if ([identifier containsString:token] || [className containsString:token]) return root;
    for (UIView *child in root.subviews) {
        UIView *found = SGDownloaderFindLocalTrackRow(child, token, depth + 1);
        if (found) return found;
    }
    return nil;
}

void SGDownloaderAttachOfflinePlaybackToCell(UIView *cell) {
    if (!cell) return;
    NSString *uri = SGDownloaderTrackURIForView(cell);
    if (!uri.length || ![[SGDownloaderBridge shared] isTrackDownloadedURI:uri]) return;

    UIView *row = SGDownloaderFindLocalTrackRow(cell, @"Encore.ListRow", 0)
        ?: SGDownloaderFindLocalTrackRow(cell, @"Track.Row", 0);

    // Keep only this downloaded row eligible for local playback. Preserve its
    // view chain all the way to the app window: Spotify can disable a page/list
    // wrapper above the scroll view, which prevents the row recognizer from seeing
    // a touch even when the cell itself has been re-enabled.
    SGDownloaderPreserveOfflineInteraction(row);
    SGDownloaderPreserveOfflineInteractionChain(cell);
    SGDownloaderPreserveOfflineAppearanceTree(cell, 0);

    static char kOfflineAgentKey;
    SGDownloaderOfflineTapAgent *agent = objc_getAssociatedObject(cell, &kOfflineAgentKey);
    if (agent) return;
    agent = [SGDownloaderOfflineTapAgent new];
    agent.cell = cell;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:agent action:@selector(tap:)];
    tap.cancelsTouchesInView = YES;
    tap.delaysTouchesBegan = NO;
    tap.delegate = agent;
    objc_setAssociatedObject(tap, &kSGDownloaderLocalPlaybackAgentKey, agent, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &kOfflineAgentKey, agent, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &kSGDownloaderLocalPlaybackViewKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [cell addGestureRecognizer:tap];
}

static char kSGDownloaderDownloadedBadgeKey;

void SGDownloaderApplyDownloadedTrackBadge(UIView *row, UIView *cell) {
    if (!row || !cell) return;
    UIImageView *badge = objc_getAssociatedObject(row, &kSGDownloaderDownloadedBadgeKey);
    if (!badge) {
        badge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.down.circle.fill"]];
        badge.contentMode = UIViewContentModeScaleAspectFit;
        badge.tintColor = UIColor.systemGreenColor;
        badge.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.86];
        badge.layer.cornerRadius = 10;
        badge.clipsToBounds = YES;
        badge.accessibilityLabel = @"Downloaded with Vitrine · available offline";
        badge.isAccessibilityElement = YES;
        objc_setAssociatedObject(row, &kSGDownloaderDownloadedBadgeKey, badge, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [row addSubview:badge];
    }
    NSString *uri = SGDownloaderTrackURIForView(cell);
    BOOL downloaded = uri.length && [[SGDownloaderBridge shared] isTrackDownloadedURI:uri];
    static NSUInteger unresolvedRows = 0, unindexedRows = 0;
    if (!uri.length && unresolvedRows++ < 6) {
        SGLog(@"downloader badge: could not resolve track identity from cell %@ / row %@",
              NSStringFromClass(cell.class), NSStringFromClass(row.class));
    } else if (uri.length && !downloaded && unindexedRows++ < 4) {
        SGLog(@"downloader badge: track URI resolved but no local Vitrine file matched the index");
    } else if (downloaded) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ SGLog(@"downloader badge: matched a downloaded playlist track; green badge enabled"); });
    }
    badge.hidden = !downloaded;
    if (!downloaded) return;

    CGFloat side = 20;
    // Keep the badge just left of Spotify's ⋯ row action, leaving the context-menu target intact.
    CGFloat trailing = row.bounds.size.width - 46;
    badge.frame = CGRectMake(MAX(0, trailing - side), round((row.bounds.size.height - side) / 2), side, side);
    [row bringSubviewToFront:badge];
}

void SGDownloaderRefreshVisiblePlaylistBadges(void) {
    for (UIWindow *window in SGDownloaderAllWindows()) {
        SGForEachView(window, ^(UIView *view) {
            if ([NSStringFromClass(view.class) containsString:@"ElementCollectionViewCell"]
                || [NSStringFromClass(view.class) containsString:@"SwipeableTableViewCell"]) {
                [view setNeedsLayout];
            }
        });
    }
}

UIViewController *SGDownloaderMakeTabPage(void) {
    return [SGDownloaderTabPage new];
}

static void SGDownloaderInstallBadgeObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:@"com.vitrine.downloader.changed"
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *note) {
            SGDownloaderRefreshVisiblePlaylistBadges();
        }];
    });
}

void SGDownloaderOpenDownloadsTabFromView(UIView *source) {
    UIViewController *owner = nil;
    for (UIResponder *responder = source; responder && !owner; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) owner = (UIViewController *)responder;
    }

    UINavigationController *navigation = nil;
    for (UIViewController *page = owner; page && !navigation; page = page.parentViewController) {
        if ([page isKindOfClass:UINavigationController.class]) navigation = (UINavigationController *)page;
        else navigation = page.navigationController;
    }

    UIViewController *presenter = navigation.topViewController ?: owner;
    if (!presenter) return;
    SGShowPage(presenter, SGDownloaderMakeTabPage());
}