//
//  RelativeTouchHandler.m
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "RelativeTouchHandler.h"

#include <Limelight.h>

#if DEBUG_SCROLL_LOG
void ScrollDbg(NSString *fmt, ...) {
    NSString *msg = nil;
    va_list args;
    va_start(args, fmt);
    msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"scroll_debug.log"];
    FILE *f = fopen([path fileSystemRepresentation], "a");
    if (f) {
        fprintf(f, "%.3f [DBG] %s\n", [NSDate date].timeIntervalSinceReferenceDate, msg.UTF8String);
        fclose(f);
    }
}
#endif

static const int REFERENCE_WIDTH = 1280;
static const int REFERENCE_HEIGHT = 720;

@implementation RelativeTouchHandler {
    CGPoint touchLocation, originalLocation;
    BOOL touchMoved;
    BOOL isDragging;
    UIImageView* scrollIndicator;
    NSTimer* dragTimer;
    short scrollDirKey;              // 0 = none, else arrow keycode (0x25..0x28)
    BOOL scrollSwiped;
    NSTimer* scrollRepeatTimer;
    NSTimeInterval scrollRepeatInterval;
    CGFloat scrollStartAccumX;
    CGFloat scrollStartAccumY;
    CGFloat scrollOppositeAccum;
    dispatch_queue_t arrowQueue;
    NSUInteger peakTouchCount;
    UIView* view;
}

- (id)initWithView:(StreamView*)view {
    self = [self init];
    self->view = view;
    arrowQueue = dispatch_queue_create("scroll.arrow.queue", DISPATCH_QUEUE_SERIAL);
    
#if TARGET_OS_TV
    _remotePressRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(remoteButtonPressed:)];
    _remotePressRecognizer.allowedPressTypes = @[@(UIPressTypeSelect)];

    _remoteLongPressRecognizer = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(remoteButtonLongPressed:)];
    _remoteLongPressRecognizer.allowedPressTypes = @[@(UIPressTypeSelect)];

    [self->view addGestureRecognizer:_remotePressRecognizer];
    [self->view addGestureRecognizer:_remoteLongPressRecognizer];
#endif
    
    return self;
}

- (void)ensureScrollIndicator {
    if (scrollIndicator != nil) {
        return;
    }
    UIImageSymbolConfiguration* cfg = [UIImageSymbolConfiguration configurationWithPointSize:56 weight:UIImageSymbolWeightBold];
    // Four-direction indicator: horizontal swipes navigate rows too.
    UIImage* img = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right" withConfiguration:cfg];
    if (img == nil) {
        img = [UIImage systemImageNamed:@"arrow.up.arrow.down" withConfiguration:cfg];
    }
    scrollIndicator = [[UIImageView alloc] initWithImage:img];
    scrollIndicator.tintColor = [UIColor whiteColor];
    scrollIndicator.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.6];
    scrollIndicator.layer.cornerRadius = 24.0;
    scrollIndicator.clipsToBounds = YES;
    CGFloat size = 120.0;
    // The Metal video view is a sibling above StreamView, so add the badge to
    // the parent view and bring it to the front.
    UIView* host = view.superview ?: view;
    scrollIndicator.frame = CGRectMake((host.bounds.size.width - size) / 2.0, 140.0, size, size);
    scrollIndicator.alpha = 0.0;
    scrollIndicator.userInteractionEnabled = NO;
    scrollIndicator.contentMode = UIViewContentModeCenter;
    [host addSubview:scrollIndicator];
    [host bringSubviewToFront:scrollIndicator];
}

- (void)showScrollIndicator {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureScrollIndicator];
        [UIView animateWithDuration:0.1 animations:^{ self->scrollIndicator.alpha = 1.0; }];
    });
}

- (void)hideScrollIndicator {
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.2 animations:^{ self->scrollIndicator.alpha = 0.0; }];
    });
}

- (BOOL)isConfirmedMove:(CGPoint)currentPoint from:(CGPoint)originalPoint {
    // Movements of greater than 5 pixels are considered confirmed
    return hypotf(originalPoint.x - currentPoint.x, originalPoint.y - currentPoint.y) >= 5;
}

- (void)onDragStart:(NSTimer*)timer {
    if (self.scrollModifierHeld) {
        return;
    }
    if (!touchMoved && !isDragging){
        isDragging = true;
        LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_LEFT);
    }
}

- (void)sendArrowTap:(short)keyCode {
    dispatch_async(arrowQueue, ^{
        LiSendKeyboardEvent(0x8000 | keyCode, KEY_ACTION_DOWN, 0);
        usleep(30 * 1000);
        LiSendKeyboardEvent(0x8000 | keyCode, KEY_ACTION_UP, 0);
    });
}

- (void)stopScrollKey {
    if (scrollRepeatTimer != nil) {
        [scrollRepeatTimer invalidate];
        scrollRepeatTimer = nil;
    }
    scrollDirKey = 0;
    scrollOppositeAccum = 0;
    scrollStartAccumX = 0;
    scrollStartAccumY = 0;
}

