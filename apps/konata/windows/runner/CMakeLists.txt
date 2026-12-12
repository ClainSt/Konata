cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "d3d11_texture_bridge.cpp"
  "windows_file_picker_bridge.cpp"
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})
# 启用 UTF-8 源码/执行字符集，避免简体中文 Windows (CP936) 编译中文注释触发 C4819
target_compile_options(${BINARY_NAME} PRIVATE /utf-8)

# The runner handles native failures with C++ exceptions/futures. Flutter's
# no-STL-exceptions default aliases std::exception to stdext::exception, which
# cannot catch exceptions thrown by the MSVC runtime (e.g. map::at). Keep this
# correction local to the runner; plugin build settings remain unchanged.
get_target_property(runner_definitions ${BINARY_NAME} COMPILE_DEFINITIONS)
list(REMOVE_ITEM runner_definitions "_HAS_EXCEPTIONS=0")
set_property(TARGET ${BINARY_NAME} PROPERTY COMPILE_DEFINITIONS "${runner_definitions}")

# Normal Release entry with separate path_provider/preferences storage for QA.
if("$ENV{KONATA_RELEASE_VALIDATION}" STREQUAL "1")
  target_compile_definitions(${BINARY_NAME} PRIVATE "KONATA_RELEASE_VALIDATION")
endif()

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app flutter_wrapper_plugin)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib" "d3d11.lib" "dxgi.lib" "ole32.lib" "shell32.lib")
# 复用插件已校验并复制到独立构建目录的头文件，不重复解析或写入原生输入。
target_include_directories(${BINARY_NAME} PRIVATE
  "${CMAKE_SOURCE_DIR}"
  "${CMAKE_BINARY_DIR}/libmpv/include"
)

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# 独立的原生回归测试只在显式构建时编译，不打包进应用。
add_executable(konata_texture_test EXCLUDE_FROM_ALL
  "../tests/d3d11_texture_bridge_test.cpp"
)
set_target_properties(konata_texture_test PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/tests")
target_compile_features(konata_texture_test PRIVATE cxx_std_17)
target_compile_options(konata_texture_test PRIVATE /utf-8 /EHsc /W4 /WX /wd4100)
target_compile_definitions(konata_texture_test PRIVATE NOMINMAX)
target_include_directories(konata_texture_test PRIVATE "${CMAKE_BINARY_DIR}/libmpv/include")
target_link_libraries(konata_texture_test PRIVATE flutter flutter_wrapper_app
  flutter_wrapper_plugin d3d11.lib dxgi.lib ole32.lib)
add_custom_command(TARGET konata_texture_test POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${FLUTTER_LIBRARY}"
    "$<TARGET_FILE_DIR:konata_texture_test>")
