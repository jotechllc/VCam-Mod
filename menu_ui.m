#import "vcam_menu.h"
#import "vcam_shared.h"
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <UIKit/UIKit.h>
#import <sys/stat.h>
#import <objc/message.h>
#import <objc/runtime.h>

@interface VCamMenuViewController : UIViewController <PHPickerViewControllerDelegate, UIGestureRecognizerDelegate>
- (void)setMenuVisible:(BOOL)visible;
@end

@interface VCamPassThroughView : UIView
@property (nonatomic, weak) UIView *floatingControl;
@property (nonatomic, weak) UIView *floatingPanel;
@property (nonatomic) BOOL menuVisible;
- (UIView *)interactiveSubviewAtPoint:(CGPoint)point;
@end

@implementation VCamPassThroughView
- (UIView *)interactiveSubviewAtPoint:(CGPoint)point {
    if (self.floatingControl && !self.floatingControl.hidden) {
        CGPoint controlPoint = [self.floatingControl convertPoint:point fromView:self];
        if (CGRectContainsPoint(self.floatingControl.bounds, controlPoint)) return self.floatingControl;
    }

    if (self.floatingPanel && !self.floatingPanel.hidden) {
        CGPoint panelPoint = [self.floatingPanel convertPoint:point fromView:self];
        if (CGRectContainsPoint(self.floatingPanel.bounds, panelPoint)) {
            UIView *candidate = [self.floatingPanel hitTest:panelPoint withEvent:nil];
            if (candidate) return candidate;
            return self.floatingPanel;
        }
    }
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    (void)event;
    if (self.menuVisible) return YES;
    return [self interactiveSubviewAtPoint:point] != nil;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.menuVisible) return [super hitTest:point withEvent:event];
    return [self interactiveSubviewAtPoint:point];
}
@end

@interface VCamOverlayWindow : UIWindow
@end

@implementation VCamOverlayWindow
- (BOOL)canBecomeKeyWindow { return YES; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    VCamPassThroughView *rootView = (VCamPassThroughView *)self.rootViewController.view;
    if (rootView && !rootView.menuVisible) {
        CGPoint rootPoint = [rootView convertPoint:point fromView:self];
        return [rootView hitTest:rootPoint withEvent:event];
    }
    return [super hitTest:point withEvent:event];
}
@end

static VCamOverlayWindow *sOverlayWindow = nil;
// Keep a weak reference to the SpringBoard window that was active before VCam
// temporarily presents its menu. The always-on pass-through overlay must not
// become the key window, otherwise its full-screen controller can participate
// in SpringBoard orientation decisions.
static __weak UIWindow *sPreviousKeyWindow = nil;
static BOOL sMenuVisible = NO;
static BOOL sPendingMenuPresentation = NO;
static NSUInteger sOverlayInstallAttempts = 0;
static NSString * const VCamMoveStepKey = @"MoveStep";
static NSString * const VCamZoomStepKey = @"ZoomStep";
static const CGFloat VCamMoveSteps[] = {0.005, 0.01, 0.02, 0.05, 0.10};
static const CGFloat VCamZoomSteps[] = {0.01, 0.02, 0.05, 0.10, 0.20, 0.50};
static const NSUInteger VCamMoveStepCount = sizeof(VCamMoveSteps) / sizeof(VCamMoveSteps[0]);
static const NSUInteger VCamZoomStepCount = sizeof(VCamZoomSteps) / sizeof(VCamZoomSteps[0]);

static CGFloat VCamSelectedStep(NSString *key, const CGFloat *steps, NSUInteger count, CGFloat fallback) {
    id stored = VCamCopySetting(key);
    if (![stored respondsToSelector:@selector(doubleValue)]) return fallback;

    CGFloat value = [stored doubleValue];
    NSUInteger bestIndex = 0;
    CGFloat bestDistance = CGFLOAT_MAX;
    for (NSUInteger index = 0; index < count; index++) {
        CGFloat distance = fabs(value - steps[index]);
        if (distance < bestDistance) {
            bestDistance = distance;
            bestIndex = index;
        }
    }
    return steps[bestIndex];
}

static CGFloat VCamCurrentMoveStep(void) {
    return VCamSelectedStep(VCamMoveStepKey, VCamMoveSteps, VCamMoveStepCount, 0.05);
}

static CGFloat VCamCurrentZoomStep(void) {
    return VCamSelectedStep(VCamZoomStepKey, VCamZoomSteps, VCamZoomStepCount, 0.10);
}
static NSString * const VCamMovieTypeIdentifier = @"public.movie";
static NSString * const VCamImageTypeIdentifier = @"public.image";
static NSString * const VCamOffsetCoordinateVersionKey = @"OffsetCoordinateVersion";

// Older builds stored Y in Core Image's Y-up coordinate space. New builds
// store both offsets in screen coordinates (UIKit's Y-down space), so migrate
// the old Y value once to preserve the current on-screen position.
static void VCamMigrateOffsetCoordinatesIfNeeded(void) {
    NSInteger version = [VCamCopySetting(VCamOffsetCoordinateVersionKey) integerValue];
    if (version >= 1) return;

    id oldYValue = VCamCopySetting(VCamOffsetYKey);
    if ([oldYValue respondsToSelector:@selector(doubleValue)]) {
        VCamSetSetting(VCamOffsetYKey, @(-[oldYValue doubleValue]));
    }
    VCamSetSetting(VCamOffsetCoordinateVersionKey, @1);
}

static UIButton *VCamMakeButton(NSString *title, UIColor *background, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.backgroundColor = background;
    button.layer.cornerRadius = 11.0;
    button.layer.masksToBounds = YES;
    button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    button.contentEdgeInsets = UIEdgeInsetsMake(9, 10, 9, 10);
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    return button;
}

static UIButton *VCamMakeIconButton(NSString *symbolName, NSString *accessibilityLabel, id target, SEL action) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *image = [UIImage systemImageNamed:symbolName];
    [button setImage:image forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    button.layer.cornerRadius = 9.0;
    button.layer.masksToBounds = YES;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.widthAnchor constraintEqualToConstant:34.0].active = YES;
    [button.heightAnchor constraintEqualToConstant:34.0].active = YES;
    button.accessibilityLabel = accessibilityLabel;
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

static UILabel *VCamMakeLabel(NSString *text, UIFont *font, UIColor *color) {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

@interface VCamJoystickView : UIView
- (void)resetKnob;
@property (nonatomic, copy, nullable) void (^onMove)(CGFloat normalizedX, CGFloat normalizedY);
@property (nonatomic, copy, nullable) void (^onEnd)(void);
@end

@implementation VCamJoystickView {
    UIView *_knob;
    CGFloat _radius;
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return self;
    self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.layer.cornerRadius = CGRectGetWidth(frame) / 2.0;
    self.layer.borderWidth = 1.0;
    self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.25].CGColor;
    self.userInteractionEnabled = YES;
    _radius = MIN(CGRectGetWidth(frame), CGRectGetHeight(frame)) * 0.5 - 4.0;
    _knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 34, 34)];
    _knob.backgroundColor = [UIColor colorWithRed:0.25 green:0.72 blue:1.0 alpha:1.0];
    _knob.layer.cornerRadius = 17.0;
    _knob.layer.shadowColor = UIColor.blackColor.CGColor;
    _knob.layer.shadowOpacity = 0.35;
    _knob.layer.shadowRadius = 4.0;
    _knob.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    [self addSubview:_knob];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.cornerRadius = MIN(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds)) / 2.0;
    _radius = MIN(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds)) * 0.5 - 4.0;
    if (!self.gestureRecognizers.count) {
        // Keep knob centered until the first drag.
        _knob.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self moveKnobWithTouch:touches.anyObject];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self moveKnobWithTouch:touches.anyObject];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self resetKnob];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self resetKnob];
}

- (void)moveKnobWithTouch:(UITouch *)touch {
    if (!touch) return;
    CGPoint point = [touch locationInView:self];
    CGPoint center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    CGFloat dx = point.x - center.x;
    CGFloat dy = point.y - center.y;
    CGFloat distance = hypot(dx, dy);
    if (distance > _radius && distance > 0.001) {
        dx = dx * (_radius / distance);
        dy = dy * (_radius / distance);
    }
    _knob.center = CGPointMake(center.x + dx, center.y + dy);
    CGFloat nx = (CGFloat)(dx / MAX(_radius, 1.0));
    CGFloat ny = (CGFloat)(dy / MAX(_radius, 1.0));
    if (self.onMove) self.onMove(nx, ny);
}

- (void)resetKnob {
    [UIView animateWithDuration:0.12 animations:^{
        self->_knob.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    }];
    if (self.onEnd) self.onEnd();
}
@end

@implementation VCamMenuViewController {
    UILabel *_statusLabel;
    UILabel *_diagnosticLabel;
    UIButton *_toggleButton;
    UIButton *_controlVisibilityButton;
    UIButton *_videoButton;
    UIButton *_mirrorButton;
    UIButton *_loopButton;
    UIButton *_fillButton;
    UIButton *_frontButton;
    UIButton *_backButton;
    UIButton *_bothButton;
    UISlider *_zoomSlider;
    UILabel *_zoomValueLabel;
    VCamJoystickView *_joystick;
    CGFloat _liveOffsetX;
    CGFloat _liveOffsetY;
    BOOL _hasLiveOffsets;
    CFTimeInterval _lastJoystickPublishAt;
    UIButton *_logsButton;
    UIButton *_settingsButton;
    UIButton *_effectsButton;
    UIStackView *_settingsContainer;
    UIStackView *_effectsContainer;
    UILabel *_movementStepLabel;
    UILabel *_zoomStepLabel;
    UILabel *_brightnessLabel;
    UILabel *_contrastLabel;
    UILabel *_saturationLabel;
    UILabel *_chromaLabel;
    UILabel *_opacityLabel;
    UISlider *_movementStepSlider;
    UISlider *_zoomStepSlider;
    UISlider *_brightnessSlider;
    UISlider *_contrastSlider;
    UISlider *_saturationSlider;
    UISlider *_chromaSimilaritySlider;
    UISlider *_opacitySlider;
    UIButton *_chromaToggleButton;
    UIButton *_chromaGreenButton;
    UIButton *_chromaBlueButton;
    UIVisualEffectView *_panelBlur;
    UILabel *_injectionWarningLabel;
    UILabel *_dragHandleLabel;
    UIView *_dragChrome;
    UIScrollView *_menuScrollView;
    CGFloat _panelScale;
    CGPoint _panelTranslation;
    CGFloat _panelOrientationAngle;
    UIButton *_backdrop;
    UIView *_panel;
    NSLayoutConstraint *_panelWidthConstraint;
    NSLayoutConstraint *_panelHeightConstraint;
    UIStackView *_logsContainer;
    VCamPassThroughView *_passThroughView;
    UIButton *_floatingControl;
    UIView *_floatingPanel;
    CGPoint _floatingStartCenter;
    NSTimer *_diagnosticTimer;
}

// The overlay is attached to SpringBoard's scene for its entire lifetime.
// UIKit otherwise treats this full-screen controller as an autorotating
// participant in the scene and may rotate the Home Screen when device
// orientation changes. SpringBoard on this iPhone should remain portrait;
// this controller must never request or advertise landscape support.
- (BOOL)shouldAutorotate {
    return NO;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskPortrait;
}

- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationPortrait;
}

