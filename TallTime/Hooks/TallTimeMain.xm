#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>
#import "TallTimeConfig.h"

#import "TallTimePrivate.h"
#import "TallTimePaths.h"

// ============================================================================
// TallTime —— 锁屏时间纵向拉高（数字变高，宽度不变）
//
// v0.0.23（当前）：功能基线回退到 v0.0.17（=deb 5.3.6），并把所有与颜色有关的代码
//   整段删除。明确边界：插件只改「系统原时间」本身的字体/尺寸/位置，绝不隐藏系统
//   文字、绝不叠加自绘层、绝不写前景色/透明度/易读性强度/滤镜/显示层。
//   随删除的功能：flattenLegibility（strength=0 + 藏 SBUILegibilityView + reveal kid0）、
//   syncRevealFrame（kid0 几何）、SBUILegibilityView 的 setHidden:/setImage:/updateImage
//   拦截、窗口级自绘实色层、壁纸取色/纯白开关、以及全部颜色诊断。
//   宽度改由「包住绘制层的 label 自身 transform.scaleX」承担（同样只是渲染缩放）。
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
//         事件里同步应用；日志封顶 200 行覆盖写。
// ============================================================================

__attribute__((used)) static NSString *const kTallTimeVersion = @"1.0.0";
static const char kTallTimeMarkedLabelKey = 2;
static const char kTallTimeScaledKey = 13;    // v0.0.23: this label gets our scaleX (width slider)
static const char kTallTimeOriginalSizeKey = 3;
static const char kTallTimeOriginalOriginYKey = 4;
static const char kTallTimeLockedCenterXKey = 12;   // v0.0.17：锁定水平中心（与文字宽度无关）
static const char kTallTimeVibBaseKey = 14;         // v0.0.27：磨砂合成层的原生 frame（扩展基准）
static const NSInteger kTallTimeSlotCount = 17;        // 高度档 0..16 (scale 1..5)
static const NSInteger kTallTimeWeightSlotCount = 5;   // 粗度档 0..4 (weight 1..5)
// 字号放大倍率：撑大 label frame 突破系统 119pt 裁剪。字形宽度由 HGHT 轴决定
// （HGHT 100~500 宽度基本不变），与字号放大叠加后 5 位数字宽约 332pt < 屏宽 393pt。
static const CGFloat kTallTimeFontScale = 1.35;

static NSInteger talltime_applyDepth = 0;
static __weak UILabel *talltime_vibOwner = nil;   // v0.0.27：这条时间链对应的 label（weak）
static BOOL talltime_vibBusy = NO;                // v0.0.28：扩磨砂层时的防重入闸
static double talltime_vibFuseWin = 0;            // v0.0.29：限流时间窗起点（CACurrentMediaTime）
static NSInteger talltime_vibFuseCnt = 0;         // v0.0.29：当前时间窗内写入次数

// v0.0.16 前置声明：applyAnimatingLabel 在 attributedBySlot 定义之前调用它。
static NSAttributedString *talltime_attributedBySlot(NSAttributedString *attr, NSInteger slot,
                                                     NSInteger wslot, CGFloat targetSize,
                                                     CGFloat charWidth, BOOL *changed);

