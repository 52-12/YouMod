#import "Headers.h"

// Hide the AI-generated "Summary" rows under videos in the feed.
// Targets (same as YTweaks): id.elements.inline_expander, the _ASDisplayView inside
// id.elements.inlin* elements, and the eml.expandable_metadata row container.

static NSString *const kYMAISummaryInlineExpanderId = @"id.elements.inline_expander";
static NSString *const kYMAISummaryMetadataRowId = @"eml.expandable_metadata";
static NSString *const kYMAISummaryInlineElementPrefix = @"id.elements.inlin";

static BOOL YMIsASDisplayView(UIView *view) {
    return [NSStringFromClass([view class]) isEqualToString:@"_ASDisplayView"];
}

static void YMCollectViewsWithIdentifierPrefix(UIView *root, NSString *prefix, NSInteger maxDepth, NSMutableArray<UIView *> *out) {
    if (!root || maxDepth <= 0) return;
    for (UIView *subview in root.subviews) {
        NSString *identifier = subview.accessibilityIdentifier;
        if (identifier.length && [identifier hasPrefix:prefix]) [out addObject:subview];
        YMCollectViewsWithIdentifierPrefix(subview, prefix, maxDepth - 1, out);
    }
}

static UIView *YMInlineInnerDisplayView(UIView *metadataRow) {
    NSMutableArray<UIView *> *inlineEls = [NSMutableArray array];
    YMCollectViewsWithIdentifierPrefix(metadataRow, kYMAISummaryInlineElementPrefix, 5, inlineEls);
    for (UIView *inlineEl in inlineEls) {
        for (UIView *subview in inlineEl.subviews) {
            if (YMIsASDisplayView(subview)) return subview;
        }
    }
    return nil;
}

static void YMRemoveViewIfAttached(UIView *view) {
    if (view.superview) [view removeFromSuperview];
}

static void YMHideAISummaryViewsInCell(UIView *cell) {
    if (!IS_ENABLED(HideAISummaries)) return;

    NSMutableArray<UIView *> *expanders = [NSMutableArray array];
    YMCollectViewsWithIdentifierPrefix(cell, kYMAISummaryInlineExpanderId, 8, expanders);
    for (UIView *view in expanders) YMRemoveViewIfAttached(view);

    NSMutableArray<UIView *> *metadataRows = [NSMutableArray array];
    YMCollectViewsWithIdentifierPrefix(cell, kYMAISummaryMetadataRowId, 8, metadataRows);
    for (UIView *row in metadataRows) {
        UIView *inner = YMInlineInnerDisplayView(row);
        if (inner) {
            YMRemoveViewIfAttached(inner);
        } else {
            for (UIView *subview in [row.subviews copy]) {
                if (YMIsASDisplayView(subview)) YMRemoveViewIfAttached(subview);
            }
        }
        YMRemoveViewIfAttached(row);
    }
}

%hook _ASCollectionViewCell
- (void)layoutSubviews {
    %orig;
    if (!IS_ENABLED(HideAISummaries)) return;
    __weak id weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (weakSelf) YMHideAISummaryViewsInCell((UIView *)weakSelf);
    });
}
%end
