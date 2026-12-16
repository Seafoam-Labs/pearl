#!/usr/bin/env python3
"""Opt-in dev-stack end-to-end harness. Real stack runs must be requested
explicitly with KELPIE_DEV_E2E=1; the live scenarios are added alongside the
daemon bring-up."""

import os
import sys


def main() -> int:
    if os.environ.get("KELPIE_DEV_E2E") != "1":
        print(
            "KELPIE_DEV_E2E=1 is required for dev-stack end-to-end runs",
            file=sys.stderr,
        )
        return 2
    print("kelpie e2e scaffold: no scenarios implemented yet")
    return 0


if __name__ == "__main__":
    sys.exit(main())
