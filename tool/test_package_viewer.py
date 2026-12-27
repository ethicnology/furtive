import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

from tool import package_viewer


class PackageViewerTest(unittest.TestCase):
    def setUp(self):
        scratch = self.enterContext(tempfile.TemporaryDirectory())
        self.output = Path(scratch)
        (self.output / "main.dart.js").write_text("// compiled viewer")
        self.web = Path(__file__).resolve().parent.parent / "apps/viewer/web"

    def package(self, tile_url):
        args = ["package_viewer.py", str(self.output), "--tile-url", tile_url]
        # Exercise real packaging without downloading Leaflet in the unit test.
        with (
            patch.object(sys, "argv", args),
            patch.object(package_viewer, "download_verified"),
            redirect_stdout(StringIO()),
        ):
            self.assertEqual(package_viewer.main(), 0)
        return (self.output / "index.html").read_text()

    def assert_csp(self, index, *, connect_sources):
        policy = index.split('http-equiv="Content-Security-Policy" content="', 1)[1]
        directives = dict(
            (name, values)
            for directive in policy.split('"', 1)[0].split(";")
            for name, *values in [directive.split()]
        )
        self.assertEqual(directives["connect-src"], connect_sources)
        self.assertEqual(directives["img-src"], ["'self'", "data:"])
        self.assertEqual(directives["font-src"], ["'self'"])

    def test_same_origin_and_redistribution_assets(self):
        index = self.package("/tiles/{z}/{x}/{y}.mvt")
        self.assert_csp(index, connect_sources=["'self'", "wss:"])
        self.assertIn('name="referrer" content="no-referrer"', index)
        for source, names in (
            (
                self.web / "vendor",
                ("protomaps-leaflet.js", "protomaps-leaflet.LICENSE", "THIRD_PARTY_NOTICES"),
            ),
            (
                self.web.parent.parent / "app/assets/fonts",
                ("SpaceGrotesk-Variable.ttf", "SpaceGrotesk-OFL.txt"),
            ),
        ):
            for name in names:
                self.assertEqual(
                    (self.output / "vendor" / name).read_bytes(),
                    (source / name).read_bytes(),
                )

    def test_deployed_origin_only_in_connect_src(self):
        origin = "https://maps.bullbitcoin.com"
        index = self.package(f"{origin}/planet/{{z}}/{{x}}/{{y}}.mvt")
        self.assert_csp(index, connect_sources=["'self'", "wss:", origin])
        self.assertEqual(index.count(origin), 1)

    def test_rejects_png_with_migration_hint(self):
        with redirect_stderr(StringIO()) as stderr, self.assertRaises(SystemExit) as error:
            self.package("/tiles/{z}/{x}/{y}.png")
        self.assertEqual(error.exception.code, 2)
        self.assertIn(".mvt", stderr.getvalue())

    def test_refuses_modified_protomaps_bundle(self):
        with (
            patch.object(package_viewer, "PROTOMAPS_DIGEST", "0" * 64),
            self.assertRaisesRegex(RuntimeError, "Protomaps bundle SHA-256 mismatch"),
        ):
            self.package("/tiles/{z}/{x}/{y}.mvt")
        self.assertFalse((self.output / "index.html").exists())
