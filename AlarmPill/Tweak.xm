#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

@interface SpringBoard : UIApplication
@end

// ============================================================================
// 隐藏睡眠闹钟胶囊 + 锁屏播放器卡片 · v14（定版 / v0.0.8）
//
// 闹钟胶囊 v9 定版逻辑一字未改：事件驱动 swizzle、无常驻轮询、探测有上限、
// 扫描有额度、不写日志。
//
// 播放器卡片（v0.0.7 真机验证通过）：iOS 系统原生 Now Playing 卡片，层级链
//   NCNotificationListCell
//     -> NCNotificationListSupplementaryHostingView
//       -> PLPlatterView              ← 灰色圆角背景材质（PlatterKit）
//         -> PLPlatterCustomContentView
//           -> CSActivityItemContentView   ← ★活动卡片容器（CoverSheet，真实目标）
//             -> _UIScenePresentationView   ← 音乐 App 远程界面（封面/按钮/进度）
//   swizzle CSActivityItemContentView 的 setHidden:/didMoveToWindow:/
//   layoutSubviews，命中时隐藏自身 + 沿 superview 链找到 PLPlatterView 一并隐藏；
//   纯 UI 隐藏，不影响音乐播放、时间日期和真实通知（普通通知不走这个容器）。
//
// 定版纪律：日志与 dump 探针整体删除，不再写任何文件；启动时清理历史
//   AxsHideAlarmPill.log 残留。常驻仅 Darwin 通知观察者，无 NSTimer/轮询；
//   探测 1Hz 封顶 30 次自停、锁屏 burst 4 次、兜底扫描 3 次；
//   class_copyMethodList 配对 free，无 block 捕获 VC、无持续增长结构。
// ============================================================================

// 仅用于启动时清理诊断期遗留日志（定版本身不写任何文件）
static NSString *const AxsLogPath = @"/var/mobile/Documents/AxsHideAlarmPill.log";

static dispatch_source_t AxsProbeTimer = nil;   // 仅等待懒加载类出现，装好或超限即停
static int AxsProbeAttempts = 0;
static NSInteger AxsScanBudget = 3;             // 兜底扫描额度（每进程最多 3 次）

// —— 闹钟胶囊：原始实现 + swizzle 标志（v9 定版逻辑，一字未改）——
static BOOL AxsSwizzled = NO;
static void (*AxsOrigSetHidden)(id, SEL, BOOL) = NULL;
static void (*AxsOrigDidMove)(id, SEL) = NULL;
static void (*AxsOrigLayout)(id, SEL) = NULL;

// —— 锁屏播放器：CSActivityItemContentView 原始实现 + swizzle 标志 ——
static BOOL AxsPlayerSwizzled = NO;
static void (*AxsPlayerOrigSetHidden)(id, SEL, BOOL) = NULL;
static void (*AxsPlayerOrigDidMove)(id, SEL) = NULL;
static void (*AxsPlayerOrigLayout)(id, SEL) = NULL;

static void AxsForceHideView(UIView *v) {
    if (!v) return;
    if (!v.hidden) v.hidden = YES;
    if (v.alpha != 0.0) v.alpha = 0.0;
    if (v.userInteractionEnabled) v.userInteractionEnabled = NO;
}

// —— 闹钟胶囊 swizzle 实现（事件驱动，零轮询）——
static void AxsForcedSetHidden(id self, SEL _cmd, BOOL hidden) {
    if (AxsOrigSetHidden) AxsOrigSetHidden(self, _cmd, YES);
}
static void AxsForcedDidMove(id self, SEL _cmd) {
    if (AxsOrigDidMove) AxsOrigDidMove(self, _cmd);
    AxsForceHideView((UIView *)self);
}
static void AxsForcedLayout(id self, SEL _cmd) {
    if (AxsOrigLayout) AxsOrigLayout(self, _cmd);
    AxsForceHideView((UIView *)self);
}

