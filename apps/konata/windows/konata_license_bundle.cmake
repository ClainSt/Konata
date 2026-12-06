# 统一从源码仓库读取许可与原生清单，安装到便携包的独立目录。
get_filename_component(KONATA_LICENSE_REPO "${CMAKE_CURRENT_LIST_DIR}/../../.." ABSOLUTE)
install(FILES
  "${KONATA_LICENSE_REPO}/LICENSE"
  "${KONATA_LICENSE_REPO}/THIRD_PARTY_NOTICES"
  "${KONATA_LICENSE_REPO}/native/licenses/LGPL-2.1.txt"
  "${KONATA_LICENSE_REPO}/native/licenses/LGPL-3.0.txt"
  "${KONATA_LICENSE_REPO}/native/konata-native/windows-manifest.json"
  DESTINATION "licenses" COMPONENT Runtime)
install(FILES
  "${KONATA_LICENSE_REPO}/apps/konata/assets/licenses/filebot-data.txt"
  "${KONATA_LICENSE_REPO}/apps/konata/assets/licenses/open-ani-bangumi-tmdb-cc-by-4.0.txt"
  "${KONATA_LICENSE_REPO}/apps/konata/assets/licenses/wikidata-cc0.txt"
  DESTINATION "licenses/datasets" COMPONENT Runtime)
