#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <math.h>
#import "TallTimeConfig.h"
#import "TallTimePrivate.h"

// ============================================================================
// TallTime —— 锁屏时间纵向拉高（数字变高变瘦长、宽度不变）
//
// 原理：对时钟文本 label 施加 CGAffineTransform(1, scaleY)。scaleX 恒为 1，
//       所以宽度不变，只有纵向被拉伸。scaleY 由设置面板滑条提供（1.0~2.0）。
// 目标类（来自 LSTimeSeconds-iOS17 真机验证的逆向结论）：
//   iOS 17：CSProminentTimeView（CoverSheetKit），文本在 _textLabel / textLabel，
//           运行时常见类 _UIAnimatingLabel；
//   兜底：  SBFLockScreenDateView（iOS 15/16），文本在 _timeLabel / timeLabel。
// 编辑态：沿 superview 链检测 usesEditingLayout / Editing / Switcher / Gallery，
//         命中则完全旁路，不改变系统长按编辑壁纸时的字体预览。
// 稳定性：首次读到 label.transform 作为锚点存进 associatedObject，之后每次都从
//         锚点重新计算，避免系统反复 layoutSubviews 造成 transform 叠加抖动。
// 诊断版 v0.0.1：单文件覆盖写日志，确认命中类名/scale 后定版关闭日志。
// ============================================================================

static NSString *const kTallTimeVersion = @"0.0.1";
// ARC 下 associated object 的 key 必须是 const void *，用静态 char 取地址
static const char kTallTimeOriginalTransformKey = 0;
static const char kTallTimeLastScaleKey = 0;

// ---------- 轻量日志（覆盖写单文件，SpringBoard 可写全局目录，失败回退自身沙盒） ----------
static NSString *talltime_logPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *unified = @"/var/mobile/Documents/TallTime.log";
        NSString *probe = @"/var/mobile/Documents/.talltime_probe";
        if ([@"ok" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            [[NSFileManager defaultManager] removeItemAtPath:probe error:nil];
            path = unified;
        } else {
            NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
            path = docs.firstObject ?: @"/tmp/TallTime.log";
        }
    });
    return path;
}

