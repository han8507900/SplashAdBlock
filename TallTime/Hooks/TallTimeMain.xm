#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <math.h>
#import "TallTimeConfig.h"
#import "TallTimePrivate.h"
#import "TallTimePaths.h"

// ============================================================================
// TallTime —— 锁屏时间纵向拉高（数字变高，宽度不变）
//
// v0.0.2 方案变更（重要）：
//   v0.0.1 用 label.transform = scaleY 硬拉，两个问题：
//     1) transform 以 center 为锚点，高度翻倍后上下各溢出 ~60pt，超出 label 父
//        视图 bounds 被裁剪，看起来"被局限在某个框里"；
//     2) iOS 17 锁屏在休眠/点亮时用系统可变字体 SF Adaptive Soft Numeric 的
//        HGHT 轴做放大/缩小动画，会重新设置 label 字体，覆盖我们的 transform。
//   v0.0.2 改为直接控制字体的 HGHT 轴（100~500）：
//     - 字形本身变高，由字体度量驱动布局，不溢出 bounds、不被裁剪；
//     - hook label 的字体设置时机强制 HGHT，系统的锁屏动画改 HGHT 也被我们覆盖，
//       所以休眠/点亮时高度恒定，不再"等比例缩小"。
//   用户提供的 axs66.otf 经解析正是该字体的完整可变版本（HGHT/wdth/wght/SOFT），
//   随包注册后作为 descriptor 来源，确保 HGHT 轴可用。
//
// 滑条 stretchScale 1.0~2.0 -> HGHT 100~500。
// 编辑态：沿 superview 链检测 usesEditingLayout / Editing / Switcher / Gallery，
//         命中则完全旁路，不改变系统长按编辑壁纸时的字体预览。
// ============================================================================

static NSString *const kTallTimeVersion = @"0.0.2";
static const char kTallTimeOriginalTransformKey = 1;
static const char kTallTimeMarkedLabelKey = 2;

// 递归防护：apply 内部改 font/attributedText 会再次进入 hook
static NSInteger talltime_applyDepth = 0;
static BOOL talltime_fontDiagnosed = NO;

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
    if (talltime_logLines++ >= 160) return;   // 封顶，避免刷屏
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

