#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <math.h>
#import <string.h>
#import "TallTimeConfig.h"

// SpringBoard 私有易读性标签：strength 控制"易读性阴影层"强度，设为 0 可关闭双层着色。
@interface NSObject (TallTimeLegibility)
- (void)setStrength:(double)strength;
- (double)strength;
@end
#import "TallTimePrivate.h"
#import "TallTimePaths.h"

// ============================================================================
// TallTime —— 锁屏时间纵向拉高（数字变高，宽度不变）
//
// v0.0.5 变更：
//   ①高度滑条上限 2.0 -> 5.0，17 档烘焙字体 HGHT 100~500（字形高度 1x~5x）。
//   ②新增「数字粗度」滑条 strokeWeight 1.0~5.0 -> 5 档 wght 600~1000。
//   ③字体矩阵 17 高度档 × 5 粗度档 = 85 个静态字体 TallTimeH<slot>W<wslot>.otf。
//   字形靠 HGHT 轴拉高（只变高不变宽），字号固定放大 1.35x 撑大 frame，
//   两者独立：宽度恒定不溢出，高度/粗度各自可调。
//
// v0.0.4：字号放大 1.35 + 撑大 frame，突破系统 119pt 裁剪，验证成功。
// v0.0.3：改离线烘焙（运行时给系统私有字体 .SF Adaptive Soft Numeric 加 HGHT
//         轴被 iOS 锁定无效），用 fontTools 预烘焙静态字体，滑条必生效。
// v0.0.2/v0.0.1：历史方案（可变轴 / transform），已弃用。
//
// 编辑态：沿 superview 链检测 usesEditingLayout / Editing / Switcher / Gallery，
//         命中则完全旁路，不影响系统长按编辑壁纸时的字体预览。
// 低耗电：无 NSTimer/CADisplayLink/轮询，只在 layout/setFont/setAttributedText
//         事件里同步应用；日志封顶 120 行覆盖写。
// ============================================================================

static NSString *const kTallTimeVersion = @"0.0.22";
static const char kTallTimeMarkedLabelKey = 2;
static const char kTallTimeRevealedKey = 9;   // kid0 已被我们显示出来（幂等标记）
static const char kTallTimeAnimKey = 10;      // _UIAnimatingLabel 已标记（真正显示层）
static const char kTallTimeLegKey = 11;       // v0.0.14：需要强制隐藏的 SBUILegibilityView
static const char kTallTimeOriginalSizeKey = 3;
static const char kTallTimeOriginalOriginYKey = 4;
static const char kTallTimeLockedCenterXKey = 12;   // v0.0.17：锁定水平中心（与文字宽度无关）
static const char kTallTimeOverlayKey = 13;         // v0.0.20：自绘实色文字层（叠在 _UIAnimatingLabel 上）
static const NSInteger kTallTimeSlotCount = 17;        // 高度档 0..16 (scale 1..5)
static const NSInteger kTallTimeWeightSlotCount = 5;   // 粗度档 0..4 (weight 1..5)
// 字号放大倍率：撑大 label frame 突破系统 119pt 裁剪。字形宽度由 HGHT 轴决定
// （HGHT 100~500 宽度基本不变），与字号放大叠加后 5 位数字宽约 332pt < 屏宽 393pt。
static const CGFloat kTallTimeFontScale = 1.35;

static NSInteger talltime_applyDepth = 0;
static BOOL talltime_fontDiagnosed = NO;
static BOOL talltime_structureDumped = NO;
static BOOL talltime_kidDumped = NO;
static BOOL talltime_animDumped = NO;
// v0.0.19 可见性诊断节流（每 60 次 apply 打一行，够定位又不刷屏）
static NSInteger talltime_visTick = 0;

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

// v0.0.16 前置声明：applyAnimatingLabel 在 attributedBySlot 定义之前调用它。
static NSAttributedString *talltime_attributedBySlot(NSAttributedString *attr, NSInteger slot,
                                                     NSInteger wslot, CGFloat targetSize,
                                                     CGFloat charWidth, BOOL *changed);
// v0.0.18 前置声明：颜色工具定义在 flattenLegibility 之前、但被更早的函数调用。
static UIColor *talltime_solidTextColor(UIView *legView);
static void talltime_applySolidColor(UILabel *l, UIColor *color);

static NSInteger talltime_logLines = 0;
static void talltime_log(NSString *msg) {
    if (talltime_logLines++ >= 200) return;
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

// 烘焙字体是通用字体（名字 TallTimeH<slot>W<wslot>，非 .SF 系统私有字体），
// 注册确保 descriptor/fontWithName 可用。
static void talltime_registerBakedFonts(void) {
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    NSInteger okCount = 0, total = 0;
    for (NSInteger slot = 0; slot < kTallTimeSlotCount; slot++) {
        for (NSInteger wslot = 0; wslot < kTallTimeWeightSlotCount; wslot++) {
            NSString *fn = [NSString stringWithFormat:@"TallTimeH%ldW%ld.otf", (long)slot, (long)wslot];
            NSString *path = [dir stringByAppendingPathComponent:fn];
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
            total++;
            NSURL *url = [NSURL fileURLWithPath:path];
            CFErrorRef err = NULL;
            BOOL ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
            if (ok) okCount++;
            if (err) CFRelease(err);
        }
    }
    talltime_log([NSString stringWithFormat:@"[TT][FONT] registered %ld/%ld baked fonts dir=%@",
                  (long)okCount, (long)total, dir]);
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

// stretchScale 1.0~5.0
static CGFloat talltime_currentScale(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"stretchScale"
                                                        defaultValue:@1.0];
    CGFloat scale = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (!isfinite(scale) || scale < 1.0) scale = 1.0;
    if (scale > 5.0) scale = 5.0;
    return scale;
}

// strokeWeight 1.0~5.0
static CGFloat talltime_currentWeight(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"strokeWeight"
                                                        defaultValue:@3.0];
    CGFloat w = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 3.0;
    if (!isfinite(w) || w < 1.0) w = 1.0;
    if (w > 5.0) w = 5.0;
    return w;
}

// charWidth 0.6~5.0：字形宽度倍率（CoreText 字形矩阵，仅横向，不碰高度）
// v0.0.12：上限 1.6 -> 5.0，让用户试极限宽度。
static CGFloat talltime_currentCharWidth(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"charWidth"
                                                        defaultValue:@1.0];
    CGFloat w = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (!isfinite(w) || w < 0.6) w = 0.6;
    if (w > 5.0) w = 5.0;
    return w;
}

// topOffset -120~120：时间整体垂直位置（label.origin.y 偏移，正值下移）
static CGFloat talltime_currentTopOffset(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"topOffset"
                                                        defaultValue:@0.0];
    CGFloat v = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 0.0;
    if (!isfinite(v) || v < -120.0) v = -120.0;
    if (v > 120.0) v = 120.0;
    return v;
}

