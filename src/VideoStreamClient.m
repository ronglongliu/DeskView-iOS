#import "VideoStreamClient.h"
#import "DVLog.h"

@interface VideoStreamClient () <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, strong, readwrite) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, strong) NSMutableData *buf;
@property (nonatomic, strong) dispatch_queue_t workQueue;

@property (nonatomic, assign, readwrite) BOOL online;
@property (nonatomic, copy, readwrite) NSString *activeCodec;
@property (nonatomic, assign) BOOL isHEVC;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL renderingEnabled;

// 参数集（H.264: SPS+PPS；HEVC: VPS+SPS+PPS）
@property (nonatomic, strong) NSData *vps;
@property (nonatomic, strong) NSData *sps;
@property (nonatomic, strong) NSData *pps;
@property (nonatomic, assign) CMVideoFormatDescriptionRef fmtDesc;
@property (nonatomic, assign) BOOL formatReady;

// 帧同步与防花屏状态
@property (nonatomic, assign) BOOL needResync;
@property (nonatomic, assign) NSTimeInterval lastFramePTS;
@property (nonatomic, assign) int64_t ptsCounter;

// 统计与看门狗
@property (nonatomic, assign) int framesInWindow;
@property (nonatomic, assign) int64_t bytesInWindow;
@property (nonatomic, assign) int64_t bytesThisSession;
@property (nonatomic, assign, readwrite) int64_t totalBytesReceived;
@property (nonatomic, assign, readwrite) int droppedCount;
@property (nonatomic, assign, readwrite) int resyncCount;
@property (nonatomic, assign, readwrite) int reconnectCount;
@property (nonatomic, assign, readwrite) int bufferOverflowCount;
@property (nonatomic, assign) NSTimeInterval windowStart;
@property (nonatomic, assign) NSTimeInterval lastDataTime;
@property (nonatomic, assign) NSTimeInterval reconnectDelay;
@property (nonatomic, strong) NSTimer *watchdog;

// 渲染用有界队列 + 背压（取代之前的手动 readyForMoreMediaData 判断）
@property (nonatomic, strong) NSMutableArray *pending;   // CFRetained CMSampleBufferRef
@property (nonatomic, strong) NSLock *pendingLock;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
@property (nonatomic, assign) BOOL renderLoopStarted;
@end

@implementation VideoStreamClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _buf = [NSMutableData data];
        _workQueue = dispatch_queue_create("deskview.video.parse", DISPATCH_QUEUE_SERIAL);
        _reconnectDelay = 0.6;
        _windowStart = [NSDate timeIntervalSinceReferenceDate];
        _renderingEnabled = YES;
        _maxFPS = 30.0;
        _codecMode = @"auto";
        _activeCodec = @"h264";
        _needResync = YES;

        _pending = [NSMutableArray array];
        _pendingLock = [[NSLock alloc] init];
        _renderQueue = dispatch_queue_create("deskview.render", DISPATCH_QUEUE_SERIAL);

        _displayLayer = [AVSampleBufferDisplayLayer layer];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _displayLayer.backgroundColor = [UIColor blackColor].CGColor;
        if ([_displayLayer respondsToSelector:@selector(setPreventsDisplaySleepDuringVideoPlayback:)]) {
            _displayLayer.preventsDisplaySleepDuringVideoPlayback = NO;
        }
        [self startRenderLoop];
    }
    return self;
}

#pragma mark - 渲染循环（背压：有界队列 + requestMediaDataWhenReady）

- (void)startRenderLoop {
    if (self.renderLoopStarted) return;
    self.renderLoopStarted = YES;
    __weak typeof(self) ws = self;
    [self.displayLayer requestMediaDataWhenReadyOnQueue:self.renderQueue usingBlock:^{
        __strong typeof(ws) self = ws;
        if (!self) return;
        while (self.displayLayer.readyForMoreMediaData) {
            CMSampleBufferRef s = [self popPending];
            if (s == NULL) break;
            [self.displayLayer enqueueSampleBuffer:s];
            CFRelease(s);   // 与 pushPending 中的 CFRetain 配对
        }
    }];
}

- (void)pushPending:(CMSampleBufferRef)sample {
    if (sample == NULL) return;
    BOOL overflow = NO;
    [self.pendingLock lock];
    if (self.pending.count >= 12) {
        // 真正的积压：整段丢弃并等下一个关键帧（保参考链完整）
        for (NSValue *v in self.pending) {
            CMSampleBufferRef old = (CMSampleBufferRef)[v pointerValue];
            if (old) CFRelease(old);
        }
        [self.pending removeAllObjects];
        overflow = YES;
    }
    // 入队即由队列持有一次引用
    CFRetain(sample);
    [self.pending addObject:[NSValue valueWithPointer:sample]];
    [self.pendingLock unlock];

    if (overflow) {
        self.bufferOverflowCount++;
        self.needResync = YES;
        DVLog(@"render queue overflow -> resync");
    }
}

