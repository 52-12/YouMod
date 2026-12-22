#import "Headers.h"

// Community post cards draw their rounded background as rasterized layer contents
// (dark gray #282828) on a background branch that sits under id.ui.backstage.post as a
// sibling of id.ui.backstage.original_post. Replace that with a much darker solid color
// before the gray image can ever be applied.

static UIColor *YMPostCardDarkColor(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithWhite:0.035 alpha:1.0]; });
    return color;
}

static BOOL YMViewContainsOriginalPost(UIView *view, int depth) {
    if (!view || depth < 0) return NO;
    if ([view.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) return YES;
    for (UIView *sub in view.subviews) {
        if (YMViewContainsOriginalPost(sub, depth - 1)) return YES;
    }
    return NO;
}

// Background-branch views live under id.ui.backstage.post but are not inside original_post.
static BOOL YMViewIsPostBackgroundSibling(UIView *view) {
    UIView *cur = view.superview;
    for (int depth = 0; cur && depth < 12; depth++) {
        NSString *ident = cur.accessibilityIdentifier;
        if ([ident isEqualToString:@"id.ui.backstage.original_post"]) return NO;
        if ([ident isEqualToString:@"id.ui.backstage.post"]) return YES;
        cur = cur.superview;
    }
    return NO;
}

static BOOL YMIsCommunityPostBackgroundView(UIView *view) {
    if (!view) return NO;
    NSString *ident = view.accessibilityIdentifier;
    if ([ident isEqualToString:@"id.ui.backstage.original_post"]) return YES;
    if ([ident isEqualToString:@"id.ui.backstage.post"]) return YES;
    if (YMViewContainsOriginalPost(view, 10)) return YES;
    return YMViewIsPostBackgroundSibling(view);
}

// A layer is a community-post background layer when its delegate view belongs to the
// post background branch. Plain sublayers with no delegate (e.g. the corner-rounded
// backing CALayer) are matched through their superlayer's delegate.
static BOOL YMLayerIsCommunityPostBackground(CALayer *layer) {
    if (!layer) return NO;
    id delegate = nil;
    @try { delegate = layer.delegate; } @catch (id ex) {}
    if ([delegate isKindOfClass:UIView.class]) {
        return YMIsCommunityPostBackgroundView((UIView *)delegate);
    }
    if (delegate == nil) {
        CALayer *sup = nil;
        @try { sup = layer.superlayer; } @catch (id ex) {}
        for (int depth = 0; sup && depth < 4; depth++) {
            id supDelegate = nil;
            @try { supDelegate = sup.delegate; } @catch (id ex) {}
            if ([supDelegate isKindOfClass:UIView.class] && YMIsCommunityPostBackgroundView((UIView *)supDelegate)) return YES;
            @try { sup = sup.superlayer; } @catch (id ex) { break; }
        }
    }
    return NO;
}

static void YMDarkenLayer(CALayer *layer) {
    if (!layer) return;
    @try {
        if (YMLayerIsCommunityPostBackground(layer)) {
            if (layer.contents != nil) layer.contents = nil;
            layer.backgroundColor = YMPostCardDarkColor().CGColor;
        }
    } @catch (id ex) {}
}

// Walk the layer tree (view layers + sublayers) of a post container and darken every
// background layer belonging to the community post.
static void YMDarkenLayerTree(CALayer *layer, int depth, NSUInteger *visited) {
    if (!layer || depth > 8 || *visited > 1200) return;
    (*visited)++;
    YMDarkenLayer(layer);
    NSArray<CALayer *> *subs = nil;
    @try { subs = layer.sublayers; } @catch (id ex) {}
    for (CALayer *sub in subs) {
        if (*visited > 1200) break;
        YMDarkenLayer(sub);   // catches delegate-nil background sublayers too
        YMDarkenLayerTree(sub, depth + 1, visited);
    }
}

static void YMDarkenCommunityPostsInView(UIView *root) {
    if (!IS_ENABLED(DarkCommunityPosts) || !root) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count && visited++ < 900) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        @try {
            if ([v.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) {
                NSUInteger layerVisited = 0;
                YMDarkenLayerTree(root.layer, 0, &layerVisited);
                return;
            }
        } @catch (id ex) {}
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

static void YMDarkenNearestPostContainer(UIView *view) {
    if (!IS_ENABLED(DarkCommunityPosts) || !view) return;
    UIView *cur = view;
    for (int depth = 0; cur && depth < 12; depth++) {
        @try {
            if ([cur.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"] ||
                [cur.accessibilityIdentifier isEqualToString:@"id.ui.backstage.post"]) {
                NSUInteger visited = 0;
                YMDarkenLayerTree(cur.layer, 0, &visited);
                return;
            }
        } @catch (id ex) {}
        cur = cur.superview;
    }
}

// Block AsyncDisplayKit from ever applying the rasterized gray background image.
%hook CALayer
- (void)setContents:(id)contents {
    if (contents != nil && IS_ENABLED(DarkCommunityPosts) && YMLayerIsCommunityPostBackground(self)) {
        %orig(nil);
        self.backgroundColor = YMPostCardDarkColor().CGColor;
        return;
    }
    %orig(contents);
}
%end

%hook _ASCollectionViewCell
- (void)layoutSubviews {
    %orig;
    if (!IS_ENABLED(DarkCommunityPosts)) return;
    // Apply synchronously during layout so the card is dark on its very first frame.
    YMDarkenCommunityPostsInView((UIView *)self);
}
%end

%hook _ASDisplayView
- (void)didMoveToSuperview {
    %orig;
    YMDarkenNearestPostContainer((UIView *)self);
}
- (void)didMoveToWindow {
    %orig;
    YMDarkenNearestPostContainer((UIView *)self);
}
%end
