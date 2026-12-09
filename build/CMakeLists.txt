# Copyright (c) 2021-2026 [Ribose Inc](https://www.ribose.com).
# All rights reserved.
# This file is a part of the Tebako project.
#
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions
# are met:
# 1. Redistributions of source code must retain the above copyright
#    notice, this list of conditions and the following disclaimer.
# 2. Redistributions in binary form must reproduce the above copyright
#    notice, this list of conditions and the following disclaimer in the
#    documentation and/or other materials provided with the distribution.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
# ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
# TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
# PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDERS OR CONTRIBUTORS
# BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
# CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
# SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
# CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
# ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
# POSSIBILITY OF SUCH DAMAGE.

# ...................................................................
# Tebako runtime build project (tebako-runtime-ruby)
#
# Vendored from the tebako gem's CMakeLists.txt (tamatebako/tebako,
# runtime 'press -m runtime' driver) and adapted to build from the
# PRE-PATCHED ruby source published by tamatebako/ruby as the
# tfs-ruby-<version>-src.tar.gz release assets:
#  - the gem's pass1/pass1a/pass2 patch steps are gone; the source
#    tree arrives with the tebako patch set already applied
#  - the consumer-side substitutions the patched tree expects are
#    performed by build/tools/build_pass.rb (over build/lib):
#      * '@TEBAKO_MLIBS@' in template/Makefile.in  -> the platform
#        static library list (gem: PatchLibraries.mlibs)
#      * S["MAINLIBS"] in the generated config.status (post-configure);
#        on msys also S["SOLIBS"] -- the shared build's exe/DLL library
#        split (issue #40, see the RUBY_SHARED_OPTION note below)
#  - the entry driver is the modern tebako_fs_* C API one
#    (src/tebako-main.cpp, vendored from the gem)
#  - a stub libtebako-fs.a (tools/runtime entry symbols only) lets the
#    toolchain ruby link and run as a plain interpreter during
#    'make install'; it is removed after the toolchain build and the
#    final relink (tools/build_runtime, after this project builds)
#    picks up the real libtebako-fs.a
#  - image era (default, item 30b): the executable carries no embedded
#    filesystem image (zero-size incbin symbols); the standalone
#    <runtime>.tfs, mounted via TEBAKO_RUNTIME_IMAGE, is the runtime's
#    filesystem. -DTEBAKO_EMBED_IMAGE=ON restores the v1 embedded shape.
#
# Expected on the cmake command line:
#   -DTEBAKO_VERSION:STRING=x.y.z   (runtime contract version)
#   -DRUBY_VER:STRING=x.y.z         (ruby version)
#   -DRUBY_TARBALL:STRING=<path|file:// URL of tfs-ruby-<v>-src.tar.gz>
#   -DRUBY_HASH:STRING=<sha256 of the tarball>
#   -DRUNTIME_NAME:STRING=<runtime package base name, for stub.rb>
#   [-DDEPS:STRING=<deps folder>]   (default: <binary dir>/deps)
#   [-DLOG_LEVEL:STRING=error]
#   [-DREMOVE_GLIBC_PRIVATE=ON]     (linux-gnu: build patchelf)
#   [-DRUBY_CONFIGURE_TRIPLET:STRING=<canonical config.sub triplet>]
#                                   (the ruby configure's --build AND --host,
#                                    flowed from Platform::CONFIGURE_TRIPLETS;
#                                    unset keeps autoconf's config.guess)

cmake_minimum_required (VERSION 3.20)
# Version 3.20 for cmake_path

# For project( ... VERSION ... )
cmake_policy(SET CMP0048 NEW)
# DOWNLOAD_EXTRACT_TIMESTAMP option default = true
if(${CMAKE_VERSION} VERSION_GREATER "3.23.10")
  cmake_policy(SET CMP0135 NEW)
endif()

if ("-${TEBAKO_VERSION}" STREQUAL "-")
  message(FATAL_ERROR "Tebako version is not specified.")
endif()

project(tebako_runtime VERSION ${TEBAKO_VERSION})

include(ExternalProject)
# This is the default that will be overwritten for MacOS and MSys
set(GNU_BASH "bash")

include(${CMAKE_SOURCE_DIR}/cmake-scripts/macos-environment.cmake)
include(${CMAKE_SOURCE_DIR}/cmake-scripts/msys-environment.cmake)
include(${CMAKE_SOURCE_DIR}/cmake-scripts/def-external-project.cmake)

if(NOT LOG_LEVEL)
  set(LOG_LEVEL "error")
endif()

execute_process(
  COMMAND "${GNU_BASH}"
          "-c"
          "echo \$OSTYPE"
  RESULT_VARIABLE OSTYPE_RES
  OUTPUT_VARIABLE OSTYPE_TXT
  OUTPUT_STRIP_TRAILING_WHITESPACE
)
if(OSTYPE_RES EQUAL 0)
  message(STATUS "OSTYPE: '${OSTYPE_TXT}'")
else(OSTYPE_RES EQUAL 0)
  message(FATAL_ERROR "Failed to detect OSTYPE: ${OSTYPE_TXT}")
endif(OSTYPE_RES EQUAL 0)

# The ruby interpreter running the build tooling (build_pass.rb)
find_program(RUBY_INTERP NAMES ruby)
if(NOT RUBY_INTERP)
  message(FATAL_ERROR "ruby interpreter not found (needed to run the build tooling)")
endif()
message(STATUS "Build tooling ruby: ${RUBY_INTERP}")

set(IS_GNU OFF)
set(IS_MUSL OFF)
set(IS_MSYS OFF)
set(IS_DARWIN OFF)
set(RB_W32 OFF)
set(RUBY_WITHOUT_EXT "dbm,win32,win32ole,-test-/*")
option(DWARFS_PRELOAD "Deploy the prebuilt libtfs package from the GitHub release (OFF builds libtfs from source with the vcpkg toolchain)" ON)
# Image era (item 30b): the runtime executable ships WITHOUT the embedded
# incbin filesystem image; the standalone <runtime>.tfs next to it (mounted
# via TEBAKO_RUNTIME_IMAGE -- see src/tebako-main.cpp) is the runtime's
# filesystem. ON restores the v1 shape (the image embeds and the variable
# is ignored unless set) for consumers that resolve the executable alone.
option(TEBAKO_EMBED_IMAGE "Embed the runtime filesystem image into the executable (v1 shape)" OFF)
if(DEFINED ENV{DWARFS_PRELOAD})
  set(DWARFS_PRELOAD $ENV{DWARFS_PRELOAD} CACHE BOOL "Deploy the prebuilt libtfs package from the GitHub release" FORCE)
endif()
set(WITH_PATCHELF OFF)

if("${OSTYPE_TXT}" MATCHES "^linux-gnu.*")
  set(IS_GNU ON)
  if(REMOVE_GLIBC_PRIVATE)
    set(WITH_PATCHELF ON)
  endif(REMOVE_GLIBC_PRIVATE)
elseif("${OSTYPE_TXT}" MATCHES "^linux-musl.*")
  set(IS_MUSL ON)
