// DKFeedAutoPlay.xm — 播完自动下一个：接管抖音原生「自动连播」的各层开关判定。
// 41.3.0 实测类名与签名：
//   AWEFeedIPhoneAutoPlayManager  -isAutoPlayOpen / -autoPlayEnable / -autoPlayEnableWithReferString:
//   AWEFeedAutoPlayController     -shouldAutoPlayNextWithSupplementFilter: / -playEnvironmentFilterWithPlaybackProgressCheck:
//   AWEAwemeInnerIPhoneAutoPlayController -blockAutoPlayInPureMode（纯净模式拦截）
//   AWEFeedModuleService          -getFeedIphoneAutoPlayState

#import "DouyinHeaders.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <objc/runtime.h>
#import <objc/message.h>

@class AWEFeedIPhoneAutoPlayManager;
@class AWEFeedIPhoneAutoPlayController;
@class AWEFeedModuleService;
@class AWEFeedAutoPlayController;
@class AWEAwemeInnerIPhoneAutoPlayController;
@class AWEAwemeDetailContainerPlayControlConfig;
@class AWEDetailFeedAutoNextContainer;
@class AWEAwemeLiveTableViewCell;
@class AWEFormatLiveFeedCell;

#ifdef __cplusplus
extern "C" {
#endif
BOOL DKCommentFullPanelOnScreen(void);
#ifdef __cplusplus
}
#endif

static BOOL DKFeedAutoPlayOn(void) {
    return DKPrefBool(DKKeyFeedAutoPlay);
}

// 只接管返回 BOOL 的判定方法，避免版本差异导致签名不符时挂错。
static BOOL DKFeedAutoPlayHooksBool(Class cls, SEL selector) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NO;
    char type[8] = {0};
    method_getReturnType(method, type, sizeof(type));
    return type[0] == 'B' || type[0] == 'c';
}

@protocol DKFeedAutoPlayControllerHooks <NSObject>
- (BOOL)checkIsUserInteracting;
- (BOOL)checkIsOtherPopupsShow;
- (BOOL)autoPlayScrollToNext;
- (id)getCurrentAweme;
@end

@protocol DKFeedTableAutoNextHooks <NSObject>
- (void)scrollToNextVideo;
- (BOOL)isScrolledAutomatically;
@end

@protocol DKFeedAwemeIDHooks <NSObject>
- (NSString *)itemID;
@end

@protocol DKFeedLiveModelHooks <NSObject>
- (BOOL)isLive;
@end

@protocol DKFeedLiveIDHooks <NSObject>
- (NSString *)liveId;
@end

@protocol DKFeedCachedModelHooks <NSObject>
- (id)cachedCurrentCellModel;
@end

static char kDKFeedAutoPlayKickKey;
static __weak UIViewController *gDKFeedAutoPlayController;
static NSString *gDKFeedAutoPlayLastLiveID;
static CFAbsoluteTime gDKFeedAutoPlayLastLiveAction;

static UIViewController *DKFeedAutoPlayFindVC(UIViewController *from, Class target) {
    if (!target) return nil;
    UIViewController *vc = from;
    while (vc) {
        NSMutableArray<UIViewController *> *queue = [NSMutableArray arrayWithObject:vc];
        for (NSUInteger i = 0; i < queue.count; i++) {
            UIViewController *node = queue[i];
            if ([node isKindOfClass:target]) return node;
            [queue addObjectsFromArray:node.childViewControllers];
        }
        vc = vc.parentViewController;
    }
    return nil;
}

