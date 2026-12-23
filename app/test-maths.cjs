// Tests the CONTRACT'S OWN predicate, not the UI's display value.
// ThalerVault._isSafeAt:  mulDiv(col*100, price, PRECISION) >= debt * 150
const U=10n**18n, FLOOR=150n, LIQ=110n;
const PX=4994865772547n;
const ceilDiv=(a,b)=>b===0n?0n:(a+b-1n)/b;
const needFor=(d,p,px)=>px===0n?0n:ceilDiv(d*p*U,100n*px);
const isSafeAt=(col,debt,px)=> debt===0n ? true : (col*100n*px)/U >= debt*FLOOR;

function freeCeil(c,d,px){ if(d===0n)return c; const n=needFor(d,FLOOR,px); return c>n?c-n:0n; }
function freeTrunc(c,d,px){ if(d===0n)return c; const n=(d*FLOOR*U)/(100n*px); return c>n?c-n:0n; }
function depCeil(c,d,px){ const n=needFor(d,FLOOR,px); return c>=n?0n:n-c; }
function depTrunc(c,d,px){ const n=(d*FLOOR*U)/(100n*px); return c>=n?0n:n-c; }

let bad=0;
console.log("MAX WITHDRAW -- would the contract accept what's left?\n");
console.log("  collateral     debt   truncating   ceiling");
for(const [c,d] of [[2000000n,5n],[2000000n,6n],[1700000n,5n],[10000000n,20n],[3333333n,7n]]){
  const col=c*U, debt=d*U;
  const a=isSafeAt(col-freeTrunc(col,debt,PX),debt,PX);
  const b=isSafeAt(col-freeCeil (col,debt,PX),debt,PX);
  if(!b) bad++;
  console.log(`  ${String(c).padStart(10)} ${String(d).padStart(6)}   ${(a?"accept":"REVERT").padEnd(12)} ${b?"accept":"REVERT"}`);
}
console.log("\nTOP-UP TO HEALTH -- does the deposit actually reach 150%?\n");
console.log("  collateral     debt   truncating   ceiling");
for(const [c,d] of [[1000000n,5n],[1200000n,6n],[900000n,4n],[1500001n,5n]]){
  const col=c*U, debt=d*U;
  const a=isSafeAt(col+depTrunc(col,debt,PX),debt,PX);
  const b=isSafeAt(col+depCeil (col,debt,PX),debt,PX);
  if(!b) bad++;
  console.log(`  ${String(c).padStart(10)} ${String(d).padStart(6)}   ${(a?"healthy":"STILL LOW").padEnd(12)} ${b?"healthy":"STILL LOW"}`);
}
console.log("\n"+(bad?`*** ${bad} ceiling-version failures ***`:"ceiling version: every case accepted by the contract"));
process.exit(bad?1:0);
