#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>

@class VideoStreamClient;

@protocol VideoStreamClientDelegate <NSObject>
- (void)videoClient:(VideoStreamClient *)c didChangeStatus:(NSString *)text online:(BOOL)online;
- (void)videoClient:(VideoStreamClient *)c didUpdateFPS:(double)fps bitrateKbps:(double)kbps;
- (void)videoClient:(VideoStreamClient *)c didResizeTo:(CGSize)size codec:(NSString *)codec;
- (void)videoClientNeedsLocalNetworkPermission:(VideoStreamClient *)c;
@end

/**
 低延迟 H.264 / HEVC 硬解客户端：
   - HTTP chunked 收裸 Annex-B 流（自动识别服务端响应头 X-DeskView-Codec 或手动指定）
   - 支持 H.264 (SPS+PPS) 与 HEVC (VPS+SPS+PPS)
   - 客户端帧率限流：默认 30fps（不破坏 P 帧参考链：仅在收到完整周期时按策略丢/重同步，
     核心是控制呈现频率并防止后台堆积）
   - 前后台切换：入后台暂停接收或 flush，回前台立即丢弃旧缓冲并从下一个关键帧重同步，
     杜绝“回前台瞬间追帧突破 60fps 并花屏”
 */
@interface VideoStreamClient : NSObject
@property (nonatomic, weak) id<VideoStreamClientDelegate> delegate;
@property (nonatomic, copy) NSURL *url;
/// 解码模式："auto"（跟服务端响应头），"h264"，"hevc"
@property (nonatomic, copy) NSString *codecMode;
/// 最大显示/解码帧率限制，默认 30.0
@property (nonatomic, assign) double maxFPS;
@property (nonatomic, strong, readonly) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, assign, readonly) BOOL online;
@property (nonatomic, copy, readonly) NSString *activeCodec;

/// 诊断统计（用于定位带宽低/花屏）
@property (nonatomic, assign, readonly) int64_t totalBytesReceived;
@property (nonatomic, assign, readonly) int droppedCount;
@property (nonatomic, assign, readonly) int resyncCount;
@property (nonatomic, assign, readonly) int reconnectCount;
@property (nonatomic, assign, readonly) int bufferOverflowCount;

- (void)start;
- (void)stop;
- (void)updateRenderingEnabled:(BOOL)on;
/// 通知服务端切换编码器（成功返回 YES），随后自动重连
- (void)requestServerSwitchTo:(NSString *)encoder
                    completion:(void (^)(BOOL ok, NSString *info))completion;
/// 通用：向服务端下发参数（如 bitrate=8M&fps=30&encoder=hevc）
- (void)requestServerSwitchWithQuery:(NSString *)query
                          completion:(void (^)(BOOL ok, NSString *info))completion;
@end
