// macOS 15.4부터 MediaRemote(지금 재생 정보)는 Apple 서명 프로세스만 읽을 수 있다.
// 그래서 /usr/bin/perl이 이 라이브러리를 불러 대신 읽고, 바뀔 때마다 JSON 한 줄을 표준 출력으로 낸다.
// AppBar는 이 프로세스를 띄워 두고 줄을 읽는다. 명령(재생/다음 등)은 표준 입력 한 줄로 받는다.
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <math.h>

typedef void (*GetInfoFn)(dispatch_queue_t, void (^)(NSDictionary *));
typedef void (*GetPlayingFn)(dispatch_queue_t, void (^)(BOOL));
typedef void (*GetClientFn)(dispatch_queue_t, void (^)(id));
typedef void (*RegisterFn)(dispatch_queue_t);
typedef Boolean (*SendFn)(int, NSDictionary *);
typedef NSString *(*BundleFn)(id);
typedef void (*SetElapsedFn)(double);
static SetElapsedFn setElapsed;
typedef NSString *(*ParentFn)(id);

static GetInfoFn getInfo; static GetPlayingFn getPlaying; static SendFn sendCmd;
static GetClientFn getClient; static BundleFn clientBundle; static ParentFn clientParent;
static NSString *lastArtHash = @"";
static NSString *lastLine = @"";

static void emit(void) {
    getInfo(dispatch_get_main_queue(), ^(NSDictionary *info) {
        getPlaying(dispatch_get_main_queue(), ^(BOOL playing) {
            void (^finish)(NSString *) = ^(NSString *bundle) {
                NSMutableDictionary *o = [NSMutableDictionary dictionary];
                o[@"playing"] = @(playing);
                o[@"bundle"] = bundle ?: @"";
                NSDictionary *keys = @{ @"title": @"kMRMediaRemoteNowPlayingInfoTitle",
                                        @"artist": @"kMRMediaRemoteNowPlayingInfoArtist",
                                        @"album": @"kMRMediaRemoteNowPlayingInfoAlbum",
                                        @"duration": @"kMRMediaRemoteNowPlayingInfoDuration",
                                        @"elapsed": @"kMRMediaRemoteNowPlayingInfoElapsedTime",
                                        @"rate": @"kMRMediaRemoteNowPlayingInfoPlaybackRate" };
                // 라이브 스트림 등은 길이·위치에 NaN·무한대를 줄 때가 있다. 그대로 JSON에 넣으면 예외로 도우미가 죽으니 뺀다.
                for (NSString *k in keys) {
                    id v = info[keys[k]];
                    if ([v isKindOfClass:[NSNumber class]] && !isfinite([(NSNumber *)v doubleValue])) continue;
                    if (v) o[k] = v;
                }
                id ts = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
                if ([ts isKindOfClass:[NSDate class]]) o[@"timestamp"] = @([(NSDate *)ts timeIntervalSince1970]);
                NSData *art = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                NSString *hash = @"";
                if ([art isKindOfClass:[NSData class]] && art.length) {
                    unsigned char d[CC_MD5_DIGEST_LENGTH]; CC_MD5(art.bytes, (CC_LONG)art.length, d);
                    hash = [NSString stringWithFormat:@"%02x%02x%02x%02x%02x%02x%02x%02x", d[0],d[1],d[2],d[3],d[4],d[5],d[6],d[7]];
                }
                o[@"artHash"] = hash;
                // 아트는 바뀔 때만 실어 보낸다(수십 KB)
                NSMutableDictionary *probe = [o mutableCopy]; [probe removeObjectForKey:@"elapsed"]; [probe removeObjectForKey:@"timestamp"];
                if (![hash isEqualToString:lastArtHash] && art.length) o[@"art"] = [art base64EncodedStringWithOptions:0];
                lastArtHash = hash;
                if (![NSJSONSerialization isValidJSONObject:o]) return;
                NSData *j = nil;
                @try { j = [NSJSONSerialization dataWithJSONObject:o options:0 error:nil]; } @catch (NSException *e) { return; }
                if (!j) return;
                NSString *line = [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding];
                NSData *pj = nil;
                @try { pj = [NSJSONSerialization dataWithJSONObject:probe options:NSJSONWritingSortedKeys error:nil]; } @catch (NSException *e) { return; }
                NSString *probeLine = [[NSString alloc] initWithData:pj encoding:NSUTF8StringEncoding];
                if ([probeLine isEqualToString:lastLine] && !o[@"art"]) return;
                lastLine = probeLine;
                fprintf(stdout, "%s\n", line.UTF8String); fflush(stdout);
            };
            if (getClient && clientBundle) {
                getClient(dispatch_get_main_queue(), ^(id client) {
                    NSString *b = client ? clientBundle(client) : nil;
                    if (client && clientParent) { NSString *p = clientParent(client); if (p.length) b = p; }
                    finish(b);
                });
            } else finish(nil);
        });
    });
}

void appbar_nowplaying_run(void *a, void *b) {
    void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (!h) { fprintf(stdout, "{\"error\":\"dlopen\"}\n"); fflush(stdout); exit(1); }
    getInfo = dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
    getPlaying = dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    getClient = dlsym(h, "MRMediaRemoteGetNowPlayingClient");
    clientBundle = dlsym(h, "MRNowPlayingClientGetBundleIdentifier");
    clientParent = dlsym(h, "MRNowPlayingClientGetParentAppBundleIdentifier");
    sendCmd = dlsym(h, "MRMediaRemoteSendCommand");
    setElapsed = dlsym(h, "MRMediaRemoteSetElapsedTime");
    RegisterFn reg = dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
    if (reg) reg(dispatch_get_main_queue());
    for (NSString *n in @[@"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
                          @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
                          @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification"]) {
        [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *x) { emit(); }];
    }
    // 부모(AppBar)가 죽으면 같이 끝낸다. 표준 입력: play|pause|toggle|next|prev|seek <초>|refresh
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        char buf[64];
        while (fgets(buf, sizeof buf, stdin)) {
            NSString *c = [[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            int code = [c isEqualToString:@"play"] ? 0 : [c isEqualToString:@"pause"] ? 1 : [c isEqualToString:@"toggle"] ? 2
                     : [c isEqualToString:@"next"] ? 4 : [c isEqualToString:@"prev"] ? 5 : -1;
            if (code >= 0 && sendCmd) dispatch_async(dispatch_get_main_queue(), ^{ sendCmd(code, nil); });
            if ([c hasPrefix:@"seek "] && setElapsed) {
                double t = [[c substringFromIndex:5] doubleValue];
                dispatch_async(dispatch_get_main_queue(), ^{ setElapsed(t); });
            }
            if ([c isEqualToString:@"refresh"]) dispatch_async(dispatch_get_main_queue(), ^{ lastLine = @""; emit(); });
        }
        exit(0);
    });
    emit();
    [NSTimer scheduledTimerWithTimeInterval:5 repeats:YES block:^(NSTimer *t) { emit(); }];
    [[NSRunLoop mainRunLoop] run];
}