elseif("${OSTYPE_TXT}" MATCHES "^msys*" OR "${OSTYPE_TXT}" MATCHES "^cygwin*")
  set(IS_MSYS ON)
  set(RB_W32 ON)
  set(RUBY_WITHOUT_EXT "dbm,syslog,pty,gdbm,readline,-test-/*")
elseif("${OSTYPE_TXT}" MATCHES "^darwin.*")
  set(IS_DARWIN ON)
endif()

if(${RUBY_VER} VERSION_LESS "3.1.0")
  set(OPENSSL_VER "1.1")
else(${RUBY_VER} VERSION_LESS "3.1.0")
  set(OPENSSL_VER "3")
endif(${RUBY_VER} VERSION_LESS "3.1.0")


if(IS_DARWIN)
  execute_process(
    COMMAND "sysctl" "-n" "hw.ncpu"
    RESULT_VARIABLE NCORES_RES
    OUTPUT_VARIABLE NCORES
    OUTPUT_STRIP_TRAILING_WHITESPACE
  )
else(IS_DARWIN)
  execute_process(
    COMMAND "nproc" "--all"
    RESULT_VARIABLE NCORES_RES
    OUTPUT_VARIABLE NCORES
    OUTPUT_STRIP_TRAILING_WHITESPACE
  )
endif(IS_DARWIN)

if(NCORES_RES EQUAL 0)
  message(STATUS "NCORES: ${NCORES}")
else(NCORES_RES EQUAL 0)
  set(NCORES 4)
  message(WARNING "Failed to detect NCORES, resetting to ${NCORES} (default)")
endif(NCORES_RES EQUAL 0)

# Various locations for external projects
set(DEPS ${CMAKE_CURRENT_BINARY_DIR}/deps CACHE STRING "Dependencies' folder'")
set(DEPS_INCLUDE_DIR ${DEPS}/include)
set(DEPS_SRC_DIR ${DEPS}/src)
set(DEPS_LIB_DIR ${DEPS}/lib)
set(DEPS_BIN_DIR ${DEPS}/bin)
set(DEPS_SBIN_DIR ${DEPS}/sbin)

# Generated files (tebako-version.h, tebako-fs.cpp, local/stub.rb)
set(GEN_DIR ${CMAKE_CURRENT_BINARY_DIR}/gen)

# ...................................................................
# External projects

if ("-${RUBY_VER}" STREQUAL "-" OR "-${RUBY_HASH}" STREQUAL "-" OR "-${RUBY_TARBALL}" STREQUAL "-")
  message(FATAL_ERROR "Ruby version, source tarball and its SHA256 must be specified (RUBY_VER, RUBY_TARBALL, RUBY_HASH)")
endif()

# msys consumes the two-pass scenario source: the pass-1 tarball drives the
# main tree (toolchain build); the pass-2 tree (final-build GNUmakefile.in
# variant) is overlaid after the toolchain stage.
if(IS_MSYS AND ("-${RUBY_TARBALL_P2}" STREQUAL "-" OR "-${RUBY_HASH_P2}" STREQUAL "-"))
  message(FATAL_ERROR "msys builds need the pass-2 source tarball and its SHA256 (RUBY_TARBALL_P2, RUBY_HASH_P2)")
endif()

set(RUBY_PRJ _ruby_${RUBY_VER})
set(RUBY_SOURCE_DIR ${DEPS}/src/${RUBY_PRJ})
set(RUBY_BINARY_DIR ${DEPS}/src/${RUBY_PRJ})
set(RUBY_STASH_DIR ${DEPS}/stash_${RUBY_VER})

string(SUBSTRING ${RUBY_VER} 0 3 RUBY_VER_BASE)
string(CONCAT RUBY_API_VER ${RUBY_VER_BASE} ".0")

# libtfs (former libdwarfs-wr): DWARFS_WR_TAG selects the libtfs git tag for
# the source build and the matching GitHub release for the prebuilt package.
# v0.13.0: the legacy tebako C/C++ API is fully removed (modern tebako_fs_*
# only) and the pure-C dirent helper is merged into libtfs.a.
def_ext_prj_g(DWARFS_WR "v0.13.0")

# Provisions libtfs (prebuilt package or vcpkg toolchain for the source
# build), the prebuilt mkdwarfs, and -- for the prebuilt path -- the
# transitive static dependencies the libtfs package does not ship.
# Sets LIBTFS_* variables summarized below.
include(${CMAKE_SOURCE_DIR}/cmake/tebako-libtfs.cmake)

# The v2 link (image era): tebako-rs is the shipping TFS implementation
# and owns the canonical c_api.h (the link unit carries it at include/).
# Deploy it over the libtfs package's older copy — the provisioning above
# re-copies its header every configure, so this must come after.
if(TEBAKO_RUST_DRIVER AND DEFINED ENV{TEBAKO_RUST_LIBDIR} AND EXISTS "$ENV{TEBAKO_RUST_LIBDIR}/include")
  file(COPY "$ENV{TEBAKO_RUST_LIBDIR}/include/" DESTINATION "${LIBTFS_INCLUDE_DIR}")
  message(STATUS "c_api.h: canonical tebako-rs header deployed over the libtfs copy")
endif()

# incbin (graphitemaster/incbin): single-header asset embedding used by
# include/tebako/tebako-fs.h and the generated tebako-fs.cpp. It was deployed
# into ${DEPS_INCLUDE_DIR} by the libdwarfs-wr package; libtfs does not carry
# it, so tebako provisions it directly.
def_ext_prj_g(INCBIN "6e576cae5ab5810f25e2631f2e0b80cbe7dc8cbf")
set(INCBIN_HEADER "${DEPS_INCLUDE_DIR}/incbin/incbin.h")
set(INCBIN_SHA256 "70995329299ec55d414ad6df6929ddcfe0a43a40102cf6c05ff3c74ddd2765cb")
set(__INCBIN_DOWNLOAD ON)
if(EXISTS "${INCBIN_HEADER}")
  file(SHA256 "${INCBIN_HEADER}" __INCBIN_CURRENT)
  if(__INCBIN_CURRENT STREQUAL INCBIN_SHA256)
    set(__INCBIN_DOWNLOAD OFF)
  endif()
endif()
if(__INCBIN_DOWNLOAD)
  message(STATUS "incbin: fetching incbin.h @ ${INCBIN_TAG}")
  file(MAKE_DIRECTORY "${DEPS_INCLUDE_DIR}/incbin")
  file(DOWNLOAD "https://raw.githubusercontent.com/graphitemaster/incbin/${INCBIN_TAG}/incbin.h"
       "${INCBIN_HEADER}" EXPECTED_HASH "SHA256=${INCBIN_SHA256}"
       STATUS __INCBIN_STATUS)
  list(GET __INCBIN_STATUS 0 __INCBIN_CODE)
  list(GET __INCBIN_STATUS 1 __INCBIN_MSG)
  if(NOT __INCBIN_CODE EQUAL 0)
    file(REMOVE "${INCBIN_HEADER}")
    message(FATAL_ERROR "incbin: failed to download incbin.h: ${__INCBIN_MSG}")
  endif()
  message(STATUS "incbin: SHA256 verified (${INCBIN_SHA256})")
