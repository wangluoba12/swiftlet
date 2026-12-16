//  swiftlet
//  Tweak for WeChat 8.0.81 (com.tencent.qy.xin)
//
//  Two parts:
//   1) passive automatic collection of "lucky-money" style app-messages
//   2) a settings entry inside WeChat: Me -> Settings -> "Swiftlet"
//
//  All of our own symbols are neutrally named; the only WeChat class/selector
//  names below are the real ones that must be referenced so the hooks bind.

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdarg.h>
#import <mach-o/dyld.h>
#include "SWMessageFilter.h"

#pragma mark - configuration (NSUserDefaults, suite)

static NSString * const kSuite   = @"com.swiftlet.prefs";
static NSString * const kOn      = @"swiftlet_on";         // BOOL, default YES
static NSString * const kAuto    = @"swiftlet_auto";        // BOOL, default YES
static NSString * const kMode    = @"swiftlet_mode";        // NSInteger 0/1
static NSString * const kDelay   = @"swiftlet_delay";       // double seconds
static NSString * const kTitleKW = @"swiftlet_title_kw";    // pipe separated
static NSString * const kSenderKW= @"swiftlet_sender_kw";   // pipe separated selected ids
static NSString * const kKwMode  = @"swiftlet_keyword_mode";  // 0=不抢, 1=只抢
static NSString * const kScope   = @"swiftlet_scope";         // 0=全局,1=过滤,2=指定
static NSString * const kTitleFilter = @"swiftlet_title_filter";
static NSString * const kSenderFilter= @"swiftlet_sender_filter";
static NSString * const kNoPrivate   = @"swiftlet_no_private";
static NSString * const kNoSelf      = @"swiftlet_no_self";
static NSString * const kNoConcurrent= @"swiftlet_no_concurrent";
static NSString * const kReplyAfter  = @"swiftlet_reply_after";
static NSString * const kPopup       = @"swiftlet_popup";
static NSString * const kAI          = @"swiftlet_ai";
static NSString * const kForward     = @"swiftlet_forward";
static NSString * const kVoice       = @"swiftlet_voice";
static NSString * const kClaimCount  = @"swiftlet_claim_count";
static NSString * const kClaimTotal  = @"swiftlet_claim_total";
static NSString * const kLastElapsed = @"swiftlet_last_elapsed";
static NSString * const kKeepAlive = @"swiftlet_keep_alive";

static NSUserDefaults *SWDefaults(void) {
    static NSUserDefaults *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:kSuite] ?: [NSUserDefaults standardUserDefaults];
        [d registerDefaults:@{kOn:@YES, kAuto:@YES, kMode:@0, kDelay:@0.0, kKwMode:@0,
            kScope:@1, kTitleFilter:@YES, kSenderFilter:@YES,
            kNoPrivate:@NO, kNoSelf:@NO, kNoConcurrent:@NO,
            kReplyAfter:@NO, kPopup:@NO, kAI:@NO, kForward:@NO, kVoice:@NO,
            kClaimCount:@0, kClaimTotal:@0.0, kLastElapsed:@0.0, kKeepAlive:@NO}];
    });
    return d;
}
static BOOL swOn(void){ id v=[SWDefaults() objectForKey:kOn]; return v?[v boolValue]:YES; }
static BOOL swAuto(void){ id v=[SWDefaults() objectForKey:kAuto]; return v?[v boolValue]:YES; }
static NSInteger swMode(void){ id v=[SWDefaults() objectForKey:kMode]; return v?[v integerValue]:0; }
static double swDelay(void){ id v=[SWDefaults() objectForKey:kDelay]; return v?[v doubleValue]:0.0; }
static NSInteger swKeywordMode(void){ id v=[SWDefaults() objectForKey:kKwMode]; return v?[v integerValue]:0; }
static NSInteger swScope(void){ id v=[SWDefaults() objectForKey:kScope]; return v?[v integerValue]:0; }
static BOOL swBool(NSString *key, BOOL def){ id v=[SWDefaults() objectForKey:key]; return v ? [v boolValue] : def; }
static NSString* swStr(NSString*k){ return [SWDefaults() stringForKey:k] ?: @""; }

static BOOL SWHitAny(NSString *text, NSString *pipe){
    if(text.length==0||pipe.length==0) return NO;
    for(NSString *raw in [pipe componentsSeparatedByString:@"|"]){
        NSString *t=[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if(t.length && [text rangeOfString:t].location!=NSNotFound) return YES;
    }
    return NO;
}

static BOOL SWMatchesAnyID(NSString *text, NSString *pipe){
    if(text.length==0 || pipe.length==0) return NO;
    for(NSString *raw in [pipe componentsSeparatedByString:@"|"]){
        NSString *t=[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if(t.length && [text isEqualToString:t]) return YES;
    }
    return NO;
}

#pragma mark - debug log buffer

static NSMutableArray *SWLogs(void) {
    static NSMutableArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = [NSMutableArray array];
    });
    return a;
}

static NSString *SWLogText(void) {
    NSMutableArray *logs = SWLogs();
    @synchronized(logs) {
        return [logs componentsJoinedByString:@"\n"];
    }
}

void SWLog(NSString *fmt, ...) {
    if (!swOn()) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@", [df stringFromDate:[NSDate date]], msg];
    NSMutableArray *logs = SWLogs();
    @synchronized(logs) {
        [logs addObject:line];
        if (logs.count > 300) [logs removeObjectAtIndex:0];
    }
    NSLog(@"[swiftlet] %@", msg);
}

#pragma mark - runtime helpers (no private headers required)


// Find a singleton on a class using the common factory names.

#pragma mark - message detection

// Message object shape used by WeChat; we read only via KVC so no header needed.
static NSString *SWContent(id wrap){
    for(NSString *k in @[@"m_nsContent",@"content",@"msgContent"]){
        @try{ id v=[wrap valueForKey:k]; if([v isKindOfClass:NSString.class]) return v; }@catch(__unused NSException *e){}
    }
    return nil;
}
static NSString *SWSender(id wrap){
    for(NSString *k in @[@"m_nsFromUsr",@"m_nsFromUsrName",@"fromUsr"]){
        @try{ id v=[wrap valueForKey:k]; if([v isKindOfClass:NSString.class]) return v; }@catch(__unused NSException *e){}
    }
    return @"";
}
// Set while our own auto-claim flow is opening the envelope page. The view
// hook uses this to hide only automatic pages, never the user's manual taps.
// NOTE: both functions must share the SAME storage; separate statics silently
// broke the marker and made every automatic page visible.
static volatile int64_t SWAutoClaimUntil = 0;
static BOOL SWAutoClaiming(void) {
    int64_t now = (int64_t)([[NSDate date] timeIntervalSince1970] * 1000);
    return now < __atomic_load_n(&SWAutoClaimUntil, __ATOMIC_SEQ_CST);
}
static void SWMarkAutoClaiming(void) {
    int64_t end = (int64_t)([[NSDate date] timeIntervalSince1970] * 1000) + 15000;
    __atomic_store_n(&SWAutoClaimUntil, end, __ATOMIC_SEQ_CST);
}