- (void)loadView {
    _passThroughView = [[VCamPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    _passThroughView.backgroundColor = UIColor.clearColor;
    self.view = _passThroughView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    VCamMigrateOffsetCoordinatesIfNeeded();
    // Preserve the original product behavior for existing installations while
    // exposing looping as an explicit control in VCam Studio.
    if (!VCamCopySetting(VCamLoopVideoKey)) VCamSetSetting(VCamLoopVideoKey, @YES);
    if (!VCamCopySetting(VCamMirroredKey)) VCamSetSetting(VCamMirroredKey, @NO);

    _backdrop = [UIButton buttonWithType:UIButtonTypeCustom];
    _backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    _backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.48];
    [_backdrop addTarget:self action:@selector(closeMenu) forControlEvents:UIControlEventTouchUpInside];
    _backdrop.hidden = YES;
    [self.view addSubview:_backdrop];
    [NSLayoutConstraint activateConstraints:@[
        [_backdrop.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backdrop.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_backdrop.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backdrop.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    blur.translatesAutoresizingMaskIntoConstraints = NO;
    blur.layer.cornerRadius = 22;
    blur.layer.masksToBounds = YES;
    blur.layer.borderWidth = 1.4;
    blur.layer.borderColor = [UIColor colorWithRed:0.25 green:0.85 blue:0.90 alpha:0.75].CGColor;
    _panel = blur;
    _panelBlur = blur;
    _panel.hidden = YES;
    [self.view addSubview:blur];
    CGFloat panelWidth = MIN(UIScreen.mainScreen.bounds.size.width - 28.0, 360.0);
    CGFloat panelHeight = MIN(UIScreen.mainScreen.bounds.size.height - 56.0, 560.0);
    _panelWidthConstraint = [blur.widthAnchor constraintEqualToConstant:panelWidth];
    _panelHeightConstraint = [blur.heightAnchor constraintEqualToConstant:panelHeight];
    [NSLayoutConstraint activateConstraints:@[
        [blur.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [blur.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        _panelWidthConstraint,
        _panelHeightConstraint
    ]];

    // Fixed drag chrome outside the scroll view so dragging never fights scrolling.
    UIView *dragChrome = [[UIView alloc] init];
    dragChrome.translatesAutoresizingMaskIntoConstraints = NO;
    dragChrome.backgroundColor = [UIColor colorWithWhite:1 alpha:0.04];
    _dragChrome = dragChrome;
    [blur.contentView addSubview:dragChrome];

    UIStackView *header = [[UIStackView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 8;
    UIStackView *titleGroup = [[UIStackView alloc] init];
    titleGroup.axis = UILayoutConstraintAxisVertical;
    titleGroup.alignment = UIStackViewAlignmentLeading;
    titleGroup.spacing = 1;
    UILabel *title = VCamMakeLabel(@"VCam Studio", [UIFont systemFontOfSize:22 weight:UIFontWeightBold], UIColor.whiteColor);
    UILabel *byline = VCamMakeLabel(@"Studio controls · media · framing · effects", [UIFont systemFontOfSize:11 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.58]);
    [titleGroup addArrangedSubview:title];
    [titleGroup addArrangedSubview:byline];
    [header addArrangedSubview:titleGroup];
    [header addArrangedSubview:[[UIView alloc] init]];
    UIButton *close = VCamMakeButton(@"✕", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(closeMenu));
    [close.widthAnchor constraintEqualToConstant:42].active = YES;
    [header addArrangedSubview:close];
    [dragChrome addSubview:header];

    _dragHandleLabel = VCamMakeLabel(@"⠿  Drag anywhere here  ·  Pinch panel to resize", [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold], [UIColor colorWithWhite:1 alpha:0.70]);
    _dragHandleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _dragHandleLabel.textAlignment = NSTextAlignmentCenter;
    _dragHandleLabel.userInteractionEnabled = YES;
    [dragChrome addSubview:_dragHandleLabel];

    [NSLayoutConstraint activateConstraints:@[
        [dragChrome.leadingAnchor constraintEqualToAnchor:blur.contentView.leadingAnchor],
        [dragChrome.trailingAnchor constraintEqualToAnchor:blur.contentView.trailingAnchor],
        [dragChrome.topAnchor constraintEqualToAnchor:blur.contentView.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:dragChrome.leadingAnchor constant:16],
        [header.trailingAnchor constraintEqualToAnchor:dragChrome.trailingAnchor constant:-16],
        [header.topAnchor constraintEqualToAnchor:dragChrome.topAnchor constant:14],
        [_dragHandleLabel.leadingAnchor constraintEqualToAnchor:dragChrome.leadingAnchor constant:16],
        [_dragHandleLabel.trailingAnchor constraintEqualToAnchor:dragChrome.trailingAnchor constant:-16],
        [_dragHandleLabel.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:10],
        [_dragHandleLabel.bottomAnchor constraintEqualToAnchor:dragChrome.bottomAnchor constant:-10]
    ]];

    UIScrollView *scrollView = [[UIScrollView alloc] init];
    scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    scrollView.alwaysBounceVertical = YES;
    scrollView.delaysContentTouches = NO;
    _menuScrollView = scrollView;
    [blur.contentView addSubview:scrollView];
    [NSLayoutConstraint activateConstraints:@[
        [scrollView.leadingAnchor constraintEqualToAnchor:blur.contentView.leadingAnchor],
        [scrollView.trailingAnchor constraintEqualToAnchor:blur.contentView.trailingAnchor],
        [scrollView.topAnchor constraintEqualToAnchor:dragChrome.bottomAnchor],
        [scrollView.bottomAnchor constraintEqualToAnchor:blur.contentView.bottomAnchor]
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scrollView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor constant:-32]
    ]];

    _statusLabel = VCamMakeLabel(@"No replacement media selected", [UIFont systemFontOfSize:13], [UIColor colorWithWhite:1 alpha:0.72]);
    [stack addArrangedSubview:_statusLabel];

    _injectionWarningLabel = VCamMakeLabel(@"", [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold], [UIColor colorWithRed:1 green:0.80 blue:0.35 alpha:1]);
    _injectionWarningLabel.numberOfLines = 0;
    _injectionWarningLabel.hidden = YES;
    [stack addArrangedSubview:_injectionWarningLabel];

    UIButton *chooseButton = VCamMakeButton(@"Choose Photo / Video", [UIColor colorWithRed:0.20 green:0.42 blue:0.86 alpha:1], self, @selector(chooseMedia));
    [stack addArrangedSubview:chooseButton];
    UIButton *resyncButton = VCamMakeButton(@"Force Sync to Camera", [UIColor colorWithRed:0.18 green:0.45 blue:0.55 alpha:1], self, @selector(forceSyncToCamera));
    [stack addArrangedSubview:resyncButton];
    UIButton *resetAllButton = VCamMakeButton(@"Reset Framing & Effects", [UIColor colorWithWhite:1 alpha:0.14], self, @selector(resetMediaToNormal));
    [stack addArrangedSubview:resetAllButton];

    _toggleButton = VCamMakeButton(@"Enable Replacement", [UIColor colorWithRed:0.13 green:0.52 blue:0.32 alpha:1], self, @selector(toggleReplacement));
    [stack addArrangedSubview:_toggleButton];

    UIStackView *quickOptions = [[UIStackView alloc] init];
    quickOptions.axis = UILayoutConstraintAxisHorizontal;
    quickOptions.spacing = 8;
    quickOptions.distribution = UIStackViewDistributionFillEqually;
    UIButton *mirrorOption = VCamMakeButton(@"Mirror: Off", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleMirror));
    mirrorOption.tag = 701;
    UIButton *loopOption = VCamMakeButton(@"Loop: On", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleVideoLoop));
    loopOption.tag = 702;
    [quickOptions addArrangedSubview:mirrorOption];
    [quickOptions addArrangedSubview:loopOption];
    [stack addArrangedSubview:quickOptions];

    UILabel *cameraTargetTitle = VCamMakeLabel(@"Replace on camera", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.72]);
    [stack addArrangedSubview:cameraTargetTitle];
    UIStackView *cameraTargetRow = [[UIStackView alloc] init];
    cameraTargetRow.axis = UILayoutConstraintAxisHorizontal;
    cameraTargetRow.spacing = 8;
    cameraTargetRow.distribution = UIStackViewDistributionFillEqually;
    _frontButton = VCamMakeButton(@"Front", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectFrontCamera));
    _backButton = VCamMakeButton(@"Back", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectBackCamera));
    _bothButton = VCamMakeButton(@"Both", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectBothCameras));
    [cameraTargetRow addArrangedSubview:_frontButton];
    [cameraTargetRow addArrangedSubview:_backButton];
    [cameraTargetRow addArrangedSubview:_bothButton];
    [stack addArrangedSubview:cameraTargetRow];

    _controlVisibilityButton = VCamMakeButton(@"Hide Control", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleFloatingControlVisibility));
    [stack addArrangedSubview:_controlVisibilityButton];
    UIButton *openControls = VCamMakeButton(@"Open Movement Controls", [UIColor colorWithRed:0.12 green:0.55 blue:0.62 alpha:1], self, @selector(showFloatingControls));
    [stack addArrangedSubview:openControls];

    _settingsButton = VCamMakeButton(@"Settings", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleSettings));
    [stack addArrangedSubview:_settingsButton];

    UIStackView *settingsStack = [[UIStackView alloc] init];
    settingsStack.axis = UILayoutConstraintAxisVertical;
    settingsStack.spacing = 8;
    settingsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _settingsContainer = settingsStack;
    _settingsContainer.hidden = YES;
    _settingsContainer.layoutMargins = UIEdgeInsetsMake(10, 12, 10, 12);
    _settingsContainer.preservesSuperviewLayoutMargins = NO;
    _settingsContainer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.20];
    _settingsContainer.layer.cornerRadius = 12;
    [_settingsContainer setLayoutMarginsRelativeArrangement:YES];
    [stack addArrangedSubview:_settingsContainer];

    UILabel *settingsTitle = VCamMakeLabel(@"Control sensitivity", [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold], UIColor.whiteColor);
    [_settingsContainer addArrangedSubview:settingsTitle];

    _movementStepLabel = VCamMakeLabel(@"Movement per tap", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_settingsContainer addArrangedSubview:_movementStepLabel];
    _movementStepSlider = [[UISlider alloc] init];
    _movementStepSlider.minimumValue = 0;
    _movementStepSlider.maximumValue = (float)(VCamMoveStepCount - 1);
    _movementStepSlider.value = 3;
    _movementStepSlider.continuous = NO;
    _movementStepSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [_movementStepSlider addTarget:self action:@selector(movementStepChanged:) forControlEvents:UIControlEventValueChanged];
    [_settingsContainer addArrangedSubview:_movementStepSlider];

    _zoomStepLabel = VCamMakeLabel(@"Zoom per tap", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_settingsContainer addArrangedSubview:_zoomStepLabel];
    _zoomStepSlider = [[UISlider alloc] init];
    _zoomStepSlider.minimumValue = 0;
    _zoomStepSlider.maximumValue = (float)(VCamZoomStepCount - 1);
    _zoomStepSlider.value = 3;
    _zoomStepSlider.continuous = NO;
    _zoomStepSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [_zoomStepSlider addTarget:self action:@selector(zoomStepChanged:) forControlEvents:UIControlEventValueChanged];
    [_settingsContainer addArrangedSubview:_zoomStepSlider];

    UILabel *settingsHint = VCamMakeLabel(@"Smaller steps give finer control. Larger steps move or zoom faster.", [UIFont systemFontOfSize:11], [UIColor colorWithWhite:1 alpha:0.58]);
    [_settingsContainer addArrangedSubview:settingsHint];

    _opacityLabel = VCamMakeLabel(@"Control dimming", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_settingsContainer addArrangedSubview:_opacityLabel];
    _opacitySlider = [[UISlider alloc] init];
    _opacitySlider.minimumValue = 0.20;
    _opacitySlider.maximumValue = 1.0;
    _opacitySlider.value = 1.0;
    _opacitySlider.continuous = YES;
    [_opacitySlider addTarget:self action:@selector(opacityChanged:) forControlEvents:UIControlEventValueChanged];
    [_settingsContainer addArrangedSubview:_opacitySlider];
    UILabel *opacityHint = VCamMakeLabel(@"Lower opacity dims menus while filming so controls stay usable without blocking the scene.", [UIFont systemFontOfSize:11], [UIColor colorWithWhite:1 alpha:0.58]);
    [_settingsContainer addArrangedSubview:opacityHint];
    [self refreshStepSettings];

    _effectsButton = VCamMakeButton(@"Effects · Light · Chroma", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleEffects));
    [stack addArrangedSubview:_effectsButton];

    UIStackView *effectsStack = [[UIStackView alloc] init];
    effectsStack.axis = UILayoutConstraintAxisVertical;
    effectsStack.spacing = 8;
    effectsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _effectsContainer = effectsStack;
    _effectsContainer.hidden = YES;
    _effectsContainer.layoutMargins = UIEdgeInsetsMake(10, 12, 10, 12);
    _effectsContainer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.20];
    _effectsContainer.layer.cornerRadius = 12;
    [_effectsContainer setLayoutMarginsRelativeArrangement:YES];
    [stack addArrangedSubview:_effectsContainer];

    UILabel *effectsTitle = VCamMakeLabel(@"Look adjustments", [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold], UIColor.whiteColor);
    [_effectsContainer addArrangedSubview:effectsTitle];

    _brightnessLabel = VCamMakeLabel(@"Brightness", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_effectsContainer addArrangedSubview:_brightnessLabel];
    _brightnessSlider = [[UISlider alloc] init];
    _brightnessSlider.minimumValue = -0.45;
    _brightnessSlider.maximumValue = 0.45;
    _brightnessSlider.value = 0;
    _brightnessSlider.continuous = YES;
    [_brightnessSlider addTarget:self action:@selector(brightnessChanged:) forControlEvents:UIControlEventValueChanged];
    [_effectsContainer addArrangedSubview:_brightnessSlider];

    _contrastLabel = VCamMakeLabel(@"Contrast", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_effectsContainer addArrangedSubview:_contrastLabel];
    _contrastSlider = [[UISlider alloc] init];
    _contrastSlider.minimumValue = 0.6;
    _contrastSlider.maximumValue = 1.8;
    _contrastSlider.value = 1.0;
    _contrastSlider.continuous = YES;
    [_contrastSlider addTarget:self action:@selector(contrastChanged:) forControlEvents:UIControlEventValueChanged];
    [_effectsContainer addArrangedSubview:_contrastSlider];

    _saturationLabel = VCamMakeLabel(@"Saturation", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_effectsContainer addArrangedSubview:_saturationLabel];
    _saturationSlider = [[UISlider alloc] init];
    _saturationSlider.minimumValue = 0.0;
    _saturationSlider.maximumValue = 2.0;
    _saturationSlider.value = 1.0;
    _saturationSlider.continuous = YES;
    [_saturationSlider addTarget:self action:@selector(saturationChanged:) forControlEvents:UIControlEventValueChanged];
    [_effectsContainer addArrangedSubview:_saturationSlider];

    _chromaToggleButton = VCamMakeButton(@"Chroma Key: Off", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleChromaKey));
    [_effectsContainer addArrangedSubview:_chromaToggleButton];
    UIStackView *chromaColorRow = [self horizontalRow];
    _chromaGreenButton = VCamMakeButton(@"Green", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectChromaGreen));
    _chromaBlueButton = VCamMakeButton(@"Blue", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectChromaBlue));
    [chromaColorRow addArrangedSubview:_chromaGreenButton];
    [chromaColorRow addArrangedSubview:_chromaBlueButton];
    [_effectsContainer addArrangedSubview:chromaColorRow];
    _chromaLabel = VCamMakeLabel(@"Chroma sensitivity", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.82]);
    [_effectsContainer addArrangedSubview:_chromaLabel];
    _chromaSimilaritySlider = [[UISlider alloc] init];
    _chromaSimilaritySlider.minimumValue = 0.08;
    _chromaSimilaritySlider.maximumValue = 0.55;
    _chromaSimilaritySlider.value = 0.28;
    _chromaSimilaritySlider.continuous = YES;
    [_chromaSimilaritySlider addTarget:self action:@selector(chromaSimilarityChanged:) forControlEvents:UIControlEventValueChanged];
    [_effectsContainer addArrangedSubview:_chromaSimilaritySlider];
    UILabel *chromaHint = VCamMakeLabel(@"Chroma keys green/blue out of your media so the live camera shows through.", [UIFont systemFontOfSize:11], [UIColor colorWithWhite:1 alpha:0.58]);
    [_effectsContainer addArrangedSubview:chromaHint];
    [self refreshEffectsSettings];

    _logsButton = VCamMakeButton(@"View Logs", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleLogs));
    [stack addArrangedSubview:_logsButton];

    UIStackView *logsStack = [[UIStackView alloc] init];
    logsStack.axis = UILayoutConstraintAxisVertical;
    logsStack.spacing = 8;
    logsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _logsContainer = logsStack;
    _logsContainer.hidden = YES;
    [stack addArrangedSubview:_logsContainer];

    _diagnosticLabel = VCamMakeLabel(@"Checking camera service…", [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular], [UIColor colorWithWhite:1 alpha:0.84]);
    _diagnosticLabel.backgroundColor = [UIColor colorWithWhite:0 alpha:0.20];
    _diagnosticLabel.layer.cornerRadius = 10;
    _diagnosticLabel.layer.masksToBounds = YES;
    _diagnosticLabel.text = @"Checking camera service…";
    [_logsContainer addArrangedSubview:_diagnosticLabel];

    UIButton *copyDiagnostics = VCamMakeButton(@"Copy Logs", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(copyDiagnostics));
    [_logsContainer addArrangedSubview:copyDiagnostics];

    UILabel *footer = VCamMakeLabel(@"Tap the floating button for joystick/zoom controls. Long-press it for this menu. Volume Up+Down also toggles the menu.",
                                    [UIFont systemFontOfSize:12], [UIColor colorWithWhite:1 alpha:0.60]);
    [stack addArrangedSubview:footer];

    [self setupFloatingControl];
    _panelScale = 1.0;
    _panelTranslation = CGPointZero;
    _panelOrientationAngle = 0.0;

    // Only the chrome is draggable — a panel-wide pan can eat button taps
    // (Choose Photo / Video) depending on touch delivery order.
    UIPanGestureRecognizer *chromePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragMenuPanel:)];
    chromePan.maximumNumberOfTouches = 1;
    chromePan.cancelsTouchesInView = NO;
    chromePan.delegate = self;
    [_dragChrome addGestureRecognizer:chromePan];

    UIPinchGestureRecognizer *panelPinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinchMenuPanel:)];
    panelPinch.cancelsTouchesInView = NO;
    panelPinch.delegate = self;
    [_panel addGestureRecognizer:panelPinch];
    [self refreshStatus];

    // Keep the SpringBoard scene portrait-only (so Home Screen rotation is
    // unaffected), but rotate only the VCam menu panel to follow the physical
    // device orientation while the scene itself remains portrait.
    [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(deviceOrientationDidChange:)
                                                 name:UIDeviceOrientationDidChangeNotification
                                               object:nil];
    [self updatePanelForDeviceOrientation:UIDevice.currentDevice.orientation];
    [self setMenuVisible:NO];
}

