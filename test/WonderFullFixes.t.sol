// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SsvStakingManager} from "../src/SsvStakingManager.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {IStakingManager} from "../src/interfaces/IStakingManager.sol";
import {ISwapAdapter} from "../src/interfaces/ISwapAdapter.sol";
import {ISSVNetworkCore} from "../src/interfaces/ISSVNetwork.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {VaultDeployer} from "../src/VaultDeployer.sol";
import {MockSSVNetwork} from "../src/mocks/MockSSVNetwork.sol";
import {MockBeaconDeposit} from "../src/mocks/MockBeaconDeposit.sol";
import {MockWithdrawalPrecompile} from "../src/mocks/MockWithdrawalPrecompile.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice An EIP-2612 token whose `permit` silently does NOTHING (never
///         reverts, never sets an allowance) — the no-op-permit shape the
///         Wonder Full H-1 finding names: `_permitOk`'s try/catch alone
///         would call this "verified" against a standing allowance.
contract NoOpPermitToken is ERC20 {
    constructor() ERC20("NoOp Permit Token", "NOP") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @dev Deliberately broken: accepts any signature, changes nothing.
    function permit(address, address, uint256, uint256, uint8, bytes32, bytes32) external {}

    function nonces(address) external pure returns (uint256) {
        return 0;
    }

    function DOMAIN_SEPARATOR() external pure returns (bytes32) {
        return bytes32(0);
    }
}

/// @notice A standard EIP-2612 permit token (OpenZeppelin), for the
///         smaller-value-permit regression.
contract WfPermitToken is ERC20, ERC20Permit {
    constructor() ERC20("WF Permit Token", "WFP") ERC20Permit("WF Permit Token") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

/// @notice An SSV views stand-in that delegates to the real mock views
///         until `getBalance` is switched to reverting — the
///         mainnet-path condition behind Wonder Full H-10's exit-stall
///         finding (a views revert must never block exit completion).
///         Delegation keeps the manager's stored cluster snapshot in
///         sync with the mock network's own accounting while the switch
///         is off, exactly as when views == network.
contract ToggleViews is ISSVNetworkCore {
    MockSSVNetwork public immutable realViews;
    bool public revertBalance;

    constructor(MockSSVNetwork realViews_) {
        realViews = realViews_;
    }

    function setRevertBalance(bool v) external {
        revertBalance = v;
    }

    function getBalance(address owner_, uint64[] calldata ops, Cluster calldata cluster) external view returns (uint256) {
        require(!revertBalance, "views: down");
        return realViews.getBalance(owner_, ops, cluster);
    }

    function getBurnRate(address owner_, uint64[] calldata ops, Cluster calldata cluster) external view returns (uint256) {
        return realViews.getBurnRate(owner_, ops, cluster);
    }

    function getLiquidationThresholdPeriod() external view returns (uint64) {
        return realViews.getLiquidationThresholdPeriod();
    }

    function getNetworkFee() external view returns (uint256) {
        return realViews.getNetworkFee();
    }

    function getValidator(address owner_, bytes calldata pubkey) external view returns (bool) {
        return realViews.getValidator(owner_, pubkey);
    }
}

/// @notice A swap adapter whose price steps violently after the first
///         exact-output swap — the sequential-price-movement condition
///         behind Wonder Full H-3: quotes taken before the waterfall
///         (the gate's projection) say the caller's leg recovers, but by
///         the time the caller's own leg executes, the remaining budget
///         buys zero units.
contract StepPricedAdapter is ISwapAdapter {
    using SafeERC20 for IERC20;

    uint256 public immutable rateBefore;
    uint256 public immutable rateAfter;
    uint256 public swaps;

    constructor(uint256 rateBefore_, uint256 rateAfter_) {
        rateBefore = rateBefore_;
        rateAfter = rateAfter_;
    }

    function _rate() internal view returns (uint256) {
        return swaps == 0 ? rateBefore : rateAfter;
    }

    function quoteEthForExactTokens(address, uint256 amountOut) public view returns (uint256) {
        return Math.ceilDiv(amountOut * _rate(), 1e18);
    }

    function quoteTokensForExactEth(address, uint256 ethIn) public view returns (uint256) {
        return (ethIn * 1e18) / _rate();
    }

    function swapExactEthForTokens(address token, uint256 amountOut, uint256 maxEthIn)
        external
        payable
        returns (uint256 ethSpent)
    {
        ethSpent = quoteEthForExactTokens(token, amountOut);
        require(ethSpent <= maxEthIn && ethSpent <= msg.value, "step: exceeds max input");
        IERC20(token).safeTransfer(msg.sender, amountOut);
        swaps += 1;
        uint256 refund = msg.value - ethSpent;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "step: refund failed");
        }
    }

    function swapExactInputEthForTokens(address token) external payable returns (uint256 tokensOut) {
        tokensOut = quoteTokensForExactEth(token, msg.value);
        if (tokensOut > 0) IERC20(token).safeTransfer(msg.sender, tokensOut);
        swaps += 1;
    }

    receive() external payable {}
}

