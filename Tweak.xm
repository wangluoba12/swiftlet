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
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdarg.h>
#import <mach-o/dyld.h>
#include "SWMessageFilter.h"
#include <ctype.h>

#pragma mark - configuration (NSUserDefaults, suite)

static NSString * const kSuite   = @"com.swiftlet.prefs";
static NSString * const kOn      = @"swiftlet_on";         // BOOL, default YES
static NSString * const kAuto    = @"swiftlet_auto";        // BOOL, default YES
static NSString * const kMode    = @"swiftlet_mode";        // NSInteger 0/1
static NSString * const kDelay   = @"swiftlet_delay";       // double seconds
static NSString * const kTitleKW = @"swiftlet_title_kw";    // pipe separated
static NSString * const kSenderKW= @"swiftlet_sender_kw";   // pipe separated wxid

static NSUserDefaults *SWDefaults(void) {
    static NSUserDefaults *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:kSuite] ?: [NSUserDefaults standardUserDefaults];
        [d registerDefaults:@{kOn:@YES, kAuto:@YES, kMode:@0, kDelay:@0.0}];
    });
    return d;
}
static BOOL swOn(void){ id v=[SWDefaults() objectForKey:kOn]; return v?[v boolValue]:YES; }
static BOOL swAuto(void){ id v=[SWDefaults() objectForKey:kAuto]; return v?[v boolValue]:YES; }
static NSInteger swMode(void){ id v=[SWDefaults() objectForKey:kMode]; return v?[v integerValue]:0; }
static double swDelay(void){ id v=[SWDefaults() objectForKey:kDelay]; return v?[v doubleValue]:0.0; }
static NSString* swStr(NSString*k){ return [SWDefaults() stringForKey:k] ?: @""; }

