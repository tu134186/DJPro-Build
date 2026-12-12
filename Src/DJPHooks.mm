#import "DJP.h"
#import "DJPFXView.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <notify.h>

// 关联键
static const void *kDJPOverlayKey = &kDJPOverlayKey;
static const void *kDJPOriginalBGKey = &kDJPOriginalBGKey;
static const void *kDJPHiddenListKey = &kDJPHiddenListKey;

static BOOL gStarted = NO;
static int gPrefsToken = 0;

#pragma mark - 工具

static NSArray<UIWindow *> *DJPWindows(void) {
    NSMutableArray *wins = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w && !w.hidden) [wins addObject:w];
        }
    }
    if (wins.count == 0) {
        UIWindow *kw = [UIApplication sharedApplication].keyWindow;
        if (kw) [wins addObject:kw];
    }
    return wins;
}

static BOOL DJPIsContentClass(NSString *cn) {
    if (cn.length == 0) return NO;
    static NSArray *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"SAUIElementView", @"ElementView", @"ContentProvider",
                 @"Accessory", @"ContentView", @"Sensor"];
    });
    for (NSString *k in keys) if ([cn containsString:k]) return YES;
    return NO;
}

static BOOL DJPIsBackgroundClass(NSString *cn) {
    if (cn.length == 0) return NO;
    static NSArray *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"GainMap", @"MagiciansCurtain", @"MTMaterialView",
                 @"Backdrop", @"Blur", @"Shadow", @"Glow", @"Ring"];
    });
    for (NSString *k in keys) if ([cn containsString:k]) return YES;
    return NO;
}

#pragma mark - 容器处理

static void DJPApplyHidden(UIView *container, DJPFXView *overlay, BOOL hide) {
    NSMutableArray *list = objc_getAssociatedObject(container, kDJPHiddenListKey);
    if (hide) {
        if (list.count) return;                 // 已经处理过
        list = [NSMutableArray array];
        for (UIView *v in container.subviews) {
            if (v == overlay) continue;
            if (DJPIsContentClass(NSStringFromClass(v.class))) continue;
            if (v.hidden) continue;
            [list addObject:v];
            v.hidden = YES;
        }
        objc_setAssociatedObject(container, kDJPHiddenListKey, list, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!objc_getAssociatedObject(container, kDJPOriginalBGKey)) {
            objc_setAssociatedObject(container, kDJPOriginalBGKey, container.backgroundColor ?: [UIColor clearColor],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        container.backgroundColor = [UIColor clearColor];
        NSMutableArray *names = [NSMutableArray array];
        for (UIView *v in list) [names addObject:NSStringFromClass(v.class)];
        DJPLog(@"[hide] 隐藏背景视图 %lu 个: %@", (unsigned long)list.count,
               [names componentsJoinedByString:@","]);
    } else {
        if (!list.count) return;
        for (UIView *v in list) if (v.superview == container) v.hidden = NO;
        objc_setAssociatedObject(container, kDJPHiddenListKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIColor *bg = objc_getAssociatedObject(container, kDJPOriginalBGKey);
        container.backgroundColor = bg;
        DJPLog(@"[hide] 恢复背景视图 %lu 个", (unsigned long)list.count);
    }
}

static void DJPHandleContainer(UIView *container) {
    if (!container || container.bounds.size.width < 24 || container.bounds.size.height < 16) return;

    DJPFXView *overlay = objc_getAssociatedObject(container, kDJPOverlayKey);

    BOOL want = DJPShouldShow();
    // 岛是否真的在显示：宽度不超过屏幕 95%
    CGFloat sw = container.window.bounds.size.width;
    if (sw > 0 && container.bounds.size.width > sw * 0.95) return;

    if (!want) {
        if (overlay) {
            [overlay setActive:NO animated:YES];
            DJPApplyHidden(container, overlay, NO);
        }
        return;
    }

    if (!overlay) {
        // 扫描一次，输出视图树（诊断用，只在首次）
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSMutableArray *names = [NSMutableArray array];
            for (UIView *v in container.subviews) {
                [names addObject:NSStringFromClass(v.class)];
            }
            DJPLog(@"[tree] container=%@ bounds=%@ subviews=[%@]",
                   NSStringFromClass(container.class),
                   NSStringFromCGRect(container.bounds),
                   [names componentsJoinedByString:@", "]);
        });

        overlay = [[DJPFXView alloc] initWithFrame:container.bounds];
        objc_setAssociatedObject(container, kDJPOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        // 插到第一个“内容视图”下面；没有内容视图就放最上层
        NSInteger idx = (NSInteger)container.subviews.count;
        for (NSInteger i = 0; i < (NSInteger)container.subviews.count; i++) {
            UIView *v = container.subviews[i];
            if (DJPIsContentClass(NSStringFromClass(v.class))) { idx = i; break; }
        }
        if (idx > (NSInteger)container.subviews.count) idx = (NSInteger)container.subviews.count;
        [container insertSubview:overlay atIndex:idx];
        overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        DJPLog(@"[attach] 挂载特效层 idx=%ld container=%@", (long)idx, NSStringFromClass(container.class));
    }

    if (!CGRectEqualToRect(overlay.frame, container.bounds)) {
        overlay.frame = container.bounds;
    }
    [overlay setActive:YES animated:NO];

    DJPApplyHidden(container, overlay, DJPBool(@"hideSystemBlack", YES));
}

#pragma mark - 扫描

static void DJPScanNow(void) {
    @autoreleasepool {
        NSMutableArray<UIView *> *found = [NSMutableArray array];
        for (UIWindow *win in DJPWindows()) {
            // 广度优先，最多 12 层
            NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
            NSInteger guard = 0;
            while (queue.count && guard++ < 4000) {
                UIView *v = queue.firstObject;
                [queue removeObjectAtIndex:0];
                NSString *cn = NSStringFromClass(v.class);
                if ([cn containsString:@"SystemApertureContainerView"]) {
                    // 只取最外层
                    BOOL nested = NO;
                    for (UIView *p = v.superview; p; p = p.superview) {
                        if ([NSStringFromClass(p.class) containsString:@"SystemApertureContainerView"]) {
                            nested = YES; break;
                        }
                    }
                    if (!nested) [found addObject:v];
                }
                if (v.subviews.count) [queue addObjectsFromArray:v.subviews];
            }
        }
        for (UIView *c in found) DJPHandleContainer(c);
    }
}

void DJProRescan(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ DJPScanNow(); });
}

