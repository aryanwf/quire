# Builds the pinned third-party libraries as static libraries into one prefix.
#   cmake -S core/deps -B third_party/build-linux -DCMAKE_INSTALL_PREFIX=$PWD/third_party/linux
#   cmake --build third_party/build-linux
cmake_minimum_required(VERSION 3.20)
project(quire_deps C CXX)
include(ExternalProject)

set(PDFIUM_RELEASE "https://github.com/bblanchon/pdfium-binaries/releases/download/chromium%2F8244")
if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  if(CMAKE_OSX_SYSROOT MATCHES "[Ss]imulator")
    set(PDFIUM_ASSET pdfium-ios-simulator-arm64)
    set(PDFIUM_SHA256 3902c8905a07567548b95b891cfb5e01721ee94256990c80f9bbb7f883eae0de)
  else()
    set(PDFIUM_ASSET pdfium-ios-device-arm64)
    set(PDFIUM_SHA256 5312ef7469631f68c7e9e43ad092a87fab77f21ab8eb25454775bd1d808a7435)
  endif()
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux" AND CMAKE_SYSTEM_PROCESSOR MATCHES "aarch64|arm64")
  set(PDFIUM_ASSET pdfium-linux-arm64)
  set(PDFIUM_SHA256 b9337879acbcac2d0369d7ff4b8d55a8bb6a32bfa1a77736743bcb5c2c64bfda)
else()
  message(FATAL_ERROR "No pinned PDFium build for ${CMAKE_SYSTEM_NAME}/${CMAKE_SYSTEM_PROCESSOR}")
endif()

set(PREFIX "${CMAKE_INSTALL_PREFIX}")
set(COMMON
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_INSTALL_PREFIX=${PREFIX}
  -DCMAKE_INSTALL_LIBDIR=lib
  -DCMAKE_PREFIX_PATH=${PREFIX}
  -DCMAKE_FIND_ROOT_PATH=${PREFIX}
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5
  -DBUILD_SHARED_LIBS=OFF
  -DCMAKE_MACOSX_BUNDLE=OFF)
foreach(var CMAKE_SYSTEM_NAME CMAKE_SYSTEM_PROCESSOR CMAKE_OSX_SYSROOT CMAKE_OSX_ARCHITECTURES
            CMAKE_OSX_DEPLOYMENT_TARGET CMAKE_TOOLCHAIN_FILE CMAKE_C_COMPILER CMAKE_CXX_COMPILER)
  if(${var} AND (CMAKE_CROSSCOMPILING OR NOT var MATCHES "^CMAKE_SYSTEM_"))
    list(APPEND COMMON -D${var}=${${var}})
  endif()
endforeach()

# LICENCES are files of the source that end up in PREFIX/licences/NAME.
function(quire_dep name url sha)
  cmake_parse_arguments(A "" "" "DEPENDS;ARGS;LICENCES" ${ARGN})
  ExternalProject_Add(${name}
    URL ${url}
    URL_HASH SHA256=${sha}
    DOWNLOAD_EXTRACT_TIMESTAMP ON
    DEPENDS ${A_DEPENDS}
    CMAKE_ARGS ${COMMON} ${A_ARGS})
  list(TRANSFORM A_LICENCES PREPEND "<SOURCE_DIR>/")
  ExternalProject_Add_Step(${name} licences
    DEPENDEES install
    COMMAND ${CMAKE_COMMAND} -E make_directory ${PREFIX}/licences/${name}
    COMMAND ${CMAKE_COMMAND} -E copy ${A_LICENCES} ${PREFIX}/licences/${name})
endfunction()

quire_dep(zlib https://github.com/madler/zlib/releases/download/v1.3.2/zlib-1.3.2.tar.gz
  bb329a0a2cd0274d05519d61c667c062e06990d72e125ee2dfa8de64f0119d16
  ARGS -DZLIB_BUILD_TESTING=OFF -DZLIB_BUILD_SHARED=OFF
  LICENCES LICENSE)

# qpdf needs a JPEG library to build; the engine never re-encodes images.
quire_dep(jpeg https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.2.2/libjpeg-turbo-3.2.2.tar.gz
  6d47c2b56790451c118a7a5d6a905c7a0f0ca51ba7adeaf5321f576d95ed385a
  ARGS -DENABLE_SHARED=OFF -DWITH_TURBOJPEG=OFF -DWITH_SIMD=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF
  LICENCES LICENSE.md README.ijg)

quire_dep(qpdf https://github.com/qpdf/qpdf/releases/download/v12.4.4/qpdf-12.4.4.tar.gz
  a01a144904e591f075ffb9e9e559efb52996279badd88ac46d662d3bbc5e36ef
  DEPENDS zlib jpeg
  ARGS -DBUILD_STATIC_LIBS=ON -DUSE_IMPLICIT_CRYPTO=OFF -DREQUIRE_CRYPTO_NATIVE=ON
       -DBUILD_DOC=OFF -DINSTALL_EXAMPLES=OFF
       -DZLIB_H_PATH=${PREFIX}/include -DZLIB_LIB_PATH=${PREFIX}/lib/libz.a
       -DLIBJPEG_H_PATH=${PREFIX}/include -DLIBJPEG_LIB_PATH=${PREFIX}/lib/libjpeg.a
  LICENCES LICENSE.txt NOTICE.md)

quire_dep(freetype https://download.savannah.gnu.org/releases/freetype/freetype-2.14.3.tar.xz
  36bc4f1cc413335368ee656c42afca65c5a3987e8768cc28cf11ba775e785a5f
  ARGS -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON
       -DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
  LICENCES LICENSE.TXT docs/FTL.TXT)

quire_dep(harfbuzz https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz
  e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb
  ARGS -DHB_BUILD_SUBSET=ON -DHB_BUILD_UTILS=OFF -DHB_HAVE_FREETYPE=OFF -DHB_HAVE_CORETEXT=OFF
  LICENCES COPYING)

ExternalProject_Add(pdfium
  URL ${PDFIUM_RELEASE}/${PDFIUM_ASSET}.tgz
  URL_HASH SHA256=${PDFIUM_SHA256}
  DOWNLOAD_EXTRACT_TIMESTAMP ON
  CONFIGURE_COMMAND "" BUILD_COMMAND ""
  INSTALL_COMMAND ${CMAKE_COMMAND} -E copy_directory <SOURCE_DIR> ${PREFIX}/pdfium)