static void talltime_registerFont(void) {
    NSString *path = talltime_resourcePath(@"/Library/Application Support/TallTime/axs66.otf");
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        talltime_log([NSString stringWithFormat:@"[TT][FONT] missing=%@", path]);
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    CFErrorRef error = NULL;
    BOOL ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &error);
    if (!ok && error) {
        // Already registered / same family as system font is fine.
        CFStringRef desc = CFErrorCopyDescription(error);
        talltime_log([NSString stringWithFormat:@"[TT][FONT] register note=%@",
                      (__bridge NSString *)desc ?: @"(none)"]);
        if (desc) CFRelease(desc);
        CFRelease(error);
    } else {
        talltime_log(@"[TT][FONT] registered axs66.otf");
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

static UIView *talltime_findTextLabel(UIView *timeView, BOOL isProminent) {
    if (!timeView) return nil;
    NSString *valueKey = isProminent ? @"textLabel" : @"timeLabel";
    const char *ivarName = isProminent ? "_textLabel" : "_timeLabel";
    UIView *label = talltime_ivarOrValue(timeView, valueKey, ivarName);
    if (label) return label;
    for (UIView *sub in timeView.subviews) {
        NSString *name = NSStringFromClass([sub class]) ?: @"";
        if ([name isEqualToString:@"_UIAnimatingLabel"] ||
            [name isEqualToString:@"SBUILegibilityLabel"] ||
            [sub isKindOfClass:[UILabel class]]) {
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

// stretchScale 1.0~2.0 -> HGHT 100~500
static CGFloat talltime_targetHGHT(void) {
    return 100.0 + (talltime_currentScale() - 1.0) * 400.0;
}

// UIFontDescriptorVariationAttribute 在部分 SDK 未以常量暴露，直接使用其字面量 key。
static NSString *const kTallTimeVariationAttr = @"NSFontVariationAttribute";

// 我们对 label 当前字体的名字做快照，避免重复日志
static NSString *talltime_systemFontName = nil;

// 关键：iOS 17 锁屏时间当前字体可能是 .SF Soft Time 等**静态字体，没有 HGHT 轴**，
// 给它加轴无效（v0.0.2 实测 vars={} 且字体名不变）。必须真正替换成随包的可变字体
// axs66.otf（SF Adaptive Soft Numeric，含 HGHT 轴），再设 HGHT。
static UIFont *talltime_variableBaseFont(CGFloat size, NSString **usedName) {
    NSArray *names = @[
        @"SFAdaptiveSoftNumeric-hg100wd",
        @"SF Adaptive Soft Numeric",
        @".SF Adaptive Soft Numeric",
        @"SFAdaptiveSoftNumeric"
    ];
    for (NSString *name in names) {
        UIFont *f = [UIFont fontWithName:name size:size];
        if (f) {
            if (usedName) *usedName = name;
            return f;
        }
    }
    return nil;
}

static UIFont *talltime_fontBySettingHGHT(UIFont *base, CGFloat hght) {
    if (!base) return nil;
    CGFloat size = base.pointSize;

    if (!talltime_systemFontName) {
        talltime_systemFontName = base.fontName ?: @"(nil)";
    }

    NSString *usedName = nil;
    UIFont *variableBase = talltime_variableBaseFont(size, &usedName);
    UIFont *source = variableBase ?: base;   // 找不到随包字体才退回原字体
    UIFontDescriptor *desc = source.fontDescriptor;
    if (!desc) return base;

    NSDictionary *existing = [desc objectForKey:kTallTimeVariationAttr];
    NSMutableDictionary *vars = existing ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    vars[@"HGHT"] = @(hght);
    UIFontDescriptor *newDesc = [desc fontDescriptorByAddingAttributes:@{
        kTallTimeVariationAttr: vars
    }];
    UIFont *result = [UIFont fontWithDescriptor:newDesc size:size] ?: source;

    if (!talltime_fontDiagnosed) {
        talltime_fontDiagnosed = YES;
        // 构造 HGHT=100 对照字体，比较 ascender 判断 HGHT 轴是否真的生效
        NSMutableDictionary *vars100 = [vars mutableCopy];
        vars100[@"HGHT"] = @(100.0);
        UIFontDescriptor *desc100 = [desc fontDescriptorByAddingAttributes:@{
            kTallTimeVariationAttr: vars100
        }];
        UIFont *f100 = [UIFont fontWithDescriptor:desc100 size:size];
        talltime_log([NSString stringWithFormat:
            @"[TT][FONTDBG] sys=%@ varbase=%@(%@) -> result=%@ | asc100=%.1f ascH=%.1f",
            talltime_systemFontName, usedName ?: @"NONE", variableBase.fontName ?: @"(nil)",
            result.fontName ?: @"(nil)", f100.ascender, result.ascender]);
    }
    return result;
}

static NSAttributedString *talltime_attributedBySettingHGHT(NSAttributedString *attr, CGFloat hght, BOOL *changed) {
    if (!attr || attr.length == 0) return attr;
    NSMutableAttributedString *m = [attr mutableCopy];
    __block BOOL did = NO;
    [m enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, m.length) options:0
               usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (![value isKindOfClass:[UIFont class]]) return;
        UIFont *font = (UIFont *)value;
        UIFont *newFont = talltime_fontBySettingHGHT(font, hght);
        if (newFont && ![newFont isEqual:font]) {
            [m addAttribute:NSFontAttributeName value:newFont range:range];
            did = YES;
        }
    }];
    if (changed) *changed = did;
    return did ? m : attr;
}

// 核心：把目标 label 的字体 HGHT 轴强制到设定值
static void talltime_applyHGHTToLabel(UIView *label, NSString *where) {
    if (!label || talltime_applyDepth > 0) return;
    if (![[TallTimeConfig talltime_shared] talltime_isEnabled]) return;
    if (talltime_isEditingPoster(label)) return;

    CGFloat hght = talltime_targetHGHT();

    // 清掉 v0.0.1 遗留的 scaleY transform，避免与 HGHT 方案叠加
    NSValue *old = objc_getAssociatedObject(label, &kTallTimeOriginalTransformKey);
    if (!old && !CGAffineTransformIsIdentity(label.transform)) {
        label.transform = CGAffineTransformIdentity;
        objc_setAssociatedObject(label, &kTallTimeOriginalTransformKey,
            [NSValue valueWithCGAffineTransform:CGAffineTransformIdentity],
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_log([NSString stringWithFormat:@"[TT][CLEAR] removed legacy transform on %@",
                      NSStringFromClass([label class])]);
    }

    talltime_applyDepth++;

    if ([label isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)label;
        NSAttributedString *attr = l.attributedText;
        if (attr.length) {
            BOOL changed = NO;
            NSAttributedString *newAttr = talltime_attributedBySettingHGHT(attr, hght, &changed);
            if (changed) {
                l.attributedText = newAttr;
            } else if (l.font) {
                UIFont *f = talltime_fontBySettingHGHT(l.font, hght);
                if (f && ![f isEqual:l.font]) l.font = f;
            }
        } else if (l.font) {
            UIFont *f = talltime_fontBySettingHGHT(l.font, hght);
            if (f && ![f isEqual:l.font]) l.font = f;
        }
    } else if ([label respondsToSelector:@selector(font)]) {
        @try {
            UIFont *base = [label valueForKey:@"font"];
            UIFont *f = talltime_fontBySettingHGHT(base, hght);
            if (f && ![f isEqual:base]) [label setValue:f forKey:@"font"];
        } @catch (NSException *e) {}
    }

    talltime_applyDepth--;

    // 字体 HGHT 变大后 glyph 可能超出 label bounds，允许溢出避免被裁剪
    label.clipsToBounds = NO;
    UIView *parent = label.superview;
    if (parent) parent.clipsToBounds = NO;

    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_log([NSString stringWithFormat:
        @"[TT][HGHT] label=%@ hght=%.0f scale=%.2f frame=%@ via=%@",
        NSStringFromClass([label class]), hght, talltime_currentScale(),
        NSStringFromCGRect(label.frame), where]);
}

// 由 view 的 layout 时机查找 label 并应用
static void talltime_applyFromView(UIView *timeView, BOOL isProminent, NSString *where) {
    if (!timeView) return;
    UIView *label = talltime_findTextLabel(timeView, isProminent);
    if (!label) return;
    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_applyHGHTToLabel(label, where);
}

%hook CSProminentTimeView

- (void)layoutSubviews {
    %orig;
    talltime_applyFromView((UIView *)self, YES, @"Prominent.layoutSubviews");
}

- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        talltime_applyFromView((UIView *)self, YES, @"Prominent.didMoveToWindow");
    }
}

%end

%hook SBFLockScreenDateView

- (void)layoutSubviews {
    %orig;
    talltime_applyFromView((UIView *)self, NO, @"DateView.layoutSubviews");
}

- (void)didMoveToWindow {
    %orig;
    if (((UIView *)self).window) {
        talltime_applyFromView((UIView *)self, NO, @"DateView.didMoveToWindow");
    }
}

%end

// iOS 17：系统锁屏动画会重新设置 attributedText/font，在这里强制覆盖 HGHT，
// 让休眠/点亮时高度恒定，不被系统"等比例缩小"。
%hook _UIAnimatingLabel

- (void)setAttributedText:(NSAttributedString *)text {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyHGHTToLabel((UIView *)self, @"AnimatingLabel.setAttributedText");
}

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyHGHTToLabel((UIView *)self, @"AnimatingLabel.setFont");
}

%end

%hook SBUILegibilityLabel

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyHGHTToLabel((UIView *)self, @"Legibility.setFont");
}

%end

%ctor {
    @autoreleasepool {
        [TallTimeConfig talltime_shared];
        talltime_registerFont();
        // 清掉 v0.0.1 残留的 transform，避免旧版本拉伸与新 HGHT 叠加
        talltime_log([NSString stringWithFormat:
            @"=== TallTime v%@ ctor pid=%d enabled=%d scale=%.2f hght=%.0f ===",
            kTallTimeVersion, getpid(),
            [[TallTimeConfig talltime_shared] talltime_isEnabled],
            talltime_currentScale(), talltime_targetHGHT()]);
    }
}
