/**
 * Resolves and simulates every write method the page can call, against the
 * DEPLOYED contracts, using the exact pattern index.html uses:
 *
 *     contract.getFunction(name).staticCall(...args, overrides)
 *
 * This exists because the write paths were once verified with `cast` instead
 * of the application's own code, which missed that Function.prototype.bind
 * returns a plain function and drops the staticCall/send properties ethers
 * attaches to contract methods -- breaking every write path in the page.
 *
 * It also checks that reverts decode to readable text rather than a selector.
 *
 * Needs ethers reachable from here:
 *     npm i ethers        (or drop ethers.umd.min.js beside this file)
 * Run:  node app/test-methods.cjs
 */
const fs=require("fs"), path=require("path");
let E;
for(const p of ["ethers","./ethers.umd.min.js","../node_modules/ethers"]){
  try{ const m=require(p); E=m.ethers||m; break; }catch{}
}
if(!E){ console.log("SKIP: ethers not found. npm i ethers, or place ethers.umd.min.js beside this file."); process.exit(0); }

// Addresses and the error list come from the shipped page, not from a copy.
const src=fs.readFileSync(path.join(__dirname,"index.html"),"utf8");
const addr=n=>{ const m=new RegExp(n+':"(0x[0-9a-fA-F]{40})"').exec(src);
  if(!m) throw new Error("could not read "+n+" from index.html"); return m[1]; };
const A={vault:addr("vault"),oracle:addr("oracle"),lens:addr("lens"),thlr:addr("thlr")};
const ERRORS=JSON.parse("["+/const ERRORS = \[\n   ([\s\S]*?)\n\];/.exec(src)[1]+"]");

// The ABI is READ FROM THE PAGE, never copied. A copy drifts: a method added
// to index.html but not here would be "covered" by a test that never saw it,
// the same class of mistake as grepping a preview instead of the transaction.
// Evaluated as the object literal it is -- strings only, checked below.
const ABI=(()=>{
  const m=/const ABI=(\{[\s\S]*?\});\n/.exec(src);
  if(!m) throw new Error("could not read ABI from index.html");
  const o=new Function("return ("+m[1]+")")();
  for(const k of Object.keys(o)){
    if(!Array.isArray(o[k])||o[k].some(x=>typeof x!=="string"))
      throw new Error("ABI."+k+" is not a list of strings");
    o[k]=o[k].concat(ERRORS);
  }
  return o;
})();

const RPC="https://rpc.pulsechain.com", Z="0x".padEnd(42,"0"), U=10n**18n;
const FROM=process.env.THALER_TEST_FROM||"0x062449e0574E282E0CAaaBaE02434487Ec5ac4c9";

const VAULT=ABI.vault, ORACLE=ABI.oracle, LENS=ABI.lens;

