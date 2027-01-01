// Objective-C port of engine/dm/ios/Sources/DiscordGateway.swift for Windows-built iOS apps.
//
// dm/host/hle_discord.c calls dm_discord_ios_start/set_status/stop/has_token on iOS. On a Mac
// those symbols come from DiscordGateway.swift compiled by Xcode; the Windows source builder has
// no Swift compiler (it replaces Launcher.swift with Launcher.m), so this file provides the same
// Gateway client and the login sheet in Objective-C.
#import "DiscordGateway.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

static NSString *const kDiscordApplicationId = @"1249119754522857616";
static NSString *const kDiscordExternalAssetFallbackAppId = @"962990036020756480";

static void nspb_discord_fetch_profile(NSString *token, void (^completion)(NSString *username));

static void nspb_discord_log(NSString *message) {
    fprintf(stderr, "[discord-gateway] %s\n", message.UTF8String);
}

static NSString *nspb_discord_normalize_proxy_asset(NSString *raw) {
    if (![raw isKindOfClass:NSString.class]) return nil;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return nil;
    if ([trimmed hasPrefix:@"mp:"]) return trimmed;
    if ([trimmed hasPrefix:@"external/"] || [trimmed hasPrefix:@"attachments/"])
        return [@"mp:" stringByAppendingString:trimmed];
    if ([trimmed hasPrefix:@"http://"] || [trimmed hasPrefix:@"https://"]) return nil;
    return [@"mp:" stringByAppendingString:trimmed];
}

@interface NSDiscordGateway : NSObject <NSURLSessionWebSocketDelegate>
+ (instancetype)shared;
- (void)startGame:(NSString *)gameName gameId:(NSString *)gameId;
- (void)updateStatus:(NSString *)desc;
- (void)stop;
- (BOOL)hasToken;
@end

@implementation NSDiscordGateway {
    dispatch_queue_t _queue;
    NSURLSession *_session;
    NSURLSessionWebSocketTask *_task;
    dispatch_source_t _heartbeat;
    BOOL _hasSequence;
    NSInteger _sequence;
    NSString *_activeToken;
    NSString *_gameName;
    NSString *_gameId;
    NSString *_currentDesc;
    NSString *_resolvedLargeImage;
    NSInteger _startTime;
    BOOL _identified;
}

+ (instancetype)shared {
    static NSDiscordGateway *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [NSDiscordGateway new]; });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.nxnative.discord.gateway", DISPATCH_QUEUE_SERIAL);
        _gameName = @"";
        _gameId = @"";
        _currentDesc = @"";
    }
    return self;
}

- (BOOL)hasToken {
    NSString *token = [NSUserDefaults.standardUserDefaults stringForKey:@"discord_token"];
    return token.length > 0;
}

- (void)startGame:(NSString *)gameName gameId:(NSString *)gameId {
    NSString *token = [NSUserDefaults.standardUserDefaults stringForKey:@"discord_token"];
    if (!token.length) return;
    dispatch_async(_queue, ^{
        self->_gameName = [gameName copy] ?: @"";
        self->_gameId = [gameId copy] ?: @"";
        self->_currentDesc = @"";
        self->_startTime = (NSInteger)[NSDate date].timeIntervalSince1970;
        self->_activeToken = [token copy];

        NSString *cleanId = [self->_gameId stringByTrimmingCharactersInSet:
                             NSCharacterSet.whitespaceAndNewlineCharacterSet].uppercaseString;
        NSString *rawImage = [self defaultImageURLForId:cleanId];
        BOOL external = [rawImage hasPrefix:@"http://"] || [rawImage hasPrefix:@"https://"];
        if (!external) {
            if ([rawImage hasPrefix:@"external/"] || [rawImage hasPrefix:@"attachments/"])
                self->_resolvedLargeImage = [@"mp:" stringByAppendingString:rawImage];
            else
                self->_resolvedLargeImage = rawImage;
        } else {
            self->_resolvedLargeImage = nil;
            NSString *cacheKey = [@"discord_mp_asset_" stringByAppendingString:cleanId];
            NSDictionary *cached = [NSUserDefaults.standardUserDefaults dictionaryForKey:cacheKey];
            NSString *cachedAsset = [cached isKindOfClass:NSDictionary.class] ? cached[@"asset"] : nil;
            NSString *cachedURL = [cached isKindOfClass:NSDictionary.class] ? cached[@"url"] : nil;
            if (cleanId.length && [cachedURL isEqualToString:rawImage] &&
                [cachedAsset isKindOfClass:NSString.class] && [cachedAsset hasPrefix:@"mp:"]) {
                self->_resolvedLargeImage = cachedAsset;
            } else if (cleanId.length) {
                [self resolveExternalAssetWithToken:token imageURL:rawImage titleId:cleanId];
            }
        }
        [self connectWithToken:token];
    });
}