// KVC boxes WeChat's scalar message type. Unknown types must not trigger actions.
static long long SWMessageType(id wrap){
    @try {
        id value = [wrap valueForKey:@"m_uiMessageType"];
        if ([value isKindOfClass:NSNumber.class]) return [value longLongValue];
    } @catch (__unused NSException *e) {}
    return -1;
}

// Safe diagnostic helpers: never dump raw payment tokens/signatures.
static NSString *SWSafeKeys(id obj) {
    if (!obj) return @"nil";
    @try {
        if ([obj isKindOfClass:NSDictionary.class]) {
            NSArray *keys = [[(NSDictionary *)obj allKeys] sortedArrayUsingSelector:@selector(compare:)];
            return [keys componentsJoinedByString:@","];
        }
        return NSStringFromClass([obj class]);
    } @catch (NSException *e) { return @"<unreadable>"; }
}

static NSString *SWSafeField(id obj, NSString *key) {
    if (!obj || !key) return @"nil";
    @try {
        id v = nil;
        if ([obj isKindOfClass:NSDictionary.class]) v = [(NSDictionary *)obj objectForKey:key];
        else v = [obj valueForKey:key];
        if (!v || v == NSNull.null) return @"nil";
        if ([v isKindOfClass:NSString.class])
            return [NSString stringWithFormat:@"len=%lu", (unsigned long)[(NSString *)v length]];
        if ([v isKindOfClass:NSNumber.class]) return [NSString stringWithFormat:@"num=%@", v];
        return NSStringFromClass([v class]);
    } @catch (NSException *e) { return @"<unreadable>"; }
}

// Conservative filter for the observed incoming message shape; other message
// types are deliberately left to WeChat until their structure is established.
static BOOL SWIsTargetMessage(id wrap){
    if (!wrap) return NO;
    NSString *content = SWContent(wrap);
    return sw_message_is_observed_candidate(SWMessageType(wrap), content.UTF8String) != 0;
}

#pragma mark - the action

// We confirmed on-device: WCRedEnvelopesReceiveControlLogic has no
// OnOpenRedEnvelopes, but it does have OnOpenRedEnvelopesRequest:Error: (a
// network callback). Real open entry points live on WCRedEnvelopesLogicMgr /
// WCRedEnvelopesControlMgr. Log what the instance actually exposes.
// --- Replicated request flow (keys recovered from the reference dylib) ---
// The reference builds a WCRedEnvelopesControlData with channelId / msgType /
// nativeUrl / sendId, hands it to WCRedEnvelopesReceiveControlLogic, and then
// reads m_lTotalAmount / m_lTotalNum / m_lRecAmount / m_lRecNum.
static id SWService(NSString *name){
    id center=nil;
    @try{
        Class C=NSClassFromString(@"MMServiceCenter");
        if(C && [C respondsToSelector:NSSelectorFromString(@"defaultCenter")]) center=[C performSelector:NSSelectorFromString(@"defaultCenter")];
        if(center && [center respondsToSelector:NSSelectorFromString(@"getService:")])
            return [center performSelector:NSSelectorFromString(@"getService:") withObject:NSClassFromString(name)];
    }@catch(__unused NSException *e){}
    return nil;
}

static double SWClaimStartedAt = 0.0;
static UIBackgroundTaskIdentifier SWBgTask = UIBackgroundTaskInvalid;

static void SWBeginBackgroundTask(void) {
    if (SWBgTask != UIBackgroundTaskInvalid) return;
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    SWBgTask = [app beginBackgroundTaskWithExpirationHandler:^{
        if (SWBgTask != UIBackgroundTaskInvalid) {
            [[UIApplication sharedApplication] endBackgroundTask:SWBgTask];
            SWBgTask = UIBackgroundTaskInvalid;
        }
    }];
}
static void SWEndBackgroundTask(void) {
    if (SWBgTask == UIBackgroundTaskInvalid) return;
    [[UIApplication sharedApplication] endBackgroundTask:SWBgTask];
    SWBgTask = UIBackgroundTaskInvalid;
}

static AVAudioPlayer *SWKeepAlivePlayer = nil;
static NSData *SWSilentWAVData(void) {
    static NSData *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint32_t chunkSize = 36 + 8000, sr = 8000, dataSize = 8000, byteRate = 8000, fmtSize = 16;
        uint16_t fmt = 1, channels = 1, align = 1, bits = 8;
        NSMutableData *m = [NSMutableData data];
        [m appendBytes:"RIFF" length:4]; [m appendBytes:&chunkSize length:4];
        [m appendBytes:"WAVEfmt " length:8]; [m appendBytes:&fmtSize length:4];
        [m appendBytes:&fmt length:2]; [m appendBytes:&channels length:2];
        [m appendBytes:&sr length:4]; [m appendBytes:&byteRate length:4];
        [m appendBytes:&align length:2]; [m appendBytes:&bits length:2];
        [m appendBytes:"data" length:4]; [m appendBytes:&dataSize length:4];
        uint8_t silence[8000]; memset(silence, 0x80, sizeof(silence));
        [m appendBytes:silence length:sizeof(silence)];
        d = m.copy;
    });
    return d;
}
static void SWStartKeepAlive(void) {
    if (SWKeepAlivePlayer && SWKeepAlivePlayer.isPlaying) return;
    @try {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        [session setActive:YES error:nil];
        NSError *err = nil;
        SWKeepAlivePlayer = [[AVAudioPlayer alloc] initWithData:SWSilentWAVData() error:&err];
        if (!SWKeepAlivePlayer) { SWLog(@"CAP keepalive player failed %@", err); return; }
        SWKeepAlivePlayer.numberOfLoops = -1;
        SWKeepAlivePlayer.volume = 0.01f;
        [SWKeepAlivePlayer prepareToPlay];
        [SWKeepAlivePlayer play];
        SWLog(@"CAP keepalive audio started");
    } @catch (NSException *e) { SWLog(@"CAP keepalive exception %@", e.reason); }
}
static void SWStopKeepAlive(void) {
    @try { if (SWKeepAlivePlayer) [SWKeepAlivePlayer stop]; SWKeepAlivePlayer = nil; } @catch (NSException *e) {}
}

static NSString *SWKVCString(id obj, NSArray *keys) {
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if ([v isKindOfClass:NSString.class] && [(NSString *)v length]) return v;
        } @catch (NSException *e) {}
    }
    return nil;
}

static id SWInvokeContactMethod(id obj, SEL sel, long long a, long long b) {
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || [sig numberOfArguments] < 3) return nil;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:obj];
    [inv setSelector:sel];
    NSMutableArray *outArray = [NSMutableArray array];
    BOOL usedOut = NO;
    for (NSUInteger idx = 2; idx < [sig numberOfArguments]; idx++) {
        const char *t = [sig getArgumentTypeAtIndex:idx];
        if (t && t[0] == '@') {
            id arg = outArray;
            [inv setArgument:&arg atIndex:idx];
            usedOut = YES;
        } else {
            long long v = (idx == 2 ? a : b);
            [inv setArgument:&v atIndex:idx];
        }
    }
    [inv invoke];
    const char *rt = [sig methodReturnType];
    if (rt && rt[0] == '@') {
        id ret = nil;
        [inv getReturnValue:&ret];
        return ret;
    }
    if (usedOut) return outArray;
    return nil;
}

