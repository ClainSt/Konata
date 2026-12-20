"""在无网络环境下验证映射发布依赖和四源合并。"""

import io
import json
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import import_bangumi_tmdb_map as mapping


class MappingPublicationTest(unittest.TestCase):
    def test_transient_download_failure(self):
        with patch('urllib.request.urlopen', side_effect=[ConnectionResetError(), io.BytesIO(b'abc')]), \
                patch('time.sleep') as sleep:
            self.assertEqual(mapping.download('https://example.invalid/data'), b'abc')
            sleep.assert_called_once_with(1)

    def test_licenses(self):
        workflow = (mapping.ROOT / '.github/workflows/sync-mapping.yml').read_text(encoding='utf-8')
        sources = re.findall(r'^\s+cp (\S+) "\$OUT_DIR/LICENSE-.*?"$', workflow, re.M)
        self.assertEqual(len(sources), 2)
        for source in sources:
            self.assertTrue((mapping.ROOT / source).is_file(), source)

    def test_wikidata_baseline(self):
        with tempfile.TemporaryDirectory(dir=mapping.ROOT / 'tool') as directory:
            out = Path(directory)
            subjects = out / 'subjects.json'
            subjects.write_bytes(b'{"subjects":[{"bangumiId":9999999,"targets":[{"type":"tv","id":7}]}]}')
            subprocess.run([
                sys.executable, '-B', mapping.__file__, '--build-binary', '--open-ani', subjects,
                '--out-bin', out / 'v1.bin', '--out-manifest', out / 'v1.json',
                '--out-bin-v2', out / 'v2.bin', '--out-manifest-v2', out / 'v2.json',
            ], check=True, stdout=subprocess.DEVNULL)
            for version, fmt in [(1, '<IIhH'), (2, '<IIhHI')]:
                data = (out / f'v{version}.bin').read_bytes()
                records = list(struct.iter_unpack(fmt, data[24:]))
                manifest = json.loads((out / f'v{version}.json').read_bytes())
                self.assertEqual(manifest['uniqueBangumiCount'], 3285 + 1)
                self.assertEqual(len(records), 3312 + 1)
                self.assertIn((1261, 246495, -1, mapping.FLAG_WIKIDATA), [r[:4] for r in records])
                self.assertEqual(records[-1][:4], (9999999, 7, -1, mapping.FLAG_OPEN_ANI))


if __name__ == '__main__':
    unittest.main()
