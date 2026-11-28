// LXUserApiEngine.mm — UserApi 脚本引擎核心（JavaScriptCore），T16 自 RN 包装剥离。
//
// 自 ios/LxMusicMobile/UserApiModule.mm（T4）迁移：RN 包装层（RCT_EXPORT_MODULE /
// RCTEventEmitter / React 头文件依赖）全部去除，引擎逻辑（环境管理/preload 加载/
// 异常捕获/utils 四件）逐行复用；RN 模块事件出口（sendUserApiEvent）替换为
// LXUserApiEventHandler 块（主队列派发，JsHandler.java 对应语义不变）。
//
// 行为唯一基准：Android 上游 UserApiModule + preload（规约 §0-§8）：
//   spec-interview/ios-user-api-js-engine/ref/upstream-user-api-spec.md
// 结构对应物（Android → iOS）：
//   JavaScriptThread     → LXUserApiEngine.queue（每环境一个后台串行队列，§6）
//   QuickJS.java         → LXUserApiEngine（JSC 环境创建/调用/销毁，UUID key 双向校验 §3.1）
//   JsHandler.java       → 主队列事件派发（api-action 在主线程回调，§6）
//   Console.java         → 上游 wrapper console.js（stdout 钩子桥到 log 事件，§2.6）
//
// 上游行为复刻（勿"顺手修复"）：
//   - init 原生去重（QuickJS.java:147-157）、加载吞错路径（§3.3）、
//     callJS 失败一次性 INIT_FAILED（QuickJS.java:196-214）、错误消息超 1024 截断。
//   - 普通日志限制每秒窗口 100 条、队列待消费 100 条、每条 4096 字符，避免脚本拖垮主线程。
//   - 上游 destroy 缺陷规避（规约 §1.3 注）：destroy 立即失效引擎（后续 sendAction 丢弃），
//     JSContext 在引擎队列上异步销毁——不复制"先发 DESTROY 再 quit 丢消息"的问题。
//   - 两处已验证上游细节由 preload 原文保证：action/quality 交集依 support 表顺序
//     （preload:326）、isShowedUpdateAlert 校验前置位（preload:495-496）。

#import "LXUserApiEngine.h"

#if defined(__APPLE__)

#import <JavaScriptCore/JavaScriptCore.h>
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>

#include <atomic>
#include <cmath>

// JsHandler.java:24 的硬编码 init 失败 data（逐字符一致，含空格）。
static NSString *const LXInitFailedData =
    @"{ \"info\": null, \"status\": false, \"errorMessage\": \"Create JavaScript Env Failed\" }";

#pragma mark - 小工具

static NSString *LXBase64EncodeDataNoWrap(NSData *data) {
  if (!data) return @"";
  NSString *b64 = [data base64EncodedStringWithOptions:0]; // NO_WRAP
  return b64 ?: @"";
}

// Android Base64.decode(DEFAULT)：容忍换行，非法输入抛异常 → 上游 catch 返回 ""。
// 这里先剔除空白再严格解码，失败返回 nil（调用方转 ""）。
static NSData *LXBase64DecodeString(NSString *s) {
  if (!s) return nil;
  NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
  NSString *clean = [[s componentsSeparatedByCharactersInSet:ws] componentsJoinedByString:@""];
  if (clean.length == 0) return nil;
  return [[NSData alloc] initWithBase64EncodedString:clean options:0];
}

