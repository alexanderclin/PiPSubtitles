#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, PiPCaptionSelection) {
    PiPCaptionSelectionUnknown,
    PiPCaptionSelectionOff,
    PiPCaptionSelectionOn,
};

static inline PiPCaptionSelection PiPCaptionSelectionAfterUpdate(PiPCaptionSelection previous,
    PiPCaptionSelection reported, BOOL sameVideo, BOOL foreground) {
    // Backgrounding can detach the inline caption controller and clear its selection.
    if (sameVideo && previous != PiPCaptionSelectionUnknown &&
        (!foreground || reported == PiPCaptionSelectionUnknown)) return previous;
    return reported;
}