- (UIStackView *)horizontalRow {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 7;
    row.distribution = UIStackViewDistributionFillEqually;
    return row;
}

- (UIView *)spacer {
    UIView *view = [[UIView alloc] init];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    return view;
}

- (void)setupFloatingControl {
    _floatingControl = [UIButton buttonWithType:UIButtonTypeSystem];
    [_floatingControl setImage:[UIImage systemImageNamed:@"slider.horizontal.3"] forState:UIControlStateNormal];
    _floatingControl.tintColor = UIColor.whiteColor;
    _floatingControl.accessibilityLabel = @"Open camera controls";
    _floatingControl.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
    _floatingControl.layer.cornerRadius = 19.0;
    _floatingControl.layer.borderWidth = 1;
    _floatingControl.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
    _floatingControl.layer.shadowColor = UIColor.blackColor.CGColor;
    _floatingControl.layer.shadowOpacity = 0.28;
    _floatingControl.layer.shadowRadius = 7;
    _floatingControl.layer.shadowOffset = CGSizeMake(0, 2);
    _floatingControl.frame = CGRectMake(UIScreen.mainScreen.bounds.size.width - 52.0,
                                        UIScreen.mainScreen.bounds.size.height * 0.62,
                                        38.0, 38.0);
    // Always show the floating button so movement controls stay one tap away.
    _floatingControl.hidden = NO;
    [_floatingControl addTarget:self action:@selector(showFloatingControls) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *openMenuPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(openMainMenuFromControl:)];
    openMenuPress.minimumPressDuration = 0.45;
    openMenuPress.cancelsTouchesInView = YES;
    [_floatingControl addGestureRecognizer:openMenuPress];
    [self.view addSubview:_floatingControl];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragFloatingControl:)];
    pan.cancelsTouchesInView = NO;
    [_floatingControl addGestureRecognizer:pan];

    UIVisualEffectView *panel = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    panel.frame = CGRectMake(0, 0, 250, 360);
    panel.layer.cornerRadius = 16;
    panel.layer.masksToBounds = YES;
    panel.layer.borderWidth = 1.2;
    panel.layer.borderColor = [UIColor colorWithRed:0.25 green:0.85 blue:0.90 alpha:0.85].CGColor;
    panel.hidden = YES;
    _floatingPanel = panel;
    [self.view addSubview:panel];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [panel.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:panel.contentView.leadingAnchor constant:10],
        [stack.trailingAnchor constraintEqualToAnchor:panel.contentView.trailingAnchor constant:-10],
        [stack.topAnchor constraintEqualToAnchor:panel.contentView.topAnchor constant:10],
        [stack.bottomAnchor constraintEqualToAnchor:panel.contentView.bottomAnchor constant:-10]
    ]];

    UILabel *title = VCamMakeLabel(@"Movement Controls", [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold], UIColor.whiteColor);
    [stack addArrangedSubview:title];

    UIStackView *cameraRow = [self horizontalRow];
    UIButton *front = VCamMakeButton(@"Front", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectFrontCamera));
    UIButton *back = VCamMakeButton(@"Back", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectBackCamera));
    UIButton *both = VCamMakeButton(@"Both", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(selectBothCameras));
    front.tag = 801; back.tag = 802; both.tag = 803;
    front.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    back.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    both.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [cameraRow addArrangedSubview:front];
    [cameraRow addArrangedSubview:back];
    [cameraRow addArrangedSubview:both];
    [stack addArrangedSubview:cameraRow];

    _zoomValueLabel = VCamMakeLabel(@"Zoom: 1.00×", [UIFont systemFontOfSize:12 weight:UIFontWeightMedium], [UIColor colorWithWhite:1 alpha:0.85]);
    [stack addArrangedSubview:_zoomValueLabel];
    UIStackView *zoomRow = [self horizontalRow];
    [zoomRow addArrangedSubview:VCamMakeIconButton(@"minus.magnifyingglass", @"Zoom out", self, @selector(zoomOut))];
    _zoomSlider = [[UISlider alloc] init];
    _zoomSlider.minimumValue = 0.1;
    _zoomSlider.maximumValue = 10.0;
    _zoomSlider.value = 1.0;
    _zoomSlider.continuous = YES;
    [_zoomSlider addTarget:self action:@selector(zoomSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [zoomRow addArrangedSubview:_zoomSlider];
    [zoomRow addArrangedSubview:VCamMakeIconButton(@"plus.magnifyingglass", @"Zoom in", self, @selector(zoomIn))];
    [stack addArrangedSubview:zoomRow];

    UIStackView *motionRow = [[UIStackView alloc] init];
    motionRow.axis = UILayoutConstraintAxisHorizontal;
    motionRow.spacing = 10;
    motionRow.alignment = UIStackViewAlignmentCenter;
    motionRow.distribution = UIStackViewDistributionFill;
    [stack addArrangedSubview:motionRow];

    _joystick = [[VCamJoystickView alloc] initWithFrame:CGRectMake(0, 0, 110, 110)];
    _joystick.translatesAutoresizingMaskIntoConstraints = NO;
    [_joystick.widthAnchor constraintEqualToConstant:110].active = YES;
    [_joystick.heightAnchor constraintEqualToConstant:110].active = YES;
    __weak typeof(self) weakSelf = self;
    _joystick.onMove = ^(CGFloat nx, CGFloat ny) {
        [weakSelf applyJoystickX:nx y:ny];
    };
    _joystick.onEnd = ^{
        [weakSelf flushJoystickOffsets];
    };
    [motionRow addArrangedSubview:_joystick];

    UIStackView *sideStack = [[UIStackView alloc] init];
    sideStack.axis = UILayoutConstraintAxisVertical;
    sideStack.spacing = 6;
    sideStack.distribution = UIStackViewDistributionFillEqually;
    [motionRow addArrangedSubview:sideStack];

    UIStackView *rotateRow = [self horizontalRow];
    [rotateRow addArrangedSubview:VCamMakeIconButton(@"rotate.left", @"Rotate left", self, @selector(rotateLeft))];
    [rotateRow addArrangedSubview:VCamMakeIconButton(@"rotate.right", @"Rotate right", self, @selector(rotateRight))];
    [sideStack addArrangedSubview:rotateRow];

    UIStackView *toolRow = [self horizontalRow];
    _mirrorButton = VCamMakeIconButton(@"rectangle.lefthalf.inset.filled", @"Mirror media", self, @selector(toggleMirror));
    [toolRow addArrangedSubview:_mirrorButton];
    [toolRow addArrangedSubview:VCamMakeIconButton(@"scope", @"Reset position", self, @selector(resetPosition))];
    [sideStack addArrangedSubview:toolRow];

    UIStackView *playRow = [self horizontalRow];
    _videoButton = VCamMakeIconButton(@"pause.fill", @"Pause video", self, @selector(toggleVideoPlayback));
    _loopButton = VCamMakeIconButton(@"repeat", @"Toggle video loop", self, @selector(toggleVideoLoop));
    [playRow addArrangedSubview:_videoButton];
    [playRow addArrangedSubview:_loopButton];
    [sideStack addArrangedSubview:playRow];

    UIStackView *bottomRow = [self horizontalRow];
    _fillButton = VCamMakeButton(@"Fill", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleFillMode));
    _fillButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [bottomRow addArrangedSubview:_fillButton];
    [bottomRow addArrangedSubview:VCamMakeButton(@"Menu", [UIColor colorWithRed:0.20 green:0.42 blue:0.86 alpha:1], self, @selector(openMainMenuFromTap))];
    [bottomRow addArrangedSubview:VCamMakeButton(@"Close", [UIColor colorWithWhite:1 alpha:0.12], self, @selector(toggleFloatingPanel))];
    [stack addArrangedSubview:bottomRow];

    _passThroughView.floatingControl = _floatingControl;
    _passThroughView.floatingPanel = _floatingPanel;
    [self updateControlVisibilityButton];
    [self updateVideoButton];
    [self updateTransformButtons];
    [self updateCameraTargetButtons];
    [self updateZoomControls];
    [self updateFillButton];
    [self.view bringSubviewToFront:_floatingPanel];
    [self.view bringSubviewToFront:_floatingControl];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutFloatingPanel];
}

