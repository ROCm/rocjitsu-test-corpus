if(NOT "gfx1151" IN_LIST CMAKE_HIP_ARCHITECTURES)
    return()
endif()

find_package(hip REQUIRED CONFIG)
get_filename_component(llvm_bin "${CMAKE_HIP_COMPILER}" DIRECTORY)
find_program(VGPR_POOL_LLD NAMES ld.lld PATHS "${llvm_bin}" NO_DEFAULT_PATH REQUIRED)

foreach(wave IN ITEMS 32 64)
    if(wave EQUAL 32)
        set(wave_flag -mno-wavefrontsize64)
    else()
        set(wave_flag -mwavefrontsize64)
    endif()
    set(output "${CMAKE_CURRENT_BINARY_DIR}/vgpr_pool_wave${wave}")
    add_custom_command(
        OUTPUT "${output}.hsaco"
        BYPRODUCTS "${output}.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx1151
            ${wave_flag} -Wa,-defsym,WAVE_SIZE=${wave} -x assembler
            -c "${CMAKE_CURRENT_SOURCE_DIR}/vgpr_pool.s" -o "${output}.o"
        COMMAND "${VGPR_POOL_LLD}" -shared "${output}.o" -o "${output}.hsaco"
        DEPENDS vgpr_pool.s
        VERBATIM
    )
    list(APPEND code_objects "${output}.hsaco")
endforeach()

add_executable(vgpr_pool runner.cpp ${code_objects})
target_compile_features(vgpr_pool PRIVATE cxx_std_17)
target_link_libraries(vgpr_pool PRIVATE hip::host)
