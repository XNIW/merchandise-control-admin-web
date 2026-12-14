import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {runInNewContext} from "node:vm";
import test from "node:test";
import ts from "typescript";
import {load} from "./helpers/payment-history-harness.mjs";
import {movementRead,shopMovementRead,movementQuery} from "./helpers/history-movement-fixture.mjs";
const id=n=>`10000000-0000-4000-8000-${String(n).padStart(12,"0")}`;
const caps={capabilities:{read:true,import:true,cancel:true,export:true,migrate:true},runtime:null};
function module(path,imports){const m={exports:{}};runInNewContext(ts.transpileModule(readFileSync(path,"utf8"),{compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2022}}).outputText,{module:m,exports:m.exports,Error,Response,TextDecoder,Uint8Array,URL,require(name){if(name==="server-only")return {};if(name in imports)return imports[name];if(name==="./ledger-contract")return load("src/server/payment-history/ledger-contract.ts");if(name==="./wire-contract")return load("src/server/payment-history/wire-contract.ts");throw Error("unexpected dependency "+name);}});return m.exports;}
function setup(){
 const calls=[],access={status:"ready",principalKind:"pos_staff_manager",selectedShop:{shopId:id(1)},principal:{kind:"pos_staff_manager",roleKey:"pos_admin",staff:{staffId:id(2)},staffWebSession:{sessionId:id(3),sessionTokenHash:"sha256:"+"a".repeat(64),credentialVersion:7}}};
 let answer=(op)=>({data:{ok:true,shop_id:id(1),actor:{kind:access.principalKind,id:id(2),session_id:id(3),credential_version:7},result:op==="capabilities"?caps:{upload_id:id(4),state:"verified",file_name:"synthetic.xlsx",sha256:"a".repeat(64),byte_length:"100"}},error:null});
 const db={async rpc(name,args){calls.push({name,args});return answer(args.p_operation);}};
 const boundary=module("src/server/payment-history/request-boundary.ts",{"@/lib/supabase/admin":{createSupabaseAdminClient:()=>db},"@/lib/supabase/server":{createSupabaseServerClient:async()=>null},"@/server/platform-admin/authz":{authorizeCurrentPlatformAdmin:async()=>({status:"unauthorized"})},"@/server/shop-admin/data-access":{async resolveShopAdminDataAccess(options){calls.push({resolve:options});return access;}}});
 return {calls,access,boundary,setAnswer(fn){answer=fn;}};
}

for(const operation of ["movements","movements_export"])test(operation+" uses only its named reader with the exact current staff scope",async()=>{
 const x=setup();x.setAnswer(op=>({data:{ok:true,shop_id:id(1),actor:{kind:"pos_staff_manager",id:id(2),session_id:id(3),credential_version:7},result:op==="capabilities"?caps:shopMovementRead()},error:null}));
 const result=await x.boundary.historyRequest(x.access,operation,movementQuery());
 assert.equal(x.calls[0].name,"payment_history_movements_v1");assert.equal(x.calls[0].args.p_operation,operation==="movements"?"read":"export");
 assert.equal(x.calls[0].args.p_staff_web_session_id,id(3));assert.equal(x.calls[1].args.p_operation,"capabilities");
 assert.equal(result.totals.matched_count,"2");assert.equal(result.rows.length,1);
});
test("malformed movement scope is rejected before any privileged query",async()=>{
 const x=setup();await assert.rejects(()=>x.boundary.historyRequest(x.access,"movements",{...movementQuery(),actor_id:id(99)}),e=>e.code==="history_view_input_invalid");assert.equal(x.calls.length,0);
});
test("movement export rechecks export permission independently of read permission",async()=>{
 const x=setup();x.setAnswer(op=>({data:{ok:true,shop_id:id(1),actor:{kind:"pos_staff_manager",id:id(2),session_id:id(3),credential_version:7},result:op==="capabilities"?{...caps,capabilities:{...caps.capabilities,export:false}}:shopMovementRead()},error:null}));
 await assert.rejects(()=>x.boundary.historyRequest(x.access,"movements_export",movementQuery()),e=>e.code==="history_access_denied");
});
test("a changed movement snapshot is distinct from a rejected financial commit",async()=>{
 const x=setup();x.setAnswer(()=>({data:null,error:{code:"40001",message:"PRIVATE_SENTINEL"}}));
 await assert.rejects(()=>x.boundary.historyRequest(x.access,"movements",movementQuery()),e=>e.code==="history_view_changed"&&!e.message.includes("PRIVATE"));assert.equal(x.calls.length,1);
});
test("boundary derives exact shop/staff/lease/version and publishes a closed projection",async()=>{const x=setup();await x.boundary.historyRequest(x.access,"upload_status",{upload_id:id(4)});assert.equal(x.calls.length,2);assert.equal(x.calls[0].name,"payment_history_request_v1");assert.equal(x.calls[0].args.p_shop_id,id(1));assert.equal(x.calls[0].args.p_staff_id,id(2));assert.equal(x.calls[0].args.p_staff_web_session_id,id(3));assert.equal(x.calls[0].args.p_credential_version,7);assert.equal(x.calls[1].args.p_operation,"capabilities");});
test("cross-shop resolver drift is rejected before any privileged query",async()=>{const x=setup();x.access.selectedShop.shopId=id(99);await assert.rejects(()=>x.boundary.demandHistoryAccess(id(1)),/history_access_denied/);assert.equal(x.calls.filter(c=>c.name).length,0);assert.equal(x.calls[0].resolve.strictRequestedShop,true);});
test("courier never enters the financial boundary",async()=>{const x=setup();x.access.principal.roleKey="courier";await assert.rejects(()=>x.boundary.demandHistoryAccess(id(1)),/history_access_denied/);assert.equal(x.calls.filter(c=>c.name).length,0);});
test("unknown operation cannot select an RPC or table adapter",async()=>{const x=setup();await assert.rejects(()=>x.boundary.historyRequest(x.access,"worker",{}),/history_operation_invalid/);assert.equal(x.calls.length,0);});
for(const mutation of [d=>d.shop_id=id(99),d=>d.actor.id=id(99),d=>d.actor.session_id=id(99),d=>d.actor.credential_version=8,d=>d.actor.token_hash="PRIVATE_SENTINEL",d=>d.lease_token=id(99),d=>d.result.credential_hash="PRIVATE_SENTINEL"])
 test(`mismatched or expanded SQL DTO rejected ${mutation.toString()}`,async()=>{const x=setup();x.setAnswer(()=>{const data={ok:true,shop_id:id(1),actor:{kind:"pos_staff_manager",id:id(2),session_id:id(3),credential_version:7},result:structuredClone(caps)};mutation(data);return {data,error:null};});await assert.rejects(()=>x.boundary.historyRequest(x.access,"capabilities"),/history_response_invalid/);});