static NSString *DKFeedAutoPlayItemID(id aweme) {
    if (!aweme || ![aweme respondsToSelector:@selector(itemID)]) return nil;
    id value = [(id<DKFeedAwemeIDHooks>)aweme itemID];
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSString *DKFeedAutoPlayLiveID(id model) {
    NSString *itemID = DKFeedAutoPlayItemID(model);
    if (itemID.length > 0) return itemID;
    if (model && [model respondsToSelector:@selector(liveId)]) {
        id value = [(id<DKFeedLiveIDHooks>)model liveId];
        if ([value isKindOfClass:NSString.class] && [value length] > 0) return value;
    }
    return nil;
}

static BOOL DKFeedAutoPlayScrollNext(UIViewController *controller) {
    if (!controller) return NO;
    id<DKFeedAutoPlayControllerHooks> hooks = (id<DKFeedAutoPlayControllerHooks>)controller;
    if ([hooks respondsToSelector:@selector(autoPlayScrollToNext)] && [hooks autoPlayScrollToNext]) {
        return YES;
    }
    UIViewController *table = DKFeedAutoPlayFindVC(controller, NSClassFromString(@"AWEFeedTableViewController"));
    if (table && [table respondsToSelector:@selector(scrollToNextVideo)]) {
        [(id<DKFeedTableAutoNextHooks>)table scrollToNextVideo];
        return YES;
    }
    return NO;
}

static UITableView *DKFeedAutoPlayTableForCell(UIView *cell) {
    UIView *view = cell.superview;
    while (view && ![view isKindOfClass:UITableView.class]) view = view.superview;
    return (UITableView *)view;
}

static UIViewController *DKFeedAutoPlayVCForTable(UITableView *table) {
    if (!table) return nil;
    if ([table.delegate isKindOfClass:UIViewController.class]) return (UIViewController *)table.delegate;
    if ([table.dataSource isKindOfClass:UIViewController.class]) return (UIViewController *)table.dataSource;
    UIResponder *responder = table;
    while (responder) {
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
        responder = responder.nextResponder;
    }
    return nil;
}

static BOOL DKFeedAutoPlayModelIsLive(id model) {
    if (!model) return NO;
    if ([model respondsToSelector:@selector(isLive)] && [(id<DKFeedLiveModelHooks>)model isLive]) return YES;
    NSString *cls = NSStringFromClass([model class]);
    if ([cls containsString:@"Live"] && ![cls containsString:@"LivePhoto"]) return YES;
    return NO;
}

static BOOL DKFeedAutoPlayIsLiveCell(UIView *cell) {
    if (!cell) return NO;
    NSString *cls = NSStringFromClass(cell.class);
    if ([cls containsString:@"Live"] && ![cls containsString:@"LivePhoto"]) return YES;

    NSArray<NSString *> *keys = @[@"model", @"aweme", @"awemeModel", @"itemModel", @"feedModel", @"cellModel", @"data"];
    for (NSString *key in keys) {
        @try {
            id model = [cell valueForKey:key];
            if (DKFeedAutoPlayModelIsLive(model)) return YES;
            if (model) {
                @try {
                    id inner = [model valueForKey:@"aweme"];
                    if (DKFeedAutoPlayModelIsLive(inner)) return YES;
                } @catch (...) {}
            }
        } @catch (...) {}
    }
    return NO;
}

// 直播 cell 开始播放/显示时，确认它在屏幕中间后直接跳过。
static void DKFeedAutoPlayHandleLiveCell(UIView *cell) {
    if (!DKFeedAutoPlayOn() || !cell) return;

    __weak UIView *weakCell = cell;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!DKFeedAutoPlayOn()) return;
        UIView *c = weakCell;
        if (!c || !c.window) return;
        UITableView *table = DKFeedAutoPlayTableForCell(c);
        if (!table) return;
        CGRect cellRect = [c convertRect:c.bounds toView:table];
        CGRect visible = CGRectMake(0, table.contentOffset.y, table.bounds.size.width, table.bounds.size.height);
        CGRect overlap = CGRectIntersection(cellRect, visible);
        if (CGRectIsNull(overlap) || CGRectGetHeight(overlap) < CGRectGetHeight(cellRect) * 0.5) return;

        UIViewController *vc = DKFeedAutoPlayVCForTable(table);
        BOOL live = DKFeedAutoPlayIsLiveCell(c);
        if (!live && vc && [vc respondsToSelector:@selector(cachedCurrentCellModel)]) {
            id model = [(id<DKFeedCachedModelHooks>)vc cachedCurrentCellModel];
            live = DKFeedAutoPlayModelIsLive(model);
        }
        if (!live) return;

        id liveModel = nil;
        if (vc && [vc respondsToSelector:@selector(cachedCurrentCellModel)]) {
            liveModel = [(id<DKFeedCachedModelHooks>)vc cachedCurrentCellModel];
        }
        NSString *liveID = DKFeedAutoPlayLiveID(liveModel);
        if (liveID.length > 0) {
            if ([liveID isEqualToString:gDKFeedAutoPlayLastLiveID]) return;
            gDKFeedAutoPlayLastLiveID = [liveID copy];
        } else {
            CFAbsoluteTime actionNow = CFAbsoluteTimeGetCurrent();
            if (actionNow - gDKFeedAutoPlayLastLiveAction < 0.5) return;
            gDKFeedAutoPlayLastLiveAction = actionNow;
        }

        UIViewController *controller = DKFeedAutoPlayFindVC(vc, NSClassFromString(@"AWEFeedIPhoneAutoPlayController"));
        BOOL scrolled = NO;
        if (controller) {
            id<DKFeedAutoPlayControllerHooks> h = (id<DKFeedAutoPlayControllerHooks>)controller;
            if ([h respondsToSelector:@selector(checkIsUserInteracting)] && [h checkIsUserInteracting]) return;
            if ([h respondsToSelector:@selector(checkIsOtherPopupsShow)] && [h checkIsOtherPopupsShow]) return;
            scrolled = DKFeedAutoPlayScrollNext(controller);
        } else if (vc && [vc respondsToSelector:@selector(scrollToNextVideo)]) {
            [(id<DKFeedTableAutoNextHooks>)vc scrollToNextVideo];
            scrolled = YES;
        } else {
            scrolled = DKFeedAutoPlayScrollNext(vc);
        }
        if (scrolled) return;

        // 兜底：直接滚到下一行。
        NSIndexPath *indexPath = [table indexPathForCell:(UITableViewCell *)c];
        if (!indexPath) return;
        NSInteger nextRow = indexPath.row + 1;
        if (nextRow >= [table numberOfRowsInSection:indexPath.section]) return;
        NSIndexPath *next = [NSIndexPath indexPathForRow:nextRow inSection:indexPath.section];
        [table scrollToRowAtIndexPath:next atScrollPosition:UITableViewScrollPositionTop animated:YES];
    });
}