static id SWContactByName(NSString *uid) {
    if (!uid.length) return nil;
    id mgr = SWService(@"CContactMgr");
    if (!mgr) return nil;
    NSArray *sels = @[@"getContactByName:", @"getContactByNameFromCache:"];
    for (NSString *sn in sels) {
        SEL sel = NSSelectorFromString(sn);
        if ([mgr respondsToSelector:sel]) {
            @try {
                id c = [mgr performSelector:sel withObject:uid];
                if (c) return c;
            } @catch (NSException *e) {}
        }
    }
    return nil;
}

static void SWAddContactItems(id array, NSMutableDictionary *map) {
    if (![array isKindOfClass:NSArray.class]) return;
    for (id item in (NSArray *)array) {
        NSString *uid = nil;
        id contact = item;
        if ([item isKindOfClass:NSString.class]) {
            uid = (NSString *)item;
            contact = SWContactByName(uid);
        } else {
            uid = SWKVCString(item, @[@"userName", @"m_nsUsrName", @"m_nsUserName"]);
        }
        if (!uid.length) continue;
        NSString *name = SWKVCString(contact, @[@"m_nsRemark", @"m_nsNickName", @"m_nsAliasName", @"nickName", @"remark"]);
        if (!name.length) name = uid;
        NSString *avatar = SWKVCString(contact, @[@"m_nsHeadImgUrl", @"m_nsHeadHDImgUrl", @"m_nsBrandIconUrl", @"headImgUrl"]);
        if (![avatar hasPrefix:@"http"]) avatar = @"";
        if ([uid rangeOfString:@"@openim"].location != NSNotFound) continue;
        BOOL group = [uid rangeOfString:@"@chatroom"].location != NSNotFound;
        NSInteger contactType = 0;
        if (contact && ![contact isKindOfClass:NSString.class]) {
            @try { id st = [contact valueForKey:@"m_uiChatRoomStatus"]; if (st && [st intValue] > 0) group = YES; } @catch (NSException *e) {}
            @try { id tp = [contact valueForKey:@"m_uiType"]; if (tp) contactType = [tp integerValue]; } @catch (NSException *e) {}
        }
        // 只保留群聊和微信好友：非群联系人必须是好友类型，未解析到对象的陌生人直接跳过。
        if (!group) {
            if (!contact || [contact isKindOfClass:NSString.class]) continue;
            if ((contactType & 1) == 0) continue;
        }
        map[uid] = @{@"id": uid, @"name": name, @"group": @(group), @"avatar": avatar ?: @""};
    }
}

static NSArray *SWLoadContacts(void) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSArray *services = @[@"CContactMgr", @"NewContactDB", @"CContactDB"];
    NSArray *sels = @[@"getAllContactList:listType:", @"getAllContactNoExtInfoList:listType:", @"getContactListByTypeExt:listType:", @"getAllUserName:"];
    for (NSString *clsName in services) {
        id svc = SWService(clsName);
        if (!svc) {
            Class c = NSClassFromString(clsName);
            if (c) svc = [[c alloc] init];
        }
        if (!svc) continue;
        for (NSString *selName in sels) {
            SEL sel = NSSelectorFromString(selName);
            if (![svc respondsToSelector:sel]) continue;
            for (int a = 0; a < 3; a++) {
                for (int b = 0; b < 4; b++) {
                    id arr = SWInvokeContactMethod(svc, sel, a, b);
                    if ([arr isKindOfClass:NSArray.class] && [(NSArray *)arr count]) {
                        SWAddContactItems(arr, map);
                    }
                }
            }
        }
        if (map.count > 0) break;
    }
    NSArray *items = [map.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y){
        BOOL gx = [x[@"group"] boolValue], gy = [y[@"group"] boolValue];
        if (gx != gy) return gx ? NSOrderedAscending : NSOrderedDescending;
        return [x[@"name"] localizedCaseInsensitiveCompare:y[@"name"]];
    }];
    SWLog(@"CAP contacts loaded=%lu", (unsigned long)items.count);
    return items;
}

static NSString *SWSenderSelectionSummary(void) {
    NSString *raw = swStr(kSenderKW);
    if (!raw.length) return @"全部";
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *x in [raw componentsSeparatedByString:@"|"]) {
        NSString *t = [x stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length) [parts addObject:t];
    }
    return parts.count ? [NSString stringWithFormat:@"已选 %lu 个", (unsigned long)parts.count] : @"全部";
}

@interface SWContactPickerController : UITableViewController
@property (nonatomic, strong) NSArray *items;
@property (nonatomic, strong) NSArray *filteredItems;
@property (nonatomic, strong) NSMutableSet *selected;
@property (nonatomic, strong) NSMutableDictionary *avatarCache;
@property (nonatomic, strong) NSMutableSet *loadingAvatars;
@property (nonatomic, assign) NSInteger filterType;
@end

@implementation SWContactPickerController

- (instancetype)init { self = [super initWithStyle:UITableViewStylePlain]; return self; }

- (UIImage *)placeholderAvatar:(NSString *)name {
    CGSize size = CGSizeMake(38, 38);
    UIGraphicsBeginImageContextWithOptions(size, NO, 0);
    uint32_t h = 0;
    for (NSUInteger i = 0; i < name.length; i++) h = h * 31 + [name characterAtIndex:i];
    UIColor *c = [UIColor colorWithHue:(h % 360) / 360.0 saturation:0.45 brightness:0.82 alpha:1.0];
    [c setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0,0,size.width,size.height)] fill];
    NSString *ch = name.length ? [name substringToIndex:1] : @"?";
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init]; ps.alignment = NSTextAlignmentCenter;
    NSDictionary *attrs = @{NSFontAttributeName:[UIFont boldSystemFontOfSize:17], NSForegroundColorAttributeName:[UIColor whiteColor], NSParagraphStyleAttributeName:ps};
    [ch drawInRect:CGRectMake(0, 7, size.width, 24) withAttributes:attrs];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择群/联系人";
    self.tableView.rowHeight = 68;
    self.items = SWLoadContacts();
    self.avatarCache = [NSMutableDictionary dictionary];
    self.loadingAvatars = [NSMutableSet set];
    self.selected = [NSMutableSet set];
    for (NSString *x in [swStr(kSenderKW) componentsSeparatedByString:@"|"]) {
        NSString *t = [x stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length) [self.selected addObject:t];
    }
    self.filterType = 0;
    [self applyFilter];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveSelection)];
    if (!self.items.count) {
        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 320, 60)];
        lab.text = @"未读取到联系人列表，请重启微信后重试";
        lab.textAlignment = NSTextAlignmentCenter; lab.textColor = [UIColor grayColor];
        self.tableView.tableFooterView = lab;
    }
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 56)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"全部", @"群聊", @"联系人"]];
    seg.frame = CGRectMake(16, 10, MAX(200, self.view.bounds.size.width - 32), 36);
    seg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    seg.selectedSegmentIndex = 0;
    [seg addTarget:self action:@selector(filterChanged:) forControlEvents:UIControlEventValueChanged];
    [header addSubview:seg];
    self.tableView.tableHeaderView = header;
}

