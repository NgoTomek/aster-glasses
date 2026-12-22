#!/usr/bin/env python3
"""Save a new, private Aster API configuration without displaying the API key."""

import getpass
import os
import sys
import warnings
from pathlib import Path

from ai_backend import DEFAULT_MODEL, DEFAULT_TRANSCRIPTION_MODEL


def save_config(path: Path, key: str) -> None:
    key = key.strip()
    if not key or len(key) > 4096 or any(ord(char) < 33 or ord(char) > 126 for char in key):
        raise ValueError("Enter a nonempty API key with no whitespace or control characters.")
    content = ("# Aster only. Keep this file private; never commit or share it.\n"
               f"ASTER_OPENAI_API_KEY={key}\n"
               f"ASTER_AI_MODEL={DEFAULT_MODEL}\n"
               f"ASTER_TRANSCRIPTION_MODEL={DEFAULT_TRANSCRIPTION_MODEL}\n")
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as file:
            descriptor = -1
            file.write(content)
            file.flush()
            os.fsync(file.fileno())
    except BaseException:
        if descriptor >= 0:
            os.close(descriptor)
        path.unlink(missing_ok=True)
        raise


def main() -> int:
    target = Path(__file__).resolve().parent / ".env.local"
    if target.exists() or target.is_symlink():
        print("Aster already has .env.local. Nothing was changed. Edit that file locally to update it.", file=sys.stderr)
        return 1
    print("This sets up Aster only. Your API key is stored in this app's private .env.local.")
    print("No connection or paid API call is made by this setup. OpenAI usage may incur charges when you use AI features.")
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            key = getpass.getpass("OpenAI API key (hidden): ")
        save_config(target, key)
    except (EOFError, KeyboardInterrupt):
        print("\nSetup cancelled. No configuration was saved.", file=sys.stderr)
        return 1
    except getpass.GetPassWarning:
        print("Hidden input is unavailable here. Run this script in an interactive terminal.", file=sys.stderr)
        return 1
    except FileExistsError:
        print("A configuration already exists. Nothing was overwritten.", file=sys.stderr)
        return 1
    except (OSError, ValueError):
        print("Could not save configuration. Check the key format and this folder's permissions.", file=sys.stderr)
        return 1
    print("Saved with owner-only permissions. Select Check configuration in Aster. The key has not been verified.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
