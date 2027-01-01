# The fcitx5 addon. Builds the Rust side with cargo and links it in.
#
#   cmake -S crates/fcitx5/addon -B target/fcitx5 && cmake --build target/fcitx5
cmake_minimum_required(VERSION 3.21)

file(STRINGS ../../../Cargo.toml version_line REGEX "^version = " LIMIT_COUNT 1)
string(REGEX MATCH "[0-9.]+" version "${version_line}")
project(ddskk-bridge-fcitx5 VERSION ${version} LANGUAGES C CXX)

set(FCITX_MINIMUM 5.1.2) # commitStringWithCursor
find_package(Fcitx5Core ${FCITX_MINIMUM} REQUIRED)
find_package(Fcitx5Utils REQUIRED)
find_package(Fcitx5Module REQUIRED COMPONENTS Clipboard)
find_program(CARGO cargo REQUIRED)
# fcitx5 only looks for addons under its own prefix. Set another one when
# configuring, not with `cmake --install --prefix`: the addon has the
# launcher's path built in.
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
    set(CMAKE_INSTALL_PREFIX "${FCITX_SYS_INSTALL_PREFIX}" CACHE PATH "" FORCE)
endif()
include(GNUInstallDirs)
include("${FCITX_INSTALL_CMAKECONFIG_DIR}/Fcitx5Utils/Fcitx5CompilerSettings.cmake")

option(BUILD_TESTING "Build the end-to-end test" ON)

get_filename_component(root ../../.. ABSOLUTE)
# The launcher looks for lisp/ next to itself, and the Lisp for ddskk/ and
# dict/ next to lisp/.
set(DDSKK_BRIDGE_DIR "${CMAKE_INSTALL_FULL_LIBDIR}/ddskk-bridge")

set(cargo_target "${CMAKE_BINARY_DIR}/cargo")
set(rust_library "${cargo_target}/release/libddskk_bridge_fcitx5.a")
set(rust_launcher "${cargo_target}/release/ddskk-bridge-server")
# cargo knows best what is out of date: always ask it.
add_custom_target(rust
    COMMAND ${CARGO} build --release --locked --target-dir ${cargo_target}
            -p ddskk-bridge-fcitx5 -p ddskk-bridge-launcher
    WORKING_DIRECTORY ${root}
    BYPRODUCTS ${rust_library} ${rust_launcher}
    USES_TERMINAL)

add_library(ddskkbridge MODULE engine.cpp panel.cpp)
add_dependencies(ddskkbridge rust)
set_target_properties(ddskkbridge PROPERTIES PREFIX "lib")
target_compile_definitions(ddskkbridge PRIVATE
    DDSKK_BRIDGE_LAUNCHER="${DDSKK_BRIDGE_DIR}/ddskk-bridge-server")
target_link_libraries(ddskkbridge PRIVATE Fcitx5::Core
    Fcitx5::Module::Clipboard ${rust_library} dl m pthread)
# Only the factory: nothing of Rust's in fcitx5's name space.
target_link_options(ddskkbridge PRIVATE "LINKER:--exclude-libs,ALL")
set_property(TARGET ddskkbridge APPEND PROPERTY LINK_DEPENDS ${rust_library})

configure_file(ddskkbridge-addon.conf.in addon/ddskkbridge.conf @ONLY)
configure_file(ddskkbridge.conf inputmethod/ddskkbridge.conf COPYONLY)

install(TARGETS ddskkbridge DESTINATION "${CMAKE_INSTALL_LIBDIR}/fcitx5")
install(FILES "${CMAKE_BINARY_DIR}/addon/ddskkbridge.conf"
        DESTINATION "${CMAKE_INSTALL_DATADIR}/fcitx5/addon")
install(FILES ddskkbridge.conf
        DESTINATION "${CMAKE_INSTALL_DATADIR}/fcitx5/inputmethod")
install(PROGRAMS ${rust_launcher} DESTINATION "${CMAKE_INSTALL_LIBDIR}/ddskk-bridge")
install(DIRECTORY "${root}/lisp" DESTINATION "${CMAKE_INSTALL_LIBDIR}/ddskk-bridge"
        FILES_MATCHING PATTERN "*.el")
install(FILES "${root}/dict/SKK-JISYO.bridge"
        DESTINATION "${CMAKE_INSTALL_LIBDIR}/ddskk-bridge/dict")
install(FILES "${root}/examples/user-init.el"
        DESTINATION "${CMAKE_INSTALL_LIBDIR}/ddskk-bridge/doc" RENAME user-init-example.el)
install(FILES "${root}/assets/icon-128.png"
        DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/128x128/apps"
        RENAME ddskk-bridge.png)

if(BUILD_TESTING)
    find_package(Fcitx5Module REQUIRED COMPONENTS TestFrontend)
    add_executable(ddskk-fcitx5-type test/type.cpp)
    target_link_libraries(ddskk-fcitx5-type PRIVATE
        Fcitx5::Core Fcitx5::Module::Clipboard Fcitx5::Module::TestFrontend)
    target_compile_definitions(ddskk-fcitx5-type PRIVATE
        BINARY_DIR="${CMAKE_BINARY_DIR}"
        FCITX_ADDON_DIR="${FCITX_INSTALL_CMAKECONFIG_DIR}/../fcitx5"
        FCITX_DATA_DIR="${FCITX_SYS_INSTALL_PREFIX}/share/fcitx5")
endif()
