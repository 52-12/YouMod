#import "Headers.h"
#import <objc/message.h>

// Persist the video that is playing/paused when the user leaves YouTube and put
// it back into the miniplayer (paused at the saved timestamp) on the next launch.
// Backgrounding alone keeps YouTube's own miniplayer state; this only has an
// effect after the process is gone (force-quit / killed / relaunched).

static NSString *const kYMPersistStateKey = @"YouModPersistedPlaybackState";
static const NSTimeInterval kYMPersistMaxAge = 7.0 * 24.0 * 60.0 * 60.0; // 7 days
static const NSTimeInterval kYMPersistSaveInterval = 2.0;
static const NSTimeInterval kYMPersistLaunchPollInterval = 0.1;
static const NSInteger kYMPersistLaunchPollMinTicks = 1;
static const NSInteger kYMPersistLaunchPollMaxTicks = 70;

static BOOL sYMLaunchChecked = NO;
static BOOL sYMRestoreScheduled = NO;
static BOOL sYMRestorePending = NO;
static BOOL sYMRestoreInProgress = NO;
static NSInteger sYMLaunchPollTicks = 0;
static NSTimer *sYMLaunchTimer = nil;
static NSTimer *sYMRestoreTimer = nil;
static NSTimer *sYMPeriodicTimer = nil;

static NSString *sYMRestoreVideoID = nil;
static CGFloat sYMRestoreTargetTime = 0;
static CGFloat sYMRestoreDuration = 0;
static CFAbsoluteTime sYMRestoreStartWall = 0;
static CFAbsoluteTime sYMRestorePlayerSeenWall = 0;
static CFAbsoluteTime sYMRestoreLastSeekWall = 0;
static CFAbsoluteTime sYMRestoreLastPauseWall = 0;
static CFAbsoluteTime sYMRestoreLastMinimizeWall = 0;
static BOOL sYMRestorePlayerSeen = NO;
static BOOL sYMRestoreSeekSettled = NO;
static BOOL sYMRestoreSeekSucceeded = NO;
static BOOL sYMRestorePausedConfirmed = NO;
static NSInteger sYMRestoreSeekCalls = 0;
static NSInteger sYMRestorePauseCalls = 0;
static NSInteger sYMRestoreMinimizeCalls = 0;

static __weak YTPlayerViewController *sYMTrackedPlayer = nil;
static __weak YTWatchController *sYMTrackedWatchController = nil;
static __weak id sYMTrackedWatchLayer = nil;
static __weak UIView *sYMRestoreSingleItemView = nil;

// The expanded watch page lives in a YTWatchSingleItemView subview of the watch layer.
// Keep it invisible while restoring so the expand/collapse transition is never seen.
static UIView *YMRestoreFindSingleItemView(YTWatchLayerViewController *layer) {
    UIView *root = layer.view;
    if (!root) return nil;
    for (UIView *sub in root.subviews) {
        if ([NSStringFromClass(sub.class) containsString:@"YTWatchSingleItemView"]) return sub;
    }
    return nil;
}

static void YMRestoreHideExpandedWatch(YTWatchLayerViewController *layer) {
    if (!layer) return;
    UIView *single = YMRestoreFindSingleItemView(layer);
    if (!single) return;
    sYMRestoreSingleItemView = single;
    single.alpha = 0.0;
}

static void YMRestoreShowExpandedWatch(void) {
    UIView *single = sYMRestoreSingleItemView;
    if (single) single.alpha = 1.0;
    sYMRestoreSingleItemView = nil;
}
static int sYMPlayerStatusVisibility = 0;
static BOOL sYMSessionHadPlayer = NO;
static BOOL sYMAppLeaving = NO;
static BOOL sYMAnimationsWereEnabled = YES;
static BOOL sYMAnimationsDisabledByRestore = NO;

// During restore, skip UIKit animations so the watch flow expansion is instant. The
// collapse transition then starts immediately instead of after a ~0.5s expand animation.
static void YMRestoreDisableAnimations(void) {
    if (sYMAnimationsDisabledByRestore) return;
    sYMAnimationsWereEnabled = [UIView areAnimationsEnabled];
    if (sYMAnimationsWereEnabled) {
        [UIView setAnimationsEnabled:NO];
        sYMAnimationsDisabledByRestore = YES;
    }
}

static void YMRestoreRestoreAnimations(void) {
    if (!sYMAnimationsDisabledByRestore) return;
    sYMAnimationsDisabledByRestore = NO;
    if (sYMAnimationsWereEnabled) [UIView setAnimationsEnabled:YES];
}
static NSInteger sYMClearGeneration = 0;
static NSInteger sYMMissingPlayerTicks = 0;
static CFAbsoluteTime sYMLastSaveWall = 0;

#pragma mark - Small helpers

static id YMKVC(id object, NSString *key) {
    if (!object) return nil;
    @try {
        id value = [object valueForKey:key];
        if (value == object) return nil;
        return value;
    } @catch (id ex) {
        return nil;
    }
}

static NSString *YMStringValue(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *string = (NSString *)value;
    return string.length > 0 ? string : nil;
}

static NSNumber *YMNumberValue(id value) {
    if ([value isKindOfClass:NSNumber.class]) return (NSNumber *)value;
    if ([value isKindOfClass:NSString.class] && [(NSString *)value length] > 0) {
        NSNumberFormatter *formatter = [[NSNumberFormatter alloc] init];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        return [formatter numberFromString:(NSString *)value];
    }
    return nil;
}

static BOOL YMIsValidVideoID(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *videoID = (NSString *)value;
    if (videoID.length < 6 || videoID.length > 24) return NO;
    static NSCharacterSet *invalidCharacters = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalidCharacters = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"] invertedSet];
    });
    return [videoID rangeOfCharacterFromSet:invalidCharacters].location == NSNotFound;
}

