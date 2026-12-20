#ifndef C_DARWIN_HCI_H
#define C_DARWIN_HCI_H

#include <IOKit/IODataQueueClient.h>
#include <mach/mach.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOReturn.h>

typedef struct BluetoothHIDDevice BluetoothHIDDevice;
typedef IOReturn (*BluetoothHIDOutput)(void *context, uint8_t type, uint8_t reportID, const uint8_t *report, size_t length);
typedef void (*BluetoothHIDRelease)(void *context);

/// kIOReturnBadArgument is a function-like macro, which Swift cannot import, and the PureDarwin SDK has no Swift overlay for it.
static const IOReturn BluetoothIOReturnBadArgument = kIOReturnBadArgument;

/// The calling task's port, read through the macro so Swift sees no shared mutable global.
static inline mach_port_t BluetoothTaskSelf(void) { return mach_task_self(); }

/// Create and activate a virtual HID device with an output report callback.
BluetoothHIDDevice *BluetoothHIDCreate(CFDictionaryRef properties, void *context, BluetoothHIDOutput output, BluetoothHIDRelease release);
/// Deliver an input report to the system HID device.
IOReturn BluetoothHIDInput(BluetoothHIDDevice *device, const uint8_t *bytes, size_t length);
/// Cancel the device, retaining callback context until the cancellation completes.
void BluetoothHIDClose(BluetoothHIDDevice *device);

#endif
