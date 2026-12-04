//
//  NSObject+TLocationPlugin.m
//  TLocationPlugin
//
//  Created by TBD on 2019/9/4.
//  Copyright © 2019 TBD. All rights reserved.
//

#import <CoreLocation/CoreLocation.h>
#import "NSObject+TLocationPlugin.h"
#import "TSafeRuntimeCFunc.h"
#import "TLocationManager.h"
#import "UIWindow+TLocationPluginToast.h"
#import "LicenseManager.h"
#import "TLocationFloatBall.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdlib.h>

#pragma mark - 私有声明

@interface NSObject (TLocationPluginPrivate)
/// 给某个定位代理类补上 hook（幂等，可重复调用）
+ (void)t_hookDelegateClass:(Class)cls;
+ (void)replaceCLLocationsFunctionToClass:(Class)cls;
@end

@interface CLLocationManager (TLocationPluginPrivate)

+ (void)t_installHooks;

- (CLLocation *)t_location;
- (void)t_startUpdatingLocation;
- (void)t_requestLocation;
- (void)t_startMonitoringSignificantLocationChanges;
- (void)t_setDelegate:(id<CLLocationManagerDelegate>)delegate;
- (void)t_pushFakeLocation;

@end

#pragma mark - 公共判断

/// 所有 hook 分支共用的总开关：已激活 && 开了位置拦截 && 选过位置 && 没被暂停
static BOOL TLocationShouldFake(void) {
    return [LicenseManager isActivated]
        && TLocationManager.shared.usingHookLocation
        && TLocationManager.shared.hasCachedLocation
        && !TLocationManager.shared.isSuspend;
}

/// 用选好的位置造一个「刚拿到」的定位，timestamp 用当前时间，避免 App 判定为过期定位丢弃
static CLLocation *TLocationMakeFakeLocation(CLLocation *source) {
    CLLocationCoordinate2D coordinate = TLocationManager.shared.randomWGS84Coordinate;
    CLLocationDistance horizontalAccuracy = source ? source.horizontalAccuracy : 25;
    CLLocationDistance verticalAccuracy = source ? source.verticalAccuracy : 25;
    return [[CLLocation alloc] initWithCoordinate:coordinate
                                         altitude:source ? source.altitude : 10
                               horizontalAccuracy:(horizontalAccuracy > 0 ? horizontalAccuracy : 25)
                                 verticalAccuracy:(verticalAccuracy > 0 ? verticalAccuracy : 25)
                                           course:source ? source.course : -1
                                            speed:source ? source.speed : -1
                                        timestamp:[NSDate date]];
}

/// 只在原方法真的存在时才交换，避免 class_getInstanceMethod 返回 NULL 直接崩
static void TLocationExchangeIfPresent(Class cls, SEL originalSel, SEL swizzledSel) {    if (class_getInstanceMethod(cls, originalSel) == NULL) {
        NSLog(@"[TLocationPlugin] 跳过 hook，%@ 上没有 %@", cls, NSStringFromSelector(originalSel));
        return;
    }
    t_exchange_instance_method(cls, originalSel, swizzledSel);
}

/// 存下所有还在用的 CLLocationManager（弱引用），前置声明，定义在 CLLocationManager 分类里
static NSHashTable *TLocationLiveManagers(void);

@implementation NSObject (TLocationPlugin)

+ (void)load {
    // 启动后强制校验：每次冷启动都向服务器校验卡密，通过才显示悬浮窗
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [NSObject checkLicenseAtLaunchWithRetry:5];
    });

    // 原来「启动扫一次全类表」的做法换成三条必经入口的 hook：
    //   1. -[CLLocationManager setDelegate:]  所有定位代理都要经过这里，晚加载的 framework 也能覆盖
    //   2. -[CLLocationManager location]      抖音读「上次定位结果」拿的就是这个属性
    //   3. startUpdatingLocation / requestLocation 主动请求定位时补一次假坐标
    [CLLocationManager t_installHooks];
}

#pragma mark - 启动激活（强制验证，与原版一致）

+ (void)checkLicenseAtLaunchWithRetry:(NSInteger)retry {
    UIViewController *top = [NSObject topViewController];
    if (!top) {
        if (retry > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [NSObject checkLicenseAtLaunchWithRetry:retry - 1];
            });
        }
        return;
    }
    // 本地没有 token -> 未激活，弹卡密输入框
    if (![LicenseManager token].length) {
        [NSObject promptActivateOn:top];
        return;
    }
    // 本地有 token -> 每次冷启动联网校验（服务器禁用/过期/换设备会清除本地状态）
    [LicenseManager heartbeatWithCompletion:^(BOOL valid, NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (valid) {
                // 服务器认可（或网络失败离线容错）-> 显示悬浮窗
                [TLocationFloatBall show];
            } else {
                // 服务器明确拒绝 -> 已清除激活 -> 弹卡密输入框
                UIViewController *top2 = [NSObject topViewController];
                if (top2) {
                    [NSObject promptActivateOn:top2];
                }
            }
        });
    }];
}

