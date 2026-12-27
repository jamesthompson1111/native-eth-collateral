// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IEnforcementGuard} from "./PristineVault.sol";

interface IV3Factory { function getPool(address,address,uint24) external view returns(address); }
interface IV3Pool {
    function token0() external view returns(address);
    function token1() external view returns(address);
    function liquidity() external view returns(uint128);
    function observe(uint32[] calldata secondsAgos) external view returns(int56[] memory,uint160[] memory);
}
/// @notice Experimental bounded TWAP safeguard; pool and parameters require independent review.
contract PristineV3Guard is IEnforcementGuard {
    address public immutable weth;
    IV3Factory public immutable factory;
    uint32 public constant WINDOW=1800;
    uint256 constant Q128=1<<128;
    uint256 public constant MAX_DEVIATION_BPS=150;
    mapping(address=>uint128) public minimumLiquidity;
    mapping(address=>uint24) public approvedFee;
    error UnsafePool();
    constructor(address weth_, IV3Factory factory_, address[] memory tokens, uint24[] memory fees, uint128[] memory minima) {
        require(tokens.length==fees.length&&tokens.length==minima.length&&tokens.length!=0);
        weth=weth_;factory=factory_;
        for(uint256 i;i<tokens.length;++i){require(minima[i]>0&&approvedFee[tokens[i]]==0&&fees[i]>0);approvedFee[tokens[i]]=fees[i];minimumLiquidity[tokens[i]]=minima[i];}
    }
    // Fixed point exponentiation, limited range to keep rounding errors bounded. Raw units.
    function ratioX128(int24 tick) public pure returns(uint256 r) {
        if(tick < -400_000 || tick > 400_000) revert UnsafePool();
        uint256 n=uint256(int256(tick<0?-tick:tick)); uint256 b=Q128+Q128/10_000;
        r=Q128;
        while(n>0){if((n&1)!=0)r=Math.mulDiv(r,b,Q128);n>>=1;if(n>0)b=Math.mulDiv(b,b,Q128);}
        if(tick<0)r=Math.mulDiv(Q128,Q128,r);
    }
    function maximumInput(address token,uint24 fee,uint256 output) external view returns(uint256) {
        if(fee==0||fee!=approvedFee[token]||output==0) revert UnsafePool();
        address p=factory.getPool(weth,token,fee);
        if(p.code.length==0) revert UnsafePool();
        IV3Pool pool=IV3Pool(p);
        bool weth0=pool.token0()==weth&&pool.token1()==token;
        if(!weth0&&!(pool.token1()==weth&&pool.token0()==token)) revert UnsafePool();
        uint128 minimum=minimumLiquidity[token];
        if(pool.liquidity()<minimum) revert UnsafePool();
        uint32[] memory times=new uint32[](2);times[0]=WINDOW;times[1]=0;
        (int56[] memory cumulative,uint160[] memory spl)=pool.observe(times);
        uint160 dt=spl[1]-spl[0];
        // Approximate harmonic mean active liquidity for the same historical window.
        if(dt==0 || Math.mulDiv(WINDOW,Q128,dt)<minimum) revert UnsafePool();
        int56 delta=cumulative[1]-cumulative[0]; int56 avg=delta/int56(uint56(WINDOW));
        if(delta<0&&delta%int56(uint56(WINDOW))!=0)--avg;
        if(avg < -400_000 || avg > 400_000) revert UnsafePool();
        uint256 ratio=ratioX128(int24(avg));
        uint256 atTwap=weth0?Math.mulDiv(output,Q128,ratio,Math.Rounding.Ceil):Math.mulDiv(output,ratio,Q128,Math.Rounding.Ceil);
        uint256 withFee=Math.mulDiv(atTwap,1_000_000,1_000_000-fee,Math.Rounding.Ceil);
        return Math.mulDiv(withFee,10_000+MAX_DEVIATION_BPS,10_000,Math.Rounding.Ceil);
    }
}
