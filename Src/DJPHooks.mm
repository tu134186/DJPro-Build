#import "DJP.h"
#import "DJPFXView.h"
#import <objc/runtime.h>
#import <objc/message.h>
// 避免依赖 substrate.h：直接声明（Theos 的 tweak 默认已链 libsubstrate）
extern "C" void MSHookMessageEx(Class _class, SEL sel, IMP imp, IMP *result);
#import <notify.h>

// 关联键
static const void *kDJPOverlayKey = &kDJPOverlayKey;
static const void *kDJPOriginalBGKey = &kDJPOriginalBGKey;
static const void *kDJPHiddenListKey = &kDJPHiddenListKey;

static BOOL gStarted = NO;
static int gPrefsToken = 0;
static NSString *gLastTreeSig = nil;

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

// 内容层：不能藏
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

// 背景层：只藏这些"已知"的类（照 ios16dao 的 Hook 目标得出的名单）
// _SBGainMapView / _SBSystemApertureMagiciansCurtainView / MTMaterialView
static BOOL DJPIsBackgroundClass(NSString *cn) {
    if (cn.length == 0) return NO;
    static NSArray *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"GainMap", @"Curtain", @"MTMaterialView", @"BackdropView",
                 @"BlurView", @"Vibrancy"];
    });
    for (NSString *k in keys) if ([cn containsString:k]) return YES;
    return NO;
}


// 递归找已知背景层（深度优先，命中即整棵隐藏，不再往下钻）
static void DJPCollectBackground(UIView *v, NSInteger depth, UIView *overlay, NSMutableArray *out) {
    if (!v || depth > 4 || v == overlay) return;
    NSString *cn = NSStringFromClass(v.class);
    if (DJPIsContentClass(cn)) return;              // 内容层连子树一起跳过
    if (DJPIsBackgroundClass(cn)) { [out addObject:v]; return; }
    for (UIView *s in v.subviews) DJPCollectBackground(s, depth + 1, overlay, out);
}

// 递归找内容视图（SAUIElementView 之类）
static UIView *DJPFindContentView(UIView *root, NSInteger depth) {
    if (!root || depth > 4) return nil;
    for (UIView *s in root.subviews) {
        if (DJPIsContentClass(NSStringFromClass(s.class))) return s;
        UIView *r = DJPFindContentView(s, depth + 1);
        if (r) return r;
    }
    return nil;
}

#pragma mark - 视图树导出

static void DJPBuildTree(UIView *v, NSInteger depth, NSInteger maxDepth, NSMutableString *out, NSMutableString *sig) {
    if (!v || depth > maxDepth) return;
    NSString *pad = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
    [out appendFormat:@"%@%@ frame=%@ alpha=%.2f hid=%d\n",
        pad, NSStringFromClass(v.class),
        NSStringFromCGRect(v.frame), v.alpha, v.hidden ? 1 : 0];
    if (depth <= 3) [sig appendFormat:@"%@|", NSStringFromClass(v.class)];
    for (UIView *s in v.subviews) DJPBuildTree(s, depth + 1, maxDepth, out, sig);
}

