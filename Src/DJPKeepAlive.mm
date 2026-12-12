#import "DJP.h"
#import <objc/message.h>
#import <objc/runtime.h>

// 常驻：向系统注册一个"透明"元素，让灵动岛在没有系统活动时也保持显示。
// 做法来自我们 DJ 0.2.0 已在真机验证过的路线（SBUISystemApertureContentProvider
// + SBActivityProvidedContentElement + registerElement:），这里只保留最小实现。

static id gElement = nil;
static id gAssertion = nil;
static BOOL gTried = NO;
static int gFailCount = 0;
static NSTimeInterval gRetryAfter = 0;

static NSString *DJPKAStatePath(void) {
    return [DJPBaseDir() stringByAppendingPathComponent:@"keepalive.state"];
}

BOOL DJPKeepAliveActive(void) {
    return gAssertion != nil;
}

#pragma mark - 尺寸定制（避免 compact 模式给满屏宽）

static const void *kKAContentViewKey = &kKAContentViewKey;

static CGFloat DJPKAContentWidth(id element) {
    UIView *v = objc_getAssociatedObject(element, kKAContentViewKey);
    if (!v) return 150.0;
    CGFloat w = v.bounds.size.width;
    w += 56.0;
    if (w < 150) w = 150;
    if (w > 340) w = 340;
    return w;
}

static NSDirectionalEdgeInsets DJPKAEdgeOutsets(id self, SEL _cmd, long long mode,
                                                NSDirectionalEdgeInsets suggested,
                                                NSDirectionalEdgeInsets maximum) {
    if (mode != 3) return suggested;            // 只改 compact
    CGFloat screenW = UIScreen.mainScreen.bounds.size.width;
    CGFloat inset = MAX(6.0, (screenW - DJPKAContentWidth(self)) / 2.0);
    if (maximum.leading > 0 && inset > maximum.leading) inset = maximum.leading;
    if (maximum.trailing > 0 && inset > maximum.trailing) inset = maximum.trailing;
    NSDirectionalEdgeInsets r = suggested;
    r.leading = inset;
    r.trailing = inset;
    return r;
}

static CGSize DJPKAIntrinsicCompact(id self, SEL _cmd) {
    CGFloat screenW = UIScreen.mainScreen.bounds.size.width;
    CGSize r = CGSizeMake(MIN(DJPKAContentWidth(self), screenW - 24), 36.6666667);
    return r;
}

static CGSize DJPKASizeThatFits(id self, SEL _cmd, CGSize size, UIView *view, long long mode) {
    if (!view) return CGSizeZero;
    CGSize s = [view sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
    if (s.width <= 0 || s.height <= 0) s = view.intrinsicContentSize;
    return s;
}

static Class DJPKASubclass(NSString *baseName) {
    NSString *subName = [baseName stringByAppendingString:@"DJPSub"];
    Class existing = NSClassFromString(subName);
    if (existing) return existing;
    Class base = NSClassFromString(baseName);
    if (!base) return Nil;
    Class sub = objc_allocateClassPair(base, subName.UTF8String, 0);
    if (!sub) return base;
    class_addMethod(sub, NSSelectorFromString(@"preferredEdgeOutsetsForLayoutMode:suggestedOutsets:maximumOutsets:"),
                    (IMP)DJPKAEdgeOutsets,
                    "{NSDirectionalEdgeInsets=dddd}@:q{NSDirectionalEdgeInsets=dddd}{NSDirectionalEdgeInsets=dddd}");
    class_addMethod(sub, NSSelectorFromString(@"intrinsicCompactContainerSize"),
                    (IMP)DJPKAIntrinsicCompact, "{CGSize=dd}@:");
    class_addMethod(sub, NSSelectorFromString(@"sizeThatFitsSize:forProvidedView:inLayoutMode:"),
                    (IMP)DJPKASizeThatFits, "{CGSize=dd}@:{CGSize=dd}@q");
    objc_registerClassPair(sub);
    return sub;
}

#pragma mark - 标识对象

@interface DJPKAIdentity : NSObject
@property (nonatomic, copy) NSString *elementIdentifier;
@property (nonatomic, copy) NSString *clientIdentifier;
@end
@implementation DJPKAIdentity
@end

#pragma mark - 注册 / 注销

static id DJPApertureController(void) {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        SEL sel = NSSelectorFromString(@"systemApertureControllerForMainDisplay");
        if (![app respondsToSelector:sel]) return nil;
        return ((id (*)(id, SEL))objc_msgSend)(app, sel);
    } @catch (NSException *e) { return nil; }
}

static void DJPKATeardown(NSString *reason) {
    @try {
        if (gAssertion && [gAssertion respondsToSelector:NSSelectorFromString(@"invalidateWithReason:")]) {
            ((void (*)(id, SEL, id))objc_msgSend)(gAssertion, NSSelectorFromString(@"invalidateWithReason:"), reason);
        }
    } @catch (NSException *e) { }
    gAssertion = nil;
    gElement = nil;
    DJPLog(@"[keepalive] 已注销（%@）", reason);
}

