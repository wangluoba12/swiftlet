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

static NSUserDefaults *SWDefaults(void) {
    static NSUserDefaults *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:kSuite] ?: [NSUserDefaults standardUserDefaults];
        [d registerDefaults:@{kOn:@YES, kAuto:@YES, kMode:@0, kDelay:@0.0, kKwMode:@0,
            kScope:@1, kTitleFilter:@YES, kSenderFilter:@YES,
            kNoPrivate:@NO, kNoSelf:@NO, kNoConcurrent:@NO,
            kReplyAfter:@NO, kPopup:@NO, kAI:@NO, kForward:@NO, kVoice:@NO,
            kClaimCount:@0, kClaimTotal:@0.0}];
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
    int64_t end = (int64_t)([[NSDate date] timeIntervalSince1970] * 1000) + 2500;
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

static NSString *SWKVCString(id obj, NSArray *keys) {
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if ([v isKindOfClass:NSString.class] && [(NSString *)v length]) return v;
        } @catch (NSException *e) {}
    }
    return nil;
}

static id SWInvokeTwoInts(id obj, SEL sel, long long a, long long b) {
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig || [sig numberOfArguments] < 4) return nil;
    const char *rt = [sig methodReturnType];
    const char *t2 = [sig getArgumentTypeAtIndex:2];
    const char *t3 = [sig getArgumentTypeAtIndex:3];
    if (!rt || rt[0] != '@' || t2[0] == '@' || t3[0] == '@') return nil;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:obj];
    [inv setSelector:sel];
    [inv setArgument:&a atIndex:2];
    [inv setArgument:&b atIndex:3];
    [inv invoke];
    id ret = nil;
    [inv getReturnValue:&ret];
    return ret;
}

static void SWAddContactItems(id array, NSMutableDictionary *map) {
    if (![array isKindOfClass:NSArray.class]) return;
    for (id item in (NSArray *)array) {
        NSString *uid = SWKVCString(item, @[@"userName", @"m_nsUserName"]);
        if (!uid.length) continue;
        NSString *name = SWKVCString(item, @[@"m_nsRemark", @"m_nsNickName", @"nickName", @"remark", @"m_nsAlias"]);
        if (!name.length) name = uid;
        BOOL group = [uid rangeOfString:@"@chatroom"].location != NSNotFound;
        if (!group) {
            @try { id st = [item valueForKey:@"m_uiChatRoomStatus"]; if (st && [st intValue] > 0) group = YES; } @catch (NSException *e) {}
        }
        map[uid] = @{@"id": uid, @"name": name, @"group": @(group)};
    }
}

