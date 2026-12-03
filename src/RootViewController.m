#import "RootViewController.h"
#import "VideoStreamClient.h"
#import "AppDelegate.h"
#import "DVLog.h"

extern NSString *const kDeskViewURLNotification;

static NSString *const kServerURLKey = @"DeskViewServerURL";
static NSString *const kCodecKey     = @"DeskViewCodec";      // auto | hevc | h264
static NSString *const kMaxFPSKey    = @"DeskViewMaxFPS";     // 30 | 60
static NSString *const kRotationKey  = @"DeskViewRotation";
static NSString *const kDefaultServerURL = @"http://127.0.0.1:18088/stream";

@interface RootViewController () <VideoStreamClientDelegate>
@property (nonatomic, strong) VideoStreamClient *videoClient;
@property (nonatomic, strong) UIView *videoHost;

@property (nonatomic, strong) UIVisualEffectView *hudView;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *fpsLabel;
@property (nonatomic, strong) UILabel *hostLabel;
@property (nonatomic, strong) UIButton *gearButton;
@property (nonatomic, strong) UIButton *rotateButton;
@property (nonatomic, strong) NSTimer *hudTimer;

@property (nonatomic, strong) UIView *placeholder;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel *placeholderLabel;
@property (nonatomic, strong) UIButton *permissionButton;
@property (nonatomic, assign) BOOL permissionHintShown;

@property (nonatomic, copy) NSString *serverURL;
@property (nonatomic, copy) NSString *codecMode;
@property (nonatomic, copy) NSString *activeCodecName;
@property (nonatomic, assign) double maxFPS;
@property (nonatomic, assign) NSInteger qualityPreset;   // 0=流畅 1=高清 2=超清
@property (nonatomic, assign) CGFloat rotationDegrees;
@property (nonatomic, assign) CGSize videoSize;
@property (nonatomic, assign) BOOL hudVisible;
@property (nonatomic, assign) BOOL online;
@property (nonatomic, strong) NSString *statusText;
@property (nonatomic, assign) double fps;
@property (nonatomic, assign) double kbps;
@property (nonatomic, assign) CGSize lastLayoutBounds;
@end

@implementation RootViewController

