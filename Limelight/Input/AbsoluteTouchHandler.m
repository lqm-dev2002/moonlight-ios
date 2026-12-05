//
//  AbsoluteTouchHandler.m
//  Moonlight
//
//  Created by Cameron Gutman on 11/1/20.
//  Copyright © 2020 Moonlight Game Streaming Project. All rights reserved.
//

#import "AbsoluteTouchHandler.h"

#import <QuartzCore/QuartzCore.h>
#include <Limelight.h>

// How long the fingers must be stationary to start a right click
#define LONG_PRESS_ACTIVATION_DELAY 0.650f

// How far the finger can move before it cancels a right click
#define LONG_PRESS_ACTIVATION_DELTA 0.01f

// How long the double tap deadzone stays in effect between touch up and touch down
#define DOUBLE_TAP_DEAD_ZONE_DELAY 0.250f

// How far the finger can move before it can override the double tap deadzone
#define DOUBLE_TAP_DEAD_ZONE_DELTA 0.025f

// How long the left button is held back after the first finger lands, so a
// second finger can turn the gesture into a scroll without clicking first
#define LEFT_PRESS_DELAY 0.100f

// How long the button stays down for a tap that ends before LEFT_PRESS_DELAY
#define TAP_RELEASE_DELAY 0.050f

// How far (in points) two fingers must travel together before we start scrolling
#define SCROLL_ACTIVATION_DISTANCE 8.0f

// Wheel notches sent when two fingers travel the full height of the stream view.
// Raise this to scroll faster.
#define SCROLL_NOTCHES_PER_SCREEN 12

// One wheel notch in high resolution scroll units (WHEEL_DELTA on Windows)
#define SCROLL_UNITS_PER_NOTCH 120

// Above this zoom scale, two fingers pan the zoomed picture instead of scrolling
#define ZOOMED_IN_SCALE 1.01f

// How much of its speed a flicked scroll keeps each millisecond (the rate UIScrollView uses).
// Raise this toward 1 to coast further.
#define MOMENTUM_DECAY_PER_MS 0.998f

// Finger speeds in points per second: the slowest flick that coasts, the fastest
// we coast at, and where coasting comes to an end
#define MOMENTUM_MIN_START_SPEED 150.0f
#define MOMENTUM_MAX_SPEED 6000.0f
#define MOMENTUM_STOP_SPEED 30.0f

// A touch that lands while coasting faster than this only stops the scroll, without clicking
#define MOMENTUM_CATCH_SPEED 100.0f

// Fingers that rest this long before lifting don't leave the scroll coasting
#define MOMENTUM_MAX_REST 0.100

// How long the second finger may stay down after the first one lifts
#define MOMENTUM_MAX_LIFT_GAP 0.150

// Longest step a single frame may advance the coasting scroll, in case frames stall
#define MOMENTUM_MAX_FRAME_TIME 0.050

// Weight of the newest sample when estimating finger speed
#define VELOCITY_SMOOTHING 0.75f

@implementation AbsoluteTouchHandler {
    StreamView* view;

    NSTimer* longPressTimer;
    NSTimer* leftPressTimer;
    NSTimer* tapReleaseTimer;
    UITouch* lastTouchDown;
    CGPoint lastTouchDownLocation;
    CGPoint latestTouchLocation;
    UITouch* lastTouchUp;
    CGPoint lastTouchUpLocation;

    // Set from the moment a second finger lands until every finger is lifted.
    // A touch that stops a coasting scroll sets it too, so that it never clicks.
    BOOL isMultiFingerGesture;
    BOOL canScroll;
    BOOL isScrolling;
    BOOL isVerticalScroll;
    CGPoint scrollStartCenter;
    CGPoint lastScrollCenter;
    CGFloat scrollStartSpan;

    // Speed of the two fingers, and how fast they were going when the first one lifted
    CGPoint velocitySampleCenter;
    NSTimeInterval velocitySampleTime;
    CGPoint fingerVelocity;
    NSTimeInterval scrollLiftTime;
    CGFloat scrollLiftVelocity;

    // Non-nil while a flicked scroll is coasting
    CADisplayLink* momentumLink;
    CFTimeInterval momentumFrameTime;
    CGFloat momentumVelocity;
    CGFloat momentumUnits;
    BOOL isMomentumVertical;
}

- (id)initWithView:(StreamView*)view {
    self = [self init];
    self->view = view;
    return self;
}