// v0.0.18：纯色数字开关（默认开）。关掉则保留系统原生的"深色半透明"。
static BOOL talltime_solidEnabled(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"solidColor"
                                                        defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

// v0.0.18：纯色模式下用纯白（关闭 = 跟随壁纸取色）。
static BOOL talltime_forceWhite(void) {
    id value = [[TallTimeConfig talltime_shared] talltime_valueForKey:@"whiteColor"
                                                        defaultValue:@(NO)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : NO;
}

// stretchScale 1.0~5.0 -> slot 0~16
static NSInteger talltime_slotForScale(CGFloat scale) {
    NSInteger slot = (NSInteger)lround((scale - 1.0) / 4.0 * (double)(kTallTimeSlotCount - 1));
    if (slot < 0) slot = 0;
    if (slot >= kTallTimeSlotCount) slot = kTallTimeSlotCount - 1;
    return slot;
}

// strokeWeight 1.0~5.0 -> wslot 0~4
static NSInteger talltime_weightSlot(CGFloat weight) {
    NSInteger wslot = (NSInteger)lround(weight - 1.0);
    if (wslot < 0) wslot = 0;
    if (wslot >= kTallTimeWeightSlotCount) wslot = kTallTimeWeightSlotCount - 1;
    return wslot;
}

// 按高度档 + 粗度档加载烘焙字体；size 为字号（固定放大后的值）。
static UIFont *talltime_bakedFontForSlot(NSInteger slot, NSInteger wslot, CGFloat size) {
    if (slot < 0) slot = 0;
    if (slot >= kTallTimeSlotCount) slot = kTallTimeSlotCount - 1;
    if (wslot < 0) wslot = 0;
    if (wslot >= kTallTimeWeightSlotCount) wslot = kTallTimeWeightSlotCount - 1;
    NSString *name = [NSString stringWithFormat:@"TallTimeH%ldW%ld", (long)slot, (long)wslot];
    UIFont *f = [UIFont fontWithName:name size:size];
    if (f) return f;
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    NSString *path = [dir stringByAppendingPathComponent:[name stringByAppendingString:@".otf"]];
    NSURL *url = [NSURL fileURLWithPath:path];
    NSArray *descs = (__bridge_transfer NSArray *)CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
    if (descs.count) return [UIFont fontWithDescriptor:descs[0] size:size];
    return nil;
}

// v0.0.16：宽度彻底从字形矩阵撤出。TallTime(15).log 铁证：字形矩阵 scaleX 会改变
// CTFont 的 advance width（SBUILegibilityLabel bounds 240→1607），系统 layoutSubviews
// 按新宽度重新居中，frame.origin.x 从 38 跳到 -605 —— 这就是"宽度<1X 整体偏移"。
// 而且字形被横向拉伸后宽高比失衡，视觉上像"高度被调整"。
// 正解：宽度改由显示层 view.transform.scaleX 承担——transform 只作用在渲染层，
// 不改 bounds/advance width，绝不触发 relayout，origin 与高度都锁定不动。
// 本函数只负责高度(HGHT)+粗度(wght)烘焙，宽度参数保留仅为接口兼容/日志。
static UIFont *talltime_fontBySlot(UIFont *base, NSInteger slot, NSInteger wslot,
                                   CGFloat targetSize, CGFloat charWidth) {
    if (!base) return nil;
    UIFont *baked = talltime_bakedFontForSlot(slot, wslot, targetSize);
    if (!baked) return base;

    if (!talltime_fontDiagnosed) {
        talltime_fontDiagnosed = YES;
        talltime_log([NSString stringWithFormat:
            @"[TT][BAKE] sys=%@ baseSize=%.1f -> slot=%ld wslot=%ld font=%@ size=%.1f (target=%.1f) width=%.2f asc=%.1f (no matrix)",
            base.fontName ?: @"(nil)", base.pointSize, (long)slot, (long)wslot,
            baked.fontName ?: @"(nil)", baked.pointSize, targetSize, charWidth, baked.ascender]);
    }
    return baked;
}

// ============================================================================
// v0.0.11 关键突破 —— 屏幕真正显示锁屏时间的是 _UIAnimatingLabel（CSProminentTimeView），
// 不是我们一直在改的 SBUILegibilityLabel（SBFLockScreenDateView）。
// TallTime(10).log 铁证：宽度滑块 0.99->1.31->0.92 时 SBUILegibilityLabel 宽度
// 357->468->298 跟着变，但 _UIAnimatingLabel 始终 261/236 纹丝不动 —— 用户看到的
// 正是后者，所以前 10 版"无任何变化"。
//
// 为什么高度/粗度生效、宽度不生效：
//   高度(HGHT 轴)、粗度(wght 轴)烘焙进了字形本身，UIKit 按 fontName 重建字体也保留；
//   宽度用的是运行时 CoreText matrix，走 l.font = 属性时 UIKit 按 fontName 重建字体
//   把 matrix 丢了。SBUILegibilityLabel 走 KVC 设 ivar 才保住矩阵（但它不显示）。
//
// 正解：宽度必须通过 attributedText 的 NSFontAttributeName 设置（CoreText 矩阵保留），
// 同时把前景色 alpha 强制为 1、去阴影 —— 消除"半透明数字叠壁纸"造成的上下色差。
// ============================================================================
// ============================================================================
// v0.0.21 自绘层改挂到【窗口】这一级（本轮真正的解法）
// 日志 TallTime(2).log 里 [TT][PROM] 已经把两条链都洗白了：
//   CSProminentTimeView h=0 a=1.00 flt=nil comp=nil cnt=nil subs=1
//     _UIAnimatingLabel h=0 a=1.00 flt=nil comp=nil cnt=nil subs=0
// 模型层状态干净得无可挑剔，可截图里数字依然是"绿色被背景冲淡"的半透明。
// 对截图做像素采样证实：数字内部颜色 ≈ 背景色 + 一点绿，而且边缘发软 ——
// 说明把数字冲淡的那层【在时钟子树的上面】（iOS 17 锁屏会在时钟之上压一层
// 模糊/调暗的壁纸副本做可读性）。v0.0.20 把自绘层挂进了 CSProminentTimeView，
// 等于把自己也塞到了那层下面 —— 一样被冲淡，用户才说"还是分层"。
//
// 所以本版两件事：
//  ① 自绘层挂到 window 上（压在所有锁屏图层最上面），几何用
//     convertRect:toView:window 取"当前屏幕上真实的矩形"，bounds/比例 transform 精确复刻，
//     位置/宽度/高度/缩放与系统当前呈现完全一致，不引入新的偏移；
//  ② 系统两条链的文字统统改成透明 —— 屏幕上只剩我们这一层实色字，
//     没有第二份文字可叠，也就不会再有重影、冲淡、上下分界。
//     （自绘层没就绪时不动系统文字，宁可先让系统正常显示，绝不让时间消失。）
static __weak UILabel *talltime_liveOverlay = nil;
// v0.0.22：最近一次被 reveal 出来的"真实文字源"（SBUILegibilityLabel 的 kid0）。
// TallTime(3).log 的 [TT][OVL] rect y=-823.96 证明：把 _UIAnimatingLabel 当自绘层参照系
// 是错的 —— 那个实例的 convertRect 落在屏幕上方 824pt，自绘层挂过去自然看不见。
// 而屏幕上的数字一直是 kid0 这条链画出来的（它的 bounds 496 高、不裁剪，巨型字形能完整
// 显示）。所以自绘层必须以"屏幕内那条链"为锚点。
static __weak UILabel *talltime_visibleSrc = nil;

// 矩形是否真的在屏幕内（面积占比 > 35%），用来否决离屏实例。
static BOOL talltime_rectOnScreen(CGRect r, UIWindow *win) {
    if (!win) return NO;
    if (r.size.width < 20.0 || r.size.height < 20.0) return NO;
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y)) return NO;
    CGRect inter = CGRectIntersection(r, win.bounds);
    if (CGRectIsNull(inter) || CGRectIsEmpty(inter)) return NO;
    CGFloat area = r.size.width * r.size.height;
    CGFloat ia = inter.size.width * inter.size.height;
    if (area <= 0.0) return NO;
    return (ia / area) > 0.35;
}

