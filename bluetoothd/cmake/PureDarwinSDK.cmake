# Adjustments for building the vendored Swift dependencies against PureDarwin's
# SDK. Native macOS builds keep the upstream sources unchanged.
option(BLUETOOTHD_PUREDARWIN_SDK "Adapt vendored Mach and XPC sources to PureDarwin's SDK" ${CMAKE_CROSSCOMPILING})

# PureDarwin's SDK differs from Apple's in ways the vendored sources do not expect:
# - the Darwin module has one submodule per header and no Darwin.Mach, while the
#   umbrella module exports the same declarations;
# - C globals such as mach_task_self_ are shared mutable state in Swift 6, and the
#   task port macro is not importable;
# - XPC connections and endpoints are distinct object types, event handler objects
#   import as optionals, the XPC error and type
#   constants are cast macros Swift cannot import, and several creation functions
#   return optionals;
# - DispatchSemaphore is not Sendable in the libdispatch overlay, so tasks cannot capture it;
# - the generated Darwin module map has no CommonCrypto module, so its header comes through the shims;
# - libSystem does not export link_addr, so a parser for it comes with the shims;
# - Foundation's Thread has no qualityOfService, which only tunes thread priority;
# - libSystem does not export mach_port_guard and mach_port_unguard, so the guard
#   calls become no-ops. Only misuse detection of a receive right is lost.
# The functions below present them the way the sources use them, through a C
# module of inline wrappers that is generated into the build directory.
set(BLUETOOTHD_SHIM_DIRECTORY "${CMAKE_BINARY_DIR}/patched/PureDarwinShims")
set(BLUETOOTHD_XPC_TYPES CONNECTION NULL BOOL INT64 UINT64 DOUBLE STRING DATA DATE UUID ARRAY DICTIONARY)