(async()=>{
 const p=new E.JsonRpcProvider(RPC,{chainId:369,name:"pulsechain"});
 const V=new E.Contract(A.vault,VAULT,p), O=new E.Contract(A.oracle,ORACLE,p);
 const L=new E.Contract(A.lens,LENS,p), T=new E.Contract(A.thlr,ABI.thlr,p);
 let bad=0;
 const bal=await p.getBalance(FROM);
 console.log("  simulating as "+FROM.slice(0,10)+"\u2026 holding "+(bal/U)+" PLS\n");
 const affordable = bal>2n*U ? (bal-U)/U*U : 0n;
 async function sim(label,c,method,args=[],value){
  let fn;
  try{ fn=c.getFunction(method); }
  catch{ bad++; return [label,"NO SUCH METHOD <- BUG"]; }
  if(typeof fn.staticCall!=="function"){ bad++; return [label,"staticCall MISSING <- BUG"]; }
  const call=value!==undefined?[...args,{value,from:FROM}]:[...args,{from:FROM}];
  try{ await fn.staticCall(...call); return [label,"would succeed"]; }
  catch(e){
   const s=e.shortMessage||e.message||"";
   // A value larger than the sender holds fails at the node, before the
   // contract runs: there is no revert data to decode and that is correct
   // behaviour, not a decoding failure.
   if(/insufficient funds|missing revert data/i.test(s)) return [label,"rejected before execution (value > balance)"];
   let n=e?.revert?.name;
   if(!n){ const m=/custom error '([A-Za-z0-9_]+)/.exec(s); if(m) n=m[1]; }
   if(!n){ bad++; return [label,"UNDECODED REVERT <- BUG"]; }
   return [label,n];
  }}
 const rows=[
  await sim("depositAndMintPLS, whole balance",V,"depositAndMintPLS",[Z,Z],affordable),
  await sim("depositAndMintPLS 300k",  V,"depositAndMintPLS",[Z,Z],300000n*U),
  await sim("depositPLS 1000",         V,"depositPLS",[Z,Z],1000n*U),
  await sim("mint 10 THLR",            V,"mint",[10n*U,Z,Z]),
  await sim("repay 1 THLR",            V,"repay",[1n*U,Z,Z]),
  await sim("withdrawPLS 1",           V,"withdrawPLS",[1n*U,Z,Z]),
  await sim("closeVault",              V,"closeVault"),
  await sim("provideToStabilityPool 1",V,"provideToStabilityPool",[1n*U]),
  await sim("withdrawFromStabilityPool",V,"withdrawFromStabilityPool",[1n*U]),
  await sim("claimCollateralGain",     V,"claimCollateralGain"),
  await sim("claimCollateralSurplus",  V,"claimCollateralSurplus"),
  await sim("poke",                    O,"poke")];

 // ── the redeemer and liquidator paths ────────────────────────────────
 // Read the real target off the list rather than assuming one, so this keeps
 // testing something once other people have vaults.
 let target=Z, tdebt=0n;
 try{
  const r=await L.riskiestVaults(1n);
  if(r&&r.length) target=r[0];
  if(target!==Z) tdebt=await V.debtOf(target);
 }catch(e){ bad++; console.log("  riskiestVaults/debtOf FAILED <- BUG: "+(e.shortMessage||e.message)); }
 console.log("  riskiest vault: "+target+(tdebt?"  debt "+tdebt:""));

 // The planners the page passes straight into redeem(). If these stop
 // resolving the hints go wrong and the redemption reverts on-chain.
 for(const [label,fn,args] of [
   ["redemptionPlan(1 THLR)", "redemptionPlan", [1n*U,20n]],
   ["isLiquidatable(target)", "isLiquidatable", [target]],
   ["riskiestVaults(5)",      "riskiestVaults", [5n]]]){
  try{ const out=await L.getFunction(fn).staticCall(...args);
       rows.push([label, Array.isArray(out)?("-> "+out.slice(0,3).join(", ")):String(out)]); }
  catch(e){ bad++; rows.push([label,"LENS READ FAILED <- BUG"]); }
 }

 // ── every read behind "What can still be changed" ─────────────────────
 // The card states what authority remains. A getter that silently stops
 // resolving would leave it rendering an em-dash where a live power should
 // be, which is the one failure mode a disclosure cannot have.
 for(const [label,c,fn,args] of [
   ["vault.ceilingFrozen",       V,"ceilingFrozen",[]],
   ["vault.debtCeiling",         V,"debtCeiling",[]],
   ["vault.ceilingWindowEnds",   V,"ceilingWindowEnds",[]],
   ["vault.pendingCeiling",      V,"pendingCeiling",[]],
   ["vault.pendingCeilingReadyAt",V,"pendingCeilingReadyAt",[]],
   ["vault.deployer",            V,"deployer",[]],
   ["vault.collateralSurplus",   V,"collateralSurplus",[FROM]],
   ["vault.totalCollateralSurplus",V,"totalCollateralSurplus",[]],
   ["oracle.isSealed",           O,"isSealed",[]],
   ["oracle.bootstrapEnds",      O,"bootstrapEnds",[]],
   ["oracle.vaultChangeState",   O,"vaultChangeState",[]],
   ["thlr.isSealed",             T,"isSealed",[]],
   ["thlr.everMinted",           T,"everMinted",[]]]){
  try{ const out=await c.getFunction(fn).staticCall(...args);
       rows.push([label, Array.isArray(out)?("-> "+out.join(", ")):String(out)]); }
  catch(e){ bad++; rows.push([label,"READ FAILED <- BUG: "+(e.shortMessage||e.message)]); }
 }

 // THE TOKEN POINTER IS CLAIMED "permanent" ON THE PAGE WHILE isSealed() IS
 // FALSE. That claim rests on Thaler overriding _allowsTimelockedRelink() to
 // false, which no getter reports -- so prove it the only way that cannot go
 // stale: ask the chain to relink and require the refusal. If this ever
 // "would succeed", the card is lying and the test says so.
 try{
  const dep=await V.deployer();
  // proposeVault IS DELIBERATELY NOT IN THE PAGE'S ABI -- the page must never
  // be one typo away from offering a relink -- so the fragment is declared
  // here, local to the probe, rather than added to index.html for the test's
  // convenience.
  const TP=new E.Contract(A.thlr,["function proposeVault(address)"].concat(ERRORS),p);
  // SIMULATED AS THE DEPLOYER, AND THE FIRST VERSION OF THIS WAS VACUOUS.
  // Called from the test account it reverted NotDeployer -- which proves only
  // that the test account is not the deployer, and would have gone on passing
  // if the relink rule were removed entirely. The onlyDeployer modifier runs
  // first, so the only way to reach the rule under test is to stand where the
  // power would be. Hence `from: dep`, and hence the exact error below rather
  // than "it reverted": NotDeployer is also a revert.
  const want="RelinkNotFree";
  let got;
  try{ await TP.getFunction("proposeVault").staticCall(dep,{from:dep}); got="would succeed"; }
  catch(e){ const m=/custom error '([A-Za-z0-9_]+)/.exec(e.shortMessage||e.message||"");
            got=e?.revert?.name||(m?m[1]:"UNDECODED"); }
  if(got!==want){ bad++; rows.push(["thlr relink (as deployer)",got+" <- WANT "+want+"; the card claims permanent"]); }
  else rows.push(["thlr relink (as deployer)",got+" \u2014 pointer is permanent"]);

  // And the opposite, so the card's asymmetry is a measured fact rather than
  // a reading of the source: the ORACLE must still accept a proposal while
  // its window is open, otherwise "7-day timelock" overstates what remains.
  const OP=new E.Contract(A.oracle,["function proposeVault(address)"].concat(ERRORS),p);
  const sealed=await O.isSealed();
  let ogot;
  try{ await OP.getFunction("proposeVault").staticCall(dep,{from:dep}); ogot="would succeed"; }
  catch(e){ const m=/custom error '([A-Za-z0-9_]+)/.exec(e.shortMessage||e.message||"");
            ogot=e?.revert?.name||(m?m[1]:"UNDECODED"); }
  const oWant=sealed?"AlreadySealed":"would succeed";
  if(ogot!==oWant){ bad++; rows.push(["oracle relink (as deployer)",ogot+" <- WANT "+oWant]); }
  else rows.push(["oracle relink (as deployer)",ogot+(sealed?" \u2014 sealed":" \u2014 still repointable")]);
 }catch(e){ bad++; rows.push(["relink probes","PROBE FAILED <- BUG: "+(e.shortMessage||e.message)]); }

 let plan=[0n,Z,Z,Z,0n];
 try{ plan=await L.redemptionPlan(1n*U,20n); }catch{}
 rows.push(await sim("redeem 1 THLR",V,"redeem",[plan[0]>0n?plan[0]:1n*U,20n,10000n,plan[2],plan[3]]));
 if(target!==Z){
  rows.push(await sim("liquidate target",  V,"liquidate",[target,tdebt>0n?tdebt:1n*U,Z,Z]));
  rows.push(await sim("liquidateFromPool", V,"liquidateFromStabilityPool",[target,Z,Z]));

  // THE AMOUNT RULE, PINNED AGAINST THE LIVE CONTRACT.
  // _checkPartial runs BEFORE the safety check, so one wei over the debt
  // reverts InvalidAmount() even on a vault that is comfortably above 110%.
  // The page used to add a buffer here and could never have liquidated
  // anything; this makes the rule a measured fact rather than a reading, and
  // it costs one eth_call. Asserting merely "it reverts" would pass on
  // VaultIsSafe and prove nothing, so the error is named.
  if(tdebt>0n){
   // DEBT + 1 WEI IS A RACE, NOT A TEST. liquidate() calls realizeInterest()
   // before reading debtOf(user), so the debt at execution is larger than the
   // tdebt read a moment earlier. The instant a single wei of interest
   // accrues in that gap, tdebt+1 is no longer above the debt, _checkPartial
   // passes, and the call falls through to VaultIsSafe -- which is what this
   // assertion started reporting once PLS rose and the vault was safe again.
   // Overshoot by an amount no accrual can swallow.
   const over=await sim("liquidate debt x2 (must be InvalidAmount)",V,"liquidate",[target,tdebt*2n+U,Z,Z]);
   if(over[1]!=="InvalidAmount"){ bad++; over[1]=over[1]+" <- WANT InvalidAmount"; }
   else over[1]="InvalidAmount \u2014 an overshoot is refused, as the page now assumes";
   rows.push(over);
  }
 }
 for(const [a,b] of rows) console.log("  "+a.padEnd(34)+b);
 console.log("\n"+(bad?`*** ${bad} failures ***`:`all ${rows.length} calls resolve; every revert decoded`));
 process.exit(bad?1:0);
})();