static NSInteger talltime_logLines = 0;
static void talltime_log(NSString *msg) {
    if (talltime_logLines++ >= 120) return;   // 封顶，避免刷屏
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [@"" writeToFile:talltime_logPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    NSString *line = [NSString stringWithFormat:@"%@\n", msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:talltime_logPath()];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

// ---------- 工具 ----------
static BOOL talltime_isEditingPoster(UIView *view) {
    UIView *cur = view;
    NSInteger guardCount = 0;
    while (cur && guardCount++ < 12) {
        if ([cur respondsToSelector:@selector(usesEditingLayout)] &&
            [(id)cur performSelector:@selector(usesEditingLayout)]) {
            return YES;
        }
        NSString *cls = NSStringFromClass([cur class]) ?: @"";
        if ([cls containsString:@"Editing"] || [cls containsString:@"Switcher"] ||
            [cls containsString:@"Gallery"]) {
            return YES;
        }
        cur = cur.superview;
    }
    return NO;
}

static id talltime_ivarOrValue(id obj, NSString *key, const char *ivarName) {
    if (!obj) return nil;
    @try {
        id v = [obj valueForKey:key];
        if (v) return v;
    } @catch (NSException *e) {}
    Ivar ivar = class_getInstanceVariable(object_getClass(obj), ivarName);
    return ivar ? object_getIvar(obj, ivar) : nil;
}

// 找到真正承载时间文字的 label
static UIView *talltime_findTextLabel(UIView *timeView, BOOL isProminent) {
    if (!timeView) return nil;
    NSString *valueKey = isProminent ? @"textLabel" : @"timeLabel";
    const char *ivarName = isProminent ? "_textLabel" : "_timeLabel";
    UIView *label = talltime_ivarOrValue(timeView, valueKey, ivarName);
    if (label) return label;
    for (UIView *sub in timeView.subviews) {
        NSString *name = NSStringFromClass([sub class]) ?: @"";
        if ([name isEqualToString:@"_UIAnimatingLabel"] || [sub isKindOfClass:[UILabel class]]) {
            return sub;
        }
    }
    return nil;
}

static CGFloat talltime_currentScale(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"stretchScale"
                                                        defaultValue:@1.0];
    CGFloat scale = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (!isfinite(scale) || scale < 1.0) scale = 1.0;
    if (scale > 2.0) scale = 2.0;
    return scale;
}

// 核心：从锚点 transform 重建「scaleX=1, scaleY=比例」，绝不叠加
static void talltime_applyStretch(UIView *timeView, BOOL isProminent, NSString *where) {
    if (!timeView) return;
    TallTimeConfig *cfg = [TallTimeConfig talltime_shared];
    if (![cfg talltime_isEnabled]) return;
    if (talltime_isEditingPoster(timeView)) return;   // 编辑壁纸时完全让位

    UIView *label = talltime_findTextLabel(timeView, isProminent);
    if (!label) return;

    NSValue *anchor = objc_getAssociatedObject(label, &kTallTimeOriginalTransformKey);
    if (!anchor) {
        anchor = [NSValue valueWithCGAffineTransform:label.transform];
        objc_setAssociatedObject(label, &kTallTimeOriginalTransformKey, anchor,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_log([NSString stringWithFormat:
            @"[TT][ANCHOR] view=%@ label=%@ transform=%@ via=%@",
            NSStringFromClass([timeView class]), NSStringFromClass([label class]),
            NSStringFromCGAffineTransform(label.transform), where]);
    }

    CGFloat scale = talltime_currentScale();
    NSNumber *last = objc_getAssociatedObject(label, &kTallTimeLastScaleKey);
    if (last && fabs([last doubleValue] - scale) < 0.001 &&
        CGAffineTransformEqualToTransform(label.transform,
            CGAffineTransformScale(anchor.CGAffineTransformValue, 1.0, scale))) {
        return;   // 已应用且比例未变，避免重复写 transform
    }

    CGAffineTransform base = anchor.CGAffineTransformValue;
    CGAffineTransform target = CGAffineTransformScale(base, 1.0, scale);
    if (!CGAffineTransformEqualToTransform(label.transform, target)) {
        label.transform = target;
        label.clipsToBounds = NO;
        timeView.clipsToBounds = NO;
        objc_setAssociatedObject(label, &kTallTimeLastScaleKey, @(scale),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_log([NSString stringWithFormat:
            @"[TT][STRETCH] view=%@ label=%@ scaleY=%.2f frame=%@ via=%@",
            NSStringFromClass([timeView class]), NSStringFromClass([label class]),
            scale, NSStringFromCGRect(label.frame), where]);
    }
}

%hook CSProminentTimeView

- (void)layoutSubviews {
    %orig;
    talltime_applyStretch((UIView *)self, YES, @"Prominent.layoutSubviews");
}

- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        talltime_applyStretch((UIView *)self, YES, @"Prominent.didMoveToWindow");
    }
}

%end

%hook SBFLockScreenDateView

- (void)layoutSubviews {
    %orig;
    talltime_applyStretch((UIView *)self, NO, @"DateView.layoutSubviews");
}

- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        talltime_applyStretch((UIView *)self, NO, @"DateView.didMoveToWindow");
    }
}

%end

%ctor {
    @autoreleasepool {
        // 只读配置快照；观察者重载由 TallTimeConfig 负责，无定时器/轮询
        [TallTimeConfig talltime_shared];
        talltime_log([NSString stringWithFormat:
            @"=== TallTime v%@ ctor pid=%d enabled=%d scale=%.2f ===",
            kTallTimeVersion, getpid(),
            [[TallTimeConfig talltime_shared] talltime_isEnabled],
            talltime_currentScale()]);
    }
}