- (NSString *)defaultImageURLForId:(NSString *)cleanId {
    const char *env = getenv("DM_DISCORD_IMAGE");
    if (env && *env) return [NSString stringWithUTF8String:env];
    NSString *custom = NSProcessInfo.processInfo.environment[@"DM_DISCORD_IMAGE"];
    if (custom.length) return custom;
    return [NSString stringWithFormat:
            @"https://raw.githubusercontent.com/n1cknam3l3ss/nxnative/main/dm/games/%@/icon.jpg",
            cleanId ?: @""];
}

- (void)finishResolvedAsset:(NSString *)asset imageURL:(NSString *)imageURL titleId:(NSString *)titleId {
    nspb_discord_log([NSString stringWithFormat:@"using media proxy asset: %@", asset]);
    NSDictionary *cache = @{@"url": imageURL ?: @"", @"asset": asset ?: @""};
    [NSUserDefaults.standardUserDefaults setObject:cache
                                            forKey:[@"discord_mp_asset_" stringByAppendingString:titleId ?: @""]];
    dispatch_async(_queue, ^{
        if (![self->_activeToken length]) return;
        self->_resolvedLargeImage = [asset copy];
        if (self->_identified) [self sendPresenceUpdate];
    });
}

- (void)resolveExternalAssetWithToken:(NSString *)token imageURL:(NSString *)imageURL titleId:(NSString *)titleId {
    [self requestDiscordExternalAssetWithAppId:kDiscordApplicationId token:token imageURL:imageURL
                                    completion:^(NSString *resolved) {
        if (resolved.length) {
            [self finishResolvedAsset:resolved imageURL:imageURL titleId:titleId];
            return;
        }
        [self requestDiscordExternalAssetWithAppId:kDiscordExternalAssetFallbackAppId token:token
                                         imageURL:imageURL completion:^(NSString *fallback) {
            if (fallback.length) {
                [self finishResolvedAsset:fallback imageURL:imageURL titleId:titleId];
                return;
            }
            [self requestKizzyProxyAssetWithImageURL:imageURL completion:^(NSString *proxied) {
                if (proxied.length) [self finishResolvedAsset:proxied imageURL:imageURL titleId:titleId];
            }];
        }];
    }];
}

- (void)requestDiscordExternalAssetWithAppId:(NSString *)appId token:(NSString *)token
                                    imageURL:(NSString *)imageURL
                                  completion:(void (^)(NSString *resolved))completion {
    NSString *urlString = [NSString stringWithFormat:
                           @"https://discord.com/api/v10/applications/%@/external-assets", appId];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) { completion(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:token forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSDictionary *body = @{@"urls": @[imageURL ?: @""]};
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:req
                                  completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        if (error || !http || http.statusCode < 200 || http.statusCode >= 300 || !data) {
            if (http) nspb_discord_log([NSString stringWithFormat:@"external-assets (%@) HTTP %ld",
                                        appId, (long)http.statusCode]);
            completion(nil);
            return;
        }
        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSString *rawPath = nil;
        if ([root isKindOfClass:NSArray.class] && [(NSArray *)root count]) {
            id first = [(NSArray *)root firstObject];
            if ([first isKindOfClass:NSDictionary.class]) {
                NSDictionary *d = first;
                rawPath = [d[@"external_asset_path"] isKindOfClass:NSString.class]
                    ? d[@"external_asset_path"] : d[@"external_asset_url"];
                if (![rawPath isKindOfClass:NSString.class]) rawPath = nil;
            }
        } else if ([root isKindOfClass:NSDictionary.class]) {
            NSDictionary *d = root;
            NSArray *assets = [d[@"assets"] isKindOfClass:NSArray.class] ? d[@"assets"] : nil;
            if (assets.count && [assets.firstObject isKindOfClass:NSDictionary.class]) {
                NSDictionary *first = assets.firstObject;
                rawPath = [first[@"external_asset_path"] isKindOfClass:NSString.class]
                    ? first[@"external_asset_path"] : first[@"external_asset_url"];
            } else {
                rawPath = [d[@"external_asset_path"] isKindOfClass:NSString.class]
                    ? d[@"external_asset_path"] : d[@"external_asset_url"];
            }
            if (![rawPath isKindOfClass:NSString.class]) rawPath = nil;
        }
        completion(nspb_discord_normalize_proxy_asset(rawPath));
    }] resume];
}

