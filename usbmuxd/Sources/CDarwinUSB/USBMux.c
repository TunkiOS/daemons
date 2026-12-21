#include "CDarwinUSB.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/usb/IOUSBLib.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define MUX_VENDOR 0x05ac
#define MUX_CLASS 0xff
#define MUX_SUBCLASS 0xfe
#define MUX_PROTOCOL 2
#define READ_BUFFER 65536
#define TRANSFER_TIMEOUT_MS 1000

// This file compiles on macOS but has only been exercised against no hardware.

struct USBMuxDevice {
    IOUSBDeviceInterface320 **device;
    IOUSBInterfaceInterface220 **interface;
    io_object_t notification;
    UInt8 inPipe;
    UInt8 outPipe;
    UInt16 inPacketSize;
    pthread_t reader;
    int readerStarted;
    volatile int closing;
    volatile int gone;
    USBMuxReadCallback read;
    USBMuxCloseCallback close;
    void *context;
};

struct USBMuxMonitor {
    IONotificationPortRef port;
    io_iterator_t iterator;
    CFRunLoopRef runLoop;
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t ready;
    int started;
    USBMuxAttachCallback attach;
    void *context;
};

static void deviceMessage(void *refcon, io_service_t service, natural_t type, void *argument) {
    (void)service; (void)argument;
    if (type == kIOMessageServiceIsTerminated) ((USBMuxDevice *)refcon)->gone = 1;
}

/// Finds the configuration number that contains the mux interface, or 0.
static UInt8 findMuxConfiguration(IOUSBDeviceInterface320 **device) {
    UInt8 count = 0;
    if ((*device)->GetNumberOfConfigurations(device, &count) != kIOReturnSuccess) return 0;
    for (UInt8 index = 0; index < count; index++) {
        IOUSBConfigurationDescriptorPtr config = NULL;
        if ((*device)->GetConfigurationDescriptorPtr(device, index, &config) != kIOReturnSuccess || !config) continue;
        const uint8_t *bytes = (const uint8_t *)config;
        size_t total = (size_t)bytes[2] | ((size_t)bytes[3] << 8);
        for (size_t offset = 0; offset + 9 <= total && bytes[offset] >= 2;) {
            if (bytes[offset + 1] == 4 && bytes[offset] >= 9 && bytes[offset + 5] == MUX_CLASS &&
                bytes[offset + 6] == MUX_SUBCLASS && bytes[offset + 7] == MUX_PROTOCOL) {
                return config->bConfigurationValue;
            }
            offset += bytes[offset];
        }
    }
    return 0;
}

static int locatePipes(USBMuxDevice *mux) {
    IOUSBInterfaceInterface220 **interface = mux->interface;
    UInt8 count = 0;
    if ((*interface)->GetNumEndpoints(interface, &count) != kIOReturnSuccess) return -1;
    int haveIn = 0, haveOut = 0;
    for (UInt8 pipe = 1; pipe <= count; pipe++) {
        UInt8 direction, number, transfer, interval;
        UInt16 size;
        if ((*interface)->GetPipeProperties(interface, pipe, &direction, &number, &transfer, &size, &interval) != kIOReturnSuccess) continue;
        if (transfer != kUSBBulk) continue;
        if (direction == kUSBIn && !haveIn) { mux->inPipe = pipe; mux->inPacketSize = size; haveIn = 1; }
        if (direction == kUSBOut && !haveOut) { mux->outPipe = pipe; haveOut = 1; }
    }
    return haveIn && haveOut ? 0 : -1;
}

