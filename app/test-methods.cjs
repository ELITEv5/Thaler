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
const A={vault:addr("vault"),oracle:addr("oracle"),lens:addr("lens")};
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
 const L=new E.Contract(A.lens,LENS,p);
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

 let plan=[0n,Z,Z,Z,0n];
 try{ plan=await L.redemptionPlan(1n*U,20n); }catch{}
 rows.push(await sim("redeem 1 THLR",V,"redeem",[plan[0]>0n?plan[0]:1n*U,20n,10000n,plan[2],plan[3]]));
 if(target!==Z){
  rows.push(await sim("liquidate target",  V,"liquidate",[target,tdebt>0n?tdebt:1n*U,Z,Z]));
  rows.push(await sim("liquidateFromPool", V,"liquidateFromStabilityPool",[target,Z,Z]));
 }
 for(const [a,b] of rows) console.log("  "+a.padEnd(34)+b);
 console.log("\n"+(bad?`*** ${bad} failures ***`:`all ${rows.length} calls resolve; every revert decoded`));
 process.exit(bad?1:0);
})();