- (void)requestKizzyProxyAssetWithImageURL:(NSString *)imageURL
                                completion:(void (^)(NSString *resolved))completion {
    NSURLComponents *comps = [NSURLComponents componentsWithString:@"https://kizzy-api.cjjdxhdjd.workers.dev/image"];
    comps.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:imageURL ?: @""]];
    NSURL *url = comps.URL;
    if (!url) { completion(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10;
    [[NSURLSession.sharedSession dataTaskWithRequest:req
                                  completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        if (error || !http || http.statusCode < 200 || http.statusCode >= 300 || !data) {
            completion(nil);
            return;
        }
        id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        id rawId = [root isKindOfClass:NSDictionary.class] ? root[@"id"] : nil;
        completion(nspb_discord_normalize_proxy_asset([rawId isKindOfClass:NSString.class] ? rawId : nil));
    }] resume];
}

- (void)connectWithToken:(NSString *)token {
    [self stopLocked];
    if (!token.length) return;
    _activeToken = [token copy];
    NSURL *url = [NSURL URLWithString:@"wss://gateway.discord.gg/?v=10&encoding=json"];
    if (!url) return;
    NSOperationQueue *dq = [NSOperationQueue new];
    dq.underlyingQueue = _queue;
    dq.maxConcurrentOperationCount = 1;
    _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration
                                             delegate:self delegateQueue:dq];
    _task = [_session webSocketTaskWithURL:url];
    [_task resume];
    [self receiveNextWithToken:token];
}

- (void)receiveNextWithToken:(NSString *)token {
    NSURLSessionWebSocketTask *task = _task;
    if (!task) return;
    __weak NSDiscordGateway *weakSelf = self;
    [task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
        NSDiscordGateway *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error) {
            nspb_discord_log([NSString stringWithFormat:@"connection error: %@",
                              error.localizedDescription ?: @"unknown"]);
            [strongSelf reconnectWithToken:token];
            return;
        }
        NSString *text = nil;
        if (message.type == NSURLSessionWebSocketMessageTypeString) text = message.string;
        else if (message.data) text = [[NSString alloc] initWithData:message.data encoding:NSUTF8StringEncoding];
        if (text.length) [strongSelf handleGatewayPayload:text token:token];
        if (strongSelf->_task == task) [strongSelf receiveNextWithToken:token];
    }];
}

- (void)handleGatewayPayload:(NSString *)text token:(NSString *)token {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    id root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![root isKindOfClass:NSDictionary.class]) return;
    NSDictionary *json = root;
    NSNumber *opNum = [json[@"op"] isKindOfClass:NSNumber.class] ? json[@"op"] : nil;
    if (!opNum) return;
    NSNumber *seqNum = [json[@"s"] isKindOfClass:NSNumber.class] ? json[@"s"] : nil;
    if (seqNum) {
        _sequence = seqNum.integerValue;
        _hasSequence = YES;
    }
    switch (opNum.integerValue) {
        case 10: {
            NSDictionary *d = [json[@"d"] isKindOfClass:NSDictionary.class] ? json[@"d"] : nil;
            NSNumber *intervalMs = [d[@"heartbeat_interval"] isKindOfClass:NSNumber.class]
                ? d[@"heartbeat_interval"] : nil;
            if (intervalMs) {
                [self startHeartbeatWithInterval:intervalMs.doubleValue / 1000.0];
                [self sendIdentifyWithToken:token];
            }
            break;
        }
        case 1:
            [self sendHeartbeat];
            break;
        case 7:
        case 9:
            [self reconnectWithToken:token];
            break;
        case 0: {
            NSString *type = [json[@"t"] isKindOfClass:NSString.class] ? json[@"t"] : nil;
            if ([type isEqualToString:@"READY"]) {
                _identified = YES;
                [self sendPresenceUpdate];
            }
            break;
        }
        default:
            break;
    }
}