- (void)onLongPressStart:(NSTimer*)timer {
    // Raise the left click and start a right click
    LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
    LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_RIGHT);
}

- (BOOL)hasMovedFromTouchDown:(CGPoint)location byMoreThan:(CGFloat)delta {
    return sqrt(pow((location.x / view.bounds.size.width) - (lastTouchDownLocation.x / view.bounds.size.width), 2) +
                pow((location.y / view.bounds.size.height) - (lastTouchDownLocation.y / view.bounds.size.height), 2)) > delta;
}

- (void)sendPendingLeftPress {
    [leftPressTimer invalidate];
    leftPressTimer = nil;

    // The cursor is still at the touch down point, so drags start from there
    LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, BUTTON_LEFT);

    // A click can move the text cursor on the host, away from what was typed so far
    [view resetKeyboardInput];

    // Catch up with any movement that happened while the press was held back
    if ([self hasMovedFromTouchDown:latestTouchLocation byMoreThan:LONG_PRESS_ACTIVATION_DELTA]) {
        [view updateCursorLocation:latestTouchLocation isMouse:NO];
    }
}

- (void)onLeftPressTimer:(NSTimer*)timer {
    [self sendPendingLeftPress];
}

- (void)releaseButtons {
    [tapReleaseTimer invalidate];
    tapReleaseTimer = nil;

    // Left button up on finger up
    LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);

    // Raise right button too in case we triggered a long press gesture
    LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
}

- (void)onTapReleaseTimer:(NSTimer*)timer {
    [self releaseButtons];
}

- (UIScrollView*)zoomView {
    UIView* parent = view.superview;
    return [parent isKindOfClass:[UIScrollView class]] ? (UIScrollView*)parent : nil;
}

- (NSArray<UITouch*>*)activeTouchesForEvent:(UIEvent*)event {
    NSMutableArray<UITouch*>* activeTouches = [NSMutableArray array];
    for (UITouch* touch in [event allTouches]) {
        if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) {
            [activeTouches addObject:touch];
        }
    }
    return activeTouches;
}

- (void)beginMultiFingerGesture:(UIEvent*)event {
    [longPressTimer invalidate];
    longPressTimer = nil;

    if (leftPressTimer != nil) {
        // The button was never pressed, so there's nothing to click or release
        [leftPressTimer invalidate];
        leftPressTimer = nil;
    }
    else if (!isMultiFingerGesture) {
        // Let go of the first finger's button so the host doesn't see a held click
        [self releaseButtons];
    }

    [self endMultiFingerGesture];
    isMultiFingerGesture = YES;

    // Three fingers are reserved for the keyboard gesture
    NSArray<UITouch*>* fingers = [self activeTouchesForEvent:event];
    if (fingers.count == 2) {
        CGPoint first = [fingers[0] locationInView:view];
        CGPoint second = [fingers[1] locationInView:view];

        canScroll = YES;
        scrollStartCenter = CGPointMake((first.x + second.x) / 2, (first.y + second.y) / 2);
        scrollStartSpan = hypot(first.x - second.x, first.y - second.y);

        velocitySampleCenter = scrollStartCenter;
        velocitySampleTime = event.timestamp;
        fingerVelocity = CGPointZero;
        scrollLiftTime = 0;
    }
}

- (void)sampleVelocityAtCenter:(CGPoint)center time:(NSTimeInterval)time {
    NSTimeInterval elapsed = time - velocitySampleTime;
    if (elapsed <= 0) {
        return;
    }

    fingerVelocity.x += ((center.x - velocitySampleCenter.x) / elapsed - fingerVelocity.x) * VELOCITY_SMOOTHING;
    fingerVelocity.y += ((center.y - velocitySampleCenter.y) / elapsed - fingerVelocity.y) * VELOCITY_SMOOTHING;
    velocitySampleCenter = center;
    velocitySampleTime = time;
}

- (CGFloat)scrollUnitsPerPoint {
    return (CGFloat)(SCROLL_UNITS_PER_NOTCH * SCROLL_NOTCHES_PER_SCREEN) / view.bounds.size.height;
}

- (void)sendScroll:(short)amount vertical:(BOOL)vertical {
    if (vertical) {
        LiSendHighResScrollEvent(amount);
    }
    else {
        // Direction is reversed from vertical scrolling
        LiSendHighResHScrollEvent(-amount);
    }
}

