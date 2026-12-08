if(NOT "gfx1010" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx1011" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx1012" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx1201" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx1100" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx942" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx950" IN_LIST CMAKE_HIP_ARCHITECTURES AND
   NOT "gfx1250" IN_LIST CMAKE_HIP_ARCHITECTURES)
    return()
endif()

find_package(hip REQUIRED CONFIG)
get_filename_component(guitar_hero_llvm_bin "${CMAKE_HIP_COMPILER}" DIRECTORY)
find_program(GUITAR_HERO_LLD NAMES ld.lld
    PATHS "${guitar_hero_llvm_bin}" NO_DEFAULT_PATH REQUIRED)

if("gfx1201" IN_LIST CMAKE_HIP_ARCHITECTURES)
    # Keep each assembler invocation in its strict wave mode. Mixed-wave
    # parsing rejects some sparse-WMMA index_key operands in the current SDK.
    # Both entries and their metadata are linked into one code object.
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4_wave32.o"
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4_wave64.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx1201
            -mno-wavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -Wa,-defsym,GUITAR_HERO_WAVE_SIZE=32 -x assembler
            -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_rdna4/guitar_hero_rdna4.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4_wave32.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx1201
            -mwavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -Wa,-defsym,GUITAR_HERO_WAVE_SIZE=64 -x assembler
            -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_rdna4/guitar_hero_rdna4.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4_wave64.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4_wave32.o"
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4_wave64.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4.hsaco"
        DEPENDS guitar_hero_rdna4/guitar_hero_rdna4.s integer_reduction.inc scalar_math.inc packed_fp16.inc shared_fp8.inc cross_lane.inc float_atomics.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_rdna4_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna4.hsaco")
endif()

foreach(rdna1_target IN ITEMS gfx1010 gfx1011 gfx1012)
    if(NOT "${rdna1_target}" IN_LIST CMAKE_HIP_ARCHITECTURES)
        continue()
    endif()
    string(REGEX REPLACE "^gfx" "" rdna1_gfx_target "${rdna1_target}")
    set(rdna1_dot 1)
    if(rdna1_target STREQUAL "gfx1010")
        set(rdna1_dot 0)
    endif()

    # Assemble each wave mode independently, then retain both entries in the
    # target-specific object so the runner can select its declared wave size.
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}_wave32.o"
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}_wave64.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=${rdna1_target}
            -mno-wavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}"
            -Wa,-defsym,GH_GFX_TARGET=${rdna1_gfx_target}
            -Wa,-defsym,GH_WAVE64=0 -Wa,-defsym,GH_RDNA1_DOT=${rdna1_dot}
            -x assembler -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_rdna1/guitar_hero_rdna1.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}_wave32.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=${rdna1_target}
            -mwavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}"
            -Wa,-defsym,GH_GFX_TARGET=${rdna1_gfx_target}
            -Wa,-defsym,GH_WAVE64=1 -Wa,-defsym,GH_RDNA1_DOT=${rdna1_dot}
            -x assembler -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_rdna1/guitar_hero_rdna1.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}_wave64.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}_wave32.o"
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}_wave64.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}.hsaco"
        DEPENDS guitar_hero_rdna1/guitar_hero_rdna1.s cross_lane.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_${rdna1_target}_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_${rdna1_target}.hsaco")
endforeach()

if("gfx1100" IN_LIST CMAKE_HIP_ARCHITECTURES)
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx1100
            -mno-wavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -x assembler -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_rdna3/guitar_hero_rdna3.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3.hsaco"
        DEPENDS guitar_hero_rdna3/guitar_hero_rdna3.s scalar_math.inc rdna3_checkpoint.inc packed_fp16.inc rdna3_wmma.inc cross_lane.inc float_atomics.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_rdna3_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3.hsaco")

    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3_wave64.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3_wave64.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx1100
            -mwavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -x assembler -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_rdna3_wave64/guitar_hero_rdna3_wave64.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3_wave64.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3_wave64.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3_wave64.hsaco"
        DEPENDS guitar_hero_rdna3_wave64/guitar_hero_rdna3_wave64.s scalar_math.inc rdna3_checkpoint.inc rdna3_wmma.inc cross_lane.inc float_atomics.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_rdna3_wave64_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_rdna3_wave64.hsaco")
