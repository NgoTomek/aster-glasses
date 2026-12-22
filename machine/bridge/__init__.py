"""Test-discovery shim for the bridge. There is deliberately no machine/__init__.py.

`python3 -m unittest discover -s machine -t machine -p 'test_*.py'` (run from aster-ios) imports this folder as the
package `bridge`. This file puts machine/bridge and machine/standin on sys.path, so the tests import `aster_bridge`
(and the stand-in gateway) by their top-level names. Its load_tests discovers only bridge/tests, so discovery never
imports the package a second time as `bridge.aster_bridge`: aster_bridge is imported one way only.

The two folders go at the end of sys.path, after machine itself (discovery puts that first). machine/bridge holds a
`tests` package too (these tests), so in front it would hide machine/tests, the package of the end-to-end and the
setup-script checks, from the same discovery run.
"""

from __future__ import annotations

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MACHINE = os.path.dirname(HERE)

for _path in (os.path.join(MACHINE, "standin"), HERE):
    if _path not in sys.path:
        sys.path.append(_path)


def load_tests(loader, standard_tests, pattern):
    standard_tests.addTests(loader.discover(os.path.join(HERE, "tests"), pattern=pattern or "test*.py",
                                            top_level_dir=MACHINE))
    return standard_tests
