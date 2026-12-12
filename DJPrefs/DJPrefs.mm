#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>

#define DJP_DOMAIN @"com.minis.djpro"
#define DJP_NOTIFY "com.minis.djpro/changed"

static NSString *DJPAssetsDir2(void) {
    return @"/var/mobile/Library/DJPro/assets";
}

static void DJPSet(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)DJP_DOMAIN);
    CFPreferencesAppSynchronize((__bridge CFStringRef)DJP_DOMAIN);
}
static id DJPGet(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)DJP_DOMAIN);
    return v ? (__bridge_transfer id)v : nil;
}

@interface DJPrefsListController : PSListController <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString *pendingKey;
@end

@implementation DJPrefsListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        for (PSSpecifier *s in _specifiers) {
            if ([s propertyForKey:@"action"]) [s setTarget:self];
        }
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.title = @"岛匠 Pro";
    [[NSFileManager defaultManager] createDirectoryAtPath:DJPAssetsDir2()
                              withIntermediateDirectories:YES attributes:nil error:NULL];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshLabels];
}

- (void)refreshLabels {
    NSString *bf = DJPGet(@"backdropFile");
    NSString *lf = DJPGet(@"leftFile");
    NSString *rf = DJPGet(@"rightFile");
    for (PSSpecifier *s in self.specifiers) {
        NSString *action = [s propertyForKey:@"action"];
        if (![action isKindOfClass:[NSString class]]) continue;
        if ([action isEqualToString:@"pickBackdrop"])
            [s setName:bf.length ? [NSString stringWithFormat:@"背景：%@", bf] : @"选择背景素材…"];
        else if ([action isEqualToString:@"pickLeft"])
            [s setName:lf.length ? [NSString stringWithFormat:@"左侧：%@", lf] : @"选择左侧素材…"];
        else if ([action isEqualToString:@"pickRight"])
            [s setName:rf.length ? [NSString stringWithFormat:@"右侧：%@", rf] : @"选择右侧素材…"];
        else if ([action isEqualToString:@"cycleColor"])
            [s setName:[NSString stringWithFormat:@"光圈颜色：%@", DJPGet(@"apertureColor") ?: @"#007AFF"]];
    }
    [self reloadSpecifiers];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key) {
        DJPSet(key, value);
        notify_post(DJP_NOTIFY);
    }
    [super setPreferenceValue:value specifier:specifier];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    id v = key ? DJPGet(key) : nil;
    return v ?: [specifier propertyForKey:@"default"];
}

#pragma mark - 选素材

- (void)pickBackdrop { [self startPickForKey:@"backdropFile"]; }
- (void)pickLeft     { [self startPickForKey:@"leftFile"]; }
- (void)pickRight    { [self startPickForKey:@"rightFile"]; }

- (void)startPickForKey:(NSString *)key {
    self.pendingKey = key;
    UIDocumentPickerViewController *p =
        [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.image", @"public.movie"]
                                                               inMode:UIDocumentPickerModeImport];
    p.delegate = self;
    p.allowsMultipleSelection = NO;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *src = urls.firstObject;
    if (!src || !self.pendingKey) return;
    NSString *dir = DJPAssetsDir2();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *name = src.lastPathComponent;
    NSString *dst = [dir stringByAppendingPathComponent:name];
    NSError *err = nil;
    [[NSFileManager defaultManager] removeItemAtPath:dst error:NULL];
    if (![[NSFileManager defaultManager] copyItemAtURL:src toURL:[NSURL fileURLWithPath:dst] error:&err]) {
        [self showMsg:[NSString stringWithFormat:@"导入失败：%@", err.localizedDescription]];
        return;
    }
    NSError *attrErr = nil;
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:dst error:&attrErr];
    DJPSet(self.pendingKey, name);
    if ([self.pendingKey isEqualToString:@"backdropFile"]) {
        NSString *ext = name.pathExtension.lowercaseString;
        BOOL video = [@[@"mp4", @"mov", @"m4v"] containsObject:ext];
        DJPSet(@"backdropType", video ? @2 : @1);
    }
    notify_post(DJP_NOTIFY);
    [self showMsg:[NSString stringWithFormat:@"已导入：%@", name]];
    self.pendingKey = nil;
    [self refreshLabels];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    self.pendingKey = nil;
}

- (void)showMsg:(NSString *)text {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"岛匠 Pro"
                                                              message:text
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 其它按钮

- (void)cycleColor {
    NSArray *colors = @[@"#007AFF", @"#FF3B30", @"#34C759", @"#AF52DE",
                        @"#FF9500", @"#5AC8FA", @"#FF2D55", @"#FFFFFF"];
    NSString *cur = DJPGet(@"apertureColor") ?: @"#007AFF";
    NSUInteger i = [colors indexOfObject:cur];
    NSString *next = colors[(i == NSNotFound ? 0 : (i + 1)) % colors.count];
    DJPSet(@"apertureColor", next);
    notify_post(DJP_NOTIFY);
    [self refreshLabels];
}

- (void)openLog {
    NSString *path = @"/var/mobile/Library/DJPro/djpro.log";
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!txt.length) txt = @"暂无日志：说明插件还没在 SpringBoard 里跑起来。\n\n装好后注销一次，打开任意音乐/录屏再看。";
    if (txt.length > 6000) txt = [txt substringFromIndex:txt.length - 6000];
    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.text = txt;
    tv.editable = NO;
    tv.font = [UIFont fontWithName:@"Menlo" size:10] ?: [UIFont systemFontOfSize:10];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.title = @"诊断日志";
    tv.frame = vc.view.bounds;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:tv];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openTree {
    NSString *path = @"/var/mobile/Library/DJPro/tree.log";
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!txt.length) txt = @"还没有视图树。\n\n先把「显示时机」设成常驻，等岛上出现一次特效，再回来看。";
    if (txt.length > 6000) txt = [txt substringFromIndex:txt.length - 6000];
    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.text = txt;
    tv.editable = NO;
    tv.font = [UIFont fontWithName:@"Menlo" size:10] ?: [UIFont systemFontOfSize:10];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.title = @"岛视图树";
    tv.frame = vc.view.bounds;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:tv];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)resetDefaults {
    NSArray *keys = @[@"enabled", @"mode", @"hideSystemBlack", @"backdropType", @"backdropFile",
                      @"backdropAlpha", @"leftEnabled", @"leftFile", @"rightEnabled", @"rightFile",
                      @"leftSize", @"rightSize", @"leftOffset", @"rightOffset", @"frameInterval",
                      @"decodeEdge", @"apertureEnabled", @"apertureStyle", @"apertureColor",
                      @"apertureThickness", @"shadowEnabled", @"particleEnabled", @"particleStyle"];
    for (NSString *k in keys) {
        CFPreferencesSetAppValue((__bridge CFStringRef)k, NULL, (__bridge CFStringRef)DJP_DOMAIN);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)DJP_DOMAIN);
    notify_post(DJP_NOTIFY);
    [self showMsg:@"参数已恢复默认（素材文件不会删除）"];
    [self refreshLabels];
}

- (void)aboutMe {
    [self showMsg:@"岛匠 Pro 1.0.0\n\n底图 / 左右帧动画 / 光圈 / 粒子 全部画在系统灵动岛上。\n素材目录：/var/mobile/Library/DJPro/assets\n\n素材建议：GIF 或 PNG，正方形最好，尺寸 ≥ 240×240。"];
}

@end