- (void)handleTwoFingerMove:(UIEvent*)event {
    NSArray<UITouch*>* fingers = [self activeTouchesForEvent:event];
    if (!canScroll || fingers.count != 2) {
        return;
    }

    CGPoint first = [fingers[0] locationInView:view];
    CGPoint second = [fingers[1] locationInView:view];
    CGPoint center = CGPointMake((first.x + second.x) / 2, (first.y + second.y) / 2);
    [self sampleVelocityAtCenter:center time:event.timestamp];

    if (!isScrolling) {
        UIScrollView* zoomView = [self zoomView];
        if (zoomView.zoomScale > ZOOMED_IN_SCALE) {
            return;
        }

        CGFloat travelX = center.x - scrollStartCenter.x;
        CGFloat travelY = center.y - scrollStartCenter.y;
        CGFloat travel = hypot(travelX, travelY);
        CGFloat spanChange = fabs(hypot(first.x - second.x, first.y - second.y) - scrollStartSpan);

        // Fingers moving apart or together more than they travel is a pinch
        if (travel < SCROLL_ACTIVATION_DISTANCE || travel < spanChange) {
            return;
        }

        isScrolling = YES;
        isVerticalScroll = fabs(travelY) >= fabs(travelX);
        lastScrollCenter = scrollStartCenter;

        // Keep pinch to zoom from taking over partway through the scroll
        zoomView.pinchGestureRecognizer.enabled = NO;

        // The host scrolls whatever is under the cursor
        [view updateCursorLocation:scrollStartCenter isMouse:NO];
    }

    // The content follows the fingers, like scrolling on the device itself
    CGFloat travelled = isVerticalScroll ? center.y - lastScrollCenter.y : center.x - lastScrollCenter.x;
    short amount = travelled * [self scrollUnitsPerPoint];
    if (amount != 0) {
        [self sendScroll:amount vertical:isVerticalScroll];
        lastScrollCenter = center;
    }
}

// The first finger to lift settles how fast the scroll was going
- (void)noteScrollLift:(UIEvent*)event {
    if (!isScrolling || scrollLiftTime != 0) {
        return;
    }

    scrollLiftTime = event.timestamp;
    scrollLiftVelocity = isVerticalScroll ? fingerVelocity.y : fingerVelocity.x;
    if (event.timestamp - velocitySampleTime > MOMENTUM_MAX_REST) {
        scrollLiftVelocity = 0;
    }
}

- (void)startMomentumWithVelocity:(CGFloat)velocity vertical:(BOOL)vertical {
    if (fabs(velocity) < MOMENTUM_MIN_START_SPEED) {
        return;
    }

    momentumVelocity = MAX(-MOMENTUM_MAX_SPEED, MIN(velocity, MOMENTUM_MAX_SPEED));
    momentumUnits = 0;
    isMomentumVertical = vertical;
    momentumFrameTime = CACurrentMediaTime();

    momentumLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onMomentumFrame:)];
    // Keep running while UIKit is busy tracking touches elsewhere
    [momentumLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)stopMomentum {
    [momentumLink invalidate];
    momentumLink = nil;
}

- (void)onMomentumFrame:(CADisplayLink*)link {
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval elapsed = MIN(now - momentumFrameTime, MOMENTUM_MAX_FRAME_TIME);
    momentumFrameTime = now;

    momentumVelocity *= pow(MOMENTUM_DECAY_PER_MS, elapsed * 1000);

    // The view leaves the window when the stream is closed
    if (view.window == nil || fabs(momentumVelocity) < MOMENTUM_STOP_SPEED) {
        [self stopMomentum];
        return;
    }

    // Carry fractions over to the next frame, so the slow tail stays smooth
    momentumUnits += momentumVelocity * elapsed * [self scrollUnitsPerPoint];
    short amount = momentumUnits;
    if (amount != 0) {
        [self sendScroll:amount vertical:isMomentumVertical];
        momentumUnits -= amount;
    }
}