- (void)filterChanged:(UISegmentedControl *)seg {
    self.filterType = seg.selectedSegmentIndex;
    [self applyFilter];
    [self.tableView reloadData];
}

- (void)applyFilter {
    if (self.filterType == 0) self.filteredItems = self.items;
    else if (self.filterType == 1) {
        NSMutableArray *a = [NSMutableArray array];
        for (NSDictionary *it in self.items) if ([it[@"group"] boolValue]) [a addObject:it];
        self.filteredItems = a;
    } else {
        NSMutableArray *a = [NSMutableArray array];
        for (NSDictionary *it in self.items) if (![it[@"group"] boolValue]) [a addObject:it];
        self.filteredItems = a;
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.filteredItems.count; }

- (void)loadAvatarForUid:(NSString *)uid url:(NSString *)url {
    if (!url.length || self.avatarCache[uid] || [self.loadingAvatars containsObject:uid]) return;
    [self.loadingAvatars addObject:uid];
    NSURL *u = [NSURL URLWithString:url];
    if (!u) { [self.loadingAvatars removeObject:uid]; return; }
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err){
        UIImage *img = data.length ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.loadingAvatars removeObject:uid];
            if (img) self.avatarCache[uid] = img;
            NSUInteger row = NSNotFound;
            for (NSUInteger i = 0; i < self.filteredItems.count; i++) {
                if ([self.filteredItems[i][@"id"] isEqualToString:uid]) { row = i; break; }
            }
            if (row != NSNotFound) [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:row inSection:0]] withRowAnimation:UITableViewRowAnimationNone];
        });
    }];
    [task resume];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"contact"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"contact"];
    NSDictionary *item = self.filteredItems[indexPath.row];
    BOOL group = [item[@"group"] boolValue];
    NSString *name = item[@"name"] ?: item[@"id"];
    cell.textLabel.text = group ? [NSString stringWithFormat:@"[群] %@", name] : name;
    cell.detailTextLabel.text = item[@"id"];
    UIImage *img = self.avatarCache[item[@"id"]];
    cell.imageView.image = img ?: [self placeholderAvatar:name];
    cell.imageView.layer.cornerRadius = 19; cell.imageView.layer.masksToBounds = YES;
    cell.imageView.contentMode = UIViewContentModeScaleAspectFill;
    if (!img) [self loadAvatarForUid:item[@"id"] url:item[@"avatar"]];
    cell.accessoryType = [self.selected containsObject:item[@"id"]] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *uid = self.filteredItems[indexPath.row][@"id"];
    if ([self.selected containsObject:uid]) [self.selected removeObject:uid];
    else [self.selected addObject:uid];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)saveSelection {
    NSArray *arr = [self.selected.allObjects sortedArrayUsingSelector:@selector(compare:)];
    [SWDefaults() setObject:[arr componentsJoinedByString:@"|"] forKey:kSenderKW];
    [SWDefaults() synchronize];
    [self.navigationController popViewControllerAnimated:YES];
}

@end

static void SWPerform(id wrap){
    if(!swOn() || !swAuto()) return;
    SWLog(@"candidate incoming message");
    NSString *content=SWContent(wrap) ?: @"";
    NSString *sender=SWSender(wrap) ?: @"";
    NSInteger scope = swScope();
    NSString *keywords=swStr(kTitleKW);
    if(scope == 1 && swBool(kTitleFilter, YES) && keywords.length){
        BOOL hit = SWHitAny(content, keywords);
        if(swKeywordMode()==0 && hit) return;       // 不抢含关键词
        if(swKeywordMode()==1 && !hit) return;      // 只抢含关键词
    }
    NSString *senders=swStr(kSenderKW);
    if(scope == 1 && swBool(kSenderFilter, YES) && senders.length && !SWMatchesAnyID(sender, senders)) return;
    if(scope == 2 && senders.length && !SWMatchesAnyID(sender, senders)) return;
    if(swBool(kNoPrivate, NO) && [sender rangeOfString:@"@chatroom"].location == NSNotFound) return;
    if(swBool(kNoSelf, NO)) {
        // Best-effort self check; unknown current user leaves claiming enabled.
        static NSString *selfName = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSArray *classes = @[@"MMContext", @"CAccountMgr", @"CUser"];
            for (NSString *cn in classes) {
                id svc = SWService(cn);
                if (!svc) continue;
                for (NSString *k in @[@"m_nsUsrName", @"m_nsUserName", @"userName"]) {
                    @try { id v=[svc valueForKey:k]; if([v isKindOfClass:NSString.class] && [v length]) { selfName=v; break; } } @catch(NSException *e){}
                }
                if (selfName.length) break;
            }
        });
        if (selfName.length && [sender isEqualToString:selfName]) return;
    }
    static int64_t SWBusyUntil = 0;
    if(swBool(kNoConcurrent, NO)) {
        int64_t now = (int64_t)([[NSDate date] timeIntervalSince1970] * 1000);
        if(now < SWBusyUntil) return;
        SWBusyUntil = now + 15000;
    }

    void (^fire)(void) = ^{
        @try{
            // 1. pull the request fields out of the message (same keys the reference uses)
            id payItem=nil; @try{ payItem=[wrap valueForKey:@"m_oWCPayInfoItem"]; }@catch(__unused NSException *e){}
            NSString *nativeUrl=nil,*sendId=nil;
            @try{
                nativeUrl=[payItem valueForKey:@"m_c2cNativeUrl"];
                sendId=[payItem valueForKey:@"m_nsPayMsgID"];
            }@catch(__unused NSException *e){}
            // sendId is the paymsgid query arg inside nativeUrl; parse it as fallback
            if(!sendId && nativeUrl){
                NSURLComponents *c=[NSURLComponents componentsWithString:nativeUrl];
                for(NSURLQueryItem *q in c.queryItems){ if([q.name isEqualToString:@"paymsgid"]){ sendId=q.value; break; } }
            }
            NSInteger msgType=49;
            @try{ id t=[wrap valueForKey:@"m_uiMessageType"]; if(t) msgType=[t integerValue]; }@catch(__unused NSException *e){}
            SWLog(@"CAP parse msgType=%ld nativeUrl=%@ sendId=%@ sender=%@", (long)msgType,
                  nativeUrl.length ? @"yes" : @"nil", sendId ?: @"nil", sender.length ? @"yes" : @"nil");
            Class DC=NSClassFromString(@"WCRedEnvelopesControlData");
            if(!DC){ SWLog(@"WCRedEnvelopesControlData class missing"); return; }
            id data=[[DC alloc] init];
            NSDictionary *kv=@{@"m_oSelectedMessageWrap":wrap?:[NSNull null],
                              @"nativeUrl":nativeUrl?:[NSNull null],
                              @"sendId":sendId?:[NSNull null],
                              @"channelId":@"channelId",
                              @"msgType":@(msgType)};
            for(NSString *k in kv){
                id v=kv[k]; if(!v || v==[NSNull null]) continue;
                @try{ [data setValue:v forKey:k]; }@catch(__unused NSException *e){ SWLog(@"skip key %@",k); }
            }
            SEL setWrap=NSSelectorFromString(@"setM_oSelectedMessageWrap:");
            if([data respondsToSelector:setWrap] && wrap) ((void(*)(id,SEL,id))objc_msgSend)(data,setWrap,wrap);
            SWLog(@"CAP controlData class=%@ keys=%@", NSStringFromClass([data class]), SWSafeKeys(data));

            // 3. hand to the receive logic and start
            id logic=SWService(@"WCRedEnvelopesReceiveControlLogic");
            if(!logic){
                Class LC=NSClassFromString(@"WCRedEnvelopesReceiveControlLogic");
                if(LC) logic=[[LC alloc] init];
            }
            if(!logic){ SWLog(@"receive logic unavailable"); return; }
            SEL setD=NSSelectorFromString(@"setM_oControlData:");
            if([logic respondsToSelector:setD]) ((void(*)(id,SEL,id))objc_msgSend)(logic,setD,data);
            SEL initSel=NSSelectorFromString(@"initWithData:");
            if([logic respondsToSelector:initSel]) logic=((id(*)(id,SEL,id))objc_msgSend)(logic,initSel,data);
            // startLogic opens the envelope page, which is what makes the
            // "拆" button exist for the tap hook. Mark auto first so that page
            // is hidden immediately; the 10000-receipt filter prevents the
            // duplicate request that used to show "请求不成功".
            SWMarkAutoClaiming();
            SEL start=NSSelectorFromString(@"startLogic");
            if([logic respondsToSelector:start]){
                ((void(*)(id,SEL))objc_msgSend)(logic,start);
                SWLog(@"CAP startLogic returned");
            }
        }@catch(NSException *e){
            SWLog(@"auto exception %@ %@", NSStringFromClass([e class]), e.reason);
        }
    };

    SWClaimStartedAt = CFAbsoluteTimeGetCurrent();
    SWBeginBackgroundTask();
    SWLog(@"CAP timer start appState=%ld", (long)[UIApplication sharedApplication].applicationState);
    if (swBool(kKeepAlive, NO) && [UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
        SWStartKeepAlive();
    }
    double d = swDelay(); if (d < 0) d = 0; if (d > 60) d = 60;
    if (d <= 0 || swMode() == 1) {
        if ([NSThread isMainThread]) {
            fire();
        } else {
            dispatch_async(dispatch_get_main_queue(), fire);
        }
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(d*NSEC_PER_SEC)), dispatch_get_main_queue(), fire);
    }
}