endif()

def_ext_prj_g(PATCHELF "65e14792061c298f1d2bc44becd48a10cbf0bc81")

# libyaml 0.2.5, the version the rest of the fleet links (brew, the
# linux containers' libyaml-dev/yaml-dev): built from the upstream
# release tarball into the deps prefix on msys (the ExternalProject
# below owns the why), never from msys2's package. The autotools
# configure, not the tarball's CMakeLists: upstream's dist excludes
# the CMake support files (cmake/config.h.in, yamlConfig.cmake.in are
# in the git tree only), so the CMake path fails at configure_file.
def_ext_prj_t(LIBYAML "0.2.5" "c642ae9b75fee120b2d96c712538bd2cf283228d2337df2cf2988e3c02678ef4")

# libyaml's configure canonicalizes the same pinned triplet the ruby
# build runs (RUBY_CONFIGURE_TRIPLET, Platform::CONFIGURE_TRIPLETS);
# the tarball's config.sub (2018-02-22) canonicalizes both
# x86_64-w64-mingw32 and aarch64-w64-mingw32 (probed directly — it
# validates parts, not combinations). Bare invocations (no -D) keep
# autoconf's guess, like the ruby build.
set(LIBYAML_TRIPLE_OPTIONS "")
if(DEFINED RUBY_CONFIGURE_TRIPLET)
  set(LIBYAML_TRIPLE_OPTIONS "--build=${RUBY_CONFIGURE_TRIPLET} --host=${RUBY_CONFIGURE_TRIPLET}")
endif()

set(LIBYAML_RUBY_OPTION "")
set(RUBY_LIBS "")
if(${RUBY_VER} VERSION_LESS "3.2.0")
  set(LIBYAML_RUBY_OPTION "--enable-bundled-libyaml")
endif(${RUBY_VER} VERSION_LESS "3.2.0")

message("Configuration summary:")
message(STATUS "ruby: v${RUBY_VER} at ${RUBY_SOURCE_DIR}")
message(STATUS "ruby source tarball: ${RUBY_TARBALL}")

if(DWARFS_PRELOAD)
  message(STATUS "libtfs: v${LIBTFS_VERSION} prebuilt package (${LIBTFS_PLATFORM}) at ${LIBTFS_LIB_DIR}")
else(DWARFS_PRELOAD)
  message(STATUS "libtfs: source build @${DWARFS_WR_TAG} at ${DWARFS_WR_SOURCE_DIR}")
endif(DWARFS_PRELOAD)
message(STATUS "libtfs headers: ${LIBTFS_INCLUDE_DIR}")
message(STATUS "mkdwarfs: ${LIBTFS_MKDWARFS}")
if(LIBTFS_VCPKG_TRIPLET_DIR)
  message(STATUS "libtfs transitive dependencies (vcpkg): ${LIBTFS_VCPKG_TRIPLET_DIR}")
else()
  message(STATUS "libtfs transitive dependencies (vcpkg): ${LIBTFS_VCPKG_INSTALLED_DIR}/<triplet> (resolved during the libtfs build)")
endif()

# ...................................................................
# Filesystem locations

# DATA_SRC_DIR folder is used to collect all files that need to be packaged
set(DATA_SRC_DIR  ${CMAKE_CURRENT_BINARY_DIR}/s)
# DATA_PRE_DIR folder is used to build gems  that need to be packaged
set(DATA_PRE_DIR  ${CMAKE_CURRENT_BINARY_DIR}/r)
# DATA_BIN_DIR folder is used to create packaged filesystem
set(DATA_BIN_DIR  ${CMAKE_CURRENT_BINARY_DIR}/p)
# DATA_BIN_FILE is packaged filesystem itself
set(DATA_BIN_FILE ${DATA_BIN_DIR}/fs.bin)
# Target binary directory
set (TBD ${DATA_SRC_DIR}/bin)
# Target library directory
set (TLIBD ${DATA_SRC_DIR}/lib)
# Target 'local' directory
set (TLD ${DATA_SRC_DIR}/local)
# TGD folder is used to install gems
set (TGD ${DATA_SRC_DIR}/lib/ruby/gems/${RUBY_API_VER})
# The mount root FLOWS from the source tarball's tebako-mount-root
# manifest (-DFS_MOUNT_POINT from builder.rb; tamatebako/ruby owns the
# value, and builder.rb refuses a manifest-less tarball with exit 132).
# The convention below is the default for bare cmake invocations only —
# keep it equal to the current patch literals (A:/t, owner-final).
if(NOT DEFINED FS_MOUNT_POINT)
  if(${IS_MSYS})
    set(FS_MOUNT_POINT "A:/t")
  else(${IS_MSYS})
    set(FS_MOUNT_POINT "/__tfs__")
  endif(${IS_MSYS})
endif(NOT DEFINED FS_MOUNT_POINT)

# The override capability the source tarball declares (spec 17 §1):
# builder.rb flows the tebako-mount-root-override manifest here; the
# deploy pass emits the image layout's mount_root_override grant only
# when the source carries the loadpath patch. Bare invocations stay
# closed (OFF), the fail-closed direction.
if(NOT DEFINED MOUNT_ROOT_OVERRIDE)
  set(MOUNT_ROOT_OVERRIDE OFF)
endif(NOT DEFINED MOUNT_ROOT_OVERRIDE)

message(STATUS "DATA_SRC_DIR: ${DATA_SRC_DIR}")
message(STATUS "DATA_PRE_DIR: ${DATA_PRE_DIR}")
message(STATUS "DATA_BIN_DIR: ${DATA_BIN_DIR}")
message(STATUS "DATA_BIN_FILE: ${DATA_BIN_FILE}")
message(STATUS "Target binary directory: ${TBD}")
message(STATUS "Target library directory: ${TLIBD}")
message(STATUS "Target local directory: ${TLD}")
message(STATUS "Target Gem directory: ${TGD}")
message(STATUS "FS_MOUNT_POINT: ${FS_MOUNT_POINT}")
message(STATUS "Building for Win32 Ruby (RB_W32): ${RB_W32}")
message(STATUS "Removing GLIBC_PRIVATE reference: ${WITH_PATCHELF}")
message(STATUS "Embedding the filesystem image (v1 shape): ${TEBAKO_EMBED_IMAGE}")

# ...................................................................
# Other options

message(STATUS "Not building Ruby extensions: ${RUBY_WITHOUT_EXT}")

# ...................................................................
# Generated files (the runtime-mode subset of the gem's codegen:
# tebako-version.h, the stub filesystem translation unit, stub.rb)

string(REPLACE "." ";" __TEBAKO_VPARTS ${TEBAKO_VERSION})
list(GET __TEBAKO_VPARTS 0 TEBAKO_VERSION_MAJOR)
list(GET __TEBAKO_VPARTS 1 TEBAKO_VERSION_MINOR)
list(GET __TEBAKO_VPARTS 2 TEBAKO_VERSION_TEENY)

if ("-${RUNTIME_NAME}" STREQUAL "-")
  set(RUNTIME_NAME "tebako-runtime")
endif()

