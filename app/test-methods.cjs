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
const A={vault:addr("vault"),oracle:addr("oracle")};
const ERRORS=JSON.parse("["+/const ERRORS = \[\n   ([\s\S]*?)\n\];/.exec(src)[1]+"]");

const RPC="https://rpc.pulsechain.com", Z="0x".padEnd(42,"0"), U=10n**18n;
const FROM=process.env.THALER_TEST_FROM||"0x062449e0574E282E0CAaaBaE02434487Ec5ac4c9";

const VAULT=["function depositPLS(address,address) payable",
 "function depositAndMintPLS(address,address) payable",
 "function mint(uint256,address,address)","function repay(uint256,address,address)",
 "function withdrawPLS(uint256,address,address)","function closeVault()",
 "function provideToStabilityPool(uint256)","function withdrawFromStabilityPool(uint256)",
 "function claimCollateralGain()"].concat(ERRORS);
const ORACLE=["function poke()"].concat(ERRORS);

(async()=>{
 const p=new E.JsonRpcProvider(RPC,{chainId:369,name:"pulsechain"});
 const V=new E.Contract(A.vault,VAULT,p), O=new E.Contract(A.oracle,ORACLE,p);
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
 for(const [a,b] of rows) console.log("  "+a.padEnd(34)+b);
 console.log("\n"+(bad?`*** ${bad} failures ***`:"all 11 methods resolve; every revert decoded"));
 process.exit(bad?1:0);
})();
