(function(root, factory){
  const api=factory();
  if(typeof module==='object' && module.exports) module.exports=api; else root.Native=api;
})(typeof globalThis!=='undefined'?globalThis:this,function(){
'use strict';
const SCALE=1000000, BPS=10000, MAX_LTV=4000, LIQ_LTV=6500;
const MARKETS=[{id:'eth',name:'Ethereum',detail:'Settlement reserve',symbol:'Ξ'},{id:'base',name:'Base',detail:'USD credit',symbol:'B'},{id:'arb',name:'Arbitrum',detail:'Trading margin',symbol:'A'},{id:'rwa',name:'Asset markets',detail:'Tokenized finance',symbol:'R'}];
const usd=(n)=>Math.round(Number(n)*100), eth=(n)=>Math.round(Number(n)*SCALE);
const mulDiv=(a,b,c)=>Number(BigInt(a)*BigInt(b)/BigInt(c));
const valid=(n,max=1000000000)=>Number.isSafeInteger(n)&&n>0&&n<=max;
const clone=s=>JSON.parse(JSON.stringify(s));
const check=(ok,msg)=>{if(!ok)throw new Error(msg)};
const market=id=>MARKETS.find(m=>m.id===id);
function initial(){return {version:1,collateral:25000000,price:250000,stale:false,positions:[{id:1,market:'base',amount:800000,status:'active'},{id:2,market:'arb',amount:450000,status:'active'}],nextId:3,events:[{kind:'Deposit',detail:'25 ETH added to the vault',amount:25000000,unit:'ETH'},{kind:'Settlement',detail:'Base · demo credit opened',amount:800000,unit:'USD'},{kind:'Settlement',detail:'Arbitrum · demo margin opened',amount:450000,unit:'USD'}]}}
function totals(s){const active=s.positions.filter(p=>p.status==='active').reduce((a,p)=>a+p.amount,0),pending=s.positions.filter(p=>p.status==='pending').reduce((a,p)=>a+p.amount,0),committed=active+pending,value=mulDiv(s.collateral,s.price,SCALE),cap=mulDiv(value,MAX_LTV,BPS),threshold=mulDiv(value,LIQ_LTV,BPS);
return {active,pending,committed,value,cap,threshold,available:Math.max(0,cap-committed),ltv:value?committed/value:committed?Infinity:0,activeLtv:value?active/value:active?Infinity:0,health:active?threshold/active:Infinity,liquidationPrice:active?Number((BigInt(active)*BigInt(SCALE)*BigInt(BPS)+BigInt(LIQ_LTV)*BigInt(s.collateral)-1n)/(BigInt(LIQ_LTV)*BigInt(s.collateral))):0,liquidatable:active>0&&active>=threshold,withdrawable:s.price?Math.max(0,s.collateral-Number((BigInt(committed)*BigInt(SCALE)*BigInt(BPS)+BigInt(MAX_LTV)*BigInt(s.price)-1n)/(BigInt(MAX_LTV)*BigInt(s.price)))):0}}
function ready(s){check(!s.stale,'Oracle data is stale. Risk-increasing operations are frozen.');}
function event(s,kind,detail,amount,unit){s.events.push({kind,detail,amount,unit});}
function apply(old,command){const s=clone(old),c=command,t=totals(s);let p;switch(c.type){
case 'deposit':check(valid(c.amount,1000000000)&&s.collateral+c.amount<=1000000000,'Enter a valid ETH amount (vault maximum 1,000 ETH).');s.collateral+=c.amount;event(s,'Deposit','ETH added to vault',c.amount,'ETH');break;
case 'withdraw':ready(s);check(valid(c.amount)&&c.amount<=s.collateral,'Enter an available ETH amount.');check(c.amount<=t.withdrawable,'Withdrawal would exceed the aggregate 40% credit limit.');s.collateral-=c.amount;event(s,'Withdrawal','ETH released from vault',c.amount,'ETH');break;
case 'reserve':ready(s);check(market(c.market),'Select a valid market.');check(valid(c.amount)&&c.amount<=t.available,'Reservation exceeds remaining global credit.');p={id:s.nextId++,market:c.market,amount:c.amount,status:'pending'};s.positions.push(p);event(s,'Reservation',market(p.market).name+' · credit locked globally',p.amount,'USD');break;
case 'settle':ready(s);p=s.positions.find(p=>p.id===c.id&&p.status==='pending');check(p,'Pending reservation not found.');check(t.committed<=t.cap,'Collateral price fell. Restore capacity before settlement.');p.status='active';event(s,'Settlement',market(p.market).name+' · reservation activated',p.amount,'USD');break;
case 'cancel':p=s.positions.find(p=>p.id===c.id&&p.status==='pending');check(p,'Pending reservation not found.');p.status='cancelled';event(s,'Cancellation',market(p.market).name+' · capacity released',p.amount,'USD');break;
case 'repay':p=s.positions.find(p=>p.id===c.id&&p.status==='active');check(p,'Active obligation not found.');check(valid(c.amount)&&c.amount<=p.amount,'Repayment must be no greater than this balance.');p.amount-=c.amount;if(!p.amount)p.status='repaid';event(s,'Repayment',market(p.market).name+' · debt reduced',c.amount,'USD');break;
case 'price':check(valid(c.amount,10000000)&&c.amount>=100,'Enter an ETH price from $1 to $100,000.');s.price=c.amount;event(s,'Price update','Simulated ETH/USD reference price',c.amount,'USD');break;
case 'stale':check(typeof c.value==='boolean','Invalid oracle status.');s.stale=c.value;event(s,'Oracle status',s.stale?'Stale · risk-increasing actions frozen':'Fresh · risk checks enabled',null,null);break;
default:throw new Error('Unknown operation');
}return s;}
function stress(s,pct){const price=Math.max(100,Math.round(s.price*(1+pct/100)));const projected=totals({...s,price});return {...projected,price}}
return {SCALE,BPS,MAX_LTV,LIQ_LTV,MARKETS,usd,eth,initial,totals,apply,stress};
});