configure_file(${CMAKE_SOURCE_DIR}/resources/tebako-version.h.in ${GEN_DIR}/tebako-version.h @ONLY)

# The filesystem translation unit: v1 builds embed ${DATA_BIN_FILE} via
# incbin (the deploy pass writes it with mkdwarfs); image-era builds carry
# the zero-size symbols instead (gfsSize == 0 -- the driver then mounts the
# image TEBAKO_RUNTIME_IMAGE names; src/tebako-main.cpp). The zero symbols
# mirror INCBIN(fs, ...) so the driver links unchanged either way.
if(TEBAKO_EMBED_IMAGE)
  set(TEBAKO_FS_IMAGE_DEF "INCBIN(fs, \"${DATA_BIN_FILE}\");")
else(TEBAKO_EMBED_IMAGE)
  # extern-and-initializer: definitions with EXTERNAL linkage (a plain
  # namespace-scope const is internal in C++ and the driver would not link)
  set(TEBAKO_FS_IMAGE_DEF "/* Image era: no embedded image (item 30b) */\n\
extern const INCBIN_ALIGN unsigned char gfsData[] = {0};\n\
extern const unsigned char* const gfsEnd = gfsData;\n\
extern const unsigned int gfsSize = 0;")
endif(TEBAKO_EMBED_IMAGE)

# The tebako_main shim (Rust-driver builds only): the v1 entry hook
# ruby's patched main.c calls, defined HERE so the runtime root is the
# exe's own compiled-in fs_mount_point. The factory is the single owner
# of the value — the driver crate carries no copy, so exe and driver
# cannot drift (the 2026-08-01 msys class: driver mounted the POSIX
# root, ruby looked in the drive-letter root). The driver archive's own
# tebako_main member is never pulled (the symbol is already defined) —
# so the shim also replicates that entry's other side effect, the
# TEBAKO_CONTRACT_VERSION export (roadmap 45): the runtime is
# authoritative for the contract it speaks, an inherited value is always
# overwritten, and the value FLOWS from the driver's
# tebako_driver_contract_version() getter — never a factory-side literal
# (SSOT). The boot smoke reads the export inside the runtime and pins it
# against contract.yml, the value the release manifest declares.
if(TEBAKO_RUST_DRIVER)
  set(TEBAKO_MAIN_SHIM "\
// The v1 entry hook (TEBAKO_RUST_DRIVER builds): exports the linked\n\
// driver's compiled-in contract version (roadmap 45), then forwards to\n\
// the Rust driver's generic boot with the exe's own compiled-in mount\n\
// point. The miniruby pass-through exports nothing (a build-time tool).\n\
#include <stdio.h>\n\
#include <stdlib.h>\n\
#include <string.h>\n\
#ifdef _WIN32\n\
// Declared directly (not via <windows.h>) to keep this TU lean; the exe\n\
// links kernel32 regardless. GetTempPathA is std::env::temp_dir()'s\n\
// windows source (the driver's TEBAKO_EXEC_CACHE root) — on ASCII temp\n\
// paths the two agree byte-for-byte (a non-ASCII temp dir is the ANSI\n\
// channel's documented limit, shared by _putenv_s).\n\
extern \"C\" __declspec(dllimport) unsigned long __stdcall GetTempPathA(unsigned long nBufferLength, char* lpBuffer);\n\
// The first 16 hex of the <image>.sha256 sidecar's leading token — the\n\
// store sidecar's sha prefix, spec 22 §6's image-key idiom (the rule the\n\
// driver's exec_cache::image_key applies: a sidecar that does not parse\n\
// is no key source there, and no export here).\n\
static int tebako_image_sidecar_key(const char* image, char* key16) {\n\
  char sidecar[8192];\n\
  char token[257];\n\
  size_t len, i;\n\
  FILE* f;\n\
  int n = snprintf(sidecar, sizeof(sidecar), \"%s.sha256\", image);\n\
  if (n <= 0 || (size_t)n >= sizeof(sidecar)) return 0;\n\
  f = fopen(sidecar, \"r\");\n\
  if (f == nullptr) return 0;\n\
  token[0] = 0;\n\
  if (fscanf(f, \"%256s\", token) != 1) { fclose(f); return 0; }\n\
  fclose(f);\n\
  len = strlen(token);\n\
  if (len != 64) return 0;\n\
  for (i = 0; i < 64; i++) {\n\
    char c = token[i];\n\
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) return 0;\n\
  }\n\
  memcpy(key16, token, 16);\n\
  key16[16] = 0;\n\
  return 1;\n\
}\n\
// The materialized CA bundle's host path (spec 22 §4/§6):\n\
// <temp>/tebako-exec-<key>/resources/<key>/ssl/cert.pem — forward slashes\n\
// past GetTempPath's trailing separator: the CRT's fopen resolves mixed\n\
// separators uniformly.\n\
static int tebako_materialized_cert_path(const char* image, char* out, size_t out_size) {\n\
  char key[17];\n\
  char temp[4096];\n\
  unsigned long n;\n\
  int m;\n\
  if (image == nullptr || image[0] == 0) return 0;\n\
  if (!tebako_image_sidecar_key(image, key)) return 0;\n\
  n = GetTempPathA((unsigned long)sizeof(temp), temp);\n\
  if (n == 0 || n >= sizeof(temp)) return 0;\n\
  m = snprintf(out, out_size, \"%stebako-exec-%s/resources/%s/ssl/cert.pem\", temp, key, key);\n\
  return m > 0 && (size_t)m < out_size;\n\
}\n\
#endif\n\
extern \"C\" {\n\
  int tebako_driver_boot(int* argc, char*** argv, const char* runtime_root);\n\
  unsigned int tebako_driver_contract_version(void);\n\
  int tebako_main(int* argc, char*** argv) {\n\
    if (strstr((*argv)[0], \"miniruby\") == nullptr) {\n\
      char contract_version[16];\n\
      snprintf(contract_version, sizeof(contract_version), \"%u\", tebako_driver_contract_version());\n\
#ifdef _WIN32\n\
      _putenv_s(\"TEBAKO_CONTRACT_VERSION\", contract_version);\n\
      // Windows CA roots (0.16.6, spec 22 §4 class R): the env image\n\
      // ships the pinned curl CA bundle at /ssl/cert.pem (CaBundle) and\n\
      // declares it in /__tpkg__/manifest.yaml's materialize list, so\n\
      // the driver extracts it per boot to the host path\n\
      // tebako_materialized_cert_path composes. libcrypto reads its cert\n\
      // store through its OWN native CRT IO, which the VFS never\n\
      // interposes — the 0.16.5 in-VFS export could not reach it — so\n\
      // the export names the materialized HOST path. Composed pre-boot\n\
      // (TEBAKO_EXEC_CACHE is not yet exported) from the same inputs the\n\
      // driver uses: TEBAKO_RUNTIME_IMAGE, its store sidecar, GetTempPath.\n\
      // The file itself appears in the driver's class-R pass, before the\n\
      // interpreter handoff. POSIX needs nothing: vcpkg's unix openssl\n\
      // builds with --openssldir=/etc/ssl, which the host supplies.\n\
      {\n\
        const char* user_ssl_cert_file = getenv(\"SSL_CERT_FILE\");\n\
        if (user_ssl_cert_file == nullptr || user_ssl_cert_file[0] == 0) {\n\
          char ssl_cert_file[8192];\n\
          if (tebako_materialized_cert_path(getenv(\"TEBAKO_RUNTIME_IMAGE\"), ssl_cert_file, sizeof(ssl_cert_file))) {\n\
            _putenv_s(\"SSL_CERT_FILE\", ssl_cert_file);\n\
          }\n\
          // Store-less boot (no image named, or no sidecar — a dev\n\
          // tree): the driver keys the extraction by the image-PATH\n\
          // hash this shim cannot compute, and the 0.16.5/0.16.6 in-VFS\n\
          // fallback (<mount_root>/ssl/cert.pem) named a VFS path native\n\
          // libcrypto cannot read (tebako#437) — so SSL_CERT_FILE stays\n\
          // UNSET here. The driver takes ownership of the variable\n\
          // post-materialization going forward; a store-less windows\n\
          // boot keeps failing loudly the same way it already does.\n\
        }\n\
      }\n\
#else\n\
      setenv(\"TEBAKO_CONTRACT_VERSION\", contract_version, 1);\n\
#endif\n\
    }\n\
    return tebako_driver_boot(argc, argv, tebako::fs_mount_point);\n\
  }\n\
}")
else()
  set(TEBAKO_MAIN_SHIM "/* v1 C++ driver build: tebako_main lives in tebako-main.cpp */")
