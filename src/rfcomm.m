#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#include <stdio.h>
#include <unistd.h>
#include <stdint.h>
#include <stdlib.h>
@interface BridgeDelegate : NSObject <IOBluetoothRFCOMMChannelDelegate>
@property BOOL sdpPending;
@property BOOL sdpDone;
@property IOReturn sdpStatus;
@property size_t packetCount;
@property size_t chunkSize;
@property size_t totalLength;
@property size_t completeCount;
@property size_t completeBytes;
@property unsigned char *completeFlags;
@property IOReturn writeFailure;
@property BOOL closed;
@end
@implementation BridgeDelegate
- (void)sdpQueryComplete:(IOBluetoothDevice *)device status:(IOReturn)status {
    self.sdpStatus = status;
    self.sdpDone = YES;
    self.sdpPending = NO;
}
- (void)rfcommChannelData:(IOBluetoothRFCOMMChannel *)channel data:(void *)p length:(size_t)n {
    fprintf(stderr, "Printer returned %zu bytes over RFCOMM.\n", n);
}
- (void)rfcommChannelClosed:(IOBluetoothRFCOMMChannel *)channel {
    self.closed=YES;
    fprintf(stderr, "RFCOMM channel closed.\n");
}
- (void)recordWrite:(void *)refcon status:(IOReturn)status {
    if (status != kIOReturnSuccess) { self.writeFailure=status; return; }
    size_t i=(size_t)(uintptr_t)refcon;
    if (!i || i>self.packetCount || !self.completeFlags) return;
    i--;
    if (self.completeFlags[i]) return;
    self.completeFlags[i]=1;
    size_t offset=i*self.chunkSize;
    size_t n=self.totalLength-offset;
    if (n>self.chunkSize) n=self.chunkSize;
    self.completeCount++;
    self.completeBytes+=n;
}
- (void)rfcommChannelWriteComplete:(IOBluetoothRFCOMMChannel *)channel refcon:(void *)refcon status:(IOReturn)status {
    [self recordWrite:refcon status:status];
}
- (void)rfcommChannelWriteComplete:(IOBluetoothRFCOMMChannel *)channel refcon:(void *)refcon status:(IOReturn)status bytesWritten:(size_t)written {
    size_t i=(size_t)(uintptr_t)refcon;
    if (status==kIOReturnSuccess && i && i<=self.packetCount) {
        size_t expected=self.totalLength-(i-1)*self.chunkSize;
        if (expected>self.chunkSize) expected=self.chunkSize;
        if (written!=expected) { self.writeFailure=kIOReturnUnderrun; return; }
    }
    [self recordWrite:refcon status:status];
}
@end
static void pump(double s) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]];
}
void bridge_list_paired(void) {
    @autoreleasepool {
        for (IOBluetoothDevice *device in [IOBluetoothDevice pairedDevices]) {
            printf("%s\t%s\n", [device.addressString UTF8String], [device.name ?: @"Unknown" UTF8String]);
        }
    }
}
static BluetoothRFCOMMChannelID find_channel(IOBluetoothDevice *device) {
    IOBluetoothSDPServiceRecord *record=[device getServiceRecordForUUID:[IOBluetoothSDPUUID uuid16:0x1101]];
    BluetoothRFCOMMChannelID channel=0;
    if (record && [record getRFCOMMChannelID:&channel] == kIOReturnSuccess && channel>=1 && channel<=30) return channel;
    return 0;
}
static BluetoothRFCOMMChannelID discover(IOBluetoothDevice *device, BridgeDelegate *delegate) {
    delegate.sdpDone=NO;
    delegate.sdpStatus=kIOReturnSuccess;
    fprintf(stderr,"Discovering SPP service via SDP...\n");
    delegate.sdpPending=YES;
    IOReturn rc=[device performSDPQuery:delegate];
    if (rc!=kIOReturnSuccess) {
        delegate.sdpPending=NO;
        return 0;
    }
    double deadline=[NSProcessInfo processInfo].systemUptime+20.0;
    while (!delegate.sdpDone && [NSProcessInfo processInfo].systemUptime<deadline) {
        pump(0.05); usleep(10000);
    }
    if (!delegate.sdpDone || delegate.sdpStatus!=kIOReturnSuccess) return 0;
    return find_channel(device);
}
uint8_t bridge_probe_spp(const char *address) {
    @autoreleasepool {
        IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:[NSString stringWithUTF8String:address]];
        if (![device isPaired]) {
            fprintf(stderr, "The selected device is not paired.\n");
            return 0;
        }
        // This delegate belongs to the short-lived CLI process. A timed-out
        // SDP query can still deliver a completion before the process exits.
        BridgeDelegate *delegate = [[BridgeDelegate alloc] init];
        uint8_t channel = discover(device, delegate);
        if (!delegate.sdpPending) [delegate release];
        return channel;
    }
}

