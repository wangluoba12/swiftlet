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

void SWLog(NSString *fmt, ...); // forward declaration

// 抓包辅助：只安全地展开字典和字符串，绝不遍历 ivar（后台线程上会崩）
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
        if (logs.count > 800) [logs removeObjectAtIndex:0];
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
// ==== silent claim state ====
static NSMutableDictionary *SWPending = nil;     // parsed envelope awaiting timing token
static NSMutableSet *SWClaimedIds = nil;         // sendId de-dup

// Parse <tag><![CDATA[value]]></tag> from message XML.
static NSString *SWXMLValue(NSString *xml, NSString *tag) {
    if (!xml.length) return nil;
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

// Extract the server-issued timing token from the check response.
static NSString *SWTimingFromResponse(id response) {
    if (!response) return nil;
    @try {
        id v = [response valueForKey:@"timingIdentifier"];
        if ([v isKindOfClass:NSString.class] && [v length] >= 16) return v;
        if ([response isKindOfClass:NSDictionary.class]) {
            for (NSString *k in (NSDictionary *)response) {
                id val = [(NSDictionary *)response objectForKey:k];
                if ([k isEqualToString:@"timingIdentifier"] && [val isKindOfClass:NSString.class]) return val;
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

// KVC boxes WeChat's scalar message type. Unknown types must not trigger actions.
static long long SWMessageType(id wrap){
    @try {
        id value = [wrap valueForKey:@"m_uiMessageType"];
        if ([value isKindOfClass:NSNumber.class]) return [value longLongValue];
    } @catch (__unused NSException *e) {}
    return -1;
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
static void SWPerform(id wrap){
    if(!swOn() || !swAuto()) return;
    NSString *content=SWContent(wrap) ?: @"";
    NSString *sender=SWSender(wrap) ?: @"";
    if(SWHitAny(content, swStr(kTitleKW))) return;
    if(SWHitAny(sender, swStr(kSenderKW))) return;

    @try {
        NSString *nativeUrl = SWXMLValue(content, @"nativeurl");
        NSString *sendId = SWXMLValue(content, @"paymsgid");
        if (!sendId && nativeUrl) {
            NSURLComponents *c = [NSURLComponents componentsWithString:nativeUrl];
            for (NSURLQueryItem *q in c.queryItems) {
                if ([q.name isEqualToString:@"sendid"] || [q.name isEqualToString:@"paymsgid"]) { sendId = q.value; break; }
            }
        }
        if (!nativeUrl.length || !sendId.length) { SWLog(@"[SILENT] skip: no nativeUrl/sendId"); return; }
        if (!SWClaimedIds) SWClaimedIds = [NSMutableSet set];
        if ([SWClaimedIds containsObject:sendId]) { SWLog(@"[SILENT] skip duplicate %@", sendId); return; }
        [SWClaimedIds addObject:sendId];

        SWPending = [@{@"nativeUrl":nativeUrl,
                       @"sendId":sendId,
                       @"msgType":@1,
                       @"channelId":@1,
                       @"sessionUserName":sender} mutableCopy];
        SWLog(@"[SILENT] pending %@, triggering check request", sendId);

        // Trigger the pre-check (foreignhbreceive / CMDID=3) without opening any UI.
        // Building the control data and initWithData: makes WeChat send the check;
        // its response callback supplies the timing token. NO startLogic, NO tap.
        Class DC = NSClassFromString(@"WCRedEnvelopesControlData");
        Class LC = NSClassFromString(@"WCRedEnvelopesReceiveControlLogic");
        if (!DC || !LC) { SWLog(@"[SILENT] control classes missing"); return; }
        id data = [[DC alloc] init];
        SEL setWrap = NSSelectorFromString(@"setM_oSelectedMessageWrap:");
        if ([data respondsToSelector:setWrap]) ((void(*)(id,SEL,id))objc_msgSend)(data, setWrap, wrap);
        id logic = [[LC alloc] init];
        SEL initSel = NSSelectorFromString(@"initWithData:");
        if ([logic respondsToSelector:initSel]) {
            id l2 = ((id(*)(id,SEL,id))objc_msgSend)(logic, initSel, data);
            if (l2) logic = l2;
        }
        SWLog(@"[SILENT] check request dispatched via initWithData");
    } @catch (NSException *e) {
        SWLog(@"[SILENT] parse exception %@", e.reason);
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
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}
- (void)AddMsg:(id)arg1 MsgWrap:(id)wrap {
    %orig;
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}
- (void)onNewSyncNotAddDBMessage:(id)wrap {
    %orig;
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}
%end

// Try to claim using whatever check response just arrived.
static void SWTryClaim(id self, id response, NSString *tag) {
    if(!swOn() || !swAuto()) return;
    @try {
        NSString *timing = SWTimingFromResponse(response);
        SWLog(@"[SILENT] %@: timing=%@", tag, timing ? @"found" : @"none");
        if(!timing || !SWPending) return;
        NSString *sid = [SWPending objectForKey:@"sendId"];
        if (!sid || [SWClaimedIds containsObject:[NSString stringWithFormat:@"claimed-%@", sid]]) return;

        NSMutableDictionary *claim = [SWPending mutableCopy];
        [claim setObject:timing forKey:@"timingIdentifier"];
        @try {
            id sn = [response valueForKey:@"sendUserName"];
            if (sn && ![sn isKindOfClass:NSNull.class]) [claim setObject:sn forKey:@"sendUserName"];
        } @catch (NSException *e) {}
        SWLog(@"[SILENT] %@: claiming sendId=%@", tag, sid);
        SEL op = NSSelectorFromString(@"OpenRedEnvelopesRequest:");
        if ([self respondsToSelector:op]) {
            [SWClaimedIds addObject:[NSString stringWithFormat:@"claimed-%@", sid]];
            ((void(*)(id,SEL,id))objc_msgSend)(self, op, claim);
            SWLog(@"[SILENT] OpenRedEnvelopesRequest sent via %@", tag);
        } else {
            // Try the logic manager if the controller doesn't expose it.
            SWLog(@"[SILENT] controller lacks OpenRedEnvelopesRequest");
        }
        SWPending = nil;
    } @catch (NSException *e) {
        SWLog(@"[SILENT] %@ claim exception %@", tag, e.reason);
    }
}

%hook WCRedEnvelopesReceiveControlLogic

// CMDID=3 (foreignhbreceive) response callbacks — hook all known variants.
- (void)OnReceiverQueryRedEnvelopesRequest:(id)response Error:(id)err {
    %orig;
    if(!err) SWTryClaim(self, response, @"OnReceiverQuery");
}
- (void)OnOpenRedEnvelopesRequest:(id)req Error:(id)err {
    %orig;
    SWLog(@"[SILENT] claim result err=%@ status=%@", err ? @"yes" : @"none", [req valueForKey:@"hbStatus"] ?: @"?");
}
%end



%ctor {
    NSLog(@"[swiftlet] loaded"); SWLog(@"tweak loaded");
}
