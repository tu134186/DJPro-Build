#import "DJPFXView.h"
#import "DJP.h"
#import <ImageIO/ImageIO.h>
#import <math.h>
#import <AVFoundation/AVFoundation.h>

static UIColor *DJPColorFromHex(NSString *hex) {
    if (!hex || hex.length < 7) return [UIColor colorWithRed:0.0 green:0.478 blue:1.0 alpha:1.0];
    unsigned int v = 0;
    NSScanner *sc = [NSScanner scannerWithString:[hex stringByReplacingOccurrencesOfString:@"#" withString:@""]];
    if (![sc scanHexInt:&v]) return [UIColor colorWithRed:0.0 green:0.478 blue:1.0 alpha:1.0];
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                           green:((v >> 8) & 0xFF) / 255.0
                            blue:(v & 0xFF) / 255.0
                           alpha:1.0];
}

// 解码图片/GIF：返回帧数组与每帧时长；maxEdge 为解码最大边长
static NSArray<UIImage *> *DJPDecodeFrames(NSString *path, CGFloat maxEdge, NSArray<NSNumber *> **outDelays) {
    if (outDelays) *outDelays = nil;
    if (!path) return nil;
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return nil;
    size_t count = CGImageSourceGetCount(src);
    NSMutableArray *imgs = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray *delays = [NSMutableArray arrayWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, i, NULL));
        CGFloat w = [props[(NSString *)kCGImagePropertyPixelWidth] doubleValue];
        CGFloat h = [props[(NSString *)kCGImagePropertyPixelHeight] doubleValue];
        CGFloat scale = 1.0;
        if (maxEdge > 0 && w > 0 && h > 0) {
            CGFloat big = MAX(w, h);
            if (big > maxEdge) scale = maxEdge / big;
        }
        NSInteger tw = (NSInteger)MAX(1.0, round(w * scale));
        NSInteger th = (NSInteger)MAX(1.0, round(h * scale));
        NSDictionary *opts = @{
            (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(tw, th)),
            (NSString *)kCGImageSourceShouldCacheImmediately: @YES
        };
        CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(src, i, (__bridge CFDictionaryRef)opts);
        UIImage *img = nil;
        if (thumb) {
            img = [UIImage imageWithCGImage:thumb scale:1.0 orientation:UIImageOrientationUp];
            CGImageRelease(thumb);
        } else {
            CGImageRef full = CGImageSourceCreateImageAtIndex(src, i, NULL);
            if (full) {
                img = [UIImage imageWithCGImage:full];
                CGImageRelease(full);
            }
        }
        if (img) [imgs addObject:img];
        NSDictionary *gif = props[(NSString *)kCGImagePropertyGIFDictionary];
        double d = 0.1;
        if (gif) {
            NSNumber *unclamped = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime];
            NSNumber *clamped = gif[(NSString *)kCGImagePropertyGIFDelayTime];
            if (unclamped && unclamped.doubleValue > 0.011) d = unclamped.doubleValue;
            else if (clamped && clamped.doubleValue > 0.011) d = clamped.doubleValue;
        }
        [delays addObject:@(d)];
    }
    CFRelease(src);
    if (outDelays) *outDelays = delays;
    return imgs.count ? imgs : nil;
}

@interface DJPFXView ()
@property (nonatomic, strong) CALayer *backdropLayer;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) UIImageView *leftView;
@property (nonatomic, strong) UIImageView *rightView;
@property (nonatomic, strong) CAGradientLayer *ringLayer;
@property (nonatomic, strong) CAShapeLayer *ringMask;
@property (nonatomic, strong) CALayer *ringGlow;
@property (nonatomic, strong) CAEmitterLayer *emitter;
@property (nonatomic, strong) NSArray<UIImage *> *leftFrames;
@property (nonatomic, strong) NSArray<UIImage *> *rightFrames;
@property (nonatomic, assign) BOOL built;
@end

@implementation DJPFXView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.layer.masksToBounds = NO;
        [self reloadFromPrefs];
    }
    return self;
}

- (void)dealloc {
    [self stopBackdrop];
}

#pragma mark - 清理

- (void)stopBackdrop {
    if (_player) {
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        [_player pause];
        _player = nil;
    }
    if (_playerLayer) { [_playerLayer removeFromSuperlayer]; _playerLayer = nil; }
    if (_backdropLayer) { [_backdropLayer removeFromSuperlayer]; _backdropLayer = nil; }
}