static UITableView *DKFeedAutoPlayFindTable(UIView *view) {
    if (!view) return nil;
    if ([view isKindOfClass:UITableView.class]) return (UITableView *)view;
    for (UIView *subview in view.subviews) {
        UITableView *table = DKFeedAutoPlayFindTable(subview);
        if (table) return table;
    }
    return nil;
}

static void DKFeedAutoPlayHandleCenterCell(UITableView *table) {
    if (!table) return;
    CGPoint center = CGPointMake(CGRectGetMidX(table.bounds), table.contentOffset.y + CGRectGetMidY(table.bounds));
    NSIndexPath *indexPath = [table indexPathForRowAtPoint:center];
    UITableViewCell *cell = indexPath ? [table cellForRowAtIndexPath:indexPath] : nil;
    if (cell) DKFeedAutoPlayHandleLiveCell(cell);
}

// 原生自动连播的收尾动作：先让它自己翻页；如果它没翻，再直接调 feed 的 scrollToNextVideo。
static void DKFeedAutoPlayKick(UIViewController *playerVC) {
    if (!DKFeedAutoPlayOn() || !playerVC) return;
    if (!playerVC.view.window) return;
    if (playerVC.view.hidden || playerVC.view.alpha < 0.01) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (DKCommentFullPanelOnScreen()) return;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSNumber *last = objc_getAssociatedObject(playerVC, &kDKFeedAutoPlayKickKey);
    if (last && now - last.doubleValue < 1.2) return;
    objc_setAssociatedObject(playerVC, &kDKFeedAutoPlayKickKey, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    Class controllerClass = NSClassFromString(@"AWEFeedIPhoneAutoPlayController");
    UIViewController *controller = DKFeedAutoPlayFindVC(playerVC, controllerClass);
    if (!controller) {
        controller = DKFeedAutoPlayFindVC(playerVC, NSClassFromString(@"AWEAwemeInnerIPhoneAutoPlayController"));
    }
    if (!controller) {
        UIViewController *recent = gDKFeedAutoPlayController;
        if ([recent isKindOfClass:UIViewController.class] && [recent isKindOfClass:controllerClass] && recent.view.window) {
            controller = recent;
        }
    }
    UIViewController *table = DKFeedAutoPlayFindVC(playerVC, NSClassFromString(@"AWEFeedTableViewController"));
    if (!controller && !table) return;

    id<DKFeedAutoPlayControllerHooks> hooks = (id<DKFeedAutoPlayControllerHooks>)controller;
    id beforeAweme = [hooks respondsToSelector:@selector(getCurrentAweme)] ? [hooks getCurrentAweme] : nil;
    NSString *beforeID = DKFeedAutoPlayItemID(beforeAweme);

    __weak UIViewController *weakController = controller;
    __weak UIViewController *weakTable = table;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!DKFeedAutoPlayOn()) return;
        UIViewController *c = weakController;
        UIViewController *t = weakTable;

        if (c) {
            if (!c.view.window) return;
            id<DKFeedAutoPlayControllerHooks> h = (id<DKFeedAutoPlayControllerHooks>)c;
            if ([h respondsToSelector:@selector(checkIsUserInteracting)] && [h checkIsUserInteracting]) return;
            if ([h respondsToSelector:@selector(checkIsOtherPopupsShow)] && [h checkIsOtherPopupsShow]) return;

            BOOL changed = NO;
            if ([h respondsToSelector:@selector(getCurrentAweme)]) {
                id after = [h getCurrentAweme];
                NSString *afterID = DKFeedAutoPlayItemID(after);
                if (beforeID && afterID) changed = ![beforeID isEqualToString:afterID];
                else changed = (after != nil && after != beforeAweme);
            }
            if (changed) return;
            if (t && [t respondsToSelector:@selector(isScrolledAutomatically)] && [(id<DKFeedTableAutoNextHooks>)t isScrolledAutomatically]) return;

            DKFeedAutoPlayScrollNext(c);
            return;
        }

        if (t && [t respondsToSelector:@selector(scrollToNextVideo)]) {
            [(id<DKFeedTableAutoNextHooks>)t scrollToNextVideo];
        }
    });
}

