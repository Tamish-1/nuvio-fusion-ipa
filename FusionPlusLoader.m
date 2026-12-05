#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@interface FusionPlusObjCBridge : NSObject
+ (void)bootstrap;
+ (Class)urlProtocolClass;
+ (void)handleOpenExtrasShortcut;
@end

static NSURLSessionConfiguration *(*orig_defaultSessionConfig)(id, SEL);
static NSURLSessionConfiguration *(*orig_ephemeralSessionConfig)(id, SEL);

static void fp_injectProtocol(NSURLSessionConfiguration *config) {
    if (!config) return;
    Class bridgeCls = NSClassFromString(@"FusionPlusBridge");
    if (!bridgeCls || ![bridgeCls respondsToSelector:@selector(urlProtocolClass)]) return;
    Class protoCls = [bridgeCls performSelector:@selector(urlProtocolClass)];
    if (!protoCls) return;

    NSMutableArray<Class> *protocols = [NSMutableArray arrayWithArray:config.protocolClasses ?: @[]];
    if (![protocols containsObject:protoCls]) {
        [protocols insertObject:protoCls atIndex:0];
        config.protocolClasses = protocols;
    }
}

static NSURLSessionConfiguration *fp_defaultSessionConfig(id self, SEL _cmd) {
    NSURLSessionConfiguration *cfg = orig_defaultSessionConfig(self, _cmd);
    fp_injectProtocol(cfg);
    return cfg;
}

static NSURLSessionConfiguration *fp_ephemeralSessionConfig(id self, SEL _cmd) {
    NSURLSessionConfiguration *cfg = orig_ephemeralSessionConfig(self, _cmd);
    fp_injectProtocol(cfg);
    return cfg;
}

@interface FusionPlusRemoteHook : NSObject
@end

@implementation FusionPlusRemoteHook

+ (void)installOnKeyWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                BOOL alreadyInstalled = NO;
                for (UIGestureRecognizer *gr in window.gestureRecognizers) {
                    if ([gr.name isEqualToString:@"FusionPlusPlayPauseLongPress"]) {
                        alreadyInstalled = YES;
                        break;
                    }
                }
                if (!alreadyInstalled) {
                    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
                        initWithTarget:self
                                action:@selector(handleLongPress:)];
                    lp.allowedPressTypes = @[@(UIPressTypePlayPause)];
                    lp.minimumPressDuration = 0.55;
                    lp.cancelsTouchesInView = NO;
                    lp.name = @"FusionPlusPlayPauseLongPress";
                    [window addGestureRecognizer:lp];
                }
            }
        }
    });
}

+ (void)handleLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    Class bridgeCls = NSClassFromString(@"FusionPlusBridge");
    if (bridgeCls && [bridgeCls respondsToSelector:@selector(handleOpenExtrasShortcut)]) {
        [bridgeCls performSelector:@selector(handleOpenExtrasShortcut)];
    }
}

@end

__attribute__((constructor))
static void FusionPlusDylibInit(void) {
    @autoreleasepool {
        Class configMeta = object_getClass([NSURLSessionConfiguration class]);
        Method mDefault = class_getInstanceMethod(configMeta, @selector(defaultSessionConfiguration));
        if (mDefault) {
            orig_defaultSessionConfig = (NSURLSessionConfiguration *(*)(id, SEL))method_getImplementation(mDefault);
            method_setImplementation(mDefault, (IMP)fp_defaultSessionConfig);
        }
        Method mEphemeral = class_getInstanceMethod(configMeta, @selector(ephemeralSessionConfiguration));
        if (mEphemeral) {
            orig_ephemeralSessionConfig = (NSURLSessionConfiguration *(*)(id, SEL))method_getImplementation(mEphemeral);
            method_setImplementation(mEphemeral, (IMP)fp_ephemeralSessionConfig);
        }

        // Also register globally for NSURLSession.shared
        Class bridgeCls = NSClassFromString(@"FusionPlusBridge");
        if (bridgeCls && [bridgeCls respondsToSelector:@selector(bootstrap)]) {
            [bridgeCls performSelector:@selector(bootstrap)];
        }

        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            [FusionPlusRemoteHook installOnKeyWindow];
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [FusionPlusRemoteHook installOnKeyWindow];
        });
    }
}
