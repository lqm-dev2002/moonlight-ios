//
//  StreamView.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/19/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "StreamView.h"
#include <Limelight.h>
#import "DataManager.h"
#import "ControllerSupport.h"
#import "KeyboardSupport.h"
#import "RelativeTouchHandler.h"
#import "AbsoluteTouchHandler.h"
#import "KeyboardInputField.h"

static const double X1_MOUSE_SPEED_DIVISOR = 2.5;

// The hidden text field starts with this, so we notice a backspace when nothing else
// is left in it. It ends in a space so that it never becomes part of the first word.
static NSString* const KEYBOARD_SENTINEL = @". ";

#if !TARGET_OS_TV
static const CGFloat KEYBOARD_PREVIEW_HEIGHT = 32;
static const CGFloat KEYBOARD_KEY_WIDTH = 44;
static const CGFloat KEYBOARD_KEY_HEIGHT = 34;
static const CGFloat KEYBOARD_BAR_SPACING = 5;
// How far above the keyboard we put the spot that was clicked, to keep its whole text box in sight
static const CGFloat KEYBOARD_FOCUS_MARGIN = 48;
// Shortest time a key from the shortcut buttons stays down on the host
static const NSTimeInterval SHORTCUT_MIN_KEY_HOLD = 0.05;
// Sunshine starts repeating a key held this long (its default key_repeat_delay)
static const NSTimeInterval HOST_KEY_REPEAT_DELAY = 0.5;
#endif

@implementation StreamView {
    OnScreenControls* onScreenControls;

    KeyboardInputField* keyInputField;
    BOOL isInputingText;
    NSMutableSet* keysDown;
    // What's in the hidden text field after the sentinel, as last sent to the host
    NSString* typedText;
    UILabel* typedTextLabel;
    dispatch_queue_t keyboardQueue;
    BOOL isTouchscreenMode;

#if !TARGET_OS_TV
    // Shortcut keys in the black band above the picture, left to right
    NSArray<UIButton *> *shortcutButtons;
    NSTimeInterval heldKeyStart;

    // Where the last click on the host landed, in our coordinates
    CGPoint lastClickLocation;
    BOOL hasClickLocation;

    // The picture moves up so the keyboard doesn't hide what's being typed into.
    // These heights are in the coordinates of the view's container, before moving.
    CGFloat keyboardTop;
    CGFloat keyboardFocusY;
    CGFloat pictureShift;
    CGFloat dragStartShift;
#endif

    float streamAspectRatio;
    
    // iOS 13.4 mouse support
    NSInteger lastMouseButtonMask;
    float lastMouseX;
    float lastMouseY;
    CGPoint lastScrollTranslation;
    
    // Citrix X1 mouse support
    X1Mouse* x1mouse;
    double accumulatedMouseDeltaX;
    double accumulatedMouseDeltaY;
    
    UIResponder* touchHandler;
    
    id<UserInteractionDelegate> interactionDelegate;
    NSTimer* interactionTimer;
    BOOL hasUserInteracted;
    
    NSDictionary<NSString *, NSNumber *> *dictCodes;
}

- (void) setupStreamView:(ControllerSupport*)controllerSupport
     interactionDelegate:(id<UserInteractionDelegate>)interactionDelegate
                  config:(StreamConfiguration*)streamConfig {
    self->interactionDelegate = interactionDelegate;
    self->streamAspectRatio = (float)streamConfig.width / (float)streamConfig.height;
    
    TemporarySettings* settings = [[[DataManager alloc] init] getSettings];
    
    keysDown = [[NSMutableSet alloc] init];
    typedText = @"";
    keyboardQueue = dispatch_queue_create("com.moonlight.keyboard",
                                          dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    keyInputField = [[KeyboardInputField alloc] initWithFrame:CGRectZero];
    [keyInputField setKeyboardType:UIKeyboardTypeDefault];
    [keyInputField setAutocorrectionType:UITextAutocorrectionTypeNo];
    [keyInputField setAutocapitalizationType:UITextAutocapitalizationTypeNone];
    [keyInputField setSpellCheckingType:UITextSpellCheckingTypeNo];
#if !TARGET_OS_TV
    // The field keeps what was typed, so stop iOS from rewriting punctuation in it
    [keyInputField setSmartQuotesType:UITextSmartQuotesTypeNo];
    [keyInputField setSmartDashesType:UITextSmartDashesTypeNo];
    [keyInputField setSmartInsertDeleteType:UITextSmartInsertDeleteTypeNo];
#endif
    [self addSubview:keyInputField];
    
#if TARGET_OS_TV
    // tvOS requires RelativeTouchHandler to manage Apple Remote input
    self->touchHandler = [[RelativeTouchHandler alloc] initWithView:self];
#else
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillChangeFrame:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];

    // iOS uses RelativeTouchHandler or AbsoluteTouchHandler depending on user preference
    isTouchscreenMode = settings.absoluteTouchMode;
    if (settings.absoluteTouchMode) {
        self->touchHandler = [[AbsoluteTouchHandler alloc] initWithView:self];
    }
    else {
        self->touchHandler = [[RelativeTouchHandler alloc] initWithView:self];
    }
    
    onScreenControls = [[OnScreenControls alloc] initWithView:self controllerSup:controllerSupport streamConfig:streamConfig];
    OnScreenControlsLevel level = (OnScreenControlsLevel)[settings.onscreenControls integerValue];
    if (settings.absoluteTouchMode) {
        Log(LOG_I, @"On-screen controls disabled in absolute touch mode");
        [onScreenControls setLevel:OnScreenControlsLevelOff];
    }
    else if (level == OnScreenControlsLevelAuto) {
        [controllerSupport initAutoOnScreenControlMode:onScreenControls];
    }
    else {
        Log(LOG_I, @"Setting manual on-screen controls level: %d", (int)level);
        [onScreenControls setLevel:level];
    }
    
    // It would be nice to just use GCMouse on iOS 14+ and the older API on iOS 13
    // but unfortunately that isn't possible today. GCMouse doesn't recognize many
    // mice correctly, but UIKit does. We will register for both and ignore UIKit
    // events if a GCMouse is connected.
    if (@available(iOS 13.4, *)) {
        [self addInteraction:[[UIPointerInteraction alloc] initWithDelegate:self]];
        
        UIPanGestureRecognizer *discreteMouseWheelRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(mouseWheelMovedDiscrete:)];
        discreteMouseWheelRecognizer.maximumNumberOfTouches = 0;
        discreteMouseWheelRecognizer.allowedScrollTypesMask = UIScrollTypeMaskDiscrete;
        discreteMouseWheelRecognizer.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        [self addGestureRecognizer:discreteMouseWheelRecognizer];
        
        UIPanGestureRecognizer *continuousMouseWheelRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(mouseWheelMovedContinuous:)];
        continuousMouseWheelRecognizer.maximumNumberOfTouches = 0;
        continuousMouseWheelRecognizer.allowedScrollTypesMask = UIScrollTypeMaskContinuous;
        continuousMouseWheelRecognizer.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
        [self addGestureRecognizer:continuousMouseWheelRecognizer];
    }
    