static NSString *YMVideoIDFromObject(id object, int depth) {
    if (!object || depth > 4) return nil;
    if ([object isKindOfClass:NSString.class]) return YMIsValidVideoID(object) ? (NSString *)object : nil;
    static NSArray<NSString *> *keys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keys = @[@"videoId", @"videoID", @"contentVideoID", @"currentVideoID"];
    });
    for (NSString *key in keys) {
        NSString *value = YMStringValue(YMKVC(object, key));
        if (YMIsValidVideoID(value)) return value;
    }
    static NSArray<NSString *> *childKeys = nil;
    static dispatch_once_t childOnceToken;
    dispatch_once(&childOnceToken, ^{
        childKeys = @[@"singleVideo", @"videoData", @"video", @"videoDetails"];
    });
    for (NSString *key in childKeys) {
        id child = YMKVC(object, key);
        if (!child || child == object) continue;
        NSString *value = YMVideoIDFromObject(child, depth + 1);
        if (YMIsValidVideoID(value)) return value;
    }
    return nil;
}

static NSString *YMVideoIDFromPlaybackData(id data) {
    if (!data) return nil;
    NSString *value = YMVideoIDFromObject(YMKVC(data, @"video"), 0);
    if (YMIsValidVideoID(value)) return value;
    value = YMStringValue(YMKVC(data, @"videoId"));
    if (YMIsValidVideoID(value)) return value;
    return nil;
}

static NSString *YMVideoIDForPlayer(YTPlayerViewController *player) {
    if (!player) return nil;
    @try {
        NSString *value = YouModVideoIDForPlayer(player);
        if (YMIsValidVideoID(value)) return value;
    } @catch (id ex) {}
    @try {
        if ([player respondsToSelector:@selector(contentVideoID)]) {
            NSString *value = [player contentVideoID];
            if (YMIsValidVideoID(value)) return value;
        }
    } @catch (id ex) {}
    @try {
        if ([player respondsToSelector:@selector(currentVideoID)]) {
            NSString *value = [player currentVideoID];
            if (YMIsValidVideoID(value)) return value;
        }
    } @catch (id ex) {}
    @try {
        if ([player respondsToSelector:@selector(activeVideo)]) {
            NSString *value = YMVideoIDFromObject([player activeVideo], 0);
            if (YMIsValidVideoID(value)) return value;
        }
    } @catch (id ex) {}
    return nil;
}

static NSString *YMTitleForPlayer(YTPlayerViewController *player) {
    if (!player) return nil;
    @try {
        NSString *title = YouModTitleForPlayer(player);
        if (title.length > 0) return title;
    } @catch (id ex) {}
    @try {
        id response = nil;
        if ([player respondsToSelector:@selector(contentPlayerResponse)]) response = [player contentPlayerResponse];
        if (!response && [player respondsToSelector:@selector(playerResponse)]) response = [player playerResponse];
        id details = YMKVC(YMKVC(response, @"playerData"), @"videoDetails");
        NSString *title = YMStringValue(YMKVC(details, @"title"));
        if (title.length > 0) return title;
    } @catch (id ex) {}
    return nil;
}

static CGFloat YMPlayerTime(YTPlayerViewController *player) {
    if (!player) return -1;
    CGFloat time = -1;
    @try {
        if ([player respondsToSelector:@selector(currentVideoMediaTime)]) time = [player currentVideoMediaTime];
    } @catch (id ex) {}
    return isfinite(time) ? time : -1;
}

static CGFloat YMPlayerDuration(YTPlayerViewController *player) {
    if (!player) return 0;
    CGFloat duration = 0;
    @try {
        if ([player respondsToSelector:@selector(currentVideoTotalMediaTime)]) duration = [player currentVideoTotalMediaTime];
    } @catch (id ex) {}
    return isfinite(duration) && duration > 0 ? duration : 0;
}

static BOOL YMPlayerIsFinished(YTPlayerViewController *player) {
    if (!player) return NO;
    @try {
        if ([player respondsToSelector:@selector(isPlaybackFinished)]) return [player isPlaybackFinished];
    } @catch (id ex) {}
    return NO;
}

static BOOL YMPlayerIsPlayingAd(YTPlayerViewController *player) {
    if (!player) return NO;
    @try {
        if ([player respondsToSelector:@selector(isPlayingAd)]) return player.isPlayingAd;
    } @catch (id ex) {}
    return NO;
}

static NSInteger YMPlayerStateValue(YTPlayerViewController *player) {
    if (!player) return -1;
    NSInteger state = -1;
    @try {
        if ([player respondsToSelector:@selector(playerState)]) state = [player playerState];
    } @catch (id ex) {}
    return state;
}

static id YMSingleVideoFromObject(id object) {
    if (!object) return nil;
    id single = nil;
    @try {
        if ([object respondsToSelector:@selector(singleVideo)]) single = [object singleVideo];
    } @catch (id ex) {}
    return single ?: object;
}

static BOOL YMIsContentVideoObject(id object) {
    id single = YMSingleVideoFromObject(object);
    if (!single) return YES;
    @try {
        if ([single respondsToSelector:@selector(videoType)]) {
            // videoType is declared with conflicting types across YouTube classes; call it untyped.
            int type = ((int (*)(id, SEL))objc_msgSend)(single, NSSelectorFromString(@"videoType"));
            return type == 0; // 0 = content
        }
    } @catch (id ex) {}
    return YES;
}

#pragma mark - Finding YouTube objects

