#import "Headers.h"

// Community post cards draw their rounded background as a rasterized layer image
// (AsyncDisplayKit layer.contents) in a dark gray (#282828). Replace that with a much
// darker solid color so the card blends better with the dark theme.

static UIColor *YMPostCardDarkColor(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithWhite:0.035 alpha:1.0]; });
    return color;
}

static void YMDarkenCommunityPostView(UIView *postView) {
    if (!postView) return;
    CGColorRef dark = YMPostCardDarkColor().CGColor;
    UIView *cur = postView;
    for (int depth = 0; cur && depth < 8; depth++) {
        NSString *ident = cur.accessibilityIdentifier;
        if ([ident isEqualToString:@"id.ui.backstage.post"]) break;
        CALayer *layer = cur.layer;
        if (layer.cornerRadius > 0.0 || layer.contents != nil) {
            if (layer.contents != nil) layer.contents = nil;
            layer.backgroundColor = dark;
        }
        cur = cur.superview;
    }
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

// Catch the post view as it enters the window (before the cell's next layout pass).
%hook _ASDisplayView
- (void)didMoveToWindow {
    %orig;
    if (!IS_ENABLED(DarkCommunityPosts)) return;
    UIView *cur = (UIView *)self;
    for (int depth = 0; cur && depth < 12; depth++) {
        @try {
            if ([cur.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) {
                YMDarkenCommunityPostView(cur);
                break;
            }
        } @catch (id ex) {}
        cur = cur.superview;
    }
}
%end