// java.net.URLDecoder.decode(s, UTF-8)：'+' → ' '，%xx 解码，非法序列抛异常 → 上游 catch 返回 ""。
static NSString *LXURLDecode(NSString *s) {
  if (!s) return nil;
  NSString *plusFixed = [s stringByReplacingOccurrencesOfString:@"+" withString:@" "];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  return [plusFixed stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
#pragma clang diagnostic pop
}

// JS 异常消息（对齐 Android e.getMessage() 语义：Error 取 message，否则字符串化）。
static NSString *LXJSExceptionMessage(JSContext *ctx) {
  JSValue *ex = ctx.exception;
  ctx.exception = nil;
  if (!ex) return @"Unknown error";
  JSValue *msg = ex[@"message"];
  if ([msg isString]) return [msg toString];
  NSString *desc = [ex toString];
  return desc ?: @"Unknown error";
}

static NSString *LXTruncate1024(NSString *msg) {
  if (msg.length > 1024) {
    return [NSString stringWithFormat:@"%@...", [msg substringToIndex:1024]];
  }
  return msg;
}

static void LXFreeZlibBytes(void *bytes, void *context) {
  free(bytes);
}

// 将 zlib 缓冲直接交给 JSC，避免 JSON 字符串和逐字节数字数组放大解压输出。
static JSValue *LXZlibValue(JSValue *arg, BOOL compressing) {
  if (![arg isString]) return nil;
  NSData *data = LXBase64DecodeString([arg toString]);
  // 空字符串是合法的空 deflate 输入。
  if (!data && [[arg toString] length] == 0) data = [NSData data];
  if (!data) return nil;
  uint8_t *bytes = NULL;
  int64_t length = 0;
  int status = compressing
      ? LXUserApiZlibDeflate((const uint8_t *)data.bytes, (int64_t)data.length, &bytes, &length)
      : LXUserApiZlibInflate((const uint8_t *)data.bytes, (int64_t)data.length, &bytes, &length);
  if (status != 0) {
    free(bytes);
    return nil;
  }
  JSContext *context = [JSContext currentContext];
  JSValueRef exception = NULL;
  // JSTypedArray.h 保证失败抛异常时也会调用 deallocator，不能再次 free。
  JSObjectRef array = JSObjectMakeTypedArrayWithBytesNoCopy(context.JSGlobalContextRef,
      kJSTypedArrayTypeUint8Array, bytes, (size_t)length, LXFreeZlibBytes, NULL, &exception);
  if (!array) return nil;
  return [JSValue valueWithJSValueRef:array inContext:context];
}

#pragma mark - LXUserApiEngine（QuickJS.java / JavaScriptThread.java 对应物）

@implementation LXUserApiEngine {
  std::atomic_bool _cancelled;
  dispatch_queue_t _queue;
  JSContext *_ctx;                  // 仅在 _queue 上访问
  NSString *_key;                   // 隔离密钥（QuickJS.init，UUID，每环境重建）
  BOOL _inited;                     // 仅在 _queue 上访问（QuickJS.inited：init 去重 + 失败路径一次性）
  NSDictionary *_info;
  NSMutableDictionary<NSNumber *, dispatch_source_t> *_timers; // 仅在 _queue 上访问
  LXUserApiLogLimiter _logLimiter;  // 仅在 _queue 上访问
  std::atomic_uint _pendingLogs;
  LXUserApiEventHandler _handler;   // 事件出口（api-action 在主队列回调）
}

- (instancetype)initWithScriptInfo:(NSDictionary *)info handler:(LXUserApiEventHandler)handler {
  if ((self = [super init])) {
    _cancelled = false;
    _queue = dispatch_queue_create("cn.toside.music.mobile.UserApi.JavaScriptThread", DISPATCH_QUEUE_SERIAL);
    _info = info ?: @{};
    _handler = handler;
    _key = [[NSUUID UUID] UUIDString];
    _timers = [NSMutableDictionary dictionary];
    _logLimiter = {};
    _pendingLogs = 0;
  }
  return self;
}

- (void)dealloc {
  // 宿主意外释放时也撤销计时器；队列上的执行块持有 self，因此此处不会与回调并发。
  for (dispatch_source_t timer in _timers.allValues) dispatch_source_cancel(timer);
}

#pragma mark 事件输出（JsHandler.java：主线程派发）

- (void)emitEvent:(NSDictionary<NSString *, id> *)body {
  if (_cancelled.load(std::memory_order_relaxed)) return;
  LXUserApiEventHandler handler = _handler;
  if (!handler) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    handler(body);
  });
}

