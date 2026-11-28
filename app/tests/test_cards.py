import pytest

from payflex import luhn_valid, mask_card, normalize_card


@pytest.mark.parametrize("number", ["4111111111111111", "5555555555554444", "378282246310005"])
def test_luhn_accepts_valid_test_cards(number):
    assert luhn_valid(number)


@pytest.mark.parametrize("number", ["4111111111111112", "1234567812345678"])
def test_luhn_rejects_bad_checksum(number):
    assert not luhn_valid(number)


def test_normalize_strips_spaces_and_dashes():
    assert normalize_card("4111 1111-1111 1111") == "4111111111111111"


def test_mask_keeps_last_four_only():
    assert mask_card("4111111111111111") == "**** **** **** 1111"
