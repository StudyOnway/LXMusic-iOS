// LXUserApiEngine.h — UserApi 脚本引擎（JavaScriptCore）的宿主接口。
//
// 自 RN 包装（ios/LxMusicMobile/UserApiModule.h/.mm，T4）剥离 RN 依赖后的引擎核心，
// 供 ios-native Swift 宿主驱动（T16）。行为唯一基准不变：
//   spec-interview/ios-user-api-js-engine/ref/upstream-user-api-spec.md
// JS 面契约不变（BR-001/FR-001）：loadScript/sendAction/destroy 三方法 + api-action
// 事件（信封三形状规约 §2）、requestKey 配对、preload 注入方式逐字一致。

#ifndef LX_USER_API_ENGINE_H
#define LX_USER_API_ENGINE_H

// zlib 计算核心为纯 C（全平台编译，Linux host 单测共用），不随 __APPLE__ 守卫裁剪。
#import "LXUserApiZlib.h"
#import "LXUserApiLogLimiter.h"
#include "LXQQMusicDES.h"

#if defined(__APPLE__)

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 引擎 → 宿主事件出口（JsHandler.sendEvent 对应物）。body 信封三形状见规约 §2；
/// 始终在主队列派发（规约 §6）。引擎失效后不再回调。
typedef void (^LXUserApiEventHandler)(NSDictionary<NSString *, id> *body);

/// 单脚本环境引擎（QuickJS.java / JavaScriptThread.java 对应物）。
/// 同一时刻一个环境；重建 = 先 invalidate 再新建（UserApiModule.java:53，规约 §3.4）。
@interface LXUserApiEngine : NSObject

/// info 字段：id/name/description/version/author/homepage/script（规约 §1.1）。
- (instancetype)initWithScriptInfo:(NSDictionary *)info
                           handler:(nullable LXUserApiEventHandler)handler;

/// loadScript 引擎侧入口（UserApiModule.java:57 INIT 消息对应物）：后台串行队列上
/// 创建 JSContext、注入 date-polyfill/console/preload 并求值用户脚本（规约 §3.2/§3.3）。
- (void)start;

/// sendAction（UserApiModule.java:69-79）：无环境/已失效时丢弃（≡false 语义，规约 §1.2 注）。
/// info 恒为 JSON 字符串（JS 侧 JSON.stringify 后传入）。
- (void)sendAction:(NSString *)action info:(nullable NSString *)info;

/// destroy（UserApiModule.java:81-88 对应物）：规避上游缺陷（规约 §1.3 注）——
/// 立即失效引擎（后续 sendAction 丢弃），JSContext 在引擎队列上异步销毁，不阻塞调用方。
- (void)invalidateAndTeardown;

@end

NS_ASSUME_NONNULL_END

#endif // defined(__APPLE__)

#endif // LX_USER_API_ENGINE_H
