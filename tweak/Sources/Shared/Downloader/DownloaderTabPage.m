#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Shared/Downloader/Downloader.h"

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

UIViewController *SGDownloaderMakeTabPage(void) {
    return [SGDownloaderTabPage new];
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
