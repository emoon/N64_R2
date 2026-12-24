"""Allow running the test runner via `python3 -m tools.r2_test_runner`."""

from .r2_test_runner import main

if __name__ == "__main__":
    raise SystemExit(main())
