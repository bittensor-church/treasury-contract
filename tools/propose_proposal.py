#!/usr/bin/env python3
import argparse
import sys
from pathlib import Path

current_dir = Path(__file__).resolve().parent
if str(current_dir) not in sys.path:
    sys.path.append(str(current_dir))

from utils.contract_loader import load_contract
from utils.common import setup_web3_with_account, add_web3_arguments
from utils.tx_handler import execute_transaction
from utils.gov_utils import alpha_to_rao, decode_ss58_to_bytes32, parse_amount, parse_hotkey, with_proposer_suffix

def main():
    parser = argparse.ArgumentParser(description="Propose Typed Proposal")
    parser.add_argument("governor", help="Governor Address")
    parser.add_argument("--type", required=True, choices=['native', 'alpha', 'erc20'], help="Proposal Type")
    parser.add_argument("--description", required=True, help="Proposal Description")
    parser.add_argument("--bind-proposer", action="store_true",
                        help="Append '#proposer=<your address>' to the description so nobody else can submit "
                             "(and then cancel) this exact proposal first. Use the printed full description "
                             "for queue/execute.")

    parser.add_argument("--amount", required=True, type=parse_amount)
    parser.add_argument("--recipient", required=True, help="Recipient EVM or SS58 (for alpha)")

    parser.add_argument("--token", help="Token Address (ERC20 only)")
    # Alpha-only args
    parser.add_argument("--hotkey", help="Hotkey (hex 0x.. or SS58) — Alpha only")
    parser.add_argument("--origin-netuid", type=int, help="Origin NetUID (Alpha only)")
    parser.add_argument("--destination-netuid", type=int,
                        help="Destination NetUID (Alpha only, defaults to --origin-netuid)")

    add_web3_arguments(parser)
    args = parser.parse_args()

    w3, account = setup_web3_with_account(args)

    try:
        gov_artifact = current_dir.parent / "out" / "TreasuryController.sol" / "TreasuryController.json"
        governor = load_contract(w3, args.governor, gov_artifact)
    except Exception as e:
        sys.exit(f"Error loading Governor: {e}")

    description = args.description
    if args.bind_proposer:
        try:
            description = with_proposer_suffix(args.description, account.address)
        except ValueError as e:
            sys.exit(f"Error: {e}")

    fn = None

    if args.type == 'native':
        amount_wei = w3.to_wei(args.amount, 'ether')
        fn = governor.functions.proposeNativeTransfer(
            w3.to_checksum_address(args.recipient),
            amount_wei,
            description
        )

    elif args.type == 'erc20':
        if not args.token:
            sys.exit("Error: --token is required for ERC20 proposals")

        amount_wei = w3.to_wei(args.amount, 'ether')
        fn = governor.functions.proposeERC20Transfer(
            w3.to_checksum_address(args.token),
            w3.to_checksum_address(args.recipient),
            amount_wei,
            description
        )

    elif args.type == 'alpha':
        if args.origin_netuid is None or not args.hotkey:
            sys.exit("Error: --origin-netuid and --hotkey are required for Alpha proposals")

        dest_netuid = args.destination_netuid if args.destination_netuid is not None else args.origin_netuid
        amount_rao = alpha_to_rao(args.amount)
        destination_coldkey_b32 = decode_ss58_to_bytes32(args.recipient)
        hotkey_b32 = parse_hotkey(args.hotkey)

        fn = governor.functions.proposeAlphaTransfer(
            destination_coldkey_b32,
            hotkey_b32,
            args.origin_netuid,
            dest_netuid,
            amount_rao,
            description
        )

    print(f"--- PROPOSE: {args.type.upper()} TRANSFER ---")
    if description != args.description:
        print(f"Description (use this exact string for queue/execute): {description}")
    receipt = execute_transaction(w3, account, fn, force_gas_price_gwei=args.force_gas_price_gwei)

    try:
        logs = governor.events.ProposalCreated().process_receipt(receipt)
        if logs:
            print(f"Proposal ID: {logs[0]['args']['proposalId']}")
    except Exception:
        pass

if __name__ == "__main__":
    main()