#if defined(__IPHONE_16_1) || defined(__TVOS_16_1)
    if (@available(iOS 16.1, *)) {
        UIHoverGestureRecognizer *stylusHoverRecognizer = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(sendStylusHoverEvent:)];
        stylusHoverRecognizer.allowedTouchTypes = @[@(UITouchTypePencil)];
        [self addGestureRecognizer:stylusHoverRecognizer];
    }
#endif
#endif
    
    x1mouse = [[X1Mouse alloc] init];
    x1mouse.delegate = self;
    
    if (settings.btMouseSupport) {
        [x1mouse start];
    }
    
    // This is critical to ensure keyboard events are delivered to this
    // StreamView and not our parent UIView, especially on tvOS.
    [self becomeFirstResponder];
}

- (void)startInteractionTimer {
    // Restart user interaction tracking
    hasUserInteracted = NO;
    
    BOOL timerAlreadyRunning = interactionTimer != nil;
    
    // Start/restart the timer
    [interactionTimer invalidate];
    interactionTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                        target:self
                        selector:@selector(interactionTimerExpired:)
                        userInfo:nil
                        repeats:NO];
    
    // Notify the delegate if this was a new user interaction
    if (!timerAlreadyRunning) {
        [interactionDelegate userInteractionBegan];
    }
}

- (void)interactionTimerExpired:(NSTimer *)timer {
    if (!hasUserInteracted) {
        // User has finished touching the screen
        interactionTimer = nil;
        [interactionDelegate userInteractionEnded];
    }
    else {
        // User is still touching the screen. Restart the timer.
        [self startInteractionTimer];
    }
}

- (void) showOnScreenControls {
#if !TARGET_OS_TV
    [onScreenControls show];
#endif
}

- (OnScreenControlsLevel) getCurrentOscState {
    if (onScreenControls == nil) {
        return OnScreenControlsLevelOff;
    }
    else {
        return [onScreenControls getLevel];
    }
}

- (CGSize) getVideoAreaSize {
    if (self.bounds.size.width > self.bounds.size.height * streamAspectRatio) {
        return CGSizeMake(self.bounds.size.height * streamAspectRatio, self.bounds.size.height);
    } else {
        return CGSizeMake(self.bounds.size.width, self.bounds.size.width / streamAspectRatio);
    }
}

- (CGPoint) adjustCoordinatesForVideoArea:(CGPoint)point {
    // These are now relative to the StreamView, however we need to scale them
    // further to make them relative to the actual video portion.
    float x = point.x - self.bounds.origin.x;
    float y = point.y - self.bounds.origin.y;
    
    // For some reason, we don't seem to always get to the bounds of the window
    // so we'll subtract 1 pixel if we're to the left/below of the origin and
    // and add 1 pixel if we're to the right/above. It should be imperceptible
    // to the user but it will allow activation of gestures that require contact
    // with the edge of the screen (like Aero Snap).
    if (x < self.bounds.size.width / 2) {
        x--;
    }
    else {
        x++;
    }
    if (y < self.bounds.size.height / 2) {
        y--;
    }
    else {
        y++;
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize = [self getVideoAreaSize];
    CGPoint videoOrigin = CGPointMake(self.bounds.size.width / 2 - videoSize.width / 2,
                                      self.bounds.size.height / 2 - videoSize.height / 2);
    
    // Confine the cursor to the video region. We don't just discard events outside
    // the region because we won't always get one exactly when the mouse leaves the region.
    return CGPointMake(MIN(MAX(x, videoOrigin.x), videoOrigin.x + videoSize.width) - videoOrigin.x,
                       MIN(MAX(y, videoOrigin.y), videoOrigin.y + videoSize.height) - videoOrigin.y);
}

#if !TARGET_OS_TV

- (void)showStreamShortcuts {
    if (self.traitCollection.userInterfaceIdiom != UIUserInterfaceIdiomPad || shortcutButtons != nil) {
        return;
    }

    shortcutButtons = @[
        [self shortcutButtonWithTitle:@"Ctrl+C" tag:'c' action:@selector(clipboardShortcutPressed:)],
        [self shortcutButtonWithTitle:@"Ctrl+V" tag:'v' action:@selector(clipboardShortcutPressed:)],
        [self shortcutButtonWithTitle:@"Win+Shift+S" tag:0 action:@selector(screenshotShortcutPressed)],
        [self heldKeyButtonWithTitle:@"Backspace" keyCode:0x08],
        [self heldKeyButtonWithTitle:@"Delete" keyCode:0x2E],
        // Enter only fires on release, so holding it can't send a chat message over and over
        [self shortcutButtonWithTitle:@"Enter" tag:0x0D action:@selector(enterShortcutPressed)]
    ];
    for (UIButton *button in shortcutButtons) {
        [self addSubview:button];
    }
    [self setNeedsLayout];
}

- (UIButton *)shortcutButtonWithTitle:(NSString *)title tag:(NSInteger)tag action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    button.layer.cornerRadius = 8;
    button.hidden = YES;
    button.tag = tag;
    if (action != nil) {
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    }
    return button;
}

// A key that stays down on the host for as long as the button is held,
// so the host repeats it like a real keyboard would
- (UIButton *)heldKeyButtonWithTitle:(NSString *)title keyCode:(short)keyCode {
    UIButton *button = [self shortcutButtonWithTitle:title tag:keyCode action:nil];
    [button addTarget:self action:@selector(heldKeyPressed:) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(heldKeyReleased:)
     forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return button;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    if (shortcutButtons == nil) {
        return;
    }

    const CGFloat spacing = 8;
    const CGFloat trailingMargin = 12;
    const CGFloat videoMargin = 2;
    const CGFloat titlePadding = 28;
    const CGFloat minButtonWidth = 64;
    CGRect safeBounds = UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets);
    CGFloat videoTop = CGRectGetMidY(self.bounds) - [self getVideoAreaSize].height / 2;
    CGFloat bandTop = CGRectGetMinY(safeBounds);
    CGFloat bandBottom = MIN(videoTop - videoMargin, CGRectGetMaxY(safeBounds));
    CGFloat bandHeight = bandBottom - bandTop;
    BOOL isZoomed = [self.superview isKindOfClass:UIScrollView.class] && ((UIScrollView *)self.superview).zoomScale > 1;

    // Each button is as wide as its title needs
    NSMutableArray<NSNumber *> *buttonWidths = [NSMutableArray arrayWithCapacity:shortcutButtons.count];
    CGFloat rowWidth = spacing * (shortcutButtons.count - 1);
    for (UIButton *button in shortcutButtons) {
        CGFloat titleWidth = [[button titleForState:UIControlStateNormal] sizeWithAttributes:@{NSFontAttributeName: button.titleLabel.font}].width;
        CGFloat buttonWidth = MAX(minButtonWidth, ceil(titleWidth) + titlePadding);
        [buttonWidths addObject:@(buttonWidth)];
        rowWidth += buttonWidth;
    }

    BOOL hidden = bandHeight < 26 || CGRectGetWidth(safeBounds) < rowWidth + trailingMargin ||
                  isZoomed || keyInputField.isFirstResponder;
    for (UIButton *button in shortcutButtons) {
        button.hidden = hidden;
    }
    if (hidden) {
        return;
    }

    // The row ends at the top right corner
    CGFloat buttonHeight = MIN(44, bandHeight);
    CGFloat buttonY = bandTop + (bandHeight - buttonHeight) / 2;
    CGFloat buttonX = CGRectGetMaxX(safeBounds) - trailingMargin - rowWidth;
    for (NSUInteger i = 0; i < shortcutButtons.count; i++) {
        CGFloat buttonWidth = buttonWidths[i].doubleValue;
        shortcutButtons[i].frame = CGRectMake(buttonX, buttonY, buttonWidth, buttonHeight);
        buttonX += buttonWidth + spacing;
    }
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self setNeedsLayout];
}