static YTPlayerViewController *YMFindPlayerInController(UIViewController *root, int depth) {
    if (!root || depth > 8) return nil;
    if ([root isKindOfClass:%c(YTPlayerViewController)]) return (YTPlayerViewController *)root;
    for (UIViewController *child in root.childViewControllers) {
        YTPlayerViewController *found = YMFindPlayerInController(child, depth + 1);
        if (found) return found;
    }
    if (root.presentedViewController) return YMFindPlayerInController(root.presentedViewController, depth + 1);
    return nil;
}

static NSArray<UIWindow *> *YMAppWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        UIWindow *keyWindow = [YMHelpers keyWindow];
        if (keyWindow) [windows addObject:keyWindow];
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window && ![windows containsObject:window]) [windows addObject:window];
            }
        }
    } @catch (id ex) {}
    return windows;
}

static YTPlayerViewController *YMFindPlayerViewController(void) {
    for (UIWindow *window in YMAppWindows()) {
        YTPlayerViewController *found = YMFindPlayerInController(window.rootViewController, 0);
        if (found) return found;
    }
    return nil;
}

static YTWatchController *YMFindWatchControllerInController(UIViewController *root, int depth) {
    if (!root || depth > 8) return nil;
    if ([root isKindOfClass:%c(YTWatchLayerViewController)]) {
        @try {
            id watchController = [(YTWatchLayerViewController *)root currentWatchController];
            if (watchController && [watchController respondsToSelector:@selector(showSmallScreen)]) return (YTWatchController *)watchController;
        } @catch (id ex) {}
    }
    for (UIViewController *child in root.childViewControllers) {
        YTWatchController *found = YMFindWatchControllerInController(child, depth + 1);
        if (found) return found;
    }
    if (root.presentedViewController) return YMFindWatchControllerInController(root.presentedViewController, depth + 1);
    return nil;
}

static YTWatchController *YMFindWatchController(void) {
    if (sYMTrackedWatchController) return sYMTrackedWatchController;
    for (UIWindow *window in YMAppWindows()) {
        YTWatchController *found = YMFindWatchControllerInController(window.rootViewController, 0);
        if (found) return found;
    }
    return nil;
}

static YTPlayerViewController *YMResolvedActivePlayer(YTPlayerViewController *player) {
    if (player) return player;
    if (sYMTrackedPlayer) return sYMTrackedPlayer;
    if (YouModCurrentPlayerViewController) return YouModCurrentPlayerViewController;
    return YMFindPlayerViewController();
}

static BOOL YMAnyPlayerPresent(void) {
    return sYMTrackedPlayer != nil || YouModCurrentPlayerViewController != nil || YMFindPlayerViewController() != nil;
}

static BOOL YMStartupAnimationVisibleInController(UIViewController *root, int depth) {
    if (!root || depth > 8) return NO;
    if ([NSStringFromClass(root.class) containsString:@"YTStartupAnimationViewController"]) return YES;
    for (UIViewController *child in root.childViewControllers) {
        if (YMStartupAnimationVisibleInController(child, depth + 1)) return YES;
    }
    if (root.presentedViewController && YMStartupAnimationVisibleInController(root.presentedViewController, depth + 1)) return YES;
    return NO;
}

#pragma mark - Persisted state

static NSDictionary *YMLoadPersistedState(BOOL requireFresh) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id raw = [defaults objectForKey:kYMPersistStateKey];
    if (![raw isKindOfClass:NSDictionary.class]) {
        if (raw) [defaults removeObjectForKey:kYMPersistStateKey];
        return nil;
    }
    NSDictionary *state = (NSDictionary *)raw;
    NSString *videoID = YMStringValue(state[@"videoID"]);
    if (!YMIsValidVideoID(videoID)) {
        if (requireFresh) [defaults removeObjectForKey:kYMPersistStateKey];
        return nil;
    }
    if (requireFresh) {
        double savedAt = [state[@"savedAt"] doubleValue];
        if (!isfinite(savedAt) || savedAt <= 0) {
            [defaults removeObjectForKey:kYMPersistStateKey];
            return nil;
        }
        double age = [[NSDate date] timeIntervalSince1970] - savedAt;
        if (age < -86400.0 || age > kYMPersistMaxAge) {
            [defaults removeObjectForKey:kYMPersistStateKey];
            return nil;
        }
    }
    return state;
}

static void YMClearPersistedState(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kYMPersistStateKey];
    [defaults synchronize];
    sYMLastSaveWall = 0;
}

static void YMRefreshPersistedTimestamp(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id raw = [defaults objectForKey:kYMPersistStateKey];
    if (![raw isKindOfClass:NSDictionary.class]) return;
    NSMutableDictionary *state = [(NSDictionary *)raw mutableCopy];
    state[@"savedAt"] = @([[NSDate date] timeIntervalSince1970]);
    [defaults setObject:[state copy] forKey:kYMPersistStateKey];
    [defaults synchronize];
}

static void YMCapturePlaylist(YTWatchController *watchController, NSString **ioPlaylistID, NSNumber **ioPlaylistIndex, NSString **ioPlaylistParams) {
    if (!watchController || !ioPlaylistID || !ioPlaylistIndex || !ioPlaylistParams) return;
    @try {
        id transition = YMKVC(watchController, @"watchTransition");
        id playerTransition = YMKVC(transition, @"playerTransition");
        id endpoint = YMKVC(playerTransition, @"navigationEndpoint");
        id watchEndpoint = YMKVC(endpoint, @"watchEndpoint");
        if (!watchEndpoint) return;
        NSString *playlistID = YMStringValue(YMKVC(watchEndpoint, @"playlistId"));
        if (!playlistID.length) playlistID = YMStringValue(YMKVC(watchEndpoint, @"playlistID"));
        NSNumber *playlistIndex = YMNumberValue(YMKVC(watchEndpoint, @"playlistIndex"));
        NSString *params = YMStringValue(YMKVC(watchEndpoint, @"params"));
        if (playlistID.length > 0) {
            *ioPlaylistID = playlistID;
            if (playlistIndex) *ioPlaylistIndex = playlistIndex;
            if (params.length > 0) *ioPlaylistParams = params;
        }
    } @catch (id ex) {}
}

