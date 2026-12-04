# Copyright (c) 2026 Advanced Micro Devices, Inc.
# SPDX-License-Identifier: MIT

cmake_minimum_required(VERSION 3.24)
set(CMAKE_HIP_ARCHITECTURES gfx1250 CACHE STRING "GPU architectures for the RCCL workload")
project(rccl_system_cts LANGUAGES CXX HIP)

include(CTest)
find_package(GTest CONFIG REQUIRED)
find_package(hip CONFIG REQUIRED)
find_package(rccl CONFIG REQUIRED)
find_package(Python3 REQUIRED COMPONENTS Interpreter)

add_executable(rccl_tcp_bootstrap_test rccl_tcp_bootstrap_test.cpp)
target_compile_features(rccl_tcp_bootstrap_test PRIVATE cxx_std_20)
target_link_libraries(rccl_tcp_bootstrap_test PRIVATE GTest::gtest_main)
add_test(NAME RcclTcpBootstrap COMMAND rccl_tcp_bootstrap_test)
add_test(NAME RcclDaemonLauncher
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/check_run_daemon.py")

set_source_files_properties(hip_rccl_test.cpp PROPERTIES LANGUAGE HIP)
foreach(arch IN LISTS CMAKE_HIP_ARCHITECTURES)
    set(rank hip_rccl_${arch}_test)
    add_executable(${rank} hip_rccl_test.cpp)
    set_target_properties(${rank} PROPERTIES HIP_ARCHITECTURES "${arch}" HIP_STANDARD 20 HIP_STANDARD_REQUIRED ON)
    target_link_libraries(${rank} PRIVATE hip::host roc::rccl GTest::gtest)
endforeach()

if(TARGET hip_rccl_gfx950_test AND ROCJITSU_EXECUTABLE AND ROCJITSU_CONFIG_DIR)
    foreach(case IN ITEMS AllReduce Broadcast AllGather ReduceScatter SendRecv AllCasesInOneSession)
        set(name "SystemCTS.RcclDaemon.Gfx950.${case}")
        add_test(NAME ${name}
            COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/run_daemon.py"
                    "${ROCJITSU_EXECUTABLE}" "${ROCJITSU_CONFIG_DIR}/gfx950_mi350x_kmd_2gpu.json"
                    $<TARGET_FILE:hip_rccl_gfx950_test> "${case}")
        # Allow the launcher to reap its process groups and print both logs on timeout.
        set_tests_properties(${name} PROPERTIES LABELS "system-cts;gfx950;rccl" RUN_SERIAL TRUE TIMEOUT 210)
    endforeach()
endif()