// sendActionEvent（JsHandler.java:37-42）：{ action, data }
- (void)emitAction:(NSString *)action data:(NSString *)data {
  [self emitEvent:@{@"action": action, @"data": data ?: @""}];
}

// sendLogEvent（JsHandler.java:29-35）：{ action:'log', type, log }，无 data 字段
- (void)emitLog:(NSString *)type log:(NSString *)log {
  if (_cancelled.load(std::memory_order_relaxed) || !_handler) return;
  if (!LXUserApiLogLimiterAdmit(&_logLimiter, NSProcessInfo.processInfo.systemUptime,
                               _pendingLogs.load(std::memory_order_relaxed))) return;
  NSString *message = log ?: @"";
  if (message.length > LXUserApiMaxLogCharacters) {
    unichar prefix[LXUserApiMaxLogCharacters];
    [message getCharacters:prefix range:NSMakeRange(0, LXUserApiMaxLogCharacters)];
    // 独立复制短前缀，主队列不持有超长原字符串的底层存储。
    message = [[NSString alloc] initWithCharacters:prefix length:LXUserApiMaxLogCharacters];
  }
  NSDictionary *body = @{@"action": @"log", @"type": type, @"log": message};
  LXUserApiEventHandler handler = _handler;
  _pendingLogs.fetch_add(1, std::memory_order_relaxed);
  __weak LXUserApiEngine *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    LXUserApiEngine *engine = weakSelf;
    if (!engine) return;
    engine->_pendingLogs.fetch_sub(1, std::memory_order_relaxed);
    if (!engine->_cancelled.load(std::memory_order_relaxed)) handler(body);
  });
}

// sendInitFailedEvent（JsHandler.java:20-27）：init 信封 + log error
- (void)emitInitFailed:(NSString *)errorMessage {
  [self emitEvent:@{@"action": @"init", @"errorMessage": errorMessage ?: @"", @"data": LXInitFailedData}];
  [self emitLog:@"error" log:errorMessage ?: @""];
}

#pragma mark callNative / callJS

// QuickJS.callNative（QuickJS.java:147-157）：init 去重后转 ACTION 事件
- (void)callNative:(NSString *)action data:(NSString *)data {
  if ([action isEqualToString:@"init"]) {
    if (_inited) return;
    _inited = true;
  }
  [self emitAction:action data:data];
}

// QuickJS.callJS（QuickJS.java:196-214）：__lx_native__(key, action, ...)
// 失败 → log error（1024 截断）+ 一次性 INIT_FAILED。
- (JSValue *)callJS:(NSArray *)params {
  if (_cancelled.load(std::memory_order_relaxed)) return nil;
  JSValue *native = _ctx.globalObject[@"__lx_native__"];
  JSValue *result = [native callWithArguments:params];
  if (_ctx.exception) {
    NSString *msg = LXTruncate1024(LXJSExceptionMessage(_ctx));
    [self emitLog:@"error" log:[NSString stringWithFormat:@"Call script error: %@", msg]];
    if (!_inited) {
      _inited = true;
      [self emitInitFailed:msg];
    }
    return nil;
  }
  return result;
}

#pragma mark 环境构建（createJSEnv，QuickJS.java:133-145）

// T4 原实现读 mainBundle 根（RN App 资源在主 bundle 根）。SwiftPM 目标资源落在 App
// bundle 内的模块资源包（LXMusicIOSNative_LXMusicIOSNative.bundle）或主 bundle（视
// 打包路径而定），按候选位置查找，取文行为不变（规约 §3.2 步骤 5）。
- (NSString *)bundledScript:(NSString *)name {
  NSBundle *main = [NSBundle mainBundle];
  NSString *path = [main pathForResource:name ofType:@"js"];
  if (!path) path = [main pathForResource:name ofType:@"js" inDirectory:@"userapi"];
  if (!path) {
    NSURL *moduleURL =
        [main URLForResource:@"LXMusicIOSNative_LXMusicIOSNative" withExtension:@"bundle"];
    if (moduleURL) {
      NSBundle *moduleBundle = [NSBundle bundleWithURL:moduleURL];
      path = [moduleBundle pathForResource:name ofType:@"js"];
      if (!path) path = [moduleBundle pathForResource:name ofType:@"js" inDirectory:@"userapi"];
      if (!path) path = [moduleBundle pathForResource:name ofType:@"js" inDirectory:@"Resources/userapi"];
    }
  }
  if (!path) return nil;
  return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
}

