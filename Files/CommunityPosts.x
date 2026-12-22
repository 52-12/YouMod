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
            if (!CGColorEqualToColor(layer.backgroundColor, dark)) layer.backgroundColor = dark;
        }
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
        if ([v.accessibilityIdentifier isEqualToString:@"id.ui.backstage.original_post"]) {
            YMDarkenCommunityPostView(v);
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

%hook _ASCollectionViewCell
- (void)layoutSubviews {
    %orig;
    if (!IS_ENABLED(DarkCommunityPosts)) return;
    __weak UIView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!weakSelf) return;
        YMDarkenCommunityPostsInView((UIView *)weakSelf);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakSelf) YMDarkenCommunityPostsInView((UIView *)weakSelf);
        });
    });
}
%end
