#import "Headers.h"

// Community post cards draw their gray card background on the `original_post` layer
// (and its wrapper chain). AsyncDisplayKit resets layer.backgroundColor back to nil
// after layout, which exposes the gray default again. Darken exactly the original_post
// layer + its wrapper chain, remember those layers, and force the dark color whenever
// the system tries to reset/replace their background or gray rasterized contents.
// Content layers, poll option layers and shelf items are never touched.

static NSHashTable<CALayer *> *sYMPostLayerTable(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

static UIColor *YMPostCardDarkColor(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithWhite:0.035 alpha:1.0]; });
    return color;
}

static BOOL YMLayerIsDark(CGColorRef cg) {
    if (!cg) return NO;
    UIColor *color = [UIColor colorWithCGColor:cg];
    if (!color) return NO;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return NO;
    return a > 0.9 && r < 0.08 && g < 0.08 && b < 0.08;
}

static void YMMarkPostLayer(CALayer *layer) {
    if (!layer) return;
    [sYMPostLayerTable() addObject:layer];
    if (!YMLayerIsDark(layer.backgroundColor)) layer.backgroundColor = YMPostCardDarkColor().CGColor;
    if (layer.contents != nil) layer.contents = nil;
}

// Darkens the post card layer chain: original_post view layer and the wrapper views
// between it and id.ui.backstage.post (the outer post container).
static void YMDarkenCommunityPostView(UIView *postView) {
    if (!postView) return;
    UIView *cur = postView;
    for (int depth = 0; cur && depth < 8; depth++) {
        @try {
            NSString *ident = cur.accessibilityIdentifier;
            CALayer *layer = cur.layer;
            if ([ident isEqualToString:@"id.ui.backstage.original_post"]) {
                YMMarkPostLayer(layer);
            } else if (layer.cornerRadius > 0.0 || layer.contents != nil) {
                // anonymous wrapper nodes around original_post
                YMMarkPostLayer(layer);
            }
            if ([ident isEqualToString:@"id.ui.backstage.post"]) break;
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
                return;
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

%hook CALayer
- (void)setBackgroundColor:(CGColorRef)color {
    if (IS_ENABLED(DarkCommunityPosts) && [sYMPostLayerTable() containsObject:self] && !YMLayerIsDark(color)) {
        %orig(YMPostCardDarkColor().CGColor);
        return;
    }
    %orig(color);
}
- (void)setContents:(id)contents {
    if (contents != nil && IS_ENABLED(DarkCommunityPosts) && [sYMPostLayerTable() containsObject:self]) {
        %orig(nil);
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
