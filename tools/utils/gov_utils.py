import argparse
from decimal import Decimal, InvalidOperation
from substrateinterface.utils.ss58 import ss58_decode

def clean_hex(hex_str):
    if hex_str.startswith("0x"):
        return hex_str[2:]
    return hex_str

def decode_ss58_to_bytes32(ss58_address):
    recipient_decoded_hex = ss58_decode(ss58_address)
    return bytes.fromhex(clean_hex(recipient_decoded_hex))

def parse_hotkey(hotkey_str):
    """Accept hotkey as hex (0x-prefixed or not) or SS58 address."""
    s = hotkey_str.strip()
    if s.startswith("0x") or all(c in "0123456789abcdefABCDEF" for c in s):
        return bytes.fromhex(clean_hex(s).zfill(64))
    return decode_ss58_to_bytes32(s)


def parse_amount(value: str) -> Decimal:
    """argparse type for --amount: a finite, positive decimal number."""
    try:
        amount = Decimal(value)
    except InvalidOperation:
        raise argparse.ArgumentTypeError(f"invalid amount: {value!r}")
    if not amount.is_finite() or amount <= 0:
        raise argparse.ArgumentTypeError(f"amount must be a finite positive number, got {value!r}")
    return amount


def alpha_to_rao(amount: Decimal) -> int:
    """Convert an alpha amount to rao (1 alpha = 1e9), refusing anything finer than 1 rao."""
    if amount.as_tuple().exponent < -9:
        raise ValueError(f"Amount {amount} has more than 9 decimal places")
    return int(amount.scaleb(9))
