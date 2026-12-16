#!/usr/bin/env python3
"""Integration harness entry point for the offline fake-server and private-bus
scenarios. The scenarios and requirement pinning are added with the daemon
HTTP/D-Bus work; until then this opt-in target exits cleanly."""

import sys


def main() -> int:
    print("kelpie integration scaffold: no scenarios implemented yet")
    return 0


if __name__ == "__main__":
    sys.exit(main())