static void YMSavePlayerState(YTPlayerViewController *player, NSString *hintVideoID, CGFloat hintTime, CGFloat hintDuration, BOOL force) {
    if (!IS_ENABLED(PersistMiniplayer)) return;
    if (sYMRestorePending || sYMRestoreInProgress) return;
    player = YMResolvedActivePlayer(player);
    if (!player) return;
    if (YMPlayerIsPlayingAd(player)) return;
    if (YMPlayerIsFinished(player)) {
        YMClearPersistedState();
        return;
    }
    CFAbsoluteTime nowWall = CFAbsoluteTimeGetCurrent();
    if (!force && sYMLastSaveWall > 0 && nowWall - sYMLastSaveWall < kYMPersistSaveInterval) return;

    NSString *videoID = YMIsValidVideoID(hintVideoID) ? hintVideoID : YMVideoIDForPlayer(player);
    if (!YMIsValidVideoID(videoID)) return;

    CGFloat duration = hintDuration > 0.5 ? hintDuration : YMPlayerDuration(player);
    if (!(duration > 1.0) || !isfinite(duration)) return; // live streams / not loaded yet
    CGFloat time = hintTime >= 0 ? hintTime : YMPlayerTime(player);
    if (!isfinite(time) || time < 0) time = 0;
    if (time > duration) time = duration;
    if (duration > 5.0 && time >= duration - 0.5) {
        YMClearPersistedState();
        return;
    }

    NSDictionary *previous = YMLoadPersistedState(NO);
    NSString *title = YMTitleForPlayer(player);
    NSString *playlistID = nil;
    NSString *playlistParams = nil;
    NSNumber *playlistIndex = nil;
    if (previous && [previous[@"videoID"] isKindOfClass:NSString.class] && [(NSString *)previous[@"videoID"] isEqualToString:videoID]) {
        if (title.length == 0) title = YMStringValue(previous[@"title"]);
        playlistID = YMStringValue(previous[@"playlistID"]);
        playlistParams = YMStringValue(previous[@"playlistParams"]);
        if ([previous[@"playlistIndex"] isKindOfClass:NSNumber.class]) playlistIndex = previous[@"playlistIndex"];
    }
    YMCapturePlaylist(sYMTrackedWatchController, &playlistID, &playlistIndex, &playlistParams);

    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    state[@"videoID"] = videoID;
    state[@"time"] = @(time);
    state[@"duration"] = @(duration);
    state[@"savedAt"] = @([[NSDate date] timeIntervalSince1970]);
    if (title.length > 0) state[@"title"] = title;
    if (playlistID.length > 0) state[@"playlistID"] = playlistID;
    if (playlistIndex) state[@"playlistIndex"] = playlistIndex;
    if (playlistParams.length > 0) state[@"playlistParams"] = playlistParams;

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:[state copy] forKey:kYMPersistStateKey];
    [defaults synchronize];
    sYMLastSaveWall = nowWall;
}

#pragma mark - Restore flow

static void YMRestoreStopTimer(void) {
    if (sYMRestoreTimer) {
        [sYMRestoreTimer invalidate];
        sYMRestoreTimer = nil;
    }
}

static void YMRestoreClearScratch(void) {
    sYMRestoreVideoID = nil;
    sYMRestoreTargetTime = 0;
    sYMRestoreDuration = 0;
    sYMRestorePlayerSeen = NO;
    sYMRestoreSeekSettled = NO;
    sYMRestoreSeekSucceeded = NO;
    sYMRestorePausedConfirmed = NO;
    sYMRestoreSeekCalls = 0;
    sYMRestorePauseCalls = 0;
    sYMRestoreMinimizeCalls = 0;
    sYMRestoreLastSeekWall = 0;
    sYMRestoreLastPauseWall = 0;
    sYMRestoreLastMinimizeWall = 0;
    sYMRestorePlayerSeenWall = 0;
}

static void YMRestoreCancel(void) {
    if (sYMRestoreInProgress) NSLog(@"[YouMod] miniplayer restore: cancelled for %@", sYMRestoreVideoID ?: @"?");
    YMRestoreStopTimer();
    sYMRestoreInProgress = NO;
    sYMRestorePending = NO;
    YMRestoreClearScratch();
    YMRestoreShowExpandedWatch();
    YMRestoreRestoreAnimations();
}