static BOOL DJPKASetup(void) {
    if (gAssertion) return YES;
    if (gFailCount >= 3) return NO;                       // 连续失败 3 次就放弃，避免拖慢 SpringBoard
    if (gRetryAfter > 0 && CACurrentMediaTime() < gRetryAfter) return NO;

    UIView *content = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 96, 32)];
    content.backgroundColor = [UIColor clearColor];
    content.userInteractionEnabled = NO;

    @try {
        Class providerClass = NSClassFromString(@"SBUISystemApertureContentProvider");
        Class customClass = NSClassFromString(@"SBUISystemApertureCustomContentProvider");
        if (!providerClass || !customClass) {
            DJPLog(@"[keepalive] 缺少内容提供者类，跳过");
            gFailCount = 3;
            return NO;
        }
        id leadingProvider = ((id (*)(id, SEL, id))objc_msgSend)([customClass alloc],
                            NSSelectorFromString(@"initWithView:"), content);
        id contentProvider = [[providerClass alloc] init];
        ((void (*)(id, SEL, id))objc_msgSend)(contentProvider,
             NSSelectorFromString(@"setLeadingContentViewProvider:"), leadingProvider);
        ((void (*)(id, SEL, id))objc_msgSend)(contentProvider,
             NSSelectorFromString(@"setMinimalContentViewProvider:"), leadingProvider);

        DJPKAIdentity *ident = [DJPKAIdentity new];
        ident.elementIdentifier = @"com.minis.djpro.keepalive";
        ident.clientIdentifier = @"com.apple.springboard";

        NSArray *names = @[@"SBActivityProvidedContentElement",
                           @"SBSystemApertureProvidedContentElement",
                           @"SBAlertProvidedContentElement"];
        id element = nil;
        for (NSString *n in names) {
            Class base = NSClassFromString(n);
            if (!base) continue;
            Class cls = DJPKASubclass(n) ?: base;
            element = ((id (*)(id, SEL, id, id))objc_msgSend)([cls alloc],
                        NSSelectorFromString(@"initWithIdentifier:contentProvider:"), ident, contentProvider);
            if (element) {
                DJPLog(@"[keepalive] 元素类 %@", cls);
                break;
            }
        }
        if (!element) {
            DJPLog(@"[keepalive] 没有可用的元素类");
            gFailCount = 3;
            return NO;
        }
        objc_setAssociatedObject(element, kKAContentViewKey, content, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        // 只允许 compact（3），不要展开/最小化
        if ([element respondsToSelector:NSSelectorFromString(@"setMaximumSupportedLayoutMode")]) {
            ((void (*)(id, SEL, long long))objc_msgSend)(element,
                NSSelectorFromString(@"setMaximumSupportedLayoutMode"), 3);
            ((void (*)(id, SEL, long long))objc_msgSend)(element,
                NSSelectorFromString(@"setMinimumSupportedLayoutMode"), 3);
        }

        id registrar = DJPApertureController();
        if (![registrar respondsToSelector:NSSelectorFromString(@"registerElement:")]) {
            DJPLog(@"[keepalive] 控制器不支持 registerElement:");
            gFailCount = 3;
            return NO;
        }
        id assertion = ((id (*)(id, SEL, id))objc_msgSend)(registrar, NSSelectorFromString(@"registerElement:"), element);
        if (!assertion) {
            gFailCount++;
            gRetryAfter = CACurrentMediaTime() + 30.0;
            DJPLog(@"[keepalive] registerElement 返回 nil，稍后重试（第 %d 次）", gFailCount);
            return NO;
        }
        gElement = element;        // 系统弱引用元素，必须自己持有
        gAssertion = assertion;
        gTried = YES;
        gFailCount = 0;
        DJPLog(@"[keepalive] 注册成功 element=%@ assertion=%p", [element class], assertion);
        return YES;
    } @catch (NSException *e) {
        DJPLog(@"[keepalive] 异常 %@：%@", e.name, e.reason);
        gFailCount++;
        gRetryAfter = CACurrentMediaTime() + 30.0;
        return NO;
    }
}

// 由 1 秒定时器调用：常驻模式要元素，其他模式不要
void DJPKeepAliveTick(void) {
    static BOOL lastWanted = NO;
    BOOL wanted = DJPBool(@"enabled", YES) && DJPInt(@"mode", 0) == 1;
    if (wanted == lastWanted && (wanted == NO || DJPKeepAliveActive())) return;
    lastWanted = wanted;
    if (wanted) {
        if (!DJPKeepAliveActive()) DJPKASetup();
    } else {
        if (DJPKeepAliveActive()) DJPKATeardown(@"常驻关闭");
    }
}
