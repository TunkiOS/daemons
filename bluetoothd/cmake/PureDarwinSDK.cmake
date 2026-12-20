# Adjustments for building the vendored Swift dependencies against PureDarwin's
# SDK. Native macOS builds keep the upstream sources unchanged.
option(BLUETOOTHD_PUREDARWIN_SDK "Adapt vendored Mach sources to PureDarwin's SDK" ${CMAKE_CROSSCOMPILING})

# bluetoothd_adapt_swift_target(<target> <file name>)
#
# PureDarwin's differences from the Apple SDK:
# - the Darwin module has one submodule per header and no Darwin.Mach, while the
#   umbrella module exports the same declarations;
# - C globals such as mach_task_self_ are shared mutable state in Swift 6, and the
#   vendored sources are written for the Swift 5 language mode;
# - libSystem does not export mach_port_guard and mach_port_unguard, so the guard
#   calls become no-ops. Only misuse detection of a receive right is lost.
function(bluetoothd_adapt_swift_target target file_name)
    if(NOT BLUETOOTHD_PUREDARWIN_SDK)
        return()
    endif()
    set_target_properties(${target} PROPERTIES Swift_LANGUAGE_VERSION 5)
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
        string(REPLACE "import Darwin.Mach" "import Darwin" text "${text}")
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
