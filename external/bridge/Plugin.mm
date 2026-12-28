#import <AppKit/AppKit.h>
#include <clap/clap.h>
#include "Live.h"

#if APP_CAPTURE
#define PanelController AmasAppCaptureClapPanelV1
#else
#define PanelController AmasVirtualMixClapPanelV1
#endif
struct Instance;
@interface PanelController : NSObject
@property(nonatomic,assign) Instance *instance;
@property(nonatomic,strong) NSView *view;
@property(nonatomic,strong) NSPopUpButton *targets;
@property(nonatomic,strong) NSButton *arm;
@property(nonatomic,strong) NSTextField *status;
- (void)refresh;
- (void)update;
- (instancetype)initWithInstance:(Instance *)instance;
@end

namespace {
using Plugin = const clap_plugin_t *;
const char *receiveFeatures[] = {CLAP_PLUGIN_FEATURE_AUDIO_EFFECT,CLAP_PLUGIN_FEATURE_UTILITY,nullptr};
#if !APP_CAPTURE
const char *sendFeatures[] = {CLAP_PLUGIN_FEATURE_AUDIO_EFFECT,CLAP_PLUGIN_FEATURE_UTILITY,nullptr};
#endif
const clap_plugin_descriptor_t descriptors[] = {
#if APP_CAPTURE
    {CLAP_VERSION,"dev.amas.appcapture.receive","AppCapture Receive","amas","","","",BRIDGE_VERSION,"Stereo input",receiveFeatures}
#else
    {CLAP_VERSION,"dev.amas.virtualmix.receive","VirtualMix Receive","amas","","","",BRIDGE_VERSION,"Stereo input",receiveFeatures},
    {CLAP_VERSION,"dev.amas.virtualmix.send","VirtualMix Send","amas","","","",BRIDGE_VERSION,"Stereo output",sendFeatures}
#endif
};
}
struct Instance {
    clap_plugin_t plugin;
    const clap_host_t *host;
    Live *live = new Live;
    NSString *uid = @"";
    PanelController *panel = nil;
    NSTimer *timer = nil;
    id sleepObserver = nil;
    bool active = false, realtime = false;
    uint32_t low = 0, high = 0;
    void stop() {
        live->revoke();
        live->closeIO();
        [panel update];
    }
    void monitor() {
        if (timer) return;
        sleepObserver = [NSWorkspace.sharedWorkspace.notificationCenter
            addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:nil
            usingBlock:^(NSNotification *) { live->revoke(); }];
        timer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *) {
            live->check();
            [panel update];
        }];
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    }
    ~Instance() {
        [timer invalidate];
        if (sleepObserver) [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:sleepObserver];
        [panel.view removeFromSuperview];
        panel.instance = nullptr;
        // Keep a revoked callback context alive if Core Audio refuses destruction.
        if (live->closeIO()) delete live;
    }
};

@implementation PanelController
- (instancetype)initWithInstance:(Instance *)s {
    if (!(self=[super init])) return nil;
    _instance = s;
    _view = [[NSView alloc] initWithFrame:NSMakeRect(0,0,560,208)];
    _targets = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12,164,440,28) pullsDown:NO];
    _targets.target = self;
    _targets.action = @selector(selectTarget:);
    [_view addSubview:_targets];
    NSButton *reload = [NSButton buttonWithTitle:@"更新" target:self action:@selector(refresh)];
    reload.frame = NSMakeRect(450,164,96,28);
    [_view addSubview:reload];
    _arm = [NSButton buttonWithTitle:s->live->send?@"送信開始":@"受信開始" target:self action:@selector(start:)];
    _arm.frame = NSMakeRect(12,125,120,30);
    [_view addSubview:_arm];
    NSButton *stop = [NSButton buttonWithTitle:@"停止" target:self action:@selector(stop:)];
    stop.frame = NSMakeRect(132,125,100,30);
    [_view addSubview:stop];
    _status = [NSTextField wrappingLabelWithString:@""];
    _status.frame = NSMakeRect(16,70,528,50);
    [_view addSubview:_status];
    NSTextField *warning = [NSTextField wrappingLabelWithString:
        @"接続後の配線変更による循環は検出できない場合があります。変更前に「停止」。\n大きいブロックは遅延が増加。通知のない書き出し・バイパス前に必ず停止。"];
    warning.frame = NSMakeRect(16,10,528,54);
    [_view addSubview:warning];
    [self refresh];
    return self;
}
- (void)refresh {
    [_targets removeAllItems];
    [_targets addItemWithTitle:@"機器を選択"];
    [_targets addItemsWithTitles:bridgeTargets()];
    if (_instance->uid.length) {
        if (![_targets itemWithTitle:_instance->uid]) [_targets addItemWithTitle:_instance->uid];
        [_targets selectItemWithTitle:_instance->uid];
    }
    [self update];
}
- (void)update {
    auto &s = *_instance;
    _arm.enabled = s.active && s.realtime && s.uid.length && eligibility::host(s.live->send) && !s.live->target;
    _status.stringValue = !s.realtime ? @"リアルタイム処理通知が必要です。オフライン接続不可。" :
        !s.active ? @"ホストの有効化を待っています" :
        !s.uid.length ? @"機器を選択してください" :
        !s.live->target && !_arm.enabled ? @"ホストの署名・分離方式・入力権限を確認してください" :
        s.live->reason;
}
- (void)selectTarget:(id)sender {
    auto &s = *_instance;
    s.stop();
    s.uid = _targets.indexOfSelectedItem ? _targets.titleOfSelectedItem : @"";
    [self update];
    auto ext = static_cast<const clap_host_state_t *>(s.host->get_extension(s.host,CLAP_EXT_STATE));
    if (ext && ext->mark_dirty) ext->mark_dirty(s.host);
}
- (void)start:(id)sender {
    auto &s = *_instance;
    if (_arm.enabled && s.active && s.realtime && s.live->arm(s.uid,s.high)) {
        s.monitor();
        if (s.host->request_process) s.host->request_process(s.host);
    }
    [self update];
}
- (void)stop:(id)sender { _instance->stop(); }
@end