- (void)layoutFloatingPanel {
    if (!_floatingPanel || !_floatingControl) return;
    CGFloat width = CGRectGetWidth(self.view.bounds);
    CGFloat height = CGRectGetHeight(self.view.bounds);
    CGRect buttonFrame = _floatingControl.frame;
    CGFloat panelWidth = CGRectGetWidth(_floatingPanel.bounds);
    CGFloat panelHeight = CGRectGetHeight(_floatingPanel.bounds);
    CGFloat x = CGRectGetMidX(buttonFrame) > width * 0.5 ? 12.0 : width - panelWidth - 12.0;
    CGFloat y = CGRectGetMinY(buttonFrame) > height * 0.55
        ? CGRectGetMinY(buttonFrame) - panelHeight - 10.0
        : CGRectGetMaxY(buttonFrame) + 10.0;
    x = MAX(8.0, MIN(width - panelWidth - 8.0, x));
    y = MAX(8.0, MIN(height - panelHeight - 8.0, y));
    _floatingPanel.frame = CGRectMake(x, y, panelWidth, panelHeight);
}

- (void)openMainMenuFromTap {
    [VCamMenuPresenter showMenu];
}

- (void)openMainMenuFromControl:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    [VCamMenuPresenter showMenu];
}

- (void)showFloatingControls {
    _floatingPanel.hidden = NO;
    [self layoutFloatingPanel];
    [self updateZoomControls];
    [self updateCameraTargetButtons];
    [self updateFillButton];
    [self updateTransformButtons];
    [self.view bringSubviewToFront:_floatingPanel];
    [self.view bringSubviewToFront:_floatingControl];
}

- (void)toggleFloatingPanel {
    _floatingPanel.hidden = !_floatingPanel.hidden;
    [self layoutFloatingPanel];
    if (!_floatingPanel.hidden) {
        [self updateZoomControls];
        [self updateCameraTargetButtons];
        [self updateFillButton];
        [self.view bringSubviewToFront:_floatingPanel];
    }
    [self.view bringSubviewToFront:_floatingControl];
}

- (void)ensureLiveOffsetsLoaded {
    if (_hasLiveOffsets) return;
    CGFloat liveX = 0.0;
    CGFloat liveY = 0.0;
    if (VCamReadLiveOffsets(&liveX, &liveY)) {
        _liveOffsetX = liveX;
        _liveOffsetY = liveY;
    } else {
        id xValue = VCamCopySetting(VCamOffsetXKey);
        id yValue = VCamCopySetting(VCamOffsetYKey);
        _liveOffsetX = [xValue respondsToSelector:@selector(doubleValue)] ? [xValue doubleValue] : 0.0;
        _liveOffsetY = [yValue respondsToSelector:@selector(doubleValue)] ? [yValue doubleValue] : 0.0;
    }
    _hasLiveOffsets = YES;
}

- (void)applyJoystickX:(CGFloat)nx y:(CGFloat)ny {
    // Joystick is screen-space: +X right, +Y down. Map onto buffer axes the
    // same way the D-pad does (portrait camera buffers are rotated).
    // CRITICAL: never write the settings plist or notify_post on every touch —
    // that was crashing SpringBoard / mediaserverd.
    [self ensureLiveOffsetsLoaded];
    CGFloat step = MAX(0.01, VCamCurrentMoveStep() * 1.8);
    _liveOffsetX = MAX(-1.0, MIN(1.0, _liveOffsetX + (-ny) * step));
    _liveOffsetY = MAX(-1.0, MIN(1.0, _liveOffsetY + nx * step));

    CFTimeInterval now = CACurrentMediaTime();
    if ((now - _lastJoystickPublishAt) < (1.0 / 30.0)) return;
    _lastJoystickPublishAt = now;
    VCamPublishLiveOffsets(_liveOffsetX, _liveOffsetY);
}

- (void)flushJoystickOffsets {
    [self ensureLiveOffsetsLoaded];
    VCamPublishLiveOffsets(_liveOffsetX, _liveOffsetY);
    // Persist once on finger-up only.
    VCamSetSetting(VCamOffsetXKey, @(_liveOffsetX));
    VCamSetSetting(VCamOffsetYKey, @(_liveOffsetY));
}

- (void)selectFrontCamera {
    VCamSetSetting(VCamCameraTargetKey, @"front");
    [self updateCameraTargetButtons];
}

- (void)selectBackCamera {
    VCamSetSetting(VCamCameraTargetKey, @"back");
    [self updateCameraTargetButtons];
}

- (void)selectBothCameras {
    VCamSetSetting(VCamCameraTargetKey, @"both");
    [self updateCameraTargetButtons];
}

- (void)updateCameraTargetButtons {
    NSString *target = VCamCopySetting(VCamCameraTargetKey);
    if (![target isKindOfClass:NSString.class] || target.length == 0) target = @"both";
    UIColor *idle = [UIColor colorWithWhite:1 alpha:0.12];
    UIColor *active = [UIColor colorWithRed:0.12 green:0.55 blue:0.62 alpha:1.0];
    void (^paint)(UIButton *, BOOL) = ^(UIButton *button, BOOL on) {
        if (!button) return;
        button.backgroundColor = on ? active : idle;
    };
    paint(_frontButton, [target isEqualToString:@"front"]);
    paint(_backButton, [target isEqualToString:@"back"]);
    paint(_bothButton, [target isEqualToString:@"both"]);
    paint([self.view viewWithTag:801], [target isEqualToString:@"front"]);
    paint([self.view viewWithTag:802], [target isEqualToString:@"back"]);
    paint([self.view viewWithTag:803], [target isEqualToString:@"both"]);
}

- (void)toggleFillMode {
    NSString *mode = VCamCopySetting(VCamFillModeKey);
    BOOL currentlyFill = ![mode isKindOfClass:NSString.class] || ![mode isEqualToString:@"fit"];
    VCamSetSetting(VCamFillModeKey, currentlyFill ? @"fit" : @"fill");
    [self updateFillButton];
}

- (void)updateFillButton {
    if (!_fillButton) return;
    NSString *mode = VCamCopySetting(VCamFillModeKey);
    BOOL fill = ![mode isKindOfClass:NSString.class] || ![mode isEqualToString:@"fit"];
    [_fillButton setTitle:(fill ? @"Fill" : @"Fit") forState:UIControlStateNormal];
    _fillButton.backgroundColor = fill
        ? [UIColor colorWithRed:0.12 green:0.55 blue:0.62 alpha:1.0]
        : [UIColor colorWithWhite:1 alpha:0.12];
}

- (void)zoomSliderChanged:(UISlider *)slider {
    CGFloat value = MAX(0.1, MIN(10.0, slider.value));
    VCamSetSetting(VCamZoomKey, @(value));
    [self updateZoomControls];
}

- (void)updateZoomControls {
    CGFloat zoom = [VCamCopySetting(VCamZoomKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamZoomKey) doubleValue] : 1.0;
    zoom = MAX(0.1, MIN(10.0, zoom));
    if (_zoomSlider && fabs(_zoomSlider.value - zoom) > 0.001) _zoomSlider.value = zoom;
    if (_zoomValueLabel) _zoomValueLabel.text = [NSString stringWithFormat:@"Zoom: %.2f×", zoom];
}

- (void)updateControlVisibilityButton {
    BOOL hidden = _floatingControl.hidden;
    [_controlVisibilityButton setTitle:(hidden ? @"Show Control" : @"Hide Control") forState:UIControlStateNormal];
}

- (void)toggleFloatingControlVisibility {
    if (!_floatingControl) return;
    _floatingControl.hidden = !_floatingControl.hidden;
    _floatingPanel.hidden = YES;
    [self updateControlVisibilityButton];
}

- (void)hideFloatingControl {
    _floatingControl.hidden = YES;
    _floatingPanel.hidden = YES;
    [self updateControlVisibilityButton];
}

- (void)updateVideoButton {
    if (!_videoButton) return;
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    BOOL isVideo = [mediaType isKindOfClass:NSString.class] && [mediaType isEqualToString:@"video"];
    BOOL paused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    NSString *symbol = paused ? @"play.fill" : @"pause.fill";
    [_videoButton setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    _videoButton.enabled = isVideo;
    _videoButton.alpha = isVideo ? 1.0 : 0.35;
    _videoButton.accessibilityLabel = paused ? @"Resume video" : @"Pause video";
}

- (void)updateTransformButtons {
    BOOL mirrored = [VCamCopySetting(VCamMirroredKey) boolValue];
    BOOL loopEnabled = !VCamCopySetting(VCamLoopVideoKey) || [VCamCopySetting(VCamLoopVideoKey) boolValue];
    UIButton *mirrorOption = [self.view viewWithTag:701];
    UIButton *loopOption = [self.view viewWithTag:702];
    [mirrorOption setTitle:(mirrored ? @"Mirror: On" : @"Mirror: Off") forState:UIControlStateNormal];
    [loopOption setTitle:(loopEnabled ? @"Loop: On" : @"Loop: Off") forState:UIControlStateNormal];
    if (_mirrorButton) _mirrorButton.tintColor = mirrored ? [UIColor colorWithRed:0.38 green:0.75 blue:1 alpha:1] : UIColor.whiteColor;
    [self updateZoomControls];
    [self updateCameraTargetButtons];
    [self updateFillButton];
    if (_loopButton) {
        NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
        BOOL isVideo = [mediaType isEqualToString:@"video"];
        _loopButton.enabled = isVideo;
        _loopButton.alpha = isVideo ? 1.0 : 0.35;
        _loopButton.tintColor = loopEnabled && isVideo ? [UIColor colorWithRed:0.38 green:0.75 blue:1 alpha:1] : UIColor.whiteColor;
    }
}

- (void)toggleMirror {
    VCamSetSetting(VCamMirroredKey, @(![VCamCopySetting(VCamMirroredKey) boolValue]));
    [self updateTransformButtons];
}

- (void)toggleVideoLoop {
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    if ([mediaType isEqualToString:@"video"]) {
        BOOL enabled = !VCamCopySetting(VCamLoopVideoKey) || [VCamCopySetting(VCamLoopVideoKey) boolValue];
        VCamSetSetting(VCamLoopVideoKey, @(!enabled));
    }
    [self updateTransformButtons];
}

- (void)toggleVideoPlayback {
    NSString *mediaType = VCamCopySetting(VCamMediaTypeKey);
    if (![mediaType isKindOfClass:NSString.class] || ![mediaType isEqualToString:@"video"]) return;
    BOOL paused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    VCamSetSetting(VCamVideoPausedKey, @(!paused));
    [self updateVideoButton];
}

- (void)dragFloatingControl:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _floatingStartCenter = _floatingControl.center;
        [self.view bringSubviewToFront:_floatingControl];
        return;
    }
    if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint translation = [gesture translationInView:self.view];
        CGPoint center = CGPointMake(_floatingStartCenter.x + translation.x, _floatingStartCenter.y + translation.y);
        CGFloat halfWidth = CGRectGetWidth(_floatingControl.bounds) * 0.5;
        CGFloat halfHeight = CGRectGetHeight(_floatingControl.bounds) * 0.5;
        center.x = MAX(halfWidth + 6.0, MIN(CGRectGetWidth(self.view.bounds) - halfWidth - 6.0, center.x));
        center.y = MAX(halfHeight + 8.0, MIN(CGRectGetHeight(self.view.bounds) - halfHeight - 8.0, center.y));
        _floatingControl.center = center;
        [self layoutFloatingPanel];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self setMenuVisible:YES];
}

