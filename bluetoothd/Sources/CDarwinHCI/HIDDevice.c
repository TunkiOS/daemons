#include "CDarwinHCI.h"
#include <IOKit/hidsystem/IOHIDUserDevice.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <stdlib.h>

struct BluetoothHIDDevice {
    IOHIDUserDeviceRef device;
    dispatch_queue_t queue;
};

BluetoothHIDDevice *BluetoothHIDCreate(CFDictionaryRef properties, void *context,
                                       BluetoothHIDOutput output, BluetoothHIDRelease release) {
    BluetoothHIDDevice *wrapper = calloc(1, sizeof(*wrapper));
    if (!wrapper) return NULL;
    wrapper->device = IOHIDUserDeviceCreateWithProperties(kCFAllocatorDefault, properties, 0);
    if (!wrapper->device) { free(wrapper); return NULL; }
    wrapper->queue = dispatch_queue_create("org.pureswift.bluetoothd.hid", DISPATCH_QUEUE_SERIAL);
    IOHIDUserDeviceRegisterSetReportBlock(wrapper->device,
        ^IOReturn(IOHIDReportType type, uint32_t reportID, const uint8_t *report, CFIndex length) {
            if (length < 0 || length > 513 || reportID > 255) return kIOReturnBadArgument;
            return output(context, (uint8_t)type, (uint8_t)reportID, report, (size_t)length);
        });
    IOHIDUserDeviceSetCancelHandler(wrapper->device, ^{
        release(context);
        CFRelease(wrapper->device);
        dispatch_release(wrapper->queue);
        free(wrapper);
    });
    IOHIDUserDeviceSetDispatchQueue(wrapper->device, wrapper->queue);
    IOHIDUserDeviceActivate(wrapper->device);
    return wrapper;
}

IOReturn BluetoothHIDInput(BluetoothHIDDevice *device, const uint8_t *bytes, size_t length) {
    if (!device || length > 513) return kIOReturnBadArgument;
    return IOHIDUserDeviceHandleReportWithTimeStamp(device->device, mach_absolute_time(), bytes, (CFIndex)length);
}

void BluetoothHIDClose(BluetoothHIDDevice *device) {
    if (device) IOHIDUserDeviceCancel(device->device);
}
