# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

cmake_minimum_required(VERSION 3.24)
project(vfio_system_cts LANGUAGES CXX)
include(CTest)
find_package(GTest CONFIG REQUIRED)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
find_package(Threads REQUIRED)
find_program(ROCJITSU_EXECUTABLE rocjitsu REQUIRED)
get_filename_component(rocjitsu_bindir "${ROCJITSU_EXECUTABLE}" DIRECTORY)
find_program(ROCJITSU_GUEST_LAUNCHER run-vfio-guest.py
             HINTS "${rocjitsu_bindir}" NO_DEFAULT_PATH NO_CACHE REQUIRED)

if(NOT ROCJITSU_CONFIG_DIR)
    execute_process(COMMAND "${ROCJITSU_EXECUTABLE}" paths --json
                    OUTPUT_VARIABLE paths COMMAND_ERROR_IS_FATAL ANY)
    string(JSON count LENGTH "${paths}" config_search_dirs)
    set(config_dirs "")
    while(count GREATER 0)
        math(EXPR count "${count} - 1")
        string(JSON dir GET "${paths}" config_search_dirs ${count})
        list(PREPEND config_dirs "${dir}")
    endwhile()
    find_path(ROCJITSU_CONFIG_DIR gfx1250_mi455x_kmd_4node_2gpu_if.json
              HINTS ${config_dirs} NO_DEFAULT_PATH NO_CACHE REQUIRED)
endif()
set(pod_config "${ROCJITSU_CONFIG_DIR}/gfx1250_mi455x_kmd_4node_2gpu_if.json")
set(ROCJITSU_CTS_RANK "" CACHE FILEPATH "Corpus-built gfx1250 RCCL rank executable")

# The client uses upstream wire definitions and the Linux UAPI. The server is
# the selected executable in a separate process.
find_path(VFIO_USER_INCLUDE_DIR vfio-user.h PATH_SUFFIXES vfio-user)
if(NOT VFIO_USER_INCLUDE_DIR)
    include(FetchContent)
    FetchContent_Declare(vfio_user_headers
        GIT_REPOSITORY https://github.com/nutanix/libvfio-user.git
        GIT_TAG 5b9c7220647e45a0bbfc2a22bef05bbfd56e5742)
    FetchContent_MakeAvailable(vfio_user_headers)
    set(VFIO_USER_INCLUDE_DIR "${vfio_user_headers_SOURCE_DIR}/include")
endif()
add_executable(vfio_system_cts vfio/vfio_transport_test.cpp vfio/vfio_user_client.cpp)
target_compile_features(vfio_system_cts PRIVATE cxx_std_20)
target_include_directories(vfio_system_cts SYSTEM PRIVATE "${VFIO_USER_INCLUDE_DIR}")
target_link_libraries(vfio_system_cts PRIVATE GTest::gtest Threads::Threads)
set(single_config "${CMAKE_CURRENT_SOURCE_DIR}/vfio/single_gpu.json")
set(minimum_bar_config "${CMAKE_CURRENT_BINARY_DIR}/minimum_bars.json")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${single_config}")
file(READ "${single_config}" config)
string(JSON config SET "${config}" vm gpu pci vram_aperture_bytes 16)
string(JSON config SET "${config}" vm gpu pci doorbell_aperture_bytes 16)
file(CONFIGURE OUTPUT "${minimum_bar_config}" CONTENT "${config}\n" @ONLY)
add_test(NAME SystemCTS.VfioTransport COMMAND vfio_system_cts "${ROCJITSU_EXECUTABLE}"
         "${pod_config}" "${single_config}" "${minimum_bar_config}")
set_tests_properties(SystemCTS.VfioTransport PROPERTIES LABELS "system-cts;vfio" TIMEOUT 180)

foreach(check IN ITEMS run_rccl_scaleout run_rccl_pod_emulated_node rccl_pod_evidence run_workload)
    add_test(
        NAME SystemCTS.Launcher.${check}
        COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/launchers/check_${check}.py"
    )
    set_tests_properties(SystemCTS.Launcher.${check} PROPERTIES LABELS "system-cts;launcher" TIMEOUT 180)
endforeach()
add_test(
    NAME SystemCTS.VfioSocketAliases
    COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/launchers/check_vfio_cli.py"
            "${ROCJITSU_EXECUTABLE}" "${pod_config}"
)
set_tests_properties(SystemCTS.VfioSocketAliases PROPERTIES LABELS "system-cts;vfio" TIMEOUT 15)

set(ROCJITSU_CTS_GUEST_INPUTS "" CACHE FILEPATH "JSON manifest for guest system CTS artifacts")
set(ROCJITSU_CTS_REBIND_INPUTS "" CACHE FILEPATH
    "Guest manifest with the pinned AMDGPU teardown fixes for strict reprobe qualification")
foreach(node RANGE 0 3)
    add_test(NAME SystemCTS.FourNodeMI455X.node${node}
             COMMAND "${ROCJITSU_EXECUTABLE}"
                     --config "${pod_config}"
                     --node node${node} -- "${Python3_EXECUTABLE}"
                     "${CMAKE_CURRENT_SOURCE_DIR}/check_mi455x_node.py" ${node})
    set_tests_properties(SystemCTS.FourNodeMI455X.node${node} PROPERTIES
                         LABELS "system-cts;workload;four-node" RUN_SERIAL TRUE TIMEOUT 60)
endforeach()
foreach(workload IN ITEMS Network EmulatedPod GuestPeer GuestRecovery GuestLimitedVram GuestNetwork GuestPod)
    set(guest_args "")
    if(workload MATCHES "^(Network|EmulatedPod|GuestNetwork|GuestPod)$" AND ROCJITSU_CTS_RANK)
        list(APPEND guest_args --rank "${ROCJITSU_CTS_RANK}")
    endif()
    if(workload MATCHES "^Guest" AND ROCJITSU_CTS_GUEST_INPUTS)
        list(APPEND guest_args --guest-inputs "${ROCJITSU_CTS_GUEST_INPUTS}")
    endif()
    add_test(
        NAME SystemCTS.${workload}
        COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/run_workload.py" ${workload}
                --config-dir "${ROCJITSU_CONFIG_DIR}" --rocjitsu "${ROCJITSU_EXECUTABLE}"
                --guest-launcher "${ROCJITSU_GUEST_LAUNCHER}" ${guest_args}
    )
    set_tests_properties(SystemCTS.${workload} PROPERTIES LABELS "system-cts;workload"
                         RUN_SERIAL TRUE TIMEOUT 6000)
    if(workload MATCHES "Pod$")
        set_property(TEST SystemCTS.${workload} APPEND PROPERTY LABELS four-node)
    endif()
endforeach()

add_test(NAME SystemCTS.GuestRebindQualified
         COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/run_workload.py" GuestRebindQualified
                 --config-dir "${ROCJITSU_CONFIG_DIR}" --rocjitsu "${ROCJITSU_EXECUTABLE}"
                 --guest-launcher "${ROCJITSU_GUEST_LAUNCHER}"
                 --guest-inputs "${ROCJITSU_CTS_REBIND_INPUTS}")
set_tests_properties(SystemCTS.GuestRebindQualified PROPERTIES LABELS "system-cts;workload"
                     RUN_SERIAL TRUE TIMEOUT 360)