- (void)deviceOrientationDidChange:(NSNotification *)notification {
    (void)notification;
    UIDeviceOrientation orientation = UIDevice.currentDevice.orientation;
    if (orientation != UIDeviceOrientationPortrait &&
        orientation != UIDeviceOrientationLandscapeLeft &&
        orientation != UIDeviceOrientationLandscapeRight) {
        // Ignore face-up/face-down/unknown transitions to avoid snapping the
        // panel back to portrait while the device is being moved.
        return;
    }

    if ([NSThread isMainThread]) {
        [self updatePanelForDeviceOrientation:orientation];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updatePanelForDeviceOrientation:orientation];
        });
    }
}

- (void)updatePanelForDeviceOrientation:(UIDeviceOrientation)orientation {
    if (!_panel || !_panelWidthConstraint || !_panelHeightConstraint) return;

    BOOL landscape = (orientation == UIDeviceOrientationLandscapeLeft ||
                      orientation == UIDeviceOrientationLandscapeRight);
    CGSize bounds = self.view.bounds.size;
    CGFloat shortEdge = MIN(bounds.width, bounds.height);
    CGFloat longEdge = MAX(bounds.width, bounds.height);

    if (landscape) {
        // The controller/window stays portrait. Use a landscape-sized panel
        // in its own coordinate space and rotate just this panel, keeping its
        // transformed bounds inside the portrait SpringBoard scene.
        _panelWidthConstraint.constant = MIN(longEdge - 72.0, 470.0);
        _panelHeightConstraint.constant = MIN(shortEdge - 32.0, 350.0);
        _panelOrientationAngle = (orientation == UIDeviceOrientationLandscapeLeft) ? (CGFloat)-M_PI_2 : (CGFloat)M_PI_2;
    } else {
        _panelWidthConstraint.constant = MIN(shortEdge - 32.0, 350.0);
        _panelHeightConstraint.constant = MIN(longEdge - 72.0, 470.0);
        _panelOrientationAngle = 0.0;
    }

    [self applyMenuPanelTransform];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIDeviceOrientationDidChangeNotification object:nil];
    [[UIDevice currentDevice] endGeneratingDeviceOrientationNotifications];
    [_diagnosticTimer invalidate];
}

- (NSString *)diagnosticText {
    NSDictionary *combined = VCamCopyRuntimeStatus();
    NSDictionary *daemonStatuses = [combined[@"daemonStatuses"] isKindOfClass:[NSDictionary class]] ? combined[@"daemonStatuses"] : @{};
    NSDictionary *mediaDaemon = [daemonStatuses[@"mediaserverd"] isKindOfClass:[NSDictionary class]] ? daemonStatuses[@"mediaserverd"] : @{};
    BOOL mediaLoaded = [mediaDaemon[@"daemonLoaded"] boolValue];
    BOOL versionMatch = [mediaDaemon[@"runtimeVersion"] isEqualToString:VCamRuntimeVersion];
    NSDictionary *runtime = mediaDaemon.count ? mediaDaemon : combined;

    NSString *processName = [runtime[@"daemonProcess"] isKindOfClass:[NSString class]] ? runtime[@"daemonProcess"] : @"mediaserverd";
    NSString *hookState = [runtime[@"hookState"] isKindOfClass:[NSString class]] ? runtime[@"hookState"] : @"unknown";
    BOOL framesSeen = [runtime[@"cameraFramesSeen"] boolValue];
    BOOL rendered = [runtime[@"replacementRendered"] boolValue];
    NSString *mediaState = [runtime[@"mediaState"] isKindOfClass:[NSString class]] ? runtime[@"mediaState"] : @"not-checked";
    NSString *mediaDetail = [runtime[@"mediaDetail"] isKindOfClass:[NSString class]] ? runtime[@"mediaDetail"] : @"";
    NSString *hookDetail = [runtime[@"hookDetail"] isKindOfClass:[NSString class]] ? runtime[@"hookDetail"] : @"";
    NSString *renderError = [runtime[@"renderError"] isKindOfClass:[NSString class]] ? runtime[@"renderError"] : @"";
    NSInteger heartbeatAge = [runtime[@"heartbeatAgeSeconds"] respondsToSelector:@selector(integerValue)] ? [runtime[@"heartbeatAgeSeconds"] integerValue] : -1;

    NSString *sharedDirectory = [runtime[@"sharedDirectory"] isKindOfClass:NSString.class] ? runtime[@"sharedDirectory"] : (combined[@"sharedDirectory"] ?: @"unknown");
    NSString *daemonLine = mediaLoaded
        ? [NSString stringWithFormat:@"Camera daemon injection: YES (%@%@)", processName, versionMatch ? @"" : @", version mismatch — reinstall 0.3.4 + reboot"]
        : @"Camera daemon injection: NO HEARTBEAT from mediaserverd";
    NSString *heartbeatLine = heartbeatAge >= 0 ? [NSString stringWithFormat:@"mediaserverd heartbeat: %@ (%lds ago)", mediaLoaded ? @"ALIVE" : @"STALE", (long)heartbeatAge] : @"mediaserverd heartbeat: NOT RECEIVED";
    NSString *ipcLine = [NSString stringWithFormat:@"Shared IPC: %@", sharedDirectory];
    NSString *frameLine = framesSeen ? [NSString stringWithFormat:@"Camera frames: RECEIVED (%@)", runtime[@"cameraFrameSize"] ?: @"size unknown"] : @"Camera frames: WAITING (open Camera and start preview)";
    NSString *mediaLine = [NSString stringWithFormat:@"Media: %@%@", mediaState.uppercaseString, mediaDetail.length ? [@" — " stringByAppendingString:mediaDetail] : @""];
    NSString *enabledLine = [runtime[@"replacementEnabled"] respondsToSelector:@selector(boolValue)]
        ? [NSString stringWithFormat:@"Replacement state (mediaserverd): %@", [runtime[@"replacementEnabled"] boolValue] ? @"ON" : @"OFF"]
        : @"Replacement state (mediaserverd): WAITING";
    NSString *outputLine = rendered ? [NSString stringWithFormat:@"Buffer render call: SENT (%@)", runtime[@"renderedFrameSize"] ?: @"size unknown"] : @"Buffer render call: NOT SENT YET";
    BOOL selectionReceived = [runtime[@"mediaSelectionReceived"] boolValue];
    NSString *selectionName = [runtime[@"mediaSelectionFilename"] isKindOfClass:NSString.class] ? runtime[@"mediaSelectionFilename"] : @"";
    NSString *selectionLine = selectionReceived
        ? [NSString stringWithFormat:@"Media selection (daemon): RECEIVED (%@)", selectionName.length ? selectionName : @"filename unavailable"]
        : @"Media selection (daemon): NOT RECEIVED";

    NSString *daemonVersion = [runtime[@"runtimeVersion"] isKindOfClass:NSString.class] ? runtime[@"runtimeVersion"] : @"unknown";
    NSString *fileAccess = [runtime[@"mediaFileAccess"] isKindOfClass:NSString.class] ? [runtime[@"mediaFileAccess"] uppercaseString] : @"WAITING";
    NSString *videoPump = [runtime[@"videoFramePump"] isKindOfClass:NSString.class] ? runtime[@"videoFramePump"] : @"not-active";
    NSString *videoFrameSize = [runtime[@"videoFrameSize"] isKindOfClass:NSString.class] ? runtime[@"videoFrameSize"] : @"waiting";
    NSString *videoPlayerError = [runtime[@"videoPlayerError"] isKindOfClass:NSString.class] ? runtime[@"videoPlayerError"] : @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithArray:@[
        daemonLine,
        [NSString stringWithFormat:@"Camera daemon version: %@", daemonVersion],
        heartbeatLine,
        ipcLine,
        [NSString stringWithFormat:@"BWNodeOutput hook: %@", hookState.uppercaseString],
        [NSString stringWithFormat:@"Still-image hooks: %@",
         [runtime[@"stillHookState"] isKindOfClass:NSString.class] ? [runtime[@"stillHookState"] uppercaseString] : @"WAITING"],
        frameLine,
        enabledLine,
        selectionLine,
        [NSString stringWithFormat:@"Media file access: %@", fileAccess],
        [NSString stringWithFormat:@"Video frame pump: %@ (%@)", videoPump.uppercaseString, videoFrameSize],
        mediaLine,
        outputLine,
        [NSString stringWithFormat:@"Camera target: %@",
         [runtime[@"cameraTarget"] isKindOfClass:NSString.class] ? [runtime[@"cameraTarget"] uppercaseString] : @"BOTH"],
        [NSString stringWithFormat:@"Detected camera: %@",
         [runtime[@"lastCameraPosition"] isKindOfClass:NSString.class] ? [runtime[@"lastCameraPosition"] uppercaseString] : @"WAITING"],
        @"Camera coverage: front/rear live preview + still capture when available"
    ]];
    if (hookDetail.length) [lines addObject:[@"Hook detail: " stringByAppendingString:hookDetail]];
    if (renderError.length) [lines addObject:[@"Render error: " stringByAppendingString:renderError]];
    if (videoPlayerError.length) [lines addObject:[@"Video player error: " stringByAppendingString:videoPlayerError]];
    if ([runtime[@"mediaRetryCount"] respondsToSelector:@selector(integerValue)] && [runtime[@"mediaRetryCount"] integerValue] > 0) {
        [lines addObject:[NSString stringWithFormat:@"Media load retries: %@ (next retry in %@s)", runtime[@"mediaRetryCount"], runtime[@"mediaRetryAfterSeconds"] ?: @"?"]];
    }

    if (!mediaLoaded) {
        [lines addObject:@"CRITICAL: mediaserverd is NOT injected. Open RootHide → enable injection for mediaserverd (and SpringBoard) → Userspace Reboot."];
    } else if (![hookState isEqualToString:@"installed"]) {
        [lines addObject:@"Action: the camera hook is not installed. Check Hook detail."];
    } else if (!framesSeen) {
        [lines addObject:@"Action: open the built-in Camera app and start a live preview."];
    } else if ([mediaState isEqualToString:@"disabled"]) {
        [lines addObject:@"Action: enable Replacement."];
    } else if ([mediaState isEqualToString:@"no-selection"]) {
        [lines addObject:@"Action: choose a photo or video."];
    } else if ([mediaState isEqualToString:@"file-not-readable"]) {
        [lines addObject:@"Action: check Media file access and errno; confirm mediaserverd can open /var/mobile/Media/VCam/Media."];
    } else if ([mediaState isEqualToString:@"video-player-failed"]) {
        [lines addObject:@"Action: video playback was stopped safely. Re-import a compatible video; check Video player error for details."];
    } else if ([mediaState containsString:@"failed"] || [mediaState containsString:@"not-found"] || [mediaState containsString:@"missing"]) {
        [lines addObject:@"Action: choose the media again and check Media file access."];
    } else if (!rendered) {
        [lines addObject:@"Action: wait for the camera frame to be replaced, then check Media above."];
    } else {
        [lines addObject:@"Status: replacement frames are being submitted to the live camera stream."];
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (void)refreshStatusTimer:(NSTimer *)timer {
    (void)timer;
    [self refreshStatus];
}

- (void)refreshStatus {
    NSString *path = VCamCopySetting(VCamMediaPathKey);
    BOOL enabled = [VCamCopySetting(VCamEnabledKey) boolValue];
    if ([path isKindOfClass:[NSString class]] && path.length > 0) {
        _statusLabel.text = [NSString stringWithFormat:@"Selected: %@ · %@", path.lastPathComponent, enabled ? @"Enabled" : @"Disabled"];
    } else {
        _statusLabel.text = @"No replacement media selected";
    }
    [_toggleButton setTitle:(enabled ? @"Disable Replacement" : @"Enable Replacement") forState:UIControlStateNormal];
    _toggleButton.backgroundColor = enabled ? [UIColor colorWithRed:0.66 green:0.25 blue:0.22 alpha:1]
                                            : [UIColor colorWithRed:0.13 green:0.52 blue:0.32 alpha:1];
    _diagnosticLabel.text = [self diagnosticText];

    NSDictionary *runtime = VCamCopyRuntimeStatus();
    BOOL mediaLoaded = [runtime[@"daemonLoaded"] boolValue];
    NSString *hookState = [runtime[@"hookState"] isKindOfClass:NSString.class] ? runtime[@"hookState"] : @"unknown";
    BOOL framesSeen = [runtime[@"cameraFramesSeen"] boolValue];
    BOOL rendered = [runtime[@"replacementRendered"] boolValue];
    NSString *sharedDir = [runtime[@"sharedDirectory"] isKindOfClass:NSString.class] ? runtime[@"sharedDirectory"] : @"";
    if (!mediaLoaded) {
        _injectionWarningLabel.hidden = NO;
        _injectionWarningLabel.text = @"Camera daemon not connected. RootHide → enable mediaserverd (not blacklisted) → Userspace Reboot. LordVCam working means injection is possible.";
    } else if (![hookState isEqualToString:@"installed"]) {
        _injectionWarningLabel.hidden = NO;
        _injectionWarningLabel.text = [NSString stringWithFormat:@"Daemon alive, hook=%@. Open Camera (Photo), wait 5s, Force Sync. Re-import media after updating to 0.3.4.%@",
                                       hookState ?: @"unknown",
                                       sharedDir.length ? [@"\nIPC: " stringByAppendingString:sharedDir] : @""];
    } else if (enabled && [path isKindOfClass:NSString.class] && path.length > 0 && framesSeen && !rendered) {
        _injectionWarningLabel.hidden = NO;
        _injectionWarningLabel.text = @"Frames seen but not rendered. Tap Force Sync, or re-choose the media file.";
    } else if (enabled && [path isKindOfClass:NSString.class] && path.length > 0 && !framesSeen) {
        _injectionWarningLabel.hidden = NO;
        _injectionWarningLabel.text = @"Hook is live — open Camera preview (Photo/Video mode) so frames start flowing.";
    } else {
        _injectionWarningLabel.hidden = YES;
        _injectionWarningLabel.text = @"";
    }

    [self updateControlVisibilityButton];
    [self updateVideoButton];
    [self updateTransformButtons];
    [self applyControlOpacity];
}

- (void)toggleLogs {
    _logsContainer.hidden = !_logsContainer.hidden;
    [_logsButton setTitle:(_logsContainer.hidden ? @"View Logs" : @"Hide Logs") forState:UIControlStateNormal];
    if (!_logsContainer.hidden) _diagnosticLabel.text = [self diagnosticText];
}

- (void)copyDiagnostics {
    UIPasteboard.generalPasteboard.string = [self diagnosticText];
    _logsContainer.hidden = NO;
    [_logsButton setTitle:@"Hide Logs" forState:UIControlStateNormal];
    _diagnosticLabel.text = [[self diagnosticText] stringByAppendingString:@"\n\nCopied to clipboard."];
}

- (void)applyMenuPanelTransform {
    if (!_panel) return;
    // Translate in screen space, then scale, then apply device-orientation rotation.
    CGAffineTransform transform = CGAffineTransformMakeTranslation(_panelTranslation.x, _panelTranslation.y);
    transform = CGAffineTransformScale(transform, _panelScale, _panelScale);
    if (fabs(_panelOrientationAngle) > 0.0001) {
        transform = CGAffineTransformRotate(transform, _panelOrientationAngle);
    }
    _panel.transform = transform;
}

- (void)dragMenuPanel:(UIPanGestureRecognizer *)gesture {
    static CGPoint startTranslation;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        startTranslation = _panelTranslation;
        [self.view bringSubviewToFront:_panel];
    }
    CGPoint delta = [gesture translationInView:self.view];
    CGFloat maxX = CGRectGetWidth(self.view.bounds) * 0.45;
    CGFloat maxY = CGRectGetHeight(self.view.bounds) * 0.45;
    CGFloat nextX = startTranslation.x + delta.x;
    CGFloat nextY = startTranslation.y + delta.y;
    _panelTranslation = CGPointMake(MAX(-maxX, MIN(maxX, nextX)), MAX(-maxY, MIN(maxY, nextY)));
    [self applyMenuPanelTransform];
}