#pragma mark - debug log controller

@interface SWDebugLogController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@end

@implementation SWDebugLogController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"调试日志";

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain target:self action:@selector(copyLog)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];

    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.editable = NO;
    self.textView.font = [UIFont systemFontOfSize:12];
    self.textView.backgroundColor = [UIColor whiteColor];
    self.textView.text = SWLogText();
    [self.view addSubview:self.textView];
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)copyLog {
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    pb.string = SWLogText();
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"已复制" message:@"日志已复制到剪贴板" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#pragma mark - settings controller

static UIColor *SWDarkBG(void) { return [UIColor colorWithRed:0.035 green:0.055 blue:0.075 alpha:1]; }
static UIColor *SWDarkCard(void) { return [UIColor colorWithRed:0.075 green:0.110 blue:0.145 alpha:1]; }
static UIColor *SWDarkBorder(void) { return [UIColor colorWithRed:0.14 green:0.22 blue:0.29 alpha:1]; }
static UIColor *SWTeal(void) { return [UIColor colorWithRed:0.0 green:0.80 blue:0.70 alpha:1]; }

@interface SWSettingsController : UIViewController
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UILabel *headerSubtitle;
@property (nonatomic, strong) UISwitch *autoSwitch;
@property (nonatomic, strong) UIButton *delayButton;
@property (nonatomic, strong) NSMutableDictionary *gridButtons;
@end

static void SWShowDebugLog(id fromVC);

@implementation SWSettingsController

- (instancetype)init { self = [super initWithNibName:nil bundle:nil]; return self; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"利是控制台";
    self.view.backgroundColor = SWDarkBG();
    self.gridButtons = [NSMutableDictionary dictionary];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePressed)];
    [self buildUI];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refreshValues]; }
- (void)closePressed { [self dismissViewControllerAnimated:YES completion:nil]; }

static UILabel *SWDLabel(NSString *text, UIFont *font, UIColor *color) {
    UILabel *l = [[UILabel alloc] init];
    l.text = text; l.font = font; l.textColor = color; l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}
static UIView *SWDCard(UIView *content) {
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = SWDarkCard();
    card.layer.cornerRadius = 14; card.layer.borderWidth = 1; card.layer.borderColor = SWDarkBorder().CGColor;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:10],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10]
    ]];
    return card;
}

- (UIView *)headerCard {
    UILabel *title = SWDLabel(@"利是控制台", [UIFont boldSystemFontOfSize:22], [UIColor whiteColor]);
    self.headerSubtitle = SWDLabel(@"", [UIFont systemFontOfSize:12], [UIColor colorWithWhite:0.65 alpha:1]);
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[title, self.headerSubtitle]];
    text.axis = UILayoutConstraintAxisVertical; text.spacing = 4;
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = swOn(); sw.onTintColor = SWTeal();
    [sw addTarget:self action:@selector(autoToggle:) forControlEvents:UIControlEventValueChanged];
    self.autoSwitch = sw;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[text, sw]];
    row.axis = UILayoutConstraintAxisHorizontal; row.alignment = UIStackViewAlignmentCenter; row.spacing = 10;
    return SWDCard(row);
}

- (UIView *)modeCard {
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"安全稳定", @"快人一步"]];
    seg.selectedSegmentIndex = swMode() == 1 ? 1 : 0;
    [seg addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
    UILabel *label = SWDLabel(@"延时", [UIFont systemFontOfSize:12], [UIColor colorWithWhite:0.65 alpha:1]);
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:[NSString stringWithFormat:@"%.2f", swDelay()] forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.backgroundColor = [UIColor colorWithRed:0.10 green:0.15 blue:0.20 alpha:1];
    b.layer.cornerRadius = 8; b.layer.borderWidth = 1; b.layer.borderColor = SWDarkBorder().CGColor;
    b.titleLabel.font = [UIFont systemFontOfSize:14];
    [b addTarget:self action:@selector(editDelay) forControlEvents:UIControlEventTouchUpInside];
    self.delayButton = b;
    [b.widthAnchor constraintEqualToConstant:64].active = YES;
    [b.heightAnchor constraintEqualToConstant:34].active = YES;
    UILabel *unit = SWDLabel(@"s", [UIFont systemFontOfSize:12], [UIColor colorWithWhite:0.65 alpha:1]);
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[seg, label, b, unit]];
    row.axis = UILayoutConstraintAxisHorizontal; row.alignment = UIStackViewAlignmentCenter; row.spacing = 8;
    return SWDCard(row);
}

