#include "CDarwinHCI.h"

void BluetoothDrainQueueNotification(mach_port_t port) {
    struct {
        mach_msg_header_t header;
        mach_msg_max_trailer_t trailer;
    } message;
    (void)mach_msg(&message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                   0, sizeof(message), port, 0, MACH_PORT_NULL);
}