#pragma mark - 状态栏（全屏沉浸）

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    DVLog(@"app launched, container=%@", NSHomeDirectory());

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    self.serverURL = [ud stringForKey:kServerURLKey];
    if (self.serverURL.length == 0) self.serverURL = kDefaultServerURL;

    self.codecMode = [ud stringForKey:kCodecKey];
    if (self.codecMode.length == 0) {
        self.codecMode = @"auto";
    }

    double savedFPS = [ud doubleForKey:kMaxFPSKey];
    self.maxFPS = (savedFPS >= 10.0) ? savedFPS : 30.0;
    self.qualityPreset = [ud integerForKey:@"DeskViewQuality"];
    if (self.qualityPreset < 0 || self.qualityPreset > 2) self.qualityPreset = 1;

    self.rotationDegrees = [ud doubleForKey:kRotationKey];
    if (isnan(self.rotationDegrees)) self.rotationDegrees = 0.0;
    self.rotationDegrees = fmod(self.rotationDegrees, 360.0);

    [self buildUI];
    [self startClient];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleOpenURLNotification:)
                                                 name:kDeskViewURLNotification
                                               object:nil];
    AppDelegate *ad = (AppDelegate *)[UIApplication sharedApplication].delegate;
    if (ad.pendingURL) {
        [self handleOpenURL:ad.pendingURL];
        ad.pendingURL = nil;
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - DeskView:// URL Scheme

- (void)handleOpenURLNotification:(NSNotification *)note {
    NSURL *url = note.object;
    if ([url isKindOfClass:[NSURL class]]) [self handleOpenURL:url];
}

/*
 支持：
   DeskView://                            仅打开 App
   DeskView://reconnect                   重连当前地址
   DeskView://set?url=http://ip:8088/stream   切换服务器
   DeskView://set?codec=hevc              切换解码格式（auto / hevc / h264）
   DeskView://<WINDOWS_PC_IP>:8088           按 host:port 切换
*/
- (void)handleOpenURL:(NSURL *)url {
    if (url == nil) return;
    NSString *host = url.host.lowercaseString ?: @"";
    NSString *target = nil;
    NSString *codec = nil;

    NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *item in comp.queryItems) {
        NSString *k = item.name.lowercaseString;
        if ([k isEqualToString:@"url"] || [k isEqualToString:@"server"] || [k isEqualToString:@"src"]) {
            target = item.value;
        } else if ([k isEqualToString:@"codec"] || [k isEqualToString:@"mode"]) {
            codec = item.value.lowercaseString;
        }
    }

    if ([host isEqualToString:@"reconnect"] || [host isEqualToString:@"reload"]) {
        [self restartClient];
        [self showHUD];
        return;
    }

    if (target.length == 0 && host.length > 0) {
        NSArray *builtin = @[@"open", @"set", @"show", @"home", @"deskview"];
        if (![builtin containsObject:host]) {
            target = url.port ? [NSString stringWithFormat:@"http://%@:%@", url.host, url.port]
                              : [NSString stringWithFormat:@"http://%@", url.host];
        }
    }

    if (codec.length > 0) {
        if ([codec isEqualToString:@"hevc"] || [codec isEqualToString:@"h265"]) {
            self.codecMode = @"hevc";
        } else if ([codec isEqualToString:@"h264"]) {
            self.codecMode = @"h264";
        } else {
            self.codecMode = @"auto";
        }
        [[NSUserDefaults standardUserDefaults] setObject:self.codecMode forKey:kCodecKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }

    if (target.length > 0) {
        NSString *u = [self normalizeURL:target];
        if (u.length > 0) {
            self.serverURL = u;
            [[NSUserDefaults standardUserDefaults] setObject:u forKey:kServerURLKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
            self.hostLabel.text = u;
            [self setPlaceholderText:@"正在连接桌面…" show:YES];
            [self startClient];
            return;
        }
    } else if (codec.length > 0) {
        [self restartClient];
        return;
    }

    [self showHUD];
}

#pragma mark - UI

- (void)buildUI {
    CGRect b = self.view.bounds;

    self.videoHost = [[UIView alloc] initWithFrame:b];
    self.videoHost.backgroundColor = [UIColor blackColor];
    self.videoHost.userInteractionEnabled = NO;
    [self.view addSubview:self.videoHost];

    self.hudView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    self.hudView.layer.cornerRadius = 19;
    self.hudView.layer.cornerCurve = kCACornerCurveContinuous;
    self.hudView.clipsToBounds = YES;
    self.hudView.alpha = 0.0;
    [self.view addSubview:self.hudView];

    self.statusDot = [[UIView alloc] initWithFrame:CGRectMake(14, 15, 9, 9)];
    self.statusDot.layer.cornerRadius = 4.5;
    self.statusDot.backgroundColor = [UIColor systemOrangeColor];
    [self.hudView.contentView addSubview:self.statusDot];

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(30, 6, 200, 27)];
    self.statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.statusLabel.textColor = [UIColor whiteColor];
    self.statusLabel.text = @"连接中…";
    [self.hudView.contentView addSubview:self.statusLabel];

    self.fpsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.fpsLabel.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    [self.hudView.contentView addSubview:self.fpsLabel];

    self.hostLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.hostLabel.font = [UIFont systemFontOfSize:11];
    self.hostLabel.textColor = [UIColor colorWithWhite:1 alpha:0.45];
    [self.view addSubview:self.hostLabel];
    self.hostLabel.text = self.serverURL;

    self.gearButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.gearButton setImage:[UIImage systemImageNamed:@"gearshape.fill"] forState:UIControlStateNormal];
    self.gearButton.tintColor = [UIColor colorWithWhite:1 alpha:0.9];
    self.gearButton.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.55];
    self.gearButton.layer.cornerRadius = 22;
    self.gearButton.layer.cornerCurve = kCACornerCurveContinuous;
    self.gearButton.alpha = 0.0;
    [self.gearButton addTarget:self action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.gearButton];

    self.rotateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.rotateButton setImage:[UIImage systemImageNamed:@"rotate.right.fill"] forState:UIControlStateNormal];
    self.rotateButton.tintColor = [UIColor colorWithWhite:1 alpha:0.9];
    self.rotateButton.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.55];
    self.rotateButton.layer.cornerRadius = 22;
    self.rotateButton.layer.cornerCurve = kCACornerCurveContinuous;
    self.rotateButton.alpha = 0.0;
    [self.rotateButton addTarget:self action:@selector(rotateScreen) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.rotateButton];

    self.placeholder = [[UIView alloc] initWithFrame:CGRectZero];
    self.placeholder.userInteractionEnabled = NO;
    [self.view addSubview:self.placeholder];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.color = [UIColor colorWithWhite:1 alpha:0.8];
    [self.placeholder addSubview:self.spinner];
    [self.spinner startAnimating];

    self.placeholderLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.placeholderLabel.textAlignment = NSTextAlignmentCenter;
    self.placeholderLabel.textColor = [UIColor colorWithWhite:1 alpha:0.75];
    self.placeholderLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.placeholderLabel.numberOfLines = 3;
    self.placeholderLabel.text = @"正在连接桌面…";
    [self.placeholder addSubview:self.placeholderLabel];

    self.permissionButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.permissionButton setTitle:@"  本地网络未授权 · 点此去设置  " forState:UIControlStateNormal];
    self.permissionButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    [self.permissionButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.permissionButton.backgroundColor = [UIColor colorWithRed:0.85 green:0.30 blue:0.25 alpha:0.95];
    self.permissionButton.layer.cornerRadius = 20;
    self.permissionButton.layer.cornerCurve = kCACornerCurveContinuous;
    self.permissionButton.hidden = YES;
    [self.permissionButton addTarget:self action:@selector(openLocalNetworkSettings)
                    forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.permissionButton];

    UITapGestureRecognizer *single = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSingleTap:)];
    [self.view addGestureRecognizer:single];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidEnterBackground:)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appWillEnterForeground:)
                                                 name:UIApplicationWillEnterForegroundNotification
                                               object:nil];

    [self showHUD];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) safe = self.view.safeAreaInsets;

    CGFloat top = MAX(safe.top, 12) + 4;
    CGSize hostSize = [self.hostLabel sizeThatFits:CGSizeMake(b.size.width - 40, 40)];

    NSString *codecTag = self.activeCodecName.length ? [NSString stringWithFormat:@"%@ · ", self.activeCodecName] : @"";
    NSString *fpsText = self.fps > 0.05
        ? [NSString stringWithFormat:@"%@%.0ffps · %.1fM", codecTag, self.fps, self.kbps / 1000.0]
        : @"—";
    self.statusLabel.text = self.statusText.length ? self.statusText : @"连接中…";
    [self.statusLabel sizeToFit];
    self.fpsLabel.text = fpsText;
    [self.fpsLabel sizeToFit];

    CGFloat pillW = 30 + self.statusLabel.bounds.size.width + 10 + self.fpsLabel.bounds.size.width + 16;
    self.hudView.frame = CGRectMake(MAX(safe.left, 10) + 2, top, pillW, 38);
    self.statusLabel.frame = CGRectMake(30, 0, self.statusLabel.bounds.size.width, 38);
    self.fpsLabel.frame = CGRectMake(CGRectGetMaxX(self.statusLabel.frame) + 10, 0,
                                     self.fpsLabel.bounds.size.width, 38);

    self.gearButton.frame = CGRectMake(b.size.width - safe.right - 56, top + 2, 44, 44);
    self.rotateButton.frame = CGRectMake(b.size.width - safe.right - 108, top + 2, 44, 44);
    self.hostLabel.frame = CGRectMake(MIN(safe.left + 14, b.size.width - hostSize.width - 24),
                                      b.size.height - safe.bottom - hostSize.height - 16,
                                      hostSize.width, hostSize.height);

    CGSize pbSize = [self.permissionButton sizeThatFits:CGSizeMake(b.size.width - 40, 60)];
    CGFloat pbW = MIN(pbSize.width + 28, b.size.width - 40);
    self.permissionButton.frame = CGRectMake((b.size.width - pbW) / 2,
                                             b.size.height - safe.bottom - 118, pbW, 40);

    self.placeholder.frame = CGRectMake(0, 0, b.size.width, 120);
    self.placeholder.center = CGPointMake(b.size.width / 2, b.size.height / 2 - 20);
    self.spinner.frame = CGRectMake(b.size.width / 2 - 18, 0, 36, 36);
    self.placeholderLabel.frame = CGRectMake(20, 48, b.size.width - 40, 44);

    self.lastLayoutBounds = b.size;
    [self layoutVideo];
}

