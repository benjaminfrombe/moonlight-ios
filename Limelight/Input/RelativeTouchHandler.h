//
//  RelativeTouchHandler.h
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "StreamView.h"

#ifndef DEBUG_SCROLL_LOG
#define DEBUG_SCROLL_LOG 0
#endif

#if DEBUG_SCROLL_LOG
void ScrollDbg(NSString *fmt, ...);
#endif

NS_ASSUME_NONNULL_BEGIN


@interface RelativeTouchHandler : UIResponder

#if TARGET_OS_TV
@property (nonatomic) UIGestureRecognizer* remotePressRecognizer;
@property (nonatomic) UIGestureRecognizer* remoteLongPressRecognizer;
@property (nonatomic) BOOL scrollModifierHeld;
// Enable/disable scroll mode: suppresses Select clicks/long-press drags and
// the tap-drag timer so a resting finger never sends mouse buttons to Zwift.
-(void)setScrollModeActive:(BOOL)active;
#endif

-(void)showScrollIndicator;
-(void)hideScrollIndicator;
-(id)initWithView:(StreamView*)view;

@end

NS_ASSUME_NONNULL_END