static NSArray *SWLoadContacts(void) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSArray *services = @[@"CContactMgr", @"NewContactDB", @"CContactDB"];
    for (NSString *clsName in services) {
        id svc = SWService(clsName);
        if (!svc) {
            Class c = NSClassFromString(clsName);
            if (c) svc = [[c alloc] init];
        }
        if (!svc) continue;
        NSArray *sels = @[@"getContactListByTypeExt:listType:", @"getAllContactList:listType:", @"getAllContactNoExtInfoList:listType:"];
        for (NSString *selName in sels) {
            SEL sel = NSSelectorFromString(selName);
            if (![svc respondsToSelector:sel]) continue;
            for (int a = 0; a < 3; a++) {
                for (int b = 0; b < 3; b++) {
                    id arr = SWInvokeTwoInts(svc, sel, a, b);
                    SWAddContactItems(arr, map);
                }
            }
        }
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
@property (nonatomic, strong) NSMutableSet *selected;
@end

@implementation SWContactPickerController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStylePlain];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择群/联系人";
    self.items = SWLoadContacts();
    self.selected = [NSMutableSet set];
    for (NSString *x in [swStr(kSenderKW) componentsSeparatedByString:@"|"]) {
        NSString *t = [x stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.length) [self.selected addObject:t];
    }
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(saveSelection)];
    if (!self.items.count) {
        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 320, 60)];
        lab.text = @"未读取到联系人列表，请重启微信后重试";
        lab.textAlignment = NSTextAlignmentCenter;
        lab.textColor = [UIColor grayColor];
        self.tableView.tableFooterView = lab;
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.items.count; }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"contact"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"contact"];
    NSDictionary *item = self.items[indexPath.row];
    BOOL group = [item[@"group"] boolValue];
    cell.textLabel.text = group ? [NSString stringWithFormat:@"[群] %@", item[@"name"]] : item[@"name"];
    cell.detailTextLabel.text = item[@"id"];
    cell.accessoryType = [self.selected containsObject:item[@"id"]] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *uid = self.items[indexPath.row][@"id"];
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
        SWBusyUntil = now + 2500;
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

    if(swMode()==1){ fire(); }
    else{
        double d=swDelay(); if(d<0) d=0; if(d>60) d=60;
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

@interface SWCardCell : UITableViewCell
@property (nonatomic, strong) UILabel *iconLabel;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subTitleLabel;
@end

@implementation SWCardCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.97];
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.iconLabel = [[UILabel alloc] init];
        self.iconLabel.textAlignment = NSTextAlignmentCenter;
        self.iconLabel.font = [UIFont systemFontOfSize:19];
        self.iconLabel.backgroundColor = [UIColor colorWithRed:1 green:0.94 blue:0.88 alpha:1];
        self.iconLabel.layer.cornerRadius = 11;
        self.iconLabel.layer.masksToBounds = YES;
        self.titleLabel = [[UILabel alloc] init];
        self.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        self.titleLabel.textColor = [UIColor colorWithRed:0.16 green:0.17 blue:0.21 alpha:1];
        self.subTitleLabel = [[UILabel alloc] init];
        self.subTitleLabel.font = [UIFont systemFontOfSize:12];
        self.subTitleLabel.textColor = [UIColor colorWithRed:0.55 green:0.56 blue:0.60 alpha:1];
        [self.contentView addSubview:self.iconLabel];
        [self.contentView addSubview:self.titleLabel];
        [self.contentView addSubview:self.subTitleLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.contentView.frame = CGRectInset(self.bounds, 12, 4);
    CGRect b = self.contentView.bounds;
    CGFloat right = self.accessoryView ? 108.0 : (self.accessoryType == UITableViewCellAccessoryDisclosureIndicator ? 38.0 : 16.0);
    CGFloat w = MAX(40.0, b.size.width - 62.0 - right);
    self.iconLabel.frame = CGRectMake(14, (b.size.height - 36.0)/2.0, 36, 36);
    self.titleLabel.frame = CGRectMake(62, 10, w, 22);
    self.subTitleLabel.frame = CGRectMake(62, 32, w, 17);
}

- (void)setIcon:(NSString *)icon title:(NSString *)title subtitle:(NSString *)subtitle {
    self.iconLabel.text = icon;
    self.titleLabel.text = title;
    self.subTitleLabel.text = subtitle ?: @"";
}

@end

@interface SWSettingsController : UITableViewController
@end

static void SWShowDebugLog(id fromVC);

@implementation SWSettingsController

- (instancetype)init {
    self = [self initWithStyle:UITableViewStyleGrouped];
    return self;
}
- (instancetype)initWithStyle:(UITableViewStyle)style {
    self = [super initWithStyle:style];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"利是";
    self.tableView.backgroundColor = [UIColor colorWithRed:0.94 green:0.95 blue:0.98 alpha:1];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.rowHeight = 78;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePressed)];
    [self setupHeader];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}
- (void)closePressed { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)setupHeader {
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 174)];
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.frame = CGRectMake(0, 8, header.bounds.size.width - 24, 148);
    grad.colors = @[(id)[UIColor colorWithRed:1.0 green:0.38 blue:0.28 alpha:1].CGColor,
                    (id)[UIColor colorWithRed:1.0 green:0.68 blue:0.24 alpha:1].CGColor];
    grad.startPoint = CGPointMake(0, 0);
    grad.endPoint = CGPointMake(1, 1);
    grad.cornerRadius = 22;
    [header.layer addSublayer:grad];
    UILabel *icon = [[UILabel alloc] initWithFrame:CGRectMake(22, 32, 54, 54)];
    icon.text = @"🧧"; icon.font = [UIFont systemFontOfSize:34]; icon.textAlignment = NSTextAlignmentCenter;
    icon.backgroundColor = [UIColor colorWithWhite:1 alpha:0.20]; icon.layer.cornerRadius = 27; icon.layer.masksToBounds = YES;
    [header addSubview:icon];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(88, 28, 220, 34)];
    title.text = @"利是助手"; title.font = [UIFont boldSystemFontOfSize:27]; title.textColor = [UIColor whiteColor];
    [header addSubview:title];
    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(88, 66, 230, 22)];
    sub.text = @"Swiftlet · 静默自动领取中心"; sub.font = [UIFont systemFontOfSize:13]; sub.textColor = [UIColor colorWithWhite:1 alpha:0.88];
    [header addSubview:sub];
    UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(22, 108, 210, 26)];
    badge.text = @"●  轻触开关 / 分段控件即可设置"; badge.font = [UIFont systemFontOfSize:12]; badge.textColor = [UIColor colorWithWhite:1 alpha:0.88];
    [header addSubview:badge];
    self.tableView.tableHeaderView = header;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 6; }
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    static NSArray *titles = nil;
    if (!titles) titles = @[@"领取", @"生效范围", @"过滤", @"安全", @"增强", @"日志"];
    return titles[section];
}
- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return section == 0 ? 32 : 36;
}
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 34)];
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(18, 8, tableView.bounds.size.width - 36, 20)];
    l.text = [self tableView:tableView titleForHeaderInSection:section];
    l.font = [UIFont boldSystemFontOfSize:12];
    l.textColor = [UIColor colorWithRed:0.53 green:0.55 blue:0.62 alpha:1];
    [v addSubview:l];
    return v;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    if (section == 1) return 2;
    if (section == 2) return 4;
    if (section == 3) return 3;
    if (section == 4) return 5;
    return 1;
}