// 首页推荐 / 搜索：自动连播的总开关与入口判定。
%group DKFeedAutoPlayManager
%hook AWEFeedIPhoneAutoPlayManager
- (BOOL)isAutoPlayOpen { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)autoPlayEnable { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)autoPlayEnableWithReferString:(id)referString { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)inherentStateIfNeed { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)homepageMediumEnable { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)getFeedIphoneAutoPlayState { return DKFeedAutoPlayOn() ? YES : %orig; }
%end
%end

%group DKFeedAutoPlayModule
%hook AWEFeedModuleService
- (BOOL)getFeedIphoneAutoPlayState { return DKFeedAutoPlayOn() ? YES : %orig; }
%end
%end

// 41.3 新增的补充过滤：播放环境、进度、iPhone 补充策略，直接放行。
%group DKFeedAutoPlayFilter
%hook AWEFeedAutoPlayController
- (BOOL)shouldAutoPlayNextWithSupplementFilter:(BOOL)filter { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)playEnvironmentFilterWithPlaybackProgressCheck:(BOOL)check { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)iPhoneSupplementFilter { return DKFeedAutoPlayOn() ? YES : %orig; }
%end
%end

// 纯净模式会拦截自动连播，这里放行。
%group DKFeedAutoPlayPureMode
%hook AWEAwemeInnerIPhoneAutoPlayController
- (BOOL)blockAutoPlayInPureMode { return DKFeedAutoPlayOn() ? NO : %orig; }
%end
%end