- (void)endMultiFingerGesture {
    if (isScrolling) {
        [self zoomView].pinchGestureRecognizer.enabled = YES;
    }

    isMultiFingerGesture = NO;
    canScroll = NO;
    isScrolling = NO;
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    // Any new touch stops a coasting scroll
    BOOL caughtScroll = momentumLink != nil && fabs(momentumVelocity) > MOMENTUM_CATCH_SPEED;
    [self stopMomentum];

    if ([[event allTouches] count] > 1) {
        [self beginMultiFingerGesture:event];
        return;
    }

    [self endMultiFingerGesture];

    // Finish the previous tap before moving the cursor for this one
    if (tapReleaseTimer != nil) {
        [self releaseButtons];
    }

    if (caughtScroll) {
        // Like on the device itself, this touch only stops the scroll.
        // A second finger can still join it to scroll again.
        isMultiFingerGesture = YES;
        return;
    }

    UITouch* touch = [touches anyObject];
    CGPoint touchLocation = [touch locationInView:view];
    
    // Don't reposition for finger down events within the deadzone. This makes double-clicking easier.
    if (touch.timestamp - lastTouchUp.timestamp > DOUBLE_TAP_DEAD_ZONE_DELAY ||
        sqrt(pow((touchLocation.x / view.bounds.size.width) - (lastTouchUpLocation.x / view.bounds.size.width), 2) +
             pow((touchLocation.y / view.bounds.size.height) - (lastTouchUpLocation.y / view.bounds.size.height), 2)) > DOUBLE_TAP_DEAD_ZONE_DELTA) {
        [view updateCursorLocation:touchLocation isMouse:NO];
    }
    
    // Press the left button down, unless a second finger shows up first
    leftPressTimer = [NSTimer scheduledTimerWithTimeInterval:LEFT_PRESS_DELAY
                                                      target:self
                                                    selector:@selector(onLeftPressTimer:)
                                                    userInfo:nil
                                                     repeats:NO];

    // Start the long press timer
    longPressTimer = [NSTimer scheduledTimerWithTimeInterval:LONG_PRESS_ACTIVATION_DELAY
                                                      target:self
                                                    selector:@selector(onLongPressStart:)
                                                    userInfo:nil
                                                     repeats:NO];

    lastTouchDown = touch;
    lastTouchDownLocation = touchLocation;
    latestTouchLocation = touchLocation;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    if (isMultiFingerGesture) {
        [self handleTwoFingerMove:event];
        return;
    }

    // Ignore touch move events with more than one finger
    if ([[event allTouches] count] > 1) {
        return;
    }

    UITouch* touch = [touches anyObject];
    CGPoint touchLocation = [touch locationInView:view];
    latestTouchLocation = touchLocation;

    if ([self hasMovedFromTouchDown:touchLocation byMoreThan:LONG_PRESS_ACTIVATION_DELTA]) {
        // Moved too far since touch down. Cancel the long press timer.
        [longPressTimer invalidate];
        longPressTimer = nil;
    }

    // Keep the cursor on the touch down point until the button has been pressed
    if (leftPressTimer == nil) {
        [view updateCursorLocation:touchLocation isMouse:NO];
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [self noteScrollLift:event];

    // Only fire this logic if all touches have ended
    if ([[event allTouches] count] == [touches count]) {
        // Cancel the long press timer
        [longPressTimer invalidate];
        longPressTimer = nil;

        if (isMultiFingerGesture) {
            BOOL flicked = isScrolling && event.timestamp - scrollLiftTime <= MOMENTUM_MAX_LIFT_GAP;

            // Buttons were already dealt with when the second finger landed
            [self endMultiFingerGesture];

            if (flicked) {
                [self startMomentumWithVelocity:scrollLiftVelocity vertical:isVerticalScroll];
            }
            return;
        }

        // Remember this last touch for touch-down deadzoning
        lastTouchUp = [touches anyObject];
        lastTouchUpLocation = [lastTouchUp locationInView:view];

        if (leftPressTimer != nil) {
            // Lifted before the press was sent, so send it now and release shortly after
            latestTouchLocation = lastTouchUpLocation;
            [self sendPendingLeftPress];
            tapReleaseTimer = [NSTimer scheduledTimerWithTimeInterval:TAP_RELEASE_DELAY
                                                               target:self
                                                             selector:@selector(onTapReleaseTimer:)
                                                             userInfo:nil
                                                              repeats:NO];
        }
        else {
            [self releaseButtons];
        }
    }
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    // The zoom gestures cancel our touches when they take over. Don't turn that into a click.
    if ([[event allTouches] count] == [touches count]) {
        [longPressTimer invalidate];
        longPressTimer = nil;
        [leftPressTimer invalidate];
        leftPressTimer = nil;

        [self endMultiFingerGesture];
        [self releaseButtons];
    }
}

@end