- (void)pinchMenuPanel:(UIPinchGestureRecognizer *)gesture {
    static CGFloat startScale;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        startScale = _panelScale;
    }
    _panelScale = MAX(0.45, MIN(1.60, startScale * gesture.scale));
    [self applyMenuPanelTransform];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // Allow pinch + pan together; keep scroll-view pans exclusive when touching controls.
    BOOL isPanelPan = [gestureRecognizer isKindOfClass:UIPanGestureRecognizer.class] || [otherGestureRecognizer isKindOfClass:UIPanGestureRecognizer.class];
    BOOL isPanelPinch = [gestureRecognizer isKindOfClass:UIPinchGestureRecognizer.class] || [otherGestureRecognizer isKindOfClass:UIPinchGestureRecognizer.class];
    if (isPanelPan && isPanelPinch) return YES;
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    if ([gestureRecognizer isKindOfClass:UIPinchGestureRecognizer.class]) {
        // Pinch anywhere on the panel except active controls.
        while (view) {
            if ([view isKindOfClass:UIControl.class] || [view isKindOfClass:UISlider.class]) return NO;
            view = view.superview;
        }
        return YES;
    }
    // Pan only from the drag chrome; never from buttons.
    if ([view isKindOfClass:UIControl.class]) return NO;
    return gestureRecognizer.view == _dragChrome || [view isDescendantOfView:_dragChrome];
}

- (void)forceSyncToCamera {
    NSString *path = VCamCopySetting(VCamMediaPathKey);
    if (![path isKindOfClass:NSString.class] || path.length == 0) {
        _statusLabel.text = @"Choose media before Force Sync";
        return;
    }
    // Re-assert enabled + path on disk and Darwin so mediaserverd reloads.
    VCamSetSetting(VCamMediaPathKey, path);
    VCamSetSetting(VCamEnabledKey, @YES);
    VCamRepublishAllSettings();
    if ([[NSFileManager defaultManager] isReadableFileAtPath:path]) {
        _statusLabel.text = [NSString stringWithFormat:@"Synced · %@", path.lastPathComponent];
    } else {
        _statusLabel.text = @"Media file missing — choose photo/video again";
    }
    [self refreshStatus];
}

- (void)resetMediaToNormal {
    _liveOffsetX = 0.0;
    _liveOffsetY = 0.0;
    _hasLiveOffsets = YES;
    VCamPublishLiveOffsets(0.0, 0.0);
    VCamSetSetting(VCamOffsetXKey, @0.0);
    VCamSetSetting(VCamOffsetYKey, @0.0);
    VCamSetSetting(VCamZoomKey, @1.0);
    VCamSetSetting(VCamRotationKey, @0);
    VCamSetSetting(VCamMirroredKey, @NO);
    VCamSetSetting(VCamFillModeKey, @"fill");
    VCamSetSetting(VCamBrightnessKey, @0.0);
    VCamSetSetting(VCamContrastKey, @1.0);
    VCamSetSetting(VCamSaturationKey, @1.0);
    VCamSetSetting(VCamChromaEnabledKey, @NO);
    VCamSetSetting(VCamChromaColorKey, @"green");
    VCamSetSetting(VCamChromaSimilarityKey, @0.28);
    VCamSetSetting(VCamChromaSmoothnessKey, @0.08);
    VCamSetSetting(VCamVideoPausedKey, @NO);
    VCamSetSetting(VCamLoopVideoKey, @YES);
    VCamSetSetting(VCamCameraTargetKey, @"both");
    if (_zoomSlider) _zoomSlider.value = 1.0;
    if (_zoomValueLabel) _zoomValueLabel.text = @"1.00x";
    if (_joystick) [_joystick resetKnob];
    [self updateTransformButtons];
    [self refreshEffectsSettings];
    _statusLabel.text = @"Reset to normal framing & effects";
    [self refreshStatus];
}

- (void)setMenuVisible:(BOOL)visible {
    if (!self.isViewLoaded) return;
    sMenuVisible = visible;
    [self updatePanelForDeviceOrientation:UIDevice.currentDevice.orientation];
    _passThroughView.menuVisible = visible;
    _backdrop.hidden = !visible;
    _panel.hidden = !visible;
    if (visible) {
        VCamRepublishAllSettings();
        [self applyMenuPanelTransform];
        [self refreshStatus];
        if (!_diagnosticTimer) {
            _diagnosticTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                               target:self
                                                             selector:@selector(refreshStatusTimer:)
                                                             userInfo:nil
                                                              repeats:YES];
        }
    } else {
        [_diagnosticTimer invalidate];
        _diagnosticTimer = nil;
    }
    if (!_floatingPanel.hidden) [self.view bringSubviewToFront:_floatingPanel];
    if (!_floatingControl.hidden) [self.view bringSubviewToFront:_floatingControl];
}

- (void)closeMenu {
    [VCamMenuPresenter hideMenu];
}

- (void)chooseMedia {
    _statusLabel.text = @"Opening photo library…";
    // PHPicker from the SpringBoard overlay needs a key window + full-screen
    // presentation or the sheet can appear non-interactive / fail to return a file.
    if (self.view.window && !self.view.window.isKeyWindow) {
        [self.view.window makeKeyAndVisible];
    }
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[[PHPickerFilter imagesFilter], [PHPickerFilter videosFilter]]];
    configuration.selectionLimit = 1;
    if (@available(iOS 15.0, *)) {
        configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    }
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    UIViewController *presenter = self;
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    [presenter presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    PHPickerResult *result = results.firstObject;
    [picker dismissViewControllerAnimated:YES completion:^{
        if (self.view.window && !self.view.window.isKeyWindow) {
            [self.view.window makeKeyAndVisible];
        }
        [VCamMenuPresenter showMenu];
        if (!result) {
            self->_statusLabel.text = @"Media selection cancelled";
            return;
        }
        [self importProvider:result.itemProvider];
    }];
}

- (void)finishImportAtPath:(NSString *)path mediaType:(NSString *)mediaType filename:(NSString *)filename {
    NSFileManager *fileManager = NSFileManager.defaultManager;
    if (![[NSFileManager defaultManager] isReadableFileAtPath:path]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"Import failed — file missing after copy";
        });
        return;
    }
    VCamSetSetting(VCamMediaTypeKey, mediaType);
    VCamSetSetting(VCamVideoPausedKey, @NO);
    VCamSetSetting(VCamLoopVideoKey, @YES);
    VCamSetSetting(VCamMediaPathKey, path);
    VCamSetSetting(VCamEnabledKey, @YES);
    // Re-publish so an older empty Darwin MediaPath cannot hide this selection.
    VCamRepublishAllSettings();

    NSString *directory = path.stringByDeletingLastPathComponent;
    for (NSString *existingName in [fileManager contentsOfDirectoryAtPath:directory error:nil]) {
        if (![existingName hasPrefix:@"media-"] || [existingName isEqualToString:filename]) continue;
        NSString *existingPath = [directory stringByAppendingPathComponent:existingName];
        [fileManager removeItemAtPath:existingPath error:nil];
    }
    if (!VCamCopySetting(VCamZoomKey)) VCamSetSetting(VCamZoomKey, @1.0);
    if (!VCamCopySetting(VCamOffsetXKey)) VCamSetSetting(VCamOffsetXKey, @0.0);
    if (!VCamCopySetting(VCamOffsetYKey)) VCamSetSetting(VCamOffsetYKey, @0.0);
    if (!VCamCopySetting(VCamCameraTargetKey)) VCamSetSetting(VCamCameraTargetKey, @"both");
    if (!VCamCopySetting(VCamFillModeKey)) VCamSetSetting(VCamFillModeKey, @"fill");
    if (!VCamCopySetting(VCamRotationKey)) VCamSetSetting(VCamRotationKey, @0);
    if (!VCamCopySetting(VCamMirroredKey)) VCamSetSetting(VCamMirroredKey, @NO);
    if (!VCamCopySetting(VCamBrightnessKey)) VCamSetSetting(VCamBrightnessKey, @0.0);
    if (!VCamCopySetting(VCamContrastKey)) VCamSetSetting(VCamContrastKey, @1.0);
    if (!VCamCopySetting(VCamSaturationKey)) VCamSetSetting(VCamSaturationKey, @1.0);
    if (!VCamCopySetting(VCamChromaEnabledKey)) VCamSetSetting(VCamChromaEnabledKey, @NO);
    if (!VCamCopySetting(VCamChromaColorKey)) VCamSetSetting(VCamChromaColorKey, @"green");
    if (!VCamCopySetting(VCamChromaSimilarityKey)) VCamSetSetting(VCamChromaSimilarityKey, @0.28);
    if (!VCamCopySetting(VCamChromaSmoothnessKey)) VCamSetSetting(VCamChromaSmoothnessKey, @0.08);
    if (!VCamCopySetting(VCamControlOpacityKey)) VCamSetSetting(VCamControlOpacityKey, @1.0);

    // Force mediaserverd to re-read every setting immediately after import.
    VCamRepublishAllSettings();

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_statusLabel.text = [mediaType isEqualToString:@"video"]
            ? @"Video optimized · Ready for camera"
            : @"Media imported · Ready for camera";
        [self refreshStatus];
        [self updateVideoButton];
    });
}