- (void)clearAll {
    [self stopBackdrop];
    [_leftView removeFromSuperview]; _leftView = nil;
    [_rightView removeFromSuperview]; _rightView = nil;
    [_ringLayer removeFromSuperlayer]; _ringLayer = nil;
    [_ringGlow removeFromSuperlayer]; _ringGlow = nil;
    [_ringMask removeFromSuperlayer]; _ringMask = nil;
    [_emitter removeFromSuperlayer]; _emitter = nil;
    _leftFrames = nil; _rightFrames = nil;
    _built = NO;
}

#pragma mark - 重建

- (void)reloadFromPrefs {
    [self clearAll];
    NSInteger type = DJPInt(@"backdropType", 0);        // 0=无 1=图片/GIF 2=视频
    CGFloat edge = DJPDouble(@"decodeEdge", 220.0);
    if (edge < 80) edge = 80;

    if (type == 1 || type == 2) {
        NSString *file = DJPString(@"backdropFile");
        NSString *path = DJPAssetPath(file);
        if (path && [[NSFileManager defaultManager] fileExistsAtPath:path]) {
            if (type == 2) {
                [self setupVideo:path];
            } else {
                NSArray *delays = nil;
                NSArray<UIImage *> *frames = DJPDecodeFrames(path, edge, &delays);
                if (frames.count) {
                    [self setupImageFrames:frames delays:delays];
                } else {
                    DJPLog(@"[fx] 背景解码失败 %@", file);
                }
            }
        } else {
            DJPLog(@"[fx] 背景素材不存在 file=%@", file);
        }
    }

    // 左右帧动画
    if (DJPBool(@"leftEnabled", NO)) {
        NSString *f = DJPString(@"leftFile");
        NSString *p = DJPAssetPath(f);
        NSArray *delays = nil;
        NSArray<UIImage *> *frames = (p && [[NSFileManager defaultManager] fileExistsAtPath:p]) ? DJPDecodeFrames(p, edge, &delays) : nil;
        if (frames.count) {
            NSString *dkey = @"leftDelay";
            _leftView = [[UIImageView alloc] initWithImage:frames.firstObject];
            _leftView.contentMode = UIViewContentModeScaleAspectFit;
            _leftView.userInteractionEnabled = NO;
            [self addSubview:_leftView];
            [self animateFrames:frames delays:delays onLayer:_leftView.layer key:@"djp.left"];
            (void)dkey;
            _leftFrames = frames;
        } else {
            DJPLog(@"[fx] 左侧素材不可用 file=%@", f);
        }
    }
    if (DJPBool(@"rightEnabled", NO)) {
        NSString *f = DJPString(@"rightFile");
        NSString *p = DJPAssetPath(f);
        NSArray *delays = nil;
        NSArray<UIImage *> *frames = (p && [[NSFileManager defaultManager] fileExistsAtPath:p]) ? DJPDecodeFrames(p, edge, &delays) : nil;
        if (frames.count) {
            _rightView = [[UIImageView alloc] initWithImage:frames.firstObject];
            _rightView.contentMode = UIViewContentModeScaleAspectFit;
            _rightView.userInteractionEnabled = NO;
            [self addSubview:_rightView];
            [self animateFrames:frames delays:delays onLayer:_rightView.layer key:@"djp.right"];
            _rightFrames = frames;
        } else {
            DJPLog(@"[fx] 右侧素材不可用 file=%@", f);
        }
    }

    if (DJPBool(@"apertureEnabled", NO)) [self setupRing];
    if (DJPBool(@"particleEnabled", NO)) [self setupParticles];

    _built = YES;
    [self setNeedsLayout];
    DJPLog(@"[fx] 重建完成 backdropType=%ld left=%d right=%d ring=%d particle=%d lowPower=%d",
           (long)type, _leftView != nil, _rightView != nil,
           _ringLayer != nil, _emitter != nil, DJPIsLowPower());
}

