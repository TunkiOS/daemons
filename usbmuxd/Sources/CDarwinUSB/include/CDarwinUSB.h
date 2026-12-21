#ifndef C_DARWIN_USB_H
#define C_DARWIN_USB_H

#include <stddef.h>
#include <stdint.h>

/// An open mux interface of one device: a pair of bulk pipes.
typedef struct USBMuxDevice USBMuxDevice;
/// Watches for devices with a mux interface.
typedef struct USBMuxMonitor USBMuxMonitor;

/// Called on the monitor's thread for each device whose mux interface was opened.
typedef void (*USBMuxAttachCallback)(void *context, USBMuxDevice *device, uint16_t productID,
                                     uint32_t locationID, uint64_t speedBitsPerSecond, const char *serialNumber);
/// Called on the device's reader thread with each chunk read from the bulk-in pipe.
typedef void (*USBMuxReadCallback)(void *context, const uint8_t *bytes, size_t length);
/// Called once, on the reader thread, after the device is unplugged or a read fails permanently.
typedef void (*USBMuxCloseCallback)(void *context);

/// Starts a thread that reports present and future devices from vendor 0x05ac
/// that expose a vendor-specific mux interface (class 0xff, subclass 0xfe,
/// protocol 2). Returns NULL if the notification machinery cannot be set up.
USBMuxMonitor *USBMuxMonitorCreate(USBMuxAttachCallback attach, void *context);
/// Stops the monitor thread and frees it. Devices already reported stay open.
void USBMuxMonitorDestroy(USBMuxMonitor *monitor);

/// Starts the reader thread for a reported device. Returns 0 on success.
int USBMuxDeviceStart(USBMuxDevice *device, USBMuxReadCallback read, USBMuxCloseCallback close, void *context);
/// Writes all bytes to the bulk-out pipe, blocking. Returns 0 on success.
int USBMuxDeviceWrite(USBMuxDevice *device, const uint8_t *bytes, size_t length);
/// Closes the interface and frees the device after the reader thread has ended.
void USBMuxDeviceClose(USBMuxDevice *device);

#endif