// 烘焙字体是通用字体（名字 TallTimeH<slot>W<wslot>，非 .SF 系统私有字体），
// 注册确保 descriptor/fontWithName 可用。
static void talltime_registerBakedFonts(void) {
    NSString *dir = talltime_resourcePath(@"/Library/Application Support/TallTime");
    for (NSInteger slot = 0; slot < kTallTimeSlotCount; slot++) {
        for (NSInteger wslot = 0; wslot < kTallTimeWeightSlotCount; wslot++) {
            NSString *fn = [NSString stringWithFormat:@"TallTimeH%ldW%ld.otf", (long)slot, (long)wslot];
            NSString *path = [dir stringByAppendingPathComponent:fn];
            if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
            NSURL *url = [NSURL fileURLWithPath:path];
            CFErrorRef err = NULL;
            (void)CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
            if (err) CFRelease(err);
        }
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
// 宽度只用 CoreText 矩阵/transform 表达，不碰任何前景色属性。
// ============================================================================
static void talltime_applyAnimatingLabel(UILabel *l, NSInteger slot, NSInteger wslot,
                                         CGFloat targetSize, CGFloat charWidth) {
    if (!l) return;

    // v0.0.16 颜色策略：完全不碰颜色。v0.0.13~15 把动态 labelColor resolve 成静态色、
    // 又清掉整条显示链的 legibility 滤镜，结果数字失去壁纸取色的绿色、整体发灰
    // （用户："颜色整体上变成灰色了，没有原来的色彩了"）。本版只替换字体，
    // attributedText 其余属性（动态前景色/阴影/取色）原样保留，交还系统原生机制。
    // v0.0.23：这条策略保持到最后 —— 模块里已不存在任何写颜色的代码。
    NSAttributedString *attr = l.attributedText;
    if (!attr.length && l.text.length) {
        // 系统 setText 清空了 attributedText：用当前原生 textColor + font 重建。
        // 注意这不是"设颜色"—— 只是把 label 自己此刻的颜色对象原样搬进新字符串，
        // 不 resolve、不替换、不改透明度；去掉它反而会让文字掉回 UILabel 默认色。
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

    // v0.0.16 宽度 transform 统一在 applyToLabel 几何算完后设置（见函数末尾），
    // 这里不碰 transform —— 否则后续 frame/bounds 写回会被 UIKit 反推。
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

        // 递归一层，覆盖 SBUILegibilityView 可能持有的更深层 label
        talltime_unifyChildFonts(kid, slot, wslot, targetSize, charWidth, depth + 1);
    }
}

// ============================================================================
// v0.0.23 颜色策略（最终定案，用户要求）：
//   完全不碰颜色、不藏任何层、不换显示层 —— 系统原本怎么画这块时间，就怎么画。
//   易读性(shadow/取色/半透明混合)由系统自己决定；插件只做四件事：
//   换字体（高度/粗度/宽度烘焙档）→ 撑高 frame → y 偏移 → scaleX 缩放宽度。
//   历史上 v0.0.10~v0.0.21 试图"修复"上下分段/发灰，手段（strength=0 / 藏
//   SBUILegibilityView / reveal kid0 / 自绘实色层）本质上都是改颜色或换绘制层，
//   已全部删除。若系统原生就有分段，那是壁纸与系统取舍，插件不再干预。
// ============================================================================

static UIView *talltime_vibrancyHost(UIView *label) {
    UIView *v = label.superview;
    NSInteger guard = 0;
    while (v && guard++ < 8) {
        if ([NSStringFromClass([v class]) isEqualToString:@"BSUIVibrancyEffectView"]) return v;
        v = v.superview;
    }
    return nil;
}

static void talltime_expandVibrancy(UIView *label) {
    if (!label) return;
    if (talltime_vibBusy) return;          // 防重入：改 frame 会再次触发本层 layoutSubviews
    // 保险丝（v0.0.29 改法）：系统每次布局都会把这一层重置回原生高度，我们必须跟着补回来，
    // 所以"写入次数"正常就会一直涨 —— v0.0.28 用绝对上限 400 会在几十次亮屏后被永久熔断，
    // 之后分界线又悄悄回来。真正的病态情形是"每秒成百上千次"，因此改成时间窗限流：
    // 同一秒内超过 120 次就本秒停手，下一秒自动恢复；正常使用永远碰不到，真死循环也拦得住。
    // v0.0.30：兜底点从"磨砂层自己的 layoutSubviews"上移到 CSProminentDisplayView 之后，
    // 转场期间可能每帧都要补一次，所以上限从 30 提到 120（60fps 下仍有一倍余量）。
    UIView *v = talltime_vibrancyHost(label);
    UIView *host = v.superview;
    if (!v || !host) return;

    // 系统原生 frame 只在第一次见到时记录一次；之后无论系统怎么重置都以此为基准，
    // 保证"原生状态 = 完全不动"。
    NSValue *saved = objc_getAssociatedObject(v, &kTallTimeVibBaseKey);
    CGRect base;
    if (!saved) {
        base = v.frame;
        if (base.size.height < 1.0) return;   // 还没布局好，等下一次
        objc_setAssociatedObject(v, &kTallTimeVibBaseKey, [NSValue valueWithCGRect:base],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        base = [saved CGRectValue];
    }

    // 记下"这一层属于哪个 label"，供 layoutSubviews 兜底重刷时用（weak，不会吊住对象）
    if (label.window) talltime_vibOwner = (UILabel *)label;

    CGRect lr = [label convertRect:label.bounds toView:host];
    if (CGRectIsNull(lr) || CGRectIsEmpty(lr)) return;
    if (!isfinite(lr.origin.y) || !isfinite(lr.size.height)) return;

    // 只往下扩：顶部锁定 base.origin.y。多留 4pt 余量，并给一个上限防止任何意外放大。
    CGFloat need = CGRectGetMaxY(lr) - base.origin.y + 4.0;
    if (!isfinite(need)) return;
    need = MAX(base.size.height, MIN(need, 1400.0));

    CGRect target = CGRectMake(base.origin.x, base.origin.y, base.size.width, need);
    if (CGRectEqualToRect(v.frame, target)) return;

    // 真正要写之前才计配额：无效调用不消耗，正常使用一秒最多也就一两次。
    double vibNow = CACurrentMediaTime();
    if (vibNow - talltime_vibFuseWin > 1.0) {
        talltime_vibFuseWin = vibNow;
        talltime_vibFuseCnt = 0;
    }
    if (talltime_vibFuseCnt >= 120) return;
    talltime_vibFuseCnt++;

    talltime_vibBusy = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [CATransaction setAnimationDuration:0];
    @try {
        v.frame = target;
    } @finally {
        [CATransaction commit];
        talltime_vibBusy = NO;
    }
}

// 系统在 layoutSubviews 里会把这一层的 frame 设回原生尺寸，必须在其后补回来。
// 手动 hook（类名可能不存在，所以先判空，绝不用 %hook 硬绑私有类）。
// 归属判断不依赖单一全局变量：先看 quick path，不匹配就在自己的子树里找被标记的 label，
// 这样"时间数字"和"日期 label"两条链各自的磨砂层都不会互相盖掉对方的兜底。
static IMP talltime_origVibLayout = NULL;

static UILabel *talltime_findAnimatingLabel(UIView *v, NSInteger depth) {
    if (!v || depth > 6) return nil;
    if ([v isKindOfClass:[UILabel class]] &&
        [NSStringFromClass([v class]) isEqualToString:@"_UIAnimatingLabel"]) return (UILabel *)v;
    for (UIView *sv in v.subviews) {
        UILabel *r = talltime_findAnimatingLabel(sv, depth + 1);
        if (r) return r;
    }
    return nil;
}

// v0.0.30：只认"已经在窗口里"的那个 _UIAnimatingLabel。
// 离屏测量实例（海报编辑、预排版）也带这个类名，拿它算出来的矩形会把磨砂层扩错。
static UILabel *talltime_findOnscreenAnimatingLabel(UIView *v, NSInteger depth) {
    if (!v || depth > 8) return nil;
    if ([NSStringFromClass([v class]) isEqualToString:@"_UIAnimatingLabel"] &&
        v.window != nil) return (UILabel *)v;
    for (UIView *sv in v.subviews) {
        UILabel *r = talltime_findOnscreenAnimatingLabel(sv, depth + 1);
        if (r) return r;
    }
    return nil;
}

// v0.0.30：把兜底点抬到时间区域的根视图（CSProminentDisplayView）之后。
// 前两版只挂 BSUIVibrancyEffectView 自己的 layoutSubviews —— 系统在某些路径下
// 直接给它设 frame / 改 layer，并不触发它自己的 layoutSubviews，那一次扩展就丢了，
// 表现正是"解锁后线回来，再锁一次又没了"（时序竞争）。
// 时间区域每次真正布局结束都必然走到这里，在这里收敛一次就不可能漏。
static IMP talltime_origDisplayLayout = NULL;

static void talltime_displayLayoutSubviews(UIView *self, SEL _cmd) {
    if (talltime_origDisplayLayout) ((void (*)(id, SEL))talltime_origDisplayLayout)(self, _cmd);
    UILabel *l = talltime_findOnscreenAnimatingLabel(self, 0);
    if (l) {
        talltime_expandVibrancy(l);
    }
}

static void talltime_vibLayoutSubviews(UIView *self, SEL _cmd) {
    if (talltime_origVibLayout) ((void (*)(id, SEL))talltime_origVibLayout)(self, _cmd);
    // 只认"真正显示时间的那条链"。三条链（时间数字 / 日期 label / 内部测量 label）
    // 都挂在这同一层磨砂视图下，若轮流按各自的矩形去扩，高度会每帧在几个值之间跳。
    UILabel *l = talltime_findAnimatingLabel(self, 0);
    if (!l) {
        UILabel *owner = talltime_vibOwner;
        if (owner && talltime_vibrancyHost(owner) == self) l = owner;
    }
    if (l) {
        talltime_expandVibrancy(l);
    }
}

// 核心：把目标 label 的字体替换为当前高度/粗度档位的烘焙字体
static void talltime_applyToLabel(UIView *label, NSString *where) {
    if (!label || talltime_applyDepth > 0) return;
    if (![[TallTimeConfig talltime_shared] talltime_isEnabled]) return;
    if (talltime_isEditingPoster(label)) return;

    // v0.0.24：整段几何写入放进"零动画"事务。
    // 解锁/锁屏转场时系统会重新布局这块时间，而我们内部是
    //   摘 transform → 写 frame/bounds → 装回 scaleX（setFrame: 拦截器同理）
    // 三段连续赋值。若被 CoreAnimation 的隐式动画（默认 0.25s）捕捉并插值，
    // 视觉上就是"时间从中间向左右两边拉一下"。disableActions 后只渲染最终状态。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [CATransaction setAnimationDuration:0];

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
        talltime_applyAnimatingLabel((UILabel *)label, slot, wslot, targetSize, charWidth);
    }

    // v0.0.9：统一整棵子视图树的字体（含 SBUILegibilityLabel 内部隐藏的 kid0 测量标签
    // 和 SBUILegibilityView 内的绘制层），消除因两层字体不一致导致的水平分界线。
    talltime_unifyChildFonts(label, slot, wslot, targetSize, charWidth, 0);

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

    // v0.0.23 宽度：几何全部落定后才写 scaleX，并且只作用在"这块时间自己的 label"上。
    // 5.3.6 是把 scaleX 写在被 reveal 的 kid0 上（当时那条链的 legView 被藏起来了）；
    // 现在系统那层该画什么画什么、颜色一个像素都不改，所以缩放必须落在包住 legView
    // 的 label 本身 —— transform 只影响渲染，不改 bounds/advance width，不会触发
    // relayout，中心与高度都锁得住。
    // 先打标记，让 setFrame: 拦截器知道"这个 transform 是我们加的"，宽度写入才能
    // 在 identity 下落地、不被 UIKit 当外接矩形反推 bounds。
    objc_setAssociatedObject(label, &kTallTimeScaledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 同值不重写：稳态下（解锁/锁屏反复转场）这里每帧都会被 layout 触发一次，
    // 若每次都重新赋值，即使有事务兜底也是白做功；值没变就完全不动 layer。
    CGAffineTransform want = fabs(charWidth - 1.0) > 0.001
        ? CGAffineTransformMakeScale(charWidth, 1.0) : CGAffineTransformIdentity;
    if (!CGAffineTransformEqualToTransform(label.transform, want)) {
        label.transform = want;
    }

    objc_setAssociatedObject(label, &kTallTimeMarkedLabelKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [CATransaction commit];

    // v0.0.28：几何全部落定后，把包住这块时间的磨砂合成层往下扩到覆盖整块文字。
    // 只按 _UIAnimatingLabel（真正显示时间的那条链）算，避免三条链轮流把高度改成不同值。
    if ([NSStringFromClass([label class]) isEqualToString:@"_UIAnimatingLabel"]) {
        talltime_expandVibrancy(label);
    }
}

static void talltime_applyFromView(UIView *timeView, BOOL isProminent, NSString *where) {
    if (!timeView) return;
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

%end

%hook SBUILegibilityLabel

- (void)setFont:(UIFont *)font {
    %orig;
    if (![objc_getAssociatedObject(self, &kTallTimeMarkedLabelKey) boolValue]) return;
    talltime_applyToLabel((UIView *)self, @"Legibility.setFont");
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

- (void)setFrame:(CGRect)frame {
    if (![objc_getAssociatedObject(self, &kTallTimeScaledKey) boolValue]) {
        %orig;
        return;
    }
    CGFloat w = talltime_currentCharWidth();
    if (fabs(w - 1.0) <= 0.001 || CGAffineTransformIsIdentity(self.transform)) {
        %orig;
        return;
    }
    // v0.0.24：这套"摘 transform → 原实现写 frame → 装回 scaleX"必须是零动画。
    // 否则系统每一次布局（解锁/锁屏转场、状态变化）都会让这块时间横向插值一次 ——
    // 表现就是"时间向左右两边拉一下再回来"。事务里同时禁掉系统这次 setFrame 的动画，
    // 让它在最终几何上一次性落地。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [CATransaction setAnimationDuration:0];
    @try {
        self.transform = CGAffineTransformIdentity;
        %orig;
    } @finally {
        self.transform = CGAffineTransformMakeScale(w, 1.0);
        [CATransaction commit];
    }
}

%end

%ctor {
    @autoreleasepool {
        [TallTimeConfig talltime_shared];
        talltime_registerBakedFonts();

        // v0.0.27：磨砂合成层（BSUIVibrancyEffectView）的 layoutSubviews 兜底。
        // 系统会在自己布局时把这一层设回原生 251pt，我们必须在它之后补回扩展。
        // 手动 hook：类/方法不存在时安静跳过，绝不让私有类缺失把 SpringBoard 带崩。
        // v0.0.30：两处 hook 都用同一条安全路径 —— 只有确认 layoutSubviews 是"这个类
        // 自己实现的"才直接换实现；若它只是从父类继承来的，就 class_addMethod 给子类加一个
        // 专属实现（转发父类 IMP）。否则 method_setImplementation 会改到父类（甚至 UIView）
        // 的实现，波及全系统所有视图布局。
        Class vibCls = objc_getClass("BSUIVibrancyEffectView");
        if (vibCls) {
            SEL sel = @selector(layoutSubviews);
            Method m = class_getInstanceMethod(vibCls, sel);
            if (m) {
                BOOL own = NO;
                unsigned int cnt = 0;
                Method *list = class_copyMethodList(vibCls, &cnt);
                for (unsigned int i = 0; i < cnt; i++) {
                    if (method_getName(list[i]) == sel) {
                        talltime_origVibLayout = method_setImplementation(list[i], (IMP)talltime_vibLayoutSubviews);
                        own = YES; break;
                    }
                }
                if (list) free(list);
                if (!own) {
                    talltime_origVibLayout = method_getImplementation(m);
                    class_addMethod(vibCls, sel, (IMP)talltime_vibLayoutSubviews, method_getTypeEncoding(m));
                }
            }
        }

        // v0.0.30：时间区域根视图的兜底（解锁/锁屏转场结束时收敛一次扩展）。
        Class dispCls = objc_getClass("CSProminentDisplayView");
        if (dispCls) {
            SEL sel = @selector(layoutSubviews);
            Method m = class_getInstanceMethod(dispCls, sel);
            if (m) {
                BOOL own = NO;
                unsigned int cnt = 0;
                Method *list = class_copyMethodList(dispCls, &cnt);
                for (unsigned int i = 0; i < cnt; i++) {
                    if (method_getName(list[i]) == sel) {
                        talltime_origDisplayLayout = method_setImplementation(list[i], (IMP)talltime_displayLayoutSubviews);
                        own = YES; break;
                    }
                }
                if (list) free(list);
                if (!own) {
                    talltime_origDisplayLayout = method_getImplementation(m);
                    class_addMethod(dispCls, sel, (IMP)talltime_displayLayoutSubviews, method_getTypeEncoding(m));
                }
            }
        }

        
    }
}
