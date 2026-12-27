#import "MpvBridge.h"
#import <MPVKit/MPVKit.h>
#include <pthread.h>

@interface MpvBridge () {
    mpv_handle *_mpv;
    pthread_mutex_t _propLock;
    double _pos;
    double _dur;
    BOOL _paused;
    BOOL _coreIdle;
    BOOL _buffering;
    BOOL _eof;
    BOOL _stopped;
}
@property (nonatomic, copy) MpvStateHandler stateHandler;
@property (nonatomic, copy, nullable) MpvLogHandler logHandler;
@property (nonatomic, strong) AVSampleBufferDisplayLayer *layer;
@property (nonatomic, strong) NSThread *eventThread;
@end

@implementation MpvBridge

- (nullable instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer
                               options:(NSDictionary<NSString *, NSString *> *)options
                          stateHandler:(MpvStateHandler)stateHandler
                            logHandler:(nullable MpvLogHandler)logHandler {
    self = [super init];
    if (!self) return nil;
    _pos = 0; _dur = 0; _paused = NO; _coreIdle = YES; _buffering = NO; _eof = NO; _stopped = NO;
    pthread_mutex_init(&_propLock, NULL);
    self.layer = layer;
    self.stateHandler = stateHandler;
    self.logHandler = logHandler;

    mpv_handle *mpv = mpv_create();
    if (!mpv) { pthread_mutex_destroy(&_propLock); return nil; }
    _mpv = mpv;

    // avfoundation 视频输出：写入 AVSampleBufferDisplayLayer，不依赖 Metal
    mpv_set_option_string(mpv, "vo", "avfoundation");
    mpv_set_option_string(mpv, "ao", "audiounit");
    mpv_set_option_string(mpv, "config-dir", "/dev/null");
    mpv_set_option_string(mpv, "no-config", "yes");
    mpv_set_option_string(mpv, "keep-open", "yes");
    mpv_set_option_string(mpv, "osc", "no");
    mpv_set_option_string(mpv, "osd-level", "0");
    mpv_set_option_string(mpv, "demuxer-max-bytes", "32MiB");
    mpv_set_option_string(mpv, "demuxer-max-back-bytes", "16MiB");
    mpv_set_option_string(mpv, "cache-secs", "8");
    // 把 AVSampleBufferDisplayLayer 指针作为 wid 传给 vo_avfoundation
    intptr_t wid = (intptr_t)(__bridge void *)layer;
    char widbuf[32];
    snprintf(widbuf, sizeof(widbuf), "%ld", (long)wid);
    mpv_set_option_string(mpv, "wid", widbuf);

    for (NSString *key in options) {
        NSString *val = options[key];
        if (val) mpv_set_option_string(mpv, key.UTF8String, val.UTF8String);
    }

    if (mpv_initialize(mpv) < 0) {
        mpv_terminate_destroy(mpv);
        _mpv = NULL;
        pthread_mutex_destroy(&_propLock);
        return nil;
    }

    mpv_observe_property(mpv, 1, "time-pos", MPV_FORMAT_DOUBLE);
    mpv_observe_property(mpv, 2, "duration", MPV_FORMAT_DOUBLE);
    mpv_observe_property(mpv, 3, "pause", MPV_FORMAT_FLAG);
    mpv_observe_property(mpv, 4, "core-idle", MPV_FORMAT_FLAG);
    mpv_observe_property(mpv, 5, "paused-for-cache", MPV_FORMAT_FLAG);
    mpv_observe_property(mpv, 6, "eof-reached", MPV_FORMAT_FLAG);
    mpv_request_log_messages(mpv, "warn");

    __weak typeof(self) wself = self;
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        [wself eventLoop];
    }];
    thread.name = @"mpv-event";
    self.eventThread = thread;
    [thread start];
    return self;
}

- (void)emitState {
    if (!self.stateHandler) return;
    pthread_mutex_lock(&_propLock);
    BOOL playing = !_paused && !_coreIdle && !_buffering && !_eof;
    double pos = _pos, dur = _dur;
    BOOL buffering = _buffering, paused = _paused, eof = _eof;
    pthread_mutex_unlock(&_propLock);
    dispatch_async(dispatch_get_main_queue(), ^{
        self.stateHandler(playing, pos, dur, buffering, paused, eof);
    });
}

