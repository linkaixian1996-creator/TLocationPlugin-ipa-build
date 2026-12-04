//
//  NSObject+TLocationPlugin.h
//  TLocationPlugin
//
//  Created by TBD on 2019/9/4.
//  Copyright © 2019 TBD. All rights reserved.
//

#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
NS_ASSUME_NONNULL_BEGIN

@interface NSObject (TLocationPlugin)

@end

/// 位置改变后立刻把新坐标推给还活着的定位代理，宿主 App 不用重启
@interface CLLocationManager (TLocationPluginRefresh)

+ (void)t_refreshAllManagers;

@end

NS_ASSUME_NONNULL_END
