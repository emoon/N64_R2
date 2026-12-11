cmake_minimum_required(VERSION 3.20)
project(n64_r2 CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()

find_package(verilator REQUIRED HINTS $ENV{VERILATOR_ROOT})

enable_testing()

add_subdirectory(tb)