// 关键帧动画驱动多帧（GPU 播放，不用定时器）
- (void)animateFrames:(NSArray<UIImage *> *)frames delays:(NSArray<NSNumber *> *)delays
              onLayer:(CALayer *)layer key:(NSString *)key {
    if (frames.count <= 1) return;
    if (DJPIsLowPower()) return;

    double interval = DJPDouble(@"frameInterval", 0.1);
    if (interval < 0.02) interval = 0.02;
    if (interval > 1.0) interval = 1.0;

    NSMutableArray *values = [NSMutableArray array];
    NSMutableArray *times = [NSMutableArray array];
    double total = 0, acc = 0;
    for (NSInteger i = 0; i < frames.count; i++) {
        double d = (delays && i < (NSInteger)delays.count) ? delays[i].doubleValue : interval;
        if (d <= 0.011) d = interval;
        total += d;
    }
    for (NSInteger i = 0; i < frames.count; i++) {
        double d = (delays && i < (NSInteger)delays.count) ? delays[i].doubleValue : interval;
        if (d <= 0.011) d = interval;
        [values addObject:(__bridge id)frames[i].CGImage];
        [times addObject:@(acc / total)];
        acc += d;
    }
    CAKeyframeAnimation *anim = [CAKeyframeAnimation animationWithKeyPath:@"contents"];
    anim.values = values;
    anim.keyTimes = times;
    anim.calculationMode = kCAAnimationDiscrete;
    anim.duration = total;
    anim.repeatCount = HUGE_VALF;
    anim.removedOnCompletion = NO;
    anim.fillMode = kCAFillModeForwards;
    anim.beginTime = CACurrentMediaTime();
    [layer addAnimation:anim forKey:key];
}

#pragma mark - 背景

- (void)setupVideo:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    _player = [AVPlayer playerWithPlayerItem:item];
    _player.muted = YES;
    _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    _playerLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
    _playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [self.layer insertSublayer:_playerLayer atIndex:0];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(videoDidEnd:)
                                                 name:AVPlayerItemDidPlayToEndTimeNotification
                                               object:item];
    DJPLog(@"[fx] 视频背景 %@", path.lastPathComponent);
}

- (void)videoDidEnd:(NSNotification *)note {
    if (!_player) return;
    [_player seekToTime:kCMTimeZero];
    if (self.islandActive) [_player play];
}

- (void)setupImageFrames:(NSArray<UIImage *> *)frames delays:(NSArray<NSNumber *> *)delays {
    _backdropLayer = [CALayer layer];
    _backdropLayer.contentsGravity = kCAGravityResizeAspectFill;
    _backdropLayer.masksToBounds = YES;
    _backdropLayer.contents = (__bridge id)frames.firstObject.CGImage;
    [self.layer insertSublayer:_backdropLayer atIndex:0];
    [self animateFrames:frames delays:delays onLayer:_backdropLayer key:@"djp.backdrop"];
    DJPLog(@"[fx] 图片背景 frames=%lu", (unsigned long)frames.count);
}

#pragma mark - 光圈