- (UIView *)scopeCard {
    UILabel *label = SWDLabel(@"对谁生效", [UIFont systemFontOfSize:12], [UIColor colorWithWhite:0.65 alpha:1]);
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"全局", @"过滤", @"指定"]];
    seg.selectedSegmentIndex = MIN(MAX(swScope(), 0), 2);
    [seg addTarget:self action:@selector(scopeChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[label, seg]];
    row.axis = UILayoutConstraintAxisHorizontal; row.alignment = UIStackViewAlignmentCenter; row.spacing = 12;
    return SWDCard(row);
}

- (BOOL)isToggleKey:(NSString *)key {
    static NSSet *keys = nil;
    if (!keys) keys = [NSSet setWithArray:@[kReplyAfter, kAI, kVoice, kNoPrivate, kNoSelf, kNoConcurrent, kTitleFilter, kSenderFilter, kPopup, kForward, kKeepAlive]];
    return [keys containsObject:key];
}
- (BOOL)defaultForToggle:(NSString *)key {
    return ([key isEqualToString:kTitleFilter] || [key isEqualToString:kSenderFilter]);
}
- (void)styleGridButton:(UIButton *)b selected:(BOOL)selected {
    b.layer.cornerRadius = 12; b.layer.borderWidth = 1.2;
    b.layer.borderColor = (selected ? SWTeal() : SWDarkBorder()).CGColor;
    b.backgroundColor = selected ? [UIColor colorWithRed:0.06 green:0.20 blue:0.17 alpha:1] : [UIColor colorWithRed:0.075 green:0.110 blue:0.145 alpha:1];
    [b setTitleColor:(selected ? [UIColor whiteColor] : [UIColor colorWithWhite:0.68 alpha:1]) forState:UIControlStateNormal];
}
- (UIButton *)gridButton:(NSString *)icon title:(NSString *)title key:(NSString *)key {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.titleLabel.numberOfLines = 2; b.titleLabel.textAlignment = NSTextAlignmentCenter;
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    [b setTitle:[NSString stringWithFormat:@"%@\n%@", icon, title] forState:UIControlStateNormal];
    b.accessibilityIdentifier = key;
    [b addTarget:self action:@selector(gridTapped:) forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintEqualToConstant:84].active = YES;
    [self styleGridButton:b selected:([self isToggleKey:key] && swBool(key, [self defaultForToggle:key]))];
    if (key.length) self.gridButtons[key] = b;
    return b;
}
- (UIView *)gridRows {
    NSArray *rows = @[
        @[@[@"💬",@"领后回复",kReplyAfter], @[@"🤖",@"AI回复",kAI], @[@"📣",@"播报通知",kVoice]],
        @[@[@"💬",@"不领私聊",kNoPrivate], @[@"🚫",@"不领自己",kNoSelf], @[@"⌛",@"不同时领",kNoConcurrent]],
        @[@[@"🏷",@"标题过滤",kTitleFilter], @[@"🪪",@"wxid过滤",kSenderFilter], @[@"🔔",@"弹窗提醒",kPopup]],
        @[@[@"📤",@"转发结果",kForward], @[@"📋",@"领取日志",@"log"], @[@"🎯",@"指定对象",@"contacts"]],
        @[@[@"🎧",@"后台保活",kKeepAlive], @[@"🔀",@"关键词规则",@"kwmode"], @[@"✏️",@"红包关键词",@"keywords"]]
    ];
    UIStackView *vertical = [[UIStackView alloc] init];
    vertical.axis = UILayoutConstraintAxisVertical; vertical.spacing = 10; vertical.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSArray *r in rows) {
        NSMutableArray *btns = [NSMutableArray array];
        for (NSArray *item in r) {
            [btns addObject:[self gridButton:item[0] title:item[1] key:item[2]]];
        }
        UIStackView *hr = [[UIStackView alloc] initWithArrangedSubviews:btns];
        hr.axis = UILayoutConstraintAxisHorizontal; hr.spacing = 10; hr.distribution = UIStackViewDistributionFillEqually;
        [vertical addArrangedSubview:hr];
    }
    return vertical;
}

