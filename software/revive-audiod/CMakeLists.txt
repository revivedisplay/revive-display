add_executable(revive-audiod
  src/main.cpp
  src/miniaudio_impl.c)

target_include_directories(revive-audiod PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../common
  ${miniaudio_SOURCE_DIR})

if(APPLE)
  target_link_libraries(revive-audiod PRIVATE
    "-framework CoreFoundation" "-framework CoreAudio" "-framework AudioToolbox")
else()
  find_package(Threads REQUIRED)
  target_link_libraries(revive-audiod PRIVATE Threads::Threads m ${CMAKE_DL_LIBS})
endif()