- (UISwitch *)makeSwitch:(NSString *)key on:(BOOL)on {
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.accessibilityIdentifier = key;
    [sw addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    return sw;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *ident = @"card";
    SWCardCell *cell = [tableView dequeueReusableCellWithIdentifier:ident];
    if (!cell) cell = [[SWCardCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:ident];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSInteger sec = indexPath.section, row = indexPath.row;
    if (sec == 0 && row == 0) {
        [cell setIcon:@"⚡" title:@"自动领利是" subtitle:(swAuto() ? @"已开启" : @"已关闭")];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryView = [self makeSwitch:kOn on:swOn()];
    } else if (sec == 0 && row == 1) {
        [cell setIcon:@"🎚" title:@"领取方式" subtitle:@"选择稳定或抢先模式"];
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"安全稳定", @"快人一步"]];
        seg.selectedSegmentIndex = swMode() == 1 ? 1 : 0;
        seg.accessibilityIdentifier = kMode;
        [seg addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = seg;
    } else if (sec == 0 && row == 2) {
        [cell setIcon:@"⏱" title:@"延时领取" subtitle:[NSString stringWithFormat:@"当前 %.2f 秒", swDelay()]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (sec == 1 && row == 0) {
        [cell setIcon:@"🎯" title:@"对谁生效" subtitle:@"全局 / 过滤 / 指定"];
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"全局", @"过滤", @"指定"]];
        seg.selectedSegmentIndex = MIN(MAX(swScope(), 0), 2);
        seg.accessibilityIdentifier = kScope;
        [seg addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = seg;
    } else if (sec == 1 && row == 1) {
        [cell setIcon:@"📇" title:@"指定对象" subtitle:SWSenderSelectionSummary()];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (sec == 2 && row == 0) {
        [cell setIcon:@"🏷" title:@"启用利是标题过滤" subtitle:@"按红包内容关键词判断"];
        cell.accessoryView = [self makeSwitch:kTitleFilter on:swBool(kTitleFilter, YES)];
    } else if (sec == 2 && row == 1) {
        [cell setIcon:@"🔀" title:@"关键词规则" subtitle:@"命中关键词时如何处理"];
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"不抢", @"只抢"]];
        seg.selectedSegmentIndex = swKeywordMode() == 1 ? 1 : 0;
        seg.accessibilityIdentifier = kKwMode;
        [seg addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = seg;
    } else if (sec == 2 && row == 2) {
        NSString *kw = swStr(kTitleKW);
        [cell setIcon:@"✏️" title:@"红包关键词" subtitle:kw.length ? kw : @"未设置"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (sec == 2 && row == 3) {
        [cell setIcon:@"👤" title:@"启用发包者 wxid 过滤" subtitle:@"仅保留指定对象列表"];
        cell.accessoryView = [self makeSwitch:kSenderFilter on:swBool(kSenderFilter, YES)];
    } else if (sec == 3 && row == 0) {
        [cell setIcon:@"💬" title:@"不领私聊利是" subtitle:@"只处理群聊中的红包"];
        cell.accessoryView = [self makeSwitch:kNoPrivate on:swBool(kNoPrivate, NO)];
    } else if (sec == 3 && row == 1) {
        [cell setIcon:@"🙈" title:@"不领自己利是" subtitle:@"跳过自己发出的红包"];
        cell.accessoryView = [self makeSwitch:kNoSelf on:swBool(kNoSelf, NO)];
    } else if (sec == 3 && row == 2) {
        [cell setIcon:@"⛔" title:@"不同时领利是" subtitle:@"同一时间只处理一个红包"];
        cell.accessoryView = [self makeSwitch:kNoConcurrent on:swBool(kNoConcurrent, NO)];
    } else if (sec == 4 && row == 0) {
        [cell setIcon:@"💌" title:@"领后回复" subtitle:@"领取成功后自动回复"];
        cell.accessoryView = [self makeSwitch:kReplyAfter on:swBool(kReplyAfter, NO)];
    } else if (sec == 4 && row == 1) {
        [cell setIcon:@"🔔" title:@"弹窗提醒" subtitle:@"领取成功后显示提示"];
        cell.accessoryView = [self makeSwitch:kPopup on:swBool(kPopup, NO)];
    } else if (sec == 4 && row == 2) {
        [cell setIcon:@"🤖" title:@"AI 回复" subtitle:@"智能生成领取回复"];
        cell.accessoryView = [self makeSwitch:kAI on:swBool(kAI, NO)];
    } else if (sec == 4 && row == 3) {
        [cell setIcon:@"📤" title:@"转发领取结果" subtitle:@"将领取结果转发到聊天"];
        cell.accessoryView = [self makeSwitch:kForward on:swBool(kForward, NO)];
    } else if (sec == 4 && row == 4) {
        [cell setIcon:@"📣" title:@"播报通知" subtitle:@"语音/系统播报领取结果"];
        cell.accessoryView = [self makeSwitch:kVoice on:swBool(kVoice, NO)];
    } else {
        NSInteger count = [[SWDefaults() objectForKey:kClaimCount] integerValue];
        double total = [[SWDefaults() objectForKey:kClaimTotal] doubleValue];
        [cell setIcon:@"📊" title:@"领利是日志" subtitle:[NSString stringWithFormat:@"已领 %ld 次，累计 %.2f 元", (long)count, total]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)toggleChanged:(UISwitch *)sw {
    NSString *key = sw.accessibilityIdentifier;
    if (!key.length) return;
    [SWDefaults() setBool:sw.on forKey:key];
    if ([key isEqualToString:kOn]) [SWDefaults() setBool:sw.on forKey:kAuto];
    [SWDefaults() synchronize];
    [self.tableView reloadData];
}
- (void)segmentChanged:(UISegmentedControl *)seg {
    NSString *key = seg.accessibilityIdentifier;
    if (!key.length) return;
    [SWDefaults() setInteger:seg.selectedSegmentIndex forKey:key];
    [SWDefaults() synchronize];
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger sec = indexPath.section, row = indexPath.row;
    if (sec == 0 && row == 2) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"延时领取" message:@"单位：秒，范围 0 - 60" preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *tf){ tf.keyboardType = UIKeyboardTypeDecimalPad; tf.text = [NSString stringWithFormat:@"%.2f", swDelay()]; }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            double v = [alert.textFields.firstObject.text doubleValue];
            if (v < 0) v = 0; if (v > 60) v = 60;
            [SWDefaults() setDouble:v forKey:kDelay];
            [SWDefaults() synchronize];
            [self.tableView reloadData];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (sec == 1 && row == 1) {
        SWContactPickerController *vc = [[SWContactPickerController alloc] init];
        if (self.navigationController) [self.navigationController pushViewController:vc animated:YES];
        else [self presentViewController:[[UINavigationController alloc] initWithRootViewController:vc] animated:YES completion:nil];
        return;
    }
    if (sec == 2 && row == 2) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"红包关键词" message:@"用 | 分隔多个关键词" preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *tf){ tf.text = swStr(kTitleKW); }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            [SWDefaults() setObject:(alert.textFields.firstObject.text ?: @"") forKey:kTitleKW];
            [SWDefaults() synchronize];
            [self.tableView reloadData];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (sec == 5) {
        SWShowDebugLog(self);
        return;
    }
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
    SWLog(@"CAP OnOpenRed result err=%@ keys=%@ status=%@",
          err ? @"yes" : @"none", SWSafeKeys(req), SWSafeField(req, @"hbStatus"));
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
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已领取利是" message:[NSString stringWithFormat:@"到账 %.2f 元", add] preferredStyle:UIAlertControllerStyleAlert];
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
}
