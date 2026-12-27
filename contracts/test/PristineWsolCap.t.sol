// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Settlement-size cap for wSOL-denominated loans (owner-approved
///         interim policy: cap, don't drop). Ethereum-mainnet wSOL liquidity
///         (~$235K in its largest pool) cannot absorb large waterfall
///         settlements, so origination of wSOL loans is capped. These tests
///         run against the mock adapter and a 9-decimal stand-in token.
contract PristineWsolCapTest is Test {
    address internal borrower = address(0xB0B);
    address internal lender = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);

    TestToken internal usdc; // 6 decimals
    TestToken internal wsol; // 9 decimals stand-in for canonical wSOL
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;
    PristineVault internal vault;

    uint256 internal constant CAP = 100e9; // 100 wSOL in these tests

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        wsol = new TestToken("Pristine Test WSOL", "tWSOL", 9);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26);
        adapter.setRate(address(wsol), 1e26);
        usdc.mint(address(adapter), 100_000_000e6);
        wsol.mint(address(adapter), 10_000_000e9);
        factory = new PristineFactory(feeRecipient, adapter);
        address v = factory.createVault(borrower, 300, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        factory.setVaultToken(payable(v), address(wsol), true);
        vm.deal(borrower, 100_000 ether);
    }

    function _offer(TestToken token, uint256 principal) internal returns (uint256 offerId) {
        token.mint(lender, principal);
        vm.prank(lender);
        token.approve(address(vault), type(uint256).max);
        // The borrower posts the terms; the lender funds them unchanged.
        vm.prank(borrower);
        offerId = vault.proposeOffer(address(token), principal, 500, 0, block.timestamp + 30 days);
    }

    function _fund(uint256 offerId) internal {
        (address token, uint256 principal,,,,,) = vault.offers(offerId);
        uint256 fee = (principal * vault.originationFeeBps() + 9_999) / 10_000;
        if (fee > 0) {
            TestToken(token).mint(borrower, fee);
            vm.prank(borrower);
            TestToken(token).approve(address(vault), type(uint256).max);
        }
        vm.prank(lender);
        vault.fundOffer(offerId);
    }

    function test_WsolCap_DefaultIs250Wsol() public view {
        assertEq(vault.wsolLoanCap(), 250 * 1e9);
        assertEq(vault.wsolToken(), address(0)); // inert until configured
    }

    function test_WsolCap_InertUntilConfigured() public {
        // No cap token configured: even a very large wSOL loan originates.
        uint256 offerId = _offer(wsol, 500_000e9);
        _fund(offerId);
        assertEq(vault.loanCount(), 1);
    }

    function test_WsolCap_BlocksOversizedLoanAtOrigination() public {
        factory.setVaultWsolCap(payable(address(vault)), address(wsol), CAP);
        uint256 offerId = _offer(wsol, CAP + 1);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.WsolCapExceeded.selector));
        // Borrower would pay the fee from own funds; the cap check fires first.
        vm.prank(lender);
        vault.fundOffer(offerId);
        // The offer is untouched by the reverted acceptance.
        (,,,,,, bool open) = vault.offers(offerId);
        assertTrue(open);
        assertEq(vault.loanCount(), 0);
    }

    function test_WsolCap_AllowsLoanAtExactlyCap() public {
        factory.setVaultWsolCap(payable(address(vault)), address(wsol), CAP);
        uint256 offerId = _offer(wsol, CAP);
        _fund(offerId);
        assertEq(vault.loanCount(), 1);
    }

    function test_WsolCap_OtherTokensUnaffected() public {
        factory.setVaultWsolCap(payable(address(vault)), address(wsol), CAP);
        // A USDC loan worth far more than the wSOL cap originates normally.
        uint256 offerId = _offer(usdc, 10_000_000e6);
        _fund(offerId);
        assertEq(vault.loanCount(), 1);
    }

    function test_WsolCap_AdminAdjustableBothWays() public {
        factory.setVaultWsolCap(payable(address(vault)), address(wsol), CAP);
        uint256 offerId = _offer(wsol, 2 * CAP);
        // Raising the cap admits the previously oversized loan.
        factory.setVaultWsolCap(payable(address(vault)), address(wsol), 3 * CAP);
        _fund(offerId);
        assertEq(vault.loanCount(), 1);
        // Lowering it again blocks the next oversized origination.
        factory.setVaultWsolCap(payable(address(vault)), address(wsol), CAP);
        uint256 offerId2 = _offer(wsol, CAP + 1);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.WsolCapExceeded.selector));
        vm.prank(lender);
        vault.fundOffer(offerId2);
    }
}
