#import "DJP.h"
#import <notify.h>
#import <dlfcn.h>

NSString *const DJP_DOMAIN = @"com.minis.djpro";
NSString *const DJPVersionMarker = @"DJP-1.0.2";

#pragma mark - 路径

NSString *DJPBaseDir(void) {
    return @"/var/mobile/Library/DJPro";
}
NSString *DJPAssetsDir(void) {
    return [DJPBaseDir() stringByAppendingPathComponent:@"assets"];
}
NSString *DJPAssetPath(NSString *file) {
    if (!file || file.length == 0) return nil;
    return [DJPAssetsDir() stringByAppendingPathComponent:file];
}

#pragma mark - 日志

static NSLock *gLogLock = nil;

void DJPLog(NSString *fmt, ...) {
    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"MM-dd HH:mm:ss";
        gLogLock = [[NSLock alloc] init];
        [[NSFileManager defaultManager] createDirectoryAtPath:DJPBaseDir()
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], msg];
    [gLogLock lock];
    NSString *path = [DJPBaseDir() stringByAppendingPathComponent:@"djpro.log"];
    // 超过 300KB 截断
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (attr && [attr fileSize] > 300 * 1024) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    if (fh) {
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } @catch (NSException *e) { }
    }
    [gLogLock unlock];
}

#pragma mark - 偏好

static BOOL gPrefsDirtyGuard = NO;

id DJPPref(NSString *key) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)DJP_DOMAIN);
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)DJP_DOMAIN);
    return v ? (__bridge_transfer id)v : nil;
}
BOOL DJPBool(NSString *key, BOOL def) {
    id v = DJPPref(key);
    return v ? [v boolValue] : def;
}
NSInteger DJPInt(NSString *key, NSInteger def) {
    id v = DJPPref(key);
    return v ? [v integerValue] : def;
}
double DJPDouble(NSString *key, double def) {
    id v = DJPPref(key);
    return v ? [v doubleValue] : def;
}
NSString *DJPString(NSString *key) {
    id v = DJPPref(key);
    if (!v) return nil;
    if ([v isKindOfClass:[NSString class]]) return v;
    return [v description];
}
NSArray *DJPArrayPref(NSString *key) {
    id v = DJPPref(key);
    return [v isKindOfClass:[NSArray class]] ? v : nil;
}
void DJPSetPref(NSString *key, id value) {
    if (!value) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, (__bridge CFStringRef)DJP_DOMAIN);
    } else {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)value,
                                 (__bridge CFStringRef)DJP_DOMAIN);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)DJP_DOMAIN);
    gPrefsDirtyGuard = YES;
    notify_post("com.minis.djpro/changed");
}

#pragma mark - 运行状态

BOOL DJPIsRecording(void) {
    // UIScreen.isCaptured 是公开 API（iOS 11+），录屏 / 有线投屏时为 YES
    for (UIScreen *s in [UIScreen screens]) {
        if (s.isCaptured) return YES;
    }
    return NO;
}

BOOL DJPIsLowPower(void) {
    return [[NSProcessInfo processInfo] isLowPowerModeEnabled];
}

static Class DJPClass(NSString *name) {
    Class c = NSClassFromString(name);
    return c;
}

NSString *DJPFrontmostBundle(void) {
    static Class appCtrl = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ appCtrl = DJPClass(@"SBApplicationController"); });
    if (!appCtrl) return nil;
    @try {
        id ctrl = [appCtrl performSelector:@selector(sharedInstance)];
        if (!ctrl) return nil;
        id app = nil;
        if ([ctrl respondsToSelector:@selector(frontmostApplication)])
            app = [ctrl performSelector:@selector(frontmostApplication)];
        if (!app && [ctrl respondsToSelector:@selector(_frontmostApplication)])
            app = [ctrl performSelector:@selector(_frontmostApplication)];
        if (!app) return nil;
        if ([app respondsToSelector:@selector(bundleIdentifier)])
            return [app performSelector:@selector(bundleIdentifier)];
    } @catch (NSException *e) {
        DJPLog(@"[app] frontmost 读取失败 %@", e.reason);
    }
    return nil;
}

BOOL DJPIsAppExcluded(void) {
    NSArray *list = DJPArrayPref(@"excludedApps");
    if (list.count == 0) return NO;
    NSString *bid = DJPFrontmostBundle();
    if (!bid) return NO;
    return [list containsObject:bid];
}

BOOL DJPShouldShow(void) {
    if (!DJPBool(@"enabled", YES)) return NO;
    if (DJPIsAppExcluded()) return NO;
    NSInteger mode = DJPInt(@"mode", 0);   // 0=仅录屏 1=常驻
    if (mode == 0 && !DJPIsRecording()) return NO;
    return YES;
}