- (void)optimizeVideoAtPath:(NSString *)sourcePath
                 outputPath:(NSString *)outputPath
                   filename:(NSString *)filename {
    NSURL *sourceURL = [NSURL fileURLWithPath:sourcePath];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:sourceURL options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *videoTrack = tracks.firstObject;
    NSArray<NSString *> *compatiblePresets = [AVAssetExportSession exportPresetsCompatibleWithAsset:asset];

    // Prefer 720p for smooth mediaserverd playback (LordVCam-style). 1080p often freezes.
    NSString *preset = nil;
    if ([compatiblePresets containsObject:AVAssetExportPreset1280x720]) {
        preset = AVAssetExportPreset1280x720;
    } else if ([compatiblePresets containsObject:AVAssetExportPresetMediumQuality]) {
        preset = AVAssetExportPresetMediumQuality;
    } else if ([compatiblePresets containsObject:AVAssetExportPreset960x540]) {
        preset = AVAssetExportPreset960x540;
    } else if ([compatiblePresets containsObject:AVAssetExportPreset1920x1080]) {
        preset = AVAssetExportPreset1920x1080;
    }

    if (!videoTrack || !preset || !CMTIME_IS_NUMERIC(asset.duration) || CMTimeGetSeconds(asset.duration) <= 0.0) {
        // Fall back to the original file instead of failing the whole import.
        chmod(sourcePath.fileSystemRepresentation, 0666);
        [self finishImportAtPath:sourcePath mediaType:@"video" filename:sourcePath.lastPathComponent];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"Video imported without optimize (original file)";
        });
        return;
    }

    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset presetName:preset];
    if (!session) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"Could not prepare video optimizer";
            [self refreshStatus];
        });
        return;
    }

    // Normalize rotation and cap the exported stream at 30 fps. This keeps
    // large/high-frame-rate source clips from making mediaserverd decode and
    // transform oversized frames on every camera callback.
    CGRect sourceRect = CGRectApplyAffineTransform(
        CGRectMake(0.0, 0.0, videoTrack.naturalSize.width, videoTrack.naturalSize.height),
        videoTrack.preferredTransform);
    CGFloat renderWidth = fabs(sourceRect.size.width);
    CGFloat renderHeight = fabs(sourceRect.size.height);
    if (renderWidth < 2.0 || renderHeight < 2.0) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"Video dimensions are invalid";
            [self refreshStatus];
        });
        return;
    }

    CGFloat maxDimension = [preset isEqualToString:AVAssetExportPreset1920x1080] ? 1920.0
        : ([preset isEqualToString:AVAssetExportPreset960x540] ? 960.0 : 1280.0);
    CGFloat downscale = MIN(1.0, maxDimension / MAX(renderWidth, renderHeight));
    CGFloat outputWidth = floor(renderWidth * downscale / 2.0) * 2.0;
    CGFloat outputHeight = floor(renderHeight * downscale / 2.0) * 2.0;
    if (outputWidth < 2.0 || outputHeight < 2.0) {
        [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_statusLabel.text = @"Video dimensions are too small to optimize";
            [self refreshStatus];
        });
        return;
    }

    AVMutableVideoComposition *videoComposition = [AVMutableVideoComposition videoComposition];
    videoComposition.renderSize = CGSizeMake(outputWidth, outputHeight);
    videoComposition.frameDuration = CMTimeMake(1, 30);
    AVMutableVideoCompositionInstruction *instruction = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);
    AVMutableVideoCompositionLayerInstruction *layerInstruction =
        [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:videoTrack];
    CGAffineTransform preferred = videoTrack.preferredTransform;
    CGAffineTransform normalizedTransform = CGAffineTransformMake(
        preferred.a * downscale,
        preferred.b * downscale,
        preferred.c * downscale,
        preferred.d * downscale,
        (preferred.tx - CGRectGetMinX(sourceRect)) * downscale,
        (preferred.ty - CGRectGetMinY(sourceRect)) * downscale);
    [layerInstruction setTransform:normalizedTransform atTime:kCMTimeZero];
    instruction.layerInstructions = @[layerInstruction];
    videoComposition.instructions = @[instruction];
    session.videoComposition = videoComposition;

    AVFileType selectedOutputType = nil;
    if ([session.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
        selectedOutputType = AVFileTypeMPEG4;
        outputPath = [[outputPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"mp4"];
    } else if ([session.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie]) {
        selectedOutputType = AVFileTypeQuickTimeMovie;
        outputPath = [[outputPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"mov"];
        filename = outputPath.lastPathComponent;
    } else {
        chmod(sourcePath.fileSystemRepresentation, 0666);
        [self finishImportAtPath:sourcePath mediaType:@"video" filename:sourcePath.lastPathComponent];
        return;
    }

    NSURL *outputURL = [NSURL fileURLWithPath:outputPath];
    [[NSFileManager defaultManager] removeItemAtURL:outputURL error:nil];
    session.outputURL = outputURL;
    session.outputFileType = selectedOutputType;
    session.shouldOptimizeForNetworkUse = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_statusLabel.text = [preset isEqualToString:AVAssetExportPreset1920x1080]
            ? @"Optimizing video · 1080p / 30 FPS…"
            : @"Optimizing video · 720p / 30 FPS…";
    });

    [session exportAsynchronouslyWithCompletionHandler:^{
        NSDictionary *outputAttributes = [[NSFileManager defaultManager] attributesOfItemAtPath:outputPath error:nil];
        BOOL exported = session.status == AVAssetExportSessionStatusCompleted &&
            [outputAttributes[NSFileType] isEqualToString:NSFileTypeRegular] &&
            [outputAttributes[NSFileSize] unsignedLongLongValue] > 0;
        if (exported) {
            chmod(outputPath.fileSystemRepresentation, 0666);
            chmod(VCamMediaDirectory().fileSystemRepresentation, 0777);
            [[NSFileManager defaultManager] removeItemAtPath:sourcePath error:nil];
            [self finishImportAtPath:outputPath mediaType:@"video" filename:filename];
        } else {
            // Keep the original clip so video still works even when export fails.
            [[NSFileManager defaultManager] removeItemAtPath:outputPath error:nil];
            chmod(sourcePath.fileSystemRepresentation, 0666);
            [self finishImportAtPath:sourcePath mediaType:@"video" filename:sourcePath.lastPathComponent];
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_statusLabel.text = @"Video ready (used original — optimize skipped)";
            });
        }
    }];
}

- (NSString *)preferredTypeIdentifierForProvider:(NSItemProvider *)provider isVideo:(BOOL *)isVideoOut {
    NSArray<NSString *> *videoTypes = @[
        VCamMovieTypeIdentifier,
        @"public.mpeg-4",
        @"com.apple.quicktime-movie",
        @"public.avi",
        @"public.mpeg"
    ];
    NSArray<NSString *> *imageTypes = @[
        VCamImageTypeIdentifier,
        @"public.jpeg",
        @"public.png",
        @"public.heic",
        @"public.heif",
        @"com.apple.live-photo"
    ];
    for (NSString *type in videoTypes) {
        if ([provider hasItemConformingToTypeIdentifier:type]) {
            if (isVideoOut) *isVideoOut = YES;
            return type;
        }
    }
    for (NSString *type in imageTypes) {
        if ([provider hasItemConformingToTypeIdentifier:type]) {
            if (isVideoOut) *isVideoOut = NO;
            return type;
        }
    }
    if (isVideoOut) *isVideoOut = NO;
    return nil;
}

- (void)importProvider:(NSItemProvider *)provider {
    BOOL isVideo = NO;
    NSString *typeIdentifier = [self preferredTypeIdentifierForProvider:provider isVideo:&isVideo];
    if (!typeIdentifier) {
        _statusLabel.text = @"Unsupported media type";
        return;
    }

    _statusLabel.text = @"Importing media…";
    [provider loadFileRepresentationForTypeIdentifier:typeIdentifier completionHandler:^(NSURL *temporaryURL, NSError *error) {
        void (^fail)(NSString *) = ^(NSString *message) {
            dispatch_async(dispatch_get_main_queue(), ^{ self->_statusLabel.text = message; });
        };
        if (!temporaryURL || error) {
            fail([NSString stringWithFormat:@"Could not import media (%@)", error.localizedDescription ?: @"no file"]);
            return;
        }

        NSError *directoryError = nil;
        NSString *directory = VCamEnsureMediaDirectory(&directoryError);
        if (!directory) {
            fail([NSString stringWithFormat:@"Could not create media folder (%@)", directoryError.localizedDescription ?: @"permission"]);
            return;
        }

        NSFileManager *fileManager = NSFileManager.defaultManager;
        NSString *extension = temporaryURL.pathExtension.lowercaseString;
        if (extension.length == 0) extension = isVideo ? @"mov" : @"jpg";
        NSString *filename = [NSString stringWithFormat:@"media-%@.%@", [[NSUUID UUID] UUIDString], extension];
        NSString *destination = [directory stringByAppendingPathComponent:filename];
        NSError *copyError = nil;
        // loadFileRepresentation temp URLs are deleted when this handler returns —
        // copy synchronously before exiting.
        if ([fileManager fileExistsAtPath:destination]) {
            [fileManager removeItemAtPath:destination error:nil];
        }
        [fileManager copyItemAtURL:temporaryURL toURL:[NSURL fileURLWithPath:destination] error:&copyError];
        if (copyError) {
            fail([NSString stringWithFormat:@"Could not save media (%@)", copyError.localizedDescription ?: @"copy failed"]);
            return;
        }

        chmod(directory.fileSystemRepresentation, 0777);
        chmod(destination.fileSystemRepresentation, 0666);
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:destination error:nil];
        if (![attributes[NSFileType] isEqualToString:NSFileTypeRegular] ||
            [attributes[NSFileSize] unsignedLongLongValue] == 0) {
            [fileManager removeItemAtPath:destination error:nil];
            fail(@"Imported media file was empty");
            return;
        }

        if (isVideo) {
            NSString *optimizedFilename = [[filename stringByDeletingPathExtension] stringByAppendingString:@"-optimized.mp4"];
            NSString *optimizedPath = [directory stringByAppendingPathComponent:optimizedFilename];
            [self optimizeVideoAtPath:destination outputPath:optimizedPath filename:optimizedFilename];
        } else {
            [self finishImportAtPath:destination mediaType:@"image" filename:filename];
        }
    }];
}

- (void)toggleReplacement {
    BOOL enabled = [VCamCopySetting(VCamEnabledKey) boolValue];
    VCamSetSetting(VCamEnabledKey, @(!enabled));
    [self refreshStatus];
}

- (void)toggleSettings {
    _settingsContainer.hidden = !_settingsContainer.hidden;
    [_settingsButton setTitle:(_settingsContainer.hidden ? @"Settings" : @"Hide Settings") forState:UIControlStateNormal];
    if (!_settingsContainer.hidden) [self refreshStepSettings];
}

- (void)toggleEffects {
    _effectsContainer.hidden = !_effectsContainer.hidden;
    [_effectsButton setTitle:(_effectsContainer.hidden ? @"Effects · Light · Chroma" : @"Hide Effects") forState:UIControlStateNormal];
    if (!_effectsContainer.hidden) [self refreshEffectsSettings];
}

- (void)applyControlOpacity {
    CGFloat opacity = [VCamCopySetting(VCamControlOpacityKey) respondsToSelector:@selector(doubleValue)]
        ? [VCamCopySetting(VCamControlOpacityKey) doubleValue] : 1.0;
    opacity = MAX(0.20, MIN(1.0, opacity));
    if (_panel) _panel.alpha = opacity;
    if (_floatingPanel) _floatingPanel.alpha = opacity;
    if (_floatingControl) _floatingControl.alpha = MAX(opacity, 0.45);
    if (_opacityLabel) _opacityLabel.text = [NSString stringWithFormat:@"Control dimming: %.0f%%", opacity * 100.0];
    if (_opacitySlider && fabs(_opacitySlider.value - opacity) > 0.001) _opacitySlider.value = opacity;
}

- (void)opacityChanged:(UISlider *)slider {
    VCamSetSetting(VCamControlOpacityKey, @(MAX(0.20, MIN(1.0, slider.value))));
    [self applyControlOpacity];
}

