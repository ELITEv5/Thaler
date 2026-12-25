/**
 * Tests the functions AS SHIPPED. It reads app/index.html, extracts the real
 * maths block and evaluates it, so a regression in the page breaks this test.
 * An earlier version copied the formulas, which meant the page could rot while
 * the test stayed green -- and it allowed one unit of slack, which let 149%
 * pass as 150% and hid the defect it was written to find. No tolerances now.
 */
const fs=require("fs"), path=require("path");
const src=fs.readFileSync(path.join(__dirname,"index.html"),"utf8");

// Pull the shipped constants and maths out of the page itself.
const consts=/const U=10n\*\*18n[\s\S]*?const MIN_DEBT=[^\n]*\n/.exec(src);
const maths=/\/\* ── core maths[\s\S]*?(?=function note\()/.exec(src);
if(!consts||!maths){ console.error("FAIL: could not extract maths from index.html"); process.exit(1); }
const E={formatUnits:(v,d)=>{const s=(v<0n?-v:v).toString().padStart(d+1,"0");
  const r=(v<0n?"-":"")+s.slice(0,-d)+"."+s.slice(-d); return r.replace(/\.?0+$/,"")||"0";}};
const scope={};
new Function("E","S","exports",consts[0]+maths[0]+
  "exports.f={ceilDiv,needFor,quant,usdOf,ratioOf,liqPxOf,plsNeeded,thlrFrom,freeCollateral,depositToHealth,fallPct,MARGIN_BPS,U,FLOOR,LIQ};"
)(E,{},scope);
const f=scope.f, U=f.U, FLOOR=f.FLOOR, LIQ=f.LIQ;
const PX=4994865772547n;

// The contract's own predicate: ThalerVault._isSafeAt
const isSafeAt=(col,debt,px)=> debt===0n ? true : (col*100n*px)/U >= debt*FLOOR;
// Debt after `secs` of simple interest at INTEREST_BPS = 100 (1%/yr)
const accrue=(d,secs)=> d + (d*100n*BigInt(secs))/(10000n*31536000n);

let fail=0;
const T=(name,cond,extra="")=>{ if(!cond) fail++;
  console.log((cond?"  ok   ":"  FAIL ")+name.padEnd(58)+extra); };

console.log("MAX WITHDRAW -- contract predicate, with interest still accruing");
for(const [c,d] of [[2000000n,5n],[1700000n,5n],[10000000n,20n],[3333333n,7n]])
 for(const secs of [0,12,3600,43200]){
  const col=c*U, debt=d*U;
  const left=col-f.freeCollateral(col,debt,PX);
  T(`col ${c} debt ${d}, mined after ${secs}s`, isSafeAt(left,accrue(debt,secs),PX));
 }

console.log("\nFRACTIONAL DEBT -- 6dp rounding must not create a sub-minimum tail");
for(const d of [5000000123456789000n, 5000000000000000001n, 7777777777777777777n]){
  const shown=f.quant(d,6,false);                 // what the Max box displays
  const typed=BigInt(Math.round(parseFloat(shown)*1e6))*10n**12n;
  // repayAll must be tracked, because the displayed value is SHORT of the debt
  T(`debt ${d} -> box shows ${shown}`, typed<=d, typed<d?"(short -> needs the flag)":"(exact)");
  const remainder=d-typed;
  if(remainder>0n) T(`  remainder ${remainder} would be below MIN_DEBT`, remainder<5n*U, "-> revert if not flagged");
}

console.log("\nTOP-UP TO HEALTH -- reaches the floor and survives a block");
for(const [c,d] of [[1000000n,5n],[1200000n,6n],[900000n,4n]]){
  const col=c*U, debt=d*U;
  T(`col ${c} debt ${d}`, isSafeAt(col+f.depositToHealth(col,debt,PX),debt,PX));
}

console.log("\nHOW FAR PLS MAY FALL -- floored, but not one point short");
// 110/200*100 is 55.00000000000001 in binary floating point, so the old
// `Math.floor(100 - LIQ/ratio*100)` returned 44 for a vault at exactly
// 200%. The two prices printed beside it implied 45, and the health banner
// -- which uses toFixed(1) on the same expression -- said 45.0. Found on
// the first real vault opened through the live site, at exactly 200%.
for(const [ratio,want,why] of [
  [200,45,"exactly 200% -- the float-noise case"],
  [300,63,"exactly 300%"],
  [220,50,"exactly 220%"],
  [199,44,"fractional, floors down as before"],
  [180,38,"fractional, floors down as before"],
  [110,0, "at the line itself"],
]) T(`${ratio}% -> ${f.fallPct(ratio)}%  (${why})`, f.fallPct(ratio)===want, `want ${want}`);
// It must never claim more room than the truth.
for(let r=111;r<=400;r++){
  const exact=100-100*110/r;
  if(f.fallPct(r)>exact+1e-9){ T(`never overstates at ${r}%`, false, `${f.fallPct(r)} > ${exact}`); break; }
  if(r===400) T("never overstates the margin, 111% through 400%", true, "290 ratios checked");
}

console.log("\nPENDING LOWER PRICE -- requirements must use the lower figure");
{ const lower=PX*90n/100n;
  T("more PLS required at the lower price",
    f.plsNeeded(100n*U,200n,lower) > f.plsNeeded(100n*U,200n,PX));
  T("less withdrawable at the lower price",
    f.freeCollateral(2000000n*U,5n*U,lower) < f.freeCollateral(2000000n*U,5n*U,PX)); }

console.log("\nBORROW ROUND TRIP -- resulting position satisfies the contract");
for(const t of [5n,100n,5000n]) for(const r of [155n,200n,300n])
  T(`${t} THLR @ ${r}%`, isSafeAt(f.plsNeeded(t*U,r,PX),t*U,PX));

console.log("\nSHIPPED HANDLERS -- guards present in the page source");
// Repay-all is NOT grepped here. A grep for /repayAll \|\|/ matched the
// preview while act() still shipped `v >= S.debt`, so this file reported a
// fix that was not connected to the transaction. test-handlers.cjs asserts
// the argument that actually reaches repay(); that is the real check.
T("typing in the repay box clears the flag", /repayAll=false;\s*render\(\)/.test(src));
T("price uses peekPriceView, not lastPrice alone", /peek&&peek\[0\]>0n/.test(src));
T("liquidation reads its own price branch", /getLiquidationPrice/.test(src));
T("close permits a debt-free vault", /S\.debt\|\|S\.debt===0n\)&&\(!S\.col/.test(src));
T("close skips approval when there is no debt", /if\(S\.debt&&S\.debt>0n\)\{/.test(src));
T("price mirrors _conservativePrice", /pk\[1\]!==0n && pk\[1\]<base/.test(src));
T("withdraw keeps an interest margin", /MARGIN_BPS/.test(src) && f.MARGIN_BPS>0n);

/* ── the money formatter, extracted from the page as shipped ────────
   fUSD lives above the maths block, so it is pulled out on its own. It
   serves two jobs with one function: a nine-decimal PRICE, where trailing
   zeros are noise, and a two-decimal MONEY figure, where a stripped zero
   turns fifty cents into "$0.5" and reads as a bug. */
console.log("\nTHE MONEY FORMATTER KEEPS ITS PENNIES, THE PRICE DROPS ITS NOISE");
{
 // Found by MATCHING BRACES, not by matching the body. An extraction regex
 // that quotes the implementation ("d>2") turns every behavioural change into
 // "could not extract" instead of a failed assertion -- the test would still
 // go red, but it would point at the wrong thing and could be "fixed" by
 // updating the regex, silently blessing the regression.
 const i=src.indexOf("function fUSD(p,dp){");
 let j=i, depth=0;
 if(i>=0) for(; j<src.length; j++){
   if(src[j]==="{") depth++;
   else if(src[j]==="}"){ depth--; if(depth===0){ j++; break; } }
 }
 const m=i>=0?[src.slice(i,j)]:null;
 T("fUSD could be extracted from the page", !!m);
 if(m){
  const fUSD=new Function("E","return ("+m[0].replace(/^function fUSD/,"function")+")")(E);
  for(const [v,dp,want,why] of [
    [U/2n,            2,         "$0.50",        "fifty cents keeps its zero"],
    [9n*U+U/2n,       2,         "$9.50",        "nine fifty keeps its zero"],
    [12n*U,           2,         "$12.00",       "a whole number keeps both"],
    [U/2n,            undefined, "$0.50",        "and so does the automatic precision"],
    [5007846309634n,  9,         "$0.000005008", "a price keeps its significant digits"],
    [5000000000000n,  9,         "$0.000005",    "a price drops its trailing zeros"]])
   T(why, fUSD(v,dp)===want, `${fUSD(v,dp)} (want ${want})`);
 }
}

/* ── the bundled library and the hash that gates it ──────────────────────
   SRI FAILS CLOSED, AND THAT IS THE DANGER. If ethers.umd.min.js is ever
   replaced without updating the integrity attribute, the browser refuses to
   run it, window.ethers stays undefined, the fallback fetches the CDN copy
   under the SAME stale hash and is refused too -- so the page loads, renders
   its shell, and does nothing at all. No test that mocks ethers can see that,
   because every one of them supplies its own. Hence a plain file check. */
console.log("\nTHE BUNDLED LIBRARY MATCHES THE HASH THAT GATES IT");
{
 const crypto=require("crypto");
 const tags=[...src.matchAll(/integrity="sha384-([A-Za-z0-9+/=]+)"/g)].map(m=>m[1]);
 T("the page declares an integrity hash", tags.length>0, `${tags.length} found`);
 T("every integrity attribute carries the same hash",
   new Set(tags).size===1,
   // The local tag and the CDN fallback MUST agree: if they drifted, tampered
   // bytes could execute by whichever route still matched.
   `${new Set(tags).size} distinct values across ${tags.length} tags`);
 const lib=path.join(__dirname,"ethers.umd.min.js");
 const have=fs.existsSync(lib);
 T("the library is actually present beside the page", have, lib);
 if(have&&tags.length){
  const got=crypto.createHash("sha384").update(fs.readFileSync(lib)).digest("base64");
  T("and its sha384 is the one the page demands", got===tags[0],
    got===tags[0]?"sha384-"+got.slice(0,16)+"\u2026":`file=${got.slice(0,24)}\u2026 page=${tags[0].slice(0,24)}\u2026`);
 }
 // The local copy must come FIRST, or the page reaches the network on every
 // load and the bundling achieved nothing.
 const iLocal=src.indexOf('src="ethers.umd.min.js"');
 const iCdn=src.indexOf("cdnjs.cloudflare.com/ajax/libs/ethers");
 T("the local copy is loaded before the remote fallback",
   iLocal>0 && (iCdn<0 || iLocal<iCdn), `local@${iLocal} cdn@${iCdn}`);
}

/* ── NOTHING MAY WIDEN THE PAGE ──────────────────────────────────────
   reason() ends with `s.slice(0,180)`, so an ethers string the page has no
   translation for reaches the DOM as a single unbreakable 180-character
   word. Measured in a 390px viewport before the fix: the document grew to
   611px and the page could be dragged 221px sideways, at exactly the moment
   something had already gone wrong. These are static checks because nothing
   here lays the page out -- they assert the rule is still in the sheet, not
   that it still works, so re-measure in a browser if the sheet is
   restructured. */
console.log("\nMACHINE TEXT CANNOT WIDEN THE PAGE");
{
 const style=/<style>([\s\S]*?)<\/style>/.exec(src);
 T("the page has a stylesheet to check", !!style);
 const css=style?style[1]:"";
 // Crude but sufficient: split into `selectors{declarations` pairs.
 const rules=css.split("}").map(c=>{ const i=c.indexOf("{");
   return i<0?null:{sel:c.slice(0,i).replace(/\/\*[\s\S]*?\*\//g,"").trim(), dec:c.slice(i+1)}; }).filter(Boolean);
 const covers=(selector,value)=>rules.some(r=>
   r.dec.replace(/\s/g,"").includes("overflow-wrap:"+value) &&
   r.sel.split(",").map(x=>x.trim()).includes(selector));

 // `anywhere`, not `break-word`: break-word leaves min-content unchanged, so
 // a flex or grid child still refuses to shrink below the unbreakable word
 // and the overflow survives the fix.
 T("the error banner breaks an unbreakable word", covers(".msg","anywhere"));
 T("so does the address line", covers(".addr","anywhere"));
 T("so does inline code in a hint", covers(".hint code","anywhere"));
 for(const sel of [".hint",".lead",".out",".row .v",".vsub"])
  T("prose and figures break too: "+sel, covers(sel,"break-word")||covers(sel,"anywhere"), sel);

 // reason()'s fallback is what makes .msg the sink for machine text. If this
 // ever stops truncating, the string gets LONGER, not shorter.
 T("reason() still ends in an untranslated slice", /s\.slice\(0,\s*180\)/.test(src));

 /* A PHONE IN LANDSCAPE IS 390px TALL AND THE WALLET SHEET IS 580px.
    Measured before the fix: the heading sat 95px above the screen and
    Cancel 72px below it, with nothing to scroll. */
 const sheet=rules.filter(r=>r.sel.split(",").map(x=>x.trim()).includes(".sheet"))
                  .map(r=>r.dec.replace(/\s/g,"")).join("");
 T("the wallet sheet is bounded by the screen it is on", /max-height:/.test(sheet), sheet.slice(0,40));
 T("and scrolls inside itself when it does not fit", /overflow-y:auto/.test(sheet));
}

console.log("\n"+(fail?`*** ${fail} FAILURES ***`:"all checks pass against the shipped page"));
process.exit(fail?1:0);
