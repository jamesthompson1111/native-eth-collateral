// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;
import {PristineVault,IWETH,IV3SwapRouter} from "./PristineVault.sol";
import {PristineV3Guard,IV3Factory} from "./PristineV3Guard.sol";

/// @notice Mainnet-targeted DEVELOPMENT factory, no deployment script or live keys.
contract PristineFactory {
    address public constant WETH=0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant SWAP_ROUTER=0xE592427A0AEce92De3Edee1F18E0157C05861564;
    address public constant V3_FACTORY=0x1F98431c8aD98523631AE4a59f267346ea31F984;
    PristineV3Guard public immutable guard;
    address public immutable feeRecipient;
    address[] private tokens;
    uint24[] private fees;
    event VaultCreated(address indexed borrower,address indexed vault);
    constructor(address feeRecipient_,address[] memory tokens_,uint24[] memory fees_,uint128[] memory minimumLiquidities) {
        require(block.chainid==1&&feeRecipient_!=address(0));
        require(WETH.code.length>0&&SWAP_ROUTER.code.length>0&&V3_FACTORY.code.length>0);
        feeRecipient=feeRecipient_;tokens=tokens_;fees=fees_;
        guard=new PristineV3Guard(WETH,IV3Factory(V3_FACTORY),tokens_,fees_,minimumLiquidities);
    }
    function createVault() external returns(address vault) {
        vault=address(new PristineVault(msg.sender,feeRecipient,IWETH(WETH),IV3SwapRouter(SWAP_ROUTER),guard,tokens,fees));
        emit VaultCreated(msg.sender,vault);
    }
}
