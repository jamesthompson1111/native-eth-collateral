// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IWETH,IV3SwapRouter,IEnforcementGuard} from "./PristineVault.sol";
import {IV3Factory,IV3Pool} from "./PristineV3Guard.sol";
contract MockToken is ERC20 {
    uint8 immutable d;
    constructor(string memory name_,string memory symbol_,uint8 d_) ERC20(name_,symbol_) {d=d_;}
    function decimals() public view override returns(uint8){return d;}
    function mint(address to,uint256 a) external {_mint(to,a);}
}
contract MockWETH is ERC20 {
    constructor() ERC20("Test wrapped ether","TWETH"){}
    function deposit() external payable {_mint(msg.sender,msg.value);}
    function withdraw(uint256 a) external {_burn(msg.sender,a);(bool ok,)=msg.sender.call{value:a}("");require(ok);}
}
contract MockRouter is IV3SwapRouter {
    mapping(address=>uint256) public weiPerRaw;
    function setPrice(address t,uint256 p) external {weiPerRaw[t]=p;}
    function exactOutputSingle(ExactOutputSingleParams calldata p) external payable returns(uint256 n) {
        require(block.timestamp<=p.deadline);
        n=p.amountOut*weiPerRaw[p.tokenOut];require(n>0&&n<=p.amountInMaximum);
        IERC20(p.tokenIn).transferFrom(msg.sender,address(this),n);
        MockToken(p.tokenOut).mint(p.recipient,p.amountOut);
    }
}
contract MockGuard is IEnforcementGuard {
    mapping(address=>uint256) public weiPerRaw;
    function setPrice(address t,uint256 p) external {weiPerRaw[t]=p;}
    function maximumInput(address t,uint24,uint256 a) external view returns(uint256){return a*weiPerRaw[t];}
}
contract MockV3Pool is IV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint128 public liquidity;
    int24 public tick;
    uint128 public historicalLiquidity;
    constructor(address a,address b){token0=a;token1=b;}
    function set(int24 t,uint128 l,uint128 h) external {tick=t;liquidity=l;historicalLiquidity=h;}
    function observe(uint32[] calldata a) external view returns(int56[] memory c,uint160[] memory s){
        require(historicalLiquidity>0&&a.length==2);
        c=new int56[](2);s=new uint160[](2);c[1]=int56(tick)*int56(uint56(a[0]));
        s[1]=uint160((uint256(a[0])<<128)/historicalLiquidity);
    }
}
contract MockV3Factory is IV3Factory {
    address public pool;
    function setPool(address p) external {pool=p;}
    function getPool(address,address,uint24) external view returns(address){return pool;}
}
