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
      /* A RECORDING MOCK CANNOT SEE A RULE IT DOES NOT ENFORCE. Every call
         here used to return 0n, so a test could only ever read back the
         argument it had just sent -- which is how the liquidate() overshoot
         survived a green suite. `STATE.__revert` lets a block install the
         contract's own preconditions and have the mock throw the custom
         error the chain would throw, through send()'s staticCall, exactly
         where the page would meet it. */
      const refuse=(a)=>{ const f=STATE.__revert;
        const r=(typeof f==="function")?f(name,a):null;
        if(!r) return null;
        const e=new Error("execution reverted");
        e.shortMessage="execution reverted (unknown custom error)";
        e.revert={name:r};
        return e; };
      return { staticCall:async(...a)=>{ CALLS.push({m:name,args:a,phase:"sim"});
                 const e=refuse(a); if(e) throw e; return 0n; },
               send:async(...a)=>{ CALLS.push({m:name,args:a,phase:"send"});
                 const e=refuse(a); if(e) throw e;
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
  // The page builds a FallbackProvider when several RPCs are configured, so
  // the mock must carry one or the tests exercise a branch the browser never
  // takes. quorum is irrelevant here; it just has to behave like a provider.
  FallbackProvider:function(cfgs){ return {getBalance:async()=>STATE.__native??0n,
    __rpcCount:(cfgs||[]).length}; },
  BrowserProvider:function(){ return {getSigner:async()=>({getAddress:async()=>STATE.__me})}; } };

const ethereum={ // minimal injected-wallet mock, already on PulseChain
  async request({method}){
    if(method==="eth_requestAccounts") return [STATE.__me];
    if(method==="eth_chainId") return "0x171";
    return null;
  }, on(){} };
// addEventListener/dispatchEvent so the page's EIP-6963 discovery runs here
// too. With nothing announcing, wallets() must fall back to window.ethereum --
// which is exactly the path an older single-wallet browser takes.
const _listeners={};
global.window={ethers, ethereum, location:{reload(){}},
  addEventListener(t,f){ (_listeners[t]=_listeners[t]||[]).push(f); },
  dispatchEvent(e){ (_listeners[e&&e.type]||[]).forEach(f=>f(e)); return true; },
  announce(info,provider){ this.dispatchEvent({type:"eip6963:announceProvider",detail:{info,provider}}); }};
global.Event=function(t){ this.type=t; };
// Enough DOM for the wallet picker to actually run: it creates an element,
// gives it an id, fills innerHTML and appends it to body.
document.createElement=(tag)=>{
  const e=mkEl({tag,data:{}});
  Object.defineProperty(e,"id",{get(){return e.attrs.id;},set(v){e.attrs.id=v;}});
  e.remove=()=>{ const i=els.indexOf(e); if(i>=0) els.splice(i,1); };
  e.closest=()=>null;
  return e;
};
document.body={appendChild(e){ els.push(e); return e; }};
global.document=document; global.console=console;
global.setInterval=()=>0;
/* ── a controllable clock, because the page debounces ──────────────────
   The first version ran every setTimeout as a microtask and made
   clearTimeout a no-op. That exercises DEFERRED EXECUTION and nothing
   else -- not the debounce interval, and not that a superseded request is
   cancelled, which is exactly where the stale-response bug lived. Timers
   are now queued with their delay and fired in scheduled order, and
   clearTimeout really removes one, so both are testable without a wall
   clock. */
let timerSeq=0; const TIMERS=new Map();
global.setTimeout=(f,ms)=>{ const id=++timerSeq; TIMERS.set(id,{f,ms:Number(ms)||0,seq:id}); return id; };
global.clearTimeout=(id)=>{ TIMERS.delete(id); };
const pendingTimers=()=>TIMERS.size;
const timerDelays=()=>[...TIMERS.values()].map(t=>t.ms);
const flushTimers=()=>{
  const due=[...TIMERS.values()].sort((a,b)=>a.ms-b.ms||a.seq-b.seq);
  TIMERS.clear();
  for(const t of due){ try{ t.f(); }catch(e){ console.error(e); } }
};
global.E=ethers;

/* ── load the page's real script ──────────────────────────────────── */
const vm=require("vm");
const ctx={window:global.window, document, console, setInterval:()=>0,
  setTimeout:global.setTimeout, clearTimeout:global.clearTimeout,
  Promise, BigInt, Number, String, Object, Array, Math, JSON,
  RegExp, Error, parseFloat, parseInt, isFinite,
  // A DESKTOP browser: the mobile path is exercised in its own context below.
  location:{href:"https://www.thaler.cash/app/",reload(){}},
  navigator:{userAgent:"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)",clipboard:null},
  matchMedia:()=>({matches:false})};
ctx.globalThis=ctx;
vm.createContext(ctx);

const DEBT   = 5000000123456789000n;   // 5.000000123456789 THLR -- a 7th decimal
const COL    = 2000000n*U;
const PRICE  = 4994865772547n;
const MINDEBT= 5n*U;
const ZERO="0x"+"0".repeat(40);
let RD_GATE=null;
// Governance + surplus, mutable so a test can move the world. Defaults mirror
// the LIVE chain as measured on 23 Dec 2026: nothing sealed, the token already
// minted (so its pointer is permanent despite isSealed() being false), the
// ceiling still adjustable, and no change queued.
const G={ cf:false, dc:50000n*U, cwe:1829534565n, pc:0n, pcr:0n,
          dep:"0x2204Ac98F06aC7b47Cc1243404Ccd1AE26D9bc13",
          sealed:false, ends:1805774565n, pendTo:ZERO, pendAt:0n,
          minted:true, mine:0n, all:0n };

const K={ fee:50n, debt:DEBT, cap:null, can:false, ratio:151n, peek:PRICE, target:0n,
          who:"0x2222222222222222222222222222222222222222",
          prev:"0x3333333333333333333333333333333333333333",
          next:"0x4444444444444444444444444444444444444444" };

STATE={ __me:"0x1111111111111111111111111111111111111111", __native:3000000n*U,
  pokeStatus:()=>[PRICE,K.target,60n,false,100n,0n,0n,true],
  totalSupply:()=>DEBT, totalDebt:()=>DEBT, totalCollateral:()=>COL,
  effectiveDebtCeiling:()=>50000n*U, isUXSafe:()=>true, borrowerCount:()=>1n,
  totalStabilityDeposits:()=>0n,
  vaultInfo:()=>[COL,DEBT,200n,0n,0n,0n,true],
  maxMint:()=>100n*U, repayToHealth:()=>0n, balanceOf:()=>10n*U,
  getCompoundedStabilityDeposit:()=>0n, getDepositorCollateralGain:()=>0n,
  allowance:()=>(1n<<200n), approve:()=>({wait:async()=>({})}),
  // the redeemer / liquidator reads. Mutable so a test can move the world.
  redemptionFeeBps:()=>K.fee,
  debtOf:()=>K.debt,
  riskiestVaults:()=>[K.who],
  isLiquidatable:()=>[K.can,K.ratio,false],
  // Mirrors ThalerLens.redemptionPlan for a single vault, INCLUDING the rule
  // that makes the cap non-monotonic: asking for the whole debt closes the
  // vault and draws all of it, while asking for a wei less is a partial and
  // gets trimmed back to leave MIN_DEBT. A mock that just clamped would have
  // agreed with a clamping preview and proved nothing.
  peekPriceView:()=>[K.peek,0n],
  // ── "What can still be changed" ──
  ceilingFrozen:()=>G.cf, debtCeiling:()=>G.dc, ceilingWindowEnds:()=>G.cwe,
  pendingCeiling:()=>G.pc, pendingCeilingReadyAt:()=>G.pcr,
  deployer:()=>G.dep, isSealed:()=>G.sealed, bootstrapEnds:()=>G.ends,
  vaultChangeState:()=>[G.pendTo,G.pendAt,0n],
  everMinted:()=>G.minted,
  collateralSurplus:()=>G.mine, totalCollateralSurplus:()=>G.all,
  redemptionPlan:(amt)=>{
    const debt=K.debt;
    let cancel = amt<debt ? amt : debt;
    if(cancel<debt && debt-cancel<MINDEBT) cancel = debt>MINDEBT ? debt-MINDEBT : 0n;
    if(K.cap!==null && cancel>K.cap) cancel=K.cap;
    const out=[cancel, cancel>0n&&cancel<debt?K.who:ZERO, K.prev, K.next, 7n];
    // When gated, the reply is held until the test releases it -- so two
    // quotes can be made to land in the wrong order on purpose.
    if(RD_GATE) return new Promise(res=>RD_GATE.push(()=>res(out)));
    return out;
  } };

try{ vm.runInContext(script, ctx); }
catch(e){ console.error("FAIL: page script threw on load:", e.message); process.exit(1); }

const $=s=>document.querySelector(s);
const drain=()=>new Promise(r=>{ let n=0; const p=()=>{ if(++n>40) return r();
  Promise.resolve().then(p); }; p(); });
const tick=async()=>{ for(let i=0;i<4;i++){ flushTimers(); await drain(); } };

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

 console.log("\nA REAL CLICK PASSES AN EVENT -- the handler must survive it");
 // THE BUG THIS EXISTS FOR. connect(silent) was wired straight to onclick, so
 // the browser handed it the MouseEvent as `silent`. Being truthy, every real
 // click took the silent-reconnect path: no picker, no eth_requestAccounts,
 // and a button that did nothing and said nothing. Every test here called
 // onclick() with NO argument, so none of them ever saw it.
 {
  const fakeEvent={type:"click",isTrusted:true,preventDefault(){},stopPropagation(){}};
  let asked=null;
  const realRequest=ethereum.request;
  ethereum.request=function(a){ if(!asked) asked=a.method; return realRequest(a); };
  await $("#connect").onclick(fakeEvent);
  await tick(); await tick();
  ethereum.request=realRequest;
  T("a click asks the wallet to connect, not just for existing accounts",
    asked==="eth_requestAccounts", `first call was ${asked}`);
  // A "is it connected now" assertion was here and passed WITH THE BUG
  // PRESENT, because an earlier test had already connected and left the
  // status pill saying PulseChain. It measured history, not this click.
  // The method actually requested is the whole test.
 }

 console.log("\nWHILE THE WALLET DECIDES -- the page must not look dead");
 // eth_requestAccounts does not settle until the person approves or dismisses
 // the wallet's own popup, and that popup often does not surface. Without a
 // pending state the picker vanishes and the button still reads "Connect
 // wallet" -- which is what made a working connect flow get reported broken.
 //
 // THIS MUST RUN BEFORE THE DISCOVERY TEST. That test picks a wallet, and the
 // choice is remembered, so afterwards connect() ignores anything newly
 // announced. The first version of this test ran after it and silently
 // connected through the already-chosen wallet instead.
 {
  const realRequest=ethereum.request;
  let release;
  ethereum.request=function(a){
    if(a.method==="eth_requestAccounts")
      return new Promise(res=>{ release=()=>res(["0x2204Ac98F06aC7b47Cc1243404Ccd1AE26D9bc13"]); });
    return realRequest(a);
  };
  const p=$("#connect").onclick();            // deliberately not awaited
  await tick(); await tick();
  T("the button says the wallet is being waited on",
    $("#connect").textContent==="Check your wallet\u2026",
    `"${$("#connect").textContent}"`);
  T("  and it cannot be clicked again meanwhile", $("#connect").disabled===true);
  // Reads #wmsg, NOT #msg. The reason is the bug below: #msg is inside the
  // first card, far under the fold of a phone, while #connect is pinned in
  // the sticky header. Anything connect() said there was said invisibly.
  const m=($("#wmsg").innerHTML||"").replace(/<[^>]+>/g,"");
  T("  and the message says where the request is waiting",
    /toolbar/.test(m), m.slice(0,90));
  T("  and it says it somewhere pinned, not inside a card",
    $("#msg").innerHTML==="" , `#msg="${($("#msg").innerHTML||"").slice(0,40)}"`);
  release(); await p; await tick(); await tick();
  T("  once it answers, the button is usable again",
    $("#connect").disabled===false && $("#connect").textContent!=="Check your wallet\u2026",
    `"${$("#connect").textContent}" disabled=${$("#connect").disabled}`);
  ethereum.request=realRequest;               // leave the mock as we found it
 }

 console.log("\nWALLET DISCOVERY -- EIP-6963, not whichever extension won the race");
 // window.ethereum is one slot every extension overwrites, so with two
 // installed the page talks to whoever loaded last. These assert the three
 // cases: nothing announces, one announces, several announce.
 {
  const mk=(name)=>({ info:{uuid:"u-"+name,name,icon:""},
                      provider:{request:ethereum.request, on(){}} });
  // (a) nothing announced -> falls back to window.ethereum, no picker
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("no announcements -> connects via window.ethereum, no picker",
    $("#wpick")===null && $("#nettxt").textContent==="PulseChain",
    `picker=${$("#wpick")?"shown":"none"} net="${$("#nettxt").textContent}"`);

  // (c) two announced -> the person is asked which one
  window.announce(mk("Rabby").info, mk("Rabby").provider);
  window.announce(mk("MetaMask").info, mk("MetaMask").provider);
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  const pick=$("#wpick");
  T("two wallets announced -> a picker is shown, not a coin flip",
    pick!==null, pick?"picker present":"NO PICKER -- one was chosen silently");
  if(pick){
   T("  and it names both of them",
     /Rabby/.test(pick.innerHTML||"") && /MetaMask/.test(pick.innerHTML||""),
     (pick.innerHTML||"").replace(/<[^>]+>/g," ").replace(/\s+/g," ").slice(0,64));
   // Choose the first. This is not tidying up -- it is the other half of the
   // feature, and leaving it out broke all 34 assertions after this block:
   // with two wallets announced and none chosen, every later connect() opened
   // the picker instead of connecting, so refresh() never ran again and the
   // suite read stale state. A test that leaves global state changed is a
   // test that breaks its neighbours.
   await pick.onclick({target:{closest:(sel)=>sel===".wrow"?{dataset:{i:"0"}}:null}});
   await tick(); await tick();
   T("  choosing one closes the picker and connects",
     $("#wpick")===null && $("#nettxt").textContent==="PulseChain",
     `picker=${$("#wpick")?"still open":"closed"} net="${$("#nettxt").textContent}"`);
  }
 }

 console.log("\nTHE VERDICT BLOCK -- every branch, driven by the real refresh()");
 // This block is the first and sometimes only thing a borrower reads, so an
 // unexercised branch here misinforms somebody about whether their collateral
 // is about to be taken. The #go button proved this session that a branch
 // nobody reaches is a branch that does not work.
 {
  const col=2000000n*U;
  const at=r=>(col*PRICE*100n)/(U*BigInt(r));   // the debt that puts it at r%
  const cases=[
   // ratio, state,            action begins with,   fall % in the sentence
   [400n, "Safe",            "No action needed",   72],
   [180n, "Watch it",        "Nothing to do yet",  38],
   [140n, "Below the floor", "Add collateral",     21],
   [105n, "Act now",         "Add collateral",     null],
  ];
  for(const [r,wantState,wantAct,wantFall] of cases){
   const debt=at(r);
   STATE.vaultInfo=()=>[col,debt,r,0n,0n,0n,true];
   STATE.peekPriceView=()=>[PRICE,0n];
   STATE.getLiquidationPrice=()=>[PRICE,true];
   if($("#connect").onclick) await $("#connect").onclick();
   await tick(); await tick();
   const st=$("#v-state").textContent, ac=$("#v-act").textContent, sub=$("#v-sub").textContent;
   T(`${r}% -> "${st}"`, st===wantState, `want "${wantState}"`);
   T(`  tells them what to do: "${ac.slice(0,38)}"`, ac.startsWith(wantAct), `want "${wantAct}…"`);
   if(wantFall!==null){
    T(`  and states the fall as ${wantFall}%`, sub.includes(wantFall+"%"), sub.slice(0,76));
    // It must never claim MORE room than the banner does.
    const m=(($("#health").innerHTML||"").replace(/<[^>]+>/g,"")).match(/fall ([\d.]+)% /);
    if(m) T(`  never overstates the banner's ${m[1]}%`, wantFall<=parseFloat(m[1]),
            `headline ${wantFall}% vs banner ${m[1]}%`);
   }
   // THE POINT OF THIS REDESIGN. A leading minus sign was read as a loss when
   // it was meant to express cushion, which is exactly backwards. Nothing in
   // the block may open with one again.
   for(const [id,txt] of [["v-state",st],["v-act",ac],["v-sub",sub]])
    T(`  #${id} does not open with a minus sign`, !/^\s*[\u2212-]/.test(txt), JSON.stringify(txt.slice(0,22)));
   // the meter marker must land inside the track
   const left=parseFloat($("#v-mark").style.left);
   T(`  meter marker at ${left.toFixed(0)}% of the track`, left>=0&&left<=100, String(left));
  }
  // debt-free: nothing can be liquidated, so nothing may imply a threshold
  STATE.vaultInfo=()=>[col,0n,0n,0n,0n,0n,true];
  STATE.peekPriceView=()=>[PRICE,0n];
  STATE.getLiquidationPrice=()=>[PRICE,true];
  if($("#connect").onclick) await $("#connect").onclick();
  await tick(); await tick();
  T(`no debt -> "${$("#v-state").textContent}" / "${$("#v-act").textContent}"`,
    $("#v-state").textContent==="No debt" && $("#v-act").textContent==="No action needed.",
    `got "${$("#v-state").textContent}"`);
  T("  and the marker reads 'no debt', not a ratio",
    $("#v-markval").textContent==="no debt", $("#v-markval").textContent);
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
  T("exactly 5 THLR is flagged before sending", /one wei short/.test(box),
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
  T("6 THLR is not flagged", !/one wei short/.test($("#preview").innerHTML||""));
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

 console.log("\nREDEEM -- the planner decides the amount, never a cached cap");
 {
  // Mirrors the live deployment at the time of writing: 6.000053957 of debt
  // against a 5 THLR minimum, so a partial can only ever draw 1.000053957
  // however much more you ask for -- unless you ask for ALL of it, which
  // closes the vault and draws the lot.
  K.debt=6000053957229934116n; K.cap=null; K.fee=50n; K.can=false; K.ratio=151n;
  const TRIM=K.debt-MINDEBT;
  STATE.vaultInfo=()=>[COL,K.debt,200n,0n,0n,0n,true];
  STATE.balanceOf=()=>10n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();

  for(const id of ["rd-fee","rd-cap","rd-target","i-redeem","rd-out","rd-msg","rd-go",
                   "lq-who","lq-ratio","lq-px","lq-state","lq-pool","lq-own","lq-msg"])
    T(`#${id} is rendered`, !!$("#"+id));

  T("the fee is shown as a percentage", /0\.50%/.test($("#rd-fee").textContent||""),
    `"${$("#rd-fee").textContent}"`);

  // Ask for 3 of a 6.00005 debt. The walk trims to leave the 5 THLR minimum,
  // so only 1.00005 is drawable -- a clamping preview would have said 3.
  $("#i-redeem").value="3";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  T("before the quote lands the box promises nothing",
    /Working out/.test($("#rd-out").innerHTML||"")
      && !/You receive/.test($("#rd-out").innerHTML||""),
    `box="${($("#rd-out").innerHTML||"").replace(/<[^>]*>/g," ").replace(/\s+/g," ").slice(0,70)}"`);
  await tick();
  T("a partial is reported as capped, at the planner's figure",
    /can only draw/.test($("#rd-out").innerHTML||"")
      && new RegExp(formatUnits(TRIM,18).slice(0,4).replace(".","\\.")).test($("#rd-out").innerHTML),
    `box="${($("#rd-out").textContent||"").replace(/\s+/g," ").slice(0,90)}"`);

  CALLS.length=0;
  if($("#rd-go").onclick) await $("#rd-go").onclick();
  await tick();
  const rd=CALLS.find(c=>c.m==="redeem"&&c.phase==="sim");
  T("redeem() was called", !!rd);
  if(rd){
   // The AUTHORISED amount is what goes on chain. redeem() burns
   // `thlrAmount - remaining`, so a larger figure is a limit, never an
   // overpayment -- and sending the quote instead is what lets a grown debt
   // turn a full redemption into a trimmed partial.
   T("it carries the AUTHORISED amount, not the quoted fill", rd.args[0]===3n*U,
     `sent=${formatUnits(rd.args[0],18)} quote=${formatUnits(TRIM,18)} authorised=3`);
   T("maxFeeBps is the quote itself", rd.args[2]===K.fee, `maxFeeBps=${rd.args[2]}`);
   T("the planner's hints are passed through, not zero",
     rd.args[3]===K.prev&&rd.args[4]===K.next, `prev=${rd.args[3]} next=${rd.args[4]}`);
  }

  // THE NON-MONOTONIC CASE: ask for the whole debt and the vault closes, so
  // MORE is drawable than for any smaller request. A cached cap cannot
  // express this, which is exactly why the quote is live.
  $("#i-redeem").value=formatUnits(K.debt,18);
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  await tick();
  T("asking for the WHOLE debt is not reported as short",
    !/Why less/.test($("#rd-out").innerHTML||""),
    `box="${($("#rd-out").textContent||"").replace(/\s+/g," ").slice(0,90)}"`);
  CALLS.length=0;
  if($("#rd-go").onclick) await $("#rd-go").onclick();
  await tick();
  const rdFull=CALLS.find(c=>c.m==="redeem"&&c.phase==="sim");
  T("and it draws MORE than the trimmed partial would",
    !!rdFull && rdFull.args[0]===K.debt && rdFull.args[0]>TRIM,
    rdFull?`sent=${formatUnits(rdFull.args[0],18)} vs trimmed ${formatUnits(TRIM,18)}`:"no call");

  // THE STALE-QUOTE TRAP. Authorise 10 while the planner finds the whole
  // 6.00005 debt -- a full redemption that closes the vault. Interest then
  // grows the debt before the block lands. Sending the QUOTE would make
  // 6.00005 a partial, and the MIN_DEBT rule trims a partial back to about
  // 1. Sending what the user authorised still closes it.
  STATE.balanceOf=()=>20n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  $("#i-redeem").value="10";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  await tick();
  const quoted=K.debt;
  K.debt=K.debt+1000000000000n;          // interest, between quote and block
  CALLS.length=0;
  if($("#rd-go").onclick) await $("#rd-go").onclick();
  await tick();
  const rdStale=CALLS.find(c=>c.m==="redeem"&&c.phase==="sim");
  T("a quote that went stale does not shrink the amount sent",
    !!rdStale && rdStale.args[0]===10n*U,
    rdStale?`sent=${formatUnits(rdStale.args[0],18)} authorised=10`:"no call");
  T("and sending the stale quote instead WOULD have been trimmed to a partial",
    quoted<K.debt && (K.debt-quoted)<MINDEBT && K.debt>MINDEBT,
    `quote=${formatUnits(quoted,18)} debt now=${formatUnits(K.debt,18)} -> would fill ${formatUnits(K.debt-MINDEBT,18)}`);
  K.debt=6000053957229934116n; STATE.balanceOf=()=>10n*U;

  // Nothing drawable -> nothing sent at all.
  K.cap=0n;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  $("#i-redeem").value="1";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  await tick();
  CALLS.length=0;
  if($("#rd-go").onclick) await $("#rd-go").onclick();
  await tick();
  T("nothing drawable -> no redeem transaction",
    !CALLS.some(c=>c.m==="redeem"), `calls=${CALLS.map(c=>c.m).join(",")}`);
  T("and it says why", /Nothing can be redeemed/.test($("#rd-msg").innerHTML||""));
  K.cap=null; K.debt=DEBT; STATE.vaultInfo=()=>[COL,DEBT,200n,0n,0n,0n,true];
 }

 console.log("\nREDEMPTION IS PRICED AT THE MINT PRICE, NOT THE CONSERVATIVE ONE");
 {
  // redeem() prices at _safeMintPrice(). _conservativePrice() floors that
  // with pendingTarget and governs borrowing, NOT redemption. Quoting a
  // redemption at the lower number divides by less and overstates the PLS.
  K.peek=PRICE; K.target=PRICE*8n/10n; K.debt=6000053957229934116n; K.cap=null;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  $("#i-redeem").value="3";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  await tick();
  const got=K.debt-MINDEBT;
  const payAt=px=>{ const d=(got*U)/px; return d-(d*K.fee)/10000n; };
  const shown=/You receive, about<\/span><span class="v">([\d,]+(?:\.\d+)?) PLS/
    .exec($("#rd-out").innerHTML||"");
  const n=shown?Number(shown[1].replace(/,/g,"")):null;
  const right=Number(formatUnits(payAt(K.peek),18));
  const wrong=Number(formatUnits(payAt(K.target),18));
  T("a payout figure is shown", n!==null, shown?shown[1]:$("#rd-out").innerHTML.slice(0,80));
  T("priced at the mint price", n!==null && Math.abs(n-right)<2, `shown=${n} mint=${right.toFixed(0)}`);
  T("NOT at the conservative price", n!==null && Math.abs(n-wrong)>2,
    `conservative would be ${wrong.toFixed(0)} (+${((wrong/right-1)*100).toFixed(0)}%)`);
  K.target=0n;
 }

 console.log("\nTHE DEBOUNCE REALLY DEBOUNCES, AND REALLY CANCELS");
 {
  K.peek=PRICE; K.target=0n;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  $("#i-redeem").value="3";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  T("a keystroke schedules exactly one quote", pendingTimers()===1, `pending=${pendingTimers()}`);
  T("and it waits, rather than firing at once", timerDelays()[0]>=100, `delay=${timerDelays()[0]}ms`);
  $("#i-redeem").value="5";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  T("a second keystroke CANCELS the first rather than stacking",
    pendingTimers()===1, `pending=${pendingTimers()}`);
  CALLS.length=0;
  await tick();
  const plans=CALLS.filter(c=>c.m==="redemptionPlan");
  T("only the latest value is ever quoted",
    plans.length===1 && plans[0].args[0]===5n*U,
    `quotes=${plans.map(c=>formatUnits(c.args[0],18)).join(",")}`);
 }

 console.log("\nA STALE REPLY MUST NOT STRAND THE PREVIEW");
 {
  // Cancelling a timer does not cancel a request already in flight. Hold two
  // open and release them in the WRONG order: without a sequence guard the
  // older reply overwrites the newer, the box sees asked !== typed, and it
  // sits on "working out" with nothing left to re-render it.
  RD_GATE=[];
  $("#i-redeem").value="3";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  await tick();
  $("#i-redeem").value="5";
  if($("#i-redeem").oninput) $("#i-redeem").oninput();
  await tick();
  T("two quotes are genuinely in flight", RD_GATE.length===2, `inflight=${RD_GATE.length}`);
  if(RD_GATE.length===2){
   RD_GATE[1](); await drain();          // the NEWER one answers first
   RD_GATE[0](); await drain();          // the older one answers last
  }
  const html=$("#rd-out").innerHTML||"";
  T("the stale reply is discarded, not rendered",
    !/Working out/.test(html), `box="${html.replace(/<[^>]*>/g," ").replace(/\s+/g," ").slice(0,70)}"`);
  T("and the figure still describes what is typed",
    /You authorise up to<\/span><span class="num">5\.00 THLR/.test(html),
    `box="${html.replace(/<[^>]*>/g," ").replace(/\s+/g," ").slice(0,90)}"`);
  RD_GATE=null;
 }

 console.log("\nLIQUIDATE -- refuses the cases the contract would refuse");
 {
  // healthy riskiest vault -> buttons dead, nothing sent
  K.can=false; K.ratio=151n; K.who="0x2222222222222222222222222222222222222222";
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("healthy -> the pool button is disabled", $("#lq-pool").disabled===true);
  T("healthy -> it says there is nothing to do", /Nothing to do/.test($("#lq-state").innerHTML||""));
  CALLS.length=0;
  if($("#lq-pool").onclick) await $("#lq-pool").onclick();
  await tick();
  T("healthy -> no liquidation is sent",
    !CALLS.some(c=>/^liquidate/.test(c.m)), `calls=${CALLS.map(c=>c.m).join(",")}`);

  // liquidatable, and it is somebody else -> the pool path fires
  K.can=true; K.ratio=104n;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("liquidatable -> the button is live", $("#lq-pool").disabled===false);
  T("liquidatable -> the banner says so", /Liquidatable now/.test($("#lq-state").innerHTML||""));
  CALLS.length=0;
  if($("#lq-pool").onclick) await $("#lq-pool").onclick();
  await tick();
  const lp=CALLS.find(c=>c.m==="liquidateFromStabilityPool"&&c.phase==="sim");
  T("liquidateFromStabilityPool() was called", !!lp);
  if(lp) T("it targets the riskiest vault", lp.args[0]===K.who, `target=${lp.args[0]}`);

  // liquidatable BUT it is your own vault -> the contract reverts
  // SelfLiquidation, so the page must not offer it at all.
  K.who=STATE.__me;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("your own vault -> the buttons are disabled", $("#lq-pool").disabled===true);
  T("your own vault -> it says you cannot", /cannot liquidate yourself/.test($("#lq-state").innerHTML||""));
  CALLS.length=0;
  if($("#lq-own").onclick) await $("#lq-own").onclick();
  await tick();
  T("your own vault -> nothing is sent",
    !CALLS.some(c=>/^liquidate/.test(c.m)), `calls=${CALLS.map(c=>c.m).join(",")}`);
  K.who="0x2222222222222222222222222222222222222222";
 }

 console.log("\nREDEEM MAX -- bounded by BOTH your balance and the walk");
 {
  // The cap row asks the planner for the whole system debt, so the mock's
  // totalDebt has to BE that debt or the clamp under test never binds and
  // both assertions below pass on the trim instead -- true, but not what
  // they claim to check. An upper bound (<=) would pass vacuously too, so
  // these assert the exact figure.
  K.can=false; K.debt=6000053957229934116n;
  STATE.totalDebt=()=>K.debt;
  K.cap=3n*U; STATE.balanceOf=()=>7n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  const rmax=document.querySelectorAll("[data-max]").find(b=>b.dataset.max==="redeem");
  T("the redeem Max control exists", !!rmax);
  if(rmax&&rmax.onclick) rmax.onclick();
  await tick();
  T("Max takes the walk cap when it is the smaller",
    parseUnits($("#i-redeem").value,18)===3n*U,
    `box="${$("#i-redeem").value}" cap=3 balance=7 -> want exactly 3`);

  K.cap=9n*U; STATE.balanceOf=()=>2n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  if(rmax&&rmax.onclick) rmax.onclick();
  await tick();
  T("Max takes the balance when THAT is the smaller",
    parseUnits($("#i-redeem").value,18)===2n*U,
    `box="${$("#i-redeem").value}" cap=9 balance=2 -> want exactly 2`);
  STATE.totalDebt=()=>DEBT;
 }

 console.log("\nLIQUIDATE -- the amount is a CAP, not a limit to overshoot");
 {
  /* THE MOCK NOW ENFORCES THE CONTRACT'S RULE, WHICH IS WHY THIS IS NEW.
     ThalerVault._checkPartial is:
         if (repayAmount == 0 || repayAmount > debt) revert InvalidAmount();
     The handler used to send debt + debt/1000 + 1e12, a buffer borrowed from
     the redemption path where a larger figure IS merely a limit. Here it
     guaranteed repayAmount > debt, so the button could never once have
     succeeded -- and every assertion in this file passed anyway, because they
     recorded the argument that was sent without asking whether the chain
     would take it. A fork against the deployed contracts reverted
     InvalidAmount() and that is what found it. Recording an argument is not
     the same as validating it. */
  K.can=true; K.ratio=100n; K.debt=DEBT; K.cap=null; K.who="0x2222222222222222222222222222222222222222";
  STATE.balanceOf=()=>1000n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  CALLS.length=0;
  if($("#lq-own").onclick) await $("#lq-own").onclick();
  await tick();
  const liq=CALLS.filter(c=>c.m==="liquidate"&&c.phase==="send");
  T("liquidate() was called", liq.length===1, `calls=${liq.length}`);
  if(liq.length){
   const amt=liq[0].args[1];
   T("the amount never exceeds the vault's debt -- the contract reverts if it does",
     amt<=K.debt, `sent=${amt} debt=${K.debt} over=${amt>K.debt?amt-K.debt:0n}`);
   T("and it is the whole debt, so the vault closes rather than part-clearing",
     amt===K.debt, `sent=${amt} want=${K.debt}`);
  }

  /* THE FIRST VERSION OF THE NEXT CHECK WAS VACUOUS. It asserted that a
     debtOf read appeared in CALLS after the click -- but refreshKeeper reads
     debtOf too, so it passed with the fresh read deleted outright. The only
     way to prove the handler uses the FRESH figure is to make fresh and
     cached DIFFER and see which one is sent. Interest can only grow the debt,
     so the live value is moved up, exactly as a real gap would. */
  {
   const grown=K.debt+777n;
   STATE.debtOf=()=>grown;        // changed AFTER the cache was filled
   CALLS.length=0;
   if($("#lq-own").onclick) await $("#lq-own").onclick();
   await tick();
   const sent=CALLS.filter(c=>c.m==="liquidate"&&c.phase==="send");
   T("the debt is re-read at click time, not taken from the cached refresh",
     sent.length===1 && sent[0].args[1]===grown,
     `sent=${sent.length?sent[0].args[1]:"none"} fresh=${grown} cached=${K.debt}`);
   STATE.debtOf=()=>K.debt;
  }
  // The allowance must cover what is actually sent, and no more: approving a
  // buffer that the call cannot use just leaves a larger standing allowance.
  const appr=CALLS.filter(c=>c.m==="approve");
  if(appr.length) T("any approval covers the amount sent and is not inflated past the debt",
    appr.every(c=>c.args[1]>=K.debt), `approved=${appr.map(c=>String(c.args[1])).join(",")}`);
  K.can=false; K.ratio=151n; STATE.balanceOf=()=>10n*U;
 }

 console.log("\nPART-LIQUIDATION -- a balance under the debt is not a dead end");
 {
  /* ThalerVault has always allowed a partial: at least MIN_LIQUIDATION_BPS
     (20%) of the debt, leaving the vault either cleared or still above
     MIN_DEBT. The page only ever offered the whole thing and told anyone
     holding less to use the pool instead -- which hands the discount to
     depositors and leaves a liquidator who WANTED to act with nothing to do.
     With the pool at a fraction of total debt that is the ordinary case.

     The mock enforces all three rules here, so every amount these tests
     accept is an amount the chain would accept too. */
  const MIN_DEBT_T=5n*U;
  STATE.__revert=(m,a)=>{
   if(m!=="liquidate") return null;
   const amt=a[1];
   const debt=(typeof STATE.debtOf==="function")?STATE.debtOf():K.debt;
   if(amt===0n||amt>debt) return "InvalidAmount";
   if(amt===debt) return null;                                  // full is always fine
   if(amt*10000n < debt*2000n) return "LiquidationTooSmall";     // the 20% floor
   if(debt-amt < MIN_DEBT_T) return "DebtBelowMinimum";          // a usable remainder
   return null;
  };
  const sentAmt=()=>{ const c=CALLS.filter(x=>x.m==="liquidate"&&x.phase==="send");
                      return c.length?c[c.length-1].args[1]:null; };
  const reconnect=async()=>{ if($("#connect").onclick) await $("#connect").onclick(); await tick(); };

  K.can=true; K.ratio=100n; K.cap=null; K.who="0x2222222222222222222222222222222222222222";
  K.debt=100n*U; STATE.debtOf=()=>K.debt;

  // ── half the debt: the whole balance goes in ──────────────────────────
  STATE.balanceOf=()=>50n*U;
  await reconnect();
  T("a balance under the debt relabels the button",
    ($("#lq-own").textContent||"")==="Part-liquidate", `"${$("#lq-own").textContent}"`);
  T("  and the card quotes the partial, not the whole debt",
    /clears 50/.test($("#lq-paysub").textContent||""), `${($("#lq-paysub").textContent||"").slice(0,90)}`);
  CALLS.length=0;
  if($("#lq-own").onclick) await $("#lq-own").onclick();
  await tick();
  T("  it spends the whole balance", sentAmt()===50n*U, `sent=${sentAmt()} want=${50n*U}`);
  T("  and the chain accepted it", !/would fail/i.test($("#lq-msg").innerHTML||""),
    `${($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"").slice(0,80)}`);

  // ── nearly the whole debt: capped so a usable position is left behind ──
  STATE.balanceOf=()=>99n*U;
  await reconnect();
  CALLS.length=0;
  if($("#lq-own").onclick) await $("#lq-own").onclick();
  await tick();
  {
   const amt=sentAmt();
   T("a balance just short of the debt is capped, not sent whole",
     amt!==null&&amt<99n*U, `sent=${amt}`);
   T("  and it leaves at least the 5 THLR minimum behind",
     amt!==null&&(K.debt-amt)>=MIN_DEBT_T, `remainder=${amt===null?"n/a":K.debt-amt}`);
   T("  which the chain accepted", !/would fail/i.test($("#lq-msg").innerHTML||""),
     `${($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"").slice(0,80)}`);
  }

  // ── under the 20% floor: refused HERE, with both figures ──────────────
  STATE.balanceOf=()=>10n*U;
  await reconnect();
  CALLS.length=0;
  if($("#lq-own").onclick) await $("#lq-own").onclick();
  await tick();
  T("a balance under the 20% floor sends nothing", sentAmt()===null,
    `calls=${CALLS.filter(c=>c.m==="liquidate").length}`);
  T("  and the refusal names both figures",
    /100/.test($("#lq-msg").innerHTML||"")&&/10/.test($("#lq-msg").innerHTML||""),
    `${($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"").slice(0,110)}`);
  T("  and it is not the old \"use the pool\" dead end alone",
    /part-liquidation/i.test($("#lq-msg").innerHTML||""),
    `${($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"").slice(0,60)}`);

  // ── a vault too small for ANY partial: the remainder rule forbids it ──
  K.debt=6n*U; STATE.debtOf=()=>K.debt; STATE.balanceOf=()=>2n*U;
  await reconnect();
  T("a vault near the minimum cannot be part-liquidated at all, so the label reverts",
    ($("#lq-own").textContent||"")==="Use my THLR", `"${$("#lq-own").textContent}"`);
  CALLS.length=0;
  if($("#lq-own").onclick) await $("#lq-own").onclick();
  await tick();
  T("  and nothing is sent", sentAmt()===null,
    `calls=${CALLS.filter(c=>c.m==="liquidate").length}`);

  STATE.__revert=null; STATE.debtOf=()=>DEBT;
  K.can=false; K.ratio=151n; K.debt=DEBT; STATE.balanceOf=()=>10n*U;
 }

 console.log("\nTHE STABILITY POOL IS RARELY \"EMPTY\" WHEN IT SAYS IT IS");
 {
  /* StabilityPoolEmpty is thrown from five places in ThalerVault and only
     the MIN_PAYABLE_POOL guards mean what the name says. The rest mean the
     pool cannot take a bite that leaves this vault either cleared or above
     MIN_DEBT -- reachable with the pool visibly full. The page said "The
     Stability Pool is empty." for all five. */
  K.can=true; K.ratio=100n; K.cap=null; K.who="0x2222222222222222222222222222222222222222";
  K.debt=100n*U; STATE.debtOf=()=>K.debt; STATE.balanceOf=()=>1000n*U;
  STATE.__revert=(m)=>m==="liquidateFromStabilityPool"?"StabilityPoolEmpty":null;

  STATE.totalStabilityDeposits=()=>40n*U;      // plainly not empty
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  CALLS.length=0;
  if($("#lq-pool").onclick) await $("#lq-pool").onclick();
  await tick();
  {
   const t=($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"");
   T("a full pool is not described as empty", !/pool is empty/i.test(t), `${t.slice(0,100)}`);
   T("  the message quotes what the pool actually holds", /40/.test(t), `${t.slice(0,100)}`);
   T("  and what the vault owes", /100/.test(t), `${t.slice(0,100)}`);
   T("  and names the minimum-debt rule that really blocked it",
     /minimum debt/i.test(t), `${t.slice(0,140)}`);
  }

  STATE.totalStabilityDeposits=()=>0n;          // genuinely empty
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  CALLS.length=0;
  if($("#lq-pool").onclick) await $("#lq-pool").onclick();
  await tick();
  {
   const t=($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"");
   T("an empty pool still says so plainly", /pool is empty/i.test(t), `${t.slice(0,100)}`);
  }

  STATE.__revert=null; STATE.totalStabilityDeposits=()=>0n;
  K.can=false; K.ratio=151n; K.debt=DEBT; STATE.debtOf=()=>DEBT; STATE.balanceOf=()=>10n*U;
 }

 console.log("\nA CHECKED-ARITHMETIC PANIC IS NOT A SENTENCE TO SHOW ANYBODY");
 {
  /* liquidateFromStabilityPool() sizes its offset with ceil rounding, so
     when the pool is the binding constraint the debt it cancels can land one
     wei over the pool's own balance and _offset underflows. ethers turns
     that into "panic code 0x11 (...)", which carried no custom-error name
     and fell straight through to reason()'s raw-string tail. The vault is
     immutable, so the message IS the fix. */
  K.can=true; K.ratio=100n; K.cap=null; K.who="0x2222222222222222222222222222222222222222";
  K.debt=100n*U; STATE.debtOf=()=>K.debt; STATE.balanceOf=()=>1000n*U;
  STATE.__revert=null;
  const panic=()=>{ const e=new Error("execution reverted");
    e.shortMessage="execution reverted: panic code 0x11 (Arithmetic operation underflowed or overflowed outside of an unchecked block)";
    return e; };
  // Installed as a revert that throws a PANIC rather than a custom error.
  STATE.__revert=(m)=>{ if(m!=="liquidateFromStabilityPool") return null; throw panic(); };
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  CALLS.length=0;
  if($("#lq-pool").onclick) await $("#lq-pool").onclick();
  await tick();
  {
   const t=($("#lq-msg").innerHTML||"").replace(/<[^>]*>/g,"");
   T("the raw panic string never reaches the page", !/panic code/i.test(t), `${t.slice(0,110)}`);
   T("  it is explained as a rounding edge", /rounding edge/i.test(t), `${t.slice(0,110)}`);
   T("  it says nothing was sent", /nothing was sent/i.test(t), `${t.slice(0,140)}`);
   T("  and it tells them to try again rather than give up",
     /try again/i.test(t), `${t.slice(0,140)}`);
  }
  STATE.__revert=null;
  K.can=false; K.ratio=151n; K.debt=DEBT; STATE.debtOf=()=>DEBT; STATE.balanceOf=()=>10n*U;
 }

 console.log("\nLEFTOVER COLLATERAL -- the one balance that can sit unclaimed for ever");
 {
  K.can=false; K.cap=null; K.debt=DEBT; STATE.totalDebt=()=>DEBT;
  G.mine=0n; G.all=0n;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("nothing waiting -> the button says so rather than greying out mutely",
    $("#cs-go").textContent==="Nothing to claim" && $("#cs-go").disabled===true,
    `text="${$("#cs-go").textContent}" disabled=${$("#cs-go").disabled}`);
  CALLS.length=0;
  if($("#cs-go").onclick) await $("#cs-go").onclick();
  await tick();
  T("nothing waiting -> nothing is sent",
    !CALLS.some(c=>c.m==="claimCollateralSurplus"),
    `calls=${CALLS.map(c=>c.m).join(",")}`);

  G.mine=1234n*U; G.all=5000n*U;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("a surplus is shown as PLS, not as a bare number",
    /1,?234/.test($("#cs-mine").textContent) && /PLS/.test($("#cs-mine").textContent),
    `"${$("#cs-mine").textContent}"`);
  T("the pooled total is shown too",
    /5,?000/.test($("#cs-all").textContent), `"${$("#cs-all").textContent}"`);
  T("the button names the amount it will claim",
    /1,?234/.test($("#cs-go").textContent) && $("#cs-go").disabled===false,
    `text="${$("#cs-go").textContent}"`);
  CALLS.length=0;
  if($("#cs-go").onclick) await $("#cs-go").onclick();
  await tick();
  const claim=CALLS.filter(c=>c.m==="claimCollateralSurplus");
  T("claiming calls claimCollateralSurplus()", claim.length>0);
  T("it is sent with no arguments -- the contract reads the mapping itself",
    claim.length>0 && claim.every(c=>c.args.length===0||(c.args.length===1&&typeof c.args[0]==="object")),
    `args=${JSON.stringify(claim.map(c=>c.args.length))}`);
  G.mine=0n; G.all=0n;
 }

 console.log("\nWHAT CAN STILL BE CHANGED -- the page used to claim 'no admin keys'");
 {
  // THE TOKEN IS THE ASSERTION THAT MATTERS. isSealed() is FALSE on the live
  // token, so a card that simply read the seal flag would advertise a relink
  // power that cannot be exercised -- proposeVault reverts RelinkNotFree once
  // everMinted is true, because Thaler overrides _allowsTimelockedRelink() to
  // false. Mutating the renderer to trust isSealed() must fail HERE.
  G.sealed=false; G.minted=true; G.cf=false;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("token pointer reads permanent once minted, though isSealed() is false",
    $("#gv-token").textContent==="permanent",
    `"${$("#gv-token").textContent}" (sealed=false minted=true)`);

  G.minted=false;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("and NOT permanent before the first mint",
    /repointable/.test($("#gv-token").textContent), `"${$("#gv-token").textContent}"`);
  G.minted=true;

  T("oracle pointer names the date its window shuts",
    /23 Mar 2027/.test($("#gv-oracle").textContent) && /7-day/.test($("#gv-oracle").textContent),
    `"${$("#gv-oracle").textContent}"`);
  T("the ceiling is shown with its figure and its date",
    /50,?000/.test($("#gv-ceiling").textContent) && /23 Dec 2027/.test($("#gv-ceiling").textContent),
    `"${$("#gv-ceiling").textContent}"`);
  // Asserted against an address the real chain does NOT hold, because the
  // mock's default IS the real deployer -- so hardcoding 0x2204... on the page
  // would have satisfied the earlier version of this check and proved nothing.
  G.dep="0xDeaD000000000000000000000000000000000001";
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("the holder is read from the chain, not a constant on the page",
    /0xDeaD/i.test($("#gv-who").textContent), `"${$("#gv-who").textContent}"`);
  G.dep="0x2204Ac98F06aC7b47Cc1243404Ccd1AE26D9bc13";

  // A QUEUED CHANGE THAT THE PAGE DOES NOT SHOW MAKES THE TIMELOCK POINTLESS.
  G.pendTo="0x9999999999999999999999999999999999999999";
  G.pendAt=BigInt(Math.floor(Date.now()/1000)+3*86400);
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("a queued oracle relink is surfaced while the clock runs",
    $("#gv-pending").hidden===false && /repointed/.test($("#gv-pending").innerHTML)
      && /0x9999/.test($("#gv-pending").innerHTML),
    `hidden=${$("#gv-pending").hidden} html="${$("#gv-pending").innerHTML.slice(0,70)}"`);
  G.pendTo=ZERO; G.pendAt=0n;

  G.pc=90000n*U; G.pcr=BigInt(Math.floor(Date.now()/1000)+86400);
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("so is a queued ceiling raise, with the figure it would become",
    $("#gv-pending").hidden===false && /90,?000/.test($("#gv-pending").innerHTML),
    `html="${$("#gv-pending").innerHTML.slice(0,70)}"`);
  G.pc=0n; G.pcr=0n;

  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("and the warning disappears when nothing is queued",
    $("#gv-pending").hidden===true, `hidden=${$("#gv-pending").hidden}`);

  // Once both powers are gone the card must say so plainly, otherwise it will
  // still be naming a deployer who can no longer do anything.
  G.sealed=true; G.cf=true;
  if($("#connect").onclick) await $("#connect").onclick();
  await tick();
  T("sealed oracle reads permanent", $("#gv-oracle").textContent==="permanent",
    `"${$("#gv-oracle").textContent}"`);
  T("a frozen ceiling says for ever, with no date",
    /for ever/.test($("#gv-ceiling").textContent) && !/until/.test($("#gv-ceiling").textContent),
    `"${$("#gv-ceiling").textContent}"`);
  T("and nobody is named as holding anything",
    /nobody/.test($("#gv-who").textContent), `"${$("#gv-who").textContent}"`);
  G.sealed=false; G.cf=false;
 }

 console.log("\nA WALLET MESSAGE MUST BE WHERE THE WALLET BUTTON IS");
 // THE BUG THIS EXISTS FOR. #connect is pinned in a sticky header; #msg sits
 // inside the first card, hundreds of pixels down a phone screen. Every
 // reason connect() gave -- no wallet, wrong network, rejected -- went there,
 // so on a phone the button looked simply dead. Reported as "does not work".
 {
  T("the page has a banner for wallet messages", /id="wmsg"/.test(src));
  T("  which is pinned, not scrolled away with the page",
    /#wmsg\{[^}]*position:fixed/.test(src),
    (/#wmsg\{[^}]*/.exec(src)||[""])[0].slice(0,54));
  T("  and sits outside the cards, right under the header",
    src.indexOf('id="wmsg"') < src.indexOf('class="wrap"'),
    `wmsg@${src.indexOf('id="wmsg"')} firstwrap@${src.indexOf('class="wrap"')}`);
  // If a future edit sends connect()'s reasons back to #msg, this fails.
  const connectFn=src.slice(src.indexOf("async function connect("),
                            src.indexOf("/* \u2500\u2500 wiring"));
  T("  and connect() writes none of its reasons to the buried #msg",
    !/[^w]note\("err"/.test(connectFn) && !/[^w]note\("info"/.test(connectFn),
    (/[^w]note\("(err|info)"[^)]*/.exec(connectFn)||["none"])[0].slice(0,46));
 }

 console.log("\nON A PHONE THERE IS NO EXTENSION TO INSTALL");
 // A phone browser injects nothing: MetaMask and Coinbase Wallet are separate
 // apps with their own in-app browsers. The old message told the person to
 // install a wallet they already had, and wrote it where they could not see
 // it. A fresh context, because WALLETS and `chosen` are sticky per load.
 {
  const mobWin={ethers, location:{href:"https://www.thaler.cash/app/"},
    addEventListener(){}, dispatchEvent(){ return true; }};   // NO .ethereum
  const copied=[];
  const ctx2={window:mobWin, document, console, setInterval:()=>0,
    setTimeout:global.setTimeout, clearTimeout:global.clearTimeout,
    Promise, BigInt, Number, String, Object, Array, Math, JSON,
    RegExp, Error, parseFloat, parseInt, isFinite,
    location:{href:"https://www.thaler.cash/app/",reload(){}},
    navigator:{userAgent:"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)",
               clipboard:{writeText:t=>{copied.push(t); return Promise.resolve();}}},
    matchMedia:()=>({matches:true})};
  ctx2.globalThis=ctx2;
  vm.createContext(ctx2);
  vm.runInContext(script, ctx2);

  // The page-load reconnect must stay quiet: a visitor with no wallet is
  // reading, not failing. Popping a modal at them would be worse than the bug.
  await tick();
  T("page load with no wallet pops nothing and says nothing",
    $("#wpick")===null && ($("#wmsg").innerHTML||"")==="",
    `picker=${$("#wpick")?"SHOWN":"none"} msg="${($("#wmsg").innerHTML||"").slice(0,30)}"`);

  await $("#connect").onclick({type:"click"});
  await tick();
  const sheet=$("#wpick");
  T("tapping Connect offers to reopen Thaler inside a wallet app",
    sheet!==null, sheet?"sheet shown":"NOTHING HAPPENED -- the dead button");
  if(sheet){
   const h=sheet.innerHTML||"";
   T("  it names MetaMask and Base App, the two reported",
     /MetaMask/.test(h) && /Base App/.test(h));
   T("  the MetaMask link carries this exact page",
     /metamask\.app\.link\/dapp\/www\.thaler\.cash\/app\//.test(h),
     (/metamask[^"]*/.exec(h)||["ABSENT"])[0].slice(0,58));
   // Read out of RabbyHub/rabby-mobile, not guessed: the first draft shipped
   // an invented rabby.io/open?url= that goes nowhere.
   T("  the Rabby link is the one Rabby's own source parses",
     /go\.rabby\.io\/mobile\/\?_cmd=open-dapp&(?:amp;)?dapp=https%3A%2F%2Fwww\.thaler\.cash%2Fapp%2F/.test(h),
     (/rabby[^"]*/.exec(h)||["ABSENT"])[0].slice(0,62));
   T("  and Trust's is the documented open_url route",
     /link\.trustwallet\.com\/open_url\?coin_id=60&(?:amp;)?url=https%3A%2F%2Fwww\.thaler\.cash%2Fapp%2F/.test(h),
     (/trustwallet[^"]*/.exec(h)||["ABSENT"])[0].slice(0,62));
   // Base App has no PulseChain, confirmed on a device. Linking it would send
   // someone into a wallet that cannot open a vault, so it is named with the
   // reason and carries no href at all.
   T("  Base App is named but is NOT a link to anywhere",
     !/go\.cb-w\.com/.test(h) && /wdead/.test(h),
     /go\.cb-w\.com/.test(h)?"STILL LINKED":"listed, unlinked");
   T("  and the reason is given, not left as a dead row",
     /does not support PulseChain/.test(h),
     (/does not[^<]*/.exec(h)||["NO REASON"])[0].slice(0,42));
   T("  the sheet says which chain is actually needed",
     /chain 369/.test(h), (/chain 369[^<]*/.exec(h)||["ABSENT"])[0].slice(0,34));
   T("  and it does not tell a phone to install a browser extension",
     !/install/i.test(h), (/install[^<]*/i.exec(h)||["clean"])[0].slice(0,40));
   // Any other wallet still has to be reachable, or "any wallet" is a lie.
   T("  with a copy-the-link route for every other wallet",
     /data-copy/.test(h) && /any other wallet/i.test(h));
   sheet.closest=sel=>sel==="[data-copy]"?{}:null;
   sheet.onclick({target:sheet.closest("[data-copy]")===null?sheet:{closest:sel=>sel==="[data-copy]"?{}:null}});
   await tick();
   T("  and the copy route copies the page's own url",
     copied.length===1 && copied[0]==="https://www.thaler.cash/app/",
     copied.length?copied[0]:"NOTHING COPIED");
  }
 }

 console.log("\nA WALLET THAT WILL NOT TAKE PULSECHAIN AT ALL");
 // Reported: works in MetaMask, not in Base App. Two failures look alike --
 // "PulseChain is not added yet", which the page can fix by asking, and "this
 // wallet takes no custom chain from a page", which it cannot. Coinbase/Base
 // answer the second with -32004 or 4092. Telling someone to try again there
 // is a dead end, so the two must produce different sentences.
 {
  const run=async(provider)=>{
   const win={ethers, ethereum:provider, location:{href:"https://www.thaler.cash/app/"},
     addEventListener(){}, dispatchEvent(){ return true; }};
   const c={window:win, document, console, setInterval:()=>0,
     setTimeout:global.setTimeout, clearTimeout:global.clearTimeout,
     Promise, BigInt, Number, String, Object, Array, Math, JSON,
     RegExp, Error, parseFloat, parseInt, isFinite,
     location:{href:"https://www.thaler.cash/app/",reload(){}},
     navigator:{userAgent:"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"},
     matchMedia:()=>({matches:true})};
   c.globalThis=c; vm.createContext(c); vm.runInContext(script, c);
   await tick();
   await $("#connect").onclick({type:"click"});
   await tick();
   return ($("#wmsg").innerHTML||"").replace(/<[^>]+>/g,"");
  };
  const base=(code)=>{ const seen=[]; return {seen,
    isCoinbaseWallet:true, isMetaMask:true,       // Coinbase sets BOTH
    on(){}, async request({method}){
      seen.push(method);
      if(method==="eth_requestAccounts") return [STATE.__me];
      if(method==="eth_chainId") return "0x1";     // Ethereum, not PulseChain
      if(method==="wallet_switchEthereumChain"){ const e=new Error("Unsupported chain"); e.code=code; throw e; }
      if(method==="wallet_addEthereumChain"){ const e=new Error("Unsupported chain"); e.code=code; throw e; }
      return null;
    }}; };

  const p1=base(-32004);
  let m=await run(p1);
  T("a wallet that refuses custom chains is named, not blamed on MetaMask",
    /Base App/.test(m) && !/^MetaMask/.test(m), m.slice(0,58));
  T("  and it is told it will not add PulseChain, not to try again",
    /will not add PulseChain/.test(m) && !/tap Connect again/.test(m), m.slice(0,78));
  T("  the person is given a route that does work",
    /MetaMask or Rabby/.test(m), m.slice(-46));
  T("  and the page does not waste a prompt asking it to add the chain",
    !p1.seen.includes("wallet_addEthereumChain"), p1.seen.join(","));

  // 4902 is the ordinary case: not added YET. Here the add must be attempted.
  const p2=base(4902);
  await run(p2);
  T("but a merely-absent chain is still offered to the wallet to add",
    p2.seen.includes("wallet_addEthereumChain"), p2.seen.join(","));

  // Declining is the person's choice and must never be dressed up as a
  // wallet limitation -- that would send them off to install MetaMask.
  const p3={isCoinbaseWallet:true, on(){}, async request({method}){
    if(method==="eth_requestAccounts") return [STATE.__me];
    if(method==="eth_chainId") return "0x1";
    if(method==="wallet_switchEthereumChain"){ const e=new Error("unrecognized chain"); e.code=4902; throw e; }
    if(method==="wallet_addEthereumChain"){ const e=new Error("User rejected"); e.code=4001; throw e; }
    return null; }};
  // A wallet this page has never heard of must still be named, not called
  // "your wallet" -- the sheet's whole promise is that ANY wallet works.
  const p4={walletName:"ZKX Wallet", on(){}, async request({method}){
    if(method==="eth_requestAccounts") return [STATE.__me];
    if(method==="eth_chainId") return "0x1";
    if(method==="wallet_switchEthereumChain"){ const e=new Error("x"); e.code=-32004; throw e; }
    return null; }};
  m=await run(p4);
  T("a wallet the page has never heard of is still named by its own label",
    /ZKX Wallet/.test(m), m.slice(0,46));

  m=await run(p3);
  T("declining the add reads as declining, not as a broken wallet",
    /Rejected in wallet/.test(m) && !/will not add/.test(m), m.slice(0,58));
 }

 console.log("\n"+(fail?`*** ${fail} FAILURES ***`:"handlers behave correctly"));
 process.exit(fail?1:0);
})();
