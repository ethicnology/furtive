#!/usr/bin/env python3
"""Keeps packages/furtive_share pure Dart and the web viewer sensor-free.

The share layer is consumed by both the app and viewer (see
docs/SHARE-TRACKING.md). A path package is a real dependency boundary, but an
accidental `import 'package:furtive/core/repositories/activity_repository.dart'`
compiles, passes every test, and drags drift and geolocator into a read-only
browser viewer whose entire pitch is that it cannot reach a database or a sensor.

Tree-shaking is not a defence. It removes unreachable code, not a real import.

The import/export scan uses a denylist for platform and app APIs. The
package's declared runtime dependencies are checked against a separate
allowlist of approved crypto and wire packages.
"""

import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SHARE_DIR = Path("packages/furtive_share")
DIRECT_RUNTIME_ALLOWLIST = {"nostr", "pointycastle"}

# Each entry is (import fragment, why it is refused here).
FORBIDDEN = [
    ("package:flutter/", "the share layer must build outside Flutter"),
    ("package:flutter_test/", "the share layer must build outside Flutter"),
    ("dart:ui", "the share layer must build outside Flutter"),
    ("dart:io", "unavailable on the web, where the viewer runs"),
    ("dart:isolate", "unavailable on the web; the caller chooses to offload"),
    ("dart:ffi", "unavailable on the web, and a native dependency besides"),
    ("dart:html", "the phone is not a browser"),
    ("dart:js_interop", "the phone is not a browser"),
    ("package:web/", "the phone is not a browser"),
    ("package:drift/", "a viewer must not be able to reach a database"),
    ("package:geolocator/", "a viewer must not be able to reach a sensor"),
    ("package:permission_handler/", "a viewer asks for no permission"),
    ("package:share_plus/", "platform integration belongs to the app"),
    ("package:path_provider/", "no filesystem on the viewer side"),
    ("package:get_it/", "the share layer takes its dependencies as arguments"),
    ("package:furtive/", "the shared package cannot depend on the mobile app"),
    ("package:dart_mappable/", "generated mappers are not part of the wire"),
]

IMPORT = re.compile(r"""^\s*(?:import|export)\s+['"]([^'"]+)['"]""", re.M)


def check_runtime_dependencies() -> bool:
    dart = shutil.which("dart")
    fvm = shutil.which("fvm")
    if dart:
        command = [dart]
    elif fvm:
        command = [fvm, "exec", "dart"]
    else:
        print("Cannot check share dependencies: neither dart nor fvm is on PATH")
        return False

    try:
        result = subprocess.run(
            [*command, "pub", "deps", "--json"],
            cwd=REPO_ROOT,
            check=True,
            stdout=subprocess.PIPE,
            text=True,
        )
        graph = json.loads(result.stdout)
        share = next(p for p in graph["packages"] if p["name"] == "furtive_share")
        # Pub reports the manifest's `dependencies:` section here. The
        # `dependencies` JSON field also includes dev edges for workspace roots.
        direct = share["directDependencies"]
        if not isinstance(direct, list) or not all(
            isinstance(package, str) for package in direct
        ):
            raise ValueError("invalid directDependencies in Dart Pub graph")
    except (
        OSError,
        ValueError,
        KeyError,
        TypeError,
        StopIteration,
        subprocess.CalledProcessError,
    ) as error:
        print(f"Cannot check {SHARE_DIR}/pubspec.yaml runtime dependencies: {error}")
        return False

    unexpected = set(direct) - DIRECT_RUNTIME_ALLOWLIST
    if unexpected:
        print(
            f"{SHARE_DIR}/pubspec.yaml has unapproved runtime dependencies: "
            f"{', '.join(sorted(unexpected))}"
        )
        return False
    return True


def main() -> int:
    lib = SHARE_DIR / "lib"
    if not (REPO_ROOT / lib).is_dir():
        print(f"{lib} does not exist; share boundary cannot be checked")
        return 1

    failures = []
    files = sorted((REPO_ROOT / lib).rglob("*.dart"))
    for path in files:
        for target in IMPORT.findall(path.read_text(encoding="utf-8")):
            for fragment, why in FORBIDDEN:
                if target.startswith(fragment) or target == fragment:
                    failures.append((path, target, why))

    if failures:
        print("Share-layer boundary violated:\n")
        for path, target, why in failures:
            print(f"  {path.relative_to(REPO_ROOT)}")
            print(f"    imports {target}")
            print(f"    -> {why}\n")
        print(
            "Either move the code that needs this out of furtive_share, or "
            "change docs/SHARE-TRACKING.md and this list on purpose."
        )
        return 1

    if not check_runtime_dependencies():
        return 1

    print(f"Share-layer boundary intact ({len(files)} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
