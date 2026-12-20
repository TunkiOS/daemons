cmake_minimum_required(VERSION 3.29)
project(BluetoothDaemon LANGUAGES C CXX ASM Swift)

if(NOT CMAKE_GENERATOR MATCHES "Ninja")
    message(FATAL_ERROR "The native Swift build requires a Ninja generator (-G Ninja).")
endif()

option(BLUETOOTHD_PURE_DARWIN "Install PureDarwin service assets" OFF)
set(BLUETOOTHD_VENDOR_PATH "$ENV{BLUETOOTHD_VENDOR_PATH}" CACHE PATH "Pinned dependency source tree")
set(BLUETOOTHD_HOST_SWIFT_FLAGS "" CACHE STRING "Native Swift compiler arguments for the metadata generator")
find_program(BLUETOOTHD_HOST_SWIFT_COMPILER swiftc REQUIRED)
set(BUILD_SHARED_LIBS ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_Swift_LANGUAGE_VERSION 6)
set(CMAKE_Swift_MODULE_DIRECTORY "${CMAKE_BINARY_DIR}/swift")
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lib")
set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lib")
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin")
set(CMAKE_INSTALL_RPATH "/usr/lib;/usr/lib/swift")
if(BLUETOOTHD_PURE_DARWIN)
    set(CMAKE_INSTALL_NAME_DIR /usr/lib)
    set(CMAKE_BUILD_WITH_INSTALL_NAME_DIR ON)
    set(CMAKE_BUILD_WITH_INSTALL_RPATH ON)
else()
    set(CMAKE_INSTALL_NAME_DIR "@rpath")
    set(CMAKE_INSTALL_RPATH "@loader_path/../lib")
endif()

set(BLUETOOTHD_SYSTEM_LIBRARY_ROOTS "" CACHE STRING "Installed target Swift dependency package prefixes")
set(shared_libraries Bluetooth BluetoothGAP BluetoothGATT BluetoothHCI BluetoothSDP SystemPackage Socket)
if(BLUETOOTHD_SYSTEM_LIBRARY_ROOTS)
    foreach(prefix IN LISTS BLUETOOTHD_SYSTEM_LIBRARY_ROOTS)
        include_directories("${prefix}/usr/lib/swift" "${prefix}/usr/include")
        foreach(cmodule CSystem CSocket CCryptoBoringSSL CCryptoBoringSSLShims)
            if(IS_DIRECTORY "${prefix}/usr/include/${cmodule}")
                include_directories("${prefix}/usr/include/${cmodule}")
            endif()
        endforeach()
    endforeach()
    # Use imported Mach-O library files, without pulling a second Swift
    # compilation graph or statically embedding the packaged dependencies.
    foreach(module IN LISTS shared_libraries ITEMS Crypto SwiftASN1)
        find_file(BLUETOOTHD_${module}_LIBRARY "lib${module}.dylib"
            PATHS ${BLUETOOTHD_SYSTEM_LIBRARY_ROOTS} PATH_SUFFIXES usr/lib
            NO_DEFAULT_PATH NO_CMAKE_FIND_ROOT_PATH REQUIRED)
        add_library(${module} SHARED IMPORTED)
        set_target_properties(${module} PROPERTIES IMPORTED_LOCATION "${BLUETOOTHD_${module}_LIBRARY}")
    endforeach()