test("revocation between SQL read and publication prevents a stale DTO",async()=>{const x=setup();x.setAnswer(op=>({data:{ok:true,shop_id:id(1),actor:{kind:"pos_staff_manager",id:id(2),session_id:id(3),credential_version:7},result:op==="capabilities"?{...caps,capabilities:{...caps.capabilities,read:false}}:{upload_id:id(4),state:"verified",file_name:"synthetic.xlsx",sha256:"a".repeat(64),byte_length:"100"}},error:null}));await assert.rejects(()=>x.boundary.historyRequest(x.access,"upload_status",{upload_id:id(4)}),/history_access_denied/);});
test("missing RPC remains unavailable and never falls back to privileged tables",async()=>{const x=setup();x.setAnswer(()=>({data:null,error:{code:"PGRST202",message:"PRIVATE_SENTINEL"}}));await assert.rejects(()=>x.boundary.historyRequest(x.access,"capabilities"),error=>error.code==="history_unavailable"&&!error.message.includes("PRIVATE"));assert.equal(x.calls.length,1);});
function route(){let calls=0;class RequestError extends Error{constructor(code,status){super(code);this.code=code;this.status=status;}}
 const handler=module("src/app/api/shop/payment-history/route.ts",{"@/server/payment-history/request-boundary":{HISTORY_OPERATIONS:["read"],HistoryRequestError:RequestError,async demandHistoryAccess(){calls++;return {};},async historyRequest(){calls++;return {rows:[]};},async historyUploadUrl(){throw Error("unexpected");}}});
 const request=(body,headers={})=>new Request("https://admin.example/api/shop/payment-history",{method:"POST",headers:{Origin:"https://admin.example","Content-Type":"application/json","X-History-Request":"1",...headers},body:typeof body==="string"?body:JSON.stringify(body)});
 return {handler,request,get calls(){return calls;}};
}
for(const headers of [{Origin:"https://other.example"},{Origin:"null"},{"Sec-Fetch-Site":"cross-site"},{"X-History-Request":"0"},{"Content-Type":"text/plain"}])test("HTTP origin/content guards reject before identity resolution "+JSON.stringify(headers),async()=>{const x=route(),r=await x.handler.POST(x.request({shop_id:id(1),operation:"read"},headers));assert.ok([400,403].includes(r.status));assert.equal(x.calls,0);});
test("actual chunk size is bounded independently of Content-Length",async()=>{const x=route(),r=await x.handler.POST(x.request("x".repeat(65537),{"Content-Length":"1"}));assert.equal(r.status,413);assert.equal(x.calls,0);});
test("extra browser actor/scope fields cannot reach a trusted financial operation",async()=>{const x=route(),r=await x.handler.POST(x.request({shop_id:id(1),operation:"read",staff_id:id(9)}));assert.equal(r.status,400);assert.equal(x.calls,0);});
test("HTTP read returns no-store and a guarded response",async()=>{const x=route(),r=await x.handler.POST(x.request({shop_id:id(1),operation:"read"}));assert.equal(r.status,200);assert.equal(r.headers.get("cache-control"),"no-store");assert.equal(x.calls,2);});

test("the shop boundary rejects an overprivileged movement DTO before publication",async()=>{
 const x=setup();
 x.setAnswer(op=>({data:{ok:true,shop_id:id(1),actor:{kind:"pos_staff_manager",id:id(2),session_id:id(3),credential_version:7},result:op==="capabilities"?caps:movementRead()},error:null}));
 await assert.rejects(()=>x.boundary.historyRequest(x.access,"movements",movementQuery()),/history_response_invalid/);
});