- (CMSampleBufferRef)popPending {
    [self.pendingLock lock];
    CMSampleBufferRef s = NULL;
    if (self.pending.count > 0) {
        NSValue *v = self.pending.firstObject;
        s = (CMSampleBufferRef)[v pointerValue];
        [self.pending removeObjectAtIndex:0];
    }
    [self.pendingLock unlock];
    return s;      // 所有权转移给调用方，由调用方 CFRelease
}

- (void)clearPending {
    [self.pendingLock lock];
    for (NSValue *v in self.pending) {
        CMSampleBufferRef s = (CMSampleBufferRef)[v pointerValue];
        if (s) CFRelease(s);
    }
    [self.pending removeAllObjects];
    [self.pendingLock unlock];
}

- (void)dealloc {
    [self stop];
    if (_fmtDesc) {
        CFRelease(_fmtDesc);
        _fmtDesc = NULL;
    }
}

#pragma mark - 生命周期与前后台控制

- (void)updateRenderingEnabled:(BOOL)on {
    dispatch_async(self.workQueue, ^{
        self.renderingEnabled = on;
        if (!on) {
            // 进入后台：清空积压缓冲并标记需要重同步，避免挂起期间数据在队列里暴涨
            [self.buf setLength:0];
            self.needResync = YES;
            [self clearPending];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.displayLayer flushAndRemoveImage];
            });
        } else {
            // 回到前台：必须丢弃旧连接残留（旧连接可能积压了几秒 TCP 缓冲，
            // 一旦回到前台瞬间全吐出来就会突破 60fps 并花屏！），直接断开重连拉最新关键帧
            [self.buf setLength:0];
            self.needResync = YES;
            [self clearPending];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.displayLayer flush];
                if (self.running) {
                    DVLog(@"foreground resume -> reconnect fresh stream");
                    [self reconnectImmediately];
                }
            });
        }
    });
}

- (void)start {
    [self stop];
    self.running = YES;
    self.reconnectDelay = 0.6;
    [self notify:@"连接中…" online:NO];
    [self connect];

    self.watchdog = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self
                                                   selector:@selector(tick:)
                                                   userInfo:nil repeats:YES];
}

- (void)stop {
    self.running = NO;
    [self.watchdog invalidate];
    self.watchdog = nil;
    [self.task cancel];
    self.task = nil;
    [self.session invalidateAndCancel];
    self.session = nil;
}

- (void)reconnectImmediately {
    [self.task cancel];
    self.task = nil;
    [self.session invalidateAndCancel];
    self.session = nil;
    self.reconnectDelay = 0.6;
    [self connect];
}

- (void)connect {
    if (!self.running || self.url == nil) return;

    dispatch_async(self.workQueue, ^{
        [self.buf setLength:0];
        self.vps = nil;
        self.sps = nil;
        self.pps = nil;
        self.formatReady = NO;
        self.needResync = YES;
        self.ptsCounter = 0;
        [self clearPending];
    });

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 8.0;
    cfg.timeoutIntervalForResource = 0.0;
    cfg.HTTPMaximumConnectionsPerHost = 2;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    cfg.URLCache = nil;
    cfg.networkServiceType = NSURLNetworkServiceTypeVideo;

    self.session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:self.url];
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [req setTimeoutInterval:8.0];

    self.bytesThisSession = 0;
    self.framesInWindow = 0;
    self.bytesInWindow = 0;
    self.windowStart = [NSDate timeIntervalSinceReferenceDate];

    self.task = [self.session dataTaskWithRequest:req];
    self.task.priority = 1.0;
    [self.task resume];

    DVLog(@"video connect %@ (codecMode=%@)", self.url.absoluteString, self.codecMode);
}

- (void)reconnectSoon {
    if (!self.running) return;
    self.reconnectCount++;
    NSTimeInterval d = self.reconnectDelay;
    self.reconnectDelay = MIN(self.reconnectDelay * 1.6, 4.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.running) [self connect];
    });
}

- (void)notify:(NSString *)text online:(BOOL)online {
    dispatch_async(dispatch_get_main_queue(), ^{
        id<VideoStreamClientDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(videoClient:didChangeStatus:online:)]) {
            [d videoClient:self didChangeStatus:text online:online];
        }
    });
}

#pragma mark - NSURLSessionDataDelegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSInteger code = 200;
    NSString *detectedCodec = nil;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *hr = (NSHTTPURLResponse *)response;
        code = hr.statusCode;
        NSString *xc = hr.allHeaderFields[@"X-DeskView-Codec"] ?: hr.allHeaderFields[@"x-deskview-codec"];
        if (xc.length > 0) {
            detectedCodec = xc.lowercaseString;
        } else if ([hr.MIMEType.lowercaseString containsString:@"hevc"] ||
                   [hr.MIMEType.lowercaseString containsString:@"h265"]) {
            detectedCodec = @"hevc";
        }
    }

    DVLog(@"video response %ld codecHdr=%@", (long)code, detectedCodec);
    if (code == 200) {
        BOOL useHEVC = NO;
        if ([self.codecMode isEqualToString:@"hevc"]) {
            useHEVC = YES;
        } else if ([self.codecMode isEqualToString:@"h264"]) {
            useHEVC = NO;
        } else if ([detectedCodec isEqualToString:@"hevc"]) {
            useHEVC = YES;
        }
        self.isHEVC = useHEVC;
        self.activeCodec = useHEVC ? @"hevc" : @"h264";
        self.reconnectDelay = 0.6;
        self.online = YES;
        self.lastDataTime = [NSDate timeIntervalSinceReferenceDate];
        [self notify:@"在线" online:YES];
        completionHandler(NSURLSessionResponseAllow);
    } else {
        self.online = NO;
        [self notify:[NSString stringWithFormat:@"服务端 %ld", (long)code] online:NO];
        completionHandler(NSURLSessionResponseCancel);
    }
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveData:(NSData *)data {
    if (!self.running || data.length == 0) return;
    self.lastDataTime = [NSDate timeIntervalSinceReferenceDate];
    self.bytesInWindow += (int64_t)data.length;
    self.bytesThisSession += (int64_t)data.length;
    self.totalBytesReceived += (int64_t)data.length;

    dispatch_async(self.workQueue, ^{
        if (!self.renderingEnabled) return;
        // 防止 TCP 突发积压：若缓冲区超过 2MB，说明严重落后，丢弃旧字节并从下一个 IDR 同步
        if (self.buf.length > 2 * 1024 * 1024) {
            [self.buf setLength:0];
            self.needResync = YES;
            self.bufferOverflowCount++;
            self.resyncCount++;
        }
        [self.buf appendData:data];
        [self parseBuffer];
    });
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionDataTask *)task
didCompleteWithError:(NSError *)error {
    if (!self.running) return;
    // 如果是主动 cancel 重连（比如回前台触发的），忽略错误
    if (error && error.code == NSURLErrorCancelled) return;

    DVLog(@"video complete err=%@ bytes=%lld", error, self.bytesThisSession);
    self.online = NO;
    NSString *msg;
    if (error) {
        BOOL denied = (error.code == NSURLErrorNotConnectedToInternet) ||
                      [error.localizedDescription containsString:@"数据连接"] ||
                      [error.localizedDescription containsString:@"offline"];
        if (denied) {
            msg = @"本地网络未授权";
            dispatch_async(dispatch_get_main_queue(), ^{
                id<VideoStreamClientDelegate> d = self.delegate;
                if ([d respondsToSelector:@selector(videoClientNeedsLocalNetworkPermission:)]) {
                    [d videoClientNeedsLocalNetworkPermission:self];
                }
            });
        } else {
            msg = (error.code == NSURLErrorTimedOut) ? @"连接超时" : @"无法连接";
        }
    } else if (self.bytesThisSession > 0) {
        msg = @"服务端断开";
    } else {
        msg = @"服务端无数据";
    }
    [self notify:msg online:NO];
    [self.session invalidateAndCancel];
    self.session = nil;
    [self reconnectSoon];
}

#pragma mark - 通知服务端切换编码器

- (void)requestServerSwitchTo:(NSString *)encoder
                    completion:(void (^)(BOOL, NSString *))completion {
    [self requestServerSwitchWithQuery:[NSString stringWithFormat:@"encoder=%@", encoder]
                            completion:completion];
}