/// @notice Regression suite for the CONFIRMED Wonder Full code-review
///         findings (Dec 28, 2026): C-2 (reconcileArrival fabrication),
///         H-1 (permit binding), H-3 (zero-recovery gate measuring the
///         caller leg), H-10 (exit stall paths), and the VaultDeployer
///         authorization finding (Cash 5 H1). H-9 (reward-claim
///         segregation) is covered by the rewritten
///         `testRunwayTopUpCannotSpendCreditedRewards` in
///         SsvStakingManager.t.sol.
contract WonderFullFixesTest is SsvFactoryFixture {
    address internal vaultEoa = address(0xBEEF1);
    address internal borrower = address(0xB0B);
    address internal lender = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);
    address internal stranger = address(0x57A9);

    MockSSVNetwork internal ssv;
    MockBeaconDeposit internal beaconDeposit;
    MockWithdrawalPrecompile internal precompile;
    SsvStakingManager internal manager;

    uint256 internal constant RUNWAY_BLOCKS = 1_296_000;
    uint256 internal constant SEED = 0.05 ether;

    function setUp() public {
        ssv = new MockSSVNetwork();
        ssv.setNetworkFee(3_530_000_000);
        for (uint64 i = 1; i <= 4; i++) {
            ssv.setOperatorFee(i, 1_770_000_000);
        }
        beaconDeposit = new MockBeaconDeposit();
        precompile = new MockWithdrawalPrecompile();
        manager = new SsvStakingManager();
        manager.configure(
            address(ssv), address(ssv), address(beaconDeposit), address(precompile), _ops(), 35 days, RUNWAY_BLOCKS
        );
        manager.setVault(vaultEoa);
        vm.deal(vaultEoa, 1_000 ether);
        vm.deal(address(this), 1_000 ether);
        vm.deal(stranger, 100 ether);
    }

    function _ops() internal pure returns (uint64[] memory ids) {
        ids = new uint64[](4);
        ids[0] = 1;
        ids[1] = 2;
        ids[2] = 3;
        ids[3] = 4;
    }

    function _pk(uint8 t) internal pure returns (bytes memory pk) {
        pk = new bytes(48);
        for (uint256 i = 0; i < 48; i++) pk[i] = bytes1(t);
    }

    function _sig(uint8 t) internal pure returns (bytes memory s) {
        s = new bytes(96);
        for (uint256 i = 0; i < 96; i++) s[i] = bytes1(t);
    }

    function _provision(uint8 t, uint256 amount) internal {
        manager.provisionValidator(_pk(t), bytes("shares"), _sig(t), amount);
    }

    function _stake(uint256 a) internal returns (uint256) {
        vm.prank(vaultEoa);
        return manager.stake{value: a}(a);
    }

    function _deliver(uint256 a) internal {
        (bool ok,) = address(manager).call{value: a}("");
        require(ok);
    }

    function _reconcile(uint256 pid, uint256 a) internal {
        vm.prank(vaultEoa);
        manager.reconcileArrival(pid, a);
    }

    function _statusOf(PristineVault v, uint256 id) internal view returns (uint256) {
        (,,,,,,,, PristineVault.LoanStatus st,,,) = v.loans(id);
        return uint256(st);
    }

    // ------------------------------------------------------------ C-2

    /// @notice The same wei can never be attributed twice: a partial
    ///         attribution to one position immediately stops being
    ///         "unattributed", so a second position cannot be credited
    ///         with the same balance (the pre-fix accounting only
    ///         deducted positions whose received flag had flipped, so a
    ///         below-floor attribution stayed spendable elsewhere).
    function testC2_SameWeiCannotBeAttributedTwice() public {
        _provision(0x61, 32 ether);
        _provision(0x62, 32 ether);
        manager.seedRunway{value: SEED}();
        _stake(32 ether); // position 0
        _stake(32 ether); // position 1
        vm.prank(vaultEoa);
        manager.requestExit(0);
        vm.prank(vaultEoa);
        manager.requestExit(1);

        // ONE 32 ETH sweep lands (for one of the two exits).
        _deliver(32 ether);
        // Attribute 20 ETH of it to position 0 — a partial attribution,
        // below its 90% completion floor, so nothing flips.
        _reconcile(0, 20 ether);
        assertFalse(manager.exitReady(0));
        assertEq(manager.unattributedBalance(), 12 ether); // 32 − 20, immediately

        // Attributing the same wei again — to the other position — fails:
        // only 12 ETH remains unattributed.
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.ReconcileExceedsUnattributed.selector);
        manager.reconcileArrival(1, 20 ether);
        // The genuinely remaining 12 ETH can still be attributed.
        _reconcile(1, 12 ether);
        assertEq(manager.unattributedBalance(), 0);
        // And nothing further can be squeezed out of the same balance.
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.ReconcileExceedsUnattributed.selector);
        manager.reconcileArrival(0, 1 wei);
    }

    /// @notice A stranger cannot reconcile at all (the fabrication path):
    ///         attribution decides what counts as received, so it is
    ///         bound to the vault / the manager's owner.
    function testC2_StrangerCannotReconcile() public {
        _provision(0x63, 32 ether);
        manager.seedRunway{value: SEED}();
        _stake(32 ether);
        vm.prank(vaultEoa);
        manager.requestExit(0);
        _deliver(32 ether);
        vm.prank(stranger);
        vm.expectRevert(SsvStakingManager.OnlyVaultOrOwner.selector);
        manager.reconcileArrival(0, 32 ether);
        assertFalse(manager.exitReady(0)); // nothing was fabricated
    }

    // ------------------------------------------------------------ H-10

    /// @notice A genuinely zero-proceeds exit (total slash: the sweep is
    ///         0 wei) can be attested and completed — the pre-fix
    ///         `exitProceeds > 0` requirement left it uncompletable
    ///         forever. The same attestation also writes off a harvest
    ///         marker left in flight by a short/zero beacon delivery,
    ///         which otherwise blocked completion permanently.
    function testH10_ZeroProceedsExitCompletes() public {
        _provision(0x64, 64 ether);
        manager.seedRunway{value: SEED}();
        _stake(64 ether);
        // A harvest goes in flight and its delivery never lands (zero).
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
        vm.prank(vaultEoa);
        manager.requestExit(0);
        // NOTHING arrives — no harvest, no exit sweep.
        vm.prank(vaultEoa);
        manager.acceptShortExit(0); // vault attests: nothing more is coming
        assertTrue(manager.exitReady(0));
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 0);
        assertEq(rewardsPaid, 0);
        (,, IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Completed));
    }

    /// @notice A reverting SSV views contract must not brick exit
    ///         completion: the in-flow runway top-up and the post-removal
    ///         snapshot sync both read the views, and both are now
    ///         failure-swallowing inside settlement flows.
    function testH10_ViewsRevertCannotBlockExitCompletion() public {
        ToggleViews views = new ToggleViews(ssv);
        SsvStakingManager m = new SsvStakingManager();
        m.configure(
            address(ssv), address(views), address(beaconDeposit), address(precompile), _ops(), 35 days, RUNWAY_BLOCKS
        );
        m.setVault(vaultEoa);
        m.provisionValidator(_pk(0x65), bytes("shares"), _sig(0x65), 32 ether);
        m.seedRunway{value: SEED}();
        vm.prank(vaultEoa);
        m.stake{value: 32 ether}(32 ether);
        vm.prank(vaultEoa);
        m.requestExit(0);
        (bool ok,) = address(m).call{value: 32 ether}("");
        require(ok);
        vm.prank(vaultEoa);
        m.reconcileArrival(0, 32 ether);
        assertTrue(m.exitReady(0));

        // The views contract goes down. Completion must still pay.
        views.setRevertBalance(true);
        uint256 before = vaultEoa.balance;
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = m.completeExit(0);
        assertEq(principalPaid, 32 ether);
        assertEq(rewardsPaid, 0);
        assertEq(vaultEoa.balance - before, 32 ether);
        (,, IStakingManager.PositionState st,) = m.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Completed));
    }

    // ------------------------------------------------- deployer (Cash 5 H1)

    /// @notice Vaults can only be created through the factory: a direct
    ///         `deployVault` call on the deployer — by anyone but the
    ///         factory that deployed it — reverts.
    function testDeployer_OnlyFactoryCanDeployVaults() public {
        MockSwapAdapter adapter = new MockSwapAdapter();
        PristineFactory factory = makeSsvFactory(feeRecipient, adapter);
        VaultDeployer deployer = factory.deployer();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(VaultDeployer.NotFactory.selector, stranger));
        deployer.deployVault(borrower, feeRecipient, stranger, adapter, 7 days);

        // The test contract is not the factory either.
        vm.expectRevert(abi.encodeWithSelector(VaultDeployer.NotFactory.selector, address(this)));
        deployer.deployVault(borrower, feeRecipient, address(this), adapter, 7 days);

        // The factory path still works.
        address v = factory.createVault(borrower, 7 days);
        assertTrue(v != address(0));
    }

    // ------------------------------------------------------------ H-1

    function _makePermitVault(WfPermitToken token) internal returns (PristineVault vault) {
        StakingManager mgr = new StakingManager(300, 7 days);
        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(token), 5e26);
        token.mint(address(adapter), 100_000_000e6);
        vault = new PristineVault(borrower, feeRecipient, address(this), adapter, IStakingManager(address(mgr)));
        mgr.setVault(address(vault));
        vault.setAllowedToken(address(token), true);
    }

    function _permitDigest(WfPermitToken token, address owner_, address spender, uint256 value, uint256 deadline, uint256 nonce)
        internal
        view
        returns (bytes32)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner_,
                spender,
                value,
                nonce,
                deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
    }

    /// @notice A permit signed for a SMALLER amount cannot fund a bigger
    ///         offer — even when the funder also carries a standing
    ///         allowance that would have covered the pull (the permit was
    ///         signed for some other offer/purpose; it does not choose
    ///         these terms).
    function testH1_PermitForSmallerAmountCannotFundBiggerOffer() public {
        WfPermitToken token = new WfPermitToken();
        PristineVault vault = _makePermitVault(token);
        (address funder, uint256 funderKey) = makeAddrAndKey("wfFunder");
        token.mint(funder, 30_000e6);
        // Standing allowance that WOULD cover the funding on its own.
        vm.prank(funder);
        token.approve(address(vault), 30_000e6);

        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(token), 30_000e6, 0, 0, block.timestamp + 30 days);

        // A perfectly valid permit — for 10,000, not for this 30,000 offer.
        uint256 deadline = block.timestamp + 1 days;
        bytes32 digest = _permitDigest(token, funder, address(vault), 10_000e6, deadline, 0);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(funderKey, digest);
        vm.expectRevert(PristineVault.PermitFailed.selector);
        vault.fundOfferWithPermits(
            offerId, funder, PristineVault.PermitArgs({value: 10_000e6, deadline: deadline, v: v, r: r, s: s})
        );
        // Nothing funded; the offer is still open.
        assertEq(token.balanceOf(funder), 30_000e6);

        // Control: a permit for the full principal funds, and the pull
        // provably consumes the permit's allowance.
        bytes32 digest2 = _permitDigest(token, funder, address(vault), 30_000e6, deadline, 0);
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(funderKey, digest2);
        uint256 loanId = vault.fundOfferWithPermits(
            offerId, funder, PristineVault.PermitArgs({value: 30_000e6, deadline: deadline, v: v2, r: r2, s: s2})
        );
        assertEq(vault.debtOf(loanId), 30_000e6);
        assertEq(token.allowance(funder, address(vault)), 0); // fully consumed by THIS funding
    }

    /// @notice A token whose `permit` never reverts but does nothing can
    ///         no longer "verify" a garbage permit against a standing
    ///         allowance: the permit must provably take effect (allowance
    ///         == permit value after the call).
    function testH1_NoOpPermitCannotRideStandingAllowance() public {
        NoOpPermitToken token = new NoOpPermitToken();
        StakingManager mgr = new StakingManager(300, 7 days);
        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(token), 5e26);
        token.mint(address(adapter), 100_000_000e6);
        PristineVault vault = new PristineVault(borrower, feeRecipient, address(this), adapter, IStakingManager(address(mgr)));
        mgr.setVault(address(vault));
        vault.setAllowedToken(address(token), true);

        address funder = lender;
        token.mint(funder, 30_000e6);
        // Standing allowance is TWICE the permit value: if the no-op
        // permit "passed", the pull would ride on this allowance.
        vm.prank(funder);
        token.approve(address(vault), 60_000e6);

        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(token), 30_000e6, 0, 0, block.timestamp + 30 days);

        // A third-party relayer presents a garbage-signature permit.
        vm.prank(stranger);
        vm.expectRevert(PristineVault.PermitFailed.selector);
        vault.fundOfferWithPermits(
            offerId,
            funder,
            PristineVault.PermitArgs({value: 30_000e6, deadline: block.timestamp + 1 days, v: 0, r: bytes32(0), s: bytes32(0)})
        );
        assertEq(token.balanceOf(funder), 30_000e6); // nothing moved
    }

    // ------------------------------------------------------------ H-3

    /// @notice The zero-recovery gate measures the CALLER LEG's own
    ///         receipt. The surrendering holder also holds the senior
    ///         claim in the same token: the waterfall pays their senior
    ///         leg in full, but the price steps after that swap and the
    ///         caller's own leg buys exactly zero. Pre-fix, the holder's
    ///         wallet delta (positive, from the senior leg) passed the
    ///         gate and the surrender settled terminally; now the whole
    ///         surrender reverts and nothing settles.
    function testH3_GateMeasuresCallerLegNotWalletDelta() public {
        TestToken token = new TestToken("WF Test USD", "wfUSD", 6);
        // 1 unit = 1e9 wei before the first swap; 1e22 wei after it.
        StepPricedAdapter adapter = new StepPricedAdapter(1e27, 1e40);
        token.mint(address(adapter), 100_000_000e6);
        StakingManager mgr = new StakingManager(300, 7 days);
        PristineVault vault = new PristineVault(borrower, feeRecipient, address(this), adapter, IStakingManager(address(mgr)));
        mgr.setVault(address(vault));
        vault.setAllowedToken(address(token), true);

        // Collateral: 15 ETH (below the staking tranche, stays liquid).
        vm.deal(borrower, 100 ether);
        vm.prank(borrower);
        vault.deposit{value: 15 ether}();
        assertEq(vault.liquidEth(), 15 ether);

        // The same holder funds BOTH claims in the same token: senior
        // first (priority 1), then the claim they will surrender.
        address holder = lender;
        token.mint(holder, 20_000e6);
        vm.prank(holder);
        token.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        uint256 seniorOffer = vault.proposeOffer(address(token), 10_000e6, 0, 0, block.timestamp + 30 days);
        vm.prank(holder);
        uint256 seniorLoan = vault.fundOffer(seniorOffer);
        vm.prank(borrower);
        uint256 callerOffer = vault.proposeOffer(address(token), 10_000e6, 0, 0, block.timestamp + 30 days);
        vm.prank(holder);
        uint256 callerLoan = vault.fundOffer(callerOffer);
        assertEq(token.balanceOf(holder), 0);

        // Surrender the junior claim. Projection (pre-swap prices): the
        // senior leg costs 10 ETH, leaving 5 ETH that would buy the
        // caller 5,000 units — the surrender is allowed to proceed. In
        // execution the senior swap steps the price to 1e22 wei/unit, so
        // the caller's remaining 5 ETH buys exactly 0 units.
        vm.prank(holder);
        vm.expectRevert(PristineVault.SurrenderRecoversNothing.selector);
        vault.safeTransferFrom(holder, address(vault), callerLoan + 1, "");

        // NOTHING settled: both claims still Active, both NFTs back with
        // the holder, collateral and balances untouched, no shortfall.
        assertEq(_statusOf(vault, seniorLoan), uint256(PristineVault.LoanStatus.Active));
        assertEq(_statusOf(vault, callerLoan), uint256(PristineVault.LoanStatus.Active));
        assertEq(vault.holderOf(seniorLoan), holder);
        assertEq(vault.holderOf(callerLoan), holder);
        assertEq(vault.liquidEth(), 15 ether);
        assertEq(token.balanceOf(holder), 0);
        assertEq(vault.totalShortfall(), 0);
    }
}
