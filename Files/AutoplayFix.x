#import "Headers.h"

// Feed inline previews (videos that start playing by themselves while scrolling the feed)
// live in YouTube's fusion config. Turning both flags off stops feed autoplay when the
// user has disabled autoplay in YouMod.
static BOOL YMForceAutoplayOff(void) {
    return IS_ENABLED(HideAutoPlayToggle) || IS_ENABLED(StopAutoplayVideo);
}

%hook YTIFusionConfig
- (BOOL)enableInlineMuted { return YMForceAutoplayOff() ? NO : %orig; }
- (BOOL)enableInlinePlayback { return YMForceAutoplayOff() ? NO : %orig; }
%end