- (void)clipboardShortcutPressed:(UIButton *)sender {
    unichar key = (unichar)sender.tag;
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:key withModifierFlags:UIKeyModifierControl];
    [self sendLowLevelEvent:event];
    if (key == 'v') {
        [self resetKeyboardInput];
    }
}

- (void)screenshotShortcutPressed {
    const short windowsKey = 0x5B;
    const short leftShiftKey = 0xA0;
    const short sKey = 0x53;
    dispatch_async(keyboardQueue, ^{
        // GeForce Experience drops keyboard events carrying MODIFIER_META. Send Win as its own key.
        LiSendKeyboardEvent(windowsKey, KEY_ACTION_DOWN, 0);
        LiSendKeyboardEvent(leftShiftKey, KEY_ACTION_DOWN, MODIFIER_SHIFT);
        LiSendKeyboardEvent2(sKey, KEY_ACTION_DOWN, MODIFIER_SHIFT, SS_KBE_FLAG_NON_NORMALIZED);
        usleep(50 * 1000);
        LiSendKeyboardEvent2(sKey, KEY_ACTION_UP, MODIFIER_SHIFT, SS_KBE_FLAG_NON_NORMALIZED);
        LiSendKeyboardEvent(leftShiftKey, KEY_ACTION_UP, 0);
        LiSendKeyboardEvent(windowsKey, KEY_ACTION_UP, 0);
    });
}

- (void)enterShortcutPressed {
    [self queueKeyPress:0x0D];

    // Enter usually sends or leaves what was being typed
    [self resetKeyboardInput];
}

- (void)heldKeyPressed:(UIButton *)sender {
    heldKeyStart = [NSProcessInfo processInfo].systemUptime;
    [self queueKey:(short)sender.tag action:KEY_ACTION_DOWN];
}

- (void)heldKeyReleased:(UIButton *)sender {
    NSTimeInterval heldFor = [NSProcessInfo processInfo].systemUptime - heldKeyStart;
    short keyCode = (short)sender.tag;
    dispatch_async(keyboardQueue, ^{
        // Hold even a quick tap down long enough for games that look for the key once a frame
        if (heldFor < SHORTCUT_MIN_KEY_HOLD) {
            usleep((useconds_t)((SHORTCUT_MIN_KEY_HOLD - heldFor) * 1000 * 1000));
        }
        LiSendKeyboardEvent(keyCode, KEY_ACTION_UP, 0);
    });

    // A short Backspace removed one character from what we've typed so far. After a
    // longer one the host has repeated it, so we can't tell what is left.
    if (keyCode == 0x08 && heldFor < HOST_KEY_REPEAT_DELAY) {
        if (typedText.length > 0) {
            NSRange lastCharacter = [typedText rangeOfComposedCharacterSequenceAtIndex:typedText.length - 1];
            typedText = [typedText substringToIndex:lastCharacter.location];
            [self showTypedText];
        }
    }
    else {
        [self resetKeyboardInput];
    }
}

- (uint16_t)getRotationFromAzimuthAngle:(float)azimuthAngle {
    // iOS reports azimuth of 0 when the stylus is pointing west, but Moonlight expects
    // rotation of 0 to mean the stylus is pointing north. Rotate the azimuth angle
    // clockwise by 90 degrees to convert from iOS to Moonlight rotation conventions.
    int32_t rotationAngle = (azimuthAngle - M_PI_2) * (180.f / M_PI);
    if (rotationAngle < 0) {
        rotationAngle += 360;
    }
    return (uint16_t)rotationAngle;
}

- (uint8_t)getTiltFromAltitudeAngle:(float)altitudeAngle {
    // iOS reports an altitude of 0 when the stylus is parallel to the touch surface,
    // while Moonlight expects a tilt of 0 when the stylus is perpendicular to the surface.
    // Subtract the tilt angle from 90 to convert from iOS to Moonlight tilt conventions.
    uint8_t altitudeDegs = abs((int16_t)(altitudeAngle * (180.f / M_PI)));
    return 90 - MIN(90, altitudeDegs);
}

- (BOOL)sendStylusEvent:(UITouch*)event {
    uint8_t type;
    
    // Don't touch stylus events if the host doesn't support them. We want to pass
    // them as normal touches for legacy hosts that don't understand pen events.
    if (!(LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS)) {
        return NO;
    }
    
    switch (event.phase) {
        case UITouchPhaseBegan:
            type = LI_TOUCH_EVENT_DOWN;
            [self hostClickedAt:[event locationInView:self]];
            break;
        case UITouchPhaseMoved:
            type = LI_TOUCH_EVENT_MOVE;
            break;
        case UITouchPhaseEnded:
            type = LI_TOUCH_EVENT_UP;
            break;
        case UITouchPhaseCancelled:
            type = LI_TOUCH_EVENT_CANCEL;
            break;
        default:
            return YES;
    }

    CGPoint location = [self adjustCoordinatesForVideoArea:[event locationInView:self]];
    CGSize videoSize = [self getVideoAreaSize];
    
    return LiSendPenEvent(type, LI_TOOL_TYPE_PEN, 0, location.x / videoSize.width, location.y / videoSize.height,
                          (event.force / event.maximumPossibleForce) / sin(event.altitudeAngle),
                          0.0f, 0.0f,
                          [self getRotationFromAzimuthAngle:[event azimuthAngleInView:self]],
                          [self getTiltFromAltitudeAngle:event.altitudeAngle]) != LI_ERR_UNSUPPORTED;
}

