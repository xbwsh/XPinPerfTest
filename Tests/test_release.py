import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

path = Path(__file__).resolve().parents[1] / "scripts" / "publish-gitee.py"
spec = importlib.util.spec_from_file_location("publisher", path)
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class PublisherTests(unittest.TestCase):
    def test_missing_attachment_cannot_change_remote(self):
        with (tempfile.TemporaryDirectory() as work,
              patch.object(sys, "argv", ["publish-gitee.py", "0.2.19", "--attach"]),
              patch.object(publisher, "token") as token, patch.object(publisher, "api") as api):
            before = os.getcwd()
            try:
                os.chdir(work)
                Path("dist").mkdir()
                Path("dist/XPinPerfTest-0.2.19-arm64.zip").write_bytes(b"placeholder")
                with self.assertRaises(SystemExit):
                    publisher.main()
                token.assert_not_called()
                api.assert_not_called()
            finally:
                os.chdir(before)

    def test_pushed_tag_without_a_release(self):
        for lookup in [(200, None), (404, "Not found")]:
            with (self.subTest(lookup=lookup),
                  patch.object(sys, "argv", ["publish-gitee.py", "0.2.19", "notes"]),
                  patch.object(publisher, "token", return_value="fixture"),
                  patch.object(publisher, "api", side_effect=[lookup, (201, {"id": 9})]) as api):
                publisher.main()
                self.assertEqual([c.args[0] for c in api.call_args_list], ["GET", "POST"])
                self.assertEqual(api.call_args.args[2]["tag_name"], "v0.2.19")
                self.assertEqual(api.call_args.args[2]["body"], "notes")

    def test_failed_lookup_does_not_create_release(self):
        for lookup in [(503, {}), (403, None), (200, {}), (200, []), (200, "null")]:
            with (self.subTest(lookup=lookup),
                  patch.object(sys, "argv", ["publish-gitee.py", "0.2.19"]),
                  patch.object(publisher, "token", return_value="fixture"),
                  patch.object(publisher, "api", return_value=lookup) as api):
                with self.assertRaises(SystemExit):
                    publisher.main()
                self.assertEqual([c.args[0] for c in api.call_args_list], ["GET"])

    def test_existing_unverifiable_attachment_is_not_deleted(self):
        with (patch.object(sys, "argv", ["publish-gitee.py", "0.2.19", "--attach"]),
              patch.object(publisher, "release_files", return_value=[Path("name.zip")]),
              patch.object(publisher, "token", return_value="fixture"),
              patch.object(publisher, "api", side_effect=[(200, {"id": 1}), (200, [{"name": "name.zip"}])]) as api,
              patch.object(publisher, "upload") as upload):
            with self.assertRaises(SystemExit):
                publisher.main()
            self.assertEqual([c.args[0] for c in api.call_args_list], ["GET", "GET"])
            upload.assert_not_called()

    def test_retry_publishes_only_missing_files_and_checks_final_list(self):
        with tempfile.TemporaryDirectory() as work:
            files = [Path(work) / name for name in ("update.sha256", "update.sig", "update.dmg", "update.zip")]
            files[0].write_bytes(b"already uploaded")
            initial = {files[0].name: {"browser_download_url": "https://example.invalid/digest"}}
            final = {file.name: {} for file in files}
            with (patch.object(sys, "argv", ["publish-gitee.py", "0.2.19", "--attach"]),
                  patch.object(publisher, "release_files", return_value=files),
                  patch.object(publisher, "token", return_value="fixture"),
                  patch.object(publisher, "api", return_value=(200, {"id": 1})),
                  patch.object(publisher, "attachments", side_effect=[initial, final]) as listing,
                  patch.object(publisher.urllib.request, "urlopen", return_value=io.BytesIO(b"already uploaded")),
                  patch.object(publisher, "upload", return_value={}) as upload):
                publisher.main()
                self.assertEqual([c.args[1] for c in upload.call_args_list], files[1:])
                self.assertEqual(listing.call_count, 2)