- (void)requestServerSwitchWithQuery:(NSString *)query
                          completion:(void (^)(BOOL, NSString *))completion {
    if (self.url == nil) {
        if (completion) completion(NO, @"无服务器地址");
        return;
    }
    NSURLComponents *c = [NSURLComponents componentsWithURL:self.url resolvingAgainstBaseURL:NO];
    c.path = @"/switch";
    c.query = query;
    NSURL *u = c.URL;

    NSURLSessionDataTask *t = [[NSURLSession sharedSession]
        dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        BOOL ok = NO;
        NSString *info = err.localizedDescription ?: @"失败";
        if (data && [(NSHTTPURLResponse *)resp statusCode] == 200) {
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if ([j isKindOfClass:[NSDictionary class]] && [j[@"ok"] boolValue]) {
                ok = YES;
                info = [NSString stringWithFormat:@"%@ / %@", j[@"encoder"], j[@"codec"]];
            }
        }
        DVLog(@"switch -> %@ ok=%d %@", query, (int)ok, info);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, info);
        });
    }];
    [t resume];
}

#pragma mark - Annex-B 解析（H.264 / HEVC）

- (void)parseBuffer {
    if (self.buf.length < 8) return;
    const uint8_t *p = self.buf.bytes;
    NSUInteger n = self.buf.length;

    NSMutableArray *starts = [NSMutableArray array];
    NSUInteger i = 0;
    while (i + 3 < n) {
        if (p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1) {
            [starts addObject:@(i)];
            i += 3;
        } else if (p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 0 && p[i + 3] == 1) {
            [starts addObject:@(i)];
            i += 4;
        } else {
            i++;
        }
    }
    if (starts.count < 2) return;

    NSMutableArray *nals = [NSMutableArray arrayWithCapacity:starts.count - 1];
    for (NSUInteger k = 0; k + 1 < starts.count; k++) {
        NSUInteger a = [starts[k] unsignedIntegerValue];
        NSUInteger b = [starts[k + 1] unsignedIntegerValue];
        NSUInteger hdr = (p[a + 2] == 1) ? 3 : 4;
        if (a + hdr >= b) continue;
        [nals addObject:[NSData dataWithBytes:p + a + hdr length:b - a - hdr]];
    }
    NSUInteger last = [[starts lastObject] unsignedIntegerValue];
    [self.buf replaceBytesInRange:NSMakeRange(0, last) withBytes:NULL length:0];

    for (NSData *nal in nals) {
        if (!self.renderingEnabled) break;
        if (self.isHEVC) {
            [self handleHEVCNAL:nal];
        } else {
            [self handleH264NAL:nal];
        }
    }
}

- (void)handleH264NAL:(NSData *)nal {
    if (nal.length < 1) return;
    const uint8_t *b = nal.bytes;
    int type = b[0] & 0x1F;

    if (type == 7) {
        if (![self.sps isEqualToData:nal]) {
            self.sps = nal;
            self.formatReady = NO;
        }
        return;
    }
    if (type == 8) {
        if (![self.pps isEqualToData:nal]) {
            self.pps = nal;
            self.formatReady = NO;
        }
        return;
    }
    if (type != 1 && type != 5) return;
    if (!self.sps || !self.pps) return;
    if (!self.formatReady) [self buildH264Format];

    BOOL isKey = (type == 5);
    [self submitSlice:nal isKey:isKey];
}

- (void)handleHEVCNAL:(NSData *)nal {
    if (nal.length < 2) return;
    const uint8_t *b = nal.bytes;
    int type = (b[0] >> 1) & 0x3F;

    if (type == 32) {         // VPS
        if (![self.vps isEqualToData:nal]) {
            self.vps = nal;
            self.formatReady = NO;
        }
        return;
    }
    if (type == 33) {         // SPS
        if (![self.sps isEqualToData:nal]) {
            self.sps = nal;
            self.formatReady = NO;
        }
        return;
    }
    if (type == 34) {         // PPS
        if (![self.pps isEqualToData:nal]) {
            self.pps = nal;
            self.formatReady = NO;
        }
        return;
    }

    // HEVC VCL NAL: 0..21 (其中 16..21 为 BLA/IDR/CRA IRAP 关键帧)
    if (type > 21) return;
    if (!self.vps || !self.sps || !self.pps) return;
    if (!self.formatReady) [self buildHEVCFormat];

    BOOL isKey = (type >= 16 && type <= 21);
    [self submitSlice:nal isKey:isKey];
}

- (void)buildH264Format {
    const uint8_t *ptrs[2] = {self.sps.bytes, self.pps.bytes};
    size_t sizes[2] = {self.sps.length, self.pps.length};
    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault, 2, ptrs, sizes, 4, &fmt);
    if (st != noErr || fmt == NULL) {
        DVLog(@"h264 fmt failed %d", (int)st);
        return;
    }
    [self applyFormatDescription:fmt codecName:@"H.264"];
}