endif()
configure_file(${CMAKE_SOURCE_DIR}/resources/tebako-fs.cpp.in ${GEN_DIR}/tebako-fs.cpp @ONLY)
configure_file(${CMAKE_SOURCE_DIR}/resources/stub.rb.in ${GEN_DIR}/local/stub.rb @ONLY)

# ...................................................................
# DwarFS-based tebako filesystem library (libtfs)

# ...................................................................
# The libraries provided by libtfs (prebuilt package or source build):
# libtfs.a (v0.13.0 merges the former pure-C dirent helper). These
# forward-declarations and BUILD_BYPRODUCTS are required to support 'Ninja'
# Otherwise add_dependencies would be enough for 'Unix makefiles' generator

set(__LIBTFS "${DEPS_LIB_DIR}/libtfs.a")

if(DWARFS_PRELOAD)
  # Everything for the prebuilt path (download, SHA256 verification,
  # deployment to ${DEPS}, vcpkg transitive dependencies) was done at
  # configure time by cmake/tebako-libtfs.cmake; the target only keeps the
  # dependency graph (ruby, setup) intact.
  add_custom_target(${DWARFS_WR_PRJ}
    COMMAND ${CMAKE_COMMAND} -E echo "libtfs v${LIBTFS_VERSION} prebuilt package [${LIBTFS_PLATFORM}] deployed to ${DEPS}"
  )
else(DWARFS_PRELOAD)
  ExternalProject_Add(${DWARFS_WR_PRJ}
    GIT_SHALLOW true
    PREFIX ${DEPS}
    GIT_REPOSITORY https://github.com/tamatebako/libtfs.git
    GIT_TAG ${DWARFS_WR_TAG}
    SOURCE_DIR ${DWARFS_WR_SOURCE_DIR}
    BINARY_DIR ${DWARFS_WR_BINARY_DIR}
    UPDATE_COMMAND ""
    BUILD_COMMAND ${CMAKE_COMMAND} --build ${DWARFS_WR_BINARY_DIR} --parallel ${NCORES}
    CMAKE_ARGS -DCMAKE_INSTALL_PREFIX=${DEPS}
               -DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}
               -DWITH_TESTS:BOOL=OFF
               -DWITH_ASAN:BOOL=OFF
               -DWITH_COVERAGE:BOOL=OFF
               -DWITH_LEGACY_TEBAKO_API:BOOL=ON
               # SquashFS adapter stays off in tebako builds (LGPL; tebako
               # packages use the dwarfs/zip backends only)
               -DWITH_SQUASHFS:BOOL=OFF
               -DMKDWARFS=${DEPS_BIN_DIR}/mkdwarfs
               -DTEBAKO_BUILD_SCOPE=LIB
               -DOPENSSL_VERSION=${OPENSSL_VER}
               -DRB_W32=${RB_W32}
               -DCMAKE_TOOLCHAIN_FILE=${VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake
               -DVCPKG_INSTALLED_DIR=${LIBTFS_VCPKG_INSTALLED_DIR}
               ${LIBTFS_VCPKG_EP_TRIPLET_ARG}
               -GNinja
    BUILD_BYPRODUCTS ${__LIBTFS}
  )
endif(DWARFS_PRELOAD)

if(IS_GNU)
  ExternalProject_Add(${PATCHELF_PRJ}
    GIT_SHALLOW true
    PREFIX ${DEPS}
    GIT_REPOSITORY https://github.com/chitao1234/patchelf.git
    GIT_TAG ${PATCHELF_WR_TAG}
    SOURCE_DIR ${PATCHELF_SOURCE_DIR}
    BINARY_DIR ${PATCHELF_BINARY_DIR}
    UPDATE_COMMAND ""
    CONFIGURE_COMMAND ${CMAKE_COMMAND} -E chdir ${PATCHELF_SOURCE_DIR} ./bootstrap.sh
              COMMAND ${PATCHELF_SOURCE_DIR}/configure
                  --srcdir=${PATCHELF_SOURCE_DIR}
                  --prefix=${DEPS}
    TEST_COMMAND ""
  )
endif(IS_GNU)

# libyaml, from source into the deps prefix (msys only) — psych's static
# archive and yaml.h: MAINLIBS'/SOLIBS' LIBYAML token resolves
# -l:libyaml.a from ${DEPS_LIB_DIR}, and the ext's find_header probes
# ${DEPS_INCLUDE_DIR} off RUBY_C_FLAGS. tebako-runtime-ruby#392: msys2's
# rolling repo dropped libyaml.a in mingw-w64-*-libyaml-0.2.6-1 (the
# "MSYS2 rides the rolling repo" named gap firing — every windows link
# died 'cannot find -l:libyaml.a'), so the archive is never the
# package's contents again; the legs no longer install libyaml:p.
# The ${GNU_BASH} -c invocation is the ruby ExternalProject's own
# configure idiom (the msys legs run every autotools step through it);
# CC pins the top build's compiler so the archive's objects are the
# same toolchain's as every other deps artifact. The vendored autotools
# dep must never regenerate its aclocal.m4/configure/Makefile.in: the
# tarball's copies are valid and newer than configure.ac, but a
# cache-restore or extract-timestamp artifact can flip the freshness and
# make's aclocal.m4 rule fires — and aclocal-1.15 cannot regenerate on
# this toolchain (gettext-devel's progtest.m4 is absent from its macro
# dir, so aclocal dies with "file '…/usr/share/aclocal/progtest.m4' does
# not exist", the windows/3.1.6 leg of the 0.17.21 publish). The touch
# pins every autotools output newer than configure.ac, so make never
# regenerates and aclocal never runs.
if(IS_MSYS)
  ExternalProject_Add(${LIBYAML_PRJ}
    PREFIX ${DEPS}
    URL https://pyyaml.org/download/libyaml/yaml-${LIBYAML_VER}.tar.gz
    URL_HASH SHA256=${LIBYAML_HASH}
    DOWNLOAD_NO_PROGRESS true
    SOURCE_DIR ${LIBYAML_SOURCE_DIR}
    BINARY_DIR ${LIBYAML_BINARY_DIR}
    UPDATE_COMMAND ""
    PATCH_COMMAND ${GNU_BASH} -c "cd ${LIBYAML_SOURCE_DIR} && touch aclocal.m4 configure include/config.h.in config/ltmain.sh config/config.guess config/config.sub && find . -name Makefile.in -exec touch {} +"
    CONFIGURE_COMMAND ${GNU_BASH} -c "CC='${CMAKE_C_COMPILER}' ${LIBYAML_SOURCE_DIR}/configure --prefix=${DEPS} --disable-shared --enable-static ${LIBYAML_TRIPLE_OPTIONS}"
    BUILD_COMMAND ${GNU_BASH} -c "make -j${NCORES}"
    INSTALL_COMMAND ${GNU_BASH} -c "make install"
    BUILD_BYPRODUCTS ${DEPS_LIB_DIR}/libyaml.a
    TEST_COMMAND ""
  )