- (void)startHeartbeatWithInterval:(NSTimeInterval)interval {
    if (_heartbeat) {
        dispatch_source_cancel(_heartbeat);
        _heartbeat = nil;
    }
    if (interval <= 0) interval = 41.25;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    uint64_t nanos = (uint64_t)(interval * NSEC_PER_SEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)nanos), nanos, (uint64_t)(0.1 * NSEC_PER_SEC));
    __weak NSDiscordGateway *weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{ [weakSelf sendHeartbeat]; });
    _heartbeat = timer;
    dispatch_resume(timer);
}

- (void)sendHeartbeat {
    id seq = _hasSequence ? @(_sequence) : [NSNull null];
    [self sendJSON:@{@"op": @1, @"d": seq}];
}

- (NSDictionary *)buildActivity {
    NSString *name = _gameName.length ? _gameName : @"Nintendo Switch";
    NSMutableDictionary *act = [@{
        @"name": name,
        @"type": @0,
        @"application_id": kDiscordApplicationId,
        @"timestamps": @{@"start": @((long long)_startTime * 1000LL)}
    } mutableCopy];
    if (_currentDesc.length) act[@"details"] = _currentDesc;
    NSString *cleanId = [_gameId stringByTrimmingCharactersInSet:
                         NSCharacterSet.whitespaceAndNewlineCharacterSet].uppercaseString;
    if (cleanId.length) act[@"state"] = cleanId;
    if (_resolvedLargeImage.length)
        act[@"assets"] = @{@"large_image": _resolvedLargeImage, @"large_text": name};
    return act;
}

- (void)sendIdentifyWithToken:(NSString *)token {
    NSDictionary *presence = @{
        @"status": @"online",
        @"since": @0,
        @"activities": @[[self buildActivity]],
        @"afk": @NO
    };
    NSDictionary *payload = @{
        @"op": @2,
        @"d": @{
            @"token": token ?: @"",
            @"capabilities": @16381,
            @"properties": @{
                @"os": @"iOS",
                @"browser": @"Discord iOS",
                @"device": @"iPhone15,3"
            },
            @"presence": presence
        }
    };
    [self sendJSON:payload];
}

- (void)updateStatus:(NSString *)desc {
    dispatch_async(_queue, ^{
        self->_currentDesc = [desc copy] ?: @"";
        if (self->_identified) [self sendPresenceUpdate];
    });
}

- (void)sendPresenceUpdate {
    NSDictionary *payload = @{
        @"op": @3,
        @"d": @{
            @"since": @0,
            @"activities": @[[self buildActivity]],
            @"status": @"online",
            @"afk": @NO
        }
    };
    [self sendJSON:payload];
}

- (void)sendJSON:(NSDictionary *)dict {
    NSURLSessionWebSocketTask *task = _task;
    if (!task) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    NSString *str = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!str) return;
    NSURLSessionWebSocketMessage *message = [[NSURLSessionWebSocketMessage alloc] initWithString:str];
    [task sendMessage:message completionHandler:^(NSError *error) {
        if (error) nspb_discord_log([NSString stringWithFormat:@"send error: %@",
                                     error.localizedDescription ?: @"unknown"]);
    }];
}

- (void)stop {
    dispatch_async(_queue, ^{
        self->_activeToken = @"";
        [self stopLocked];
    });
}