- (void)eventLoop {
    mpv_handle *mpv = _mpv;
    if (!mpv) return;
    while (!_stopped && mpv) {
        mpv_event *ev = mpv_wait_event(mpv, 0.2);
        if (!ev || ev->event_id == MPV_EVENT_NONE) continue;
        if (ev->event_id == MPV_EVENT_SHUTDOWN) break;
        if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *lm = (mpv_event_log_message *)ev->data;
            if (lm && lm->text && self.logHandler) {
                NSString *msg = [NSString stringWithUTF8String:lm->text];
                if (msg) self.logHandler(lm->log_level, msg);
            }
            continue;
        }
        if (ev->event_id == MPV_EVENT_FILE_LOADED) {
            pthread_mutex_lock(&_propLock);
            _coreIdle = NO; _eof = NO; _buffering = NO;
            pthread_mutex_unlock(&_propLock);
            [self emitState];
            continue;
        }
        if (ev->event_id == MPV_EVENT_END_FILE) {
            pthread_mutex_lock(&_propLock);
            _eof = YES; _coreIdle = YES;
            pthread_mutex_unlock(&_propLock);
            [self emitState];
            continue;
        }
        if (ev->event_id == MPV_EVENT_PROPERTY_CHANGE) {
            mpv_event_property *p = (mpv_event_property *)ev->data;
            if (!p || !p->data) continue;
            uint64_t tag = ev->reply_userdata;
            pthread_mutex_lock(&_propLock);
            if (tag == 1 && p->format == MPV_FORMAT_DOUBLE) _pos = *(double *)p->data;
            else if (tag == 2 && p->format == MPV_FORMAT_DOUBLE) _dur = *(double *)p->data;
            else if (tag == 3 && p->format == MPV_FORMAT_FLAG) _paused = *(int *)p->data;
            else if (tag == 4 && p->format == MPV_FORMAT_FLAG) _coreIdle = *(int *)p->data;
            else if (tag == 5 && p->format == MPV_FORMAT_FLAG) _buffering = *(int *)p->data;
            else if (tag == 6 && p->format == MPV_FORMAT_FLAG) _eof = *(int *)p->data;
            pthread_mutex_unlock(&_propLock);
            [self emitState];
        }
    }
}

- (void)loadURL:(NSString *)url startSec:(double)startSec paused:(BOOL)paused {
    mpv_handle *mpv = _mpv;
    if (!mpv) return;
    pthread_mutex_lock(&_propLock);
    _pos = startSec; _paused = paused; _eof = NO; _buffering = YES; _coreIdle = NO;
    pthread_mutex_unlock(&_propLock);
    // start 选项必须在 loadfile 之前设置，影响即将加载的文件
    if (startSec > 0.05) {
        char sbuf[32]; snprintf(sbuf, sizeof(sbuf), "%.3f", startSec);
        mpv_set_option_string(mpv, "start", sbuf);
    }
    mpv_set_option_string(mpv, "pause", paused ? "yes" : "no");
    const char *args[] = { "loadfile", url.UTF8String, "replace", NULL };
    mpv_command_async(mpv, 0, args);
}

- (void)seek:(double)sec {
    mpv_handle *mpv = _mpv;
    if (!mpv) return;
    char sbuf[32]; snprintf(sbuf, sizeof(sbuf), "%.3f", sec);
    const char *args[] = { "seek", sbuf, "absolute+exact", NULL };
    mpv_command_async(mpv, 0, args);
}

- (void)setPaused:(BOOL)paused {
    mpv_handle *mpv = _mpv;
    if (!mpv) return;
    pthread_mutex_lock(&_propLock); _paused = paused; pthread_mutex_unlock(&_propLock);
    const char *args[] = { "set_property", "pause", paused ? "yes" : "no", NULL };
    mpv_command_async(mpv, 0, args);
}

- (void)setSpeed:(double)speed {
    mpv_handle *mpv = _mpv;
    if (!mpv) return;
    char sbuf[32]; snprintf(sbuf, sizeof(sbuf), "%.3f", speed);
    const char *args[] = { "set_property", "speed", sbuf, NULL };
    mpv_command_async(mpv, 0, args);
}

- (double)position {
    pthread_mutex_lock(&_propLock); double v = _pos; pthread_mutex_unlock(&_propLock);
    return v;
}
- (double)duration {
    pthread_mutex_lock(&_propLock); double v = _dur; pthread_mutex_unlock(&_propLock);
    return v;
}
- (BOOL)isPlaying {
    pthread_mutex_lock(&_propLock); BOOL v = !_paused && !_coreIdle && !_buffering && !_eof; pthread_mutex_unlock(&_propLock);
    return v;
}
- (BOOL)isBuffering {
    pthread_mutex_lock(&_propLock); BOOL v = _buffering; pthread_mutex_unlock(&_propLock);
    return v;
}
- (BOOL)isPaused {
    pthread_mutex_lock(&_propLock); BOOL v = _paused; pthread_mutex_unlock(&_propLock);
    return v;
}

- (void)terminate {
    _stopped = YES;
    mpv_handle *mpv = _mpv;
    _mpv = NULL;
    if (mpv) {
        mpv_wakeup(mpv);
        mpv_terminate_destroy(mpv);
    }
    pthread_mutex_destroy(&_propLock);
}

- (void)dealloc {
    if (_mpv) [self terminate];
}
@end