static void talltime_removeOverlay(UILabel *anim) {
    UILabel *ov = anim ? objc_getAssociatedObject(anim, &kTallTimeOverlayKey) : nil;
    if (ov) {
        [ov removeFromSuperview];
        if (anim) objc_setAssociatedObject(anim, &kTallTimeOverlayKey, nil,
                                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (talltime_liveOverlay) talltime_liveOverlay = nil;
}

static UILabel *talltime_syncOverlay(UILabel *anim, UIFont *font, UIColor *color) {
    if (!anim || !font || !color) return nil;

    // v0.0.22 锚点选择：优先用"屏幕内真正可见"的那条链，其次才退回 anim。
    // 两条都离屏时直接放弃自绘（宁可回到系统实色，也不能把数字弄丢）。
    // 注意：宿主的 window 跟着锚点走 —— 日志证明 anim 这个实例本身就在离屏 window 里
    // （rect y=-823.96），把自绘层挂到它的 window 上一样看不见。
    UIView *anchor = nil;
    CGRect rect = CGRectZero;
    UIWindow *win = nil;
    UILabel *cand1 = talltime_visibleSrc;
    if (cand1 && cand1.window) {
        CGRect r = [cand1 convertRect:cand1.bounds toView:cand1.window];
        if (talltime_rectOnScreen(r, cand1.window)) {
            anchor = cand1; rect = r; win = cand1.window;
        }
    }
    if (!anchor && anim.window) {
        CGRect r = [anim convertRect:anim.bounds toView:anim.window];
        if (talltime_rectOnScreen(r, anim.window)) {
            anchor = anim; rect = r; win = anim.window;
        }
    }
    if (!anchor || !win) {
        UILabel *ov0 = objc_getAssociatedObject(anim, &kTallTimeOverlayKey);
        if (ov0) ov0.hidden = YES;
        if (talltime_liveOverlay == ov0) talltime_liveOverlay = nil;
        static BOOL offDumped = NO;
        if (!offDumped) {
            offDumped = YES;
            talltime_log([NSString stringWithFormat:
                @"[TT][OVL] no onscreen anchor (anim=%@ src=%@) -> overlay off",
                anim.window ? NSStringFromCGRect([anim convertRect:anim.bounds toView:anim.window]) : @"(nowin)",
                (cand1 && cand1.window) ? NSStringFromCGRect([cand1 convertRect:cand1.bounds toView:cand1.window]) : @"(nil)"]);
        }
        return nil;
    }

    NSString *text = nil;
    if ([anchor isKindOfClass:[UILabel class]]) {
        UILabel *al = (UILabel *)anchor;
        text = al.attributedText.length ? al.attributedText.string : al.text;
    }
    if (!text.length) text = anim.attributedText.length ? anim.attributedText.string : anim.text;
    if (!text.length) return nil;

    UILabel *ov = objc_getAssociatedObject(anim, &kTallTimeOverlayKey);
    if (!ov) {
        ov = [[UILabel alloc] initWithFrame:CGRectZero];
        ov.tag = 20251208;   // 唯一标记，便于清理视图重建后遗留的旧自绘层
        ov.backgroundColor = [UIColor clearColor];
        ov.userInteractionEnabled = NO;
        ov.opaque = NO;
        ov.clipsToBounds = NO;
        ov.numberOfLines = 1;
        ov.lineBreakMode = NSLineBreakByClipping;
        ov.alpha = 1.0;
        objc_setAssociatedObject(anim, &kTallTimeOverlayKey, ov, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_log([NSString stringWithFormat:@"[TT][OVL] created win=%@ animBounds=%@",
                      NSStringFromClass([win class]), NSStringFromCGRect(anim.bounds)]);
    }

    // v0.0.22 几何：convertRect 只用来取【中心点】（屏幕上那条链的中心，可靠）；
    // 尺寸/缩放一律自己算 —— 用文字自然尺寸 + anchor 的横向 transform.a。
    // v0.0.21 失败在把离屏的 _UIAnimatingLabel 当锚点，rect 算出 -823.96 → 自绘层飞到屏幕外。
    UIView *host = win;   // 挂 window：永远不被祖先裁剪，也压在锁屏那层模糊之上
    if (ov.superview != host) {
        [ov removeFromSuperview];
        [host addSubview:ov];
    }
    // 清掉同宿主上的历史自绘层（锁屏视图重建后旧实例会残留）
    for (UIView *sib in host.subviews) {
        if (sib != ov && sib.tag == 20251208) [sib removeFromSuperview];
    }

    // 文本属性：同一字体 + 实色。段落样式自己造（行高 = 字体行高），绝不复用系统的
    // 小字号行高 —— 那会把巨型字形裁成一条横带（本次截图里只剩"0"的两根竖笔）。
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;   // 锁屏时间恒为居中
    para.lineBreakMode = NSLineBreakByClipping;
    para.minimumLineHeight = font.lineHeight;
    para.maximumLineHeight = font.lineHeight;
    NSMutableDictionary *a = [NSMutableDictionary dictionary];
    a[NSFontAttributeName] = font;
    a[NSForegroundColorAttributeName] = color;
    a[NSParagraphStyleAttributeName] = para;
    NSAttributedString *want = [[NSAttributedString alloc] initWithString:text attributes:a];
    if (!ov.attributedText || ![ov.attributedText isEqualToAttributedString:want]) {
        ov.attributedText = want;
    }
    ov.font = font;
    ov.textColor = color;
    ov.textAlignment = NSTextAlignmentCenter;
    ov.alpha = 1.0;
    ov.layer.opacity = 1.0;
    ov.layer.filters = nil;
    ov.layer.compositingFilter = nil;
    ov.layer.backgroundFilters = nil;

    // 尺寸：文字自然尺寸（横向乘 anchor 的 scaleX）。字形纵向本来就有 434pt 高，
    // 行高给足，绝不裁。
    CGFloat sx = anchor.transform.a;
    if (!isfinite(sx) || sx < 0.2 || sx > 10.0) sx = 1.0;
    CGSize natural = [text sizeWithAttributes:@{NSFontAttributeName: font}];
    CGFloat bw = ceil(natural.width) + 8.0;
    CGFloat bh = MAX(ceil(font.lineHeight), ceil(font.ascender - font.descender)) + 8.0;
    if (bw < 40.0) bw = 40.0;

    ov.transform = CGAffineTransformIdentity;
    ov.bounds = CGRectMake(0, 0, bw, bh);
    ov.center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    ov.transform = CGAffineTransformMakeScale(sx, 1.0);

    ov.hidden = (anchor.hidden || anchor.alpha < 0.01 || win.hidden ||
                 talltime_isEditingPoster(anim));
    [host bringSubviewToFront:ov];
    if (!ov.hidden) {
        talltime_liveOverlay = ov;
    } else if (talltime_liveOverlay == ov) {
        talltime_liveOverlay = nil;
    }

    // 诊断：锚点种类变化时各打一行（第一次命中 kid0 与第一次退回 anim 各一条，
    // 一行就够判断"自绘层到底落在屏幕哪里"）。附窗口 bounds 便于确认是否被裁。
    static Class ovDumpedCls = Nil;
    if (ovDumpedCls != [anchor class]) {
        ovDumpedCls = [anchor class];
        talltime_log([NSString stringWithFormat:
            @"[TT][OVL] anchor=%@ rect=%@ bounds=%@ center=%@ sx=%.2f lineH=%.0f win=%@ text=%@ hidden=%d",
            NSStringFromClass([anchor class]), NSStringFromCGRect(rect),
            NSStringFromCGRect(ov.bounds), NSStringFromCGPoint(ov.center),
            sx, font.lineHeight, NSStringFromCGRect(win.bounds), text, ov.hidden]);
    }
    return ov;
}

// v0.0.21：系统那条链的文字改透明 —— 屏幕上只留自绘层一份，杜绝重影/冲淡。
static void talltime_applyClearText(UILabel *l) {
    if (!l) return;
    UIColor *clear = [UIColor colorWithWhite:0.0 alpha:0.0];
    if (l.attributedText.length) {
        NSMutableAttributedString *m = [l.attributedText mutableCopy];
        NSRange all = NSMakeRange(0, m.length);
        [m addAttribute:NSForegroundColorAttributeName value:clear range:all];
        [m removeAttribute:NSShadowAttributeName range:all];
        if (![m isEqualToAttributedString:l.attributedText]) l.attributedText = m;
    }
    l.textColor = clear;
}

// 一次性 dump CSProminentTimeView 完整子树（此前从未 dump 过这条真正显示链）。
static BOOL talltime_promDumped = NO;
static void talltime_dumpProminentTree(UIView *view, NSInteger depth) {
    if (!view || depth > 3) return;
    NSMutableString *pad = [NSMutableString string];
    for (NSInteger i = 0; i < depth; i++) [pad appendString:@"  "];
    CALayer *ly = view.layer;
    talltime_log([NSString stringWithFormat:
        @"[TT][PROM]%@%@ h=%d a=%.2f op=%.2f flt=%@ comp=%@ cnt=%@ subs=%lu",
        pad, NSStringFromClass([view class]), view.hidden, view.alpha, ly.opacity,
        ly.filters ? @"YES" : @"nil", ly.compositingFilter ?: @"nil",
        ly.contents ? @"YES" : @"nil", (unsigned long)view.subviews.count]);
    for (UIView *kid in view.subviews) talltime_dumpProminentTree(kid, depth + 1);
}

static void talltime_applyAnimatingLabel(UILabel *l, NSInteger slot, NSInteger wslot,
                                         CGFloat targetSize, CGFloat charWidth) {
    if (!l) return;

    // v0.0.16 颜色策略：完全不碰颜色。v0.0.13~15 把动态 labelColor resolve 成静态色、
    // 又清掉整条显示链的 legibility 滤镜，结果数字失去壁纸取色的绿色、整体发灰
    // （用户："颜色整体上变成灰色了，没有原来的色彩了"）。本版只替换字体，
    // attributedText 其余属性（动态前景色/阴影/取色）原样保留，交还系统原生机制。
    NSAttributedString *attr = l.attributedText;
    if (!attr.length && l.text.length) {
        // 系统 setText 清空了 attributedText：用当前原生 textColor + font 重建，
        // 保留动态色对象本身（不 resolve），只让字体走烘焙档位。
        NSMutableDictionary *a = [NSMutableDictionary dictionary];
        if (l.font) a[NSFontAttributeName] = l.font;
        if (l.textColor) a[NSForegroundColorAttributeName] = l.textColor;
        attr = [[NSAttributedString alloc] initWithString:l.text attributes:a];
    }
    BOOL changed = NO;
    NSAttributedString *newAttr = talltime_attributedBySlot(attr, slot, wslot, targetSize, charWidth, &changed);
    if (changed) {
        talltime_applyDepth++;
        l.attributedText = newAttr;   // 只换字体，动态色/阴影/取色属性全部保留
        talltime_applyDepth--;
    }

    // v0.0.21：先建/同步窗口级自绘层（几何取本 label 的屏幕矩形），
    // 自绘层就绪后再把系统这层文字改透明；自绘层没就绪时退回 v0.0.18 的实色，
    // 绝不让时间消失。
    UIColor *solid = talltime_solidTextColor(nil);
    UILabel *ov = nil;
    if (solid) {
        UIFont *ovFont = nil;
        if (l.attributedText.length) {
            id f = [l.attributedText attributesAtIndex:0 effectiveRange:NULL][NSFontAttributeName];
            if ([f isKindOfClass:[UIFont class]]) ovFont = f;
        }
        if (!ovFont) ovFont = l.font;
        ov = talltime_syncOverlay(l, ovFont, solid);
    } else {
        talltime_removeOverlay(l);
    }

    if (solid && ov && !ov.hidden) {
        talltime_applyDepth++;
        talltime_applyClearText(l);
        talltime_applyDepth--;
    } else if (solid) {
        talltime_applyDepth++;
        talltime_applySolidColor(l, solid);
        talltime_applyDepth--;
    }

    // 清掉这条链上可能残留的合成滤镜（顺手）。
    @try {
        l.layer.filters = nil;
        l.layer.backgroundFilters = nil;
        l.layer.compositingFilter = nil;
        l.layer.opacity = 1.0;
    } @catch (NSException *e) {}

    // v0.0.16 宽度 transform 统一在 applyToLabel 几何算完后设置（见函数末尾），
    // 这里不碰 transform —— 否则后续 frame/bounds 写回会被 UIKit 反推。
    if (!talltime_animDumped) {
        talltime_animDumped = YES;
        NSDictionary *attrs = l.attributedText.length
            ? [l.attributedText attributesAtIndex:0 effectiveRange:NULL] : nil;
        talltime_log([NSString stringWithFormat:
            @"[TT][ANIM] font=%@ fg=%@ textColor=%@ text=%@ bounds=%@ tx=%.2f",
            ((UIFont *)attrs[NSFontAttributeName]).fontName ?: @"nil",
            attrs[NSForegroundColorAttributeName] ?: @"nil", l.textColor ?: @"nil",
            (l.attributedText.length ? l.attributedText.string : l.text),
            NSStringFromCGRect(l.bounds), l.transform.a]);
    }
}

static NSAttributedString *talltime_attributedBySlot(NSAttributedString *attr, NSInteger slot,
                                                     NSInteger wslot, CGFloat targetSize,
                                                     CGFloat charWidth, BOOL *changed) {
    if (!attr || attr.length == 0) return attr;
    NSMutableAttributedString *m = [attr mutableCopy];
    __block BOOL did = NO;
    [m enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, m.length) options:0
               usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (![value isKindOfClass:[UIFont class]]) return;
        UIFont *font = (UIFont *)value;
        UIFont *newFont = talltime_fontBySlot(font, slot, wslot, targetSize, charWidth);
        if (newFont && ![newFont isEqual:font]) {
            [m addAttribute:NSFontAttributeName value:newFont range:range];
            did = YES;
        }
    }];
    if (changed) *changed = did;
    return did ? m : attr;
}

// v0.0.9 分界线根治：
// DUMP4 实证 SBUILegibilityLabel 内部有两层子视图：
//   kid0 = 隐藏的 UILabel (font=.SFSoftTime-Semibold, attrLen=5) —— 这是 legibility 层用的字体源
//   kid1 = SBUILegibilityView —— 真正绘制到屏幕的层，内部用"主文字层 + legibility 阴影层"双绘制
// 外层 label 的 font/attributedText 我们已经换成烘焙字体，但 kid0 这个隐藏源还是系统字体，
// 导致 SBUILegibilityView 用它画出的一层是原字体高度、另一层是烘焙字体高度，基线对齐后
// 出现上浅下深的水平分界线。
// 解法：递归把 label 整棵子视图树里所有持有 font/attributedText 的对象（含隐藏的 kid0）
// 全部换成同一套烘焙字体 + 宽度矩阵，让两层字体一致，分界线自然消失。
static void talltime_unifyChildFonts(UIView *view, NSInteger slot, NSInteger wslot,
                                     CGFloat targetSize, CGFloat charWidth, NSInteger depth) {
    if (!view || depth > 4) return;
    for (UIView *kid in view.subviews) {
        talltime_applyDepth++;
        @try {
            // 有 attributedText 的就替换其中的字体
            if ([kid respondsToSelector:@selector(attributedText)]) {
                NSAttributedString *ka = [kid valueForKey:@"attributedText"];
                if (ka.length) {
                    BOOL kch = NO;
                    NSAttributedString *knew = talltime_attributedBySlot(ka, slot, wslot, targetSize, charWidth, &kch);
                    if (kch) [kid setValue:knew forKey:@"attributedText"];
                }
            }
            // 有 font 的直接替换（含隐藏的 kid0 测量标签）
            if ([kid respondsToSelector:@selector(font)]) {
                UIFont *kf = [kid valueForKey:@"font"];
                if (kf) {
                    UIFont *knew = talltime_fontBySlot(kf, slot, wslot, targetSize, charWidth);
                    if (knew && ![knew isEqual:kf]) [kid setValue:knew forKey:@"font"];
                }
            }
        } @catch (NSException *e) {}
        talltime_applyDepth--;

        if (!talltime_kidDumped) {
            talltime_kidDumped = YES;
            NSString *kfont = @"-";
            if ([kid respondsToSelector:@selector(font)]) {
                @try { UIFont *f = [kid valueForKey:@"font"]; kfont = f.fontName ?: @"nilFont"; } @catch (NSException *e) {}
            }
            talltime_log([NSString stringWithFormat:@"[TT][KIDFIX] kid=%@ hidden=%d fontAfter=%@",
                          NSStringFromClass([kid class]), kid.hidden, kfont]);
        }
        // 递归一层，覆盖 SBUILegibilityView 可能持有的更深层 label
        talltime_unifyChildFonts(kid, slot, wslot, targetSize, charWidth, depth + 1);
    }
}

// 一次性结构诊断：dump 首次命中时 label 的分层/遮罩/属性分段，定位水平分界线根因。
// 只跑一次，日志里 [TT][DUMP*] 前缀。
static void talltime_dumpStructure(UIView *label) {
    if (talltime_structureDumped) return;
    talltime_structureDumped = YES;

    // 1) attributedText 各 run 的颜色/阴影/字体分段（用 KVC 兼容 SBUILegibilityLabel 等非 UILabel 类）
    NSAttributedString *attr = nil;
    if ([label isKindOfClass:[UILabel class]]) {
        attr = ((UILabel *)label).attributedText;
    } else if ([label respondsToSelector:@selector(attributedText)]) {
        @try { attr = [label valueForKey:@"attributedText"]; } @catch (NSException *e) {}
    }
    talltime_log([NSString stringWithFormat:@"[TT][DUMP1] class=%@ attrLen=%lu",
                  NSStringFromClass([label class]), (unsigned long)attr.length]);
    [attr enumerateAttributesInRange:NSMakeRange(0, attr.length) options:0
                          usingBlock:^(NSDictionary *attrs, NSRange range, BOOL *stop) {
        id fg = attrs[NSForegroundColorAttributeName];
        id sh = attrs[NSShadowAttributeName];
        UIFont *fn = attrs[NSFontAttributeName];
        talltime_log([NSString stringWithFormat:
            @"[TT][DUMP1] run{%lu,%lu} fg=%@ shadow=%@ font=%@",
            (unsigned long)range.location, (unsigned long)range.length,
            fg ?: @"nil", sh ?: @"nil", fn.fontName ?: @"nil"]);
    }];

    // 4) label 自身 subviews（SBUILegibilityLabel 内部常有前景/阴影两层 label）
    NSArray *kids = label.subviews;
    talltime_log([NSString stringWithFormat:@"[TT][DUMP4] subviews=%lu", (unsigned long)kids.count]);
    for (NSUInteger i = 0; i < kids.count && i < 10; i++) {
        UIView *kid = kids[i];
        NSString *kfont = @"-";
        if ([kid respondsToSelector:@selector(font)]) {
            @try { UIFont *f = [kid valueForKey:@"font"]; kfont = f.fontName ?: @"nilFont"; } @catch (NSException *e) {}
        }
        NSInteger kAttrLen = -1;
        if ([kid respondsToSelector:@selector(attributedText)]) {
            @try { NSAttributedString *ka = [kid valueForKey:@"attributedText"]; kAttrLen = (NSInteger)ka.length; } @catch (NSException *e) {}
        }
        talltime_log([NSString stringWithFormat:@"[TT][DUMP4] kid%lu=%@ frame=%@ font=%@ attrLen=%ld hidden=%d alpha=%.2f",
                      (unsigned long)i, NSStringFromClass([kid class]), NSStringFromCGRect(kid.frame),
                      kfont, (long)kAttrLen, kid.hidden, kid.alpha]);
    }

    // 2) layer.mask / sublayers / contents
    CALayer *layer = label.layer;
    talltime_log([NSString stringWithFormat:
        @"[TT][DUMP2] layer=%@ mask=%@ maskFrame=%@ contents=%@ masksToBounds=%d",
        NSStringFromClass([layer class]),
        layer.mask ? NSStringFromClass([layer.mask class]) : @"nil",
        layer.mask ? NSStringFromCGRect(layer.mask.frame) : @"nil",
        layer.contents ? @"YES" : @"nil", layer.masksToBounds]);
    NSArray *subs = layer.sublayers;
    talltime_log([NSString stringWithFormat:@"[TT][DUMP2] sublayers=%lu",
                  (unsigned long)subs.count]);
    for (NSUInteger i = 0; i < subs.count && i < 8; i++) {
        CALayer *sl = subs[i];
        talltime_log([NSString stringWithFormat:@"[TT][DUMP2] sub[%lu]=%@ frame=%@ contents=%@",
                      (unsigned long)i, NSStringFromClass([sl class]),
                      NSStringFromCGRect(sl.frame), sl.contents ? @"YES" : @"nil"]);
    }

    // 3) 父视图链（分界线可能来自上层 gradient view）
    UIView *cur = label.superview;
    NSInteger guard = 0;
    while (cur && guard++ < 5) {
        talltime_log([NSString stringWithFormat:@"[TT][DUMP3] super%ld=%@ frame=%@ subviews=%lu",
                      (long)guard, NSStringFromClass([cur class]),
                      NSStringFromCGRect(cur.frame), (unsigned long)cur.subviews.count]);
        cur = cur.superview;
    }
}

// ============================================================================
// v0.0.10 分界线根治（真正画字的层）：
// TallTime(9).log 铁证：
//   DUMP1 attrLen=0        → 外层 SBUILegibilityLabel 自己没有文字
//   DUMP4 kid0=UILabel hidden=1 attrLen=5 → 持有真实文字，但被系统隐藏
//   DUMP4 kid1=SBUILegibilityView hidden=0 font=- attrLen=-1 → 真正画字的自绘层
// 之前 v0.0.5~v0.0.9 全在改 font/attributedText，对自绘的 SBUILegibilityView
// 完全无效；v0.0.9 甚至改的是隐藏的 kid0，屏幕上看不见 → "无任何变化"。
//
// 截图现象：上半浅绿半透明、下半深绿实心、水平分界——这是 SBUILegibilityView
// 的"易读性"(legibility) 机制：按文字所在位置的壁纸明暗，把文字分两段着色 +
// 半透明叠加保证可读。字体拉高约 4 倍后数字跨过壁纸明暗交界，分界线暴露。
//
// 修法（多管齐下，只针对颜色，不碰已经生效的字体/高度/宽度/位置）：
//   ①SBUILegibilityLabel 的 strength=0 关闭易读性阴影层（双层着色的根源）。
//   ②遍历整棵子树，把所有 label 的前景色 alpha 强制为 1（消除半透明叠壁纸）。
//   ③清掉 NSShadowAttributeName（易读性阴影的文字级残留）。
//   ④一次性 dump SBUILegibilityView 的全部 ivar + 方法，若仍有问题下版精准修。
// 低耗电：只在命中 label 时同步执行，无定时器/轮询；dump 只跑一次。
// ============================================================================
static BOOL talltime_legibilityDumpDone = NO;

static void talltime_dumpLegibilityView(UIView *view) {
    if (talltime_legibilityDumpDone) return;
    talltime_legibilityDumpDone = YES;

    Class cls = object_getClass(view);
    talltime_log([NSString stringWithFormat:@"[TT][LEG] cls=%@ super=%@",
                  NSStringFromClass(cls),
                  class_getSuperclass(cls) ? NSStringFromClass(class_getSuperclass(cls)) : @"nil"]);

    // ivar 列表 + 值（UIColor/CGFloat/ BOOL 常见）
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    for (unsigned int i = 0; i < count && i < 40; i++) {
        const char *name = ivar_getName(ivars[i]);
        const char *type = ivar_getTypeEncoding(ivars[i]);
        NSString *valDesc = @"-";
        @try {
            if (type && type[0] == '@') {
                id v = object_getIvar(view, ivars[i]);
                if ([v isKindOfClass:[NSString class]]) {
                    valDesc = [NSString stringWithFormat:@"\"%@\"", [v length] > 30 ? [[v substringToIndex:30] stringByAppendingString:@"..."] : v];
                } else if ([v isKindOfClass:[UIColor class]]) {
                    CGFloat r=0,g=0,b=0,a=0;
                    [(UIColor *)v getRed:&r green:&g blue:&b alpha:&a];
                    valDesc = [NSString stringWithFormat:@"UIColor(%.2f,%.2f,%.2f,%.2f)", r,g,b,a];
                } else if (v) {
                    valDesc = NSStringFromClass([v class]);
                }
            } else if (type && (type[0] == 'd' || type[0] == 'f')) {
                // 基本数值 ivar：用 offset + memcpy 读取，避免 object_getIvar 误用。
                char *base = (char *)(__bridge void *)view;
                double d = 0.0;
                memcpy(&d, base + ivar_getOffset(ivars[i]), sizeof(double));
                valDesc = [NSString stringWithFormat:@"%.3f", d];
            }
        } @catch (NSException *e) { valDesc = @"EXC"; }
        talltime_log([NSString stringWithFormat:@"[TT][LEG] ivar %s : %s = %@", name, type ?: "?", valDesc]);
    }
    if (ivars) free(ivars);

    // 方法列表（找绘制/着色入口，供下版精准 hook）
    unsigned int mcount = 0;
    Method *methods = class_copyMethodList(cls, &mcount);
    NSMutableString *names = [NSMutableString string];
    for (unsigned int i = 0; i < mcount && i < 60; i++) {
        [names appendFormat:@"%s ", sel_getName(method_getName(methods[i]))];
    }
    if (methods) free(methods);
    talltime_log([NSString stringWithFormat:@"[TT][LEG] methods=%@", names]);
}

// ============================================================================
// v0.0.16：删除 v0.0.13~15 的静态色钉死（talltime_staticOpaqueColor）、
// 去阴影（talltime_opaqueAttributed）、清滤镜（talltime_clearFilters）三个函数。
// 那套方案把系统原生壁纸取色彻底破坏，导致数字失去绿色、整体发灰。
// 本版保留原生颜色对象，仅藏自绘层消除上下分界线。

// 釜底抽薪：把自绘的 SBUILegibilityView 藏掉，改为显示持有真实文字的 kid0
// （普通 UILabel，字体已被 v0.0.9 换成烘焙字体），用单层不透明文字绘制，
// 彻底绕开易读性双层着色体系——这是分界线唯一根治方式。
// ============================================================================
// v0.0.18 颜色根治
//
// 截图逐像素采样铁证（e4ba1510.jpg，1179x2556）：
//   数字"1"的同一根竖笔沿 y 采样：y=380 (119,118,100) 灰、y=860 (97,113,25) 深绿、
//   y=940 (143,102,22) 橙（招牌从数字里透出来）。
// → 数字是【深色 + 半透明】，颜色完全由背后的壁纸决定：压亮天空发灰、压树叶变绿、
//    压招牌变橙。所谓"分界线"就是壁纸明暗交界被半透明数字透出来的那条边。
//   这是 iOS 17.3 按壁纸明暗自动调深色的原生行为，字形一旦放大到几倍，
//   整片发灰就非常明显（用户历次"变灰"投诉的同一个根）。
//
// 修法：纯色模式（默认开）——把数字改成【不透明单色】，颜色可选：
//   ①跟随壁纸取色（默认）：从 SBUILegibilityView 的 legibilitySettings / drawingColor
//     读系统自己算出来的壁纸色（就是用户说的"壁纸绿"），读不到时用苔绿兜底；
//   ②纯白。
// 同时强制整条文字链 alpha=1、layer.opacity=1，杜绝背景再透过来。
// ============================================================================
static UIColor *talltime_opaqueColor(UIColor *color) {
    if (![color isKindOfClass:[UIColor class]]) return nil;
    UIColor *resolved = color;
    if ([color respondsToSelector:@selector(resolvedColorWithTraitCollection:)]) {
        @try {
            UIColor *r = [color resolvedColorWithTraitCollection:[UITraitCollection currentTraitCollection]];
            if (r) resolved = r;
        } @catch (NSException *e) {}
    }
    CGColorRef cg = resolved.CGColor;
    UIColor *plain = cg ? [UIColor colorWithCGColor:cg] : resolved;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([plain getRed:&r green:&g blue:&b alpha:&a]) {
        // 半透明色直接把 alpha 拉满（保留色相），这是消除"透背景"的关键一步。
        return [UIColor colorWithRed:r green:g blue:b alpha:1.0];
    }
    CGFloat w = 0;
    if ([plain getWhite:&w alpha:&a]) return [UIColor colorWithWhite:w alpha:1.0];
    return [plain colorWithAlphaComponent:1.0];
}

// 苔绿兜底：读不到系统取色时用它，至少是"壁纸绿"而不是灰。
// v0.0.19：原 (0.35,0.55,0.16) 压在花哨壁纸上偏暗、用户反馈"看不清楚"，整体提亮。
static UIColor *talltime_fallbackTint(void) {
    return [UIColor colorWithRed:0.36 green:0.78 blue:0.26 alpha:1.0];
}

// 一次性从 SBUILegibilityView 里挖系统算好的壁纸取色（drawingColor / settings 里的色）。
static UIColor *talltime_wallpaperTint(UIView *legView) {
    static UIColor *cached = nil;
    static BOOL probed = NO;
    // 还没碰到真正的 legView 时不要锁定结论（否则先跑的链会把 nil 缓存住）。
    if (probed || !legView) return cached;
    probed = YES;

    NSMutableArray *candidates = [NSMutableArray array];
    if (legView) {
        for (NSString *key in @[@"drawingColor", @"shadowColor"]) {
            @try {
                id v = [legView valueForKey:key];
                if ([v isKindOfClass:[UIColor class]]) [candidates addObject:v];
            } @catch (NSException *e) {}
        }
        id settings = nil;
        @try { settings = [legView valueForKey:@"legibilitySettings"]; } @catch (NSException *e) {}
        if (settings) {
            for (NSString *key in @[@"drawingColor", @"primaryColor", @"color",
                                    @"backgroundColor", @"secondaryColor"]) {
                @try {
                    id v = [settings valueForKey:key];
                    if ([v isKindOfClass:[UIColor class]]) [candidates addObject:v];
                } @catch (NSException *e) {}
            }
        }
    }

    UIColor *picked = nil;
    NSString *logLine = @"";
    for (UIColor *c in candidates) {
        UIColor *op = talltime_opaqueColor(c);
        if (!op) continue;
        CGFloat r = 0, g = 0, b = 0, a = 1;
        [op getRed:&r green:&g blue:&b alpha:&a];
        CGFloat mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
        CGFloat sat = mx > 0.001 ? (mx - mn) / mx : 0.0;
        logLine = [logLine stringByAppendingFormat:@" %@=(%.2f,%.2f,%.2f,s=%.2f)",
                   NSStringFromClass([c class]), r, g, b, sat];
        // 只要带明显色相的就采用（纯白/纯黑这种无彩色不是"壁纸取色"）。
        if (sat > 0.12 && mx > 0.15 && !picked) picked = op;
    }

    cached = picked;
    talltime_log([NSString stringWithFormat:@"[TT][TINT] picked=%@ cands:%@",
                  picked ? @"YES" : @"nil", logLine.length ? logLine : @" (none)"]);
    return cached;
}

// 当前应该用的文字色（nil = 保持系统原生）。
static UIColor *talltime_solidTextColor(UIView *legView) {
    if (!talltime_solidEnabled()) return nil;
    if (talltime_forceWhite()) return [UIColor colorWithWhite:1.0 alpha:1.0];
    UIColor *tint = talltime_wallpaperTint(legView);
    return tint ?: talltime_fallbackTint();
}

// 把 label / attributedText 的颜色统一改成不透明单色，并去掉阴影（阴影也会让字发灰）。
static void talltime_applySolidColor(UILabel *l, UIColor *color) {
    if (!l || !color) return;
    l.textColor = color;
    if (l.attributedText.length) {
        NSMutableAttributedString *m = [l.attributedText mutableCopy];
        NSRange all = NSMakeRange(0, m.length);
        [m addAttribute:NSForegroundColorAttributeName value:color range:all];
        [m removeAttribute:NSShadowAttributeName range:all];
        if (![m isEqualToAttributedString:l.attributedText]) l.attributedText = m;
    }
    l.alpha = 1.0;
    l.layer.opacity = 1.0;
}

static void talltime_flattenLegibility(UIView *label) {
    UIView *legView = nil;
    UILabel *textSource = nil;
    for (UIView *kid in label.subviews) {
        NSString *cls = NSStringFromClass([kid class]) ?: @"";
        if ([cls isEqualToString:@"SBUILegibilityView"]) legView = kid;
        // kid0：持有真实文字的隐藏 UILabel（attrLen>0）
        if ([kid isKindOfClass:[UILabel class]] && ((UILabel *)kid).attributedText.length) {
            textSource = (UILabel *)kid;
        }
    }

    // ① 关闭易读性阴影层
    if ([label respondsToSelector:@selector(setStrength:)]) {
        @try { ((void (*)(id, SEL, double))objc_msgSend)(label, @selector(setStrength:), 0.0); } @catch (NSException *e) {}
    }
    if (legView && [legView respondsToSelector:@selector(setStrength:)]) {
        @try { ((void (*)(id, SEL, double))objc_msgSend)(legView, @selector(setStrength:), 0.0); } @catch (NSException *e) {}
    }
    // v0.0.16 颜色策略：撤销 v0.0.13~15 的"静态色钉死 + 清滤镜"。
    // 那套做法把动态 labelColor resolve 成静态白、又清掉 legibility 壁纸取色滤镜，
    // 结果数字失去原来的绿色、整体发灰（用户："没有原来的色彩了"）。
    // 本版保留系统原生颜色对象（含壁纸取色能力），只负责藏自绘层消除上下分界线。

    // ④ 藏自绘层 + 显示文字源（只在同时找到两层时）
    // frame 同步移到 applyToLabel 撑高之后统一做（talltime_syncRevealFrame）。
    // 每帧强制 legView.hidden=YES 对抗系统 layout 重置；不再清任何滤镜。
    if (legView && textSource) {
        // 打标记，setHidden:/setAlpha:/updateImage/setImage: 会强制此层永不参与合成
        objc_setAssociatedObject(legView, &kTallTimeLegKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!legView.hidden) legView.hidden = YES;
        // v0.0.19：hidden 会被系统 layout/动画重置，再压 alpha + 子视图 + 清 image 三层保险。
        // 用户实测（v0.0.18 截图）：数字仍是半透明且上下分段 —— 说明可见的一直是这层
        // legibility 自绘层（按背景明暗分段染色），我们 reveal 的 kid0 被系统每帧设回 hidden。
        if (legView.alpha != 0.0) legView.alpha = 0.0;
        for (UIView *sub in legView.subviews) {
            if (!sub.hidden) sub.hidden = YES;
        }
        if ([legView respondsToSelector:@selector(setImage:)]) {
            @try { ((void (*)(id, SEL, id))objc_msgSend)(legView, @selector(setImage:), nil); } @catch (NSException *e) {}
        }
        if (textSource.hidden || !textSource.alpha) {
            textSource.hidden = NO;
            textSource.alpha = 1.0;
        }
        BOOL firstReveal = ![objc_getAssociatedObject(textSource, &kTallTimeRevealedKey) boolValue];
        if (firstReveal) {
            objc_setAssociatedObject(textSource, &kTallTimeRevealedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        textSource.clipsToBounds = NO;

        // v0.0.22：记下"屏幕内真正在画字的那条链"（kid0），作为自绘层唯一的锚点。
        // v0.0.21 拿 _UIAnimatingLabel 当锚点，那个实例的屏幕矩形是 y=-823.96（离屏），
        // 于是自绘层被挂到屏幕外 824pt —— 屏幕上只剩系统自己画的被裁字形（两条绿柱）。
        talltime_visibleSrc = textSource;

        // v0.0.18：纯色模式 —— 把显示层改成不透明单色（壁纸取色/纯白），
        // 并强制 alpha=1，彻底断掉"背景透过来 → 上下明暗不同 → 看着发灰/有分界"。
        // v0.0.21：窗口级自绘层已经画着实色字了（talltime_liveOverlay），这条链的文字
        // 必须同步改透明 —— 否则两条链宽度略有差别（345 vs 322），会在自绘层两侧
        // 露出绿色毛边，看着还是"有分层"。
        UIColor *solid = talltime_solidTextColor(legView);
        if (solid) {
            talltime_applyDepth++;
            if (talltime_liveOverlay) {
                talltime_applyClearText(textSource);
            } else {
                talltime_applySolidColor(textSource, solid);
                if ([label isKindOfClass:[UILabel class]]) talltime_applySolidColor((UILabel *)label, solid);
            }
            talltime_applyDepth--;
        }

        talltime_log([NSString stringWithFormat:
            @"[TT][REVEAL] legHidden=%d srcClass=%@ srcHidden=%d srcFrame=%@ srcColor=%@ attrLen=%lu solid=%@",
            legView.hidden, NSStringFromClass([textSource class]), textSource.hidden,
            NSStringFromCGRect(textSource.frame), textSource.textColor ?: @"nil",
            (unsigned long)textSource.attributedText.length, solid ?: @"native"]);

        // v0.0.19 可见性诊断：确认到底哪一层在真正绘制（每 60 次打一行）
        if (++talltime_visTick % 60 == 1) {
            UIView *animView = nil;
            for (UIView *sib in label.superview.subviews) {
                if ([NSStringFromClass([sib class]) isEqualToString:@"_UIAnimatingLabel"]) {
                    animView = sib;
                    break;
                }
            }
            id img = nil;
            @try { img = [legView valueForKey:@"image"]; } @catch (NSException *e) {}
            talltime_log([NSString stringWithFormat:
                @"[TT][VIS] kid0 h=%d a=%.2f tr=%.2f | leg h=%d a=%.2f img=%@ | lbl %@ h=%d a=%.2f contents=%@ | anim h=%d a=%.2f",
                textSource.hidden, textSource.alpha, textSource.transform.a,
                legView.hidden, legView.alpha, img ? @"YES" : @"nil",
                NSStringFromClass([label class]), label.hidden, label.alpha,
                label.layer.contents ? @"YES" : @"nil",
                animView ? (int)animView.hidden : -1, animView ? animView.alpha : -1.0]);
        }
    } else if (talltime_visibleSrc &&
               (talltime_visibleSrc == (UILabel *)label ||
                talltime_visibleSrc.superview == label)) {
        // 这条链上根本没有 legibility 分层（或已被系统换掉）：旧锚点作废，
        // 否则自绘层会一直对着一个已经从层级里消失的 label 算几何。
        talltime_visibleSrc = nil;
    }

    // ⑤ 一次性 dump 自绘层结构，便于下版若仍有残留时精准 hook
    if (legView) talltime_dumpLegibilityView(legView);
}

// v0.0.13 高度稳定：在 applyToLabel 撑高 frame 之后调用，把被 reveal 的 kid0
// 文字源 frame 统一同步到 label 的最终 bounds。之前同步发生在撑高之前，
// 拿到系统未撑高的 442pt vs 撑高后的 449pt，导致 srcFrame 高度在两者间跳动，
// 视觉上"调宽度/每次点亮高度都在变"。现在每轮都用最终高度，恒定。
static void talltime_syncRevealFrame(UIView *label, CGFloat charWidth) {
    for (UIView *kid in label.subviews) {
        if (![objc_getAssociatedObject(kid, &kTallTimeRevealedKey) boolValue]) continue;
        // v0.0.16：先复位 transform、用 bounds+center 定好几何（不受 transform 反推），
        // 最后再写 scaleX。kid0 是被 reveal 的隐藏文字源层 —— 日志 legHidden=1
        // srcHidden=0 证明它才是实际显示层，宽度必须作用在这里。只缩放 X，高度恒定。
        kid.transform = CGAffineTransformIdentity;
        CGSize s = label.bounds.size;
        kid.bounds = CGRectMake(0, 0, s.width, s.height);
        kid.center = CGPointMake(s.width / 2.0, s.height / 2.0);
        if (fabs(charWidth - 1.0) > 0.001) {
            kid.transform = CGAffineTransformMakeScale(charWidth, 1.0);
        }
    }
}

// 核心：把目标 label 的字体替换为当前高度/粗度档位的烘焙字体
// v0.0.22：flattenLegibility 里确定了"屏幕内可见链"（kid0）之后，自绘层必须立刻按新锚点
// 重算一次几何 —— 否则要等下一次 layoutSubviews 才收敛，点亮瞬间会先看到一帧错位。
// 只重新对齐几何/尺寸，不重建视图、不改字体配置。
static void talltime_refreshOverlay(UIView *label) {
    if (!label) return;
    UILabel *anim = nil;
    if ([NSStringFromClass([label class]) isEqualToString:@"_UIAnimatingLabel"] &&
        [label isKindOfClass:[UILabel class]]) {
        anim = (UILabel *)label;
    } else if (label.superview) {
        for (UIView *sib in label.superview.subviews) {
            if ([NSStringFromClass([sib class]) isEqualToString:@"_UIAnimatingLabel"] &&
                [sib isKindOfClass:[UILabel class]]) {
                anim = (UILabel *)sib;
                break;
            }
        }
    }
    if (!anim) return;
    UILabel *ov = objc_getAssociatedObject(anim, &kTallTimeOverlayKey);
    if (!ov) return;                       // 自绘层还没建过：交给 applyAnimatingLabel 建
    UIFont *f = ov.font;
    UIColor *c = ov.textColor;
    if (!f || !c) return;

    talltime_applyDepth++;
    UILabel *live = talltime_syncOverlay(anim, f, c);
    if (live && !live.hidden) {
        // 自绘层已经落地在屏幕上：立刻把系统这条链的文字改透明，
        // 免得两遍回调之间出现"系统字 + 自绘字"叠在一起的绿边重影。
        for (UIView *kid in label.subviews) {
            if ([objc_getAssociatedObject(kid, &kTallTimeRevealedKey) boolValue] &&
                [kid isKindOfClass:[UILabel class]]) {
                talltime_applyClearText((UILabel *)kid);
            }
        }
        if ([objc_getAssociatedObject(label, &kTallTimeRevealedKey) boolValue] &&
            [label isKindOfClass:[UILabel class]]) {
            talltime_applyClearText((UILabel *)label);
        }
    }
    talltime_applyDepth--;
}

static void talltime_applyToLabel(UIView *label, NSString *where) {
    if (!label || talltime_applyDepth > 0) return;
    if (![[TallTimeConfig talltime_shared] talltime_isEnabled]) return;
    if (talltime_isEditingPoster(label)) return;

    CGFloat scale = talltime_currentScale();
    CGFloat weight = talltime_currentWeight();
    NSInteger slot = talltime_slotForScale(scale);
    NSInteger wslot = talltime_weightSlot(weight);

    // 锁定原始系统字号，之后所有放大都基于它，避免 layout 反复触发越放越大。
    CGFloat systemSize = 0;
    NSNumber *savedSize = objc_getAssociatedObject(label, &kTallTimeOriginalSizeKey);
    if (savedSize) {
        systemSize = [savedSize doubleValue];
    } else {
        UIFont *probeFont = nil;
        if ([label isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)label;
            probeFont = l.font;
            if (!probeFont && l.attributedText.length) {
                NSDictionary *attrs = [l.attributedText attributesAtIndex:0 effectiveRange:NULL];
                id f = attrs[NSFontAttributeName];
                if ([f isKindOfClass:[UIFont class]]) probeFont = f;
            }
        } else if ([label respondsToSelector:@selector(font)]) {
            @try { probeFont = [label valueForKey:@"font"]; } @catch (NSException *e) {}
        }
        systemSize = probeFont.pointSize > 0 ? probeFont.pointSize : 100.0;
        objc_setAssociatedObject(label, &kTallTimeOriginalSizeKey, @(systemSize), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(label, &kTallTimeOriginalOriginYKey, @(label.frame.origin.y),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // v0.0.17：不再锁 origin.x（宽度变化时左边界必然动），改锁 center.x —— 系统按容器
        // 居中算出的中心，与文字宽度无关，宽度怎么变都不会偏。
        objc_setAssociatedObject(label, &kTallTimeLockedCenterXKey, @(label.center.x),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // 首次命中、字体尚未被替换时 dump 原始分层结构（定位水平分界线根因）
        talltime_dumpStructure(label);
    }
    CGFloat targetSize = systemSize * kTallTimeFontScale;

    // v0.0.8：宽度已从 view.transform 改为字形矩阵（见 talltime_fontBySlot）。
    // transform 必须保持 identity —— 否则 UIKit 会把 frame 当外接矩形反推 bounds，
    // 而且锁屏动画会用 presentation layer 覆盖 transform，视觉宽度根本不生效。
    if (!CGAffineTransformIsIdentity(label.transform)) {
        label.transform = CGAffineTransformIdentity;
    }

    CGFloat charWidth = talltime_currentCharWidth();

    talltime_applyDepth++;

    if ([label isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)label;
        NSAttributedString *attr = l.attributedText;
        if (attr.length) {
            BOOL changed = NO;
            NSAttributedString *newAttr = talltime_attributedBySlot(attr, slot, wslot, targetSize, charWidth, &changed);
            if (changed) {
                l.attributedText = newAttr;
            } else if (l.font) {
                UIFont *f = talltime_fontBySlot(l.font, slot, wslot, targetSize, charWidth);
                if (f && ![f isEqual:l.font]) l.font = f;
            }
        } else if (l.font) {
            UIFont *f = talltime_fontBySlot(l.font, slot, wslot, targetSize, charWidth);
            if (f && ![f isEqual:l.font]) l.font = f;
        }
    } else if ([label respondsToSelector:@selector(font)]) {
        @try {
            UIFont *base = [label valueForKey:@"font"];
            UIFont *f = talltime_fontBySlot(base, slot, wslot, targetSize, charWidth);
            if (f && ![f isEqual:base]) [label setValue:f forKey:@"font"];
        } @catch (NSException *e) {}
    }

    talltime_applyDepth--;

    // v0.0.11：屏幕真正显示的时间层是 _UIAnimatingLabel。宽度矩阵必须走
    // attributedText（UILabel 的 font 属性会按 fontName 重建字体、丢掉矩阵），
    // 同时强制不透明前景色消除半透明叠壁纸的上下色差。
    if ([NSStringFromClass([label class]) isEqualToString:@"_UIAnimatingLabel"] &&
        [label isKindOfClass:[UILabel class]]) {
        objc_setAssociatedObject(label, &kTallTimeAnimKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        talltime_applyAnimatingLabel((UILabel *)label, slot, wslot, targetSize, charWidth);
    }

    // v0.0.9：统一整棵子视图树的字体（含 SBUILegibilityLabel 内部隐藏的 kid0 测量标签
    // 和 SBUILegibilityView 内的绘制层），消除因两层字体不一致导致的水平分界线。
    talltime_unifyChildFonts(label, slot, wslot, targetSize, charWidth, 0);

    // v0.0.10：关闭真正画字层(SBUILegibilityView)的易读性双层着色 + 强制文字不透明。
    // 这是分界线（上浅下深）的真正根源，字体层面的修改对它无效。
    talltime_flattenLegibility(label);

    // v0.0.17 根因修复（TallTime(16).log 稳定态铁证）：
    //   width=0.60 → bounds={419.5,401} frame={251.7,401} tx=0.60 中心 262.4（右偏 92pt）
    //   width=2.68 → bounds={95.1,401}  frame={254.7,401} tx=2.68 中心 100.2（左偏 70pt）
    //   width=5.00 → bounds={50.9,401}  frame={254.7,401} tx=5.00 中心 78.1（左偏 92pt）
    // 视觉宽度恒等于自然宽度 251~254 —— 滑块只推偏了中心，宽度根本没变。
    // 机制：transform 生效后系统再调 setFrame:(自然宽度)，UIKit 把 frame 当"外接矩形"
    // 反推 bounds = frame/scale，bounds 被放大 1/scale；文字按放大后的宽度重排版、再被
    // transform 缩回去，视觉宽度正好又回到自然值，同时 bounds 变大把中心推偏；
    // 高宽度时 bounds 被压到 50pt，文字挤窄换行 → 视觉高度抖动。
    // 修法：①本函数所有几何写入都在 transform=identity 下做；②拦截 UILabel setFrame:
    // 让系统写入同样在 identity 下落地；③水平中心锁死首次记录的 center.x。
    CGAffineTransform restore = label.transform;
    label.transform = CGAffineTransformIdentity;

    UIFont *measureFont = talltime_bakedFontForSlot(slot, wslot, targetSize);
    if (measureFont) {
        CGFloat neededH = ceil(measureFont.lineHeight) + 6.0;
        CGRect f = label.frame;
        if (f.size.height < neededH) {
            f.size.height = neededH;
            label.frame = f;
        }
    }
    talltime_syncRevealFrame(label, charWidth);
    label.clipsToBounds = NO;
    UIView *parent = label.superview;
    if (parent) parent.clipsToBounds = NO;

    // 位置：y 以首次记录的系统原始 y 为基准 + topOffset（identity 下写 frame，不会被反推）。
    CGFloat topOffset = talltime_currentTopOffset();
    NSNumber *savedY = objc_getAssociatedObject(label, &kTallTimeOriginalOriginYKey);
    CGFloat baseY = savedY ? [savedY doubleValue] : label.frame.origin.y;
    CGRect nf = label.frame;
    nf.origin.y = baseY + topOffset;
    label.frame = nf;

    // 水平中心锁定：transform 以 center 为锚点缩放，中心不动 → 宽度任意变化都不偏移。
    NSNumber *lockedCX = objc_getAssociatedObject(label, &kTallTimeLockedCenterXKey);
    if (!lockedCX) {
        lockedCX = @(label.center.x);
        objc_setAssociatedObject(label, &kTallTimeLockedCenterXKey, lockedCX,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGPoint ctr = label.center;
    if (fabs(ctr.x - [lockedCX doubleValue]) > 0.01) {
        ctr.x = [lockedCX doubleValue];
        label.center = ctr;
    }

    // 宽度：几何全部落定后最后一步才写 scaleX。只对真正显示层 _UIAnimatingLabel 设；
    // SBUILegibilityLabel 这条链的显示层是 kid0，由 syncRevealFrame 设 —— 分层各一次，
    // 避免外层+内层同时缩放变成 scaleX²（5X → 25X）。
    if ([NSStringFromClass([label class]) isEqualToString:@"_UIAnimatingLabel"]) {
        label.transform = fabs(charWidth - 1.0) > 0.001
            ? CGAffineTransformMakeScale(charWidth, 1.0) : CGAffineTransformIdentity;
    } else {
        label.transform = restore;
    }

    // v0.0.22：几何全部落定后，让自绘层按"屏幕内锚点"(kid0) 重算一次。
    // 这一步是必须的 —— flattenLegibility 刚刚才确定锚点，若等下次 layout 回调，
    // 点亮瞬间会先闪一帧自绘层关闭（屏幕上是系统被裁字形）。
    talltime_refreshOverlay(label);

    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_log([NSString stringWithFormat:
        @"[TT][SLOT] label=%@ slot=%ld wslot=%ld scale=%.2f weight=%.2f width=%.2f top=%.0f tx=%.2f bounds=%@ frame=%@ via=%@",
        NSStringFromClass([label class]), (long)slot, (long)wslot, scale, weight, charWidth, topOffset,
        label.transform.a, NSStringFromCGRect(label.bounds), NSStringFromCGRect(label.frame), where]);
}

static void talltime_applyFromView(UIView *timeView, BOOL isProminent, NSString *where) {
    if (!timeView) return;
    // v0.0.20：第一次拿到真正显示链 CSProminentTimeView 时，把它完整子树打一次，
    // 便于下一版确认透视合成到底挂在哪一层（此前从未 dump 过这条链）。
    if (isProminent && !talltime_promDumped) {
        talltime_promDumped = YES;
        talltime_dumpProminentTree(timeView, 0);
    }
    UIView *label = talltime_findTextLabel(timeView, isProminent);
    if (!label) return;
    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    talltime_applyToLabel(label, where);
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

// iOS 17：系统锁屏动画会重新设置 attributedText/font，在这里强制覆盖，
// 让休眠/点亮时高度恒定。
%hook _UIAnimatingLabel

- (void)setAttributedText:(NSAttributedString *)text {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"AnimatingLabel.setAttributedText");
}

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"AnimatingLabel.setFont");
}

// v0.0.11：系统动画用 setText: 刷新时间（会清空 attributedText），拦截后立即重设。
- (void)setText:(NSString *)text {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    if (talltime_applyDepth > 0) return;
    talltime_applyToLabel((UIView *)self, @"AnimatingLabel.setText");
}

// v0.0.21：自绘层挂在 window 上，必须以本 label 的生命周期为界。它一旦离开窗口
// （解锁回主屏、锁屏重建、进入编辑壁纸），立刻摘掉自绘层，否则数字会残留在主屏。
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (!newWindow && [objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) {
        talltime_removeOverlay((UILabel *)self);
        talltime_log(@"[TT][OVL] removed (leave window)");
    }
}

- (void)didMoveToSuperview {
    %orig;
    if (!((UIView *)self).superview &&
        [objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) {
        talltime_removeOverlay((UILabel *)self);
    }
}

%end

%hook SBUILegibilityLabel

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"Legibility.setFont");
}

%end

// v0.0.14 变灰根治：系统会在 layout/动画任意时机把自绘 legibility 层设回
// hidden=NO，它带着按壁纸明暗着色的 colorFilter，叠在浅色帽子上就把字染灰。
// 对我们标记过的实例强制 setHidden:YES，让它彻底不参与合成。
// v0.0.19 加厚：hidden 之外再压 alpha=0、setImage:nil、updateImage 直接空转，
// 让这层连快照都生成不出来（用户实测它一直在画半透明分段字）。
%hook SBUILegibilityView

- (void)setHidden:(BOOL)hidden {
    if ([objc_getAssociatedObject(self, &kTallTimeLegKey) boolValue]) {
        %orig(YES);
        return;
    }
    %orig(hidden);
}

- (void)setAlpha:(CGFloat)alpha {
    if ([objc_getAssociatedObject(self, &kTallTimeLegKey) boolValue]) {
        %orig(0.0);
        return;
    }
    %orig(alpha);
}

- (void)setImage:(UIImage *)image {
    if ([objc_getAssociatedObject(self, &kTallTimeLegKey) boolValue]) {
        %orig(nil);
        return;
    }
    %orig(image);
}

- (void)updateImage {
    if ([objc_getAssociatedObject(self, &kTallTimeLegKey) boolValue]) return;
    %orig;
}

%end

// v0.0.17 几何防反推（本轮两个问题的真正根因）：
// transform 一生效，系统（以及 UIKit 自己）再拿"自然宽度"调 setFrame: 时，会把 frame
// 当外接矩形反推 bounds = frame / scale —— 0.6X 时 bounds 被撑到 419（文字按 419 重排后
// 再缩 0.6，视觉宽度又回到自然值 → 滑块看似失效，中心被推偏 92pt）；5X 时 bounds 被压到
// 50pt（文字挤窄换行 → 视觉高度抖动）。
// 这里把写入临时放回 identity 落地（bounds = 自然尺寸），写完再按当前宽度恢复 scaleX。
// scaleX 以 center 为锚点，中心不变 → 位置与高度都不受影响。
%hook UILabel

// v0.0.19：系统每帧 layout 都会把我们 reveal 出来的 kid0（真实文字源 UILabel）
// 设回 hidden=YES，导致真正可见的一直是 legibility 自绘层（半透明、按背景分段
// 染色）—— 这就是"设了纯色却不生效、还是分段"的原因。这里对带标记的 kid0
// 强制 hidden=NO / alpha=1，把它钉成唯一可见的文字层。
- (void)setHidden:(BOOL)hidden {
    if ([objc_getAssociatedObject(self, &kTallTimeRevealedKey) boolValue]) {
        %orig(NO);
        return;
    }
    %orig(hidden);
}

- (void)setAlpha:(CGFloat)alpha {
    if ([objc_getAssociatedObject(self, &kTallTimeRevealedKey) boolValue]) {
        %orig(1.0);
        return;
    }
    %orig(alpha);
}

- (void)setFrame:(CGRect)frame {
    BOOL kid = [objc_getAssociatedObject(self, &kTallTimeRevealedKey) boolValue];
    BOOL anim = kid ? NO : [objc_getAssociatedObject(self, &kTallTimeAnimKey) boolValue];
    if (!kid && !anim) {
        %orig;
        return;
    }
    CGFloat w = talltime_currentCharWidth();
    if (fabs(w - 1.0) <= 0.001 || CGAffineTransformIsIdentity(self.transform)) {
        %orig;
        return;
    }
    self.transform = CGAffineTransformIdentity;
    %orig;
    self.transform = CGAffineTransformMakeScale(w, 1.0);
}

%end

%ctor {
    @autoreleasepool {
        [TallTimeConfig talltime_shared];
        talltime_registerBakedFonts();
        talltime_log([NSString stringWithFormat:
            @"=== TallTime v%@ ctor pid=%d enabled=%d scale=%.2f slot=%ld weight=%.2f wslot=%ld width=%.2f top=%.0f ===",
            kTallTimeVersion, getpid(),
            [[TallTimeConfig talltime_shared] talltime_isEnabled],
            talltime_currentScale(), (long)talltime_slotForScale(talltime_currentScale()),
            talltime_currentWeight(), (long)talltime_weightSlot(talltime_currentWeight()),
            talltime_currentCharWidth(), talltime_currentTopOffset()]);
    }
}
