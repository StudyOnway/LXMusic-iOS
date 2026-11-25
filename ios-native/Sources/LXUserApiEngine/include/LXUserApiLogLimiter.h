#ifndef LX_USER_API_LOG_LIMITER_H
#define LX_USER_API_LOG_LIMITER_H

#include <stdbool.h>
#include <math.h>

enum {
  LXUserApiMaxLogsPerSecond = 100,
  LXUserApiMaxPendingLogs = 100,
  LXUserApiMaxLogCharacters = 4096
};

typedef struct {
  double windowStart;
  unsigned int emitted;
} LXUserApiLogLimiter;

// 仅由脚本队列调用；pending 是主线程尚未消费的日志条数快照。
static inline bool LXUserApiLogLimiterAdmit(LXUserApiLogLimiter *limiter,
                                           double now, unsigned int pending) {
  if (!isfinite(now) || pending >= LXUserApiMaxPendingLogs) return false;
  if (now < limiter->windowStart || now - limiter->windowStart >= 1.0) {
    limiter->windowStart = now;
    limiter->emitted = 0;
  }
  if (limiter->emitted >= LXUserApiMaxLogsPerSecond) return false;
  limiter->emitted++;
  return true;
}

#endif