- (void)buildUI {
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.backgroundColor = SWDarkBG(); scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll]; self.scroll = scroll;
    UIView *content = [[UIView alloc] init]; content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:scroll.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.widthAnchor]
    ]];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self headerCard], [self modeCard], [self scopeCard], [self gridRows]
    ]];
    stack.axis = UILayoutConstraintAxisVertical; stack.spacing = 12; stack.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20]
    ]];
    // 底部按钮与版本
    UIButton *log = [self bottomButton:@"📋 查看日志" action:@selector(showLog)];
    UIButton *about = [self bottomButton:@"ℹ️ 关于" action:@selector(showAbout)];
    UIStackView *bottom = [[UIStackView alloc] initWithArrangedSubviews:@[log, about]];
    bottom.axis = UILayoutConstraintAxisHorizontal; bottom.distribution = UIStackViewDistributionFillEqually; bottom.spacing = 10;
    [content addSubview:bottom];
    [NSLayoutConstraint activateConstraints:@[
        [bottom.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12],
        [bottom.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12],
        [bottom.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:12],
        [bottom.heightAnchor constraintEqualToConstant:44]
    ]];
    UILabel *ver = SWDLabel(@"版本 1.0.0", [UIFont systemFontOfSize:11], [UIColor colorWithWhite:0.45 alpha:1]);
    ver.textAlignment = NSTextAlignmentCenter;
    [content addSubview:ver];
    [NSLayoutConstraint activateConstraints:@[
        [ver.topAnchor constraintEqualToAnchor:bottom.bottomAnchor constant:10],
        [ver.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [ver.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-12]
    ]];
}
- (UIButton *)bottomButton:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = SWDarkCard(); b.layer.cornerRadius = 12; b.layer.borderWidth = 1; b.layer.borderColor = SWDarkBorder().CGColor;
    [b setTitle:title forState:UIControlStateNormal]; [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)refreshValues {
    NSInteger count = [[SWDefaults() objectForKey:kClaimCount] integerValue];
    double total = [[SWDefaults() objectForKey:kClaimTotal] doubleValue];
    NSString *scope = swScope() == 0 ? @"全局" : (swScope() == 2 ? @"指定" : @"过滤");
    if (self.headerSubtitle) self.headerSubtitle.text = [NSString stringWithFormat:@"%@ · 累计 %.2f元", scope, total];
    if (self.autoSwitch) self.autoSwitch.on = swOn();
    if (self.delayButton) [self.delayButton setTitle:[NSString stringWithFormat:@"%.2f", swDelay()] forState:UIControlStateNormal];
    for (NSString *key in self.gridButtons) {
        UIButton *b = self.gridButtons[key];
        if ([self isToggleKey:key]) [self styleGridButton:b selected:swBool(key, [self defaultForToggle:key])];
    }
}
- (void)autoToggle:(UISwitch *)sw {
    [SWDefaults() setBool:sw.on forKey:kOn]; [SWDefaults() setBool:sw.on forKey:kAuto]; [SWDefaults() synchronize];
}
- (void)modeChanged:(UISegmentedControl *)seg {
    [SWDefaults() setInteger:seg.selectedSegmentIndex forKey:kMode]; [SWDefaults() synchronize];
}
- (void)scopeChanged:(UISegmentedControl *)seg {
    [SWDefaults() setInteger:seg.selectedSegmentIndex forKey:kScope]; [SWDefaults() synchronize];
}
- (void)editDelay {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"延时领取" message:@"单位：秒，0 - 60" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf){ tf.keyboardType = UIKeyboardTypeDecimalPad; tf.text = [NSString stringWithFormat:@"%.2f", swDelay()]; }];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x){
        double v = [a.textFields.firstObject.text doubleValue]; if (v < 0) v = 0; if (v > 60) v = 60;
        [SWDefaults() setDouble:v forKey:kDelay]; [SWDefaults() synchronize]; [self refreshValues];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)gridTapped:(UIButton *)b {
    NSString *key = b.accessibilityIdentifier;
    if ([key isEqualToString:@"contacts"]) {
        SWContactPickerController *vc = [[SWContactPickerController alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
        return;
    }
    if ([key isEqualToString:@"log"]) { SWShowDebugLog(self); return; }
    if ([key isEqualToString:@"kwmode"]) {
        NSInteger m = swKeywordMode();
        [SWDefaults() setInteger:(m == 1 ? 0 : 1) forKey:kKwMode]; [SWDefaults() synchronize]; [self refreshValues]; return;
    }
    if ([key isEqualToString:@"keywords"]) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"红包关键词" message:@"用 | 分隔多个关键词" preferredStyle:UIAlertControllerStyleAlert];
        [a addTextFieldWithConfigurationHandler:^(UITextField *tf){ tf.text = swStr(kTitleKW); }];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x){ [SWDefaults() setObject:(a.textFields.firstObject.text ?: @"") forKey:kTitleKW]; [SWDefaults() synchronize]; [self refreshValues]; }]];
        [self presentViewController:a animated:YES completion:nil]; return;
    }
    if ([self isToggleKey:key]) {
        BOOL newVal = !swBool(key, [self defaultForToggle:key]);
        [SWDefaults() setBool:newVal forKey:key];
        if ([key isEqualToString:kKeepAlive]) {
            if (newVal) { if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) SWStartKeepAlive(); }
            else SWStopKeepAlive();
        }
        [SWDefaults() synchronize]; [self refreshValues];
    }
}
- (void)showLog { SWShowDebugLog(self); }
- (void)showAbout {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Swiftlet" message:@"静默自动领取利是\n版本 1.0.0\n配置与日志仅保存在本机。" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#pragma mark - settings entry (hook WeChat settings)

// WeChat's settings row list lives in a controller whose cell identifiers vary
// between builds. Hooking viewDidLoad on the settings controller class found
// through the most common names, then appending our own row.


static void SWShowDebugLog(id fromVC) {
    SWDebugLogController *vc = [[SWDebugLogController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    id topp = fromVC;
    if (![topp isKindOfClass:UIViewController.class]) {
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (!win) win = [UIApplication sharedApplication].windows.firstObject;
        topp = win.rootViewController;
    }
    UIViewController *cur = (UIViewController *)topp;
    while (cur.presentedViewController) cur = cur.presentedViewController;
    [cur presentViewController:nav animated:YES completion:nil];
}

#pragma mark - presentation

static void SWPresentSettings(id fromVC) {
    SWSettingsController *vc = [[SWSettingsController alloc] init];
    if (!vc) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    id topp = fromVC;
    if (![topp isKindOfClass:UIViewController.class]) {
        topp = nil;
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (!win) win = [UIApplication sharedApplication].windows.firstObject;
        topp = win.rootViewController;
    }
    // climb to a controller that is currently presented
    UIViewController *cur = (UIViewController *)topp;
    while (cur.presentedViewController) cur = cur.presentedViewController;
    [cur presentViewController:nav animated:YES completion:nil];
}

%hook NewSettingViewController
- (void)reloadTableData {
    %orig;
    id me = self;
    UINavigationItem *ni = [me respondsToSelector:@selector(navigationItem)] ? [me performSelector:@selector(navigationItem)] : nil;
    if (ni && !ni.rightBarButtonItem) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        [btn setTitle:@"Swiftlet" forState:UIControlStateNormal];
        btn.frame = CGRectMake(0, 0, 80, 40);
        [btn addTarget:self action:@selector(swiftlet_open) forControlEvents:UIControlEventTouchUpInside];
        ni.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:btn];
    }
}
%new
- (void)swiftlet_open {
    SWPresentSettings(self);
}
%end

#pragma mark - hooks

%hook CMessageMgr

- (void)AsyncOnPreAddMsg:(id)arg1 MsgWrap:(id)wrap {
    %orig;
    SWLog(@"AsyncOnPreAddMsg msgType=%lld", SWMessageType(wrap));
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}

- (void)AddMsg:(id)arg1 MsgWrap:(id)wrap {
    %orig;
    SWLog(@"AddMsg msgType=%lld", SWMessageType(wrap));
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}

- (void)onNewSyncNotAddDBMessage:(id)wrap {
    %orig;
    SWLog(@"onNewSyncNotAddDBMessage msgType=%lld", SWMessageType(wrap));
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}

%end

// PKC-style receive view flow: the receive home view is created hidden before
// it can appear; refreshViewWithData then triggers the open action directly.
%hook WCRedEnvelopesReceiveHomeView

- (id)initWithFrame:(CGRect)frame andData:(id)data delegate:(id)delegate {
    id v = %orig;
    if (v && swOn() && swAuto() && SWAutoClaiming()) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(v, NSSelectorFromString(@"setHidden:"), YES);
        ((void (*)(id, SEL, double))objc_msgSend)(v, NSSelectorFromString(@"setAlpha:"), 0.0);
        SWLog(@"CAP home init hidden");
    }
    return v;
}

