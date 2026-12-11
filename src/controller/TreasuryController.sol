// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Governor } from "@openzeppelin/contracts/governance/Governor.sol";
import { GovernorSettings } from "@openzeppelin/contracts/governance/extensions/GovernorSettings.sol";
import { GovernorTimelockControl } from "@openzeppelin/contracts/governance/extensions/GovernorTimelockControl.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

struct LookupItem {
    uint16 uid;
    uint64 block_associated;
}

interface IUidLookup {
    function uidLookup(uint16 netuid, address evm_address, uint16 limit) external view returns (LookupItem[] memory);
}

interface IMetagraph {
    function getValidatorStatus(uint16 netuid, uint16 uid) external view returns (bool);
    function getHotkey(uint16 netuid, uint16 uid) external view returns (bytes32);
}

interface IBittensorVotes {
    function getVotingPower(uint16 netuid, bytes32 hotkey) external view returns (uint256);
    function getTotalVotingPower(uint16 netuid) external view returns (uint256);
}

interface IStakingV2 {
    function transferStake(
        bytes32 destinationColdkey,
        bytes32 hotkey,
        uint256 originNetuid,
        uint256 destinationNetuid,
        uint256 amountAlpha
    ) external;
}

contract TreasuryController is Governor, GovernorSettings, GovernorTimelockControl {
    address constant BITTENSOR_VOTES_ADDRESS = 0x000000000000000000000000000000000000080D;
    address constant METAGRAPH_ADDRESS = 0x0000000000000000000000000000000000000802;
    address constant UID_LOOKUP_ADDRESS = 0x0000000000000000000000000000000000000806;
    address constant STAKING_V2_ADDRESS = 0x0000000000000000000000000000000000000805;

    /// @dev 21,000,000 alpha per subnet, in rao (1 alpha = 1e9).
    uint256 public constant MAX_ALPHA_SUPPLY_RAO = 21_000_000 * 1e9;

    uint16 public immutable TARGET_NETUID;
    uint256 public immutable SUPPORT_THRESHOLD_NUMERATOR;

    uint256 public immutable TAO_LIMIT;
    uint256 public immutable ALPHA_LIMIT;
    uint256 public immutable ERC20_LIMIT;
    uint256 public immutable LIMIT_RESET_PERIOD;

    uint256 public immutable PROPOSAL_LIMIT_RESET_PERIOD;
    uint256 public immutable PROPOSAL_LIMIT_PER_UID;

    uint256 public immutable proposalExpirationBlocks;

    struct ProposalTallies {
        bytes32[] votedHotkeys;
        mapping(bytes32 => bool) hotkeyVoted;
    }

    struct Spend {
        uint256 timestamp;
        uint256 amount;
    }

    /// @dev Spends of one asset in time order. Entries before `head` have left the window.
    struct SpendWindow {
        Spend[] spends;
        uint256 head;
        uint256 total;
    }

    mapping(uint256 => ProposalTallies) private _proposalTallies;
    mapping(bytes32 => SpendWindow) private _spendWindows;
    mapping(uint256 => mapping(uint16 => uint256)) public periodProposed;

    mapping(uint256 => bool) private _finalized;
    mapping(uint256 => bool) private _passed;

    event ProposalFinalized(uint256 indexed proposalId, uint256 forVotes, uint256 threshold, bool passed);

    error InvalidVoteSupport();
    error VoteBySigDisabled();
    error VoteWithParamsDisabled();
    error NotYetFinalizable();
    error AlreadyFinalized();
    error AlphaAmountTooLarge();

    modifier onlyValidator(address account) {
        require(_isValidator(account), "Not a validator");
        _;
    }

    constructor(
        TimelockController _timelock,
        uint16 _netuid,
        string memory _name,
        uint48 _initialVotingDelay,
        uint32 _initialVotingPeriod,
        uint256 _initialProposalThreshold,
        uint256 _supportThresholdNumerator,
        uint256 _proposalExpirationBlocks,
        uint256 _taoLimit,
        uint256 _alphaLimit,
        uint256 _erc20Limit,
        uint256 _limitResetPeriodMinutes,
        uint256 _proposalLimitResetPeriodMinutes,
        uint256 _proposalLimitPerUid
    )
        Governor(_name)
        GovernorSettings(_initialVotingDelay, _initialVotingPeriod, _initialProposalThreshold)
        GovernorTimelockControl(_timelock)
    {
        TARGET_NETUID = _netuid;
        SUPPORT_THRESHOLD_NUMERATOR = _supportThresholdNumerator;
        proposalExpirationBlocks = _proposalExpirationBlocks;

        require(_limitResetPeriodMinutes > 0, "Invalid reset period");
        TAO_LIMIT = _taoLimit;
        // Alpha amounts are denominated in rao (1 alpha = 1e9). A limit above a subnet's maximum
        // alpha supply cannot constrain anything and almost certainly means the wrong unit was used.
        require(_alphaLimit <= MAX_ALPHA_SUPPLY_RAO, "Invalid alpha limit");
        ALPHA_LIMIT = _alphaLimit;
        ERC20_LIMIT = _erc20Limit;
        LIMIT_RESET_PERIOD = _limitResetPeriodMinutes * 60;

        require(_proposalLimitResetPeriodMinutes > 0, "Invalid proposal reset period");
        require(_proposalLimitPerUid > 0, "Invalid proposal limit");
        PROPOSAL_LIMIT_RESET_PERIOD = _proposalLimitResetPeriodMinutes * 60;
        PROPOSAL_LIMIT_PER_UID = _proposalLimitPerUid;
    }

    function _buildNativePayload(address recipient, uint256 amount)
        internal
        pure
        returns (address[] memory targets, uint256[] memory values, bytes[] memory calldatas)
    {
        targets = new address[](1);
        values = new uint256[](1);
        calldatas = new bytes[](1);
        targets[0] = recipient;
        values[0] = amount;
        calldatas[0] = "";
    }

    function _buildERC20Payload(address token, address recipient, uint256 amount)
        internal
        pure
        returns (address[] memory targets, uint256[] memory values, bytes[] memory calldatas)
    {
        targets = new address[](1);
        values = new uint256[](1);
        calldatas = new bytes[](1);
        targets[0] = token;
        values[0] = 0;
        calldatas[0] = abi.encodeWithSelector(IERC20.transfer.selector, recipient, amount);
    }

    function _buildAlphaPayload(
        bytes32 destinationColdkey,
        bytes32 hotkey,
        uint16 originNetuid,
        uint16 destinationNetuid,
        uint256 amount
    ) internal view returns (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) {
        // Above the per-period limit a transfer could never execute. This also keeps out amounts
        // >= u64::MAX, which the chain reads as "the whole position" instead of literally.
        if (amount > ALPHA_LIMIT) revert AlphaAmountTooLarge();
        targets = new address[](1);
        values = new uint256[](1);
        calldatas = new bytes[](1);
        targets[0] = STAKING_V2_ADDRESS;
        values[0] = 0;
        calldatas[0] = abi.encodeWithSelector(
            IStakingV2.transferStake.selector,
            destinationColdkey,
            hotkey,
            uint256(originNetuid),
            uint256(destinationNetuid),
            amount
        );
    }

    function propose(address[] memory, uint256[] memory, bytes[] memory, string memory)
        public
        override(Governor)
        returns (uint256)
    {
        revert("Use specific propose functions");
    }

    function _proposeOrVote(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        string memory description
    ) internal returns (uint256) {
        uint256 proposalId = hashProposal(targets, values, calldatas, keccak256(bytes(description)));

        if (proposalSnapshot(proposalId) == 0) {
            super.propose(targets, values, calldatas, description);
        } else {
            ProposalState currentState = state(proposalId);

            if (currentState == ProposalState.Active) {
                _castVote(proposalId, msg.sender, 1, "");
            } else if (currentState == ProposalState.Pending) {
                revert("Proposal exists but is Pending");
            } else {
                revert("Proposal exists but voting is closed");
            }
        }

        return proposalId;
    }

    function proposeNativeTransfer(address recipient, uint256 amount, string memory description)
        external
        returns (uint256)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildNativePayload(recipient, amount);
        return super.propose(targets, values, calldatas, description);
    }

    function proposeOrVoteNativeTransfer(address recipient, uint256 amount, string memory description)
        external
        returns (uint256)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildNativePayload(recipient, amount);
        return _proposeOrVote(targets, values, calldatas, description);
    }

    function proposeERC20Transfer(address token, address recipient, uint256 amount, string memory description)
        external
        returns (uint256)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildERC20Payload(token, recipient, amount);
        return super.propose(targets, values, calldatas, description);
    }

    function proposeOrVoteERC20Transfer(address token, address recipient, uint256 amount, string memory description)
        external
        returns (uint256)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildERC20Payload(token, recipient, amount);
        return _proposeOrVote(targets, values, calldatas, description);
    }

    function proposeAlphaTransfer(
        bytes32 destinationColdkey,
        bytes32 hotkey,
        uint16 originNetuid,
        uint16 destinationNetuid,
        uint256 amount,
        string memory description
    ) external returns (uint256) {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) = _buildAlphaPayload(
            destinationColdkey, hotkey, originNetuid, destinationNetuid, amount
        );
        return super.propose(targets, values, calldatas, description);
    }

    function proposeOrVoteAlphaTransfer(
        bytes32 destinationColdkey,
        bytes32 hotkey,
        uint16 originNetuid,
        uint16 destinationNetuid,
        uint256 amount,
        string memory description
    ) external returns (uint256) {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) = _buildAlphaPayload(
            destinationColdkey, hotkey, originNetuid, destinationNetuid, amount
        );
        return _proposeOrVote(targets, values, calldatas, description);
    }

    function queue(address[] memory, uint256[] memory, bytes[] memory, bytes32)
        public
        override(Governor)
        returns (uint256)
    {
        revert("Use specific queue functions");
    }

    function queueNativeTransfer(address recipient, uint256 amount, string memory description)
        external
        returns (uint256)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildNativePayload(recipient, amount);
        return super.queue(targets, values, calldatas, keccak256(bytes(description)));
    }

    function queueERC20Transfer(address token, address recipient, uint256 amount, string memory description)
        external
        returns (uint256)
    {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildERC20Payload(token, recipient, amount);
        return super.queue(targets, values, calldatas, keccak256(bytes(description)));
    }

    function queueAlphaTransfer(
        bytes32 destinationColdkey,
        bytes32 hotkey,
        uint16 originNetuid,
        uint16 destinationNetuid,
        uint256 amount,
        string memory description
    ) external returns (uint256) {
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) = _buildAlphaPayload(
            destinationColdkey, hotkey, originNetuid, destinationNetuid, amount
        );
        return super.queue(targets, values, calldatas, keccak256(bytes(description)));
    }

    function execute(address[] memory, uint256[] memory, bytes[] memory, bytes32)
        public
        payable
        override(Governor)
        returns (uint256)
    {
        revert("Use specific execute functions");
    }

    function executeNativeTransfer(address recipient, uint256 amount, string memory description)
        external
        payable
        returns (uint256)
    {
        _updateLimit(bytes32(0), amount, TAO_LIMIT);
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildNativePayload(recipient, amount);
        return super.execute(targets, values, calldatas, keccak256(bytes(description)));
    }

    function executeERC20Transfer(address token, address recipient, uint256 amount, string memory description)
        external
        payable
        returns (uint256)
    {
        _updateLimit(bytes32(uint256(uint160(token))), amount, ERC20_LIMIT);
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildERC20Payload(token, recipient, amount);
        return super.execute(targets, values, calldatas, keccak256(bytes(description)));
    }

    function executeAlphaTransfer(
        bytes32 destinationColdkey,
        bytes32 hotkey,
        uint16 originNetuid,
        uint16 destinationNetuid,
        uint256 amount,
        string memory description
    ) external payable returns (uint256) {
        _updateLimit(keccak256(abi.encode("alpha", originNetuid)), amount, ALPHA_LIMIT);
        (address[] memory targets, uint256[] memory values, bytes[] memory calldatas) =
            _buildAlphaPayload(destinationColdkey, hotkey, originNetuid, destinationNetuid, amount);
        return super.execute(targets, values, calldatas, keccak256(bytes(description)));
    }

    /// @dev Rolling window: the sum of spends in any LIMIT_RESET_PERIOD seconds stays <= limit. A spend at
    /// time t counts until t + LIMIT_RESET_PERIOD. A fixed calendar window would let an executor spend the
    /// limit at the end of one period and again at the start of the next, i.e. 2x within seconds.
    function _updateLimit(bytes32 assetId, uint256 amount, uint256 limit) internal {
        SpendWindow storage w = _spendWindows[assetId];

        // Each spend is removed at most once, so the loop is O(1) amortized.
        uint256 head = w.head;
        uint256 total = w.total;
        uint256 len = w.spends.length;
        while (head < len && w.spends[head].timestamp + LIMIT_RESET_PERIOD <= block.timestamp) {
            total -= w.spends[head].amount;
            delete w.spends[head];
            head++;
        }

        require(total + amount <= limit, "Limit exceeded");

        w.spends.push(Spend({ timestamp: block.timestamp, amount: amount }));
        w.head = head;
        w.total = total + amount;
    }

    /// @notice Amount of `assetId` spent in the current rolling window (the last LIMIT_RESET_PERIOD seconds).
    function spentInWindow(bytes32 assetId) external view returns (uint256 total) {
        SpendWindow storage w = _spendWindows[assetId];
        for (uint256 i = w.head; i < w.spends.length; i++) {
            if (w.spends[i].timestamp + LIMIT_RESET_PERIOD > block.timestamp) total += w.spends[i].amount;
        }
    }

    function _propose(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        string memory description,
        address proposer
    ) internal virtual override returns (uint256) {
        LookupItem[] memory items = IUidLookup(UID_LOOKUP_ADDRESS).uidLookup(TARGET_NETUID, proposer, type(uint16).max);
        require(items.length > 0, "Not a validator");

        bool hasValidator = false;
        uint256 currentPeriod = block.timestamp / PROPOSAL_LIMIT_RESET_PERIOD;
        for (uint256 i = 0; i < items.length; i++) {
            uint16 uid = items[i].uid;
            if (!hasValidator && IMetagraph(METAGRAPH_ADDRESS).getValidatorStatus(TARGET_NETUID, uid)) {
                hasValidator = true;
            }
            require(periodProposed[currentPeriod][uid] < PROPOSAL_LIMIT_PER_UID, "Proposal limit exceeded");
            periodProposed[currentPeriod][uid]++;
        }
        require(hasValidator, "Not a validator");

        return super._propose(targets, values, calldatas, description, proposer);
    }

    function _isValidator(address account) internal view returns (bool) {
        LookupItem[] memory items = IUidLookup(UID_LOOKUP_ADDRESS).uidLookup(TARGET_NETUID, account, type(uint16).max);

        for (uint256 i = 0; i < items.length; i++) {
            if (IMetagraph(METAGRAPH_ADDRESS).getValidatorStatus(TARGET_NETUID, items[i].uid)) {
                return true;
            }
        }
        return false;
    }

    function hasVoted(uint256 proposalId, address account) public view override returns (bool) {
        bytes32[] memory hotkeys = getHotkeysForAddress(account);

        if (hotkeys.length == 0) return false;

        for (uint256 i = 0; i < hotkeys.length; i++) {
            if (_proposalTallies[proposalId].hotkeyVoted[hotkeys[i]]) {
                return true;
            }
        }
        return false;
    }

    function getUidsForAddress(address evmAddress) public view returns (uint16[] memory) {
        LookupItem[] memory items =
            IUidLookup(UID_LOOKUP_ADDRESS).uidLookup(TARGET_NETUID, evmAddress, type(uint16).max);
        require(items.length > 0, "No UID");

        uint16[] memory uids = new uint16[](items.length);
        for (uint256 i = 0; i < items.length; i++) {
            uids[i] = items[i].uid;
        }
        return uids;
    }

    function getHotkeysForAddress(address evmAddress) public view returns (bytes32[] memory) {
        LookupItem[] memory items =
            IUidLookup(UID_LOOKUP_ADDRESS).uidLookup(TARGET_NETUID, evmAddress, type(uint16).max);

        bytes32[] memory hotkeys = new bytes32[](items.length);
        for (uint256 i = 0; i < items.length; i++) {
            hotkeys[i] = IMetagraph(METAGRAPH_ADDRESS).getHotkey(TARGET_NETUID, items[i].uid);
        }
        return hotkeys;
    }

    function getUidForAddress(address evmAddress) public view returns (uint16) {
        LookupItem[] memory items =
            IUidLookup(UID_LOOKUP_ADDRESS).uidLookup(TARGET_NETUID, evmAddress, type(uint16).max);
        require(items.length > 0, "No UID");
        return items[0].uid;
    }

    function getVotingPowerForAddress(address evmAddress) public view returns (uint256) {
        bytes32[] memory hotkeys = getHotkeysForAddress(evmAddress);
        uint256 totalPower = 0;

        for (uint256 i = 0; i < hotkeys.length; i++) {
            totalPower += IBittensorVotes(BITTENSOR_VOTES_ADDRESS).getVotingPower(TARGET_NETUID, hotkeys[i]);
        }
        return totalPower;
    }

    function _castVote(uint256 proposalId, address account, uint8 support, string memory reason)
        internal
        virtual
        override
        onlyValidator(account)
        returns (uint256)
    {
        if (support != 1) revert InvalidVoteSupport();
        return super._castVote(proposalId, account, support, reason);
    }

    function _castVote(uint256 proposalId, address account, uint8 support, string memory reason, bytes memory params)
        internal
        virtual
        override
        onlyValidator(account)
        returns (uint256)
    {
        if (support != 1) revert InvalidVoteSupport();
        return super._castVote(proposalId, account, support, reason, params);
    }

    function castVoteWithReasonAndParams(uint256, uint8, string calldata, bytes memory)
        public
        virtual
        override
        returns (uint256)
    {
        revert VoteWithParamsDisabled();
    }

    function castVoteBySig(uint256, uint8, address, bytes memory) public virtual override returns (uint256) {
        revert VoteBySigDisabled();
    }

    function castVoteWithReasonAndParamsBySig(uint256, uint8, address, string calldata, bytes memory, bytes memory)
        public
        virtual
        override
        returns (uint256)
    {
        revert VoteBySigDisabled();
    }

    function _getVotes(address account, uint256, bytes memory) internal view virtual override returns (uint256) {
        return getVotingPowerForAddress(account);
    }

    function quorum(uint256) public view virtual override returns (uint256) {
        return (IBittensorVotes(BITTENSOR_VOTES_ADDRESS).getTotalVotingPower(TARGET_NETUID)
                * SUPPORT_THRESHOLD_NUMERATOR) / 10000;
    }

    function _countVote(uint256 proposalId, address account, uint8 support, uint256, bytes memory)
        internal
        virtual
        override
    {
        if (support != 1) revert InvalidVoteSupport();

        ProposalTallies storage tally = _proposalTallies[proposalId];
        bytes32[] memory hotkeys = getHotkeysForAddress(account);
        require(hotkeys.length > 0, "No associated hotkeys");

        for (uint256 i = 0; i < hotkeys.length; i++) {
            bytes32 hotkey = hotkeys[i];
            if (!tally.hotkeyVoted[hotkey]) {
                tally.votedHotkeys.push(hotkey);
                tally.hotkeyVoted[hotkey] = true;
            }
        }
    }

    function _getTallyResult(uint256 proposalId) internal view returns (uint256 forVotes) {
        ProposalTallies storage tally = _proposalTallies[proposalId];
        for (uint256 i = 0; i < tally.votedHotkeys.length; i++) {
            bytes32 hotkey = tally.votedHotkeys[i];
            forVotes += IBittensorVotes(BITTENSOR_VOTES_ADDRESS).getVotingPower(TARGET_NETUID, hotkey);
        }
    }

    function finalize(uint256 proposalId) external {
        if (_finalized[proposalId]) revert AlreadyFinalized();
        if (clock() <= proposalDeadline(proposalId)) revert NotYetFinalizable();

        uint256 forVotes = _getTallyResult(proposalId);
        uint256 threshold =
            (IBittensorVotes(BITTENSOR_VOTES_ADDRESS).getTotalVotingPower(TARGET_NETUID) * SUPPORT_THRESHOLD_NUMERATOR)
                / 10000;
        bool passed = forVotes > threshold;

        _finalized[proposalId] = true;
        _passed[proposalId] = passed;

        emit ProposalFinalized(proposalId, forVotes, threshold, passed);
    }

    function isFinalized(uint256 proposalId) external view returns (bool) {
        return _finalized[proposalId];
    }

    function _quorumReached(uint256 proposalId) internal view virtual override returns (bool) {
        return _finalized[proposalId] && _passed[proposalId];
    }

    function _voteSucceeded(uint256 proposalId) internal view virtual override returns (bool) {
        return _finalized[proposalId] && _passed[proposalId];
    }

    function state(uint256 proposalId) public view override(Governor, GovernorTimelockControl) returns (ProposalState) {
        ProposalState currentState = super.state(proposalId);
        if (currentState == ProposalState.Succeeded) {
            if (block.number > proposalDeadline(proposalId) + proposalExpirationBlocks) {
                return ProposalState.Expired;
            }
        }
        return currentState;
    }

    function clock() public view virtual override returns (uint48) {
        return uint48(block.number);
    }

    function CLOCK_MODE() public view virtual override returns (string memory) {
        return "mode=blocknumber&from=default";
    }

    function COUNTING_MODE() public pure virtual override returns (string memory) {
        return "support=for&quorum=for";
    }

    function votingDelay() public view override(Governor, GovernorSettings) returns (uint256) {
        return super.votingDelay();
    }

    function votingPeriod() public view override(Governor, GovernorSettings) returns (uint256) {
        return super.votingPeriod();
    }

    function proposalThreshold() public view override(Governor, GovernorSettings) returns (uint256) {
        return super.proposalThreshold();
    }

    function proposalNeedsQueuing(uint256 proposalId)
        public
        view
        override(Governor, GovernorTimelockControl)
        returns (bool)
    {
        return super.proposalNeedsQueuing(proposalId);
    }

    function _queueOperations(
        uint256 proposalId,
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        bytes32 descriptionHash
    ) internal override(Governor, GovernorTimelockControl) returns (uint48) {
        return super._queueOperations(proposalId, targets, values, calldatas, descriptionHash);
    }

    function _executeOperations(
        uint256 proposalId,
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        bytes32 descriptionHash
    ) internal override(Governor, GovernorTimelockControl) {
        super._executeOperations(proposalId, targets, values, calldatas, descriptionHash);
    }

    function _cancel(
        address[] memory targets,
        uint256[] memory values,
        bytes[] memory calldatas,
        bytes32 descriptionHash
    ) internal override(Governor, GovernorTimelockControl) returns (uint256) {
        return super._cancel(targets, values, calldatas, descriptionHash);
    }

    function _executor() internal view override(Governor, GovernorTimelockControl) returns (address) {
        return super._executor();
    }
}
