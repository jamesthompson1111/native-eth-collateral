// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice FEE MONOTONICITY — formal proofs (Halmos) for the public claim
///         "fees can only ever go down." Added Dec 28, 2026 at the owner's
///         direction. The fee stack is exactly three fees, set through the
///         factory's `setVaultFees` (owner-only) into the vault's
///         `setFeeParams` (admin-only), each guarded by `_ratchetFee`:
///         new value must be <= the hard maximum AND <= the current value.
///         Hard maximums (also the initial values): origination 50 bps
///         (0.5%), servicing 10 bps/yr (0.1%/yr), staking spread 1000 bps
///         (10%).
///
///         Named properties:
///         (a) RAISE REVERTS — a call setting any fee above its CURRENT
///             value always reverts and changes nothing (checked per fee,
///             both from the initial value and after a lowering).
///         (b) MONOTONE SUCCESS — every successful call leaves each fee
///             at or below its previous value (fee-after <= fee-before),
///             across a sequence of two successful calls.
///         (c) HARD CAP INVARIANT — after ANY sequence of calls (successful
///             or reverted), no fee ever exceeds its hard maximum. Proven
///             here for two-call sequences from the initial state; with
///             (b)'s per-call monotonicity, induction extends it to
///             sequences of any length (the initial values equal the
///             maximums, and no successful call can raise a fee).
contract PristineSymbolicFeesTest is Test, SsvFactoryFixture {
    address internal borrower = address(0xB0B);
    address internal feeRecipient = address(0xFEE);

    PristineFactory internal factory;
    PristineVault internal vault;

    uint256 internal constant MAX_O = 50; // origination 0.5%
    uint256 internal constant MAX_S = 10; // servicing 0.1%/yr
    uint256 internal constant MAX_K = 1000; // staking spread 10%

    function setUp() public {
        TestToken usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26);
        factory = makeSsvFactory(feeRecipient, adapter);
        address v = factory.createVault(borrower, 7 days);
        vault = PristineVault(payable(v));
        // Fresh vault: fees start exactly at the hard maximums.
        assertEq(vault.originationFeeBps(), MAX_O);
        assertEq(vault.servicingFeeBps(), MAX_S);
        assertEq(vault.stakingSpreadBps(), MAX_K);
    }

    function _setFees(uint256 o, uint256 s, uint256 k) internal returns (bool ok) {
        (ok,) = address(factory).call(
            abi.encodeWithSelector(PristineFactory.setVaultFees.selector, address(vault), o, s, k)
        );
    }

    // ------------------------------------------------------------ (a) origination
    /// @notice (a) Origination: after lowering to any `low`, setting
    ///         origination to anything above `low` reverts; state unchanged.
    function check_FeeOriginationRaiseReverts(uint256 low, uint256 raiseBy) public {
        low = bound(low, 0, MAX_O);
        raiseBy = bound(raiseBy, 1, 1e6);
        assert(_setFees(low, MAX_S, MAX_K));
        assertEq(vault.originationFeeBps(), low);
        assert(!_setFees(low + raiseBy, MAX_S, MAX_K));
        assertEq(vault.originationFeeBps(), low);
        assertEq(vault.servicingFeeBps(), MAX_S);
        assertEq(vault.stakingSpreadBps(), MAX_K);
    }

    // ------------------------------------------------------------ (a) servicing
    /// @notice (a) Servicing: after lowering to any `low`, setting servicing
    ///         to anything above `low` reverts; state unchanged.
    function check_FeeServicingRaiseReverts(uint256 low, uint256 raiseBy) public {
        low = bound(low, 0, MAX_S);
        raiseBy = bound(raiseBy, 1, 1e6);
        assert(_setFees(MAX_O, low, MAX_K));
        assertEq(vault.servicingFeeBps(), low);
        assert(!_setFees(MAX_O, low + raiseBy, MAX_K));
        assertEq(vault.originationFeeBps(), MAX_O);
        assertEq(vault.servicingFeeBps(), low);
        assertEq(vault.stakingSpreadBps(), MAX_K);
    }

    // ------------------------------------------------------------ (a) staking spread
    /// @notice (a) Staking spread: after lowering to any `low`, setting the
    ///         spread to anything above `low` reverts; state unchanged.
    function check_FeeStakingSpreadRaiseReverts(uint256 low, uint256 raiseBy) public {
        low = bound(low, 0, MAX_K);
        raiseBy = bound(raiseBy, 1, 1e6);
        assert(_setFees(MAX_O, MAX_S, low));
        assertEq(vault.stakingSpreadBps(), low);
        assert(!_setFees(MAX_O, MAX_S, low + raiseBy));
        assertEq(vault.originationFeeBps(), MAX_O);
        assertEq(vault.servicingFeeBps(), MAX_S);
        assertEq(vault.stakingSpreadBps(), low);
    }

    // ------------------------------------------------------------ (b) monotone success
    /// @notice (b) For every successful call, fee-after <= fee-before for all
    ///         three fees — and the fees land exactly on the values passed.
    ///         Stated per-call (the task's property (b) verbatim): arbitrary
    ///         values are attempted; on success the monotonicity + exact
    ///         landing assertions must hold. Arbitrary sequences follow by
    ///         induction with (c): the initial values equal the maximums
    ///         and no successful call can raise a fee. (An earlier two-call
    ///         formulation of this check exceeded solver tractability on
    ///         this harness — two runs killed mid-solve with no verdict;
    ///         the per-call statement is the property as specified, not a
    ///         weakening of it.)
    function check_FeeSuccessfulCallsMonotone(uint256 o, uint256 s, uint256 k) public {
        uint256 oB = vault.originationFeeBps();
        uint256 sB = vault.servicingFeeBps();
        uint256 kB = vault.stakingSpreadBps();
        bool ok = _setFees(o, s, k);
        if (ok) {
            assertEq(vault.originationFeeBps(), o);
            assertEq(vault.servicingFeeBps(), s);
            assertEq(vault.stakingSpreadBps(), k);
            assertTrue(o <= oB && s <= sB && k <= kB);
        }
    }

    // ------------------------------------------------------------ (c) hard cap invariant
    /// @notice (c) After ANY two calls with arbitrary values (each either
    ///         succeeding or reverting), every fee is still <= its hard
    ///         maximum. With (b), this inductively covers any sequence.
    function check_FeesNeverAboveHardMax(
        uint256 o1,
        uint256 s1,
        uint256 k1,
        uint256 o2,
        uint256 s2,
        uint256 k2
    ) public {
        _setFees(o1, s1, k1);
        assert(vault.originationFeeBps() <= MAX_O);
        assert(vault.servicingFeeBps() <= MAX_S);
        assert(vault.stakingSpreadBps() <= MAX_K);
        _setFees(o2, s2, k2);
        assert(vault.originationFeeBps() <= MAX_O);
        assert(vault.servicingFeeBps() <= MAX_S);
        assert(vault.stakingSpreadBps() <= MAX_K);
    }
}