- (void)buildHEVCFormat {
    const uint8_t *ptrs[3] = {self.vps.bytes, self.sps.bytes, self.pps.bytes};
    size_t sizes[3] = {self.vps.length, self.sps.length, self.pps.length};
    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        kCFAllocatorDefault, 3, ptrs, sizes, 4, NULL, &fmt);
    if (st != noErr || fmt == NULL) {
        DVLog(@"hevc fmt failed %d", (int)st);
        return;
    }
    [self applyFormatDescription:fmt codecName:@"HEVC"];
}

- (void)applyFormatDescription:(CMVideoFormatDescriptionRef)fmt codecName:(NSString *)cname {
    if (self.fmtDesc) CFRelease(self.fmtDesc);
    self.fmtDesc = fmt;
    self.formatReady = YES;
    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fmt);
    DVLog(@"%@ format %dx%d", cname, dim.width, dim.height);
    dispatch_async(dispatch_get_main_queue(), ^{
        id<VideoStreamClientDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(videoClient:didResizeTo:codec:)]) {
            [d videoClient:self didResizeTo:CGSizeMake(dim.width, dim.height) codec:cname];
        }
    });
}

#pragma mark - 帧限流与硬解提交

- (void)submitSlice:(NSData *)nal isKey:(BOOL)isKey {
    if (!self.formatReady || self.fmtDesc == NULL || !self.renderingEnabled) return;

    if (self.needResync) {
        if (!isKey) return;     // 等关键帧才开始
        self.needResync = NO;
    }

    // 说明：这里**不再做任何客户端丢帧节流**。
    // 丢中间任意一个 P 帧都会让后续帧失去参考（花屏），而「丢一帧就重同步」
    // 会让画面冻结到下一个 IDR（可达 1 秒），表现为带宽跌到接近 0、画面卡死。
    // 帧率由服务端编码参数决定，客户端只负责按序完整解码。

    NSMutableData *avcc = [NSMutableData dataWithCapacity:nal.length + 4];
    uint32_t len = (uint32_t)nal.length;
    uint8_t hdr[4] = {len >> 24, len >> 16, len >> 8, len};
    [avcc appendBytes:hdr length:4];
    [avcc appendData:nal];

    void *raw = malloc(avcc.length);
    if (raw == NULL) return;
    memcpy(raw, avcc.bytes, avcc.length);

    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, raw, avcc.length, kCFAllocatorMalloc,
        NULL, 0, avcc.length, 0, &block);
    if (st != kCMBlockBufferNoErr || block == NULL) {
        free(raw);
        return;
    }

    CMSampleBufferRef sample = NULL;
    size_t sampleSize = avcc.length;
    st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, self.fmtDesc,
                                   1, 0, NULL, 1, &sampleSize, &sample);
    CFRelease(block);
    if (st != noErr || sample == NULL) return;

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, YES);
    if (attachments) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        if (!isKey) {
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }
    }

    [self deliver:sample isKey:isKey];
    CFRelease(sample);
}

- (void)deliver:(CMSampleBufferRef)sample isKey:(BOOL)isKey {
    if (!self.renderingEnabled) return;

    // 视频层还没挂到视图上（首帧到达时常见）或尺寸为 0：
    // 此时渲染器不会接受数据，硬塞只会撑爆队列，直接丢弃并等下一个关键帧
    CALayer *layer = self.displayLayer;
    if (layer.superlayer == nil ||
        layer.bounds.size.width < 2 || layer.bounds.size.height < 2) {
        self.needResync = YES;
        return;
    }

    // 交给渲染队列（pushPending 内部会 CFRetain 持有）；
    // 队列满时会整体丢弃并重同步，保证参考链完整
    [self pushPending:sample];

    self.framesInWindow++;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSTimeInterval elapsed = now - self.windowStart;
    if (elapsed >= 1.0) {
        double fps = self.framesInWindow / elapsed;
        double kbps = (self.bytesInWindow * 8.0 / 1000.0) / elapsed;
        self.framesInWindow = 0;
        self.bytesInWindow = 0;
        self.windowStart = now;
        id<VideoStreamClientDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(videoClient:didUpdateFPS:bitrateKbps:)]) {
            [d videoClient:self didUpdateFPS:fps bitrateKbps:kbps];
        }
    }
}


#pragma mark - 看门狗

- (void)tick:(NSTimer *)t {
    if (!self.running) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.lastDataTime > 0 && now - self.lastDataTime > 6.0) {
        [self.task cancel];
        self.task = nil;
        [self.session invalidateAndCancel];
        self.session = nil;
        self.lastDataTime = now;
        self.online = NO;
        [self notify:@"画面停滞，重连中…" online:NO];
        [self reconnectSoon];
    }
}

@end