- (void)scrollRepeatFired:(NSTimer*)timer {
    if (scrollDirKey == 0) {
        return;
    }
    [self sendArrowTap:scrollDirKey];
    // Key repeat accelerates the longer the arrow is held.
    scrollRepeatInterval = MAX(0.05, scrollRepeatInterval * 0.85);
    scrollRepeatTimer = [NSTimer scheduledTimerWithTimeInterval:scrollRepeatInterval
                                                        target:self
                                                      selector:@selector(scrollRepeatFired:)
                                                      userInfo:nil
                                                       repeats:NO];
}

- (void)startScrollKey:(short)keyCode {
    if (scrollDirKey == keyCode) {
        return;
    }
#if DEBUG_SCROLL_LOG
    ScrollDbg(@"arrow start 0x%x", keyCode);
#endif
    [self stopScrollKey];
    scrollDirKey = keyCode;
    [self sendArrowTap:keyCode];
    // Like a held arrow key: first repeat after a short delay, then faster.
    scrollRepeatInterval = 0.28;
    scrollRepeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                        target:self
                                                      selector:@selector(scrollRepeatFired:)
                                                      userInfo:nil
                                                       repeats:NO];
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
#if DEBUG_SCROLL_LOG
    ScrollDbg(@"touchesBegan n=%lu scroll=%d", (unsigned long)[[event allTouches] count], self.scrollModifierHeld);
#endif
    touchMoved = false;
    scrollSwiped = NO;
    [self stopScrollKey];
    peakTouchCount = [[event allTouches] count];
    if ([[event allTouches] count] == 1) {
        UITouch *touch = [[event allTouches] anyObject];
        originalLocation = touchLocation = [touch locationInView:view];
        if (!isDragging && !self.scrollModifierHeld) {
            dragTimer = [NSTimer scheduledTimerWithTimeInterval:0.650
                                                     target:self
                                                   selector:@selector(onDragStart:)
                                                   userInfo:nil
                                                    repeats:NO];
        }
    }
    else if ([[event allTouches] count] == 2) {
        CGPoint firstLocation = [[[[event allTouches] allObjects] objectAtIndex:0] locationInView:view];
        CGPoint secondLocation = [[[[event allTouches] allObjects] objectAtIndex:1] locationInView:view];
        
        originalLocation = touchLocation = CGPointMake((firstLocation.x + secondLocation.x) / 2, (firstLocation.y + secondLocation.y) / 2);
    }
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    if ([[event allTouches] count] == 1) {
        UITouch *touch = [[event allTouches] anyObject];
        CGPoint currentLocation = [touch locationInView:view];
        
        if (self.scrollModifierHeld) {
            // Scroll mode: behave like a held arrow key. The swipe direction
            // picks the arrow (inverted scroll: finger up = Up arrow, etc.).
            // The arrow is held and repeats faster the longer it runs; the
            // user releases by lifting the finger.
            CGFloat dx = currentLocation.x - touchLocation.x;
            CGFloat dy = currentLocation.y - touchLocation.y;
            touchLocation = currentLocation;

            if (scrollDirKey == 0) {
                scrollStartAccumX += dx;
                scrollStartAccumY += dy;
                BOOL horizontal = fabs(scrollStartAccumX) > fabs(scrollStartAccumY);
                CGFloat along = horizontal ? scrollStartAccumX : scrollStartAccumY;
                if (fabs(along) >= 25.0) {
                    short key;
                    if (horizontal) {
                        key = along < 0 ? 0x25 : 0x27; // left : right
                    } else {
                        key = along < 0 ? 0x26 : 0x28; // up : down
                    }
                    scrollSwiped = YES;
                    [self startScrollKey:key];
                }
            } else {
                BOOL horizontal = (scrollDirKey == 0x25 || scrollDirKey == 0x27);
                CGFloat along = horizontal ? dx : dy;
                // Direction in which the finger moves for the current arrow.
                BOOL towardNegative = (scrollDirKey == 0x26 || scrollDirKey == 0x25);
                BOOL sameDirection = towardNegative ? (along <= 0) : (along >= 0);
                if (sameDirection) {
                    scrollOppositeAccum = 0;
                } else {
                    scrollOppositeAccum += along;
                    if (fabs(scrollOppositeAccum) >= 30.0) {
                        short key;
                        if (horizontal) {
                            key = along < 0 ? 0x25 : 0x27;
                        } else {
                            key = along < 0 ? 0x26 : 0x28;
                        }
                        [self startScrollKey:key];
                    }
                }
            }
            touchMoved = YES;
            [dragTimer invalidate];
            dragTimer = nil;
            return;
        }
        
        if (touchLocation.x != currentLocation.x ||
            touchLocation.y != currentLocation.y)
        {
            int deltaX = (currentLocation.x - touchLocation.x) * (REFERENCE_WIDTH / view.bounds.size.width);
            int deltaY = (currentLocation.y - touchLocation.y) * (REFERENCE_HEIGHT / view.bounds.size.height);
            
            if (deltaX != 0 || deltaY != 0) {
                LiSendMouseMoveEvent(deltaX, deltaY);
                touchLocation = currentLocation;
                
                // If we've moved far enough to confirm this wasn't just human/machine error,
                // mark it as such.
                if ([self isConfirmedMove:touchLocation from:originalLocation]) {
                    touchMoved = true;
                }
            }
        }
    } else if ([[event allTouches] count] == 2) {
        CGPoint firstLocation = [[[[event allTouches] allObjects] objectAtIndex:0] locationInView:view];
        CGPoint secondLocation = [[[[event allTouches] allObjects] objectAtIndex:1] locationInView:view];
        
        CGPoint avgLocation = CGPointMake((firstLocation.x + secondLocation.x) / 2, (firstLocation.y + secondLocation.y) / 2);
        if (touchLocation.y != avgLocation.y) {
            LiSendHighResScrollEvent((avgLocation.y - touchLocation.y) * 10);
        }

        // If we've moved far enough to confirm this wasn't just human/machine error,
        // mark it as such.
        if ([self isConfirmedMove:firstLocation from:originalLocation]) {
            touchMoved = true;
        }
        
        touchLocation = avgLocation;
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [dragTimer invalidate];
    dragTimer = nil;
    if (self.scrollModifierHeld) {
#if DEBUG_SCROLL_LOG
        ScrollDbg(@"touchesEnded scroll=1 swiped=%d peak=%lu", scrollSwiped, (unsigned long)peakTouchCount);
#endif
        [self stopScrollKey];
        if (isDragging) {
            isDragging = false;
            LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
        } else if (!scrollSwiped && peakTouchCount == 1) {
            // Tap without swipe in scroll mode = Select (Enter key).
            [self sendArrowTap:0x0d];
        }
        return;
    }
    if (isDragging) {
        isDragging = false;
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
    } else if (!touchMoved) {
        if (peakTouchCount == 2) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                Log(LOG_D, @"Sending right mouse button press");
                
                LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_RIGHT);
                
                // Wait 100 ms to simulate a real button press
                usleep(100 * 1000);
                
                LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
            });
        } else if (peakTouchCount == 1) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
                if (!self->isDragging){
                    Log(LOG_D, @"Sending left mouse button press");
                    
                    LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_LEFT);
                    
                    // Wait 100 ms to simulate a real button press
                    usleep(100 * 1000);
                }
                self->isDragging = false;
                LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
            });
        }
    }
    
    // We we're moving from 2+ touches to 1. Synchronize the current position
    // of the active finger so we don't jump unexpectedly on the next touchesMoved
    // callback when finger 1 switches on us.
    if ([[event allTouches] count] - [touches count] == 1) {
        NSMutableSet *activeSet = [[NSMutableSet alloc] initWithCapacity:[[event allTouches] count]];
        [activeSet unionSet:[event allTouches]];
        [activeSet minusSet:touches];
        touchLocation = [[activeSet anyObject] locationInView:view];
        
        // Mark this touch as moved so we don't send a left mouse click if the user
        // right clicks without moving their other finger.
        touchMoved = true;
    }
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [dragTimer invalidate];
    dragTimer = nil;
    [self stopScrollKey];
    if (isDragging) {
        isDragging = false;
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
    }
    peakTouchCount = 0;
}

