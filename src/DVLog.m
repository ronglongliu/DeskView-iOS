#import "DVLog.h"

// Public build: keep diagnostics inside the app container.
void DVLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSLog(@"[DeskView] %@", msg);

    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
    });

    NSString *line = [NSString stringWithFormat:@"%@ [%d] %@\n",
                      [df stringFromDate:[NSDate date]], getpid(), msg];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/deskview.log"];
    @try {
        [[NSFileManager defaultManager]
            createDirectoryAtPath:[path stringByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:NULL];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh == nil) {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        } else {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) { }
}

NSString *DVLogPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/deskview.log"];
}
