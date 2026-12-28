"""Unit tests for calc.py (fails before jig-pi fixes the bug, passes after)."""
import sys
from calc import apply_tiered_discount


def main():
    assert apply_tiered_discount(5000, False) == 5000, "below threshold failed"
    got_100 = apply_tiered_discount(10000, False)
    assert got_100 == 9000, f"expected 9000 for $100 order (10% off), got {got_100}"
    got_vip = apply_tiered_discount(10000, True)
    assert got_vip == 8550, f"expected 8550 for VIP $100 order (10% + 5%), got {got_vip}"
    print("ALL 3 TESTS PASSED (calc.py verified)")


if __name__ == "__main__":
    main()
