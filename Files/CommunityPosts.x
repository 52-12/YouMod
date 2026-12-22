#import "Headers.h"

// Community posts draw their gray card background as a rasterized image in the layers
// from id.ui.backstage.original_post up to id.ui.backstage.post. Darken exactly those
// wrapper layers (leaving poll option / content layers untouched) and remember them so
// AsyncDisplayKit cannot re-apply the gray background image later.

static NSHashTable<CALayer *> *sYMPostBackgroundLayers = nil;

static UIColor *YMPostCardDarkColor(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithWhite:0.035 alpha:1.0]; });
    return color;
}

static void YMDarkenCommunityPostView(UIView *postView) {
    if (!postView) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ sYMPostBackgroundLayers = [NSHashTable weakObjectsHashTable]; });
    CGColorRef dark = YMPostCardDarkColor().CGColor;
    UIView *cur = postView;
    for (int depth = 0; cur && depth < 8; depth++) {
        @try {
            NSString *ident = cur.accessibilityIdentifier;
            if ([ident isEqualToString:@"id.ui.backstage.post"]) break;
            CALayer *layer = cur.layer;
            if (layer.cornerRadius > 0.0 || layer.contents != nil) {
                [sYMPostBackgroundLayers addObject:layer];
                if (layer.contents != nil) layer.contents = nil;
                layer.backgroundColor = dark;
            }
        } @catch (id ex) {}
        cur = cur.superview;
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
                YMDarkenCommunityPostView(v);
            }
        } @catch (id ex) {}
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

static void YMDarkenIfPostView(UIView *view) {
    if (!IS_ENABLED(DarkCommunityPosts) || !view) return;
    UIView *cur = view;
    for (int depth = 0; cur && depth < 12; depth++) {
        @try {
            if ([cur.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) {
                YMDarkenCommunityPostView(cur);
                return;
            }
        } @catch (id ex) {}
        cur = cur.superview;
    }
}

// Block the rasterized gray background image from being re-applied to those layers.
%hook CALayer
- (void)setContents:(id)contents {
    if (contents != nil && IS_ENABLED(DarkCommunityPosts) && sYMPostBackgroundLayers != nil && [sYMPostBackgroundLayers containsObject:self]) {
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
    YMDarkenCommunityPostsInView((UIView *)self);
}
%end

%hook _ASDisplayView
- (void)didMoveToWindow {
    %orig;
    YMDarkenIfPostView((UIView *)self);
}
%end