+ (void)promptActivateOn:(UIViewController *)top {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"某手控制台 · 激活"
                                                                  message:@"请输入卡密激活后使用虚拟定位"
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"卡密";
        tf.keyboardType = UIKeyboardTypeASCIICapable;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"激活"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *card = alert.textFields.firstObject.text;
        [LicenseManager activateWithCard:card completion:^(BOOL ok, NSString *message) {
            if (ok) {
                // 激活成功：强制退出，重启后生效（与原版一致）
                exit(0);
            } else {
                UIViewController *top2 = [NSObject topViewController];
                if (top2) {
                    [NSObject promptActivateOn:top2];
                }
            }
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"退出"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        exit(0);
    }]];
    [top presentViewController:alert animated:YES completion:nil];
}

+ (UIViewController *)topViewController {
    UIWindow *window = [NSObject mainWindow];
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

+ (UIWindow *)mainWindow {
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class] &&
                scene.activationState == UISceneActivationStateForegroundActive) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) {
                        return w;
                    }
                }
            }
        }
    }
    return UIApplication.sharedApplication.keyWindow;
}

#pragma mark - 代理类 hook

+ (void)t_hookDelegateClass:(Class)cls {
    if (cls == Nil || cls == [NSObject class]) {
        return;
    }
    BOOL hasOld = [cls instancesRespondToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)];
    BOOL hasNew = [cls instancesRespondToSelector:@selector(locationManager:didUpdateLocations:)];
    if (!hasOld && !hasNew) {
        return;
    }

    static NSMutableSet<NSString *> *hookedClasses = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hookedClasses = [NSMutableSet set];
    });

    @synchronized (hookedClasses) {
        NSString *className = NSStringFromClass(cls);
        if ([hookedClasses containsObject:className]) {
            return;
        }
        // 父类已经拦过，子类靠继承就能命中；再交换一次会导致两个 IMP 互相指向，死循环
        for (Class superCls = class_getSuperclass(cls); superCls != Nil; superCls = class_getSuperclass(superCls)) {
            if ([hookedClasses containsObject:NSStringFromClass(superCls)]) {
                [hookedClasses addObject:className];
                return;
            }
        }
        [hookedClasses addObject:className];
    }

    [self replaceCLLocationsFunctionToClass:cls];
}

+ (void)replaceCLLocationsFunctionToClass:(Class)cls {
    if ([cls instancesRespondToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)]) {
        t_exchange_instance_method(cls,
                                   @selector(locationManager:didUpdateToLocation:fromLocation:),
                                   @selector(__t_locationManager:didUpdateToLocation:fromLocation:));
    }
    
    if ([cls instancesRespondToSelector:@selector(locationManager:didUpdateLocations:)]) {
        t_exchange_instance_method(cls,
                                   @selector(locationManager:didUpdateLocations:),
                                   @selector(__t_locationManager:didUpdateLocations:));
    }
}

- (void)__t_locationManager:(CLLocationManager *)manager
        didUpdateToLocation:(CLLocation *)newLocation
               fromLocation:(CLLocation *)oldLocation API_AVAILABLE(macos(10.6)) {
    // 授权门控：未激活/已过期时不替换宿主定位数据，只走原始回调。
    BOOL useHook = TLocationShouldFake();
    // 不使用或者暂时暂停使用，调用原方法
    if (!useHook) {
        [self t_showTostForCLLocation:newLocation];
        [self __t_locationManager:manager didUpdateToLocation:newLocation fromLocation:oldLocation];
        return;
    }
    
    /// CLLocation 使用WGS84坐标
    CLLocation *t_newLocation = [[CLLocation alloc] initWithCoordinate:TLocationManager.shared.randomWGS84Coordinate
                                                              altitude:newLocation.altitude
                                                    horizontalAccuracy:newLocation.horizontalAccuracy
                                                      verticalAccuracy:newLocation.verticalAccuracy
                                                                course:newLocation.course
                                                                 speed:newLocation.speed
                                                             timestamp:newLocation.timestamp];
    
    [self t_showTostForCLLocation:t_newLocation];
    [self __t_locationManager:manager didUpdateToLocation:t_newLocation fromLocation:oldLocation];
}