// 求值并复位异常；失败返回 NO。
- (BOOL)evaluate:(NSString *)src {
  [_ctx evaluateScript:src];
  if (_ctx.exception) {
    _ctx.exception = nil;
    return NO;
  }
  return YES;
}

// 原生桥函数（含可取消计时器和 zlib 桌面超集）。
// 须在 evaluate(preload) 之前注册。
- (void)createEnvObj {
  __weak LXUserApiEngine *weakSelf = self;
  JSContext *ctx = _ctx;
  NSString *key = _key;

  // __lx_native_call__(key, action, data)（QuickJS.java:55-61）：key 不匹配即忽略
  ctx[@"__lx_native_call__"] = ^void(JSValue *k, JSValue *action, JSValue *data) {
    LXUserApiEngine *engine = weakSelf;
    if (!engine) return;
    if ([k isString] && [key isEqualToString:[k toString]] && [action isString]) {
      NSString *payload = [data isString] ? [data toString] : @"";
      [engine callNative:[action toString] data:payload];
    }
    return; // Android 返回 null
  };

  // utils_str2b64（QuickJS.java:62-69）：UTF-8 → Base64(NO_WRAP)；异常返回 ""
  ctx[@"__lx_native_call__utils_str2b64"] = ^NSString *(JSValue *arg) {
    if (![arg isString]) return @"";
    NSData *bytes = [[arg toString] dataUsingEncoding:NSUTF8StringEncoding];
    return LXBase64EncodeDataNoWrap(bytes);
  };

  // utils_b642buf（QuickJS.java:70-86）：Base64 → JSON 字节数组字符串 "[int,…]"（signed byte）
  ctx[@"__lx_native_call__utils_b642buf"] = ^NSString *(JSValue *arg) {
    if (![arg isString]) return @"";
    NSData *bytes = LXBase64DecodeString([arg toString]);
    if (!bytes) return @"";
    NSMutableString *out = [NSMutableString stringWithString:@"["];
    const signed char *p = (const signed char *)bytes.bytes;
    for (NSUInteger i = 0; i < bytes.length; i++) {
      [out appendFormat:@"%@%d", i > 0 ? @"," : @"", (int)p[i]];
    }
    [out appendString:@"]"];
    return out;
  };

  // utils_str2md5（QuickJS.java:87-108）：URLDecoder.decode 后 UTF-8 MD5 小写 hex
  ctx[@"__lx_native_call__utils_str2md5"] = ^NSString *(JSValue *arg) {
    if (![arg isString]) return @"";
    NSString *decoded = LXURLDecode([arg toString]);
    if (!decoded) return @"";
    NSData *bytes = [decoded dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes) return @"";
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(bytes.bytes, (CC_LONG)bytes.length, digest);
#pragma clang diagnostic pop
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
      [out appendFormat:@"%02x", digest[i]];
    }
    return out;
  };

  // utils_aes_encrypt（QuickJS.java:109-116 + AES.java）：
  // mode='AES/CBC/PKCS7Padding' → CBC+PKCS7；mode='AES'（Java 默认变换名）→ ECB/PKCS5Padding
  //（块密码下 PKCS5 ≡ PKCS7）。iv 以 0 补齐/截断到 16 字节（AES.java finalIvs）。
  // data/key/iv 均为 Base64；输出 Base64(NO_WRAP)；任何异常返回 ""。
  ctx[@"__lx_native_call__utils_aes_encrypt"] = ^NSString *(JSValue *d, JSValue *k, JSValue *iv,
                                                            JSValue *mode) {
    if (![d isString] || ![k isString] || ![iv isString] || ![mode isString]) return @"";
    NSData *data = LXBase64DecodeString([d toString]);
    NSData *keyData = LXBase64DecodeString([k toString]);
    NSString *modeStr = [mode toString];
    BOOL isECB = [modeStr isEqualToString:@"AES"];
    BOOL isCBC = [modeStr isEqualToString:@"AES/CBC/PKCS7Padding"];
    if (!data.length || !keyData.length || (!isECB && !isCBC)) return @"";
    if (keyData.length != kCCKeySizeAES128 && keyData.length != kCCKeySizeAES192 &&
        keyData.length != kCCKeySizeAES256) {
      return @"";
    }
    uint8_t finalIvs[kCCBlockSizeAES128] = {0};
    if (isCBC) {
      NSData *ivData = LXBase64DecodeString([iv toString]);
      if (!ivData) return @"";
      [ivData getBytes:finalIvs length:MIN(ivData.length, (NSUInteger)kCCBlockSizeAES128)];
    }
    NSMutableData *out = [NSMutableData dataWithLength:data.length + kCCBlockSizeAES128];
    size_t moved = 0;
    CCOptions options = isECB ? (kCCOptionECBMode | kCCOptionPKCS7Padding) : kCCOptionPKCS7Padding;
    CCCryptorStatus status = CCCrypt(kCCEncrypt, kCCAlgorithmAES, options, keyData.bytes, keyData.length,
                                     isCBC ? finalIvs : NULL, data.bytes, data.length, out.mutableBytes,
                                     out.length, &moved);
    if (status != kCCSuccess) return @"";
    out.length = moved;
    return LXBase64EncodeDataNoWrap(out);
  };

  // utils_rsa_encrypt（QuickJS.java:117-124 + RSA.java）：X.509 SPKI 公钥
  //（SecKeyCreateWithData 对 RSA 公钥直接接受 x509 SPKI 格式，SecKey.h @discussion）；
  // 'RSA/ECB/NoPadding' → 左侧补零到模长后 raw RSA（Java NoPadding 大端整数语义）；
  // 'RSA/ECB/OAEPWithSHA1AndMGF1Padding' → OAEP-SHA1（kSecKeyAlgorithmRSAEncryptionOAEPSHA1
  // 即 OAEP digest=SHA-1 + MGF1-SHA1）；输出 Base64(NO_WRAP)；异常返回 ""。
  ctx[@"__lx_native_call__utils_rsa_encrypt"] = ^NSString *(JSValue *d, JSValue *k, JSValue *padding) {
    if (![d isString] || ![k isString] || ![padding isString]) return @"";
    NSData *data = LXBase64DecodeString([d toString]);
    NSData *spki = LXBase64DecodeString([k toString]);
    NSString *paddingStr = [padding toString];
    BOOL isRaw = [paddingStr isEqualToString:@"RSA/ECB/NoPadding"];
    BOOL isOAEP = [paddingStr isEqualToString:@"RSA/ECB/OAEPWithSHA1AndMGF1Padding"];
    if (!data.length || !spki || (!isRaw && !isOAEP)) return @"";
    CFErrorRef importError = NULL;
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)spki,
                                         (__bridge CFDictionaryRef)@{
                                           (id)kSecAttrKeyType : (id)kSecAttrKeyTypeRSA,
                                           (id)kSecAttrKeyClass : (id)kSecAttrKeyClassPublic,
                                         },
                                         &importError);
    if (!key) {
      if (importError) CFRelease(importError);
      return @"";
    }
    NSString *result = @"";
    @try {
      SecKeyAlgorithm algorithm =
          isRaw ? kSecKeyAlgorithmRSAEncryptionRaw : kSecKeyAlgorithmRSAEncryptionOAEPSHA1;
      if (!SecKeyIsAlgorithmSupported(key, kSecKeyOperationTypeEncrypt, algorithm)) return @"";
      NSData *input = data;
      if (isRaw) {
        size_t blockSize = SecKeyGetBlockSize(key);
        if (data.length > blockSize) return @"";
        NSMutableData *padded = [NSMutableData dataWithLength:blockSize];
        // Java NoPadding：输入按大端整数处理，短输入左侧补零。
        [padded replaceBytesInRange:NSMakeRange(blockSize - data.length, data.length) withBytes:data.bytes];
        input = padded;
      }
      CFErrorRef error = NULL;
      CFDataRef encrypted = SecKeyCreateEncryptedData(key, algorithm, (__bridge CFDataRef)input, &error);
      if (!encrypted) {
        if (error) CFRelease(error);
        return @"";
      }
      result = LXBase64EncodeDataNoWrap((__bridge NSData *)encrypted);
      CFRelease(encrypted);
    } @finally {
      CFRelease(key);
    }
    return result;
  };

  // Base64 输入，Uint8Array 输出；失败 nil 由 preload 转 Promise reject。
  // 保留 C 核心的 64 MiB 解压上限。
  ctx[@"__lx_native_call__utils_zlib_inflate"] = ^JSValue *(JSValue *arg) {
    return LXZlibValue(arg, NO);
  };
  ctx[@"__lx_native_call__utils_zlib_deflate"] = ^JSValue *(JSValue *arg) {
    return LXZlibValue(arg, YES);
  };

  // 回调与 JS 串行；clearTimeout 和销毁会同步移除原生计时器。
  ctx[@"__lx_native_call__set_timeout"] = ^BOOL(JSValue *idVal, JSValue *msVal) {
    LXUserApiEngine *engine = weakSelf;
    if (!engine || engine->_cancelled.load(std::memory_order_relaxed) ||
        ![idVal isNumber] || ![msVal isNumber] || engine->_timers.count >= 4096) return NO;
    long long idNum = (long long)[[idVal toNumber] doubleValue];
    double ms = [[msVal toNumber] doubleValue];
    if (!std::isfinite(ms) || ms < 0) return NO;
    if (ms > 2147483647.0) ms = 2147483647.0;
    int64_t delta = (int64_t)(ms * (double)NSEC_PER_MSEC);
    NSNumber *timerID = @(idNum);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, engine->_queue);
    if (!timer) return NO;
    engine->_timers[timerID] = timer;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, delta), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(timer, ^{
      LXUserApiEngine *strong = weakSelf;
      if (!strong) return;
      dispatch_source_t fired = strong->_timers[timerID];
      if (!fired) return;
      dispatch_source_cancel(fired);
      [strong->_timers removeObjectForKey:timerID];
      [strong callJS:@[key, @"__set_timeout__", @(idNum)]];
    });
    dispatch_resume(timer);
    return YES;
  };
  ctx[@"__lx_native_call__clear_timeout"] = ^void(JSValue *idVal) {
    LXUserApiEngine *engine = weakSelf;
    if (!engine || ![idVal isNumber]) return;
    NSNumber *timerID = [idVal toNumber];
    dispatch_source_t timer = engine->_timers[timerID];
    if (!timer) return;
    dispatch_source_cancel(timer);
    [engine->_timers removeObjectForKey:timerID];
  };
}