- (void)refreshViewWithData:(id)data {
    SWLog(@"CAP home refresh data=%@ auto=%d", SWSafeKeys(data), (int)(swOn() && swAuto()));
    if (swOn() && swAuto() && SWAutoClaiming()) {
        @try {
            id base = nil;
            if ([data isKindOfClass:NSDictionary.class]) {
                base = [(NSDictionary *)data objectForKey:@"m_structDicRedEnvelopesBaseInfo"] ?: data;
            } else {
                base = [data valueForKey:@"m_structDicRedEnvelopesBaseInfo"];
            }
            id st = nil;
            if (base && [base isKindOfClass:NSDictionary.class]) st = [(NSDictionary *)base objectForKey:@"hbStatus"];
            else if (base) st = [base valueForKey:@"hbStatus"];
            int hbStatus = st ? [st intValue] : -1;
            SWLog(@"CAP home hbStatus=%d", hbStatus);
            // The observed 8.0.81 flow refreshes at hbStatus=2 before the page is
            // visible; the old proven path tapped at this point. Do not gate on
            // the PKC 6..9 branch, otherwise the claim never fires.
            SEL onOpen = NSSelectorFromString(@"OnOpenRedEnvelopes");
            if ([self respondsToSelector:onOpen]) {
                ((void (*)(id, SEL))objc_msgSend)(self, onOpen);
                SWLog(@"CAP OnOpenRedEnvelopes called");
            } else {
                UIButton *btn = [self valueForKey:@"openRedEnvelopesButton"];
                if (btn) {
                    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    SWLog(@"CAP fallback tap");
                } else {
                    SWLog(@"CAP open action unavailable");
                }
            }
            SEL rm = NSSelectorFromString(@"removeView");
            if ([self respondsToSelector:rm]) ((void (*)(id, SEL))objc_msgSend)(self, rm);
        } @catch (NSException *e) {
            SWLog(@"CAP home refresh exception %@", e.reason);
        }
    }
    %orig;
}

%end

// The real receive logic controller: hook its entry points to capture the
// instance, then trigger the open action on it.
%hook WCRedEnvelopesReceiveControlLogic

- (void)startLogic {
    SWLog(@"CAP startLogic entered");
    %orig;
}

- (void)setRedEnvelopesDetailView:(id)view {
    BOOL autoFlow = swOn() && swAuto() && SWAutoClaiming();
    SWLog(@"CAP setRedEnvelopesDetailView auto=%d view=%@", (int)autoFlow, SWSafeKeys(view));
    if (autoFlow) {
        // The claim already succeeded; suppress the amount-detail page that
        // WeChat would otherwise show after OnOpenRedEnvelopesRequest.
        SWLog(@"CAP detail view suppressed");
        if ([view isKindOfClass:UIView.class]) {
            UIView *v = (UIView *)view;
            v.hidden = YES;
            v.alpha = 0;
        }
        return;
    }
    %orig;
}

- (void)OnReceiverQueryRedEnvelopesRequest:(id)response Error:(id)err {
    SWLog(@"CAP OnReceiverQuery response=%@ err=%@ sendId=%@ timing=%@ user=%@ status=%@",
          SWSafeKeys(response), err ? @"yes" : @"none",
          SWSafeField(response, @"sendId"),
          SWSafeField(response, @"timingIdentifier"),
          SWSafeField(response, @"sendUserName"),
          SWSafeField(response, @"receiveStatus"));
    %orig;
}

- (void)OnQueryRedEnvelopesDetailRequest:(id)response Error:(id)err {
    SWLog(@"CAP OnQueryDetail response=%@ err=%@ sendId=%@ timing=%@",
          SWSafeKeys(response), err ? @"yes" : @"none",
          SWSafeField(response, @"sendId"), SWSafeField(response, @"timingIdentifier"));
    %orig;
}

- (void)OpenRedEnvelopesRequest:(id)req {
    SWLog(@"CAP OpenRedEnvelopesRequest keys=%@ sendId=%@ timing=%@",
          SWSafeKeys(req), SWSafeField(req, @"sendId"), SWSafeField(req, @"timingIdentifier"));
    %orig;
}

- (void)OnOpenRedEnvelopesRequest:(id)req Error:(id)err {
    double elapsed = 0.0;
    if (SWClaimStartedAt > 0.0) {
        elapsed = CFAbsoluteTimeGetCurrent() - SWClaimStartedAt;
        if (elapsed < 0) elapsed = 0;
        SWClaimStartedAt = 0.0;
        [SWDefaults() setDouble:elapsed forKey:kLastElapsed];
        [SWDefaults() synchronize];
    }
    SWEndBackgroundTask();
    SWLog(@"CAP OnOpenRed result err=%@ keys=%@ status=%@ elapsed=%.3fs",
          err ? @"yes" : @"none", SWSafeKeys(req), SWSafeField(req, @"hbStatus"), elapsed);
    if (!err && swOn() && swAuto()) {
        @try {
            double add = 0.0;
            id a = nil;
            if ([req isKindOfClass:NSDictionary.class]) a = [(NSDictionary *)req objectForKey:@"amount"];
            else a = [req valueForKey:@"amount"];
            if ([a isKindOfClass:NSNumber.class]) add = [a doubleValue] / 100.0;
            NSInteger count = [[SWDefaults() objectForKey:kClaimCount] integerValue] + 1;
            double total = [[SWDefaults() objectForKey:kClaimTotal] doubleValue] + add;
            [SWDefaults() setInteger:count forKey:kClaimCount];
            [SWDefaults() setDouble:total forKey:kClaimTotal];
            [SWDefaults() synchronize];
            SWLog(@"CAP stats count=%ld total=%.2f", (long)count, total);
            if (swBool(kPopup, NO)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIWindow *win = [UIApplication sharedApplication].keyWindow;
                    UIViewController *top = win.rootViewController;
                    while (top.presentedViewController) top = top.presentedViewController;
                    if (!top) return;
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已领取利是" message:[NSString stringWithFormat:@"到账 %.2f 元 · 耗时 %.3f 秒", add, elapsed] preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                    [top presentViewController:alert animated:YES completion:nil];
                });
            }
        } @catch (NSException *e) {}
    }
    %orig;
}

%end

%hook WCRedEnvelopesLogicMgr

- (id)GetHongbaoBusinessRequest:(id)req CMDID:(unsigned int)cmdid OutputType:(unsigned int)outType {
    SWLog(@"CAP GetHongbaoBusinessRequest CMDID=%u out=%u keys=%@ sendId=%@ timing=%@",
          cmdid, outType, SWSafeKeys(req),
          SWSafeField(req, @"sendId"), SWSafeField(req, @"timingIdentifier"));
    id r = %orig;
    SWLog(@"CAP GetHongbaoBusinessRequest result keys=%@", SWSafeKeys(r));
    return r;
}

- (void)QueryRedEnvelopesDetailRequest:(id)req {
    SWLog(@"CAP QueryRedEnvelopesDetailRequest keys=%@ sendId=%@", SWSafeKeys(req), SWSafeField(req, @"sendId"));
    %orig;
}

- (void)OnWCToHongbaoCommonResponse:(id)response Request:(id)request {
    SWLog(@"CAP OnWCToHongbaoCommonResponse resp=%@ req=%@ sendId=%@ timing=%@",
          SWSafeKeys(response), SWSafeKeys(request),
          SWSafeField(response, @"sendId"), SWSafeField(response, @"timingIdentifier"));
    %orig;
}

%end

%ctor {
    NSLog(@"[swiftlet] loaded"); SWLog(@"tweak loaded");
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n){
        if (swBool(kKeepAlive, NO)) SWStartKeepAlive();
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n){
        SWStopKeepAlive();
    }];
}