- (void)sendStylusHoverEvent:(UIHoverGestureRecognizer*)gesture API_AVAILABLE(ios(13.0)) {
    uint8_t type;
    
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            type = LI_TOUCH_EVENT_HOVER;
            break;

        case UIGestureRecognizerStateEnded:
            type = LI_TOUCH_EVENT_HOVER_LEAVE;
            break;

        default:
            return;
    }

    CGPoint location = [self adjustCoordinatesForVideoArea:[gesture locationInView:self]];
    CGSize videoSize = [self getVideoAreaSize];
    
    float distance = 0.0f;
#if defined(__IPHONE_16_1) || defined(__TVOS_16_1)
    if (@available(iOS 16.1, *)) {
        distance = gesture.zOffset;
    }
#endif
    
    uint16_t rotationAngle = LI_ROT_UNKNOWN;
    uint8_t tiltAngle = LI_TILT_UNKNOWN;
#if defined(__IPHONE_16_4) || defined(__TVOS_16_4)
    if (@available(iOS 16.4, *)) {
        rotationAngle = [self getRotationFromAzimuthAngle:[gesture azimuthAngleInView:self]];
        tiltAngle = [self getTiltFromAltitudeAngle:gesture.altitudeAngle];
    }
#endif
    
    LiSendPenEvent(type, LI_TOOL_TYPE_PEN, 0, location.x / videoSize.width, location.y / videoSize.height,
                   distance, 0.0f, 0.0f, rotationAngle, tiltAngle);
}

#endif

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    if ([self handleMouseButtonEvent:BUTTON_ACTION_PRESS
                          forTouches:touches
                           withEvent:event]) {
        // If it's a mouse event, we're done
        return;
    }
    
    Log(LOG_D, @"Touch down");
    
    // Notify of user interaction and start expiration timer
    [self startInteractionTimer];
    
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                if ([self sendStylusEvent:touch]) {
                    return;
                }
            }
        }
    }
#endif
    
    if (![onScreenControls handleTouchDownEvent:touches]) {
        // We still inform the touch handler even if we're going trigger the
        // keyboard activation gesture. This is important to ensure the touch
        // handler has a consistent view of touch events to correctly suppress
        // activation of one or two finger gestures when a three finger gesture
        // is triggered.
        [touchHandler touchesBegan:touches withEvent:event];
        
        if ([[event allTouches] count] == 3) {
            if (isInputingText) {
                Log(LOG_D, @"Closing the keyboard");
                [keyInputField resignFirstResponder];
                isInputingText = false;
            } else {
                Log(LOG_D, @"Opening the keyboard");
                // Prepare the textbox used to capture keyboard events.
                keyInputField.delegate = self;
#if !TARGET_OS_TV
                // A preview of the typed text and a row of extra keys above the keyboard
                keyInputField.inputAccessoryView = [self createKeyboardAccessoryView];
                // Bring the last clicked spot into view once the keyboard is up
                keyboardFocusY = hasClickLocation ? [self restingYForPoint:lastClickLocation] : CGFLOAT_MAX;
#endif
                // What was typed since the last click is still there on the host, so keep
                // showing it. In touchpad mode we don't hear about clicks, so start over.
                if (isTouchscreenMode) {
                    [self showTypedText];
                }
                else {
                    [self resetKeyboardInput];
                }
                [keyInputField becomeFirstResponder];
                [keyInputField addTarget:self action:@selector(onKeyboardPressed:) forControlEvents:UIControlEventEditingChanged];
                
                // Undo causes issues for our state management, so turn it off
                [keyInputField.undoManager disableUndoRegistration];
                [self setNeedsLayout];
                
                isInputingText = true;
            }
        }
    }
}