else()
    include(cmake/Dependencies.cmake)
    set(BLUETOOTH_GENERATED_DIR "${CMAKE_BINARY_DIR}/generated-bluetooth" CACHE PATH "Host-generated Bluetooth definitions")
    if(NOT EXISTS "${BLUETOOTH_GENERATED_DIR}/CompanyIdentifiers.swift")
        execute_process(COMMAND "${CMAKE_COMMAND}"
            "-DBLUETOOTH_SOURCE_DIR=${bluetooth_source}"
            "-DHOST_SWIFT_COMPILER=${BLUETOOTHD_HOST_SWIFT_COMPILER}"
            "-DHOST_SWIFT_FLAGS=${BLUETOOTHD_HOST_SWIFT_FLAGS}"
            "-DHOST_BUILD_DIR=${CMAKE_BINARY_DIR}/host-generator"
            "-DGENERATED_DIR=${BLUETOOTH_GENERATED_DIR}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/GenerateBluetooth.cmake" COMMAND_ERROR_IS_FATAL ANY)
    endif()

    # The upstream CMake project supplies Bluetooth and BluetoothGATT. Add the
    # remaining host modules using the same module directory and package identity.
    add_subdirectory("${bluetooth_source}" "${CMAKE_BINARY_DIR}/deps/bluetooth" EXCLUDE_FROM_ALL)
    target_compile_definitions(Bluetooth PRIVATE DisableCoreBluetoothInterop)
    foreach(module BluetoothGAP BluetoothHCI BluetoothSDP)
        file(GLOB_RECURSE sources CONFIGURE_DEPENDS "${bluetooth_source}/Sources/${module}/*.swift")
        add_library(${module} SHARED ${sources})
        target_compile_options(${module} PRIVATE "SHELL:-package-name Bluetooth")
        target_link_libraries(${module} PUBLIC Bluetooth)
        target_include_directories(${module} PUBLIC "${CMAKE_Swift_MODULE_DIRECTORY}")
    endforeach()
    target_link_libraries(BluetoothHCI PUBLIC BluetoothGAP)

    add_subdirectory("${system_source}" "${CMAKE_BINARY_DIR}/deps/swift-system" EXCLUDE_FROM_ALL)
    # Swift System is written for the Swift 5 language mode, and its CMake file
    # selects Swift 6. PureDarwin's SDK exposes C globals such as mach_task_self_
    # that Swift 6 rejects.
    set_target_properties(SystemPackage PROPERTIES Swift_LANGUAGE_VERSION 5)
    add_library(SwiftSystem::SystemPackage ALIAS SystemPackage)
    # PureDarwin's Darwin module has one submodule per header and no Darwin.Mach,
    # while the umbrella module exports the same Mach declarations.
    set(mach_port_source "${system_source}/Sources/System/MachPort.swift")
    set(mach_port_patched "${CMAKE_BINARY_DIR}/patched/MachPort.swift")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${mach_port_source}")
    file(READ "${mach_port_source}" mach_port_text)
    string(REPLACE "import Darwin.Mach" "import Darwin" mach_port_text "${mach_port_text}")
    file(WRITE "${mach_port_patched}" "${mach_port_text}")
    get_target_property(system_sources SystemPackage SOURCES)
    list(TRANSFORM system_sources REPLACE "(^|/)MachPort\\.swift$" "${mach_port_patched}")
    set_property(TARGET SystemPackage PROPERTY SOURCES ${system_sources})
    target_compile_definitions(SystemPackage PRIVATE SYSTEM_PACKAGE)
    set(SOCKET_INSTALL_LIBDIR usr/lib)
    set(SOCKET_INSTALL_SWIFTMODULEDIR usr/lib/swift)
    set(SOCKET_INSTALL_CMODULEDIR usr/include)
    add_subdirectory("${socket_source}/Sources" "${CMAKE_BINARY_DIR}/deps/socket" EXCLUDE_FROM_ALL)
    target_include_directories(Socket PUBLIC "${socket_source}/Sources/CSocket/include")

    # Use the pinned ASN.1 tree for SwiftCrypto's CMake FetchContent declaration.
    FetchContent_Declare(ASN1 SOURCE_DIR "${asn1_source}" EXCLUDE_FROM_ALL)
    set(BUILD_SHARED_LIBS OFF)
    set(CMAKE_Swift_LANGUAGE_VERSION 5)
    add_subdirectory("${crypto_source}" "${CMAKE_BINARY_DIR}/deps/swift-crypto" EXCLUDE_FROM_ALL)
    # CMake releases before 4.4 expect a .swiftmodule from every linked target
    # whose linker language is Swift, so name the real one for the C libraries.
    set_target_properties(CCryptoBoringSSL PROPERTIES LINKER_LANGUAGE CXX)
    set_target_properties(CCryptoBoringSSLShims PROPERTIES LINKER_LANGUAGE C)
    # The Swift linker does not add the C++ runtime, and BoringSSL throws nothing.
    target_compile_options(CCryptoBoringSSL PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fno-exceptions>")
    set(CMAKE_Swift_LANGUAGE_VERSION 6)
    set(BUILD_SHARED_LIBS ON)
endif()

function(bluetoothd_swift_target name type)
    file(GLOB_RECURSE sources CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/Sources/${name}/*.swift")
    if(type STREQUAL EXECUTABLE)
        add_executable(${name} ${sources})
    else()
        add_library(${name} ${type} ${sources})
    endif()
    target_compile_options(${name} PRIVATE -parse-as-library)
    target_include_directories(${name} PRIVATE "${CMAKE_Swift_MODULE_DIRECTORY}")
endfunction()

file(GLOB c_sources CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/Sources/CDarwinHCI/*.c")
add_library(CDarwinHCI STATIC ${c_sources})
target_include_directories(CDarwinHCI PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/Sources/CDarwinHCI/include")
target_link_libraries(CDarwinHCI PUBLIC "-framework IOKit" "-framework CoreFoundation")

bluetoothd_swift_target(BluetoothHost STATIC)
target_link_libraries(BluetoothHost PUBLIC Bluetooth BluetoothGAP BluetoothHCI BluetoothGATT Crypto)
bluetoothd_swift_target(BluetoothTransportDarwin STATIC)
target_link_libraries(BluetoothTransportDarwin PUBLIC BluetoothHost CDarwinHCI SystemPackage Socket)
bluetoothd_swift_target(BluetoothIPC STATIC)
target_link_libraries(BluetoothIPC PUBLIC Socket)
bluetoothd_swift_target(bluetoothd EXECUTABLE)
target_link_libraries(bluetoothd PRIVATE BluetoothHost BluetoothTransportDarwin BluetoothIPC Socket Bluetooth BluetoothGATT)
bluetoothd_swift_target(btutil EXECUTABLE)
target_link_libraries(btutil PRIVATE BluetoothIPC Socket)

install(TARGETS bluetoothd RUNTIME DESTINATION usr/sbin)
install(TARGETS btutil RUNTIME DESTINATION usr/bin)

# All public Swift dependencies are installed once, with their respective
# module interfaces so other system packages can import and link them.
if(NOT BLUETOOTHD_SYSTEM_LIBRARY_ROOTS)
    install(TARGETS ${shared_libraries} LIBRARY DESTINATION usr/lib)
    execute_process(COMMAND "${CMAKE_Swift_COMPILER}" -print-target-info
        OUTPUT_VARIABLE target_info COMMAND_ERROR_IS_FATAL ANY)
    if(CMAKE_Swift_COMPILER_TARGET)
        execute_process(COMMAND "${CMAKE_Swift_COMPILER}" -target "${CMAKE_Swift_COMPILER_TARGET}" -print-target-info
            OUTPUT_VARIABLE target_info COMMAND_ERROR_IS_FATAL ANY)
    endif()
    string(JSON module_triple GET "${target_info}" target moduleTriple)
    foreach(module IN LISTS shared_libraries)
        install(FILES "${CMAKE_Swift_MODULE_DIRECTORY}/${module}.swiftmodule"
            DESTINATION "usr/lib/swift/${module}.swiftmodule" RENAME "${module_triple}.swiftmodule")
        install(FILES "${CMAKE_Swift_MODULE_DIRECTORY}/${module}.swiftdoc"
            DESTINATION "usr/lib/swift/${module}.swiftmodule" RENAME "${module_triple}.swiftdoc" OPTIONAL)
    endforeach()
    install(DIRECTORY "${system_source}/Sources/CSystem/include/" DESTINATION usr/include/CSystem)
    install(DIRECTORY "${socket_source}/Sources/CSocket/include/" DESTINATION usr/include/CSocket)
endif()
if(BLUETOOTHD_PURE_DARWIN)
    install(FILES Resources/org.pureswift.bluetoothd.plist DESTINATION System/Library/LaunchDaemons)
endif()