- (void)setupRing {
    NSInteger style = DJPInt(@"apertureStyle", 1);
    UIColor *color = DJPColorFromHex(DJPString(@"apertureColor") ?: @"#007AFF");

    _ringLayer = [CAGradientLayer layer];
    _ringLayer.type = kCAGradientLayerConic;
    _ringLayer.startPoint = CGPointMake(0.5, 0.5);
    _ringLayer.endPoint = CGPointMake(0.5, 0.0);
    _ringLayer.locations = @[@0.0, @0.25, @0.5, @0.75, @1.0];

    if (style == 1 || style == 2) {
        _ringLayer.colors = @[(id)[UIColor redColor].CGColor,
                              (id)[UIColor orangeColor].CGColor,
                              (id)[UIColor yellowColor].CGColor,
                              (id)[UIColor greenColor].CGColor,
                              (id)[UIColor cyanColor].CGColor,
                              (id)[UIColor blueColor].CGColor,
                              (id)[UIColor purpleColor].CGColor,
                              (id)[UIColor redColor].CGColor];
    } else if (style == 3) {
        _ringLayer.colors = @[(id)color.CGColor, (id)[UIColor whiteColor].CGColor,
                              (id)color.CGColor, (id)[UIColor blackColor].CGColor,
                              (id)color.CGColor];
    } else {
        _ringLayer.colors = @[(id)color.CGColor, (id)color.CGColor];
    }

    _ringMask = [CAShapeLayer layer];
    _ringMask.fillColor = [UIColor clearColor].CGColor;
    _ringMask.strokeColor = [UIColor whiteColor].CGColor;
    _ringMask.lineCap = kCALineCapRound;
    _ringMask.lineJoin = kCALineJoinRound;
    CGFloat th = DJPDouble(@"apertureThickness", 3.5);
    if (th < 0.5) th = 0.5;
    if (th > 14) th = 14;
    _ringMask.lineWidth = th;
    _ringLayer.mask = _ringMask;

    [self.layer addSublayer:_ringLayer];

    if (DJPBool(@"shadowEnabled", NO)) {
        _ringGlow = [CALayer layer];
        _ringGlow.backgroundColor = [UIColor clearColor].CGColor;
        _ringGlow.shadowColor = color.CGColor;
        _ringGlow.shadowOpacity = DJPDouble(@"shadowOpacity", 0.5);
        _ringGlow.shadowRadius = DJPDouble(@"shadowSpread", 5.0);
        _ringGlow.shadowOffset = CGSizeMake(0, DJPDouble(@"shadowOffset", 4.5));
        _ringGlow.opacity = 0;
        [self.layer addSublayer:_ringGlow];
    }

    if (!DJPIsLowPower()) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (style == 1 || style == 2) {
            CABasicAnimation *rot = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            rot.fromValue = @(0);
            rot.toValue = @(M_PI * 2);
            rot.duration = (style == 2) ? 1.6 : 4.0;
            rot.repeatCount = HUGE_VALF;
            [_ringLayer addAnimation:rot forKey:@"djp.spin"];
        } else if (style == 4) {
            CABasicAnimation *dash = [CABasicAnimation animationWithKeyPath:@"lineDashPhase"];
            dash.fromValue = @(0);
            dash.toValue = @(24);
            dash.duration = 0.8;
            dash.repeatCount = HUGE_VALF;
            [_ringMask addAnimation:dash forKey:@"djp.dash"];
        } else if (style == 3) {
            CABasicAnimation *flash = [CABasicAnimation animationWithKeyPath:@"opacity"];
            flash.fromValue = @(0.35);
            flash.toValue = @(1.0);
            flash.duration = 0.5;
            flash.autoreverses = YES;
            flash.repeatCount = HUGE_VALF;
            [_ringLayer addAnimation:flash forKey:@"djp.flash"];
        }
        [CATransaction commit];
    }
    DJPLog(@"[fx] 光圈 style=%ld thickness=%.1f", (long)style, th);
}

#pragma mark - 粒子

- (void)setupParticles {
    NSInteger style = DJPInt(@"particleStyle", 0);
    _emitter = [CAEmitterLayer layer];
    _emitter.emitterShape = kCAEmitterLayerRectangle;
    _emitter.renderMode = kCAEmitterLayerAdditive;

    CAEmitterCell *cell = [CAEmitterCell emitterCell];
    cell.birthRate = (style == 3) ? 6 : 12;
    cell.lifetime = 4.0;
    cell.velocity = (style == 1) ? 22 : 40;
    cell.velocityRange = 20;
    cell.yAcceleration = (style == 2) ? 120 : -6;
    cell.scale = 0.6;
    cell.scaleRange = 0.3;
    cell.alphaSpeed = -0.25;
    cell.emissionRange = M_PI * 2;

    UIColor *tint = [UIColor whiteColor];
    if (style == 0) { cell.name = @"star"; }
    else if (style == 1) { tint = [UIColor colorWithWhite:1.0 alpha:0.45]; cell.name = @"bubble"; }
    else if (style == 2) { tint = [UIColor colorWithRed:0.6 green:0.8 blue:1.0 alpha:0.8]; cell.name = @"rain"; cell.velocity = 120; cell.lifetime = 1.2; }
    else { tint = [UIColor colorWithWhite:1.0 alpha:0.9]; cell.name = @"snow"; cell.velocity = 18; cell.lifetime = 6.0; }

    cell.contents = (__bridge id)[self particleImageForStyle:style tint:tint].CGImage;
    _emitter.emitterCells = @[cell];
    if (_ringLayer) [self.layer insertSublayer:_emitter above:_ringLayer];
    else [self.layer addSublayer:_emitter];
    DJPLog(@"[fx] 粒子 style=%ld", (long)style);
}