#if !TARGET_OS_TV
// A text box showing what's being typed, with a row of extra keys under it. We lay
// this out ourselves because UIToolbar grows its buttons to the size of the key images.
- (UIView *)createKeyboardAccessoryView {
    CGFloat width = self.bounds.size.width;
    CGFloat height = KEYBOARD_PREVIEW_HEIGHT + KEYBOARD_KEY_HEIGHT + 3 * KEYBOARD_BAR_SPACING;
    // Stay clear of the notch in landscape
    CGFloat sideMargin = MAX(8, MAX(self.window.safeAreaInsets.left, self.window.safeAreaInsets.right));
    
    UIView *accessoryView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    accessoryView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    accessoryView.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
    
    UIView *textBox = [[UIView alloc] initWithFrame:CGRectMake(sideMargin, KEYBOARD_BAR_SPACING, width - 2 * sideMargin, KEYBOARD_PREVIEW_HEIGHT)];
    textBox.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    textBox.backgroundColor = [UIColor colorWithWhite:0.26 alpha:1];
    textBox.layer.cornerRadius = 8;
    
    typedTextLabel = [[UILabel alloc] initWithFrame:CGRectInset(textBox.bounds, 10, 0)];
    typedTextLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    typedTextLabel.font = [UIFont systemFontOfSize:16];
    // Keep the end of long text visible, like a real text box
    typedTextLabel.lineBreakMode = NSLineBreakByTruncatingHead;
    [textBox addSubview:typedTextLabel];
    [textBox addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPreviewDrag:)]];
    [accessoryView addSubview:textBox];
    
    UIStackView *keyRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self createButtonWithImageNamed:@"DoneIcon.png" backgroundColor:[UIColor clearColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x00 isToggleable:NO],
        [self createButtonWithImageNamed:@"WindowsIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x5B isToggleable:YES],
        [self createButtonWithImageNamed:@"EscapeIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x1B isToggleable:NO],
        [self createButtonWithImageNamed:@"TabIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x09 isToggleable:NO],
        [self createButtonWithImageNamed:@"ShiftIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0xA0 isToggleable:YES],
        [self createButtonWithImageNamed:@"ControlIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0xA2 isToggleable:YES],
        [self createButtonWithImageNamed:@"AltIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0xA4 isToggleable:YES],
        [self createButtonWithImageNamed:@"DeleteIcon.png" backgroundColor:[UIColor blackColor] target:self action:@selector(toolbarButtonClicked:) keyCode:0x2E isToggleable:NO]
    ]];
    keyRow.spacing = 6;
    keyRow.distribution = UIStackViewDistributionFillEqually;
    keyRow.translatesAutoresizingMaskIntoConstraints = NO;
    [accessoryView addSubview:keyRow];
    [NSLayoutConstraint activateConstraints:@[
        [keyRow.leadingAnchor constraintEqualToAnchor:accessoryView.leadingAnchor constant:sideMargin],
        // Keys shrink to fit on narrow screens
        [keyRow.trailingAnchor constraintLessThanOrEqualToAnchor:accessoryView.trailingAnchor constant:-sideMargin],
        [keyRow.bottomAnchor constraintEqualToAnchor:accessoryView.bottomAnchor constant:-KEYBOARD_BAR_SPACING],
        [keyRow.heightAnchor constraintEqualToConstant:KEYBOARD_KEY_HEIGHT]
    ]];
    
    return accessoryView;
}

- (UIButton *)createButtonWithImageNamed:(NSString *)imageName backgroundColor:(UIColor *)backgroundColor target:(id)target action:(SEL)action keyCode:(NSInteger)keyCode isToggleable:(BOOL)isToggleable {
    UIImage *image = [UIImage imageNamed:imageName];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    [button setImage:image forState:UIControlStateNormal];
    button.imageView.contentMode = UIViewContentModeScaleAspectFit;
    button.backgroundColor = backgroundColor;
    button.layer.cornerRadius = 8.0;
    button.imageEdgeInsets = UIEdgeInsetsMake(2, 7, 2, 7);
    // The key images are much larger than the keys, so the size can't come from them
    NSLayoutConstraint *widthConstraint = [button.widthAnchor constraintEqualToConstant:KEYBOARD_KEY_WIDTH];
    widthConstraint.priority = UILayoutPriorityRequired - 1;
    widthConstraint.active = YES;
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(button, "keyCode", @(keyCode), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(button, "isToggleable", @(isToggleable), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(button, "isOn", @(NO), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return button;
}

- (void)hostClickedAt:(CGPoint)location {
    lastClickLocation = location;
    hasClickLocation = YES;

    // A click can move the text cursor on the host, away from what was typed so far
    [self resetKeyboardInput];
}

// In touchscreen mode we sit inside a scroll view that handles zooming, so that is what moves
- (UIView *)movingView {
    return [self.superview isKindOfClass:[UIScrollView class]] ? self.superview : self;
}

// The height of one of our points in the container, as if the picture hadn't been moved
- (CGFloat)restingYForPoint:(CGPoint)point {
    UIView *movingView = [self movingView];
    CGPoint pointInMovingView = [self convertPoint:point toView:movingView];
    return movingView.center.y - movingView.bounds.size.height / 2 + pointInMovingView.y - movingView.bounds.origin.y;
}

// The picture moves up no further than where its bottom edge meets the keyboard
- (CGFloat)maximumPictureShift {
    CGPoint videoBottom = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds) + [self getVideoAreaSize].height / 2);
    CGFloat visibleBottom = MIN([self restingYForPoint:videoBottom], CGRectGetMaxY([self movingView].superview.bounds));
    return MAX(0, visibleBottom - keyboardTop);
}

- (void)positionPictureAboveKeyboard {
    pictureShift = MIN(MAX(0, keyboardFocusY + KEYBOARD_FOCUS_MARGIN - keyboardTop), [self maximumPictureShift]);
    [self movingView].transform = CGAffineTransformMakeTranslation(0, -pictureShift);
}

- (void)keyboardWillChangeFrame:(NSNotification *)notification {
    UIView *container = [self movingView].superview;
    if (container.window == nil) {
        return;
    }

    // The notification gives the frame in screen coordinates
    CGRect keyboardFrame = [container convertRect:[notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue]
                              fromCoordinateSpace:container.window.screen.coordinateSpace];

    // A keyboard that stops short of the bottom is floating, and can be dragged out of the way
    BOOL isDocked = CGRectGetMaxY(keyboardFrame) >= CGRectGetMaxY(container.bounds) - 1;
    keyboardTop = isDocked ? CGRectGetMinY(keyboardFrame) : CGRectGetMaxY(container.bounds);

    UIViewAnimationOptions curve = [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] unsignedIntegerValue] << 16;
    [UIView animateWithDuration:[notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue]
                          delay:0
                        options:curve | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ [self positionPictureAboveKeyboard]; }
                     completion:nil];
}

// Dragging the preview text box moves the picture, for when it didn't stop at the right spot
- (void)onPreviewDrag:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        dragStartShift = pictureShift;
    }

    CGFloat shift = MIN(MAX(0, dragStartShift - [gesture translationInView:gesture.view].y), [self maximumPictureShift]);
    keyboardFocusY = shift + keyboardTop - KEYBOARD_FOCUS_MARGIN;
    [self positionPictureAboveKeyboard];
}
#endif

- (void)refreshTypedTextPreview {
    BOOL isEmpty = typedText.length == 0;
    typedTextLabel.text = isEmpty ? @"Type something... (drag to move screen)" : [typedText stringByAppendingString:@"|"];
    typedTextLabel.textColor = isEmpty ? [UIColor colorWithWhite:0.65 alpha:1] : [UIColor whiteColor];
}

// Puts the hidden text field and the preview in step with typedText
- (void)showTypedText {
    keyInputField.text = [KEYBOARD_SENTINEL stringByAppendingString:typedText];

    // Move the insertion point back to the end of the text box
    UITextRange *textRange = [keyInputField textRangeFromPosition:keyInputField.endOfDocument toPosition:keyInputField.endOfDocument];
    [keyInputField setSelectedTextRange:textRange];

    [self refreshTypedTextPreview];
}

// Empties the hidden text field, forgetting the text we mirror to the host
- (void)resetKeyboardInput {
    typedText = @"";
    [self showTypedText];
}

