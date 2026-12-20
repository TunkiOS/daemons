execute_process(
    COMMAND "${SWIFT_EXECUTABLE}" build ${SWIFT_ARGS} --show-bin-path
    OUTPUT_VARIABLE _binary_dir OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
)
foreach(_product bluetoothd btutil)
    file(COPY_FILE "${_binary_dir}/${_product}" "${PRODUCT_DIR}/${_product}" ONLY_IF_DIFFERENT)
endforeach()
