// 岛匠Pro 核心头文件
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>

#define DJP_VERSION @"1.0.4"

// 偏好域
extern NSString *const DJP_DOMAIN;   // com.minis.djpro
extern NSString *const DJPVersionMarker;  // DJP-1.0.0（诊断用标记）

// 素材目录 /var/mobile/Library/DJPro/assets
NSString *DJPBaseDir(void);
NSString *DJPAssetsDir(void);
NSString *DJPAssetPath(NSString *file);

// 日志
void DJPLog(NSString *fmt, ...);

// 偏好读取
id      DJPPref(NSString *key);
BOOL    DJPBool(NSString *key, BOOL def);
NSInteger DJPInt(NSString *key, NSInteger def);
double  DJPDouble(NSString *key, double def);
NSString *DJPString(NSString *key);
NSArray *DJPArrayPref(NSString *key);
void    DJPSetPref(NSString *key, id value);

// 运行状态
BOOL DJPIsRecording(void);          // 是否正在录屏/投屏
BOOL DJPIsLowPower(void);
NSString *DJPFrontmostBundle(void);
BOOL DJPIsAppExcluded(void);
BOOL DJPShouldShow(void);           // 综合开关 + 时机 + 屏蔽

// 启动
void DJProStart(void);
void DJPKeepAliveTick(void);      // 1 秒一次：常驻模式维护元素
BOOL DJPKeepAliveActive(void);
void DJProRescan(void);