// 详情页 / 个人主页作品。
%group DKFeedAutoPlayDetail
%hook AWEAwemeDetailTableViewController
- (BOOL)hasIphoneAutoPlaySwitch { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)isIphoneAutoPlayEnable { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)enableUserProfilePostAutoPlay { return DKFeedAutoPlayOn() ? YES : %orig; }
%end
%end

%group DKFeedAutoPlayDetailConfig
%hook AWEAwemeDetailContainerPlayControlConfig
- (BOOL)enableUserProfilePostAutoPlay { return DKFeedAutoPlayOn() ? YES : %orig; }
%end
%end

%group DKFeedAutoPlayDetailFeed
%hook AWEDetailFeedAutoNextContainer
- (BOOL)hasIphoneAutoPlaySwitch { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)isIphoneAutoPlayEnable { return DKFeedAutoPlayOn() ? YES : %orig; }
- (BOOL)enableUserProfilePostAutoPlay { return DKFeedAutoPlayOn() ? YES : %orig; }
%end
%end

// 记录当前可见的自动连播控制器，循环回调找不到层级时用它兜底。
%group DKFeedAutoPlayLifecycle
%hook AWEFeedIPhoneAutoPlayController
- (void)viewDidLoad {
    %orig;
    UIViewController *vc = (UIViewController *)(id)self;
    if ([vc isKindOfClass:UIViewController.class]) gDKFeedAutoPlayController = vc;
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    UIViewController *vc = (UIViewController *)(id)self;
    if ([vc isKindOfClass:UIViewController.class] && vc.view.window) {
        gDKFeedAutoPlayController = vc;
    }
}
%end
%end

// 单遍播完回调：原生链路没触发时，直接调用自动连播的翻页动作。
%group DKFeedAutoPlayLoop
%hook AWEPlayVideoViewController
- (void)playerWillLoopPlaying:(id)player {
    %orig;
    DKFeedAutoPlayKick(self);
}
%end
%end

// 首页信息流里的直播 cell：开始播放/显示时跳过。
%group DKFeedAutoPlayLiveCell
%hook AWEAwemeLiveTableViewCell
- (void)playLive { %orig; DKFeedAutoPlayHandleLiveCell((UIView *)self); }
- (void)_playLive { %orig; DKFeedAutoPlayHandleLiveCell((UIView *)self); }
- (void)willDisplay { %orig; DKFeedAutoPlayHandleLiveCell((UIView *)self); }
%end
%end

%group DKFeedAutoPlayFormatLiveCell
%hook AWEFormatLiveFeedCell
- (void)play { %orig; DKFeedAutoPlayHandleLiveCell((UIView *)self); }
%end
%end

// 首页 feed 的通用入口：任何 cell 显示时都先登记，延迟后再判断是不是直播。
%group DKFeedAutoPlayFeedCell
%hook AWEFeedTableViewController
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    %orig;
    DKFeedAutoPlayHandleLiveCell(cell);
}
- (void)pi_tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    %orig;
    DKFeedAutoPlayHandleLiveCell(cell);
}
%end
%end