static USBMuxDevice *openInterface(io_service_t service, IOUSBDeviceInterface320 **device) {
    UInt8 wanted = findMuxConfiguration(device);
    if (!wanted) return NULL;
    UInt8 current = 0;
    if ((*device)->GetConfiguration(device, &current) != kIOReturnSuccess) return NULL;
    if (current != wanted && (*device)->SetConfiguration(device, wanted) != kIOReturnSuccess) return NULL;

    IOUSBFindInterfaceRequest request = {
        .bInterfaceClass = MUX_CLASS, .bInterfaceSubClass = MUX_SUBCLASS,
        .bInterfaceProtocol = MUX_PROTOCOL, .bAlternateSetting = kIOUSBFindInterfaceDontCare
    };
    io_iterator_t interfaces = 0;
    if ((*device)->CreateInterfaceIterator(device, &request, &interfaces) != kIOReturnSuccess) return NULL;
    io_service_t found = IOIteratorNext(interfaces);
    IOObjectRelease(interfaces);
    if (!found) return NULL;

    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t status = IOCreatePlugInInterfaceForService(found, kIOUSBInterfaceUserClientTypeID,
                                                             kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(found);
    if (status != KERN_SUCCESS || !plugin) return NULL;
    IOUSBInterfaceInterface220 **interface = NULL;
    HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID220), (LPVOID *)&interface);
    IODestroyPlugInInterface(plugin);
    if (result != S_OK || !interface) return NULL;
    if ((*interface)->USBInterfaceOpen(interface) != kIOReturnSuccess) {
        (*interface)->Release(interface);
        return NULL;
    }
    USBMuxDevice *mux = calloc(1, sizeof(*mux));
    if (!mux) { (*interface)->USBInterfaceClose(interface); (*interface)->Release(interface); return NULL; }
    mux->device = device;
    mux->interface = interface;
    if (locatePipes(mux) != 0) {
        (*interface)->USBInterfaceClose(interface);
        (*interface)->Release(interface);
        free(mux);
        return NULL;
    }
    (void)service;
    return mux;
}

static void reportDevices(USBMuxMonitor *monitor, io_iterator_t iterator) {
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        IOCFPlugInInterface **plugin = NULL;
        SInt32 score = 0;
        if (IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score) != KERN_SUCCESS || !plugin) {
            IOObjectRelease(service);
            continue;
        }
        IOUSBDeviceInterface320 **device = NULL;
        HRESULT result = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID320), (LPVOID *)&device);
        IODestroyPlugInInterface(plugin);
        if (result != S_OK || !device || (*device)->USBDeviceOpenSeize(device) != kIOReturnSuccess) {
            if (device) (*device)->Release(device);
            IOObjectRelease(service);
            continue;
        }
        USBMuxDevice *mux = openInterface(service, device);
        if (!mux) {
            (*device)->USBDeviceClose(device);
            (*device)->Release(device);
            IOObjectRelease(service);
            continue;
        }
        UInt16 product = 0;
        UInt32 location = 0;
        UInt8 speed = 0;
        (*device)->GetDeviceProduct(device, &product);
        (*device)->GetLocationID(device, &location);
        (*device)->GetDeviceSpeed(device, &speed);
        static const uint64_t speeds[] = {1500000ULL, 12000000ULL, 480000000ULL, 5000000000ULL};
        char serial[128] = "";
        CFTypeRef property = IORegistryEntryCreateCFProperty(service, CFSTR("USB Serial Number"), kCFAllocatorDefault, 0);
        if (property && CFGetTypeID(property) == CFStringGetTypeID()) {
            CFStringGetCString(property, serial, sizeof(serial), kCFStringEncodingUTF8);
        }
        if (property) CFRelease(property);
        IOServiceAddInterestNotification(monitor->port, service, kIOGeneralInterest, deviceMessage, mux, &mux->notification);
        monitor->attach(monitor->context, mux, product, location, speeds[speed > 3 ? 2 : speed], serial);
        IOObjectRelease(service);
    }
}

static void matched(void *refcon, io_iterator_t iterator) { reportDevices(refcon, iterator); }

static void *monitorMain(void *argument) {
    USBMuxMonitor *monitor = argument;
    CFMutableDictionaryRef matching = IOServiceMatching(kIOUSBDeviceClassName);
    int vendor = MUX_VENDOR;
    CFNumberRef number = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vendor);
    CFDictionarySetValue(matching, CFSTR(kUSBVendorID), number);
    CFRelease(number);
    monitor->port = IONotificationPortCreate(kIOMainPortDefault);
    monitor->runLoop = CFRunLoopGetCurrent();
    CFRunLoopAddSource(monitor->runLoop, IONotificationPortGetRunLoopSource(monitor->port), kCFRunLoopDefaultMode);
    kern_return_t status = IOServiceAddMatchingNotification(monitor->port, kIOFirstMatchNotification, matching,
                                                            matched, monitor, &monitor->iterator);
    pthread_mutex_lock(&monitor->lock);
    monitor->started = status == KERN_SUCCESS ? 1 : -1;
    pthread_cond_signal(&monitor->ready);
    pthread_mutex_unlock(&monitor->lock);
    if (status != KERN_SUCCESS) return NULL;
    reportDevices(monitor, monitor->iterator);
    CFRunLoopRun();
    return NULL;
}

