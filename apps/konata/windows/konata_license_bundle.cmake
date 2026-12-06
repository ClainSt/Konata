# 配置与安装复用同一份许可校验，防止配置后文件被改变。
get_filename_component(KONATA_LICENSE_REPO "${CMAKE_CURRENT_LIST_DIR}/../../.." ABSOLUTE)
# 按索引验证原生许可的完整集合与内容，任何缺失、篡改或额外文件均阻断配置。
set(KONATA_WINDOWS_NATIVE_NOTICE_ROOT "${KONATA_LICENSE_REPO}/native/licenses/windows")
set(KONATA_WINDOWS_NATIVE_NOTICE_INDEX "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}/SHA256SUMS")
if(NOT EXISTS "${KONATA_WINDOWS_NATIVE_NOTICE_INDEX}" OR
   NOT EXISTS "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}/PROVENANCE.json")
  message(FATAL_ERROR "缺少 Windows 原生许可索引")
endif()
file(STRINGS "${KONATA_WINDOWS_NATIVE_NOTICE_INDEX}" KONATA_WINDOWS_NATIVE_NOTICE_LINES)
set(KONATA_WINDOWS_NATIVE_NOTICE_FILES "")
foreach(line IN LISTS KONATA_WINDOWS_NATIVE_NOTICE_LINES)
  if(NOT line MATCHES "^([0-9a-f]+)  (.+)$")
    message(FATAL_ERROR "Windows 原生许可索引格式错误")
  endif()
  set(expected_sha "${CMAKE_MATCH_1}")
  set(relative_path "${CMAKE_MATCH_2}")
  string(LENGTH "${expected_sha}" hash_length)
  if(NOT hash_length EQUAL 64 OR NOT relative_path MATCHES "^[A-Za-z0-9_./-]+$" OR
     IS_ABSOLUTE "${relative_path}" OR relative_path MATCHES "(^|/)[.][.]?(/|$)|//|^/|/$")
    message(FATAL_ERROR "Windows 原生许可索引路径或哈希无效")
  endif()
  list(FIND KONATA_WINDOWS_NATIVE_NOTICE_FILES "${relative_path}" existing_index)
  if(NOT existing_index EQUAL -1)
    message(FATAL_ERROR "Windows 原生许可索引存在重复路径")
  endif()
  set(notice_file "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}/${relative_path}")
  if(NOT EXISTS "${notice_file}" OR IS_DIRECTORY "${notice_file}" OR IS_SYMLINK "${notice_file}")
    message(FATAL_ERROR "缺少或无效的 Windows 原生许可：${relative_path}")
  endif()
  get_filename_component(real_root "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}" REALPATH)
  get_filename_component(real_notice "${notice_file}" REALPATH)
  file(RELATIVE_PATH real_relative "${real_root}" "${real_notice}")
  if(NOT real_relative STREQUAL relative_path)
    message(FATAL_ERROR "Windows 原生许可路径越界：${relative_path}")
  endif()
  file(SHA256 "${notice_file}" actual_sha)
  if(NOT actual_sha STREQUAL expected_sha)
    message(FATAL_ERROR "Windows 原生许可校验失败：${relative_path}")
  endif()
  list(APPEND KONATA_WINDOWS_NATIVE_NOTICE_FILES "${relative_path}")
endforeach()
if(NOT KONATA_WINDOWS_NATIVE_NOTICE_FILES)
  message(FATAL_ERROR "Windows 原生许可索引为空")
endif()
list(APPEND KONATA_WINDOWS_NATIVE_NOTICE_FILES SHA256SUMS PROVENANCE.json)
file(GLOB_RECURSE actual_notices LIST_DIRECTORIES false RELATIVE "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}" "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}/*")
list(SORT KONATA_WINDOWS_NATIVE_NOTICE_FILES)
list(SORT actual_notices)
if(NOT "${actual_notices}" STREQUAL "${KONATA_WINDOWS_NATIVE_NOTICE_FILES}")
  message(FATAL_ERROR "Windows 原生许可文件与索引不符")
endif()
if(CMAKE_SCRIPT_MODE_FILE AND KONATA_NATIVE_NOTICE_VERIFY_ONLY)
  return()
endif()

if(NOT DEFINED INSTALL_BUNDLE_LIB_DIR OR INSTALL_BUNDLE_LIB_DIR STREQUAL "")
  message(FATAL_ERROR "未定义便携包安装目录 INSTALL_BUNDLE_LIB_DIR")
endif()
install(CODE "set(KONATA_NATIVE_NOTICE_VERIFY_ONLY TRUE)\ninclude(\"${CMAKE_CURRENT_LIST_FILE}\")\nunset(KONATA_NATIVE_NOTICE_VERIFY_ONLY)" COMPONENT Runtime)
install(FILES
  "${KONATA_LICENSE_REPO}/LICENSE"
  "${KONATA_LICENSE_REPO}/THIRD_PARTY_NOTICES"
  "${KONATA_LICENSE_REPO}/native/licenses/LGPL-2.1.txt"
  "${KONATA_LICENSE_REPO}/native/licenses/LGPL-3.0.txt"
  "${KONATA_LICENSE_REPO}/native/konata-native/windows-manifest.json"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}/licenses" COMPONENT Runtime)
install(FILES
  "${KONATA_LICENSE_REPO}/apps/konata/assets/licenses/filebot-data.txt"
  "${KONATA_LICENSE_REPO}/apps/konata/assets/licenses/open-ani-bangumi-tmdb-cc-by-4.0.txt"
  "${KONATA_LICENSE_REPO}/apps/konata/assets/licenses/wikidata-cc0.txt"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}/licenses/datasets" COMPONENT Runtime)

# 与运行库一致的安装目录；安装时先重新执行当前许可索引校验。
install(DIRECTORY "${KONATA_WINDOWS_NATIVE_NOTICE_ROOT}/"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}/licenses/native/windows" COMPONENT Runtime)
