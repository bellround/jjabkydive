import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from mathbong_config import settings


def config(value):
    return json.dumps({'provider': {'mathbong': {'options': {'apiKey': value}}}})


class SettingsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        for mock in (patch.dict(os.environ, {}, clear=True), patch.object(Path, 'home', return_value=home)):
            mock.start()
            self.addCleanup(mock.stop)
        directory = home / '.config' / 'opencode'
        directory.mkdir(parents=True)
        self.jsonc = directory / 'opencode.jsonc'
        self.json = directory / 'opencode.json'

    def test_override_without_file_access(self):
        os.environ.update(MATHBONG_API_KEY=' fixture ', MATHBONG_MODEL=' custom ')
        with patch.object(Path, 'read_text', side_effect=AssertionError):
            self.assertEqual(settings(), ('fixture', 'custom'))

    def test_jsonc_priority_and_string_preservation(self):
        self.json.write_text(config('lower'))
        self.jsonc.write_text(r'''{
            // comment
            "list": [1, /* trailing */ ],
            "provider": {"mathbong": {"options": {
                "apiKey": "https://fixture/\"/*literal*/,]\\", // end
            },},},
        }''')
        self.assertEqual(settings(), ('https://fixture/"/*literal*/,]\\', 'codex-gpt-6.3-astra'))

    def test_json_fallback_and_env_reference(self):
        self.json.write_text(config('{env:FIXTURE_1}'))
        os.environ.update(FIXTURE_1=' indirect ', MATHBONG_MODEL='  ')
        self.assertEqual(settings(), ('indirect', 'codex-gpt-6.3-astra'))
        self.jsonc.write_text('{}')
        self.assertEqual(settings()[0], 'indirect')

    def test_missing_or_unreadable(self):
        with self.assertRaises(RuntimeError):
            settings()
        self.jsonc.mkdir()
        with self.assertRaises(RuntimeError):
            settings()

    def test_invalid_config_fails_closed(self):
        self.json.write_text(config('lower'))
        cases = [config(v) for v in (None, 42, [], '', '{env:ABSENT}', '{file:fixture}',
                                      '{env:fixture', 'fixture\nx')]
        cases.extend(['/* fixture', '{"fixture": [,]}', '{"fixture":1/**/2}',
                      '{"fixture":1,"fixture":2}', '{"fixture":NaN}', '"fixture"'])
        for i, text in enumerate(cases):
            with self.subTest(index=i):
                self.jsonc.write_text(text)
                with self.assertRaises(RuntimeError) as error:
                    settings()
                self.assertRegex(str(error.exception), '[가-힣]')
                self.assertNotIn('fixture', str(error.exception))


if __name__ == '__main__':
    unittest.main()