// —— 锁屏播放器 swizzle 实现 ——
// 隐藏活动卡片自身 + 沿 superview 链找到 PLPlatterView（灰色圆角背景）一并隐藏，
// 去背景+内容整张卡片。限制深度 8 层，找到即停。
static void AxsHidePlayerCard(UIView *v) {
    AxsForceHideView(v);
    UIView *cur = v.superview;
    for (int i = 0; i < 8 && cur; i++) {
        const char *cn = object_getClassName(cur);
        if (cn && strcmp(cn, "PLPlatterView") == 0) {
            AxsForceHideView(cur);
            break;
        }
        cur = cur.superview;
    }
}

static void AxsPlayerForcedSetHidden(id self, SEL _cmd, BOOL hidden) {
    if (AxsPlayerOrigSetHidden) AxsPlayerOrigSetHidden(self, _cmd, YES);
    AxsHidePlayerCard((UIView *)self);
}
static void AxsPlayerForcedDidMove(id self, SEL _cmd) {
    if (AxsPlayerOrigDidMove) AxsPlayerOrigDidMove(self, _cmd);
    AxsHidePlayerCard((UIView *)self);
}
static void AxsPlayerForcedLayout(id self, SEL _cmd) {
    if (AxsPlayerOrigLayout) AxsPlayerOrigLayout(self, _cmd);
    AxsHidePlayerCard((UIView *)self);
}

// 判断类自身是否实现某方法（不含继承）
static BOOL AxsClassOwnsMethod(Class cls, SEL sel) {
    unsigned int n = 0;
    Method *list = class_copyMethodList(cls, &n);
    BOOL own = NO;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(list[i]) == sel) { own = YES; break; }
    }
    free(list);
    return own;
}

static void AxsOverrideMethod(Class cls, SEL sel, IMP newImp, void **origOut) {
    if (AxsClassOwnsMethod(cls, sel)) {
        Method own = class_getInstanceMethod(cls, sel);
        *origOut = (void *)method_getImplementation(own);
        method_setImplementation(own, newImp);
    } else {
        Method inherited = class_getInstanceMethod(class_getSuperclass(cls), sel);
        if (inherited) {
            *origOut = (void *)method_getImplementation(inherited);
            class_addMethod(cls, sel, newImp, method_getTypeEncoding(inherited));
        }
    }
}

// ★ 停止探测定时器（异步 cancel，避免 handler 内取消自身）
static void AxsStopProbeTimer(void) {
    if (!AxsProbeTimer) return;
    dispatch_source_t t = AxsProbeTimer;
    AxsProbeTimer = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_source_cancel(t);
    });
}

#define AXS_PROBE_MAX 30

// 类名判定用 C 字符串，避免每节点一次 NSString 分配。
// 闹钟三目标 + 锁屏播放器活动卡片容器。
static BOOL AxsIsTargetView(UIView *v) {
    const char *n = object_getClassName(v);
    if (!n) return NO;
    return strcmp(n, "CSAdjunctItemView") == 0 ||
           strcmp(n, "CSRemoteContentInlineView") == 0 ||
           strcmp(n, "_UIRemoteView") == 0 ||
           strcmp(n, "CSActivityItemContentView") == 0;
}

static void AxsHideTree(UIView *v) {
    if (!v) return;
    if (AxsIsTargetView(v)) {
        const char *cn = object_getClassName(v);
        if (cn && strcmp(cn, "CSActivityItemContentView") == 0) {
            AxsHidePlayerCard(v);
        } else {
            v.hidden = YES;
        }
        v.alpha = 0.0;
        v.userInteractionEnabled = NO;
    }
    for (UIView *sub in v.subviews) AxsHideTree(sub);
}

static UIWindow *AxsFindCoverWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden) continue;
            const char *wc = object_getClassName(w);
            if (wc && strstr(wc, "CoverSheet") != NULL) return w;
        }
    }
    return nil;
}

static void AxsScanOnce(void) {
    if (AxsScanBudget <= 0) return;
    AxsScanBudget--;
    UIWindow *cover = AxsFindCoverWindow();
    if (cover) AxsHideTree(cover);
}

