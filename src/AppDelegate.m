#import <UIKit/UIKit.h>
#import "RootViewController.h"
#import "AppDelegate.h"
#import "DVLog.h"

NSString *const kDeskViewURLNotification = @"DeskViewOpenURLNotification";

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = [UIColor blackColor];
    self.window.rootViewController = [[RootViewController alloc] init];
    [self.window makeKeyAndVisible];

    // 看桌面时不要自动锁屏
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    DVLog(@"didFinishLaunching");
    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if (launchURL) {
        self.pendingURL = launchURL;
        // 等 RootViewController 起来后再派发
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:kDeskViewURLNotification
                                                                object:launchURL];
            self.pendingURL = nil;
        });
    }
    return YES;
}

// iOS 9+
- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    NSLog(@"[DeskView] openURL %@", url.absoluteString);
    [[NSNotificationCenter defaultCenter] postNotificationName:kDeskViewURLNotification object:url];
    return YES;
}

// 老接口兜底
- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
  sourceApplication:(NSString *)sourceApplication
         annotation:(id)annotation {
    return [self application:application openURL:url options:@{}];
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    [UIApplication sharedApplication].idleTimerDisabled = NO;
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    [UIApplication sharedApplication].idleTimerDisabled = YES;
}

@end