static void YMRestoreFallbackOpen(void) {
    if (!sYMRestoreVideoID.length) return;
    @try {
        Class commandClass = NSClassFromString(@"YTICommand");
        Class eventClass = NSClassFromString(@"YTCommandResponderEvent");
        id responder = (id)sYMTrackedWatchController;
        if (!responder) responder = [YMHelpers topViewController:nil];
        if ([commandClass respondsToSelector:@selector(watchNavigationEndpointWithVideoID:)] &&
            [eventClass respondsToSelector:@selector(eventWithCommand:fromView:entry:sendClick:firstResponder:)]) {
            id command = [commandClass watchNavigationEndpointWithVideoID:sYMRestoreVideoID];
            id event = [eventClass eventWithCommand:command fromView:nil entry:nil sendClick:NO firstResponder:responder];
            if (event && [event respondsToSelector:@selector(send)]) {
                [event send];
                return;
            }
        }
    } @catch (id ex) {}
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@", sYMRestoreVideoID]];
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

static void YMRestoreTick(void);

// Watch-flow minimize requests are silently dropped while the watch page is still
// expanding (same behavior AutoFullScreen works around in Player.x). Retry from the
// expand hook and from the restore ticker until the miniplayer actually appears.
// "Collapse video" in the watch overlay: activate the actual on-screen control as a
// fallback for showSmallScreen, which the watch flow ignores on some 20.x builds.
static BOOL YMRestoreActivateCollapseButton(void) {
    UIWindow *window = [YMHelpers keyWindow];
    UIView *root = window.rootViewController.view ?: window;
    if (!root) return NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    UIView *match = nil;
    while (stack.count && visited++ < 6000) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSString *label = v.accessibilityLabel;
        if (label.length) {
            NSString *lower = label.lowercaseString;
            if ([lower containsString:@"collapse video"] || [lower containsString:@"collapse watch"] || [lower containsString:@"minimize video"]) { match = v; break; }
        }
        NSString *ident = v.accessibilityIdentifier;
        if (ident.length) {
            NSString *lower = ident.lowercaseString;
            if ([lower containsString:@"collapse"] || [lower containsString:@"small_screen"] || [lower containsString:@"minimize"]) { match = v; break; }
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
    if (!match) return NO;
    UIView *candidate = match;
    for (int depth = 0; depth < 3 && candidate; depth++) {
        if ([candidate isKindOfClass:UIControl.class]) {
            [(UIControl *)candidate sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        candidate = candidate.superview;
    }
    if ([match respondsToSelector:@selector(accessibilityActivate)]) return [match accessibilityActivate];
    return NO;
}

static void YMRestoreRequestMinimize(void) {
    if (!sYMRestoreInProgress) return;
    YTWatchController *watchController = sYMTrackedWatchController;
    if (!watchController) watchController = YMFindWatchController();
    // The watch layer itself implements the collapse-button request; calling it directly can
    // collapse before/while the watch flow is still expanding (unlike showSmallScreen).
    id layer = sYMTrackedWatchLayer;
    SEL layerMin = NSSelectorFromString(@"watchController:didRequestSmallScreenWithCompletion:");
    if (layer && watchController && [layer respondsToSelector:layerMin]) {
        @try {
            id completion = ^{};
            ((void (*)(id, SEL, id, id))objc_msgSend)(layer, layerMin, watchController, completion);
        } @catch (id ex) {}
    }
    SEL withCompletion = NSSelectorFromString(@"showSmallScreenWithCompletion:");
    if (watchController && [watchController respondsToSelector:withCompletion]) {
        @try {
            id completion = ^{};
            ((void (*)(id, SEL, id))objc_msgSend)(watchController, withCompletion, completion);
        } @catch (id ex) {}
    } else if (watchController && [watchController respondsToSelector:@selector(showSmallScreen)]) {
        @try { [watchController showSmallScreen]; } @catch (id ex) {}
    }
    if (sYMRestoreMinimizeCalls >= 1) YMRestoreActivateCollapseButton();
    sYMRestoreMinimizeCalls++;
    sYMRestoreLastMinimizeWall = CFAbsoluteTimeGetCurrent();
}

static void YMRestoreFinish(void) {
    YTPlayerViewController *player = YMResolvedActivePlayer(nil);
    NSString *videoID = sYMRestoreVideoID;
    BOOL seekOK = sYMRestoreSeekSucceeded;
    CGFloat target = sYMRestoreTargetTime;
    CGFloat fallbackDuration = sYMRestoreDuration;

    NSLog(@"[YouMod] miniplayer restore: finished for %@ at %.1fs", videoID ?: @"?", (double)YMPlayerTime(player));
    YMRestoreStopTimer();
    sYMRestoreInProgress = NO;
    YMRestoreRestoreAnimations();

    if (player) {
        NSInteger state = YMPlayerStateValue(player);
        if (state == 3 || state == -1) {
            @try { [player pause]; } @catch (id ex) {}
        }
    }

    // The miniplayer transition can let the player auto-start just after we pause it;
    // keep it paused for a few seconds unless the user starts playback themselves.
    NSString *expectID = [videoID copy];
    for (NSNumber *delay in @[@0.3, @0.8, @1.5, @2.5, @4.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTPlayerViewController *p = YMResolvedActivePlayer(nil);
            if (!p) return;
            if (expectID.length) {
                NSString *vid = YMVideoIDForPlayer(p);
                if (vid.length && ![vid isEqualToString:expectID]) return;
            }
            if (YMPlayerStateValue(p) == 3) {
                @try { [p pause]; } @catch (id ex) {}
            }
        });
    }

    YMRestoreClearScratch();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YMRestoreShowExpandedWatch();
    });

    if (player) {
        if (seekOK) {
            CGFloat current = YMPlayerTime(player);
            if (current < 0) current = target;
            CGFloat duration = YMPlayerDuration(player);
            if (duration <= 0) duration = fallbackDuration;
            YMSavePlayerState(player, videoID, current, duration, YES);
        } else {
            YMRefreshPersistedTimestamp();
        }
    }
}

static void YMRestoreTick(void) {
    if (!sYMRestoreInProgress) {
        YMRestoreStopTimer();
        return;
    }
    if (!IS_ENABLED(PersistMiniplayer)) {
        YMRestoreCancel();
        return;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        YMRestoreCancel();
        return;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime elapsed = now - sYMRestoreStartWall;

    YTPlayerViewController *player = YMResolvedActivePlayer(nil);
    if (!player) {
        if (elapsed > 10.0) YMRestoreCancel();
        return;
    }
    sYMTrackedPlayer = player;
    if (!sYMRestorePlayerSeen) {
        sYMRestorePlayerSeen = YES;
        sYMRestorePlayerSeenWall = now;
    }

    if (YMPlayerIsPlayingAd(player)) {
        if (elapsed > 120.0) YMRestoreCancel();
        return;
    }

    NSString *currentID = YMVideoIDForPlayer(player);
    BOOL matched = NO;
    if (YMIsValidVideoID(currentID)) {
        if (![currentID isEqualToString:sYMRestoreVideoID]) {
            // Another video is already active - never touch it.
            YMRestoreCancel();
            return;
        }
        matched = YES;
    } else if (now - sYMRestorePlayerSeenWall > 2.5) {
        // Opened by us and no other video exists; proceed without an ID.
        matched = YES;
    }
    if (!matched) {
        if (elapsed > 10.0) YMRestoreCancel();
        return;
    }

    CGFloat duration = sYMRestoreDuration;
    CGFloat playerDuration = YMPlayerDuration(player);
    if (playerDuration > 0) duration = playerDuration;
    CGFloat target = sYMRestoreTargetTime;
    if (duration > 0 && target > duration - 1.5) target = fmax(0, duration - 1.5);
    CGFloat current = YMPlayerTime(player);

    // 1. Pause first so the seek cannot start playback.
    NSInteger state = YMPlayerStateValue(player);
    if (state == 4) sYMRestorePausedConfirmed = YES;
    if (!sYMRestorePausedConfirmed) {
        BOOL shouldPause = (state == 3 || sYMRestorePauseCalls == 0 || (state != 4 && sYMRestorePauseCalls < 2));
        if (shouldPause && (now - sYMRestoreLastPauseWall >= 0.15 || sYMRestorePauseCalls == 0)) {
            @try { [player pause]; } @catch (id ex) {}
            sYMRestorePauseCalls++;
            sYMRestoreLastPauseWall = now;
        }
    }

    // 2. Minimize the watch page into the miniplayer; keep retrying until it lands.
    BOOL minimized = (sYMPlayerStatusVisibility == 1);
    if (!minimized && sYMRestoreMinimizeCalls < 70 && now - sYMRestoreLastMinimizeWall >= 0.25) {
        YMRestoreRequestMinimize();
    }

    // 3. Seek to the saved timestamp.
    if (target >= 1.0) {
        CGFloat tolerance = fmin(3.0, fmax(0.75, target * 0.1));
        BOOL timeOK = current >= 0 && fabs(current - target) <= tolerance;
        if (timeOK) {
            sYMRestoreSeekSettled = YES;
            sYMRestoreSeekSucceeded = YES;
        } else if (sYMRestoreSeekCalls < 4) {
            if (now - sYMRestoreLastSeekWall >= 0.3) {
                @try { [player seekToTime:target]; } @catch (id ex) {}
                sYMRestoreSeekCalls++;
                sYMRestoreLastSeekWall = now;
                @try { [player pause]; } @catch (id ex) {}
                sYMRestorePauseCalls++;
                sYMRestoreLastPauseWall = now;
            }
            if (elapsed > 7.0) {
                YMRestoreCancel();
            }
            return;
        } else {
            sYMRestoreSeekSettled = YES;
            sYMRestoreSeekSucceeded = NO;
        }
    } else {
        sYMRestoreSeekSettled = YES;
        sYMRestoreSeekSucceeded = YES;
    }

    BOOL pauseSettled = sYMRestorePausedConfirmed || sYMRestorePauseCalls >= 1;
    BOOL minimizeSettled = minimized || elapsed > 8.0;
    if (pauseSettled && minimizeSettled && sYMRestoreSeekSettled) {
        if (state == 3 && sYMRestorePauseCalls < 3) return; // one more pause before leaving it
        YMRestoreFinish();
        return;
    }
    if (elapsed > 9.5) {
        YMRestoreFinish();
    }
}

static void YMBeginRestoreFlow(void) {
    if (!sYMRestorePending) return;
    sYMRestorePending = NO;
    if (!IS_ENABLED(PersistMiniplayer)) return;
    if (sYMSessionHadPlayer || YMAnyPlayerPresent()) return;

    NSDictionary *state = YMLoadPersistedState(YES);
    if (!state) return;
    NSString *videoID = YMStringValue(state[@"videoID"]);
    if (!YMIsValidVideoID(videoID)) return;

    YMRestoreClearScratch();
    sYMRestoreVideoID = [videoID copy];
    sYMRestoreTargetTime = [state[@"time"] doubleValue];
    sYMRestoreDuration = [state[@"duration"] doubleValue];
    if (!isfinite(sYMRestoreTargetTime) || sYMRestoreTargetTime < 0) sYMRestoreTargetTime = 0;
    if (!isfinite(sYMRestoreDuration) || sYMRestoreDuration < 0) sYMRestoreDuration = 0;
    if (sYMRestoreDuration > 0 && sYMRestoreTargetTime > sYMRestoreDuration - 1.5) {
        sYMRestoreTargetTime = fmax(0, sYMRestoreDuration - 1.5);
    }
    sYMRestoreStartWall = CFAbsoluteTimeGetCurrent();
    sYMRestoreInProgress = YES;
    NSLog(@"[YouMod] miniplayer restore: opening %@ at %.1fs", sYMRestoreVideoID, (double)sYMRestoreTargetTime);

    YMRestoreDisableAnimations();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YMRestoreRestoreAnimations();
    });
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@", sYMRestoreVideoID]];
    UIApplication *application = [UIApplication sharedApplication];
    BOOL opened = NO;
    if (url && [application canOpenURL:url]) {
        opened = YES;
        [application openURL:url options:@{} completionHandler:^(BOOL success) {
            if (success) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (sYMRestoreInProgress && !sYMRestorePlayerSeen) YMRestoreFallbackOpen();
            });
        }];
    }
    if (!opened) YMRestoreFallbackOpen();

    YMRestoreStopTimer();
    sYMRestoreTimer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(__unused NSTimer *timer) {
        YMRestoreTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:sYMRestoreTimer forMode:NSRunLoopCommonModes];
}

