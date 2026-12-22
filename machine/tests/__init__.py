"""Tests that span machine/ (cloud-bridge): the local end-to-end (test_e2e_standin.py, step P18) and the hermetic
checks of the VM setup scripts and check B (test_setup_scripts.py and test_check_b.py, step P19).

Run them from aster-ios with the bridge's own tests and the tools venv (it has websockets; Homebrew's python3 does not):

    ASTER_REQUIRE_WEBSOCKETS=1 ~/Library/Caches/aster-venv/bin/python3 -m unittest discover -s machine -t machine -p 'test_*.py'

Discovery imports this folder as the package `tests`: machine/bridge/__init__.py appends machine/bridge (which holds
the bridge's own tests package) to sys.path instead of putting it first, so the name finds this folder. Each module
also runs on its own, for example: python3 -m unittest machine/tests/test_e2e_standin.py
"""