// 滚动停稳后检查屏幕中间的 cell，避免 willDisplay 在预加载阶段判断不到直播。
%group DKFeedAutoPlayScrollEnd
%hook AWEFeedTableViewController
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    %orig;
    UITableView *table = [scrollView isKindOfClass:UITableView.class] ? (UITableView *)scrollView : DKFeedAutoPlayFindTable(((UIViewController *)(id)self).view);
    DKFeedAutoPlayHandleCenterCell(table);
}
- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    %orig;
    UITableView *table = [scrollView isKindOfClass:UITableView.class] ? (UITableView *)scrollView : DKFeedAutoPlayFindTable(((UIViewController *)(id)self).view);
    DKFeedAutoPlayHandleCenterCell(table);
}
- (void)pi_onScrollDidEnd {
    %orig;
    UITableView *table = DKFeedAutoPlayFindTable(((UIViewController *)(id)self).view);
    DKFeedAutoPlayHandleCenterCell(table);
}
%end
%end

%ctor {
    DKSettingsRegister(DKKeyFeedAutoPlay, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyFeedAutoPlay, @"播完自动下一个",
            @"接管抖音原生「自动连播」：当前视频播放结束后自动播放下一条。支持首页推荐、搜索与个人主页作品；关闭后恢复抖音原本设置。");
    });

    Class manager = NSClassFromString(@"AWEFeedIPhoneAutoPlayManager");
    if (DKFeedAutoPlayHooksBool(manager, @selector(isAutoPlayOpen))) %init(DKFeedAutoPlayManager);

    Class moduleService = NSClassFromString(@"AWEFeedModuleService");
    if (DKFeedAutoPlayHooksBool(moduleService, @selector(getFeedIphoneAutoPlayState))) %init(DKFeedAutoPlayModule);

    Class filter = NSClassFromString(@"AWEFeedAutoPlayController");
    if (DKFeedAutoPlayHooksBool(filter, @selector(shouldAutoPlayNextWithSupplementFilter:))) %init(DKFeedAutoPlayFilter);

    Class inner = NSClassFromString(@"AWEAwemeInnerIPhoneAutoPlayController");
    if (DKFeedAutoPlayHooksBool(inner, @selector(blockAutoPlayInPureMode))) %init(DKFeedAutoPlayPureMode);

    Class detail = NSClassFromString(@"AWEAwemeDetailTableViewController");
    if (DKFeedAutoPlayHooksBool(detail, @selector(hasIphoneAutoPlaySwitch))) %init(DKFeedAutoPlayDetail);

    Class detailConfig = NSClassFromString(@"AWEAwemeDetailContainerPlayControlConfig");
    if (DKFeedAutoPlayHooksBool(detailConfig, @selector(enableUserProfilePostAutoPlay))) %init(DKFeedAutoPlayDetailConfig);

    Class detailFeed = NSClassFromString(@"AWEDetailFeedAutoNextContainer");
    if (DKFeedAutoPlayHooksBool(detailFeed, @selector(hasIphoneAutoPlaySwitch))) %init(DKFeedAutoPlayDetailFeed);

    Class lifecycle = NSClassFromString(@"AWEFeedIPhoneAutoPlayController");
    if (class_getInstanceMethod(lifecycle, @selector(viewDidAppear:))) %init(DKFeedAutoPlayLifecycle);

    Class loop = NSClassFromString(@"AWEPlayVideoViewController");
    if (class_getInstanceMethod(loop, @selector(playerWillLoopPlaying:))) %init(DKFeedAutoPlayLoop);

    Class liveCell = NSClassFromString(@"AWEAwemeLiveTableViewCell");
    if (class_getInstanceMethod(liveCell, @selector(playLive))) %init(DKFeedAutoPlayLiveCell);

    Class formatLiveCell = NSClassFromString(@"AWEFormatLiveFeedCell");
    if (class_getInstanceMethod(formatLiveCell, @selector(play))) %init(DKFeedAutoPlayFormatLiveCell);

    Class feedTable = NSClassFromString(@"AWEFeedTableViewController");
    if (class_getInstanceMethod(feedTable, @selector(tableView:willDisplayCell:forRowAtIndexPath:))) %init(DKFeedAutoPlayFeedCell);
    if (class_getInstanceMethod(feedTable, @selector(scrollViewDidEndDecelerating:))) %init(DKFeedAutoPlayScrollEnd);
}
