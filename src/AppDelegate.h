#import <UIKit/UIKit.h>

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
// 冷启动时通过 URL 打开，暂存给 RootViewController 取用
@property (nonatomic, strong) NSURL *pendingURL;
@end