endif(IS_MSYS)

# ...................................................................
# Ruby (pre-patched source, tfs-ruby-<version>-src.tar.gz)

set(RUBY_L_FLAGS "-L${DEPS_LIB_DIR} -L${CMAKE_CURRENT_BINARY_DIR}")
if(LIBTFS_VCPKG_TRIPLET_DIR)
  # Transitive static deps of libtfs (dwarfs reader set, flatbuffers, zip,
  # codecs) live in the vcpkg install tree; referenced as -l:lib<name>.a in
  # the patched ruby MAINLIBS (build_pass.rb 'prepare', Mlibs)
  string(CONCAT RUBY_L_FLAGS ${RUBY_L_FLAGS} " -L${LIBTFS_VCPKG_TRIPLET_DIR}/lib")
endif(LIBTFS_VCPKG_TRIPLET_DIR)
set(RUBY_C_FLAGS "-fPIC -I${DEPS_INCLUDE_DIR} -I${CMAKE_CURRENT_SOURCE_DIR}/include -Wno-incompatible-pointer-types")
if(LIBTFS_VCPKG_TRIPLET_DIR)
  # The transitive deps' headers (deployed from the libtfs-deps package or
  # installed by vcpkg) live in the triplet include dir. Baked into rbconfig
  # via the ruby build, this -I lets mkmf-driven gem native extensions
  # (e.g. the brotli gem) resolve headers like <brotli/encode.h> when the
  # packaged build runs gem install.
  string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -I${LIBTFS_VCPKG_TRIPLET_DIR}/include")
endif(LIBTFS_VCPKG_TRIPLET_DIR)

if(${RUBY_VER} VERSION_LESS "3.2.0" AND CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL "15.0.0" AND "${CMAKE_CXX_COMPILER_ID}" STREQUAL "GNU")
  string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -std=gnu17")
endif(${RUBY_VER} VERSION_LESS "3.2.0" AND CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL "15.0.0" AND "${CMAKE_CXX_COMPILER_ID}" STREQUAL "GNU")

# Shadow
# https://github.com/deivid-rodriguez/byebug/issues/825
# (it happens under some conditions though it is hard to explain when)
if (CMAKE_CXX_COMPILER_ID MATCHES "Clang")
  string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -fdeclspec")
endif()

set(C_FLAGS_DEST cflags)

if(IS_DARWIN)
  string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -I${BREW_PREFIX}/opt/openssl@${OPENSSL_VER}/include -I${BREW_PREFIX}/opt/zlib/include -I${BREW_PREFIX}/include")
  string(CONCAT RUBY_L_FLAGS ${RUBY_L_FLAGS} " -L${BREW_PREFIX}/opt/openssl@${OPENSSL_VER}/lib -L${BREW_PREFIX}/opt/zlib/lib  -L${BREW_PREFIX}/lib")
  set(OPENSSL_RUBY_OPTION "--with-openssl-dir=${BREW_PREFIX}/opt/openssl@${OPENSSL_VER}")
else(IS_DARWIN)
  if(IS_MUSL)
    string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -DENABLE_PATH_CHECK=0")
    if("${OPENSSL_VER}" EQUAL "1.1")
      set(OPENSSL_RUBY_OPTION "--with-openssl-dir=${DEPS}")
    endif("${OPENSSL_VER}" EQUAL "1.1")
  endif(IS_MUSL)

  if(RB_W32)
    string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -DRB_W32=1")
    # The msys C++ runtime archive, keyed on the host arch: ucrt64 (x64)
    # is a gcc toolchain (libstdc++.a); clangarm64 (arm64) is the llvm
    # toolchain and has no libstdc++.a at all — a hardcoded -l:libstdc++.a
    # here lands in configure's LDFLAGS and fails its compiler sanity test
    # with the misleading "C compiler cannot create executables" (the
    # 3.4.10/4.0.6 windows-arm64 legs, run 35530045916).
    string(TOLOWER "${CMAKE_HOST_SYSTEM_PROCESSOR}" __TEBAKO_HOST_ARCH)
    if(__TEBAKO_HOST_ARCH MATCHES "^(aarch64|arm64)$")
      set(__TEBAKO_CXXRT_FLAG "-l:libc++.a")
      # winpthreads 14.0.0 (clangarm64) defines clock_gettime/clock_getres
      # as static inline in pthread_time.h and exports the real symbols
      # only from libwinpthread.a, which configure's bare link probe never
      # links — the checks land "no" and win32.c's fallback definitions
      # collide with the header's inlines (redefinition errors, runs
      # 35543916160 + 35553191096). The toolchain is fully capable (the
      # lib exports T clock_gettime); pin the two probes instead of
      # carrying a source patch.
      set(RUBY_ACCV_OVERRIDES "ac_cv_func_clock_gettime=yes ac_cv_func_clock_getres=yes")
      # MSYS2's clangarm64 openssl is 4.x: the ENGINE API is removed for
      # real (DH_get0_engine & co. gone from libcrypto), but the 4.x
      # headers define no OPENSSL_NO_ENGINE for consumers to key on —
      # ruby's bundled ext guards its DH_get0_engine call on exactly that
      # macro, so the guard misfires and the shared-libruby link dies on
      # the undefined symbol (trr#372; runs 43834410027 + 43833720669,
      # the repo's 3.6.5 → 4.1.0 move). Define it here until the bundled
      # ext learns the version guard. ucrt64 needs nothing until its
      # openssl moves to 4.x.
      string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " -DOPENSSL_NO_ENGINE=1")
    else()
      set(__TEBAKO_CXXRT_FLAG "-l:libstdc++.a")
    endif()
    string(CONCAT RUBY_L_FLAGS ${RUBY_L_FLAGS} " ${__TEBAKO_CXXRT_FLAG} -L${TLIBD}")
    # vcpkg's static libcrypto.a (the CAPI engine, e_capi.obj) references
    # the CryptoAPI certificate store (CertFreeCertificateContext & co.),
    # but ruby's default mingw $LIBS lack -lcrypt32, so every ext/openssl
    # have_func link probe failed with undefined Cert* references and the
    # OpenSSL-1.1.0 accessor fallbacks in openssl_missing.c compiled
    # against opaque 3.x structs (tebako#345). mkmf appends $LIBS after
    # -lssl/-lcrypto, so LIBS here lands in the right order for static
    # linking; advapi32/user32 cover the rest of the usual static-openssl
    # system-lib tail.
    set(RUBY_LIBS "-lcrypt32 -ladvapi32 -luser32")
    set(C_FLAGS_DEST cppflags)
  endif(RB_W32)

  # Ruby 2.7 configure script error
  if(${RUBY_VER} VERSION_LESS "3.0.0")
    set(C_FLAGS_DEST cppflags)
  endif()
