import json
import re
import unittest
from pathlib import Path

try:
    from test_localization import PLACEHOLDER, argument_types, read_table
except ImportError:
    from tests.test_localization import PLACEHOLDER, argument_types, read_table

ROOT = Path(__file__).resolve().parents[1]
PROFILE_LANGUAGES = ("zh-Hans",)


class ProfilesLocalizationTests(unittest.TestCase):
    def test_profile_tables_match_english_and_placeholders(self):
        english = read_table(ROOT / "en.lproj/WQProfiles.strings")
        self.assertGreaterEqual(len(english), 60)
        for language in PROFILE_LANGUAGES:
            table = read_table(ROOT / f"{language}.lproj/WQProfiles.strings")
            self.assertEqual(set(english), set(table), language)
            for key, value in table.items():
                self.assertEqual(
                    PLACEHOLDER.findall(key),
                    argument_types(value, f"{language}: {key}"),
                    f"{language}: {key}",
                )
                self.assertTrue(value.strip() or not key.strip(), f"{language}: empty value for {key}")

    def test_all_profile_code_keys_exist_in_standalone_table(self):
        english = set(read_table(ROOT / "en.lproj/WQProfiles.strings"))
        call = re.compile(r'WQProfilesLocalized(?:Format)?\(\s*@"((?:[^"\\]|\\.)*)"')
        missing = []
        for path in sorted(ROOT.glob("*.m")):
            source = path.read_text(encoding="utf-8")
            for match in call.finditer(source):
                key = json.loads('"' + match.group(1) + '"')
                if key not in english:
                    missing.append(f"{path.name}: {key}")
        self.assertFalse(missing, "missing from en.lproj/WQProfiles.strings:\n" + "\n".join(sorted(set(missing))))


if __name__ == "__main__":
    unittest.main()
