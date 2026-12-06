# 统一从源码仓库读取许可与原生清单，安装到便携包的独立目录。
# 与现有运行库采用相同的目标目录，使 Visual Studio 多配置生成器正确展开路径。
if(NOT DEFINED INSTALL_BUNDLE_LIB_DIR OR INSTALL_BUNDLE_LIB_DIR STREQUAL "")
  message(FATAL_ERROR "未定义便携包安装目录 INSTALL_BUNDLE_LIB_DIR")
endif()
get_filename_component(KONATA_LICENSE_REPO "${CMAKE_CURRENT_LIST_DIR}/../../.." ABSOLUTE)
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
