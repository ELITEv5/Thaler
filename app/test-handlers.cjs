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
const tagRe=/<(div|button|input|p|span|b|svg|u|i|em)\b([^>]*?)(\/?)>/g;
let m;
while((m=tagRe.exec(markup))){
  const raw=m[2], a={tag:m[1], data:{}};
  let k;
  const attrRe=/([a-zA-Z-]+)="([^"]*)"/g;
  while((k=attrRe.exec(raw))){
    if(k[1].startsWith("data-")) a.data[k[1].slice(5).replace(/-(\w)/g,(_,c)=>c.toUpperCase())]=k[2];
    else a[k[1]]=k[2];
  }
  const el=mkEl(a);
  el.__pos=m.index;                      // where the open tag starts
  el.__end=tagRe.lastIndex;              // where it ends
  el.__void=(m[3]==="/")||m[1]==="input";
  els.push(el);
}
/** Character offset of an element's matching close tag, so descendant
 *  selectors can be answered by containment rather than by guessing a window
 *  of four siblings -- which returned nothing for "#safety button" and so
 *  left the page's own ratio-selector wiring untested. */
function closeOf(el){
  if(el.__void) return el.__end;
  const open=new RegExp("<"+el.attrs.tag+"\\b","g");
  const close=new RegExp("</"+el.attrs.tag+">","g");
  open.lastIndex=el.__end; close.lastIndex=el.__end;
  let depth=1, oi=open.exec(markup), ci=close.exec(markup);
  while(ci){
    if(oi && oi.index<ci.index){ depth++; oi=open.exec(markup); continue; }
    depth--; if(depth===0) return ci.index;
    ci=close.exec(markup);
  }
  return markup.length;
}
for(const el of els) el.__close=closeOf(el);
function match(el,sel){
  sel=sel.trim();
  // Only a BARE "#id" is an id lookup. "#safety button" starts with "#" too,
  // and taking this branch for it compared "safety button" against ids,
  // matched nothing, and silently left the page's ratio-selector wiring
  // untested.
  if(sel.startsWith("#") && !/\s/.test(sel)) return el.attrs.id===sel.slice(1);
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
    return el.attrs.tag===mm[2] && el.__pos>parent.__end && el.__pos<parent.__close;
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

 console.log("\nALREADY COLLATERALISED -- borrowing must not demand a fresh deposit");
 // A vault holding PLS with no debt had no route to borrow at all: Borrow
 // required a new deposit and no mint-only path existed anywhere in the UI.
 {
  const col=2000000n*U;
  STATE.vaultInfo=()=>[col,0n,(1n<<255n),0n,0n,0n,false];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[PRICE,true];
  STATE.maxMint=()=>6n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  const bt=document.querySelectorAll("[role=tab]").find(b=>b.dataset.t==="borrow");
  if(bt&&bt.onclick) bt.onclick();
  // At 200% the 2,000,000 PLS covers only 4.99 THLR, UNDER the 5 THLR
  // minimum debt -- so the position cannot be opened at that ratio at all.
  // At 155% it covers 6.44, so select that and ask for 6.
  const s155=document.querySelectorAll("#safety button").find(b=>b.dataset.r==="155");
  if(s155&&s155.onclick) s155.onclick();
  await tick();
  $("#i-thlr").value="6";
  if($("#i-thlr").oninput) $("#i-thlr").oninput();
  await tick();
  T("required deposit is zero", $("#i-pls").value==="0", `box="${$("#i-pls").value}"`);
  T("the hint explains the locked collateral", /already have/.test($("#haveHint").textContent||""),
    ($("#haveHint").textContent||"").slice(0,70));
  CALLS.length=0;
  if($("#go").onclick) await $("#go").onclick();
  await tick();
  const mintCall=CALLS.find(c=>c.m==="mint"&&c.phase==="sim");
  const depCall=CALLS.find(c=>/deposit/i.test(c.m)&&c.phase==="sim");
  T("mint() is called with the asked amount", !!mintCall && mintCall.args[0]===6n*U, mintCall?`amount=${formatUnits(mintCall.args[0],18)}`:"");
  T("no deposit transaction is sent", !depCall);
 }

 console.log("\nMIN_DEBT AFTER SHARE ROUNDING -- exactly 5 THLR is rejected");
 // ThalerVault stores debt as shares and _sharesForDebt floors, so once the
 // index exceeds 1.0 a mint of exactly MIN_DEBT realises one wei short.
 // Verified on-chain: mint(5e18) reverts DebtBelowMinimum, mint(5e18+1) does
 // not. An interface printing "minimum 5 THLR" walks users into that.
 {
  const col=2000000n*U;
  const IDX=1000002368721461187n;              // the live index when measured
  STATE.vaultInfo=()=>[col,0n,(1n<<255n),0n,0n,0n,false];
  STATE.debtIndex=()=>IDX;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  const bt=document.querySelectorAll("[role=tab]").find(b=>b.dataset.t==="borrow");
  if(bt&&bt.onclick) bt.onclick();
  const s155=document.querySelectorAll("#safety button").find(b=>b.dataset.r==="155");
  if(s155&&s155.onclick) s155.onclick();
  $("#i-thlr").value="5";
  if($("#i-thlr").oninput) $("#i-thlr").oninput();
  await tick();
  const box=$("#preview").innerHTML||"";
  T("exactly 5 THLR is flagged before sending", /lands one wei short/.test(box),
    box.replace(/<[^>]+>/g,"").slice(-96));
  const sug=/Borrow <b>([0-9.]+)<\/b>/.exec(box);
  T("a typeable alternative is offered", !!sug, sug?sug[1]:"");
  if(sug){
   const amt=parseUnits(sug[1],18);
   const shares=(amt*U)/IDX, realized=(shares*IDX)/U;
   T("the suggestion actually clears MIN_DEBT", realized>=5n*U,
     `realized=${formatUnits(realized,18)}`);
   T("the suggestion is short enough to type", sug[1].split(".")[1].length<=6);
  }
  // and it must NOT fire for a comfortable amount
  $("#i-thlr").value="6";
  if($("#i-thlr").oninput) $("#i-thlr").oninput();
  await tick();
  T("6 THLR is not flagged", !/lands one wei short/.test($("#preview").innerHTML||""));
 }

 console.log("\nTHE BUTTON MUST NAME THE TRANSACTION IT SENDS");
 {
  // already collateralised, no deposit required -> it is a mint, say so
  const col=2000000n*U;
  STATE.vaultInfo=()=>[col,0n,(1n<<255n),0n,0n,0n,false];
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  const bt=document.querySelectorAll("[role=tab]").find(b=>b.dataset.t==="borrow");
  if(bt&&bt.onclick) bt.onclick();
  const s155=document.querySelectorAll("#safety button").find(b=>b.dataset.r==="155");
  if(s155&&s155.onclick) s155.onclick();
  $("#i-thlr").value="6";
  if($("#i-thlr").oninput) $("#i-thlr").oninput();
  await tick();
  const l1=$("#go").textContent;
  T("no deposit -> the button says Borrow, not Deposit", /^Borrow/.test(l1), `"${l1}"`);
  T("the deposit field is relabelled", /No further deposit needed/.test($("#plsLabel").textContent||""));

  // now ask for more than the collateral covers -> a deposit IS required
  $("#i-thlr").value="60";
  if($("#i-thlr").oninput) $("#i-thlr").oninput();
  await tick();
  const l2=$("#go").textContent;
  T("a real deposit -> the button says so", /Add .* & borrow|Deposit & borrow/.test(l2), `"${l2}"`);
 }

 console.log("\n"+(fail?`*** ${fail} FAILURES ***`:"handlers behave correctly"));
 process.exit(fail?1:0);
})();