#pragma mark - 视频层布局与旋转

- (void)layoutVideo {
    CGSize b = self.view.bounds.size;
    CGSize v = self.videoSize;
    self.videoHost.frame = self.view.bounds;
    if (v.width < 2 || v.height < 2) return;

    BOOL swapped = (fabs(fmod(self.rotationDegrees, 180.0)) > 1.0);
    CGSize vs = swapped ? CGSizeMake(v.height, v.width) : v;

    CGFloat scale = MIN(b.width / vs.width, b.height / vs.height);
    CGSize fit = CGSizeMake(floor(vs.width * scale), floor(vs.height * scale));
    CGRect f = CGRectMake((b.width - fit.width) / 2, (b.height - fit.height) / 2,
                          fit.width, fit.height);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CALayer *l = self.videoClient.displayLayer;
    l.anchorPoint = CGPointMake(0.5, 0.5);
    l.position = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
    l.bounds = swapped ? CGRectMake(0, 0, fit.height, fit.width)
                       : CGRectMake(0, 0, fit.width, fit.height);
    l.transform = CATransform3DMakeRotation(self.rotationDegrees * M_PI / 180.0, 0, 0, 1);
    [CATransaction commit];
}

- (void)rotateScreen {
    self.rotationDegrees = fmod(self.rotationDegrees + 90.0, 360.0);
    [[NSUserDefaults standardUserDefaults] setDouble:self.rotationDegrees forKey:kRotationKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [UIView animateWithDuration:0.25 animations:^{
        [self layoutVideo];
    }];
    [self showHUD];
}

- (void)attachVideoLayer {
    if (self.videoHost == nil) return;
    CALayer *l = self.videoClient.displayLayer;
    if (l.superlayer != self.videoHost.layer) {
        [l removeFromSuperlayer];
        [self.videoHost.layer addSublayer:l];
    }
    [self layoutVideo];
}

#pragma mark - HUD

- (void)handleSingleTap:(UITapGestureRecognizer *)g {
    if (self.hudVisible) [self hideHUD];
    else [self showHUD];
}

- (void)showHUD {
    self.hudVisible = YES;
    [UIView animateWithDuration:0.22 animations:^{
        self.hudView.alpha = 1.0;
        self.gearButton.alpha = 1.0;
        self.rotateButton.alpha = 1.0;
        self.hostLabel.alpha = 0.85;
    }];
    [self.hudTimer invalidate];
    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 target:self
                                                   selector:@selector(hudTimeout:)
                                                   userInfo:nil repeats:NO];
}