- (void)toolbarButtonClicked:(UIButton *)sender {
    BOOL isToggleable = [objc_getAssociatedObject(sender, "isToggleable") boolValue];
    BOOL isOn = [objc_getAssociatedObject(sender, "isOn") boolValue];
    if (isToggleable){
        isOn = !isOn;
        // Update the button's appearance based on its new state
        if (isOn) {
            sender.backgroundColor = [UIColor lightGrayColor];
        } else {
            sender.backgroundColor = [UIColor blackColor];
        }
    }
    // Update the new on/off state of the button
    objc_setAssociatedObject(sender, "isOn", @(isOn), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Get the keyCode parameter and convert to short for key press event
    short keyCode = [objc_getAssociatedObject(sender, "keyCode") shortValue];
    // Close keyboard if done button clicked
    if (!keyCode) {
        [keyInputField resignFirstResponder];
        isInputingText = false;
    }
    else {
        // Send key press event using keyCode parameter, toggle if necessary
        if (isToggleable){
            if (isOn){
                [self queueKey:keyCode action:KEY_ACTION_DOWN];
                [keysDown addObject:@(keyCode)];
            } else {
                [self queueKey:keyCode action:KEY_ACTION_UP];
                [keysDown removeObject:@(keyCode)];
            }
        }
        else {
            [self queueKeyPress:keyCode];
        }
        
        // Tab and Escape leave the current text box on the host
        if (keyCode == 0x09 || keyCode == 0x1B) {
            [self resetKeyboardInput];
        }
    }
}

- (BOOL)handleMouseButtonEvent:(int)buttonAction forTouches:(NSSet *)touches withEvent:(UIEvent *)event {
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        UITouch* touch = [touches anyObject];
        if (touch.type == UITouchTypeIndirectPointer) {
            if (@available(iOS 14.0, *)) {
                if ([GCMouse current] != nil) {
                    // We'll handle this with GCMouse. Do nothing here.
                    return YES;
                }
            }
            
            UIEventButtonMask normalizedButtonMask;
            
            // iOS 14 includes the released button in the buttonMask for the release
            // event, while iOS 13 does not. Normalize that behavior here.
            if (@available(iOS 14.0, *)) {
                if (buttonAction == BUTTON_ACTION_RELEASE) {
                    normalizedButtonMask = lastMouseButtonMask & ~event.buttonMask;
                }
                else {
                    normalizedButtonMask = event.buttonMask;
                }
            }
            else {
                normalizedButtonMask = event.buttonMask;
            }
            
            UIEventButtonMask changedButtons = lastMouseButtonMask ^ normalizedButtonMask;
                        
            for (int i = BUTTON_LEFT; i <= BUTTON_X2; i++) {
                UIEventButtonMask buttonFlag;
                
                switch (i) {
                    // Right and Middle are reversed from what iOS uses
                    case BUTTON_RIGHT:
                        buttonFlag = UIEventButtonMaskForButtonNumber(2);
                        break;
                    case BUTTON_MIDDLE:
                        buttonFlag = UIEventButtonMaskForButtonNumber(3);
                        break;
                        
                    default:
                        buttonFlag = UIEventButtonMaskForButtonNumber(i);
                        break;
                }
                
                if (changedButtons & buttonFlag) {
                    LiSendMouseButtonEvent(buttonAction, i);
                }
            }
            
            if (buttonAction == BUTTON_ACTION_PRESS && changedButtons != 0) {
                [self hostClickedAt:[touch locationInView:self]];
            }

            lastMouseButtonMask = normalizedButtonMask;
            return YES;
        }
    }
#endif
    
    return NO;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                if ([self sendStylusEvent:touch]) {
                    return;
                }
            }
        }
        
        UITouch *touch = [touches anyObject];
        if (touch.type == UITouchTypeIndirectPointer) {
            if (@available(iOS 14.0, *)) {
                if ([GCMouse current] != nil) {
                    // We'll handle this with GCMouse. Do nothing here.
                    return;
                }
            }
            
            // We must handle this event to properly support
            // drags while the middle, X1, or X2 mouse buttons are
            // held down. For some reason, left and right buttons
            // don't require this, but we do it anyway for them too.
            // Cursor movement without a button held down is handled
            // in pointerInteraction:regionForRequest:defaultRegion.
            [self updateCursorLocation:[touch locationInView:self] isMouse:YES];
            return;
        }
    }
#endif
    
    hasUserInteracted = YES;
    
    if (![onScreenControls handleTouchMovedEvent:touches]) {
        [touchHandler touchesMoved:touches withEvent:event];
    }
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    
    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            // For now, we'll treated it as handled if we handle at least one of the
            // UIPress events inside the set.
            if ([KeyboardSupport sendKeyEventForPress:press down:YES]) {
                // This will prevent the legacy UITextField from receiving the event
                handled = YES;
            }
        }
    }
    
    if (!handled) {
        [super pressesBegan:presses withEvent:event];
    }
    else if (!keyInputField.isFirstResponder) {
        // A hardware keyboard changed the text on the host without us
        [self resetKeyboardInput];
    }
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    
    if (@available(iOS 13.4, tvOS 13.4, *)) {
        for (UIPress* press in presses) {
            // For now, we'll treated it as handled if we handle at least one of the
            // UIPress events inside the set.
            if ([KeyboardSupport sendKeyEventForPress:press down:NO]) {
                // This will prevent the legacy UITextField from receiving the event
                handled = YES;
            }
        }
    }
    
    if (!handled) {
        [super pressesEnded:presses withEvent:event];
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    if ([self handleMouseButtonEvent:BUTTON_ACTION_RELEASE
                          forTouches:touches
                           withEvent:event]) {
        // If it's a mouse event, we're done
        return;
    }
    
    Log(LOG_D, @"Touch up");
    
    hasUserInteracted = YES;
    
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                if ([self sendStylusEvent:touch]) {
                    return;
                }
            }
        }
    }
#endif
    
    if (![onScreenControls handleTouchUpEvent:touches]) {
        [touchHandler touchesEnded:touches withEvent:event];
    }
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [touchHandler touchesCancelled:touches withEvent:event];
    [self handleMouseButtonEvent:BUTTON_ACTION_RELEASE
                      forTouches:touches
                       withEvent:event];
#if !TARGET_OS_TV
    if (@available(iOS 13.4, *)) {
        for (UITouch* touch in touches) {
            if (touch.type == UITouchTypePencil) {
                [self sendStylusEvent:touch];
            }
        }
    }
#endif
}

#if !TARGET_OS_TV
- (void) updateCursorLocation:(CGPoint)location isMouse:(BOOL)isMouse {
    CGPoint normalizedLocation = [self adjustCoordinatesForVideoArea:location];
    CGSize videoSize = [self getVideoAreaSize];
    
    // Send the mouse position relative to the video region if it has changed
    // if we're receiving coordinates from a real mouse.
    //
    // NB: It is important for functionality (not just optimization) to only
    // send it if the value has changed. We will receive one of these events
    // any time the user presses a modifier key, which can result in errant
    // mouse motion when using a Citrix X1 mouse.
    if (normalizedLocation.x != lastMouseX || normalizedLocation.y != lastMouseY || !isMouse) {
        if (lastMouseX != 0 || lastMouseY != 0 || !isMouse) {
            LiSendMousePositionEvent(normalizedLocation.x, normalizedLocation.y, videoSize.width, videoSize.height);
        }
        
        if (isMouse) {
            lastMouseX = normalizedLocation.x;
            lastMouseY = normalizedLocation.y;
        }
    }
}

- (UIPointerRegion *)pointerInteraction:(UIPointerInteraction *)interaction
                       regionForRequest:(UIPointerRegionRequest *)request
                          defaultRegion:(UIPointerRegion *)defaultRegion API_AVAILABLE(ios(13.4)) {
    if (@available(iOS 14.0, *)) {
        if ([GCMouse current] != nil) {
            // We'll handle this with GCMouse. Do nothing here.
            return nil;
        }
    }
    
    // This logic mimics what iOS does with AVLayerVideoGravityResizeAspect
    CGSize videoSize;
    CGPoint videoOrigin;
    if (self.bounds.size.width > self.bounds.size.height * streamAspectRatio) {
        videoSize = CGSizeMake(self.bounds.size.height * streamAspectRatio, self.bounds.size.height);
    } else {
        videoSize = CGSizeMake(self.bounds.size.width, self.bounds.size.width / streamAspectRatio);
    }
    videoOrigin = CGPointMake(self.bounds.size.width / 2 - videoSize.width / 2,
                              self.bounds.size.height / 2 - videoSize.height / 2);
    
    // Move the cursor on the host if no buttons are pressed.
    // Motion with buttons pressed in handled in touchesMoved:
    if (lastMouseButtonMask == 0) {
        [self updateCursorLocation:request.location isMouse:YES];
    }
    
    // The pointer interaction should cover the video region only
    return [UIPointerRegion regionWithRect:CGRectMake(videoOrigin.x, videoOrigin.y, videoSize.width, videoSize.height) identifier:nil];
}

- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction styleForRegion:(UIPointerRegion *)region  API_AVAILABLE(ios(13.4)) {
    // Always hide the mouse cursor over our stream view
    return [UIPointerStyle hiddenPointerStyle];
}

- (void)mouseWheelMovedContinuous:(UIPanGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            break;
        
        case UIGestureRecognizerStateEnded:
        default:
            // Ignore recognition failure and other states
            lastScrollTranslation = CGPointMake(0, 0);
            return;
    }
    
    CGPoint currentScrollTranslation = [gesture translationInView:self];
    const short translationMultiplier = 120 * 20; // WHEEL_DELTA * 20
    
    {
        short translationDeltaY = ((currentScrollTranslation.y - lastScrollTranslation.y) / self.bounds.size.height) * translationMultiplier;
        if (translationDeltaY != 0) {
            LiSendHighResScrollEvent(translationDeltaY);
            lastScrollTranslation = currentScrollTranslation;
        }
    }

    {
        short translationDeltaX = ((currentScrollTranslation.x - lastScrollTranslation.x) / self.bounds.size.width) * translationMultiplier;
        if (translationDeltaX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHighResHScrollEvent(-translationDeltaX);
            lastScrollTranslation = currentScrollTranslation;
        }
    }
}

- (void)mouseWheelMovedDiscrete:(UIPanGestureRecognizer *)gesture {
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged:
            break;
        
        case UIGestureRecognizerStateEnded:
        default:
            // Ignore recognition failure and other states
            lastScrollTranslation = CGPointMake(0, 0);
            return;
    }
    
    // Using velocityInView is 0 for discrete scroll events
    // when scrolling very slowly, but translationInView does work.
    CGPoint currentScrollTranslation = [gesture translationInView:self];
    
    {
        short translationDeltaY = currentScrollTranslation.y - lastScrollTranslation.y;
        if (translationDeltaY != 0) {
            LiSendScrollEvent(translationDeltaY > 0 ? 1 : -1);
        }
    }

    {
        short translationDeltaX = currentScrollTranslation.x - lastScrollTranslation.x;
        if (translationDeltaX != 0) {
            // Direction is reversed from vertical scrolling
            LiSendHScrollEvent(translationDeltaX < 0 ? 1 : -1);
        }
    }
    
    lastScrollTranslation = currentScrollTranslation;
}

#endif

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (@available(iOS 13.0, *)) {
        // Disable the 3 finger tap gestures that trigger the copy/paste/undo toolbar on iOS 13+
        return gestureRecognizer.name == nil || ![gestureRecognizer.name hasPrefix:@"kbProductivity."];
    }
    else {
        return YES;
    }
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    // This method is called when the "Return" key is pressed.
    [self queueKeyPress:0x0d];
    [self resetKeyboardInput];
    return NO;
}

- (void)textFieldDidEndEditing:(UITextField *)textField {
    for (NSNumber* keyCode in keysDown) {
        [self queueKey:[keyCode shortValue] action:KEY_ACTION_UP];
    }
    [keysDown removeAllObjects];
    [self setNeedsLayout];
}

- (void)onKeyboardPressed:(UITextField *)textField {
    NSString* fieldText = textField.text;
    
    if (fieldText.length < KEYBOARD_SENTINEL.length &&
        (fieldText.length == 0 || [KEYBOARD_SENTINEL hasPrefix:fieldText])) {
        // Backspace ran into the sentinel, either because the field held nothing else
        // or because the keyboard deleted a whole word at once
        [self sendText:@"" afterDeleting:MAX((NSUInteger)1, [self characterCountOfText:typedText])];
        [self resetKeyboardInput];
        return;
    }
    
    if (![fieldText hasPrefix:KEYBOARD_SENTINEL]) {
        // The sentinel itself was edited, so we can't tell what changed
        [self resetKeyboardInput];
        return;
    }
    
    // Compare the field with what the host already has. Keyboards like Vietnamese Telex
    // rewrite earlier characters, so a keystroke isn't always a new character at the end.
    NSString* newText = [[fieldText substringFromIndex:KEYBOARD_SENTINEL.length] precomposedStringWithCanonicalMapping];
    NSUInteger unchangedLength = [self unchangedLengthFromText:typedText toText:newText];
    NSUInteger deleteCount = [self characterCountOfText:[typedText substringFromIndex:unchangedLength]];
    [self sendText:[newText substringFromIndex:unchangedLength] afterDeleting:deleteCount];
    
    // Keys pressed while Ctrl, Alt, or Windows is held are shortcuts, not text
    if ([keysDown containsObject:@(0xA2)] || [keysDown containsObject:@(0xA4)] || [keysDown containsObject:@(0x5B)]) {
        [self resetKeyboardInput];
        return;
    }
    
    typedText = newText;
    [self refreshTypedTextPreview];
}

// How much of the start of two strings matches, without splitting a character in half
- (NSUInteger)unchangedLengthFromText:(NSString *)oldText toText:(NSString *)newText {
    NSUInteger length = 0;
    NSUInteger limit = MIN(oldText.length, newText.length);
    while (length < limit && [oldText characterAtIndex:length] == [newText characterAtIndex:length]) {
        length++;
    }
    if (length < oldText.length) {
        length = [oldText rangeOfComposedCharacterSequenceAtIndex:length].location;
    }
    if (length < newText.length) {
        length = [newText rangeOfComposedCharacterSequenceAtIndex:length].location;
    }
    return length;
}

// The number of backspaces needed to erase some text
- (NSUInteger)characterCountOfText:(NSString *)text {
    __block NSUInteger count = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences | NSStringEnumerationSubstringNotRequired
                          usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
                              count++;
                          }];
    return count;
}

// Everything typed goes through keyboardQueue, so the host receives it in order
- (void)sendText:(NSString *)text afterDeleting:(NSUInteger)deleteCount {
    // Letters sent as key presses go through the host's input method. While we type
    // Vietnamese here, a Telex input method there would hold them in a composition, and
    // our accented characters would land on the wrong side of the cursor. So we send
    // everything as text then, unless keys held on the bar make this a shortcut.
    BOOL typingVietnamese = NO;
#if !TARGET_OS_TV
    typingVietnamese = keysDown.count == 0 && [keyInputField.textInputMode.primaryLanguage hasPrefix:@"vi"];
#endif

    dispatch_async(keyboardQueue, ^{
        for (NSUInteger i = 0; i < deleteCount; i++) {
            LiSendKeyboardEvent(0x08, KEY_ACTION_DOWN, 0);
            usleep(10 * 1000);
            LiSendKeyboardEvent(0x08, KEY_ACTION_UP, 0);
        }

        // Check if any characters exist which can't be represented in a basic key event
        BOOL sendAsText = typingVietnamese;
        for (NSUInteger i = 0; i < [text length] && !sendAsText; i++) {
            sendAsText = [KeyboardSupport translateKeyEvent:[text characterAtIndex:i] withModifierFlags:0].keycode == 0;
        }
        
        if (sendAsText && text.length > 0) {
            // Send the entire string as UTF-8. moonlight-common-c holds it back
            // until the host has received the key events sent before it.
            const char* utf8String = [text UTF8String];
            LiSendUtf8TextEvent(utf8String, (int)strlen(utf8String));
            return;
        }
        
        // We didn't find any unknown characters, so send them all as basic key events
        for (NSUInteger i = 0; i < [text length]; i++) {
            struct KeyEvent event = [KeyboardSupport translateKeyEvent:[text characterAtIndex:i] withModifierFlags:0];
            [self performLowLevelEvent:event];
        }
    });
}

