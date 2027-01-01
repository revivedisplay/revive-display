# The Revive Display audio driver: a Core Audio HAL plug-in bundle, ReviveAudio.driver.

set(DRIVER_NAME "ReviveAudio")
set(DRIVER_IDENTIFIER "com.revivedisplay.audio")

# "-" = ad-hoc signature (fine for local testing). For distribution pass
#   -DCODESIGN_ID="Developer ID Application: Your Name (TEAMID)"
set(CODESIGN_ID "-" CACHE STRING "Code signing identity for the driver bundle")

# MODULE = a loadable Mach-O bundle; the properties below wrap it in ReviveAudio.driver.
add_library(${DRIVER_NAME} MODULE src/Driver.cpp)

add_dependencies(${DRIVER_NAME} libASPL_ext)
target_include_directories(${DRIVER_NAME} PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../common
  ${LIBASPL_PREFIX}/include)
target_link_libraries(${DRIVER_NAME} PRIVATE
  ${LIBASPL_PREFIX}/lib/libASPL.a
  "-framework CoreFoundation" "-framework CoreAudio")

set_target_properties(${DRIVER_NAME} PROPERTIES
  OUTPUT_NAME "${DRIVER_NAME}"
  BUNDLE TRUE
  BUNDLE_EXTENSION "driver"
  PREFIX ""
  SUFFIX ""
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist.in"
  MACOSX_BUNDLE_BUNDLE_NAME "${DRIVER_NAME}"
  MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}"
  MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}"
  MACOSX_BUNDLE_COPYRIGHT "Revive Display. Designed and built by Mike Wolf in Berlin."
  MACOSX_BUNDLE_GUI_IDENTIFIER "${DRIVER_IDENTIFIER}")

add_custom_command(TARGET ${DRIVER_NAME} POST_BUILD
  COMMAND codesign --force --options runtime --timestamp=none -s "${CODESIGN_ID}"
          "$<TARGET_BUNDLE_DIR:${DRIVER_NAME}>"
  COMMENT "Signing ${DRIVER_NAME}.driver (${CODESIGN_ID})"
  VERBATIM)
