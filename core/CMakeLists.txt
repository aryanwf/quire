cmake_minimum_required(VERSION 3.20)
project(quire_core VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

set(QUIRE_DEPS "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/linux" CACHE PATH "Prefix built from core/deps")
option(QUIRE_BUILD_TOOLS "Build the command-line tool" ON)
option(QUIRE_BUILD_TESTS "Build the tests" ON)

add_library(quire_core STATIC
  src/append.cpp src/capi.cpp src/content.cpp src/edit.cpp src/files.cpp src/fonts.cpp src/lexer.cpp src/lines.cpp
  src/forms.cpp src/forms_check.cpp src/forms_fill.cpp src/forms_look.cpp src/forms_read.cpp
  src/ink.cpp src/ink_curves.cpp src/ink_photo.cpp src/ink_rules.cpp src/ink_strokes.cpp src/ink_text.cpp src/ink_trace.cpp
  src/marks.cpp src/marks_check.cpp src/marks_paint.cpp src/marks_picture.cpp src/marks_read.cpp src/marks_shape.cpp src/marks_write.cpp
  src/pages.cpp src/pages_book.cpp src/pages_check.cpp src/pages_join.cpp src/pages_tree.cpp
  src/password.cpp src/pdffont.cpp src/preview.cpp src/smooth.cpp src/unlock.cpp src/util.cpp src/verify.cpp src/view.cpp)
target_include_directories(quire_core PUBLIC include PRIVATE src)
target_include_directories(quire_core SYSTEM PRIVATE
  "${QUIRE_DEPS}/include" "${QUIRE_DEPS}/include/freetype2" "${QUIRE_DEPS}/pdfium/include")
target_compile_options(quire_core PRIVATE -Wall -Wextra)
set_target_properties(quire_core PROPERTIES POSITION_INDEPENDENT_CODE ON CXX_VISIBILITY_PRESET hidden)

# PDFium ships as a shared library; everything else is static.
if(APPLE)
  target_link_libraries(quire_core PUBLIC "${QUIRE_DEPS}/pdfium/lib/pdfium.framework")
else()
  target_link_libraries(quire_core PUBLIC "${QUIRE_DEPS}/pdfium/lib/libpdfium.so")
endif()
foreach(lib qpdf harfbuzz-subset harfbuzz freetype jpeg z)
  target_link_libraries(quire_core PUBLIC "${QUIRE_DEPS}/lib/lib${lib}.a")
endforeach()

if(QUIRE_BUILD_TOOLS)
  add_executable(quire tools/quire.cpp tools/forms.cpp tools/ink.cpp tools/marks.cpp tools/pages.cpp tools/unlock.cpp)
  target_link_libraries(quire PRIVATE quire_core)
endif()
if(QUIRE_BUILD_TESTS)
  enable_testing()
  add_subdirectory(tests)
endif()
