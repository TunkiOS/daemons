cmake_minimum_required(VERSION 3.26)
project(BluetoothDaemon LANGUAGES NONE)

find_program(SWIFT_EXECUTABLE swift REQUIRED)
set(BLUETOOTHD_SWIFT_SDK "" CACHE STRING "Swift SDK identifier for PureDarwin cross compilation")
set(BLUETOOTHD_SWIFT_TARGET "" CACHE STRING "Explicit Swift target triple")
set(BLUETOOTHD_SDK_PATH "" CACHE PATH "Explicit Darwin SDK sysroot")
set(BLUETOOTHD_TOOLCHAIN "" CACHE PATH "Swift toolchain directory")
set(BLUETOOTHD_SWIFT_FLAGS "" CACHE STRING "Additional SwiftPM arguments (CMake list)")
set(BLUETOOTHD_PURE_DARWIN OFF CACHE BOOL "Install PureDarwin service assets")

set(_configuration debug)
if(CMAKE_BUILD_TYPE MATCHES "^(Release|RelWithDebInfo|MinSizeRel)$")
    set(_configuration release)
endif()
set(BLUETOOTHD_SWIFT_SCRATCH "${CMAKE_CURRENT_BINARY_DIR}/swiftpm" CACHE PATH "SwiftPM scratch directory")
set(_scratch "${BLUETOOTHD_SWIFT_SCRATCH}")
set(_swift_args --package-path "${CMAKE_CURRENT_SOURCE_DIR}" --scratch-path "${_scratch}" --configuration "${_configuration}")
if(BLUETOOTHD_SWIFT_SDK)
    list(APPEND _swift_args --swift-sdk "${BLUETOOTHD_SWIFT_SDK}")
endif()
if(BLUETOOTHD_SWIFT_TARGET)
    list(APPEND _swift_args --triple "${BLUETOOTHD_SWIFT_TARGET}")
endif()
if(BLUETOOTHD_SDK_PATH)
    list(APPEND _swift_args --sdk "${BLUETOOTHD_SDK_PATH}")
endif()
if(BLUETOOTHD_TOOLCHAIN)
    list(APPEND _swift_args --toolchain "${BLUETOOTHD_TOOLCHAIN}")
endif()
list(APPEND _swift_args ${BLUETOOTHD_SWIFT_FLAGS})

set(_products "${CMAKE_CURRENT_BINARY_DIR}/products")
# The helper obtains the actual binary directory from SwiftPM for the selected
# SDK/triple, then stages the products without assuming a host architecture.
add_custom_target(bluetoothd-build ALL
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${_products}"
    COMMAND "${SWIFT_EXECUTABLE}" build ${_swift_args}
    COMMAND "${CMAKE_COMMAND}" "-DSWIFT_EXECUTABLE=${SWIFT_EXECUTABLE}"
        "-DSWIFT_ARGS=${_swift_args}" "-DPRODUCT_DIR=${_products}"
        -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/StageProducts.cmake"
    BYPRODUCTS "${_products}/bluetoothd" "${_products}/btutil"
    USES_TERMINAL VERBATIM
)

add_custom_target(bluetoothd-test
    COMMAND "${SWIFT_EXECUTABLE}" test ${_swift_args}
    USES_TERMINAL VERBATIM
)

install(PROGRAMS "${_products}/bluetoothd" DESTINATION usr/sbin)
install(PROGRAMS "${_products}/btutil" DESTINATION usr/bin)
if(BLUETOOTHD_PURE_DARWIN)
    install(FILES Resources/org.puredarwin.bluetoothd.plist DESTINATION System/Library/LaunchDaemons)
endif()