#if TARGET_OS_TV
- (void)setScrollModeActive:(BOOL)active {
    // While scrolling, a resting finger on the remote touch surface makes
    // tvOS emit a Select press (and a long-press Select). Those would send a
    // left click / a held left button to the host, which makes Zwift stop
    // scrolling and jump to another tile, so disable them in scroll mode.
    // A tap on the touch surface arrives as a Select press (not as a touch),
    // so the tap recognizer must stay active in scroll mode: tap = Select.
    _remotePressRecognizer.enabled = YES;
    // Long-press Select (resting finger) would hold the left button, keep it off.
    _remoteLongPressRecognizer.enabled = !active;
    [self stopScrollKey];
    if (active) {
        [dragTimer invalidate];
        dragTimer = nil;
        if (isDragging) {
            isDragging = false;
            LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
        }
    }
}

- (void)remoteButtonPressed:(id)sender {
#if DEBUG_SCROLL_LOG
    ScrollDbg(@"select tap (remoteButtonPressed) scroll=%d", self.scrollModifierHeld);
#endif
    if (self.scrollModifierHeld) {
        // In scroll mode a tap selects the focused item: send Enter.
        [self sendArrowTap:0x0d];
        return;
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        Log(LOG_D, @"Sending left mouse button press");
        
        // Mark this as touchMoved to avoid a duplicate press on touch up
        self->touchMoved = true;
        
        LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_LEFT);
        
        // Wait 100 ms to simulate a real button press
        usleep(100 * 1000);
            
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
    });
}
- (void)remoteButtonLongPressed:(id)sender {
#if DEBUG_SCROLL_LOG
    ScrollDbg(@"select longpress scroll=%d", self.scrollModifierHeld);
#endif
    if (self.scrollModifierHeld) {
        return;
    }
    Log(LOG_D, @"Holding left mouse button");
    
    isDragging = true;
    LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_LEFT);
}
#endif

@end