static void YMPersistLaunchPollStop(void) {
    if (sYMLaunchTimer) {
        [sYMLaunchTimer invalidate];
        sYMLaunchTimer = nil;
    }
}

static void YMPersistLaunchPollTick(void) {
    if (!sYMRestoreScheduled) {
        YMPersistLaunchPollStop();
        return;
    }
    if (!IS_ENABLED(PersistMiniplayer)) {
        sYMRestoreScheduled = NO;
        YMPersistLaunchPollStop();
        return;
    }
    if (sYMSessionHadPlayer || sYMRestorePending || sYMRestoreInProgress) {
        sYMRestoreScheduled = NO;
        YMPersistLaunchPollStop();
        return;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;

    sYMLaunchPollTicks++;
    UIWindow *window = [YMHelpers keyWindow];
    BOOL uiReady = window != nil && window.rootViewController != nil && window.rootViewController.isViewLoaded;
    BOOL startupVisible = uiReady && YMStartupAnimationVisibleInController(window.rootViewController, 0);
    BOOL minWaitDone = sYMLaunchPollTicks >= kYMPersistLaunchPollMinTicks;
    BOOL timedOut = sYMLaunchPollTicks >= kYMPersistLaunchPollMaxTicks;
    if (!timedOut && (!uiReady || !minWaitDone || startupVisible)) return;

    sYMRestoreScheduled = NO;
    YMPersistLaunchPollStop();
    if (!uiReady) return;
    if (sYMSessionHadPlayer || YMAnyPlayerPresent()) return;
    if (!YMLoadPersistedState(YES)) return;

    sYMRestorePending = YES;
    YMBeginRestoreFlow();
}

static void YMPersistScheduleLaunchRestore(void) {
    sYMRestoreScheduled = YES;
    sYMLaunchPollTicks = 0;
    YMPersistLaunchPollStop();
    sYMLaunchTimer = [NSTimer timerWithTimeInterval:kYMPersistLaunchPollInterval repeats:YES block:^(__unused NSTimer *timer) {
        YMPersistLaunchPollTick();
    }];
    [[NSRunLoop mainRunLoop] addTimer:sYMLaunchTimer forMode:NSRunLoopCommonModes];
}

#pragma mark - Lifecycle

static void YMPersistScheduleClearIfNoPlayer(void) {
    NSInteger generation = ++sYMClearGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation != sYMClearGeneration) return;
        if (!IS_ENABLED(PersistMiniplayer)) return;
        if (sYMRestoreInProgress || sYMRestorePending) return;
        if (sYMAppLeaving || [UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
        if (YMAnyPlayerPresent()) return;
        YMClearPersistedState();
    });
}