- (void)stopLocked {
    if (_identified) {
        [self sendJSON:@{
            @"op": @3,
            @"d": @{
                @"since": @0,
                @"activities": @[],
                @"status": @"online",
                @"afk": @NO
            }
        }];
    }
    if (_heartbeat) {
        dispatch_source_cancel(_heartbeat);
        _heartbeat = nil;
    }
    if (_task) [_task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
    _task = nil;
    if (_session) [_session invalidateAndCancel];
    _session = nil;
    _identified = NO;
}

- (void)reconnectWithToken:(NSString *)token {
    [self stopLocked];
    if (!token.length) return;
    __weak NSDiscordGateway *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), _queue, ^{
        NSDiscordGateway *strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf->_activeToken isEqualToString:token]) return;
        [strongSelf connectWithToken:token];
    });
}
@end

static void nspb_discord_fetch_profile(NSString *token, void (^completion)(NSString *username)) {
    NSURL *url = [NSURL URLWithString:@"https://discord.com/api/v9/users/@me"];
    if (!url) { if (completion) completion(nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setValue:token ?: @"" forHTTPHeaderField:@"Authorization"];
    [req setValue:@"Discord iOS" forHTTPHeaderField:@"User-Agent"];
    [[NSURLSession.sharedSession dataTaskWithRequest:req
                                  completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSString *username = nil;
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if ([json isKindOfClass:NSDictionary.class]) {
            id globalName = json[@"global_name"];
            id plain = json[@"username"];
            if ([globalName isKindOfClass:NSString.class] && [globalName length]) username = globalName;
            else if ([plain isKindOfClass:NSString.class] && [plain length]) username = plain;
        }
        if (completion) completion(username);
    }] resume];
}

void nspb_discord_fetch_username(NSString *token, void (^completion)(NSString *username)) {
    nspb_discord_fetch_profile(token, ^(NSString *username) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(username); });
    });
}

#pragma mark - Web login sheet

@interface NspbDiscordScriptProxy : NSObject <WKScriptMessageHandler>
@property (weak) id<WKScriptMessageHandler> target;
@end
@implementation NspbDiscordScriptProxy
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.target userContentController:controller didReceiveScriptMessage:message];
}
@end

@interface NspbDiscordLoginVC : UIViewController <WKNavigationDelegate, WKScriptMessageHandler>
@property (strong) WKWebView *webView;
@property (strong) UILabel *loadingLabel;
@property (strong) NspbDiscordScriptProxy *scriptProxy;
@property (copy) void (^onFinished)(void);
@property (assign) BOOL handled;
@end