- (void)hideHUD {
    self.hudVisible = NO;
    [self.hudTimer invalidate];
    [UIView animateWithDuration:0.35 animations:^{
        self.hudView.alpha = 0.0;
        self.gearButton.alpha = 0.0;
        self.rotateButton.alpha = 0.0;
        self.hostLabel.alpha = 0.0;
    }];
}

- (void)hudTimeout:(NSTimer *)t {
    if (self.hudVisible) [self hideHUD];
}

#pragma mark - 菜单

- (NSString *)codecLabel {
    if ([self.codecMode isEqualToString:@"hevc"]) return @"HEVC (H.265)";
    if ([self.codecMode isEqualToString:@"h264"]) return @"H.264";
    NSString *cur = self.activeCodecName.length ? self.activeCodecName.uppercaseString : @"?";
    return [NSString stringWithFormat:@"自动 (当前 %@)", cur];
}

- (void)showMenu {
    [self showHUD];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil
                                                                   message:self.serverURL
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"修改服务器地址" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self editServer]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"编码格式：%@", [self codecLabel]]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self cycleCodec]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"画质：%@", [self qualityLabel]]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self cycleQuality]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重新连接" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self restartClient]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"说明与电脑端配置" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) { [self showAbout]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.gearButton;
    sheet.popoverPresentationController.sourceRect = self.gearButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)cycleCodec {
    NSString *next;
    if ([self.codecMode isEqualToString:@"auto"]) next = @"h264";
    else if ([self.codecMode isEqualToString:@"h264"]) next = @"hevc";
    else next = @"auto";

    self.codecMode = next;
    [[NSUserDefaults standardUserDefaults] setObject:next forKey:kCodecKey];
    [[NSUserDefaults standardUserDefaults] synchronize];

    if ([next isEqualToString:@"auto"]) {
        // 自动：只重连，跟随服务端
        [self restartClient];
        return;
    }

    // 明确指定 h264 / hevc：先让服务端切编码器，再重连
    [self setPlaceholderText:[NSString stringWithFormat:@"正在切换到 %@…", [next uppercaseString]] show:YES];
    __weak typeof(self) ws = self;
    [self.videoClient requestServerSwitchTo:next completion:^(BOOL ok, NSString *info) {
        __strong typeof(ws) self = ws;
        if (!self) return;
        if (ok) {
            // 等 ffmpeg 输出新流
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [self restartClient];
            });
        } else {
            UIAlertController *ac = [UIAlertController
                alertControllerWithTitle:@"服务端切换失败"
                                 message:[NSString stringWithFormat:
                                     @"%@\n\n电脑端可能不是新版 deskserver2.py（2.2+），\n请更新后用 --encoder 启动。", info]
                          preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"仍然重连" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) { [self restartClient]; }]];
            [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:ac animated:YES completion:nil];
        }
    }];
}

