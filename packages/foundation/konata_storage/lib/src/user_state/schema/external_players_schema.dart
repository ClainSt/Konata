/// 仅桌面端按需建立的设备配置，不参与跨库同步和重放。
abstract final class ExternalPlayersSchema {
  static const table = 'external_players';
  static const createSql =
      'CREATE TABLE IF NOT EXISTS $table ('
      'id TEXT NOT NULL PRIMARY KEY, '
      'name TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'executable_path TEXT NOT NULL, '
      "arguments_template TEXT NOT NULL DEFAULT '{url}', "
      'is_default INTEGER NOT NULL DEFAULT 0'
      ')';
}
