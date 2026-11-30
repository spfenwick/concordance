"""Concordance web's version, shown at the bottom of every page: the version of
Concordance it's released with, read from the plugin's _meta.lua (copied into
the image beside the plugin code the ingester runs). The image is tagged
with it too."""

import os
import re
from pathlib import Path

def _concordance_version() -> str | None:
    lib = os.environ.get("CONCORDANCE_LIB")
    candidates = [Path(lib) / "_meta.lua"] if lib else []
    # Run from the repository: the plugin's folder beside concordance-web.
    here = Path(__file__).resolve().parents
    if len(here) > 2:
        candidates.append(here[2] / "concordance.koplugin" / "_meta.lua")
    for path in candidates:
        try:
            m = re.search(r'version\s*=\s*"([\w.+-]+)"', path.read_text())
        except OSError:
            continue
        if m:
            return m.group(1)
    return None


CONCORDANCE_VERSION = _concordance_version()
VERSION = CONCORDANCE_VERSION or "unknown"
