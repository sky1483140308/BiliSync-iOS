#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 播放状态回调（主线程）：playing, position(秒), duration(秒), buffering, paused, eof
typedef void (^MpvStateHandler)(BOOL playing, double position, double duration, BOOL buffering, BOOL paused, BOOL eof);
/// 日志回调（mpv 线程，调用方需自行切线程）
typedef void (^MpvLogHandler)(int level, NSString *message);

@interface MpvBridge : NSObject

/// 创建并初始化一个 mpv 实例，把视频输出到传入的 AVSampleBufferDisplayLayer
/// options: 额外的 mpv 选项字典（key 为选项名，value 为字符串）
- (nullable instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer
                               options:(NSDictionary<NSString *, NSString *> *)options
                          stateHandler:(MpvStateHandler)stateHandler
                            logHandler:(nullable MpvLogHandler)logHandler;

/// 加载 URL（自动 start）
- (void)loadURL:(NSString *)url startSec:(double)startSec paused:(BOOL)paused;
/// 即时跳转（播放中也可，无需暂停）
- (void)seek:(double)sec;
/// 暂停/恢复
- (void)setPaused:(BOOL)paused;
/// 倍速
- (void)setSpeed:(double)speed;
/// 当前位置/时长（秒）
@property (nonatomic, readonly) double position;
@property (nonatomic, readonly) double duration;
/// 是否正在播放/缓冲/暂停
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, readonly) BOOL isBuffering;
@property (nonatomic, readonly) BOOL isPaused;
/// 终止并释放 mpv 句柄（可在后台线程安全调用）
- (void)terminate;

@end

NS_ASSUME_NONNULL_END
