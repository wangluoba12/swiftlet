//  swiftlet
//  Tweak for WeChat 8.0.81 (com.tencent.qy.xin)
//
//  Two parts:
//   1) passive automatic collection of "lucky-money" style app-messages
//   2) a settings entry inside WeChat: Me -> Settings -> "Swiftlet"
//
//  All of our own symbols are neutrally named; the only WeChat class/selector
//  names below are the real ones that must be referenced so the hooks bind.

#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <mach-o/dyld.h>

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
    return [SWLogs() componentsJoinedByString:@"\n"];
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
static NSString *SWSource(id wrap){
    for(NSString *k in @[@"m_nsMsgSource",@"msgSource"]){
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
static NSString *SWPushBody(id wrap){
    for(NSString *k in @[@"m_nsPushBody",@"pushBody",@"m_nsDes"]){
        @try{ id v=[wrap valueForKey:k]; if([v isKindOfClass:NSString.class]) return v; }@catch(__unused NSException *e){}
    }
    return nil;
}
static NSString *SWNativeURL(id wrap){
    for(NSString *k in @[@"m_nsUrl",@"m_nativeUrl",@"nativeUrl",@"url"]){
        @try{ id v=[wrap valueForKey:k]; if([v isKindOfClass:NSString.class]) return v; }@catch(__unused NSException *e){}
    }
    return nil;
}

// Lucky-money app messages carry "weixin://weixinhongbao" (seen in ref dylib),
// or a redenv system node. Strict enough to avoid ordinary links.
static BOOL SWIsTargetMessage(id wrap){
    if(!wrap) return NO;
    NSString *content=SWContent(wrap) ?: @"";
    NSString *source=SWSource(wrap) ?: @"";
    NSString *url=SWNativeURL(wrap) ?: @"";
    if([content rangeOfString:@"weixin://weixinhongbao"].location!=NSNotFound) return YES;
    if([url rangeOfString:@"weixinhongbao"].location!=NSNotFound) return YES;
    if([source rangeOfString:@"redenv"].location!=NSNotFound) return YES;
    if([content rangeOfString:@"<redenv"].location!=NSNotFound) return YES;
    // relaxed: any mention of lucky-money keywords in push body or content
    NSString *push=SWPushBody(wrap) ?: @"";
    if([push rangeOfString:@"红包"].location!=NSNotFound) return YES;
    if([content rangeOfString:@"红包"].location!=NSNotFound) return YES;
    return NO;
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
// Extract the text of the first <tag>...</tag> in the message XML.
static NSString *SWXMLValue(NSString *xml, NSString *tag){
    if(!xml.length || !tag.length) return nil;
    NSString *open=[NSString stringWithFormat:@"<%@>", tag];
    NSRange r=[xml rangeOfString:open];
    if(r.location==NSNotFound) return nil;
    NSUInteger start=r.location+r.length;
    NSString *close=[NSString stringWithFormat:@"</%@>", tag];
    NSRange cr=[xml rangeOfString:close options:0 range:NSMakeRange(start, xml.length-start)];
    if(cr.location==NSNotFound) return nil;
    NSString *v=[xml substringWithRange:NSMakeRange(start, cr.location-start)];
    v=[v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // unwrap <![CDATA[ ... ]]>
    if([v hasPrefix:@"<![CDATA["] && [v hasSuffix:@"]]>"] && v.length>12)
        v=[v substringWithRange:NSMakeRange(9, v.length-12)];
    return v;
}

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

static void SWPerform(id wrap){
    if(!swOn() || !swAuto()) return;
    SWLog(@"hit message: content=%@ sender=%@", SWContent(wrap) ?: @"", SWSender(wrap) ?: @"");
    NSString *content=SWContent(wrap) ?: @"";
    NSString *sender=SWSender(wrap) ?: @"";
    if(SWHitAny(content, swStr(kTitleKW))) return;
    if(SWHitAny(sender, swStr(kSenderKW))) return;

    // One envelope = one request. The same message arrives through several
    // CMessageMgr callbacks; claim it only the first time (keyed by nativeUrl).
    static NSMutableSet *claimed = nil;
    if (!claimed) claimed = [NSMutableSet set];
    NSString *claimKey = SWNativeURL(wrap) ?: @"";
    if (!claimKey.length) claimKey = [NSString stringWithFormat:@"%@|%@", sender, content];
    if ([claimed containsObject:claimKey]) return;
    [claimed addObject:claimKey];

    void (^fire)(void) = ^{
        @try{
            // 1. The real request fields live in the message body XML (<wcpayinfo>).
            //    m_oWCPayInfoItem is nil for these messages, so parse the XML text.
            NSString *xml = SWContent(wrap) ?: @"";
            NSString *nativeUrl=nil,*sendId=nil;
            NSInteger innerMsgType=1, channelId=1;
            nativeUrl = SWXMLValue(xml, @"nativeurl");
            if(!nativeUrl){
                id payItem=nil; @try{ payItem=[wrap valueForKey:@"m_oWCPayInfoItem"]; }@catch(__unused NSException *e){}
                @try{ nativeUrl=[payItem valueForKey:@"m_c2cNativeUrl"]; }@catch(__unused NSException *e){}
            }
            sendId = SWXMLValue(xml, @"paymsgid");
            NSString *mt = SWXMLValue(xml, @"msgtype");
            if(mt) innerMsgType = [mt integerValue];
            NSString *ch = SWXMLValue(xml, @"channelid");
            if(ch) channelId = [ch integerValue];
            if(!sendId && nativeUrl){
                NSURLComponents *c=[NSURLComponents componentsWithString:nativeUrl];
                for(NSURLQueryItem *q in c.queryItems){
                    if([q.name isEqualToString:@"sendid"]){ sendId=q.value; break; }
                }
            }
            SWLog(@"fields nativeUrl=%ld chars sendId=%@ innerMsgType=%ld channelId=%ld",
                  (long)nativeUrl.length, sendId?:@"nil", (long)innerMsgType, (long)channelId);

            // 2. build the control data exactly like the reference
            Class DC=NSClassFromString(@"WCRedEnvelopesControlData");
            if(!DC){ SWLog(@"WCRedEnvelopesControlData class missing"); return; }
            id data=[[DC alloc] init];
            // Dump every setter/selector the class really exposes so we stop guessing.
            @try {
                unsigned int mc = 0;
                Method *ml = class_copyMethodList(DC, &mc);
                NSMutableString *ms = [NSMutableString string];
                for (unsigned int i = 0; i < mc && i < 80; i++) {
                    [ms appendFormat:@"%s ", sel_getName(method_getName(ml[i]))];
                }
                if (ml) free(ml);
                SWLog(@"ControlData methods(%u): %@", mc, ms);
                unsigned int pc = 0;
                objc_property_t *pl = class_copyPropertyList(DC, &pc);
                NSMutableString *ps = [NSMutableString string];
                for (unsigned int i = 0; i < pc && i < 80; i++) {
                    [ps appendFormat:@"%s ", property_getName(pl[i])];
                }
                if (pl) free(pl);
                SWLog(@"ControlData props(%u): %@", pc, ps);
            } @catch (NSException *e) { SWLog(@"dump ex %@", e.reason); }

            // Fill the fields the class actually accepts.
            #define SWSET(KEY, VAL) do { \
                SEL _s=NSSelectorFromString([@"set" stringByAppendingString:KEY]); \
                if([data respondsToSelector:_s]) { \
                    ((void(*)(id,SEL,id))objc_msgSend)(data,_s,(VAL)); \
                    SWLog(@"set %@ ok", KEY); \
                } \
            } while(0)
            if(wrap) SWSET(@"M_oSelectedMessageWrap", wrap);
            if(nativeUrl) SWSET(@"NativeUrl", nativeUrl);
            if(sendId) SWSET(@"SendId", sendId);
            if(nativeUrl) SWSET(@"M_c2cNativeUrl", nativeUrl);
            if(sendId) SWSET(@"M_nsPayMsgID", sendId);
            SWSET(@"MsgType", @(innerMsgType));
            SWSET(@"ChannelId", @(channelId));
            #undef SWSET
            SWLog(@"controlData built: %@", NSStringFromClass([data class]));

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
            // startLogic is the proven claim entry, but it shows the envelope
            // view. Run it on the main thread so it never crashes, and let the
            // view hook below suppress the UI.
            SEL start=NSSelectorFromString(@"startLogic");
            SWLog(@"logic=%@ responds startLogic=%d", NSStringFromClass([logic class]), (int)[logic respondsToSelector:start]);
            if([logic respondsToSelector:start]){
                dispatch_async(dispatch_get_main_queue(), ^{
                    @try { ((void(*)(id,SEL))objc_msgSend)(logic,start); }
                    @catch(NSException *e){ SWLog(@"startLogic ex %@", e.reason); }
                });
                SWLog(@"startLogic queued on main thread");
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
    SWLog(@"AsyncOnPreAddMsg msgType=%ld content=%@", (long)[wrap performSelector:@selector(m_uiMessageType)], SWContent(wrap) ?: @"");
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}

- (void)AddMsg:(id)arg1 MsgWrap:(id)wrap {
    %orig;
    SWLog(@"AddMsg msgType=%ld content=%@", (long)[wrap performSelector:@selector(m_uiMessageType)], SWContent(wrap) ?: @"");
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}

- (void)onNewSyncNotAddDBMessage:(id)wrap {
    %orig;
    SWLog(@"onNewSyncNotAddDBMessage msgType=%ld content=%@", (long)[wrap performSelector:@selector(m_uiMessageType)], SWContent(wrap) ?: @"");
    if(SWIsTargetMessage(wrap)) SWPerform(wrap);
}

%end

// PKC's real trigger: the receive home view refreshes its data, and the open
// action is invoked on its delegate. Hook that refresh and do the same.
%hook WCRedEnvelopesReceiveHomeView

- (void)refreshViewWithData:(id)data {
    %orig;
    if (swOn() && swAuto()) {
        SWLog(@"refresh seen (silent mode: no UI action)");
    }
}

- (void)didMoveToWindow {
    %orig;
    if (swOn() && swAuto()) {
        SWLog(@"home view attached to window -> hiding");
        UIView *v = (UIView *)self;
        v.hidden = YES;
        v.alpha = 0;
    }
}

%end

// The real receive logic controller: hook its entry points to capture the
// instance, then trigger the open action on it.
// Silent mode: never present the envelope detail page on screen.
// NOTE: do NOT block presentViewController globally - that also kills the
// user's own manual taps. Silent claiming is handled in the home-view hooks.


%hook WCRedEnvelopesReceiveControlLogic

- (void)startLogic {
    %orig;
    SWLog(@"startLogic (log only)");
}

- (void)setRedEnvelopesDetailView:(id)view {
    %orig;
    SWLog(@"setRedEnvelopesDetailView (log only)");
}

- (void)OnOpenRedEnvelopesRequest:(id)req Error:(id)err {
    %orig;
    SWLog(@"OnOpenRedEnvelopesRequest Error callback");
}

%end

%ctor {
    NSLog(@"[swiftlet] loaded"); SWLog(@"tweak loaded");
}