endif(IS_DARWIN)

# The msys runtime is --enable-shared (issue #40): native extensions bind
# through the shared libruby -- x64-ucrt-ruby<ABI>.dll carries the ruby core
# (and the tebako closure, via the SOLIBS substitution in build_passes.rb)
# and rides next to the runtime exe, whose PE imports resolve against it. A
# --disable-shared exe exports zero symbols and ships no DLL, so no dynamic
# extension .so can ever bind (the exe cannot serve PE imports under any
# name). POSIX legs stay --disable-shared: their exe exports the dynamic
# symbol table dlopen'd extensions bind to. --with-static-linked-ext stays
# everywhere: the env image's stdlib exts keep baking into the exe.
if(IS_MSYS)
  set(RUBY_SHARED_OPTION "--enable-shared")
else(IS_MSYS)
  set(RUBY_SHARED_OPTION "--disable-shared")
endif(IS_MSYS)

message(STATUS "Ruby build ${C_FLAGS_DEST}='${RUBY_C_FLAGS}'")
message(STATUS "Ruby build LDFLAGS='${RUBY_L_FLAGS}'")
message(STATUS "openssl Ruby option='${OPENSSL_RUBY_OPTION}'")
message(STATUS "libyaml Ruby option='${LIBYAML_RUBY_OPTION}'")
if(IS_MSYS)
  message(STATUS "libyaml (deps stage): v${LIBYAML_VER} static, installed to ${DEPS} (tebako-runtime-ruby#392)")
endif(IS_MSYS)
message(STATUS "shared Ruby option='${RUBY_SHARED_OPTION}'")

# The canonical configure triplet (-DRUBY_CONFIGURE_TRIPLET from
# builder.rb; Platform::CONFIGURE_TRIPLETS owns the map): ruby's configure
# runs --build=<triplet> --host=<triplet> (identical, so cross_compiling
# stays no) and the shipped rbconfig's CONFIG["build"]/build_os/archdir
# record the pin — never the build host's config.guess kernel release
# (aarch64-apple-darwin23.1.0 on a macOS 14 host floats to darwin24.x on
# the macos-15 fleet; the in-image archdir spelled arm64-darwin23 vs
# arm64-darwin24 with it). Bare invocations (no -D) keep autoconf's guess.
set(RUBY_TRIPLE_OPTIONS "")
if(DEFINED RUBY_CONFIGURE_TRIPLET)
  set(RUBY_TRIPLE_OPTIONS "--build=${RUBY_CONFIGURE_TRIPLET} --host=${RUBY_CONFIGURE_TRIPLET}")
endif()

# The reproducibility pins flowed from the builder (-DRUBY_CPU_PIN /
# -DRUBY_DLD_PIN; Platform::CONFIGURE_CPU_PINS / CONFIGURE_DLD_PINS own
# the values and the platform scoping — darwin only today):
#   RUBY_CPU_PIN — the -mcpu floor against Apple clang's host-cpu
#     default on aarch64-darwin: codegen otherwise drifts with whatever
#     silicon the hosted fleet hands the leg (and can emit instructions
#     the macOS 14 / M1 contract floor lacks — tebako-runtime-ruby#390).
#   RUBY_DLD_PIN — -Wl,-S on darwin: the new ld derives a bundle's
#     LC_UUID from a hash of the link content, which includes the N_OSO
#     debug stabs' per-build object mtimes — the E5 twin-run bundle
#     drift. Stripping the stabs AT LINK makes the UUID a hash of the
#     shipped bytes, the same determinism the exe's ld_classic link
#     already has. Carried as an explicit DLDFLAGS override: configure
#     defaults DLDFLAGS to LDFLAGS when unset, so the override restates
#     RUBY_L_FLAGS and appends the pin. Empty pins splice NOTHING —
#     every other platform keeps the toolchain/configure defaults.
if(DEFINED RUBY_CPU_PIN AND NOT RUBY_CPU_PIN STREQUAL "")
  string(CONCAT RUBY_C_FLAGS ${RUBY_C_FLAGS} " ${RUBY_CPU_PIN}")
endif()
set(RUBY_DLD_OPTION "")
if(DEFINED RUBY_DLD_PIN AND NOT RUBY_DLD_PIN STREQUAL "")
  set(RUBY_DLD_OPTION "DLDFLAGS=\"${RUBY_L_FLAGS} ${RUBY_DLD_PIN}\"")
endif()

# The build-pass tooling (build/tools/build_pass.rb over build/lib) runs the
# consumer-side steps the pre-patched source tree expects:
#   prepare       -- substitute @TEBAKO_MLIBS@ in template/Makefile.in and
#                    build the stub libtebako-fs.a for the toolchain link;
#                    on msys also guard the dir.c glob_opendir capacity hint
#                    against the libtfs dir handles and read libtfs' struct
#                    stat fills through their wire layout (the hot-patches)
#   postconfigure -- substitute S["MAINLIBS"] in the generated config.status
#   toolchain     -- make + make install, stash the pristine environment
#   overlay       -- (msys only) lay the pass-2 source tree onto the built
#                    pass-1 tree, then re-run prepare for the substituted
#                    files the overlay restored
set(RUBY_PASS2_COMMANDS "")
if(IS_MSYS)
  set(RUBY_PASS2_COMMANDS
    COMMAND ${RUBY_INTERP} ${CMAKE_SOURCE_DIR}/tools/build_pass.rb overlay ${RUBY_TARBALL_P2} ${RUBY_HASH_P2} ${RUBY_SOURCE_DIR} ${CMAKE_CURRENT_BINARY_DIR}
    COMMAND ${RUBY_INTERP} ${CMAKE_SOURCE_DIR}/tools/build_pass.rb prepare ${OSTYPE_TXT} ${RUBY_SOURCE_DIR} ${DEPS_LIB_DIR} ${RUBY_VER} ${FS_MOUNT_POINT} "${CMAKE_C_COMPILER}"
  )