function(bluetoothd_write_shims)
    file(MAKE_DIRECTORY "${BLUETOOTHD_SHIM_DIRECTORY}")
    file(WRITE "${BLUETOOTHD_SHIM_DIRECTORY}/module.modulemap" "module PureDarwinShims {
    header \"PureDarwinShims.h\"
    export *
}
")
    file(WRITE "${BLUETOOTHD_SHIM_DIRECTORY}/PureDarwinShims.h" "#ifndef PURE_DARWIN_SHIMS_H
#define PURE_DARWIN_SHIMS_H

#include <dispatch/dispatch.h>
#include <CommonCrypto/CommonCryptor.h>
#include <mach/mach.h>
#include <net/if_dl.h>
#include <string.h>
#include <xpc/xpc.h>

static inline mach_port_t pd_mach_task_self(void) { return mach_task_self(); }

// libSystem does not export link_addr. This parses hexadecimal bytes separated by ':' or '.'
// into the link-level address of a sockaddr_dl that has no interface name. Unlike BSD's, it
// does not read an interface name prefix, which the Bluetooth host never uses.
static inline void pd_link_addr(const char *_Nonnull text, struct sockaddr_dl *_Nonnull address) {
    unsigned char *bytes = (unsigned char *)address->sdl_data;
    unsigned int count = 0, value = 0, digits = 0;
    address->sdl_nlen = 0;
    for (const char *cursor = text; ; cursor++) {
        char character = *cursor;
        int digit = (character >= '0' && character <= '9') ? character - '0'
                  : (character >= 'a' && character <= 'f') ? character - 'a' + 10
                  : (character >= 'A' && character <= 'F') ? character - 'A' + 10 : -1;
        if (digit >= 0) { value = value * 16 + (unsigned int)digit; digits++; continue; }
        if (digits > 0 && count < sizeof(address->sdl_data)) { bytes[count++] = (unsigned char)value; }
        value = 0; digits = 0;
        if (character == 0) { break; }
    }
    address->sdl_alen = (u_char)count;
}

static inline xpc_connection_t _Nonnull pd_xpc_connection(xpc_object_t _Nonnull object) { return (xpc_connection_t)object; }
static inline xpc_endpoint_t _Nonnull pd_xpc_endpoint(xpc_object_t _Nonnull object) { return (xpc_endpoint_t)object; }

static inline xpc_connection_t _Nonnull pd_xpc_connection_create(const char *_Nullable name, dispatch_queue_t _Nullable queue) {
    return xpc_connection_create(name, queue);
}
static inline xpc_connection_t _Nonnull pd_xpc_connection_create_mach_service(const char *_Nonnull name, dispatch_queue_t _Nullable queue, uint64_t flags) {
    return xpc_connection_create_mach_service(name, queue, flags);
}
static inline xpc_connection_t _Nonnull pd_xpc_connection_create_from_endpoint(xpc_object_t _Nonnull endpoint) {
    return xpc_connection_create_from_endpoint((xpc_endpoint_t)endpoint);
}
static inline xpc_endpoint_t _Nonnull pd_xpc_endpoint_create(xpc_object_t _Nonnull connection) {
    return xpc_endpoint_create((xpc_connection_t)connection);
}

static inline xpc_object_t _Nonnull pd_xpc_error_connection_invalid(void) { return XPC_ERROR_CONNECTION_INVALID; }
static inline xpc_object_t _Nonnull pd_xpc_error_connection_interrupted(void) { return XPC_ERROR_CONNECTION_INTERRUPTED; }
")
    foreach(type IN LISTS BLUETOOTHD_XPC_TYPES)
        string(TOLOWER "${type}" lower)
        file(APPEND "${BLUETOOTHD_SHIM_DIRECTORY}/PureDarwinShims.h" "static inline xpc_type_t _Nonnull pd_xpc_type_${lower}(void) { return XPC_TYPE_${type}; }\n")
    endforeach()
    file(APPEND "${BLUETOOTHD_SHIM_DIRECTORY}/PureDarwinShims.h" "\n#endif\n")
endfunction()

# bluetoothd_adapt_swift_target(<target> <file name>)
function(bluetoothd_adapt_swift_target target file_name)
    if(NOT BLUETOOTHD_PUREDARWIN_SDK)
        return()
    endif()
    bluetoothd_write_shims()
    # Dependent modules see the shim module through the inlinable code that uses it.
    target_include_directories(${target} PUBLIC "${BLUETOOTHD_SHIM_DIRECTORY}")
    get_target_property(directory ${target} SOURCE_DIR)
    get_target_property(sources ${target} SOURCES)
    set(adapted "")
    foreach(source IN LISTS sources)
        get_filename_component(name "${source}" NAME)
        if(NOT name STREQUAL file_name)
            list(APPEND adapted "${source}")
            continue()
        endif()
        cmake_path(ABSOLUTE_PATH source BASE_DIRECTORY "${directory}" OUTPUT_VARIABLE original)
        set(replacement "${CMAKE_BINARY_DIR}/patched/${target}/${file_name}")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${original}")
        file(READ "${original}" text)
        string(REPLACE "import Darwin.Mach" "import Darwin\nimport PureDarwinShims" text "${text}")
        string(REPLACE "mach_task_self_" "pd_mach_task_self()" text "${text}")
        string(REPLACE "thread.qualityOfService = .userInitiated" "// PureDarwin's Foundation Thread has no qualityOfService" text "${text}")
        string(REPLACE "import CommonCrypto" "import PureDarwinShims" text "${text}")
        if(text MATCHES "return link_addr\\(")
            string(REPLACE "return link_addr(" "return pd_link_addr(" text "${text}")
            string(PREPEND text "import PureDarwinShims\n")
        endif()
        if(text MATCHES "DispatchSemaphore\\(value: 0\\)")
            string(REPLACE "DispatchSemaphore(value: 0)" "PureDarwinSemaphore()" text "${text}")
            string(APPEND text "
private final class PureDarwinSemaphore: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func signal() { semaphore.signal() }
    func wait() { semaphore.wait() }
}
")
        endif()
        if(text MATCHES "import XPC")
            string(REPLACE "import XPC" "import XPC\nimport PureDarwinShims" text "${text}")
            string(REGEX REPLACE "xpc_connection_(set_event_handler|resume|cancel|send_message_with_reply|send_message|get_euid|get_pid)\\(raw\\.object"
                "xpc_connection_\\1(pd_xpc_connection(raw.object)" text "${text}")
            string(REGEX REPLACE "xpc_connection_create_from_endpoint\\(endpoint\\.raw\\.object\\)"
                "pd_xpc_connection_create_from_endpoint(endpoint.raw.object)" text "${text}")
            string(REPLACE "xpc_connection_create_mach_service(" "pd_xpc_connection_create_mach_service(" text "${text}")
            string(REPLACE "xpc_connection_create(nil" "pd_xpc_connection_create(nil" text "${text}")
            string(REPLACE "xpc_endpoint_create(raw.object)" "pd_xpc_endpoint_create(raw.object)" text "${text}")
            string(REPLACE "XPC_ERROR_CONNECTION_INVALID" "pd_xpc_error_connection_invalid()" text "${text}")
            string(REPLACE "XPC_ERROR_CONNECTION_INTERRUPTED" "pd_xpc_error_connection_interrupted()" text "${text}")
            foreach(type IN LISTS BLUETOOTHD_XPC_TYPES)
                string(TOLOWER "${type}" lower)
                string(REPLACE "XPC_TYPE_${type}" "pd_xpc_type_${lower}()" text "${text}")
            endforeach()
            # Event handler parameters are unannotated in PureDarwin's headers, so they
            # import as optionals where Apple's import them as non-optional values.
            string(REPLACE "Self.decodeReply(reply)" "Self.decodeReply(pureDarwinUnwrap(reply))" text "${text}")
            string(REPLACE "NativeXPCObject(event)" "NativeXPCObject(pureDarwinUnwrap(event))" text "${text}")
            string(REPLACE "return array\n" "return pureDarwinUnwrap(array)\n" text "${text}")
            string(REPLACE "return object\n" "return pureDarwinUnwrap(object)\n" text "${text}")
            string(REPLACE "try decode(value, budget" "try decode(pureDarwinUnwrap(value), budget" text "${text}")
            string(REPLACE "String(validatingCString: key)" "String(validatingCString: pureDarwinUnwrap(key))" text "${text}")
            string(APPEND text "
private func pureDarwinUnwrap<Object>(_ object: Object?) -> Object { object! }
")
        endif()
        if(text MATCHES "mach_port_guard\\(")
            string(REPLACE "mach_port_unguard(" "pureDarwinMachPortUnguard(" text "${text}")
            string(REPLACE "mach_port_guard(" "pureDarwinMachPortGuard(" text "${text}")
            string(APPEND text "
@usableFromInline internal func pureDarwinMachPortGuard(_ task: mach_port_t, _ name: mach_port_name_t, _ context: mach_port_context_t, _ strict: boolean_t) -> kern_return_t { KERN_SUCCESS }
@usableFromInline internal func pureDarwinMachPortUnguard(_ task: mach_port_t, _ name: mach_port_name_t, _ context: mach_port_context_t) -> kern_return_t { KERN_SUCCESS }
")
        endif()
        file(WRITE "${replacement}" "${text}")
        list(APPEND adapted "${replacement}")
    endforeach()
    set_property(TARGET ${target} PROPERTY SOURCES ${adapted})
endfunction()