- (void)queueKey:(short)keyCode action:(char)action {
    dispatch_async(keyboardQueue, ^{
        LiSendKeyboardEvent(keyCode, action, 0);
    });
}

- (void)queueKeyPress:(short)keyCode {
    dispatch_async(keyboardQueue, ^{
        LiSendKeyboardEvent(keyCode, KEY_ACTION_DOWN, 0);
        usleep(50 * 1000);
        LiSendKeyboardEvent(keyCode, KEY_ACTION_UP, 0);
    });
}

- (void)specialCharPressed:(UIKeyCommand *)cmd {
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:0x20 withModifierFlags:[cmd modifierFlags]];
    event.keycode = [[dictCodes valueForKey:[cmd input]] intValue];
    [self sendLowLevelEvent:event];
}

- (void)keyPressed:(UIKeyCommand *)cmd {
    struct KeyEvent event = [KeyboardSupport translateKeyEvent:[[cmd input] characterAtIndex:0] withModifierFlags:[cmd modifierFlags]];
    [self sendLowLevelEvent:event];
}

- (void)sendLowLevelEvent:(struct KeyEvent)event {
    dispatch_async(keyboardQueue, ^{
        [self performLowLevelEvent:event];
    });
}

// Must be called on keyboardQueue
- (void)performLowLevelEvent:(struct KeyEvent)event {
    // When we want to send a modified key (like uppercase letters) we need to send the
    // modifier ("shift") seperately from the key itself.
    if (event.modifier != 0) {
        LiSendKeyboardEvent(event.modifierKeycode, KEY_ACTION_DOWN, event.modifier);
    }
    // Let the host know these are not (necessarily) normalized to US English scancodes
    LiSendKeyboardEvent2(event.keycode, KEY_ACTION_DOWN, event.modifier, SS_KBE_FLAG_NON_NORMALIZED);
    usleep(50 * 1000);
    LiSendKeyboardEvent2(event.keycode, KEY_ACTION_UP, event.modifier, SS_KBE_FLAG_NON_NORMALIZED);
    if (event.modifier != 0) {
        LiSendKeyboardEvent(event.modifierKeycode, KEY_ACTION_UP, event.modifier);
    }
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (NSArray<UIKeyCommand *> *)keyCommands
{
    NSString *charset = @"qwertyuiopasdfghjklzxcvbnm1234567890\t§[]\\'\"/.,`<>-´ç+`¡'º;ñ= ";
    
    NSMutableArray<UIKeyCommand *> * commands = [NSMutableArray<UIKeyCommand *> array];
    dictCodes = [[NSDictionary alloc] initWithObjectsAndKeys: [NSNumber numberWithInt: 0x0d], @"\r", [NSNumber numberWithInt: 0x08], @"\b", [NSNumber numberWithInt: 0x1b], UIKeyInputEscape, [NSNumber numberWithInt: 0x28], UIKeyInputDownArrow, [NSNumber numberWithInt: 0x26], UIKeyInputUpArrow, [NSNumber numberWithInt: 0x25], UIKeyInputLeftArrow, [NSNumber numberWithInt: 0x27], UIKeyInputRightArrow, nil];
    
    [charset enumerateSubstringsInRange:NSMakeRange(0, charset.length)
                                options:NSStringEnumerationByComposedCharacterSequences
                             usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:0 action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierShift action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierControl action:@selector(keyPressed:)]];
                                 [commands addObject:[UIKeyCommand keyCommandWithInput:substring modifierFlags:UIKeyModifierAlternate action:@selector(keyPressed:)]];
                             }];
    
    for (NSString *c in [dictCodes keyEnumerator]) {
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:0
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift | UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierShift | UIKeyModifierControl
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierControl
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierControl | UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:c
                                                modifierFlags:UIKeyModifierAlternate
                                                       action:@selector(specialCharPressed:)]];
    }
    
    return commands;
}

- (void)connectedStateDidChangeWithIdentifier:(NSUUID * _Nonnull)identifier isConnected:(BOOL)isConnected {
    NSLog(@"Citrix X1 mouse state change: %@ -> %s",
          identifier, isConnected ? "connected" : "disconnected");
}

- (void)mouseDidMoveWithIdentifier:(NSUUID * _Nonnull)identifier deltaX:(int16_t)deltaX deltaY:(int16_t)deltaY {
    accumulatedMouseDeltaX += deltaX / X1_MOUSE_SPEED_DIVISOR;
    accumulatedMouseDeltaY += deltaY / X1_MOUSE_SPEED_DIVISOR;
    
    short shortX = (short)accumulatedMouseDeltaX;
    short shortY = (short)accumulatedMouseDeltaY;
    
    if (shortX == 0 && shortY == 0) {
        return;
    }
    
    LiSendMouseMoveEvent(shortX, shortY);
    
    accumulatedMouseDeltaX -= shortX;
    accumulatedMouseDeltaY -= shortY;
}

- (int) buttonFromX1ButtonCode:(enum X1MouseButton)button {
    switch (button) {
        case X1MouseButtonLeft:
            return BUTTON_LEFT;
        case X1MouseButtonRight:
            return BUTTON_RIGHT;
        case X1MouseButtonMiddle:
            return BUTTON_MIDDLE;
        default:
            return -1;
    }
}

- (void)mouseDownWithIdentifier:(NSUUID * _Nonnull)identifier button:(enum X1MouseButton)button {
    LiSendMouseButtonEvent(BUTTON_ACTION_PRESS, [self buttonFromX1ButtonCode:button]);
}

- (void)mouseUpWithIdentifier:(NSUUID * _Nonnull)identifier button:(enum X1MouseButton)button {
    LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, [self buttonFromX1ButtonCode:button]);
}

- (void)wheelDidScrollWithIdentifier:(NSUUID * _Nonnull)identifier deltaZ:(int8_t)deltaZ {
    LiSendScrollEvent(deltaZ);
}

#if !TARGET_OS_TV
- (BOOL)isMultipleTouchEnabled {
    return YES;
}
#endif

@end