static BOOL SWHitAny(NSString *text, NSString *pipe){
    if(text.length==0||pipe.length==0) return NO;
    for(NSString *raw in [pipe componentsSeparatedByString:@"|"]){
        NSString *t=[raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if(t.length && [text rangeOfString:t].location!=NSNotFound) return YES;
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

static NSString *SWXMLValue(NSString *xml, NSString *tag) {
    if (!xml.length || !tag.length) return nil;
    NSString *open = [NSString stringWithFormat:@"<%@>", tag];
    NSRange r = [xml rangeOfString:open];
    if (r.location == NSNotFound) return nil;
    NSUInteger st = r.location + r.length;
    NSString *close = [NSString stringWithFormat:@"</%@>", tag];
    NSRange cr = [xml rangeOfString:close options:0 range:NSMakeRange(st, xml.length - st)];
    if (cr.location == NSNotFound) return nil;
    NSString *v = [xml substringWithRange:NSMakeRange(st, cr.location - st)];
    v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([v hasPrefix:@"<![CDATA["] && [v hasSuffix:@"]]>"] && v.length > 12)
        v = [v substringWithRange:NSMakeRange(9, v.length - 12)];
    return v;
}

static NSMutableDictionary *SWPending(void) {
    static NSMutableDictionary *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static NSMutableSet *SWDoneIds(void) {
    static NSMutableSet *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [NSMutableSet set]; });
    return s;
}

static NSString *SWExtractTiming(id response) {
    @try {
        id ret = [response valueForKey:@"retText"];
        id buf = [ret valueForKey:@"buffer"];
        if ([buf isKindOfClass:NSData.class]) {
            const uint8_t *b = (const uint8_t *)[(NSData *)buf bytes];
            NSUInteger n = [(NSData *)buf length];
            for (NSUInteger i = 0; i + 32 <= n; i++) {
                BOOL ok = YES;
                for (NSUInteger j = 0; j < 32; j++) {
                    if (!isxdigit((int)b[i + j])) { ok = NO; break; }
                }
                if (ok) return [[NSString alloc] initWithBytes:b + i length:32 encoding:NSASCIIStringEncoding];
            }
        }
        id t = [response valueForKey:@"timingIdentifier"];
        if ([t isKindOfClass:NSString.class]) return t;
    } @catch (NSException *e) {}
    return nil;
}

static void SWDirectClaim(NSString *sendId, NSDictionary *info, NSString *timing) {
    id mgr = SWService(@"WCRedEnvelopesLogicMgr");
    SEL pre = NSSelectorFromString(@"GetHongbaoBusinessRequest:CMDID:OutputType:");
    if (!mgr || ![mgr respondsToSelector:pre]) { SWLog(@"CAP direct: LogicMgr unavailable"); return; }
    NSDictionary *claim = @{
        @"nativeUrl": info[@"nativeUrl"] ?: @"",
        @"sendId": sendId ?: @"",
        @"msgType": @1,
        @"channelId": @1,
        @"sessionUserName": info[@"sender"] ?: @"",
        @"timingIdentifier": timing ?: @"",
        @"inWay": @0
    };
    ((id (*)(id, SEL, id, unsigned int, unsigned int))objc_msgSend)(mgr, pre, claim, 4, 1);
    SWLog(@"CAP direct CMD4 sent sendId=%@ timing=len=%lu", sendId, (unsigned long)timing.length);
}

static void SWPerform(id wrap){
    if(!swOn() || !swAuto()) return;
    NSString *content = SWContent(wrap) ?: @"";
    NSString *sender = SWSender(wrap) ?: @"";
    if (SWHitAny(content, swStr(kTitleKW))) return;
    if (SWHitAny(sender, swStr(kSenderKW))) return;

    void (^fire)(void) = ^{
        @try {
            NSString *nativeUrl = SWXMLValue(content, @"nativeurl");
            NSString *sendId = SWXMLValue(content, @"paymsgid");
            if (!sendId && nativeUrl) {
                NSURLComponents *c = [NSURLComponents componentsWithString:nativeUrl];
                for (NSURLQueryItem *q in c.queryItems) {
                    if ([q.name isEqualToString:@"sendid"] || [q.name isEqualToString:@"paymsgid"]) { sendId = q.value; break; }
                }
            }
            if (!nativeUrl.length || !sendId.length) { SWLog(@"CAP direct skip: no nativeUrl/sendId"); return; }
            @synchronized(SWDoneIds()) {
                if ([SWDoneIds() containsObject:sendId]) { SWLog(@"CAP direct skip duplicate"); return; }
                [SWDoneIds() addObject:sendId];
            }
            @synchronized(SWPending()) {
                [SWPending() setObject:@{@"nativeUrl":nativeUrl, @"sender":sender ?: @""} forKey:sendId];
            }

            NSString *innerType = SWXMLValue(content, @"msgtype") ?: @"1";
            NSString *channel = SWXMLValue(content, @"channelid") ?: @"1";
            NSDictionary *req = @{
                @"nativeUrl": nativeUrl,
                @"sendId": sendId,
                @"msgType": @([innerType integerValue]),
                @"channelId": @([channel integerValue]),
                @"sessionUserName": sender ?: @"",
                @"group_name": sender ?: @"",
                @"agreeDuty": @0,
                @"inWay": @0
            };
            id mgr = SWService(@"WCRedEnvelopesLogicMgr");
            SEL pre = NSSelectorFromString(@"GetHongbaoBusinessRequest:CMDID:OutputType:");
            SWLog(@"CAP direct CMD3 mgr=%@ responds=%d sendId=%@", mgr ? NSStringFromClass([mgr class]) : @"nil",
                  (int)(mgr && [mgr respondsToSelector:pre]), sendId);
            if (mgr && [mgr respondsToSelector:pre]) {
                ((id (*)(id, SEL, id, unsigned int, unsigned int))objc_msgSend)(mgr, pre, req, 3, 1);
                SWLog(@"CAP direct CMD3 sent");
            }
        } @catch (NSException *e) {
            SWLog(@"CAP direct exception %@ %@", NSStringFromClass([e class]), e.reason);
        }
    };
    if (swMode() == 1) { fire(); }
    else {
        double d = swDelay(); if (d < 0) d = 0; if (d > 60) d = 60;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_SEC)), dispatch_get_main_queue(), fire);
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
    self.title = @"Swiftlet";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePressed)];
}