- (UIImage *)particleImageForStyle:(NSInteger)style tint:(UIColor *)tint {
    CGSize s = (style == 0) ? CGSizeMake(10, 10) : CGSizeMake(8, 8);
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:s];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        [tint setFill];
        if (style == 0) {
            // 四角星
            CGContextMoveToPoint(c, s.width / 2, 0);
            CGContextAddLineToPoint(c, s.width * 0.62, s.height * 0.38);
            CGContextAddLineToPoint(c, s.width, s.height / 2);
            CGContextAddLineToPoint(c, s.width * 0.62, s.height * 0.62);
            CGContextAddLineToPoint(c, s.width / 2, s.height);
            CGContextAddLineToPoint(c, s.width * 0.38, s.height * 0.62);
            CGContextAddLineToPoint(c, 0, s.height / 2);
            CGContextAddLineToPoint(c, s.width * 0.38, s.height * 0.38);
            CGContextFillPath(c);
        } else if (style == 2) {
            CGContextFillRect(c, CGRectMake(s.width * 0.4, 0, s.width * 0.2, s.height));
        } else {
            CGContextFillEllipseInRect(c, CGRectMake(0, 0, s.width, s.height));
        }
    }];
}

#pragma mark - 布局

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (w < 1 || h < 1) return;

    // 调试红框：用来确认这一层到底显示没显示
    if (DJPBool(@"debugFrame", NO)) {
        self.layer.borderWidth = 2.0;
        self.layer.borderColor = [UIColor redColor].CGColor;
        self.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.25];
    } else {
        self.layer.borderWidth = 0;
        self.backgroundColor = [UIColor clearColor];
    }

    _backdropLayer.opacity = (float)DJPDouble(@"backdropAlpha", 1.0);
    _backdropLayer.frame = self.bounds;
    _backdropLayer.cornerRadius = h / 2.0;
    _playerLayer.opacity = (float)DJPDouble(@"backdropAlpha", 1.0);
    _playerLayer.frame = self.bounds;
    _playerLayer.cornerRadius = h / 2.0;
    _playerLayer.masksToBounds = YES;

    // 左右素材：高度 = 岛高 × size，宽度按素材比例
    [self layoutSide:_leftView sizeKey:@"leftSize" offsetKey:@"leftOffset" left:YES
                   w:w h:h];
    [self layoutSide:_rightView sizeKey:@"rightSize" offsetKey:@"rightOffset" left:NO
                   w:w h:h];

    CGFloat th = DJPDouble(@"apertureThickness", 3.5);
    CGRect rf = CGRectInset(self.bounds, -th * 0.5, -th * 0.5);
    _ringLayer.frame = rf;
    _ringMask.frame = _ringLayer.bounds;
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(_ringLayer.bounds, th / 2, th / 2)
                                                   cornerRadius:(h + th) / 2.0];
    _ringMask.path = path.CGPath;
    if (DJPInt(@"apertureStyle", 1) == 4) {
        _ringMask.lineDashPattern = @[@12, @12];
    }
    _ringGlow.frame = rf;
    _ringGlow.shadowPath = path.CGPath;
    _ringGlow.opacity = 1.0;

    _emitter.emitterPosition = CGPointMake(w / 2, h / 2);
    _emitter.emitterSize = CGSizeMake(w, h * 0.8);
    _emitter.frame = self.bounds;
}

- (void)layoutSide:(UIImageView *)view sizeKey:(NSString *)sizeKey offsetKey:(NSString *)offsetKey
              left:(BOOL)left w:(CGFloat)w h:(CGFloat)h {
    if (!view) return;
    CGFloat size = DJPDouble(sizeKey, 0.9);
    if (size < 0.3) size = 0.3;
    if (size > 1.6) size = 1.6;
    CGFloat sh = h * size;
    CGFloat aspect = 1.0;
    CGSize isz = view.image.size;
    if (isz.height > 0) aspect = isz.width / isz.height;
    CGFloat sw = sh * aspect;
    CGFloat maxW = w * 0.45;
    if (sw > maxW) { sw = maxW; sh = sw / MAX(aspect, 0.01); }
    CGFloat off = DJPDouble(offsetKey, 2.0);
    CGFloat x = left ? off : (w - sw - off);
    view.frame = CGRectMake(x, (h - sh) / 2.0, sw, sh);
    view.layer.cornerRadius = sh / 2.0;
    view.layer.masksToBounds = YES;
}

#pragma mark - 激活

- (void)setActive:(BOOL)active animated:(BOOL)animated {
    self.islandActive = active;
    if (active && !self.built) [self reloadFromPrefs];
    CGFloat target = active ? 1.0 : 0.0;
    if (animated) {
        [UIView animateWithDuration:0.18 animations:^{ self.alpha = target; }];
    } else {
        self.alpha = target;
    }
    self.hidden = !active;
    if (_player) {
        if (active) [_player play];
        else [_player pause];
    }
}

@end