int bridge_native_send(const char *address, uint8_t fallback, uint8_t window,
                       const unsigned char *bytes, size_t length, uint8_t *used_channel) {
    @autoreleasepool {
        IOBluetoothDevice *device = [IOBluetoothDevice deviceWithAddressString:[NSString stringWithUTF8String:address]];
        if (!device || ![device isPaired]) { fprintf(stderr,"Native RFCOMM: printer is not paired.\n"); return 1; }
        BridgeDelegate *delegate = [[BridgeDelegate alloc] init];
        BluetoothRFCOMMChannelID channelID=find_channel(device);
        if (!channelID && fallback>=1 && fallback<=30) {
            channelID=fallback;
            fprintf(stderr,"Using configured or previously successful SPP channel %u.\n",channelID);
        }
        if (!channelID) channelID=discover(device,delegate);
        if (!channelID) {
            fprintf(stderr,"No SPP channel found.\n");
            if (!delegate.sdpPending) [delegate release];
            return 4;
        }
        fprintf(stderr,"Native RFCOMM: opening channel %u...\n",channelID);
        IOBluetoothRFCOMMChannel *channel=nil;
        IOReturn result=[device openRFCOMMChannelSync:&channel withChannelID:channelID delegate:delegate];
        if (result!=kIOReturnSuccess || !channel || ![channel isOpen]) {
            // No print bytes have been sent yet: safe to rediscover and try again.
            if (channel) { [channel setDelegate:nil]; [channel closeChannel]; [channel release]; channel=nil; }
            delegate.closed=NO;
            BluetoothRFCOMMChannelID fresh=discover(device,delegate);
            // A verified fallback can differ from an obsolete SDP record.
            if (fallback && fallback != channelID && (!fresh || fresh == channelID)) fresh=fallback;
            if (!fresh) {
                fprintf(stderr,"Channel discovery after open failure failed.\n");
                if (!delegate.sdpPending) [delegate release];
                return 5;
            }
            channelID=fresh;
            result=[device openRFCOMMChannelSync:&channel withChannelID:channelID delegate:delegate];
            if (result!=kIOReturnSuccess || !channel || ![channel isOpen]) {
                fprintf(stderr,"Native RFCOMM open failed: 0x%08x\n",(unsigned)result);
                if (channel) { [channel setDelegate:nil]; [channel closeChannel]; [channel release]; }
                if (!delegate.sdpPending) [delegate release];
                return 5;
            }
        }
        int status=0;
        *used_channel=channelID;
        unsigned mtu=[channel getMTU];
        unsigned chunk=mtu < 512 ? mtu : 512;
        fprintf(stderr,"Native RFCOMM channel open, MTU=%u.\n",mtu);
        if (!chunk) { status=6; goto cleanup; }
        delegate.chunkSize=chunk;
        delegate.totalLength=length;
        delegate.packetCount=(length+chunk-1)/chunk;
        delegate.completeFlags=calloc(delegate.packetCount,1);
        if (!delegate.completeFlags) { status=7; goto cleanup; }
        size_t submitted=0, lastComplete=0, lastLog=0;
        double startTime=[NSProcessInfo processInfo].systemUptime;
        double lastProgress=startTime;
        fprintf(stderr,"Native RFCOMM fast mode: up to %zu packets in flight.\n",(size_t)window);
        while (delegate.completeCount<delegate.packetCount) {
            if (delegate.closed || delegate.writeFailure!=kIOReturnSuccess) {
                fprintf(stderr,"Native RFCOMM async failed at %zu/%zu: 0x%08x\n",delegate.completeBytes,length,(unsigned)delegate.writeFailure);
                status=8;
                goto cleanup;
            }
            while (submitted<delegate.packetCount && submitted-delegate.completeCount<window) {
                size_t offset=submitted*chunk;
                unsigned n=(unsigned)((length-offset)<chunk?(length-offset):chunk);
                IOReturn rc=[channel writeAsync:(void *)(bytes+offset) length:(UInt16)n refcon:(void *)(uintptr_t)(submitted+1)];
                if (rc==kIOReturnSuccess) { submitted++; }
                else if (rc==kIOReturnNoResources||rc==kIOReturnBusy||rc==kIOReturnNoSpace||rc==kIOReturnNotReady) { break; }
                else {
                    fprintf(stderr,"Native RFCOMM submit failed at %zu/%zu: 0x%08x\n",offset,length,(unsigned)rc);
                    status=9;
                    goto cleanup;
                }
                if (delegate.closed || delegate.writeFailure) break;
            }
            pump(0.005);
            if (delegate.completeCount!=lastComplete) {
                lastComplete=delegate.completeCount;
                lastProgress=[NSProcessInfo processInfo].systemUptime;
            }
            if (delegate.completeBytes/16384>lastLog/16384) {
                lastLog=delegate.completeBytes;
                fprintf(stderr,"Native RFCOMM confirmed %zu/%zu bytes.\n",lastLog,length);
            }
            if ([NSProcessInfo processInfo].systemUptime-lastProgress>10.0) {
                fprintf(stderr,"Native RFCOMM async timed out: %zu/%zu confirmed, %zu packets submitted.\n",delegate.completeBytes,length,submitted);
                status=10;
                goto cleanup;
            }
            if (delegate.completeCount<delegate.packetCount) usleep(1000);
        }
        pump(3.0);
        fprintf(stderr,"Native RFCOMM sent %zu bytes in %.1f seconds. Check physical print.\n",delegate.completeBytes,[NSProcessInfo processInfo].systemUptime-startTime);
cleanup:
        [channel setDelegate:nil];
        [channel closeChannel];
        free(delegate.completeFlags);
        delegate.completeFlags=NULL;
        [channel release];
        // A pending SDP callback after a timeout may still target the delegate.
        // Keep it alive for the rest of this worker process in that case.
        if (!delegate.sdpPending) [delegate release];
        return status;
    }
}
