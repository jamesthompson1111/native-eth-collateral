// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice Mock agent-controlled smart wallet: an agent EOA owns it and drives
///         it through `execute`. It receives ETH and ERC-721s, and validates
///         signatures ERC-1271-style for protocols that ask (Pristine itself
///         asks for none — authorization is on-chain state only).
contract MockAgentWallet {
    address public owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function execute(address target, uint256 value, bytes calldata data) external returns (bytes memory ret) {
        require(msg.sender == owner, "wallet: only agent");
        bool ok;
        (ok, ret) = target.call{value: value}(data);
        require(ok, "wallet: execution failed");
    }

    /// @notice ERC-1271: valid iff the signature is the owner agent's over `hash`.
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(hash, signature);
        if (err == ECDSA.RecoverError.NoError && recovered == owner) return 0x1626ba7e;
        return 0xffffffff;
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    receive() external payable {}
}

/// @notice Permit-capable loan currency (EIP-2612) for the single-transaction
///         acceptance test.
contract TestTokenPermit is ERC20, ERC20Permit {
    uint8 private immutable _dec;

    constructor(string memory name_, string memory symbol_, uint8 decimals_)
        ERC20(name_, symbol_)
        ERC20Permit(name_)
    {
        _dec = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Agent-wallet compatibility tests: no EOA assumptions anywhere.
///         A contract wallet acts as lender AND as borrower end-to-end, and
///         funding completes in a single transaction via EIP-2612 permits.
contract PristineAgentsTest is Test, SsvFactoryFixture {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);

    TestToken internal usdc;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26);
        usdc.mint(address(adapter), 100_000_000e6);
        factory = makeSsvFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
    }

    function makeVault(address borrower_) internal returns (PristineVault vault) {
        address v = factory.createVault(borrower_, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
    }

    // ------------------------------------------------------------------ tests

    function testAgentWalletAsLenderEndToEnd() public {
        address agent = makeAddr("agent");
        MockAgentWallet wallet = new MockAgentWallet(agent);
        PristineVault vault = makeVault(borrower);

        // The BORROWER posts the terms (borrower-set terms, Jim's rule);
        // the wallet's only action is FUNDING them, driven by its agent EOA.
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), 50_000e6, 0, 0, block.timestamp + 30 days);
        usdc.mint(address(wallet), 50_000e6);
        vm.prank(agent);
        wallet.execute(address(usdc), 0, abi.encodeCall(usdc.approve, (address(vault), type(uint256).max)));

        // Funding needs nothing from the borrower (the origination fee is
        // netted out of the funding itself); the wallet funds the offer and
        // the claim NFT is minted to the WALLET, a contract — no EOA
        // anywhere in the funding chain.
        vm.prank(agent);
        bytes memory ret = wallet.execute(address(vault), 0, abi.encodeCall(PristineVault.fundOffer, (offerId)));
        uint256 loanId = abi.decode(ret, (uint256));
        assertEq(vault.holderOf(loanId), address(wallet));
        // Netted funding: the borrower received 50_000e6 − 250e6 fee and
        // the fee recipient holds the 250e6 — the borrower paid nothing
        // separately and granted no allowance.
        assertEq(usdc.balanceOf(borrower), 49_750e6);
        assertEq(usdc.balanceOf(feeRecipient), 250e6);

        // The wallet safe-transfers the claim to an EOA lender: the receiver
        // check passes for plain transfers and the claim moves WHOLE — no
        // slice is taken (the transfer haircut was cut, Dec 27, 2026).
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(agent);
        wallet.execute(
            address(vault),
            0,
            abi.encodeWithSignature("safeTransferFrom(address,address,uint256,bytes)", address(wallet), lenderA, tid, bytes(""))
        );
        assertEq(vault.holderOf(loanId), lenderA);
        assertEq(vault.debtOf(loanId), 50_000e6);
        assertEq(vault.loanCount(), 1); // nothing minted to the fee recipient

        // And a repayment now pays the EOA holder. (The borrower's
        // approval here is for the REPAYMENT pull — funding needed none.)
        usdc.mint(borrower, 100_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_000e6);
        assertEq(usdc.balanceOf(lenderA), 10_000e6);
    }

    function testAgentWalletAsBorrowerEndToEnd() public {
        address agent = makeAddr("agentB");
        MockAgentWallet wallet = new MockAgentWallet(agent);
        PristineVault vault = makeVault(address(wallet));

        // Deposit collateral through the wallet.
        vm.deal(address(wallet), 50 ether);
        vm.prank(agent);
        wallet.execute(address(vault), 10 ether, abi.encodeCall(PristineVault.deposit, ()));
        assertEq(vault.liquidEth(), 10 ether);

        // The wallet (the borrower) POSTS its terms via execute; an EOA
        // lender funds them unchanged; the wallet later repays. The
        // origination fee is netted out of the funding, so the wallet
        // needs no fee funds at funding — the approval below is for the
        // later REPAYMENT pull only.
        vm.prank(agent);
        wallet.execute(address(usdc), 0, abi.encodeCall(usdc.approve, (address(vault), type(uint256).max)));
        vm.prank(agent);
        bytes memory ret = wallet.execute(
            address(vault),
            0,
            abi.encodeCall(PristineVault.proposeOffer, (address(usdc), 20_000e6, uint256(0), uint256(0), block.timestamp + 30 days))
        );
        uint256 offerId = abi.decode(ret, (uint256));

        usdc.mint(lenderA, 20_000e6);
        vm.prank(lenderA);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(lenderA);
        uint256 loanId = vault.fundOffer(offerId);
        assertEq(vault.debtOf(loanId), 20_000e6);
        assertEq(vault.holderOf(loanId), lenderA);
        assertEq(usdc.balanceOf(address(wallet)), 19_900e6); // proceeds net of the 100e6 origination fee

        usdc.mint(address(wallet), 20_000e6);
        vm.prank(agent);
        wallet.execute(address(vault), 0, abi.encodeCall(PristineVault.repayDirect, (loanId, 20_000e6)));
        assertEq(vault.debtOf(loanId), 0);
        assertEq(usdc.balanceOf(lenderA), 20_000e6);
    }

    function testPermitFundingSingleTransaction() public {
        TestTokenPermit pusd = new TestTokenPermit("Pristine Permit USDC", "pUSDC", 6);
        adapter.setRate(address(pusd), 5e26);
        pusd.mint(address(adapter), 100_000_000e6);

        (address lender, uint256 lenderKey) = makeAddrAndKey("permitLender");
        uint256 borrowerKey = 0xB0B5;
        address borrowerFromKey = vm.addr(borrowerKey);
        address v = factory.createVault(borrowerFromKey, 7 days);
        PristineVault vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(pusd), true);

        pusd.mint(lender, 30_000e6);
        // The borrower posts the terms; the lender only funds them.
        vm.prank(borrowerFromKey);
        uint256 offerId = vault.proposeOffer(address(pusd), 30_000e6, 0, 0, block.timestamp + 30 days);

        uint256 deadline = block.timestamp + 1 days;
        // Funder permit: allowance for the full disbursement. There is NO
        // borrower permit leg anymore — the origination fee is netted out
        // of the funding itself, so the borrower signs nothing.
        bytes32 lenderDigest = _permitDigest(pusd, lender, address(vault), 30_000e6, deadline);
        (uint8 lv, bytes32 lr, bytes32 ls) = vm.sign(lenderKey, lenderDigest);

        // NO approve() was ever called on this token. One transaction funds all.
        uint256 loanId = vault.fundOfferWithPermits(
            offerId,
            lender,
            PristineVault.PermitArgs({value: 30_000e6, deadline: deadline, v: lv, r: lr, s: ls})
        );
        assertEq(vault.debtOf(loanId), 30_000e6);
        assertEq(vault.holderOf(loanId), lender);
        // The lender disbursed exactly 30_000e6; the 150e6 origination fee
        // was netted out of the funding on its way through the vault, so
        // the borrower received 29_850e6 and the recipient holds the fee.
        // The borrower never held a balance, signed a permit, or granted
        // an allowance for any of it.
        assertEq(pusd.balanceOf(borrowerFromKey), 29_850e6);
        assertEq(pusd.balanceOf(feeRecipient), 150e6);
        assertEq(pusd.balanceOf(lender), 0);
        assertEq(pusd.allowance(borrowerFromKey, address(vault)), 0);
    }

    function _permitDigest(TestTokenPermit token, address owner_, address spender, uint256 value, uint256 deadline)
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
                token.nonces(owner_),
                deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
    }

    function testERC1271MockValidatesAgentSignature() public {
        (address agent, uint256 agentKey) = makeAddrAndKey("agent1271");
        MockAgentWallet wallet = new MockAgentWallet(agent);
        bytes32 hash = keccak256("pristine");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(agentKey, hash);
        bytes memory sig = abi.encodePacked(r, s, v);
        assertEq(wallet.isValidSignature(hash, sig), bytes4(0x1626ba7e));
        // A signature from anyone else is rejected.
        (, uint256 otherKey) = makeAddrAndKey("intruder");
        (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(otherKey, hash);
        assertEq(wallet.isValidSignature(hash, abi.encodePacked(r2, s2, v2)), bytes4(0xffffffff));
    }
}
