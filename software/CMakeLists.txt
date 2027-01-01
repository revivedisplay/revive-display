cmake_minimum_required(VERSION 3.21)

# Must come before project(), otherwise it silently becomes the build machine's macOS.
if(APPLE)
  set(CMAKE_OSX_DEPLOYMENT_TARGET "12.0" CACHE STRING "Minimum macOS" FORCE)
endif()

project(ReviveAudio VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

include(FetchContent)

# miniaudio (public domain / MIT-0): audio I/O for revive-audiod on Linux and macOS.
# SOURCE_SUBDIR points at a folder without a CMakeLists, so it is only downloaded, not built.
FetchContent_Declare(miniaudio
  GIT_REPOSITORY https://github.com/mackron/miniaudio.git
  GIT_TAG 0.11.22
  GIT_SHALLOW ON
  SOURCE_SUBDIR do-not-build)
FetchContent_MakeAvailable(miniaudio)

add_subdirectory(revive-audiod)

if(APPLE)
  # libASPL (MIT): helper library for Core Audio HAL plug-ins. Built as its own sub-build and
  # installed into the build tree (as libASPL's own driver template does).
  include(ExternalProject)
  set(LIBASPL_PREFIX ${CMAKE_BINARY_DIR}/libASPL-prefix)
  # a universal list (arm64;x86_64) must reach the sub-build whole: pass it with | and LIST_SEPARATOR
  string(REPLACE ";" "|" LIBASPL_ARCHS "${CMAKE_OSX_ARCHITECTURES}")
  ExternalProject_Add(libASPL_ext
    LIST_SEPARATOR |
    GIT_REPOSITORY https://github.com/gavv/libASPL.git
    GIT_TAG v3.1.2
    GIT_SHALLOW ON
    INSTALL_DIR ${LIBASPL_PREFIX}
    # libASPL's generator steps trip Ninja ("defined as an output multiple times"): use Makefiles.
    CMAKE_GENERATOR "Unix Makefiles"
    CMAKE_ARGS -DCMAKE_INSTALL_PREFIX=<INSTALL_DIR>
               -DCMAKE_BUILD_TYPE=Release
               -DCMAKE_OSX_DEPLOYMENT_TARGET=${CMAKE_OSX_DEPLOYMENT_TARGET}
               -DCMAKE_OSX_ARCHITECTURES=${LIBASPL_ARCHS}
    BUILD_BYPRODUCTS ${LIBASPL_PREFIX}/lib/libASPL.a)

  add_subdirectory(mac-driver)
endif()