static void YMPersistStartPeriodicTimerIfNeeded(void) {
    if (sYMPeriodicTimer) return;
    sYMPeriodicTimer = [NSTimer timerWithTimeInterval:2.5 repeats:YES block:^(__unused NSTimer *timer) {
        if (!IS_ENABLED(PersistMiniplayer)) return;
        if (sYMRestorePending || sYMRestoreInProgress) return;
        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
        YTPlayerViewController *player = YMResolvedActivePlayer(nil);
        if (player) {
            sYMMissingPlayerTicks = 0;
            YMSavePlayerState(player, nil, -1, 0, NO);
        } else if (sYMSessionHadPlayer) {
            // Player went away while the app is active: miniplayer closed / playback ended.
            sYMMissingPlayerTicks++;
            if (sYMMissingPlayerTicks >= 2) {
                sYMMissingPlayerTicks = 0;
                YMClearPersistedState();
            }
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:sYMPeriodicTimer forMode:NSRunLoopCommonModes];
}

static void YMPersistHandleBecomeActive(void) {
    sYMAppLeaving = NO;
    sYMMissingPlayerTicks = 0;
    if (sYMLaunchChecked) return;
    sYMLaunchChecked = YES;
    if (!IS_ENABLED(PersistMiniplayer)) {
        YMClearPersistedState();
        return;
    }
    YMPersistScheduleLaunchRestore();
}

static void YMPersistHandleLeaving(void) {
    YMRestoreShowExpandedWatch();
    YMRestoreRestoreAnimations();
    sYMAppLeaving = YES;
    if (sYMRestoreScheduled) {
        sYMRestoreScheduled = NO;
        YMPersistLaunchPollStop();
    }
    if (sYMRestorePending || sYMRestoreInProgress) {
        YMRestoreCancel();
        return;
    }
    if (!IS_ENABLED(PersistMiniplayer)) return;
    YMSavePlayerState(nil, nil, -1, 0, YES);
}

static void YMPersistHandlePlayerSet(YTWatchController *watchController, YTPlayerViewController *player) {
    if (watchController) sYMTrackedWatchController = watchController;
    if (player) {
        sYMTrackedPlayer = player;
        sYMSessionHadPlayer = YES;
        sYMPlayerStatusVisibility = 0;
        sYMMissingPlayerTicks = 0;
        sYMClearGeneration++;
        YMPersistStartPeriodicTimerIfNeeded();
        if (sYMRestoreInProgress) {
            NSString *currentID = YMVideoIDForPlayer(player);
            if (YMIsValidVideoID(currentID) && [currentID isEqualToString:sYMRestoreVideoID]) {
                @try { [player pause]; } @catch (id ex) {}
            }
        }
    } else {
        if (sYMTrackedPlayer) sYMTrackedPlayer = nil;
        sYMPlayerStatusVisibility = 0;
        if (sYMSessionHadPlayer && !sYMRestoreInProgress && !sYMRestorePending &&
            !sYMAppLeaving && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            YMPersistScheduleClearIfNoPlayer();
        }
    }
}

static void YMPersistHandleVideoActivated(YTPlayerViewController *player, id video, id data) {
    if (!player) return;
    sYMTrackedPlayer = player;
    sYMSessionHadPlayer = YES;
    sYMMissingPlayerTicks = 0;
    sYMClearGeneration++;
    YMPersistStartPeriodicTimerIfNeeded();
    if (sYMRestoreInProgress || sYMRestorePending) return;
    if (!IS_ENABLED(PersistMiniplayer)) return;
    if (!YMIsContentVideoObject(video)) return;
    NSString *videoID = nil;
    NSString *hinted = YMVideoIDFromObject(video, 0);
    if (YMIsValidVideoID(hinted)) videoID = hinted;
    if (!YMIsValidVideoID(videoID)) videoID = YMVideoIDFromPlaybackData(data);
    if (!YMIsValidVideoID(videoID)) videoID = YMVideoIDForPlayer(player);
    YMSavePlayerState(player, videoID, -1, 0, YES);
}

static void YMPersistHandleTimeTick(YTPlayerViewController *player, YTSingleVideoController *video, YTSingleVideoTime *time) {
    if (!player) return;
    if (!sYMTrackedPlayer) sYMTrackedPlayer = player;
    if (sYMRestoreInProgress || sYMRestorePending) return;
    if (!IS_ENABLED(PersistMiniplayer)) return;
    if (YMPlayerIsPlayingAd(player)) return;

    if (!YMIsContentVideoObject(video)) return;
    id singleVideo = YMSingleVideoFromObject(video);

    CGFloat elapsed = -1;
    @try {
        if (time && [time respondsToSelector:@selector(time)]) elapsed = time.time;
    } @catch (id ex) {}
    CGFloat duration = 0;
    @try {
        if (video && [video respondsToSelector:@selector(totalMediaTime)]) duration = [video totalMediaTime];
    } @catch (id ex) {}
    NSString *videoID = YMVideoIDFromObject(singleVideo, 0);
    if (!YMIsValidVideoID(videoID)) videoID = YMVideoIDForPlayer(player);
    YMSavePlayerState(player, videoID, elapsed, duration, NO);
}

#pragma mark - Hooks

%hook YTWatchLayerViewController
- (void)watchController:(YTWatchController *)watchController didSetPlayerViewController:(YTPlayerViewController *)playerViewController {
    %orig;
    sYMTrackedWatchLayer = self;
    YMPersistHandlePlayerSet(watchController, playerViewController);
    if (sYMRestoreInProgress) {
        if (playerViewController) { @try { [playerViewController pause]; } @catch (id ex) {} }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sYMRestoreInProgress) YMRestoreRequestMinimize();
        });
    }
}
- (void)willExpandWatchFlowWithAnimationStyle:(NSInteger)style {
    %orig;
    if (!sYMRestoreInProgress) return;
    sYMTrackedWatchLayer = self;
    YMRestoreHideExpandedWatch(self);
    YMRestoreRequestMinimize();
}
// The watch flow finished expanding: showSmallScreen works from here on.
- (void)didExpandWatchFlowWithGestureType:(int)gestureType {
    %orig;
    if (!sYMRestoreInProgress) return;
    sYMTrackedWatchLayer = self;
    YMRestoreHideExpandedWatch(self);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.02 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (sYMRestoreInProgress) YMRestoreRequestMinimize();
    });
}
%end

