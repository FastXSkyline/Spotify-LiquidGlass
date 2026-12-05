#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Shared/Downloader/Downloader.h"
#import <objc/message.h>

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
            if ([parts[i] isEqualToString:kind] && parts[i + 1].length) {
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
    if (!object || depth > 5 || object == NSNull.null) return nil;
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
            NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, key);
            if (result) return result;
        }
        for (id key in dictionary) {
            NSString *result = SGDownloaderFindURIInObject(dictionary[key], kind, visited, depth + 1, [key description]);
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
        NSString *result = SGDownloaderNormalizeURI(view.accessibilityIdentifier, @"uri", kind)
            ?: SGDownloaderNormalizeURI(view.accessibilityLabel, @"uri", kind);
        if (result) return result;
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
        NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, name);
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
            NSString *result = SGDownloaderFindURIInObject(value, kind, visited, depth + 1, name);
            if (result) { free(properties); return result; }
        }
        free(properties);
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
    badge.hidden = !downloaded;
    if (!downloaded) return;

    CGFloat side = 20;
    // Keep the badge just left of Spotify's ⋯ row action, leaving the context-menu target intact.
    CGFloat trailing = row.bounds.size.width - 46;
    badge.frame = CGRectMake(MAX(0, trailing - side), round((row.bounds.size.height - side) / 2), side, side);
    [row bringSubviewToFront:badge];
}

void SGDownloaderRefreshVisiblePlaylistBadges(void) {
    UIApplication *application = UIApplication.sharedApplication;
    for (UIWindow *window in application.windows) {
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
