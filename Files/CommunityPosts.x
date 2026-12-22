#import "Headers.h"

// Community post cards draw their rounded background as a rasterized layer image
// (AsyncDisplayKit layer.contents) in a dark gray (#282828). Replace that with a much
// darker solid color so the card blends better with the dark theme, and do it before
// the gray image can ever be shown (including while cells are recycled during scroll).

static UIColor *YMPostCardDarkColor(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithWhite:0.035 alpha:1.0]; });
    return color;
}

// True for the post card background views: the original_post view itself and the
// unnamed ASDisplayNode wrapper views around it (their subtree contains it).
static BOOL YMViewContainsPostBackground(UIView *view, int depth) {
    if (!view || depth < 0) return NO;
    if ([view.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) return YES;
    for (UIView *sub in view.subviews) {
        if (YMViewContainsPostBackground(sub, depth - 1)) return YES;
    }
    return NO;
}

static BOOL YMIsCommunityPostBackgroundView(UIView *view) {
    if (!view) return NO;
    if ([view.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) return YES;
    return YMViewContainsPostBackground(view, 4);
}

// Darken the background layers from this view up to (but not including) the outer
// backstage post container. Unconditionally assigns the dark color: AsyncDisplayKit may
// have reset layer.backgroundColor to nil before this runs.
static void YMDarkenChainFromView(UIView *view) {
    if (!view) return;
    CGColorRef dark = YMPostCardDarkColor().CGColor;
    UIView *cur = view;
    for (int depth = 0; cur && depth < 12; depth++) {
        @try {
            NSString *ident = cur.accessibilityIdentifier;
            CALayer *layer = cur.layer;
            if (layer.cornerRadius > 0.0 || layer.contents != nil) {
                if (layer.contents != nil) layer.contents = nil;
                layer.backgroundColor = dark;
            }
            if ([ident isEqualToString:@"id.ui.backstage.post"]) break;
        } @catch (id ex) {}
        cur = cur.superview;
    }
}

static void YMDarkenCommunityPostView(UIView *postView) {
    YMDarkenChainFromView(postView);
}

static void YMDarkenCommunityPostsInView(UIView *root) {
    if (!IS_ENABLED(DarkCommunityPosts) || !root) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count && visited++ < 900) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) {
            YMDarkenCommunityPostView(v);
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

// Called when a view is attached/moved: if it is a community post background wrapper
// (or contains one), darken its background chain right away.
static void YMDarkenIfCommunityPostWrapper(UIView *view) {
    if (!IS_ENABLED(DarkCommunityPosts) || !view) return;
    UIView *cur = view;
    for (int depth = 0; cur && depth < 12; depth++) {
        @try {
            if (YMIsCommunityPostBackgroundView(cur)) {
                YMDarkenChainFromView(cur);
                return;
            }
        } @catch (id ex) {}
        cur = cur.superview;
    }
}

// AsyncDisplayKit re-rasterizes the gray rounded background into layer.contents after
// layout; block that image for community post background layers so the gray never shows
// (not even for one frame while scrolling).
%hook CALayer
- (void)setContents:(id)contents {
    if (contents != nil && IS_ENABLED(DarkCommunityPosts) && self.cornerRadius > 0.0) {
        @try {
            id delegate = self.delegate;
            if ([delegate isKindOfClass:UIView.class] && YMIsCommunityPostBackgroundView((UIView *)delegate)) {
                %orig(nil);
                self.backgroundColor = YMPostCardDarkColor().CGColor;
                return;
            }
        } @catch (id ex) {}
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

// Catch post background wrappers as soon as they enter the hierarchy/window.
%hook _ASDisplayView
- (void)didMoveToSuperview {
    %orig;
    YMDarkenIfCommunityPostWrapper((UIView *)self);
}
- (void)didMoveToWindow {
    %orig;
    YMDarkenIfCommunityPostWrapper((UIView *)self);
}
%end