// 一旦闹钟类出现，装闹钟 swizzle
static void AxsInstallSwizzleIfReady(void) {
    if (AxsSwizzled) return;
    Class cls = objc_getClass("CSAdjunctItemView");
    if (!cls) return;

    AxsOverrideMethod(cls, @selector(setHidden:), (IMP)AxsForcedSetHidden,
                      (void **)&AxsOrigSetHidden);
    AxsOverrideMethod(cls, @selector(didMoveToWindow), (IMP)AxsForcedDidMove,
                      (void **)&AxsOrigDidMove);
    AxsOverrideMethod(cls, @selector(layoutSubviews), (IMP)AxsForcedLayout,
                      (void **)&AxsOrigLayout);

    AxsSwizzled = YES;
}

// 一旦播放器活动卡片容器出现，装播放器 swizzle
static void AxsInstallPlayerSwizzleIfReady(void) {
    if (AxsPlayerSwizzled) return;
    Class cls = objc_getClass("CSActivityItemContentView");
    if (!cls) return;

    AxsOverrideMethod(cls, @selector(setHidden:), (IMP)AxsPlayerForcedSetHidden,
                      (void **)&AxsPlayerOrigSetHidden);
    AxsOverrideMethod(cls, @selector(didMoveToWindow), (IMP)AxsPlayerForcedDidMove,
                      (void **)&AxsPlayerOrigDidMove);
    AxsOverrideMethod(cls, @selector(layoutSubviews), (IMP)AxsPlayerForcedLayout,
                      (void **)&AxsPlayerOrigLayout);

    AxsPlayerSwizzled = YES;
}

static BOOL AxsAllSwizzled(void) {
    return AxsSwizzled && AxsPlayerSwizzled;
}

// 定时器每次 fire：两套都试装；都装好即停，或满 30 次自停
static void AxsProbeTick(void) {
    if (!AxsSwizzled) AxsInstallSwizzleIfReady();
    if (!AxsPlayerSwizzled) AxsInstallPlayerSwizzleIfReady();
    if (AxsAllSwizzled()) { AxsStopProbeTimer(); return; }
    if (++AxsProbeAttempts >= AXS_PROBE_MAX) AxsStopProbeTimer();
}

// 低频探测定时器：仅在启动初期等待懒加载类出现（有上限）
static void AxsStartProbe(void) {
    if (AxsProbeTimer || AxsAllSwizzled()) return;
    AxsProbeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                           dispatch_get_main_queue());
    dispatch_source_set_timer(AxsProbeTimer,
                              dispatch_walltime(NULL, 0),
                              1 * NSEC_PER_SEC,
                              500 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(AxsProbeTimer, ^{
        AxsProbeTick();
    });
    dispatch_resume(AxsProbeTimer);
}

// 锁屏事件驱动的补装：4 次一次性 tick（0.3s 间隔），不引入常驻 timer
static void AxsProbeBurst(int remaining) {
    if (!AxsSwizzled) AxsInstallSwizzleIfReady();
    if (!AxsPlayerSwizzled) AxsInstallPlayerSwizzleIfReady();
    if (AxsAllSwizzled()) {
        AxsScanOnce();
        return;
    }
    if (remaining <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        AxsProbeBurst(remaining - 1);
    });
}

// 锁屏事件：补装 + 兜底扫描，3s 节流防多通知重复触发
static NSTimeInterval AxsLastLockEvent = 0;
static void AxsOnLockEvent(CFNotificationCenterRef center, void *observer,
                           CFStringRef name, const void *object,
                           CFDictionaryRef userInfo) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - AxsLastLockEvent < 3.0) return;
    AxsLastLockEvent = now;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!AxsSwizzled) AxsInstallSwizzleIfReady();
        if (!AxsPlayerSwizzled) AxsInstallPlayerSwizzleIfReady();
        if (AxsAllSwizzled()) AxsScanOnce(); else AxsProbeBurst(4);
    });
}

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;

    // 定版不写日志；仅清理诊断期遗留的日志文件
    [[NSFileManager defaultManager] removeItemAtPath:AxsLogPath error:nil];

    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(nc, NULL, &AxsOnLockEvent,
        CFSTR("com.apple.springboard.lockcomplete"), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(nc, NULL, &AxsOnLockEvent,
        CFSTR("com.apple.springboard.lockstate"), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(nc, NULL, &AxsOnLockEvent,
        CFSTR("com.apple.springboard.hasBlankedScreen"), NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        AxsStartProbe();
    });
}

%end
