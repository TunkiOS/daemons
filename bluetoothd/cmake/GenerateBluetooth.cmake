# Build the upstream assigned-number generator for the host without SwiftPM.
# Target compilation consumes only its generated Swift files.
file(MAKE_DIRECTORY "${GENERATED_DIR}" "${HOST_BUILD_DIR}")
file(GLOB metadata_sources "${BLUETOOTH_SOURCE_DIR}/Sources/BluetoothMetadata/*.swift")
file(GLOB_RECURSE generator_sources "${BLUETOOTH_SOURCE_DIR}/Sources/GenerateBluetooth/*.swift")
file(GLOB metadata_json "${BLUETOOTH_SOURCE_DIR}/Sources/BluetoothMetadata/Resources/*.json")
file(COPY ${metadata_json} DESTINATION "${HOST_BUILD_DIR}")
file(WRITE "${HOST_BUILD_DIR}/BundleModule.swift" "import Foundation\nextension Bundle { static var module: Bundle { Bundle.main } }\n")

execute_process(COMMAND "${HOST_SWIFT_COMPILER}" ${HOST_SWIFT_FLAGS}
    -module-cache-path "${HOST_BUILD_DIR}/cache"
    -parse-as-library -module-name BluetoothMetadata -emit-module -emit-library -static
    -emit-module-path "${HOST_BUILD_DIR}/BluetoothMetadata.swiftmodule"
    -o "${HOST_BUILD_DIR}/libBluetoothMetadata.a"
    ${metadata_sources} "${HOST_BUILD_DIR}/BundleModule.swift"
    COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${HOST_SWIFT_COMPILER}" ${HOST_SWIFT_FLAGS}
    -module-cache-path "${HOST_BUILD_DIR}/cache"
    -parse-as-library -I "${HOST_BUILD_DIR}" -L "${HOST_BUILD_DIR}" -lBluetoothMetadata
    ${generator_sources} -o "${HOST_BUILD_DIR}/GenerateBluetooth"
    COMMAND_ERROR_IS_FATAL ANY)

set(generator "${HOST_BUILD_DIR}/GenerateBluetooth")
execute_process(COMMAND "${generator}" companyIdentifier "${GENERATED_DIR}/CompanyIdentifiers.swift" COMMAND_ERROR_IS_FATAL ANY)
execute_process(COMMAND "${generator}" unitIdentifier "${GENERATED_DIR}/UnitIdentifiers.swift" COMMAND_ERROR_IS_FATAL ANY)
foreach(category Service Characteristic Descriptor Member Declaration)
    execute_process(COMMAND "${generator}" uuid "${category}" "${GENERATED_DIR}/${category}UUID.swift" COMMAND_ERROR_IS_FATAL ANY)
endforeach()