- (NSString *)qualityLabel {
    switch (self.qualityPreset) {
        case 0: return @"流畅 (4M / 30fps)";
        case 2: return @"超清 (16M / 30fps)";
        default: return @"高清 (8M / 30fps)";
    }
}

- (void)cycleQuality {
    self.qualityPreset = (self.qualityPreset + 1) % 3;
    [[NSUserDefaults standardUserDefaults] setInteger:self.qualityPreset forKey:@"DeskViewQuality"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    NSString *bitrate = @"8M";
    if (self.qualityPreset == 0) bitrate = @"4M";
    else if (self.qualityPreset == 2) bitrate = @"16M";

    NSString *enc = @"";
    if ([self.codecMode isEqualToString:@"hevc"]) enc = @"&encoder=hevc";
    else if ([self.codecMode isEqualToString:@"h264"]) enc = @"&encoder=h264";

    NSString *q = [NSString stringWithFormat:@"bitrate=%@&fps=30%@", bitrate, enc];
    [self setPlaceholderText:[NSString stringWithFormat:@"正在切换到 %@…", [self qualityLabel]] show:YES];
    __weak typeof(self) ws = self;
    [self.videoClient requestServerSwitchWithQuery:q completion:^(BOOL ok, NSString *info) {
        __strong typeof(ws) self = ws;
        if (!self) return;
        if (ok) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self restartClient]; });
        } else {
            [self setPlaceholderText:info show:YES];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self restartClient]; });
        }
    }];
}