#pragma mark - 钩子

static void (*orig_container_layout)(id, SEL);
static void hook_container_layout(id self, SEL _cmd) {
    orig_container_layout(self, _cmd);
    DJPHandleContainer((UIView *)self);
}

static void (*orig_container_didMove)(id, SEL);
static void hook_container_didMove(id self, SEL _cmd) {
    orig_container_didMove(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{ DJPHandleContainer((UIView *)self); });
}

static void (*orig_element_layout)(id, SEL);
static void hook_element_layout(id self, SEL _cmd) {
    orig_element_layout(self, _cmd);
    UIView *v = (UIView *)self;
    UIView *c = v.superview;
    NSInteger depth = 0;
    while (c && depth++ < 4) {
        if ([NSStringFromClass(c.class) containsString:@"SystemApertureContainerView"]) {
            DJPHandleContainer(c);
            return;
        }
        c = c.superview;
    }
}

static void (*orig_appDidFinish)(id, SEL, id);
static void hook_appDidFinish(id self, SEL _cmd, id app) {
    orig_appDidFinish(self, _cmd, app);
    DJPLog(@"[hook] SpringBoard 启动完成");
    DJProStart();
}

static void DJPInstallHook(NSString *clsName, SEL sel, IMP newImp, IMP *origOut, BOOL isClassMethod) {
    Class cls = NSClassFromString(clsName);
    if (!cls) {
        DJPLog(@"[hook] 缺少类 %@（跳过 %@）", clsName, NSStringFromSelector(sel));
        return;
    }
    Class target = isClassMethod ? object_getClass(cls) : cls;
    if (!class_getInstanceMethod(target, sel)) {
        DJPLog(@"[hook] %@ 无方法 %@（跳过）", clsName, NSStringFromSelector(sel));
        return;
    }
    MSHookMessageEx(target, sel, newImp, origOut);
    DJPLog(@"[hook] OK %@ -%@", clsName, NSStringFromSelector(sel));
}

#pragma mark - 启动

static void DJPStartTimer(void) {
    static dispatch_source_t timer = nil;
    if (timer) return;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                              1 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            static BOOL lastShow = NO;
            BOOL show = DJPShouldShow();
            if (show != lastShow) {
                lastShow = show;
                DJPLog(@"[timer] 展示状态 %d (recording=%d lowPower=%d)", show,
                       DJPIsRecording(), DJPIsLowPower());
            }
            DJPScanNow();
        }
    });
    dispatch_resume(timer);
}

void DJProStart(void) {
    if (gStarted) return;
    gStarted = YES;
    DJPLog(@"[boot] 岛匠Pro v%@ 启动 pid=%d", DJP_VERSION, getpid());

    [[NSFileManager defaultManager] createDirectoryAtPath:DJPAssetsDir()
                              withIntermediateDirectories:YES attributes:nil error:NULL];

    if (NSClassFromString(@"SBSystemApertureContainerView")) {
        DJPInstallHook(@"SBSystemApertureContainerView", @selector(layoutSubviews),
                       (IMP)hook_container_layout, (IMP *)&orig_container_layout, NO);
    } else {
        DJPInstallHook(@"_SBSystemApertureContainerView", @selector(layoutSubviews),
                       (IMP)hook_container_layout, (IMP *)&orig_container_layout, NO);
    }
    DJPInstallHook(@"SBSystemApertureContainerView", @selector(didMoveToWindow),
                   (IMP)hook_container_didMove, (IMP *)&orig_container_didMove, NO);
    DJPInstallHook(@"SAUIElementView", @selector(layoutSubviews),
                   (IMP)hook_element_layout, (IMP *)&orig_element_layout, NO);
    DJPInstallHook(@"SpringBoard", @selector(applicationDidFinishLaunching:),
                   (IMP)hook_appDidFinish, (IMP *)&orig_appDidFinish, NO);

    int token = 0;
    notify_register_dispatch("com.minis.djpro/changed", &token, dispatch_get_main_queue(), ^(int t) {
        gPrefsToken++;
        DJPLog(@"[prefs] 变更通知 #%d", gPrefsToken);
        for (UIWindow *win in DJPWindows()) {
            NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
            NSInteger guard = 0;
            while (queue.count && guard++ < 4000) {
                UIView *v = queue.firstObject;
                [queue removeObjectAtIndex:0];
                DJPFXView *ov = objc_getAssociatedObject(v, kDJPOverlayKey);
                if (ov) [ov reloadFromPrefs];
                if (v.subviews.count) [queue addObjectsFromArray:v.subviews];
            }
        }
        DJPScanNow();
    });

    DJPStartTimer();
    DJProRescan();
    DJPLog(@"[boot] 钩子与定时器就绪");
}
