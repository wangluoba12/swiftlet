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
// ==== silent claim helpers ====
// Parse <tag><![CDATA[value]]></tag> (or plain text) from the message XML.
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

// Read a field from either an NSDictionary or a model object via KVC.
static id SWValue(id obj, NSString *key) {
    if (!obj || !key) return nil;
    if ([obj isKindOfClass:NSDictionary.class]) {
        id v = [(NSDictionary *)obj objectForKey:key];
        if (v) return v;
    }
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}

static id SWService(NSString *name) {
    id center = nil;
    @try {
        Class C = NSClassFromString(@"MMServiceCenter");
        if (C && [C respondsToSelector:NSSelectorFromString(@"defaultCenter")])
            center = [C performSelector:NSSelectorFromString(@"defaultCenter")];
        if (center && [center respondsToSelector:NSSelectorFromString(@"getService:")])
            return [center performSelector:NSSelectorFromString(@"getService:") withObject:NSClassFromString(name)];
    } @catch (NSException *e) {}
    return nil;
}

// sendId -> control data, so a late response can be matched to its own envelope.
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

// KVC boxes WeChat's scalar message type. Unknown types must not trigger actions.
static long long SWMessageType(id wrap){
    @try {
        id value = [wrap valueForKey:@"m_uiMessageType"];
        if ([value isKindOfClass:NSNumber.class]) return [value longLongValue];
    } @catch (NSException *e) {}
    return -1;
}

static BOOL SWIsTargetMessage(id wrap){
    if (!wrap) return NO;
    NSString *content = SWContent(wrap);
    return sw_message_is_observed_candidate(SWMessageType(wrap), content.UTF8String) != 0;
}

#pragma mark - the action