- (void)brightnessChanged:(UISlider *)slider {
    VCamSetSetting(VCamBrightnessKey, @(slider.value));
    _brightnessLabel.text = [NSString stringWithFormat:@"Brightness: %+.2f", slider.value];
}

- (void)contrastChanged:(UISlider *)slider {
    VCamSetSetting(VCamContrastKey, @(slider.value));
    _contrastLabel.text = [NSString stringWithFormat:@"Contrast: %.2f", slider.value];
}

- (void)saturationChanged:(UISlider *)slider {
    VCamSetSetting(VCamSaturationKey, @(slider.value));
    _saturationLabel.text = [NSString stringWithFormat:@"Saturation: %.2f", slider.value];
}

- (void)chromaSimilarityChanged:(UISlider *)slider {
    VCamSetSetting(VCamChromaSimilarityKey, @(slider.value));
    _chromaLabel.text = [NSString stringWithFormat:@"Chroma sensitivity: %.2f", slider.value];
}

- (void)toggleChromaKey {
    BOOL enabled = [VCamCopySetting(VCamChromaEnabledKey) boolValue];
    VCamSetSetting(VCamChromaEnabledKey, @(!enabled));
    [self refreshEffectsSettings];
}

- (void)selectChromaGreen {
    VCamSetSetting(VCamChromaColorKey, @"green");
    [self refreshEffectsSettings];
}

- (void)selectChromaBlue {
    VCamSetSetting(VCamChromaColorKey, @"blue");
    [self refreshEffectsSettings];
}

- (void)refreshEffectsSettings {
    CGFloat brightness = [VCamCopySetting(VCamBrightnessKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamBrightnessKey) doubleValue] : 0.0;
    CGFloat contrast = [VCamCopySetting(VCamContrastKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamContrastKey) doubleValue] : 1.0;
    CGFloat saturation = [VCamCopySetting(VCamSaturationKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamSaturationKey) doubleValue] : 1.0;
    CGFloat similarity = [VCamCopySetting(VCamChromaSimilarityKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamChromaSimilarityKey) doubleValue] : 0.28;
    BOOL chromaOn = [VCamCopySetting(VCamChromaEnabledKey) boolValue];
    NSString *chromaColor = VCamCopySetting(VCamChromaColorKey);
    if (![chromaColor isKindOfClass:NSString.class]) chromaColor = @"green";
    _brightnessSlider.value = brightness;
    _contrastSlider.value = contrast;
    _saturationSlider.value = saturation;
    _chromaSimilaritySlider.value = similarity;
    _brightnessLabel.text = [NSString stringWithFormat:@"Brightness: %+.2f", brightness];
    _contrastLabel.text = [NSString stringWithFormat:@"Contrast: %.2f", contrast];
    _saturationLabel.text = [NSString stringWithFormat:@"Saturation: %.2f", saturation];
    _chromaLabel.text = [NSString stringWithFormat:@"Chroma sensitivity: %.2f", similarity];
    [_chromaToggleButton setTitle:(chromaOn ? @"Chroma Key: On" : @"Chroma Key: Off") forState:UIControlStateNormal];
    _chromaToggleButton.backgroundColor = chromaOn
        ? [UIColor colorWithRed:0.12 green:0.55 blue:0.62 alpha:1.0]
        : [UIColor colorWithWhite:1 alpha:0.12];
    UIColor *idle = [UIColor colorWithWhite:1 alpha:0.12];
    UIColor *active = [UIColor colorWithRed:0.12 green:0.55 blue:0.62 alpha:1.0];
    _chromaGreenButton.backgroundColor = [chromaColor isEqualToString:@"green"] ? active : idle;
    _chromaBlueButton.backgroundColor = [chromaColor isEqualToString:@"blue"] ? active : idle;
}

- (void)refreshStepSettings {
    CGFloat moveStep = VCamCurrentMoveStep();
    CGFloat zoomStep = VCamCurrentZoomStep();
    NSUInteger moveIndex = 0;
    NSUInteger zoomIndex = 0;
    for (NSUInteger index = 0; index < VCamMoveStepCount; index++) if (fabs(moveStep - VCamMoveSteps[index]) < 0.000001) moveIndex = index;
    for (NSUInteger index = 0; index < VCamZoomStepCount; index++) if (fabs(zoomStep - VCamZoomSteps[index]) < 0.000001) zoomIndex = index;
    _movementStepSlider.value = (float)moveIndex;
    _zoomStepSlider.value = (float)zoomIndex;
    _movementStepLabel.text = [NSString stringWithFormat:@"Movement per tap: %.1f%%", moveStep * 100.0];
    [self applyControlOpacity];
    _zoomStepLabel.text = [NSString stringWithFormat:@"Zoom per tap: %.2f×", zoomStep];
}

- (void)movementStepChanged:(UISlider *)slider {
    NSInteger index = (NSInteger)lrintf(slider.value);
    index = MAX(0, MIN((NSInteger)VCamMoveStepCount - 1, index));
    slider.value = (float)index;
    VCamSetSetting(VCamMoveStepKey, @(VCamMoveSteps[index]));
    _movementStepLabel.text = [NSString stringWithFormat:@"Movement per tap: %.1f%%", VCamMoveSteps[index] * 100.0];
}

- (void)zoomStepChanged:(UISlider *)slider {
    NSInteger index = (NSInteger)lrintf(slider.value);
    index = MAX(0, MIN((NSInteger)VCamZoomStepCount - 1, index));
    slider.value = (float)index;
    VCamSetSetting(VCamZoomStepKey, @(VCamZoomSteps[index]));
    _zoomStepLabel.text = [NSString stringWithFormat:@"Zoom per tap: %.2f×", VCamZoomSteps[index]];
}

- (void)adjustOffsetX:(CGFloat)delta {
    [self ensureLiveOffsetsLoaded];
    _liveOffsetX = MAX(-1.0, MIN(1.0, _liveOffsetX + delta));
    VCamPublishLiveOffsets(_liveOffsetX, _liveOffsetY);
    VCamSetSetting(VCamOffsetXKey, @(_liveOffsetX));
}
- (void)adjustOffsetY:(CGFloat)delta {
    [self ensureLiveOffsetsLoaded];
    _liveOffsetY = MAX(-1.0, MIN(1.0, _liveOffsetY + delta));
    VCamPublishLiveOffsets(_liveOffsetX, _liveOffsetY);
    VCamSetSetting(VCamOffsetYKey, @(_liveOffsetY));
}
// The camera pixel buffer is oriented 90 degrees relative to the portrait
// preview on this device. Map screen-space D-pad directions onto buffer axes
// so each arrow moves the replacement in the direction shown by the UI.
- (void)moveLeft { [self adjustOffsetY:-VCamCurrentMoveStep()]; }
- (void)moveRight { [self adjustOffsetY:VCamCurrentMoveStep()]; }
- (void)moveUp { [self adjustOffsetX:VCamCurrentMoveStep()]; }
- (void)moveDown { [self adjustOffsetX:-VCamCurrentMoveStep()]; }
- (void)resetPosition {
    _liveOffsetX = 0.0;
    _liveOffsetY = 0.0;
    _hasLiveOffsets = YES;
    VCamPublishLiveOffsets(0.0, 0.0);
    VCamSetSetting(VCamOffsetXKey, @0.0);
    VCamSetSetting(VCamOffsetYKey, @0.0);
    if (_joystick) [_joystick resetKnob];
}
// Core Image uses a y-up coordinate system: positive angles rotate
// counter-clockwise on screen. Keep the button labels aligned with that
// visual direction (left = CCW, right = CW).
- (void)rotateLeft {
    NSInteger value = [VCamCopySetting(VCamRotationKey) integerValue];
    VCamSetSetting(VCamRotationKey, @((value + 90) % 360));
}
- (void)rotateRight {
    NSInteger value = [VCamCopySetting(VCamRotationKey) integerValue];
    VCamSetSetting(VCamRotationKey, @((value - 90 + 360) % 360));
}
- (void)zoomIn {
    CGFloat value = [VCamCopySetting(VCamZoomKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamZoomKey) doubleValue] : 1.0;
    VCamSetSetting(VCamZoomKey, @(MIN(10.0, value + VCamCurrentZoomStep())));
    [self updateZoomControls];
}
- (void)zoomOut {
    CGFloat value = [VCamCopySetting(VCamZoomKey) respondsToSelector:@selector(doubleValue)] ? [VCamCopySetting(VCamZoomKey) doubleValue] : 1.0;
    VCamSetSetting(VCamZoomKey, @(MAX(0.1, value - VCamCurrentZoomStep())));
    [self updateZoomControls];
}
@end

@implementation VCamMenuPresenter
+ (void)toggleMenu {
    if (sMenuVisible || sPendingMenuPresentation) [self hideMenu];
    else [self showMenu];
}

+ (UIWindowScene *)springBoardWindowScene {
    Class controllerClass = objc_getClass("SBUIController");
    if (controllerClass && [controllerClass respondsToSelector:sel_registerName("sharedInstance")]) {
        id controller = ((id (*)(id, SEL))objc_msgSend)(controllerClass, sel_registerName("sharedInstance"));
        if ([controller respondsToSelector:sel_registerName("windowScene")]) {
            id springBoardScene = ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("windowScene"));
            if ([springBoardScene isKindOfClass:UIWindowScene.class]) return springBoardScene;
        }
    }

    UIWindowScene *fallback = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if (![candidate isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)candidate;
        if (windowScene.activationState == UISceneActivationStateForegroundActive) return windowScene;
        if (!fallback) fallback = windowScene;
    }
    return fallback;
}

+ (BOOL)ensureOverlayWindow {
    if (sOverlayWindow && sOverlayWindow.windowScene) return YES;

    UIWindowScene *scene = [self springBoardWindowScene];
    if (!scene) return NO;

    VCamOverlayWindow *window = [[VCamOverlayWindow alloc] initWithWindowScene:scene];
    window.frame = scene.coordinateSpace.bounds;
    window.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    window.windowLevel = UIWindowLevelAlert - 1.0;
    window.backgroundColor = UIColor.clearColor;
    window.opaque = NO;
    window.rootViewController = [[VCamMenuViewController alloc] init];
    sOverlayWindow = window;
    NSLog(@"[VCam] Overlay window attached to SpringBoard scene %@", scene);
    return YES;
}

+ (void)presentOverlayIfReady {
    if (![self ensureOverlayWindow]) return;

    VCamMenuViewController *controller = (VCamMenuViewController *)sOverlayWindow.rootViewController;
    (void)controller.view;
    sOverlayWindow.hidden = NO;

    if (sPendingMenuPresentation) {
        // Only take key-window status while the interactive VCam menu is open.
        // Save SpringBoard's current key window so orientation and app-level
        // event routing return to the original window when the menu closes.
        UIWindowScene *scene = sOverlayWindow.windowScene;
        for (UIWindow *candidate in scene.windows) {
            if (candidate != sOverlayWindow && candidate.isKeyWindow) {
                sPreviousKeyWindow = candidate;
                break;
            }
        }
        [sOverlayWindow makeKeyAndVisible];
        sOverlayWindow.hidden = NO;
    }

    [controller setMenuVisible:sPendingMenuPresentation];
    sPendingMenuPresentation = NO;
}

+ (void)installOverlay {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self ensureOverlayWindow]) {
            if (sOverlayInstallAttempts < 120) {
                sOverlayInstallAttempts++;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(NSEC_PER_SEC / 2)),
                               dispatch_get_main_queue(), ^{
                    [self installOverlay];
                });
            } else {
                NSLog(@"[VCam] Could not create overlay: SpringBoard window scene unavailable");
            }
            return;
        }
        sOverlayInstallAttempts = 0;
        [self presentOverlayIfReady];
    });
}

+ (void)showMenu {
    dispatch_async(dispatch_get_main_queue(), ^{
        sPendingMenuPresentation = YES;
        if (![self ensureOverlayWindow]) {
            [self installOverlay];
            return;
        }
        [self presentOverlayIfReady];
    });
}

+ (void)hideMenu {
    dispatch_async(dispatch_get_main_queue(), ^{
        sPendingMenuPresentation = NO;
        if (!sOverlayWindow) return;
        [(VCamMenuViewController *)sOverlayWindow.rootViewController setMenuVisible:NO];
        if (sOverlayWindow.isKeyWindow) {
            [sOverlayWindow resignKeyWindow];
            UIWindow *previousWindow = sPreviousKeyWindow;
            if (previousWindow && !previousWindow.hidden && previousWindow.windowScene == sOverlayWindow.windowScene) {
                [previousWindow makeKeyWindow];
            }
        }
        sPreviousKeyWindow = nil;
    });
}
@end