- (void)__t_locationManager:(CLLocationManager *)manager
         didUpdateLocations:(NSArray<CLLocation *> *)locations {
    // 授权门控：未激活/已过期时不替换宿主定位数据，只走原始回调。
    BOOL useHook = TLocationShouldFake();
    // 不使用或者暂时暂停使用，调用原方法
    if (!useHook) {
        [self t_showTostForCLLocations:locations];
        [self __t_locationManager:manager didUpdateLocations:locations];
        return;
    }
    
    NSMutableArray<CLLocation *> *t_locations = [NSMutableArray<CLLocation *> array];
    for (CLLocation *location in locations) {
        /// CLLocation 使用WGS84坐标
        CLLocation *t_location = [[CLLocation alloc] initWithCoordinate:TLocationManager.shared.randomWGS84Coordinate
                                                               altitude:location.altitude
                                                     horizontalAccuracy:location.horizontalAccuracy
                                                       verticalAccuracy:location.verticalAccuracy
                                                                 course:location.course
                                                                  speed:location.speed
                                                              timestamp:location.timestamp];
        [t_locations addObject:t_location];
    }
    
    [self t_showTostForCLLocations:t_locations];
    [self __t_locationManager:manager didUpdateLocations:t_locations];
}

- (void)t_showTostForCLLocations:(NSArray<CLLocation *> *)locations {
    if (TLocationManager.shared.usingToast) {
        [UIWindow t_showTostForCLLocations:locations];
    }
}

- (void)t_showTostForCLLocation:(CLLocation *)location {
    if (TLocationManager.shared.usingToast) {
        [UIWindow t_showTostForCLLocation:location];
    }
}

@end

#pragma mark - CLLocationManager 入口 hook

@implementation CLLocationManager (TLocationPluginPrivate)

+ (void)t_installHooks {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 读属性这条最容易被漏：抖音拿 manager.location 就是真实坐标
        TLocationExchangeIfPresent(self, @selector(location), @selector(t_location));
        // 主动请求定位的入口
        TLocationExchangeIfPresent(self, @selector(startUpdatingLocation), @selector(t_startUpdatingLocation));
        TLocationExchangeIfPresent(self, @selector(requestLocation), @selector(t_requestLocation));
        TLocationExchangeIfPresent(self, @selector(startMonitoringSignificantLocationChanges),
                                   @selector(t_startMonitoringSignificantLocationChanges));
        // 所有代理都会经过 setDelegate:，在这里按需补 hook
        TLocationExchangeIfPresent(self, @selector(setDelegate:), @selector(t_setDelegate:));
    });
}

- (CLLocation *)t_location {
    CLLocation *realLocation = [self t_location];
    if (!TLocationShouldFake()) {
        return realLocation;
    }
    return TLocationMakeFakeLocation(realLocation);
}

- (void)t_startUpdatingLocation {
    [self t_startUpdatingLocation];
    [TLocationLiveManagers() addObject:self];
    if (TLocationShouldFake()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self t_pushFakeLocation];
        });
    }
}

- (void)t_requestLocation {
    [self t_requestLocation];
    [TLocationLiveManagers() addObject:self];
    if (TLocationShouldFake()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self t_pushFakeLocation];
        });
    }
}

- (void)t_startMonitoringSignificantLocationChanges {
    [self t_startMonitoringSignificantLocationChanges];
    if (TLocationShouldFake()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self t_pushFakeLocation];
        });
    }
}

- (void)t_setDelegate:(id<CLLocationManagerDelegate>)delegate {
    [self t_setDelegate:delegate];
    [TLocationLiveManagers() addObject:self];
    if (delegate) {
        [NSObject t_hookDelegateClass:[delegate class]];
    }
}

/// 存下所有还在用的 CLLocationManager（弱引用，App 自己释放了就不管）
static NSHashTable *TLocationLiveManagers(void) {
    static NSHashTable *managers = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        managers = [NSHashTable weakObjectsHashTable];
    });
    return managers;
}

+ (void)t_refreshAllManagers {
    void (^push)(void) = ^{
        NSArray<CLLocationManager *> *all = TLocationLiveManagers().allObjects;
        if (all.count == 0) {
            NSLog(@"[TLocationPlugin] 没有存活的 CLLocationManager，刷新跳过");
        }
        for (CLLocationManager *manager in all) {
            [manager t_pushFakeLocation];
        }
    };
    // 主线程推一次，0.5 秒后再推一次：有些 App 的定位回调有节流/防抖，单次可能被吞
    dispatch_async(dispatch_get_main_queue(), ^{
        push();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), push);
    });
}

/// 主动塞一条假定位给代理，覆盖「只请求一次、不持续更新」的模块
- (void)t_pushFakeLocation {
    if (!TLocationShouldFake()) {
        return;
    }
    id<CLLocationManagerDelegate> delegate = self.delegate;
    if (!delegate) {
        return;
    }
    CLLocation *fakeLocation = TLocationMakeFakeLocation(nil);
    if ([delegate respondsToSelector:@selector(locationManager:didUpdateLocations:)]) {
        [delegate locationManager:self didUpdateLocations:@[fakeLocation]];
    }
    if ([delegate respondsToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)]) {
        [delegate locationManager:self didUpdateToLocation:fakeLocation fromLocation:nil];
    }
}

@end