// 把岛的视图树写到 tree.log，并在 djpro.log 里留一行摘要。
// 只在层级"签名"变化时导出，避免刷屏。
static void DJPDumpTreeIfNeeded(UIView *container) {
    NSMutableString *out = [NSMutableString string];
    NSMutableString *sig = [NSMutableString string];
    // 父链与兄弟：定位黑底到底谁画的
    NSMutableArray *chain = [NSMutableArray array];
    for (UIView *p = container; p && chain.count < 4; p = p.superview) {
        [chain addObject:[NSString stringWithFormat:@"%@%@", [@"" stringByPaddingToLength:chain.count * 2 withString:@" " startingAtIndex:0], NSStringFromClass(p.class)]];
    }
    [out appendString:@"== 父链 ==\n"];
    [out appendString:[chain componentsJoinedByString:@" <- \n"]];
    [out appendFormat:@"\n\n== 兄弟 ==\n"];
    UIView *par = container.superview;
    if (par) {
        for (UIView *sib in par.subviews) {
            [out appendFormat:@"%@ frame=%@ alpha=%.2f hid=%d\n",
                NSStringFromClass(sib.class), NSStringFromCGRect(sib.frame), sib.alpha, sib.hidden ? 1 : 0];
        }
    }
    [out appendString:@"\n== 容器内 ==\n"];
    DJPBuildTree(container, 0, 6, out, sig);
    NSString *s = sig;
    if (gLastTreeSig && [gLastTreeSig isEqualToString:s]) return;
    gLastTreeSig = [s copy];

    NSString *path = [DJPBaseDir() stringByAppendingPathComponent:@"tree.log"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    NSUInteger lines = [[out componentsSeparatedByString:@"\n"] count];
    DJPLog(@"[tree] 视图树已更新（%lu 行）写入 tree.log；顶层子视图 %lu 个",
           (unsigned long)lines, (unsigned long)container.subviews.count);
    NSArray *first = [[out componentsSeparatedByString:@"\n"] subarrayWithRange:
                      NSMakeRange(0, MIN((NSUInteger)8, lines))];
    DJPLog(@"[tree] %@", [first componentsJoinedByString:@" / "]);
}

#pragma mark - 容器处理

static void DJPApplyHidden(UIView *container, DJPFXView *overlay, BOOL hide) {
    NSMutableArray *list = objc_getAssociatedObject(container, kDJPHiddenListKey);
    if (hide) {
        if (list.count) return;                 // 已经处理过

        NSMutableArray *found = [NSMutableArray array];
        DJPCollectBackground(container, 0, overlay, found);   // 递归，容器的子视图是包装层
        // 无论有没有找到子视图背景类，容器自身的背景色都要清掉：
        // 真机视图树证明容器里没有 GainMap/Curtain，黑色来自容器自己
        if (!objc_getAssociatedObject(container, kDJPOriginalBGKey)) {
            objc_setAssociatedObject(container, kDJPOriginalBGKey,
                                     container.backgroundColor ?: [UIColor clearColor],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        container.backgroundColor = [UIColor clearColor];
        if (found.count == 0) {
            DJPLog(@"[hide] 子视图无已知背景类，已清空容器背景色（黑底来自容器自身）");
        }
        for (UIView *v in found) v.hidden = YES;
        list = found;
        objc_setAssociatedObject(container, kDJPHiddenListKey, list, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSMutableArray *names = [NSMutableArray array];
        for (UIView *v in list) [names addObject:NSStringFromClass(v.class)];
        DJPLog(@"[hide] 隐藏背景视图 %lu 个: %@", (unsigned long)list.count,
               [names componentsJoinedByString:@","]);
    } else {
        if (list.count == 0) return;
        for (UIView *v in list) v.hidden = NO;
        objc_setAssociatedObject(container, kDJPHiddenListKey, @[], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UIColor *bg = objc_getAssociatedObject(container, kDJPOriginalBGKey);
        container.backgroundColor = bg;
        DJPLog(@"[hide] 恢复背景视图 %lu 个", (unsigned long)list.count);
    }
}

static void DJPHandleContainer(UIView *container) {
    static BOOL inHandle = NO;
    if (inHandle) return;
    if (!container || container.bounds.size.width < 24 || container.bounds.size.height < 16) return;

    DJPFXView *overlay = objc_getAssociatedObject(container, kDJPOverlayKey);
    BOOL want = DJPShouldShow();

    CGFloat sw = container.window.bounds.size.width;
    if (sw > 0 && container.bounds.size.width > sw * 0.95) return;

    inHandle = YES;

    if (!want) {
        if (overlay) {
            [overlay setActive:NO animated:NO];
            DJPApplyHidden(container, overlay, NO);
        }
        inHandle = NO;
        return;
    }

    if (!overlay) {
        overlay = [[DJPFXView alloc] initWithFrame:container.bounds];
        objc_setAssociatedObject(container, kDJPOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        // 找到真正承载内容的视图，把特效层插在它下面（同父，层级紧邻）
        UIView *content = DJPFindContentView(container, 0);
        // 真机视图树：container -> UIView(145x49 光晕) -> UIView(125x36 内容宿主) -> 内容
        // 取"尺寸等于岛内容区"的那层 UIView 作宿主，index 0 = 贴宿主背景之上、内容之下
        UIView *host = container;
        for (UIView *v in container.subviews) {
            if (DJPIsContentClass(NSStringFromClass(v.class))) continue;
            if (v.subviews.count > 0) host = v;
        }
        if (content && content.superview) host = content.superview;
        NSInteger idx = 0;
        [host insertSubview:overlay atIndex:idx];
        overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        DJPLog(@"[attach] 挂载 idx=%ld host=%@ content=%@ container=%@ bounds=%@",
               (long)idx, NSStringFromClass(host.class),
               content ? NSStringFromClass(content.class) : @"(无)",
               NSStringFromClass(container.class), NSStringFromCGRect(container.bounds));
        DJPDumpTreeIfNeeded(container);
    }

    UIView *hostView = overlay.superview;
    if (hostView) {
        CGRect want = [hostView convertRect:container.bounds fromView:container];
        if (!CGRectEqualToRect(overlay.frame, want)) overlay.frame = want;
    }
    [overlay setActive:YES animated:NO];

    DJPApplyHidden(container, overlay, DJPBool(@"hideSystemBlack", YES));
    inHandle = NO;
}

#pragma mark - 扫描

static void DJPScanNow(void) {
    @autoreleasepool {
        NSMutableArray<UIView *> *found = [NSMutableArray array];
        for (UIWindow *win in DJPWindows()) {
            NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
            NSInteger guard = 0;
            while (queue.count && guard++ < 4000) {
                UIView *v = queue.firstObject;
                [queue removeObjectAtIndex:0];
                NSString *cn = NSStringFromClass(v.class);
                if ([cn containsString:@"SystemApertureContainerView"]) {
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
        // 多个候选时，取面积最大的那个（真正在显示的岛）
        [found sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat aa = a.bounds.size.width * a.bounds.size.height;
            CGFloat bb = b.bounds.size.width * b.bounds.size.height;
            if (aa > bb) return NSOrderedAscending;
            if (aa < bb) return NSOrderedDescending;
            return NSOrderedSame;
        }];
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
            DJPKeepAliveTick();
            DJPScanNow();
        }
    });
    dispatch_resume(timer);
}

void DJProStart(void) {
    if (gStarted) return;
    gStarted = YES;
    DJPLog(@"[boot] 岛匠Pro %@ v%@ 启动 pid=%d", DJPVersionMarker, DJP_VERSION, getpid());

    [[NSFileManager defaultManager] createDirectoryAtPath:DJPAssetsDir()
                              withIntermediateDirectories:YES attributes:nil error:NULL];

    if (NSClassFromString(@"SBSystemApertureContainerView")) {
        DJPInstallHook(@"SBSystemApertureContainerView", @selector(layoutSubviews),
                       (IMP)hook_container_layout, (IMP *)&orig_container_layout, NO);
        DJPInstallHook(@"SBSystemApertureContainerView", @selector(didMoveToWindow),
                       (IMP)hook_container_didMove, (IMP *)&orig_container_didMove, NO);
    } else {
        DJPInstallHook(@"_SBSystemApertureContainerView", @selector(layoutSubviews),
                       (IMP)hook_container_layout, (IMP *)&orig_container_layout, NO);
    }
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
        gLastTreeSig = nil;          // 允许重新导出视图树
        DJPScanNow();
    });

    DJPStartTimer();
    DJProRescan();
    DJPLog(@"[boot] 钩子与定时器就绪");
}