endif()

if("gfx942" IN_LIST CMAKE_HIP_ARCHITECTURES)
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna3.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna3.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx942
            -mwavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -x assembler -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_cdna3/guitar_hero_cdna3.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna3.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna3.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna3.hsaco"
        DEPENDS guitar_hero_cdna3/guitar_hero_cdna3.s scalar_math.inc packed_fp16.inc shared_fp8.inc float_atomics.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_cdna3_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna3.hsaco")
endif()

if("gfx950" IN_LIST CMAKE_HIP_ARCHITECTURES)
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna4.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna4.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx950
            -mwavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -x assembler -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_cdna4/guitar_hero_cdna4.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna4.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna4.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna4.hsaco"
        DEPENDS guitar_hero_cdna4/guitar_hero_cdna4.s scalar_math.inc cross_lane.inc float_atomics.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_cdna4_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna4.hsaco")
endif()

function(add_guitar_hero case_name case_directory target code_object_target)
    if(NOT "${target}" IN_LIST CMAKE_HIP_ARCHITECTURES)
        return()
    endif()
    add_executable(${case_name} ${case_directory}/runner.cpp)
    target_include_directories(${case_name} PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    target_compile_features(${case_name} PRIVATE cxx_std_17)
    target_link_libraries(${case_name} PRIVATE hip::host)
    add_dependencies(${case_name} ${code_object_target})
endfunction()

foreach(rdna1_target IN ITEMS gfx1010 gfx1011 gfx1012)
    foreach(rdna1_wave IN ITEMS 32 64)
        set(rdna1_case "guitar_hero_${rdna1_target}_wave${rdna1_wave}")
        add_guitar_hero(${rdna1_case} guitar_hero_rdna1/${rdna1_case}
            ${rdna1_target} guitar_hero_${rdna1_target}_code_object)
    endforeach()
endforeach()

add_guitar_hero(guitar_hero guitar_hero_rdna4/guitar_hero_wave32 gfx1201 guitar_hero_rdna4_code_object)
add_guitar_hero(guitar_hero_wave64 guitar_hero_rdna4/guitar_hero_wave64 gfx1201 guitar_hero_rdna4_code_object)
add_guitar_hero(guitar_hero_rdna3 guitar_hero_rdna3 gfx1100 guitar_hero_rdna3_code_object)
add_guitar_hero(guitar_hero_rdna3_wave64 guitar_hero_rdna3_wave64 gfx1100 guitar_hero_rdna3_wave64_code_object)

add_guitar_hero(guitar_hero_cdna3 guitar_hero_cdna3 gfx942 guitar_hero_cdna3_code_object)
add_guitar_hero(guitar_hero_cdna4 guitar_hero_cdna4 gfx950 guitar_hero_cdna4_code_object)

if("gfx1250" IN_LIST CMAKE_HIP_ARCHITECTURES)
    add_custom_command(
        OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna5.hsaco"
        BYPRODUCTS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna5.o"
        COMMAND "${CMAKE_HIP_COMPILER}" -target amdgcn-amd-amdhsa -mcpu=gfx1250
            -mno-wavefrontsize64 -I "${CMAKE_CURRENT_SOURCE_DIR}" -x assembler
            -c "${CMAKE_CURRENT_SOURCE_DIR}/guitar_hero_cdna5/guitar_hero_cdna5.s"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna5.o"
        COMMAND "${GUITAR_HERO_LLD}" -shared
            "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna5.o"
            -o "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna5.hsaco"
        DEPENDS guitar_hero_cdna5/guitar_hero_cdna5.s integer_reduction.inc scalar_math.inc packed_fp16.inc shared_fp8.inc cross_lane.inc float_atomics.inc
        VERBATIM
    )
    add_custom_target(guitar_hero_cdna5_code_object
        DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/guitar_hero_cdna5.hsaco")
endif()
add_guitar_hero(guitar_hero_cdna5 guitar_hero_cdna5 gfx1250 guitar_hero_cdna5_code_object)