- (void)editServer {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"服务器地址"
                                                               message:@"格式：http://IP:端口/stream"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.serverURL;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *u = [self normalizeURL:ac.textFields.firstObject.text];
        if (u.length == 0) return;
        self.serverURL = u;
        [[NSUserDefaults standardUserDefaults] setObject:u forKey:kServerURLKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
        self.hostLabel.text = u;
        [self setPlaceholderText:@"正在连接桌面…" show:YES];
        [self startClient];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (NSString *)normalizeURL:(NSString *)raw {
    NSString *u = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (u.length == 0) return nil;
    if (![u.lowercaseString hasPrefix:@"http://"] && ![u.lowercaseString hasPrefix:@"https://"]) {
        u = [@"http://" stringByAppendingString:u];
    }
    NSURL *url = [NSURL URLWithString:u];
    if (url == nil || url.host.length == 0) return nil;
    if (url.path.length <= 1) {
        u = [u stringByAppendingString:@"/stream"];
    }
    return u;
}

- (void)showAbout {
    NSString *msg = [NSString stringWithFormat:
        @"DeskView 2.1\n\n"
        @"【操作】\n"
        @"· 单指轻点：显示/隐藏按钮\n"
        @"· 右上角旋转按钮：画面旋转 90°\n\n"
        @"【电脑端所需配置】\n"
        @"1. Windows 10/11，安装 Python 3 与 ffmpeg（含 ddagrab）\n"
        @"2. 放行端口（默认 8088）防火墙\n"
        @"3. 启动指令（推荐 HEVC 30fps 更省带宽无花屏）：\n"
        @"   python deskserver2.py --port 8088 --fps 30 --bitrate 8M --encoder hevc\n"
        @"4. 兼容模式：--encoder h264\n"
        @"· 必须运行在桌面登录会话（双击启动批处理），SSH 远程启动无法抓屏\n\n"
        @"【当前连接】\n"
        @"解码：%@（上限 %.0f FPS）\n"
        @"地址：%@\n\n"
        @"画质：%@\n\n"
        @"【实时诊断】\n"
        @"收到 %.1f MB · 重连 %d 次\n"
        @"丢帧 %d · 重同步 %d · 缓冲溢出 %d\n"
        @"（溢出让画面短暂停一下再自愈，属正常保护）",
        self.activeCodecName.length ? self.activeCodecName : [self codecLabel],
        self.maxFPS,
        self.serverURL,
        [self qualityLabel],
        self.videoClient.totalBytesReceived / 1048576.0,
        self.videoClient.reconnectCount,
        self.videoClient.droppedCount,
        self.videoClient.resyncCount,
        self.videoClient.bufferOverflowCount];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"说明与电脑端配置" message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - 连接与前后台

- (void)setPlaceholderText:(NSString *)text show:(BOOL)show {
    self.placeholderLabel.text = text;
    self.placeholder.hidden = !show;
    if (show) [self.spinner startAnimating]; else [self.spinner stopAnimating];
}

- (void)startClient {
    [self.videoClient stop];
    [self.videoClient.displayLayer removeFromSuperlayer];
    self.videoClient = nil;

    self.online = NO;
    self.statusText = @"连接中…";
    self.fps = 0;
    self.kbps = 0;
    self.activeCodecName = @"";

    self.videoClient = [[VideoStreamClient alloc] init];
    self.videoClient.delegate = self;
    self.videoClient.codecMode = self.codecMode;
    self.videoClient.maxFPS = self.maxFPS;
    self.videoClient.url = [NSURL URLWithString:self.serverURL];
    [self attachVideoLayer];
    [self.videoClient start];

    DVLog(@"startClient codec=%@ maxFPS=%.0f url=%@", self.codecMode, self.maxFPS, self.serverURL);
    [self showHUD];
    [self.view setNeedsLayout];
}

- (void)restartClient {
    [self startClient];
    [self setPlaceholderText:@"正在连接桌面…" show:YES];
}

- (void)appDidEnterBackground:(NSNotification *)n {
    [self.videoClient updateRenderingEnabled:NO];
}

- (void)appWillEnterForeground:(NSNotification *)n {
    [self.videoClient updateRenderingEnabled:YES];
}

#pragma mark - VideoStreamClientDelegate

- (void)videoClient:(VideoStreamClient *)c didChangeStatus:(NSString *)text online:(BOOL)online {
    self.statusText = text;
    self.online = online;
    self.statusDot.backgroundColor = online ? [UIColor systemGreenColor] : [UIColor systemRedColor];
    if (!online) {
        self.videoSize = CGSizeZero;
        [UIView animateWithDuration:0.3 animations:^{
            self.hudView.alpha = 1.0;
            self.gearButton.alpha = 1.0;
            self.rotateButton.alpha = 1.0;
        }];
        self.hudVisible = YES;
        [self setPlaceholderText:[NSString stringWithFormat:@"%@\n%@", text, self.serverURL] show:YES];
    } else {
        self.permissionButton.hidden = YES;
        [self showHUD];
    }
    [self.view setNeedsLayout];
}

- (void)videoClient:(VideoStreamClient *)c didUpdateFPS:(double)fps bitrateKbps:(double)kbps {
    self.fps = fps;
    self.kbps = kbps;
    [self.view setNeedsLayout];
}

- (void)videoClient:(VideoStreamClient *)c didResizeTo:(CGSize)size codec:(NSString *)codec {
    self.videoSize = size;
    self.activeCodecName = codec;
    [self attachVideoLayer];
    [self setPlaceholderText:@"" show:NO];
    [self.view setNeedsLayout];
}

- (void)videoClientNeedsLocalNetworkPermission:(VideoStreamClient *)c {
    self.permissionButton.hidden = NO;
    [self.view bringSubviewToFront:self.permissionButton];
    if (!self.permissionHintShown) {
        self.permissionHintShown = YES;
        [self setPlaceholderText:@"本地网络未授权\n请在 设置 → 隐私与安全性 → 本地网络 中打开 DeskView" show:YES];
    }
}

- (void)openLocalNetworkSettings {
    NSArray *urls = @[
        @"App-Prefs:root=Privacy&path=LOCAL_NETWORK",
        @"App-Prefs:root=WIFI",
        UIApplicationOpenSettingsURLString,
    ];
    for (NSString *s in urls) {
        NSURL *u = [NSURL URLWithString:s];
        if (u && [[UIApplication sharedApplication] canOpenURL:u]) {
            [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
            return;
        }
    }
}

@end