- (void)closePressed {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 4; }

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"功能";
    if (section == 1) return @"行为";
    if (section == 2) return @"过滤";
    return @"调试";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    if (section == 1) return 1;
    if (section == 2) return 2;
    return 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *ident = @"cell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:ident];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:ident];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (indexPath.section == 0) {
        cell.textLabel.text = @"自动领取";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = swOn();
        [sw addTarget:self action:@selector(onToggle:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 1) {
        cell.textLabel.text = @"即时触发";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = (swMode() == 1);
        [sw addTarget:self action:@selector(modeToggle:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 2) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.text = (indexPath.row == 0) ? @"标题关键词" : @"发送者关键词";
    } else {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.text = @"查看调试日志";
    }
    return cell;
}

- (void)onToggle:(UISwitch *)sw {
    [SWDefaults() setBool:sw.on forKey:kOn];
    [SWDefaults() setBool:sw.on forKey:kAuto];
    [SWDefaults() synchronize];
}
- (void)modeToggle:(UISwitch *)sw {
    [SWDefaults() setInteger:(sw.on ? 1 : 0) forKey:kMode];
    [SWDefaults() synchronize];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 3) {
        SWShowDebugLog(self);
        return;
    }
    if (indexPath.section != 2) return;
    NSString *key = (indexPath.row == 0) ? kTitleKW : kSenderKW;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"编辑关键词" message:@"用 | 分隔多个关键词" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf){ tf.text = swStr(key); }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
        UITextField *tf = alert.textFields.firstObject;
        [SWDefaults() setObject:(tf.text ?: @"") forKey:key];
        [SWDefaults() synchronize];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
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
    SWLog(@"CAP msg hook msgType=%lld", SWMessageType(wrap));
    if (SWIsTargetMessage(wrap)) SWPerform(wrap);
}
- (void)AddMsg:(id)arg1 MsgWrap:(id)wrap {
    %orig;
    if (SWIsTargetMessage(wrap)) SWPerform(wrap);
}
- (void)onNewSyncNotAddDBMessage:(id)wrap {
    %orig;
    if (SWIsTargetMessage(wrap)) SWPerform(wrap);
}
%end

%hook WCRedEnvelopesLogicMgr

- (id)GetHongbaoBusinessRequest:(id)req CMDID:(unsigned int)cmdid OutputType:(unsigned int)outType {
    SWLog(@"CAP GetHongbao CMDID=%u out=%u keys=%@", cmdid, outType, SWSafeKeys(req));
    id r = %orig;
    SWLog(@"CAP GetHongbao result keys=%@", SWSafeKeys(r));
    return r;
}

- (void)OnWCToHongbaoCommonResponse:(id)response Request:(id)request {
    SWLog(@"CAP OnWC response=%@ respKeys=%@", SWSafeKeys(response), SWSafeKeys(response));
    SWLog(@"CAP OnWC token=%@", SWExtractTiming(response) ? @"yes" : @"no");
    %orig;
    if (!swOn() || !swAuto()) return;
    NSString *timing = SWExtractTiming(response);
    if (!timing) return;
    NSDictionary *info = nil; NSString *sendId = nil;
    @synchronized(SWPending()) {
        if (SWPending().count == 0) return;
        sendId = SWPending().allKeys.firstObject;
        info = [SWPending() objectForKey:sendId];
        [SWPending() removeObjectForKey:sendId];
    }
    SWDirectClaim(sendId, info, timing);
}
%end

%hook WCRedEnvelopesReceiveControlLogic

- (void)OnOpenRedEnvelopesRequest:(id)req Error:(id)err {
    SWLog(@"CAP OnOpenRed result err=%@ status=%@", err ? @"yes" : @"none", SWSafeField(req, @"hbStatus"));
    %orig;
}
%end

%ctor {
    NSLog(@"[swiftlet] loaded"); SWLog(@"tweak loaded");
}