@implementation NspbDiscordLoginVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    WKUserContentController *content = [WKUserContentController new];
    self.scriptProxy = [NspbDiscordScriptProxy new];
    self.scriptProxy.target = self;
    [content addScriptMessageHandler:self.scriptProxy name:@"discordAuth"];
    NSString *script = @""
        "(function() {\n"
        "  function checkToken(val) {\n"
        "    if (typeof val === 'string' && val.length > 30 && val.indexOf('Bot ') !== 0 && val.indexOf('.') !== -1) {\n"
        "      window.webkit.messageHandlers.discordAuth.postMessage(val);\n"
        "    }\n"
        "  }\n"
        "  var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;\n"
        "  XMLHttpRequest.prototype.setRequestHeader = function(h, v) {\n"
        "    if (h && h.toLowerCase() === 'authorization') checkToken(v);\n"
        "    return origSetHeader.apply(this, arguments);\n"
        "  };\n"
        "  var origFetch = window.fetch;\n"
        "  window.fetch = function() {\n"
        "    var args = arguments;\n"
        "    if (args[1] && args[1].headers) {\n"
        "      var h = args[1].headers;\n"
        "      var auth = h['Authorization'] || h['authorization'];\n"
        "      if (auth) checkToken(auth);\n"
        "    }\n"
        "    return origFetch.apply(this, args).then(function(res) {\n"
        "      if (res && res.url) {\n"
        "        if (res.url.indexOf('/api/v9/auth/login') !== -1 || res.url.indexOf('/api/v9/auth/mfa') !== -1) {\n"
        "          try {\n"
        "            res.clone().json().then(function(data) {\n"
        "              if (data && data.token) checkToken(data.token);\n"
        "            });\n"
        "          } catch(e) {}\n"
        "        }\n"
        "      }\n"
        "      return res;\n"
        "    });\n"
        "  };\n"
        "  var tokenFound = false;\n"
        "  function pollWebpack() {\n"
        "    if (tokenFound) return;\n"
        "    try {\n"
        "      if (window.webpackChunkdiscord_app) {\n"
        "        var m = [];\n"
        "        window.webpackChunkdiscord_app.push([['__probe__'], {}, function(e) {\n"
        "          for (var c in e.c) m.push(e.c[c]);\n"
        "        }]);\n"
        "        for (var i = 0; i < m.length; i++) {\n"
        "          var exp = m[i] && m[i].exports;\n"
        "          if (exp && exp.default && typeof exp.default.getToken === 'function') {\n"
        "            var t = exp.default.getToken();\n"
        "            if (t) { tokenFound = true; checkToken(t); return; }\n"
        "          }\n"
        "        }\n"
        "      }\n"
        "    } catch(e) {}\n"
        "    setTimeout(pollWebpack, 1000);\n"
        "  }\n"
        "  setTimeout(pollWebpack, 1500);\n"
        "})();\n";
    [content addUserScript:[[WKUserScript alloc] initWithSource:script
                                                   injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                forMainFrameOnly:NO]];
    WKWebViewConfiguration *config = [WKWebViewConfiguration new];
    config.userContentController = content;
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.customUserAgent = @"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.webView];
    self.loadingLabel = [UILabel new];
    self.loadingLabel.text = @"Connecting to Discord...";
    self.loadingLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.loadingLabel.textColor = UIColor.secondaryLabelColor;
    self.loadingLabel.textAlignment = NSTextAlignmentCenter;
    self.loadingLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.loadingLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.webView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.loadingLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.loadingLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]
    ]];
    NSURL *url = [NSURL URLWithString:@"https://discord.com/login"];
    if (url) [self.webView loadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:@"discordAuth"]) return;
    if (![message.body isKindOfClass:NSString.class]) return;
    NSString *token = [(NSString *)message.body
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (token.length <= 30 || self.handled) return;
    self.handled = YES;
    __weak NspbDiscordLoginVC *weakSelf = self;
    nspb_discord_fetch_profile(token, ^(NSString *username) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NspbDiscordLoginVC *me = weakSelf;
            if (!me) return;
            [NSUserDefaults.standardUserDefaults setObject:token forKey:@"discord_token"];
            [NSUserDefaults.standardUserDefaults setObject:(username.length ? username : @"User")
                                                    forKey:@"discord_username"];
            [me dismissViewControllerAnimated:YES completion:^{ if (me.onFinished) me.onFinished(); }];
        });
    });
}

- (void)cancelLogin:(id)sender {
    (void)sender;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    self.loadingLabel.hidden = YES;
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    self.loadingLabel.hidden = YES;
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    self.loadingLabel.hidden = YES;
}
@end

void nspb_discord_present_login(UIViewController *presenter, void (^onFinished)(void)) {
    if (!presenter) return;
    NspbDiscordLoginVC *vc = [NspbDiscordLoginVC new];
    vc.onFinished = onFinished;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    vc.navigationItem.title = @"Discord Login";
    vc.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:vc
                                                      action:@selector(cancelLogin:)];
    [presenter presentViewController:nav animated:YES completion:nil];
}

// C entry points called by dm/host/hle_discord.c on iOS (replacing DiscordGateway.swift's
// @_cdecl exports on the Windows build).
void dm_discord_ios_start(const char *name, const char *id) {
    NSString *gameName = name ? [NSString stringWithUTF8String:name] : @"";
    NSString *gameId = id ? [NSString stringWithUTF8String:id] : @"";
    [[NSDiscordGateway shared] startGame:gameName gameId:gameId];
}

void dm_discord_ios_set_status(const char *status) {
    NSString *desc = status ? [NSString stringWithUTF8String:status] : @"";
    [[NSDiscordGateway shared] updateStatus:desc];
}

void dm_discord_ios_stop(void) {
    [[NSDiscordGateway shared] stop];
}

bool dm_discord_ios_has_token(void) {
    return [[NSDiscordGateway shared] hasToken] ? true : false;
}
