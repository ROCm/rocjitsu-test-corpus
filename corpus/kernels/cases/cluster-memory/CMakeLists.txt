if(NOT "gfx1250" IN_LIST CMAKE_HIP_ARCHITECTURES)
    return()
endif()

find_package(hip REQUIRED CONFIG)
add_executable(cluster_memory runner.cpp)
set_source_files_properties(runner.cpp PROPERTIES LANGUAGE HIP)
set_target_properties(cluster_memory PROPERTIES
    HIP_ARCHITECTURES gfx1250
    HIP_STANDARD 17
    HIP_STANDARD_REQUIRED ON
)
target_link_libraries(cluster_memory PRIVATE hip::device)