%hook YTPlaybackConfig
- (BOOL)startPlayback { return sYMRestoreInProgress ? NO : %orig; }
%end

%hook YTPlayerViewController
- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    YMPersistHandleVideoActivated(self, video, data);
}
// Suppress autoplay while restoring so the video never starts (no audio blip).
- (void)play {
    if (sYMRestoreInProgress) {
        NSLog(@"[YouMod] miniplayer restore: blocked autoplay play");
        return;
    }
    %orig;
}
- (void)singleVideo:(YTSingleVideoController *)video currentVideoTimeDidChange:(YTSingleVideoTime *)time {
    %orig;
    YMPersistHandleTimeTick(self, video, time);
}
- (void)potentiallyMutatedSingleVideo:(YTSingleVideoController *)video currentVideoTimeDidChange:(YTSingleVideoTime *)time {
    %orig;
    YMPersistHandleTimeTick(self, video, time);
}
%end

%hook YTSingleVideoController
- (void)playerStatusDidChange:(YTPlayerStatus *)playerStatus {
    %orig;
    int visibility = 0;
    @try {
        if (playerStatus) visibility = (int)playerStatus.visibility;
    } @catch (id ex) {}
    sYMPlayerStatusVisibility = visibility;
}
%end

#pragma mark - Constructor

static void YMPersistInstallObservers(void) {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
        YMPersistHandleBecomeActive();
    }];
    [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
        YMPersistHandleLeaving();
    }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
        YMPersistHandleLeaving();
    }];
    [center addObserverForName:UIApplicationWillTerminateNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
        YMPersistHandleLeaving();
    }];
    [center addObserverForName:UISceneWillDeactivateNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
        YMPersistHandleLeaving();
    }];
    [center addObserverForName:UISceneDidEnterBackgroundNotification object:nil queue:mainQueue usingBlock:^(__unused NSNotification *note) {
        YMPersistHandleLeaving();
    }];
}

%ctor {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        PersistMiniplayer: @YES
    }];
    %init;
    YMPersistInstallObservers();
}