USBMuxMonitor *USBMuxMonitorCreate(USBMuxAttachCallback attach, void *context) {
    USBMuxMonitor *monitor = calloc(1, sizeof(*monitor));
    if (!monitor) return NULL;
    monitor->attach = attach;
    monitor->context = context;
    pthread_mutex_init(&monitor->lock, NULL);
    pthread_cond_init(&monitor->ready, NULL);
    if (pthread_create(&monitor->thread, NULL, monitorMain, monitor) != 0) { free(monitor); return NULL; }
    pthread_mutex_lock(&monitor->lock);
    while (monitor->started == 0) pthread_cond_wait(&monitor->ready, &monitor->lock);
    int ok = monitor->started > 0;
    pthread_mutex_unlock(&monitor->lock);
    if (!ok) {
        pthread_join(monitor->thread, NULL);
        free(monitor);
        return NULL;
    }
    return monitor;
}

void USBMuxMonitorDestroy(USBMuxMonitor *monitor) {
    if (!monitor) return;
    CFRunLoopStop(monitor->runLoop);
    pthread_join(monitor->thread, NULL);
    IOObjectRelease(monitor->iterator);
    IONotificationPortDestroy(monitor->port);
    free(monitor);
}

static void *readerMain(void *argument) {
    USBMuxDevice *mux = argument;
    uint8_t *buffer = malloc(READ_BUFFER);
    while (buffer && !mux->closing && !mux->gone) {
        UInt32 size = READ_BUFFER;
        IOReturn status = (*mux->interface)->ReadPipeTO(mux->interface, mux->inPipe, buffer, &size, 0, TRANSFER_TIMEOUT_MS);
        if (status == kIOReturnSuccess) {
            if (size > 0) mux->read(mux->context, buffer, size);
        } else if (status == kIOUSBTransactionTimeout) {
            continue;
        } else if (status == kIOUSBPipeStalled) {
            (*mux->interface)->ClearPipeStallBothEnds(mux->interface, mux->inPipe);
        } else {
            break;
        }
    }
    free(buffer);
    if (!mux->closing) mux->close(mux->context);
    return NULL;
}

int USBMuxDeviceStart(USBMuxDevice *mux, USBMuxReadCallback read, USBMuxCloseCallback close, void *context) {
    mux->read = read;
    mux->close = close;
    mux->context = context;
    if (pthread_create(&mux->reader, NULL, readerMain, mux) != 0) return -1;
    mux->readerStarted = 1;
    return 0;
}

int USBMuxDeviceWrite(USBMuxDevice *mux, const uint8_t *bytes, size_t length) {
    while (length > 0 && !mux->closing) {
        UInt32 chunk = length > READ_BUFFER ? READ_BUFFER : (UInt32)length;
        IOReturn status = (*mux->interface)->WritePipeTO(mux->interface, mux->outPipe, (void *)bytes, chunk, 0, TRANSFER_TIMEOUT_MS);
        if (status == kIOUSBTransactionTimeout) continue;
        if (status != kIOReturnSuccess) return -1;
        bytes += chunk;
        length -= chunk;
    }
    return length == 0 ? 0 : -1;
}

void USBMuxDeviceClose(USBMuxDevice *mux) {
    if (!mux) return;
    mux->closing = 1;
    (*mux->interface)->AbortPipe(mux->interface, mux->inPipe);
    if (mux->readerStarted) pthread_join(mux->reader, NULL);
    (*mux->interface)->USBInterfaceClose(mux->interface);
    (*mux->interface)->Release(mux->interface);
    (*mux->device)->USBDeviceClose(mux->device);
    (*mux->device)->Release(mux->device);
    if (mux->notification) IOObjectRelease(mux->notification);
    free(mux);
}
