"""Sample invoice calculator with a subtle discount bug for jig-pi live demo."""


def apply_tiered_discount(subtotal_cents: int, is_vip: bool) -> int:
    """Return final total in cents after tiered discount.

    Rules:
    - Orders >= 10000 cents ($100.00) get 10% off.
    - VIP members get an additional 5% off the discounted amount.
    """
    if subtotal_cents < 0:
        raise ValueError("subtotal must be non-negative")
    total = subtotal_cents
    if subtotal_cents >= 10000:
        # BUG: subtracts 20% instead of 10%!
        total = total - (total * 20) // 100
    if is_vip:
        total = total - (total * 5) // 100
    return total
