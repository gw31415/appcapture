#import <AppKit/AppKit.h>
#include <clap/clap.h>
#include <dlfcn.h>
#include <cassert>
#include <thread>
#include "Lease.h"
#include "Queue.h"
#include "../Adapter.h"
#include "Eligibility.h"

struct Stream {
    std::vector<uint8_t> bytes;
    size_t offset = 0;
    int error = 0;
    clap_ostream_t out{this,[](const clap_ostream_t *o,const void *data,uint64_t n)->int64_t {
        auto &s=*static_cast<Stream *>(o->ctx);
        if (s.error) return s.error<0?s.error:n+1;
        auto b=static_cast<const uint8_t *>(data);
        size_t count=std::min<uint64_t>(3,n);
        s.bytes.insert(s.bytes.end(),b,b+count);
        return count;
    }};
    clap_istream_t in{this,[](const clap_istream_t *i,void *data,uint64_t n)->int64_t {
        auto &s=*static_cast<Stream *>(i->ctx);
        if (s.error) return s.error<0?s.error:n+1;
        if (s.offset>=s.bytes.size()) return 0;
        size_t count=std::min<uint64_t>({2,n,s.bytes.size()-s.offset});
        memcpy(data,s.bytes.data()+s.offset,count);
        s.offset+=count;
        return count;
    }};
};
static void exercise(const clap_plugin_factory_t *f,unsigned index) {
    const clap_host_t host={CLAP_VERSION,nullptr,"Test","amas","","1",
        [](const clap_host_t *,const char *)->const void *{return nullptr;},nullptr,nullptr,nullptr};
    auto desc=f->get_plugin_descriptor(f,index);
    auto p=f->create_plugin(f,&host,desc->id);
    assert(p && p->init(p));
    auto ports=static_cast<const clap_plugin_audio_ports_t *>(p->get_extension(p,CLAP_EXT_AUDIO_PORTS));
    auto render=static_cast<const clap_plugin_render_t *>(p->get_extension(p,CLAP_EXT_RENDER));
    auto state=static_cast<const clap_plugin_state_t *>(p->get_extension(p,CLAP_EXT_STATE));
    auto gui=static_cast<const clap_plugin_gui_t *>(p->get_extension(p,CLAP_EXT_GUI));
    assert(ports && render && state && gui);
    assert(ports->count(p,true)==index && ports->count(p,false)==1);
    clap_audio_port_info_t info;
    assert(ports->get(p,0,false,&info) && info.id==0 && info.channel_count==2 &&
           info.in_place_pair==(index?0:CLAP_INVALID_ID));
    assert(!p->activate(p,44100,1,1024) && !p->activate(p,48000,0,2048) &&
           !p->activate(p,48000,1,2049) && p->activate(p,48000,1,2048));
    assert(render->has_hard_realtime_requirement(p));
    for (int cycle=0;cycle<2;cycle++) {
        NSView *parent=[[NSView alloc] initWithFrame:NSMakeRect(0,0,560,208)];
        clap_window_t window{.api=CLAP_WINDOW_API_COCOA,.cocoa=(__bridge void *)parent};
        assert(gui->create(p,window.api,false) && gui->set_parent(p,&window) && gui->show(p));
        assert(parent.subviews.count==1 && gui->hide(p));
        gui->destroy(p);
        assert(parent.subviews.count==0);
    }
    Stream s;
    assert(state->save(p,&s.out) && s.bytes.size()==24);
    s.bytes[12]=3;
    s.bytes.insert(s.bytes.end(),{'u','i','d'});
    assert(state->load(p,&s.in));
    for (int i:{0,4,8,12,16,20,24,25,26}) {
        Stream bad;
        bad.bytes=s.bytes;
        bad.bytes[i]=i>=24?0:255;
        assert(!state->load(p,&bad.in));
    }
    for (int err:{-1,1}) {
        Stream bad;
        bad.error=err;
        assert(!state->save(p,&bad.out) && !state->load(p,&bad.in));
    }
    Stream truncated;
    truncated.bytes=s.bytes;
    truncated.bytes.pop_back();
    assert(!state->load(p,&truncated.in));
    Stream check;
    assert(state->save(p,&check.out) && check.bytes==s.bytes);
    assert(render->set(p,CLAP_RENDER_REALTIME) && p->start_processing(p));
    float x[2][2048],y[2][2048];
    float *in[]={x[0],x[1]}, *out[]={y[0],y[1]};
    for (int c=0;c<2;c++) for (int i=0;i<2048;i++) x[c][i]=(c?-1:1)*i/2048.f;
    clap_audio_buffer_t input{in,nullptr,2,0,0},output{out,nullptr,2,0,0};
    clap_process_t a{};
    a.audio_inputs_count=index; a.audio_outputs_count=1;
    a.audio_inputs=&input; a.audio_outputs=&output;
    for (int pass=0;pass<2;pass++) {
        if (pass) assert(!render->set(p,CLAP_RENDER_OFFLINE));
        for (unsigned n:{1,15,32,64,128,255,256,257,480,1024,2048}) {
            a.frames_count=n;
            memset(y,0xff,sizeof y);
            output.data32=out;
            assert(p->process(p,&a)==CLAP_PROCESS_CONTINUE);
            for (unsigned c=0;c<2;c++) for (unsigned i=0;i<n;i++)
                assert(y[c][i]==(index?x[c][i]:0));
            if (index) {
                output.data32=in;
                assert(p->process(p,&a)==CLAP_PROCESS_CONTINUE && !memcmp(x,y,n*sizeof(float)));
            }
        }
        p->reset(p);
    }
    output.channel_count=1;
    assert(p->process(p,&a)==CLAP_PROCESS_ERROR);
    p->deactivate(p);
    p->destroy(p);
    printf("%s passed\n",desc->id);
}
static void publicationBoundaries() {
    BridgeQueue q(64,64);
    float l[64]{}, r[64]{};
    // Multiple pushes per pull, a wrap and an empty callback at the boundary.
    q.read = q.write = q.mask-3;
    assert(q.push(1,10,7,l,r,1) && q.push(1,11,13,l,r,1));
    assert(q.push(1,12,0,nullptr,nullptr,1));
    assert(!q.pull(1,13,20,l,r,1));
    assert(q.first == 11 && q.base == q.mask-3+7 && q.read == q.write);
    while (q.push(1,14,64,l,r,1)) {}
    assert(!q.pull(1,15,64,l,r,1) && q.failures == 1 && q.read == q.write);
}
static void alignedPlayback() {
    for (bool revoke : {false,true}) {
        BridgeQueue q(64,64);
        q.measured = true;
        q.estimate = 1;
        q.read = q.write = q.mask-3;
        float input[512]{}, output[16]{};
        for (int i=0; i<8; ++i) input[i] = (i+1)/8.f;
        assert(q.push(1,10,8,input,input+8,1));
        assert(q.push(revoke?2:1,11,q.target-8,input,input,1));
        assert(q.pull(1,12,8,output,output+1,2) == !revoke);
        if (revoke) {
            assert(q.failures == 1 && q.read == q.write);
        } else {
            assert(q.read == q.mask-3+8 && q.fraction == 0);
            for (int i=0; i<8; ++i)
                assert(output[2*i] == input[i] && output[2*i+1] == 0);
        }
    }
}
static void simulate(unsigned b,unsigned h,int ppm) {
    BridgeQueue q(b,h);
    float source[2048],l[2048],r[2048];
    std::fill_n(source,2048,0.25f);
    uint64_t produced=0,consumed=0;
    bool heard=false;
    double rate=48000*(1+ppm*1e-6);
    while (consumed<48000*12) {
        if (produced/rate <= consumed/48000.) {
            assert(q.push(7,1+llround(produced*1e9/rate),b,source,source,1));
            produced+=b;
        } else {
            bool ok=q.pull(7,1+llround(consumed*1e9/48000),h,l,r,1);
            if (ok) {
                heard=true;
                assert(l[0]==0.25f && r[h-1]==0.25f);
            }
            consumed+=h;
        }
    }
    if (!heard || q.failed || q.failures)
        fprintf(stderr,"B=%u H=%u ppm=%d failures=%u\n",b,h,ppm,q.failures);
    assert(heard && !q.failed && !q.failures);
}
int main(int argc,char **argv) {
    @autoreleasepool {
        assert(argc==2);
        [NSApplication sharedApplication];
        NSLog(@"Targets %@ driver signed %d",bridgeTargets(),eligibility::driver());
        DirectionLease first,second,third;
        assert(first.acquire(false) && second.acquire(false) && !third.acquire(true));
        first.release(); second.release();
        assert(third.acquire(true) && !first.acquire(false));
        third.release();
        publicationBoundaries();
        alignedPlayback();
        for (unsigned b:{1,15,32,64,128,256,480,1024,2048})
            for (unsigned h:{1,15,32,64,128,256,480,1024})
                for (int ppm:{-500,500}) {simulate(b,h,ppm); simulate(h,b,ppm);}
        void *lib=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
        if (!lib) fprintf(stderr,"%s\n",dlerror());
        assert(lib);
        auto e=static_cast<const clap_plugin_entry_t *>(dlsym(lib,"clap_entry"));
        assert(e && e->init(argv[1]) && e->init(argv[1]));
        auto f=static_cast<const clap_plugin_factory_t *>(e->get_factory(CLAP_PLUGIN_FACTORY_ID));
        assert(f && f->get_plugin_count(f)==(APP_CAPTURE?1:2));
        std::thread reader([&]{for (int i=0;i<1000;i++) assert(f->get_plugin_descriptor(f,0));});
        for (unsigned i=0;i<f->get_plugin_count(f);i++) exercise(f,i);
        reader.join();
        e->deinit(); e->deinit();
    }
}