namespace {
Instance &get(Plugin p) { return *static_cast<Instance *>(p->plugin_data); }
bool supports(Plugin,const char *api,bool floating) {
    return !floating && api && !strcmp(api,CLAP_WINDOW_API_COCOA);
}
void destroyGUI(Plugin p) {
    auto &s = get(p);
    [s.panel.view removeFromSuperview];
    s.panel.instance = nullptr;
    s.panel = nil;
}
const clap_plugin_gui_t gui = {
    supports,
    [](Plugin,const char **api,bool *floating){ *api=CLAP_WINDOW_API_COCOA; *floating=false; return true; },
    [](Plugin p,const char *api,bool floating){
        auto &s=get(p);
        if (s.panel || !supports(p,api,floating)) return false;
        s.panel=[[PanelController alloc] initWithInstance:&s];
        return s.panel!=nil;
    },
    destroyGUI,
    [](Plugin,double){return false;},
    [](Plugin p,uint32_t *w,uint32_t *h){ *w=560; *h=208; return get(p).panel!=nil; },
    [](Plugin){return false;},
    [](Plugin,clap_gui_resize_hints_t *){return false;},
    [](Plugin,uint32_t *,uint32_t *){return false;},
    [](Plugin,uint32_t w,uint32_t h){return w==560 && h==208;},
    [](Plugin p,const clap_window_t *window){
        NSView *v=get(p).panel.view;
        if (!v || !window || !window->cocoa || !supports(p,window->api,false)) return false;
        [(__bridge NSView *)window->cocoa addSubview:v];
        return true;
    },
    [](Plugin,const clap_window_t *){return false;},
    [](Plugin,const char *){},
    [](Plugin p){auto v=get(p).panel.view; v.hidden=NO; return v!=nil;},
    [](Plugin p){auto v=get(p).panel.view; v.hidden=YES; return v!=nil;}
};

struct Header {
    uint32_t magic=0x31424d41, schema=1, descriptor, length, rate=48000, channels=2;
};
static_assert(sizeof(Header)==24 && std::endian::native==std::endian::little);
uint32_t kind(Plugin p) { return APP_CAPTURE?3:get(p).live->send?2:1; }
template<typename F> bool exact(size_t n,F f) {
    for (size_t pos=0;pos<n;) {
        int64_t done=f(pos,n-pos);
        if (done<=0 || uint64_t(done)>n-pos) return false;
        pos+=done;
    }
    return true;
}
bool save(Plugin p,const clap_ostream_t *stream) {
    if (!stream || !stream->write) return false;
    NSData *data=[get(p).uid dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length>4096-sizeof(Header)) return false;
    Header h{.descriptor=kind(p),.length=uint32_t(data.length)};
    uint8_t bytes[4096];
    memcpy(bytes,&h,sizeof h);
    [data getBytes:bytes+sizeof h length:data.length];
    return exact(sizeof h+data.length,[&](size_t i,size_t n){return stream->write(stream,bytes+i,n);});
}
bool load(Plugin p,const clap_istream_t *stream) {
    auto &s=get(p);
    s.stop();
    if (!stream || !stream->read) return false;
    uint8_t bytes[4096];
    auto read=[&](size_t i,size_t n){return stream->read(stream,bytes+i,n);};
    Header h;
    if (!exact(sizeof h,read)) return false;
    memcpy(&h,bytes,sizeof h);
    Header expected{.descriptor=kind(p),.length=h.length};
    if (memcmp(&h,&expected,sizeof h) || h.length>sizeof bytes-sizeof h ||
        !exact(h.length,read) || memchr(bytes,0,h.length)) return false;
    NSString *uid=[[NSString alloc] initWithBytes:bytes length:h.length encoding:NSUTF8StringEncoding];
    if (!uid) return false;
    s.uid=uid;
    [s.panel refresh];
    return true;
}
const clap_plugin_state_t state={save,load};
const clap_plugin_render_t render={
    [](Plugin){return true;},
    [](Plugin p,clap_plugin_render_mode mode){
        auto &s=get(p);
        s.realtime=mode==CLAP_RENDER_REALTIME;
        if (!s.realtime) s.stop();
        [s.panel update];
        return s.realtime;
    }
};
uint32_t portCount(Plugin p,bool input) { return !input || get(p).live->send; }
const clap_plugin_audio_ports_t ports={
    portCount,
    [](Plugin p,uint32_t index,bool input,clap_audio_port_info_t *info){
        if (!info || index>=portCount(p,input)) return false;
        *info={};
        strcpy(info->name,input?"Input":"Output");
        info->flags=CLAP_AUDIO_PORT_IS_MAIN;
        info->channel_count=2;
        info->port_type=CLAP_PORT_STEREO;
        info->in_place_pair=get(p).live->send?0:CLAP_INVALID_ID;
        return true;
    }
};
const void *extension(Plugin,const char *id) {
    if (!id) return nullptr;
    if (!strcmp(id,CLAP_EXT_AUDIO_PORTS)) return &ports;
    if (!strcmp(id,CLAP_EXT_RENDER)) return &render;
    if (!strcmp(id,CLAP_EXT_GUI)) return &gui;
    if (!strcmp(id,CLAP_EXT_STATE)) return &state;
    return nullptr;
}
bool valid(const clap_audio_buffer_t *b) {
    return b && b->channel_count==2 && !b->data64 && b->data32 && b->data32[0] &&
           b->data32[1] && b->data32[0]!=b->data32[1];
}
clap_process_status process(Plugin p,const clap_process_t *a) {
    auto &s=get(p);
    auto &live=*s.live;
    if (!a || !s.active || !live.processing.load() || a->frames_count<s.low || a->frames_count>s.high ||
        a->audio_outputs_count!=1 || !valid(a->audio_outputs) || a->audio_inputs_count!=unsigned(live.send) ||
        (live.send && !valid(a->audio_inputs))) {
        live.revoke();
        return CLAP_PROCESS_ERROR;
    }
    auto &out=*a->audio_outputs;
    auto n=a->frames_count;
    auto y=out.data32;
    out.constant_mask=0;
    if (live.send) {
        auto x=a->audio_inputs->data32;
        if (x[0]==y[1] || x[1]==y[0]) { live.revoke(); return CLAP_PROCESS_ERROR; }
        for (unsigned c=0;c<2;c++) if (x[c]!=y[c]) memmove(y[c],x[c],n*sizeof(float));
        live.transfer(n,y[0],y[1]);
    } else if (!live.transfer(n,y[0],y[1])) {
        for (unsigned c=0;c<2;c++) memset(y[c],0,n*sizeof(float));
        out.constant_mask=3;
    }
    return CLAP_PROCESS_CONTINUE;
}
Plugin create(const clap_plugin_factory_t *,const clap_host_t *host,const char *id) {
    if (!host || !host->get_extension || !clap_version_is_compatible(host->clap_version) || !id) return nullptr;
    for (auto &d:descriptors) if (!strcmp(id,d.id)) {
        Instance *s=new Instance;
        s->host=host;
        s->live->send=&d!=descriptors;
        s->plugin={&d,s,
            [](Plugin){return true;},
            [](Plugin p){delete &get(p);},
            [](Plugin p,double rate,uint32_t lo,uint32_t hi){
                auto &s=get(p);
                if (s.active || rate!=48000 || !lo || lo>hi || hi>2048) return false;
                s.low=lo; s.high=hi; s.active=true;
                [s.panel update];
                return true;
            },
            [](Plugin p){auto &s=get(p); s.active=false; s.live->processing=false; s.stop();},
            [](Plugin p){auto &s=get(p); return s.active && !s.live->processing.exchange(true);},
            [](Plugin p){auto l=get(p).live; l->revoke(); l->processing=false;},
            [](Plugin p){get(p).live->revoke();},
            process,extension,[](Plugin){}
        };
        return &s->plugin;
    }
    return nullptr;
}
const clap_plugin_factory_t factory={
    [](const clap_plugin_factory_t *)->uint32_t{return std::size(descriptors);},
    [](const clap_plugin_factory_t *,uint32_t i)->const clap_plugin_descriptor_t *{
        return i<std::size(descriptors)?&descriptors[i]:nullptr;
    },create
};
}
extern "C" CLAP_EXPORT const clap_plugin_entry_t clap_entry={
    CLAP_VERSION,[](const char *){return true;},[](){},
    [](const char *id)->const void *{return id && !strcmp(id,CLAP_PLUGIN_FACTORY_ID)?&factory:nullptr;}
};
