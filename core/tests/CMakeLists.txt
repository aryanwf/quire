include(unlock.cmake)
include(pages.cmake)
include(marks.cmake)
include(forms.cmake)
include(ink.cmake)

# The fixtures are typeset with fontTools and fonts from the system.
set(FIXTURES "${CMAKE_CURRENT_BINARY_DIR}/fixtures")
set(missing "")
find_package(Python3 COMPONENTS Interpreter QUIET)
if(NOT Python3_Interpreter_FOUND)
  set(missing "python3 not found")
else()
  execute_process(COMMAND "${Python3_EXECUTABLE}" -c "import fontTools.subset" RESULT_VARIABLE failed OUTPUT_QUIET ERROR_QUIET)
  if(failed)
    set(missing "the fontTools module for python3 not found")
  endif()
endif()
foreach(font
    /usr/share/fonts/truetype/lato/Lato-Regular.ttf /usr/share/fonts/truetype/lato/Lato-Bold.ttf
    /usr/share/fonts/truetype/lato/Lato-Black.ttf /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf
    /usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf /usr/share/fonts/opentype/urw-base35/NimbusSans-Regular.otf
    /usr/share/fonts/X11/Type1/NimbusSans-Regular.pfb)
  if(NOT EXISTS "${font}" AND NOT missing)
    set(missing "${font} not found")
  endif()
endforeach()
if(missing)
  message(WARNING "Engine tests are not built: ${missing}")
  add_test(NAME engine COMMAND "${CMAKE_COMMAND}" -E echo "SKIPPED: ${missing}")
  set_tests_properties(engine PROPERTIES SKIP_REGULAR_EXPRESSION "SKIPPED")
  return()
endif()

add_test(NAME fixtures COMMAND "${Python3_EXECUTABLE}" -B "${CMAKE_CURRENT_SOURCE_DIR}/make_fixtures.py" "${FIXTURES}")
set_tests_properties(fixtures PROPERTIES FIXTURES_SETUP pdfs)

find_package(Threads REQUIRED)
add_executable(test_engine test_engine.cpp)
target_link_libraries(test_engine PRIVATE quire_core Threads::Threads)
target_compile_options(test_engine PRIVATE -Wall -Wextra)
# Lets the tests damage a file between writing and checking, without a hook in the engine.
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_compile_definitions(test_engine PRIVATE CAN_SABOTAGE)
  target_link_options(test_engine PRIVATE "-Wl,--wrap=_ZN2qc8writePdfB5cxx11ER4QPDF")
endif()

add_executable(test_c_header test_c_header.c)
set_target_properties(test_c_header PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON C_EXTENSIONS OFF LINKER_LANGUAGE CXX)
target_compile_options(test_c_header PRIVATE -Wall -Wextra -pedantic-errors)
target_link_libraries(test_c_header PRIVATE quire_core)
add_test(NAME c_header COMMAND test_c_header "${FIXTURES}/plain.pdf")
set_tests_properties(c_header PROPERTIES FIXTURES_REQUIRED pdfs)

# One ctest entry per TEST(name) or CASE(name, ...).
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS test_engine.cpp)
file(STRINGS test_engine.cpp entries REGEX "^(TEST|CASE)\\([a-zA-Z0-9_]+")
foreach(entry ${entries})
  string(REGEX REPLACE "^(TEST|CASE)\\(([a-zA-Z0-9_]+).*" "\\2" name "${entry}")
  add_test(NAME engine.${name} COMMAND test_engine "${FIXTURES}" ${name})
  set_tests_properties(engine.${name} PROPERTIES FIXTURES_REQUIRED pdfs SKIP_RETURN_CODE 77 TIMEOUT 600)
endforeach()

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_executable(test_memory test_memory.cpp)
  target_link_libraries(test_memory PRIVATE quire_core ${CMAKE_DL_LIBS})
  target_compile_options(test_memory PRIVATE -Wall -Wextra)
  add_test(NAME memory COMMAND test_memory "${FIXTURES}/plain.pdf")
  set_tests_properties(memory PROPERTIES FIXTURES_REQUIRED pdfs TIMEOUT 600)
endif()

add_test(NAME engine.fuzz COMMAND test_engine "${FIXTURES}" --fuzz 300)
set_tests_properties(engine.fuzz PROPERTIES FIXTURES_REQUIRED pdfs TIMEOUT 300)