// 上游 quickjs-wrapper 每个上下文都加载 date-polyfill.js 与 console.js
//（loadExtendLibraries，quickjs_wrapper.cpp:331）；console.stdout 桥到 log 事件
//（QuickJSContext.setConsole，QuickJSContext.java:82-112；Console.java 类型映射）。
- (BOOL)hookConsole {
  JSValue *consoleObj = _ctx[@"console"];
  if (!consoleObj || ![consoleObj isObject]) return NO;
  __weak LXUserApiEngine *weakSelf = self;
  consoleObj[@"stdout"] = ^void(JSValue *level, JSValue *msg) {
    LXUserApiEngine *engine = weakSelf;
    if (!engine) return;
    NSString *levelStr = [level toString] ?: @"";
    NSString *type;
    if ([levelStr isEqualToString:@"info"]) {
      type = @"info";
    } else if ([levelStr isEqualToString:@"warn"]) {
      type = @"warn";
    } else if ([levelStr isEqualToString:@"error"]) {
      type = @"error";
    } else {
      type = @"log"; // 'log' / 'debug' / 其他（对齐 Console.java + wrapper stdout switch）
    }
    [engine emitLog:type log:[msg toString] ?: @""];
  };
  return YES;
}

#pragma mark loadScript（QuickJS.java:159-183 + JavaScriptThread.handleMessage）

