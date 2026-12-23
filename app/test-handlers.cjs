/**
 * Drives the REAL handlers from index.html and captures the arguments that
 * reach the contract. This is the only test here that can catch a flag which
 * is set but never read: the previous version grepped for `repayAll ||` and
 * passed because it matched the preview, while act() still shipped
 * `v >= S.debt` and submitted a short repayment.
 *
 * The DOM is built FROM THE MARKUP, so an id the script talks to but the page
 * never renders -- as happened with #pricewarn -- fails here.
 *
 * Run: node app/test-handlers.cjs
 */
const fs=require("fs"), path=require("path");
const src=fs.readFileSync(path.join(__dirname,"index.html"),"utf8");
const markup=src.slice(0,src.indexOf("<script src=")); 
const script=src.slice(src.indexOf("<script>\n(()=>{")+9, src.lastIndexOf("})();")+5);

let fail=0;
const T=(n,c,x="")=>{ if(!c) fail++; console.log((c?"  ok   ":"  FAIL ")+n.padEnd(56)+x); };

/* ── a DOM built from the real markup ─────────────────────────────── */
function mkEl(attrs){
  return {attrs, dataset:attrs.data||{}, value:"", textContent:"", innerHTML:"",
    hidden:false, disabled:false, className:attrs.class||"", style:{},
    onclick:null, oninput:null,
    setAttribute(k,v){ this.attrs[k]=v; }, getAttribute(k){ return this.attrs[k]; },
    addEventListener(){}, focus(){}};
}
const els=[];
const tagRe=/<(div|button|input|p|span|b|svg|u|i|em)\b([^>]*)>/g;
let m;
while((m=tagRe.exec(markup))){
  const raw=m[2], a={tag:m[1], data:{}};
  let k;
  const attrRe=/([a-zA-Z-]+)="([^"]*)"/g;
  while((k=attrRe.exec(raw))){
    if(k[1].startsWith("data-")) a.data[k[1].slice(5).replace(/-(\w)/g,(_,c)=>c.toUpperCase())]=k[2];
    else a[k[1]]=k[2];
  }
  els.push(mkEl(a));
}
function match(el,sel){
  sel=sel.trim();
  if(sel.startsWith("#")) return el.attrs.id===sel.slice(1);
  let mm;
  if((mm=/^\[([a-zA-Z-]+)=([^\]]+)\]$/.exec(sel))){
    const key=mm[1], val=mm[2].replace(/^["']|["']$/g,"");
    if(key.startsWith("data-")) return el.dataset[key.slice(5).replace(/-(\w)/g,(_,c)=>c.toUpperCase())]===val;
    return el.attrs[key]===val;
  }
  if((mm=/^\[([a-zA-Z-]+)\]$/.exec(sel))){
    const key=mm[1];
    if(key.startsWith("data-")) return key.slice(5).replace(/-(\w)/g,(_,c)=>c.toUpperCase()) in el.dataset;
    return key in el.attrs;
  }
  if((mm=/^input\[id\^=([^\]]+)\]$/.exec(sel)))
    return el.attrs.tag==="input" && (el.attrs.id||"").startsWith(mm[1].replace(/["']/g,""));
  if((mm=/^#(\S+)\s+(\w+)$/.exec(sel))){            // "#safety button"
    const parent=els.find(e=>e.attrs.id===mm[1]);
    if(!parent) return false;
    const pi=els.indexOf(parent);
    const i=els.indexOf(el);
    return el.attrs.tag===mm[2] && i>pi && i<=pi+4;
  }
  return false;
}
const document={
  querySelector:s=>els.find(e=>match(e,s))||null,
  querySelectorAll:s=>els.filter(e=>match(e,s)),
};

/* ── an ethers mock that records every contract call ──────────────── */
const U=10n**18n;
function parseUnits(v,d){ const s=String(v); const [a,b=""]=s.split(".");
  return BigInt(a+(b+"0".repeat(d)).slice(0,d)); }
function formatUnits(v,d){ v=BigInt(v); const neg=v<0n; if(neg)v=-v;
  const s=v.toString().padStart(d+1,"0");
  let r=s.slice(0,-d)+"."+s.slice(-d); r=r.replace(/0+$/,"").replace(/\.$/,"");
  return (neg?"-":"")+(r||"0"); }
const CALLS=[];
let STATE={};
function Contract(addr,abi,prov){
  const self={ target:addr,
    getFunction(name){
      return { staticCall:async(...a)=>{ CALLS.push({m:name,args:a,phase:"sim"}); return 0n; },
               send:async(...a)=>{ CALLS.push({m:name,args:a,phase:"send"});
                 return {hash:"0xdead", wait:async()=>({blockNumber:1})}; } };
    }};
  return new Proxy(self,{get(t,k){
    if(k in t) return t[k];
    return async(...a)=>{ CALLS.push({m:String(k),args:a,phase:"read"});
      if(String(k) in STATE){ const v=STATE[String(k)]; return typeof v==="function"?v(...a):v; }
      return 0n; };
  }});
}
const ethers={ Contract, parseUnits, formatUnits,
  JsonRpcProvider:function(){ return {getBalance:async()=>STATE.__native??0n}; },
  BrowserProvider:function(){ return {getSigner:async()=>({getAddress:async()=>STATE.__me})}; } };

const ethereum={ // minimal injected-wallet mock, already on PulseChain
  async request({method}){
    if(method==="eth_requestAccounts") return [STATE.__me];
    if(method==="eth_chainId") return "0x171";
    return null;
  }, on(){} };
global.window={ethers, ethereum, location:{reload(){}}};
global.document=document; global.console=console;
global.setInterval=()=>0; global.setTimeout=(f)=>{ return 0; };
global.E=ethers;

/* ── load the page's real script ──────────────────────────────────── */
const vm=require("vm");
const ctx={window:global.window, document, console, setInterval:()=>0,
  setTimeout:(f)=>0, Promise, BigInt, Number, String, Object, Array, Math, JSON,
  RegExp, Error, parseFloat, parseInt, isFinite};
ctx.globalThis=ctx;
vm.createContext(ctx);

const DEBT   = 5000000123456789000n;   // 5.000000123456789 THLR -- a 7th decimal
const COL    = 2000000n*U;
const PRICE  = 4994865772547n;
const MINDEBT= 5n*U;

STATE={ __me:"0x1111111111111111111111111111111111111111", __native:3000000n*U,
  pokeStatus:()=>[PRICE,0n,60n,false,100n,0n,0n,true],
  totalSupply:()=>DEBT, totalDebt:()=>DEBT, totalCollateral:()=>COL,
  effectiveDebtCeiling:()=>50000n*U, isUXSafe:()=>true, borrowerCount:()=>1n,
  totalStabilityDeposits:()=>0n,
  vaultInfo:()=>[COL,DEBT,200n,0n,0n,0n,true],
  maxMint:()=>100n*U, repayToHealth:()=>0n, balanceOf:()=>10n*U,
  getCompoundedStabilityDeposit:()=>0n, getDepositorCollateralGain:()=>0n,
  allowance:()=>(1n<<200n), approve:()=>({wait:async()=>({})}) };

try{ vm.runInContext(script, ctx); }
catch(e){ console.error("FAIL: page script threw on load:", e.message); process.exit(1); }

const $=s=>document.querySelector(s);
const tick=()=>new Promise(r=>{ let n=0; const p=()=>{ if(++n>40) return r();
  Promise.resolve().then(p); }; p(); });

(async()=>{
 await tick();

 // connect exactly as a user would, so handlers run in their real state
 if($("#connect").onclick) await $("#connect").onclick();
 await tick();
 T("wallet connected", $("#go").disabled===false, $("#msg").innerHTML.slice(0,70));

 console.log("\nELEMENTS THE SCRIPT TALKS TO MUST EXIST IN THE MARKUP");
 for(const id of ["pricewarn","i-repay","i-thlr","i-pls","go","msg","preview","cr","health"])
   T(`#${id} is rendered`, !!$("#"+id));

 console.log("\nREPAY-ALL -- what actually reaches repay()");
 const maxBtn=document.querySelectorAll("[data-max]").find(b=>b.dataset.max==="debt");
 T("the repay Max control exists", !!maxBtn);
 // switch to the repay tab exactly as a user would
 const repayTab=document.querySelectorAll("[role=tab]").find(b=>b.dataset.t==="repay");
 T("the Repay tab exists", !!repayTab);
 if(repayTab&&repayTab.onclick) repayTab.onclick();
 if(maxBtn&&maxBtn.onclick) maxBtn.onclick();
 await tick();
 const shown=$("#i-repay").value;
 T("Max writes a rounded figure short of the debt",
   parseUnits(shown,18)<DEBT, `box="${shown}" debt=${formatUnits(DEBT,18)}`);

 CALLS.length=0;
 if($("#go").onclick) await $("#go").onclick();
 await tick();
 const repayCall=CALLS.find(c=>c.m==="repay"&&c.phase==="sim");
 T("repay() was called", !!repayCall);
 if(repayCall){
   const amt=repayCall.args[0];
   T("amount sent covers the whole debt", amt>=DEBT,
     `sent=${formatUnits(amt,18)} debt=${formatUnits(DEBT,18)}`);
   const remainder = amt>=DEBT ? 0n : DEBT-amt;
   T("no sub-minimum remainder is left", remainder===0n||remainder>=MINDEBT,
     remainder===0n?"(clears it)":`remainder=${formatUnits(remainder,18)}`);
 }

 console.log("\nTYPING CANCELS REPAY-ALL");
 $("#i-repay").value="1";
 if($("#i-repay").oninput) $("#i-repay").oninput();
 CALLS.length=0;
 if($("#go").onclick) await $("#go").onclick();
 await tick();
 const partial=CALLS.find(c=>c.m==="repay"&&c.phase==="sim");
 T("a typed partial repayment is not inflated to the full debt",
   !!partial && partial.args[0]===1n*U, partial?`sent=${formatUnits(partial.args[0],18)}`:"");

 console.log("\nRISK BANNER MUST BE JUDGED AT THE LIQUIDATION PRICE");
 // collateralRatio() is measured at _priceView(). Liquidation is decided at
 // _liquidationPriceView(), which may be SPOT and lower. A banner reading the
 // first number says "safe, N% of room" while a liquidator is already being
 // paid to disagree.
 {
  const col=2000000n*U;
  const debt=(col*PRICE*100n)/(U*124n);          // 124% at the mint price
  const spot=(106n*U*debt)/(col*100n);           // but 106% at spot
  STATE.vaultInfo=()=>[col,debt,124n,0n,0n,0n,true];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[spot,true];     // isSpot = true
  // refresh() is module-private; connect() awaits it, so reconnecting is how
  // the page itself re-reads chain state.
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  const banner=$("#health").innerHTML||"";
  T("banner reports liquidatable, not a safety margin",
    /Liquidatable now/.test(banner), banner.replace(/<[^>]+>/g,"").slice(0,78));
  T("banner does not claim room before liquidation",
    !/can fall|must fall/.test(banner));
 }

 console.log("\nFALLBACK: when isSpot is false the liquidation view uses peekPriceView");
 {
  const col=2000000n*U;
  const debt=(col*PRICE*100n)/(U*124n);
  STATE.vaultInfo=()=>[col,debt,124n,0n,0n,0n,true];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[1n,false];      // a stale number, spot=false
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  const banner=$("#health").innerHTML||"";
  T("the stale non-spot figure is ignored", !/Liquidatable now/.test(banner),
    banner.replace(/<[^>]+>/g,"").slice(0,70));
 }

 console.log("\nREVERSE DIRECTION -- low mint ratio, HEALTHY spot: not liquidatable");
 // Happens when spot rebounds before an oracle update clears a previously
 // armed spot warning. The contract's liquidation view says safe; a banner
 // falling back to collateralRatio said "Liquidatable now".
 {
  const col=2000000n*U;
  const debt=(col*PRICE*100n)/(U*105n);        // 105% at peekPriceView
  const spot=(115n*U*debt)/(col*100n);         // but 115% at an active spot
  STATE.vaultInfo=()=>[col,debt,105n,0n,0n,0n,true];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[spot,true];
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  const b=$("#health").innerHTML||"";
  T("not declared liquidatable", !/Liquidatable now/.test(b),
    b.replace(/<[^>]+>/g,"").slice(0,76));
  T("still flagged below the 150% floor", /150% floor/.test(b));
 }

 console.log("\nBOUNDARY -- exactly 110% is NOT liquidatable");
 // ThalerVault: `if (_ratioAt(...) >= LIQUIDATION_RATIO) revert VaultIsSafe();`
 {
  const col=2000000n*U;
  const debt=(col*PRICE*100n)/(U*110n);        // exactly 110%
  STATE.vaultInfo=()=>[col,debt,110n,0n,0n,0n,true];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[PRICE,true];
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  const b=$("#health").innerHTML||"";
  T("110% exactly is not liquidatable", !/Liquidatable now/.test(b),
    b.replace(/<[^>]+>/g,"").slice(0,76));
 }

 console.log("\nBOUNDARY -- a hair under 110% IS liquidatable");
 {
  const col=2000000n*U;
  const debt=(col*PRICE*100n)/(U*109n);
  STATE.vaultInfo=()=>[col,debt,109n,0n,0n,0n,true];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[PRICE,true];
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  const b=$("#health").innerHTML||"";
  T("109% is liquidatable", /Liquidatable now/.test(b),
    b.replace(/<[^>]+>/g,"").slice(0,76));
 }

 console.log("\n"+(fail?`*** ${fail} FAILURES ***`:"handlers behave correctly"));
 process.exit(fail?1:0);
})();
