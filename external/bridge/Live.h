#pragma once
#import <AVFoundation/AVFoundation.h>
#include "Devices.h"
#include "Queue.h"
#include "Lease.h"
#include "../Adapter.h"
#include <memory>

static uint64_t monotonicTime() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

#include "Eligibility.h"

struct Live {
    bool send = false;
    std::atomic<uint64_t> gate{1}, permission{0}, last{0}, deadline{0};
    std::atomic<unsigned> users{0};
    std::atomic<bool> processing{false}, synchronized{false};
    std::unique_ptr<BridgeQueue> queue;
    uint32_t maximum = 0, hardware = 0;
    AudioDeviceID device = 0;
    AudioDeviceIOProcID io = nullptr;
    uint64_t armed = 0, started = 0, renewed = 0, timeout = 0, syncingSince = 0;
    DirectionLease lease;
    NSString *target = nil;
    NSString *reason = @"未接続";

    // A permission is valid only for its exact generation.
    void revoke() {
        gate.fetch_add(1);
    }
    bool current(uint64_t epoch, uint64_t now) {
        auto stamp = last.load();
        return permission.load()==epoch && gate.load()==epoch && now<deadline.load() && processing.load() && stamp &&
               (stamp >= now || now-stamp <= timeout);
    }
    static OSStatus callback(AudioDeviceID, const AudioTimeStamp *, const AudioBufferList *inputs,
                             const AudioTimeStamp *, AudioBufferList *outputs, const AudioTimeStamp *,
                             void *context) {
        auto &s = *static_cast<Live *>(context);
        auto mute = [&] {
            if (outputs) for (unsigned i=0;i<outputs->mNumberBuffers;i++) {
                auto &b = outputs->mBuffers[i];
                if (b.mData) memset(b.mData,0,b.mDataByteSize);
            }
        };
        mute();
        auto epoch = s.gate.load(), now = monotonicTime();
        if (!s.current(epoch,now)) return noErr;
        auto list = s.send ? outputs : inputs;
        if (!list || list->mNumberBuffers != 1) { s.revoke(); return noErr; }
        auto &b = list->mBuffers[0];
        auto p = static_cast<float *>(b.mData);
        unsigned n = b.mDataByteSize/8;
        if (!p || !n || b.mDataByteSize%8 || n>s.hardware || b.mNumberChannels!=2) {
            s.revoke();
            return noErr;
        }
        if (s.send) {
            if (!s.queue->pull(epoch,now,n,p,p+1,2) || !s.current(epoch,monotonicTime())) mute();
            s.synchronized = s.queue->open;
            if (s.queue->failed) s.revoke();
        } else if (s.current(epoch,monotonicTime())) {
            s.queue->push(epoch,now,n,p,p+1,2);
        }
        return noErr;
    }
    bool transfer(unsigned n, float *left, float *right) {
        users.fetch_add(1);
        auto epoch = gate.load();
        bool ok = false;
        if (permission.load()==epoch && processing.load()) {
            auto now = monotonicTime();
            auto previous = last.exchange(now);
            if (previous ? (now<previous || now-previous>timeout) : now>started+2000000000ULL) revoke();
            if (current(epoch,now)) {
                if (send) queue->push(epoch,now,n,left,right,1);
                else {
                    ok = queue->pull(epoch,now,n,left,right,1);
                    synchronized = queue->open;
                    if (queue->failed) revoke();
                }
                ok = ok && current(epoch,monotonicTime());
            }
        }
        users.fetch_sub(1);
        return ok;
    }
    bool matches() {
        UInt32 frames = 0;
        return eligibility::route(send,device,io) && devices::valid(device,BRIDGE_DRIVER_ID,!APP_CAPTURE) &&
            [devices::string(device,kAudioDevicePropertyDeviceUID) isEqual:target] &&
            devices::read(device,kAudioDevicePropertyBufferFrameSize,frames) && frames==hardware &&
            (send || ([NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"] &&
             [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]==AVAuthorizationStatusAuthorized));
    }
    bool closeIO() {
        revoke();
        if (io) {
            AudioDeviceStop(device,io);
            if (AudioDeviceDestroyIOProcID(device,io)) {
                reason = @"HAL 停止確認待ち";
                return false;
            }
            io = nullptr;
        }
        if (target && users.load()) return false;
        if (target) {
            bridgeRelease(this);
            if (armed) reason = @"停止しました。再接続には開始操作が必要です。";
        }
        lease.release();
        target = nil;
        armed = 0;
        queue.reset();
        return true;
    }
    bool restrictDirection() {
        if (APP_CAPTURE) return true;
        AudioHardwareIOProcStreamUsage usage{};
        usage.mIOProc = reinterpret_cast<void *>(io);
        usage.mNumberStreams = 1;
        usage.mStreamIsOn[0] = 0;
        AudioObjectPropertyAddress a{kAudioDevicePropertyIOProcStreamUsage,
            send?kAudioObjectPropertyScopeInput:kAudioObjectPropertyScopeOutput,0};
        return !AudioObjectSetPropertyData(device,&a,0,nullptr,sizeof usage,&usage);
    }
    bool arm(NSString *uid, uint32_t b) {
        if (!closeIO() || !uid.length || !b) return false;
        uint64_t old = gate.load();
        device = 0;
        for (auto d : devices::all())
            if ([devices::string(d,kAudioDevicePropertyDeviceUID) isEqual:uid]) device = d;
        reason = @"機器の署名・形式またはホストの権限を確認してください";
        if (!device || !eligibility::host(send) || !eligibility::driver() ||
            ![bridgeTargets() containsObject:uid]) return false;
        target = uid;
        maximum = b;
        timeout = std::max<uint64_t>(50000000,4ULL*b*1000000000/48000);
        reason = @"機器・権限・経路を確認してください";
        if (!devices::read(device,kAudioDevicePropertyBufferFrameSize,hardware) ||
            !hardware || hardware>1024 || !matches()) { closeIO(); return false; }
        if (!lease.acquire(send)) {
            reason = @"送受信の方向が競合しています。予約できません。";
            closeIO(); return false;
        }
        if (!bridgeReserve(this,uid)) {
            reason = @"AppCapture の設定で「取得権限を確認して準備」を実行し、音源の循環を確認してください";
            closeIO(); return false;
        }
        queue = std::make_unique<BridgeQueue>(b,hardware);
        last.store(0);
        synchronized = false;
        syncingSince = 0;
        started = renewed = monotonicTime();
        if (AudioDeviceCreateIOProcID(device,callback,this,&io) || !restrictDirection() || AudioDeviceStart(device,io) ||
            !bridgeConfirm(this,uid) || !matches() || old!=gate.load()) {
            closeIO(); return false;
        }
        armed = old;
        deadline = monotonicTime()+1000000000;
        permission.store(old);
        reason = @"処理開始待ち";
        return true;
    }
    void check() {
        if (!target) return;
        auto now = monotonicTime(), stamp = last.load();
        if (!stamp || synchronized) syncingSince = 0;
        else if (!syncingSince) syncingSince = now;
        if ((syncingSince && now>syncingSince+5000000000ULL) ||
            !armed || armed!=gate.load() || !matches() || !lease.valid() ||
            (stamp ? now>stamp+timeout : now>started+2000000000ULL) ||
            (now-renewed>=500000000 && !bridgeRenew(this,target))) {
            reason = @"停止しました。設定を確認し、再度開始してください";
            closeIO();
            return;
        }
        if (monotonicTime() >= deadline.load()) { closeIO(); return; }
        if (now-renewed>=500000000) { renewed = now; deadline = now+1000000000; }
        if (stamp) reason = synchronized ? @"接続中" : @"クロック同期中";
    }
};