- (void)start {
  dispatch_async(_queue, ^{
    [self loadOnQueue];
  });
}

- (NSString *)stringField:(NSString *)name defaultValue:(NSString *)value {
  id v = _info[name];
  return [v isKindOfClass:[NSString class]] ? v : value;
}

- (void)loadOnQueue {
  if (_cancelled.load(std::memory_order_relaxed)) return;
  _ctx = [[JSContext alloc] init];

  NSString *datePolyfill = [self bundledScript:@"date-polyfill"];
  NSString *consoleLib = [self bundledScript:@"console"];
  NSString *preload = [self bundledScript:@"user-api-preload"];
  if (!datePolyfill || !consoleLib || !preload) {
    [self emitInitFailed:@"create JavaScript Env failed"]; // QuickJS.java:139-140, 182
    return;
  }

  [self createEnvObj];
  if (![self evaluate:datePolyfill] || ![self evaluate:consoleLib] || ![self hookConsole] ||
      ![self evaluate:preload]) {
    // Android 上这些输入是内置确定性资产，失败路径不可达；按环境失败信封保守对齐 §5.3。
    [self emitInitFailed:@"create JavaScript Env failed"];
    return;
  }

  // lx_setup(key, id, name, desc, version, author, homepage, rawScript)（QuickJS.java:143）
  JSValue *setup = _ctx.globalObject[@"lx_setup"];
  JSValue *executableScript = [setup callWithArguments:@[
    _key,
    [self stringField:@"id" defaultValue:@""],
    [self stringField:@"name" defaultValue:@"Unknown"],
    [self stringField:@"description" defaultValue:@""],
    [self stringField:@"version" defaultValue:@""],
    [self stringField:@"author" defaultValue:@""],
    [self stringField:@"homepage" defaultValue:@""],
    [self stringField:@"script" defaultValue:@""],
  ]];
  if (_ctx.exception) {
    _ctx.exception = nil;
    [self emitInitFailed:@"create JavaScript Env failed"];
    return;
  }

  // 用户脚本求值与加载结果判定（QuickJS.java:159-183）
  [_ctx evaluateScript:[executableScript toString]];
  if (_ctx.exception) {
    NSString *msg = LXJSExceptionMessage(_ctx);
    [self callJS:@[_key, @"__run_error__"]]; // preload 置 isInitedApi（preload:265-267），异常忽略
    if (_inited) return;                     // 已 inited：吞错，视为加载成功（QuickJS.java:177-178）
    _inited = true;
    [self emitInitFailed:msg];
  }
  // 成功 → INIT_SUCCESS（Android 为主线程空操作，不发事件，规约 §3.3 注）
}

#pragma mark sendAction / destroy

- (void)sendAction:(NSString *)action info:(NSString *)info {
  if (_cancelled.load(std::memory_order_relaxed)) return;
  NSString *a = [action copy];
  NSString *d = [info copy];
  dispatch_async(_queue, ^{
    [self callJS:@[_key, a, d]];
  });
}

// 上游 destroy 缺陷规避（规约 §1.3 注）：立即失效（后续 sendAction 丢弃，≡false 语义），
// JSContext 在引擎队列上异步销毁；死循环悬挂时调用方不被阻塞（E2-02 判据，§3.4）。
- (void)invalidateAndTeardown {
  _cancelled.store(true, std::memory_order_relaxed);
  dispatch_async(_queue, ^{
    for (dispatch_source_t timer in self->_timers.allValues) dispatch_source_cancel(timer);
    [self->_timers removeAllObjects];
    self->_ctx = nil; // JSContext 仅在本队列释放
  });
}

@end

#endif // defined(__APPLE__)