endif()
ExternalProject_Add(${RUBY_PRJ}
  PREFIX ${DEPS}
  URL ${RUBY_TARBALL}
  URL_HASH SHA256=${RUBY_HASH}
  DOWNLOAD_NO_PROGRESS true
  SOURCE_DIR ${RUBY_SOURCE_DIR}
  BUILD_IN_SOURCE true
  CONFIGURE_COMMAND ""
  BUILD_COMMAND ${RUBY_INTERP} ${CMAKE_SOURCE_DIR}/tools/build_pass.rb prepare ${OSTYPE_TXT} ${RUBY_SOURCE_DIR} ${DEPS_LIB_DIR} ${RUBY_VER} ${FS_MOUNT_POINT} "${CMAKE_C_COMPILER}"
  # Make it for MacOS otherwise LDFLAGS are invalid
  # COMMAND ${CMAKE_COMMAND} -E make_directory ${DEPS_LIB_DIR}
  COMMAND ${GNU_BASH} -c "${RUBY_SOURCE_DIR}/configure  ${OPENSSL_RUBY_OPTION} ${LIBYAML_RUBY_OPTION} \
                                                        --without-gmp                         \
                                                        --disable-dtrace                      \
                                                        --disable-debug-env                   \
                                                        ${RUBY_SHARED_OPTION}                 \
                                                        --disable-install-doc                 \
                                                        --with-static-linked-ext              \
                                                        --with-out-ext=${RUBY_WITHOUT_EXT}    \
                                                        ${RUBY_TRIPLE_OPTIONS}                \
                                                        --prefix=${DATA_SRC_DIR}              \
                                                        ${C_FLAGS_DEST}=\"${RUBY_C_FLAGS}\"   \
                                                        LDFLAGS=\"${RUBY_L_FLAGS}\"              \
                                                        ${RUBY_DLD_OPTION}                       \
                                                        LIBS=\"${RUBY_LIBS}\"                    \
                                                        ${RUBY_ACCV_OVERRIDES}"
  COMMAND ${RUBY_INTERP} ${CMAKE_SOURCE_DIR}/tools/build_pass.rb postconfigure ${OSTYPE_TXT} ${RUBY_SOURCE_DIR} ${DEPS_LIB_DIR} ${RUBY_VER}
  COMMAND ${RUBY_INTERP} ${CMAKE_SOURCE_DIR}/tools/build_pass.rb toolchain ${RUBY_SOURCE_DIR} ${DATA_SRC_DIR} ${RUBY_STASH_DIR} ${DEPS_LIB_DIR}
  ${RUBY_PASS2_COMMANDS}
  INSTALL_COMMAND  ""
)

add_dependencies(${RUBY_PRJ} ${DWARFS_WR_PRJ})
if(IS_MSYS)
  # psych's extconf probes yaml.h/-lyaml when the exts build and the
  # exe/DLL links resolve -l:libyaml.a — the deps-stage archive must be
  # installed before any ruby build step runs (tebako-runtime-ruby#392).
  add_dependencies(${RUBY_PRJ} ${LIBYAML_PRJ})
endif(IS_MSYS)

add_custom_target(setup
  ${CMAKE_COMMAND} -E echo "Tebako runtime setup has completed"
  DEPENDS ${DWARFS_WR_PRJ} ${RUBY_PRJ}
)
if(IS_GNU)
  add_dependencies(setup ${PATCHELF_PRJ})
endif(IS_GNU)

set(CMAKE_CXX_STANDARD      20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS   OFF)

# ...................................................................
# Packaged filesystem

add_custom_target(packaged_filesystem
  COMMAND ${RUBY_INTERP} ${CMAKE_SOURCE_DIR}/tools/build_pass.rb deploy ${RUBY_VER} ${RUBY_STASH_DIR} ${DATA_SRC_DIR} ${DATA_PRE_DIR} ${DATA_BIN_FILE} ${GEN_DIR}/local ${DEPS_BIN_DIR} $<BOOL:${TEBAKO_EMBED_IMAGE}> "${FS_MOUNT_POINT}" $<BOOL:${MOUNT_ROOT_OVERRIDE}> ${DEPS} ${CMAKE_CURRENT_BINARY_DIR} ${CMAKE_CURRENT_SOURCE_DIR}
  DEPENDS setup
)
# The deploy pass writes ${DATA_BIN_FILE} (mkdwarfs) only for the embedded
# (v1) shape; image-era builds skip it and the incbin TU carries zero-size
# symbols, so there is no embedded-image dependency to track.
if(TEBAKO_EMBED_IMAGE)
  set_property(TARGET packaged_filesystem APPEND PROPERTY BYPRODUCTS ${DATA_BIN_FILE})
endif(TEBAKO_EMBED_IMAGE)

set(CMAKE_CXX_FLAGS "${RUBY_C_FLAGS} -I${GEN_DIR}")

# The entry driver sources: the v1 C++ driver (src/tebako-main.cpp) by
# default; with -DTEBAKO_RUST_DRIVER=ON the Rust tebako-driver
# (libtebako_driver.a, linked from TEBKO_RUST_LIBDIR by mlibs.rb) takes
# the role and only the incbin TU is built here. Image-era builds carry
# zero-size image symbols either way (TEBAKO_EMBED_IMAGE restores the
# v1 embedded shape).
set(TEBAKO_FS_SOURCES
  ${GEN_DIR}/tebako-fs.cpp
  ${CMAKE_CURRENT_SOURCE_DIR}/include/tebako/tebako-fs.h
  ${GEN_DIR}/tebako-version.h
)
if(NOT TEBAKO_RUST_DRIVER)
  list(APPEND TEBAKO_FS_SOURCES
    ${CMAKE_CURRENT_SOURCE_DIR}/src/tebako-main.cpp
    ${CMAKE_CURRENT_SOURCE_DIR}/include/tebako/tebako-main.h
  )
endif()

add_library(tebako-fs STATIC ${TEBAKO_FS_SOURCES})

# The incbin translation unit embeds ${DATA_BIN_FILE} via the assembler's
# .incbin directive -- a dependency the build system cannot see. Without
# OBJECT_DEPENDS an incremental rebuild (same build tree, regenerated
# fs.bin) would relink the runtime against the STALE embedded image.
# Image-era builds carry no embedded image: the generated TU holds the
# zero-size symbols and fs.bin is never written.
if(TEBAKO_EMBED_IMAGE)
  set_source_files_properties(${GEN_DIR}/tebako-fs.cpp PROPERTIES OBJECT_DEPENDS ${DATA_BIN_FILE})
endif(TEBAKO_EMBED_IMAGE)

if(${RUBY_VER} VERSION_LESS "3.3.0" AND ("${OSTYPE_TXT}" MATCHES "^msys*" OR "${OSTYPE_TXT}" MATCHES "^cygwin*"))
  target_compile_definitions(tebako-fs PUBLIC RB_W32_PRE_33)
endif(${RUBY_VER} VERSION_LESS "3.3.0" AND ("${OSTYPE_TXT}" MATCHES "^msys*" OR "${OSTYPE_TXT}" MATCHES "^cygwin*"))

add_dependencies(tebako-fs packaged_filesystem)

add_custom_target(tebako COMMAND ${CMAKE_COMMAND} -E true)
add_dependencies(tebako setup tebako-fs)