// Non-UI receive path used by the reference tweak: start the receive logic on
// WCRedEnvelopesControlMgr. Its check response supplies the timing token; the
// response callback then calls the open action directly. No view, no tap.
static void SWPerform(id wrap){
    if(!swOn() || !swAuto()) return;
    NSString *content = SWContent(wrap) ?: @"";
    NSString *sender = SWSender(wrap) ?: @"";
    if (SWHitAny(content, swStr(kTitleKW))) return;
    if (SWHitAny(sender, swStr(kSenderKW))) return;

    @try {
        NSString *nativeUrl = SWXMLValue(content, @"nativeurl");
        NSString *sendId = SWXMLValue(content, @"paymsgid");
        if (!sendId && nativeUrl) {
            NSURLComponents *c = [NSURLComponents componentsWithString:nativeUrl];
            for (NSURLQueryItem *q in c.queryItems) {
                if ([q.name isEqualToString:@"sendid"] || [q.name isEqualToString:@"paymsgid"]) { sendId = q.value; break; }
            }
        }
        SWLog(@"[SILENT] step1 parse: url=%ld chars sendId=%@ sender=%@", (long)nativeUrl.length, sendId.length ? @"yes" : @"no", sender.length ? @"yes" : @"no");
        if (!nativeUrl.length || !sendId.length) { SWLog(@"[SILENT] skip: missing url/sendId"); return; }

        @synchronized(SWDoneIds()) {
            if ([SWDoneIds() containsObject:sendId]) { SWLog(@"[SILENT] skip duplicate"); return; }
        }

        Class DC = NSClassFromString(@"WCRedEnvelopesControlData");
        Class CM = NSClassFromString(@"WCRedEnvelopesControlMgr");
        if (!DC || !CM) { SWLog(@"[SILENT] receive classes missing DC=%d CM=%d", DC?1:0, CM?1:0); return; }

        id data = [[DC alloc] init];
        SEL setWrap = NSSelectorFromString(@"setM_oSelectedMessageWrap:");
        if ([data respondsToSelector:setWrap] && wrap)
            ((void(*)(id,SEL,id))objc_msgSend)(data, setWrap, wrap);

        id mgr = SWService(@"WCRedEnvelopesControlMgr");
        SEL start = NSSelectorFromString(@"startReceiveRedEnvelopesLogic:Data:");
        SWLog(@"[SILENT] step2 mgr=%@ respondsStart=%d", mgr ? NSStringFromClass([mgr class]) : @"nil", (int)(mgr && [mgr respondsToSelector:start]));
        if (!mgr || ![mgr respondsToSelector:start]) { SWLog(@"[SILENT] ControlMgr/start selector unavailable"); return; }

        @synchronized(SWPending()) { [SWPending() setObject:data forKey:sendId]; }
        int ret = ((int(*)(id,SEL,id,id))objc_msgSend)(mgr, start, nil, data);
        SWLog(@"[SILENT] receive logic started ret=%d sendId=%@", ret, sendId);
    } @catch (NSException *e) {
        SWLog(@"[SILENT] start exception %@", e.reason);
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

// No UI hooks: silent claims never open or tap an envelope view.

// The check response carries the server token. Claim directly from it.
%hook WCRedEnvelopesReceiveControlLogic

static void SWClaimFromResponse(id self, id response, id err, NSString *tag) {
    SWLog(@"[SILENT] step3 callback=%@ resp=%@ err=%@", tag, response ? @"yes" : @"nil", err ? @"yes" : @"none");
    if (!swOn() || !swAuto() || err) return;
    @try {
        NSString *sendId = SWValue(response, @"sendId");
        SWLog(@"[SILENT]   sendId=%@ token=%@ user=%@ status=%@", sendId.length ? @"yes" : @"no",
              ([SWValue(response, @"timingIdentifier") length] ? @"yes" : @"no"),
              ([SWValue(response, @"sendUserName") length] ? @"yes" : @"no"),
              SWValue(response, @"receiveStatus") ?: @"?");
        if (![sendId isKindOfClass:NSString.class] || !sendId.length) return;
        id data = nil;
        @synchronized(SWPending()) {
            data = [SWPending() objectForKey:sendId];
            [SWPending() removeObjectForKey:sendId];
        }
        if (!data) { SWLog(@"[SILENT]   no pending for this sendId (callback may be for manual/other)"); return; }

        NSString *timing = SWValue(response, @"timingIdentifier");
        NSString *userName = SWValue(response, @"sendUserName");
        if (![timing isKindOfClass:NSString.class] || !timing.length ||
            ![userName isKindOfClass:NSString.class] || !userName.length) {
            SWLog(@"[SILENT]   missing token/user, cannot claim");
            return;
        }

        NSString *content = nil;
        @try { content = [[data valueForKey:@"m_oSelectedMessageWrap"] valueForKey:@"m_nsContent"]; } @catch (NSException *e) {}
        NSString *nativeUrl = SWXMLValue(content ?: @"", @"nativeurl");
        if (!nativeUrl.length) { SWLog(@"[SILENT] no nativeUrl for claim"); return; }

        NSMutableDictionary *claim = [NSMutableDictionary dictionaryWithDictionary:@{
            @"msgType":@1, @"channelId":@1, @"nativeUrl":nativeUrl,
            @"sendId":sendId, @"timingIdentifier":timing,
            @"sendUserName":userName, @"sessionUserName":userName
        }];
        @synchronized(SWDoneIds()) { [SWDoneIds() addObject:sendId]; }

        SEL op = NSSelectorFromString(@"OpenRedEnvelopesRequest:");
        if ([self respondsToSelector:op]) {
            ((void(*)(id,SEL,id))objc_msgSend)(self, op, claim);
            SWLog(@"[SILENT] direct claim sent sendId=%@", sendId);
        } else {
            SWLog(@"[SILENT] OpenRedEnvelopesRequest unavailable");
        }
    } @catch (NSException *e) {
        SWLog(@"[SILENT] claim exception %@", e.reason);
    }
}

- (void)OnReceiverQueryRedEnvelopesRequest:(id)response Error:(id)err {
    %orig;
    SWClaimFromResponse(self, response, err, @"OnReceiverQuery");
}

- (void)OnQueryRedEnvelopesDetailRequest:(id)response Error:(id)err {
    %orig;
    SWClaimFromResponse(self, response, err, @"OnQueryDetail");
}

- (void)OnContinueOpenRedEnvelopesRequest:(id)response {
    %orig;
    SWClaimFromResponse(self, response, nil, @"OnContinueOpen");
}

- (void)OnOpenRedEnvelopesRequest:(id)req Error:(id)err {
    %orig;
    SWLog(@"[SILENT] claim result err=%@ status=%@", err ? @"yes" : @"none", SWValue(req, @"hbStatus") ?: @"?");
}

%end

%ctor {
    NSLog(@"[swiftlet] loaded"); SWLog(@"tweak loaded");
}
