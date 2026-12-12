#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

// 岛上的特效层：底图 / 左右帧动画 / 光圈 / 粒子
@interface DJPFXView : UIView

@property (nonatomic, assign) BOOL islandActive;

- (void)reloadFromPrefs;     // 重建内容（切换素材/样式后调用）
- (void)setActive:(BOOL)active animated:(BOOL)animated;

@end
