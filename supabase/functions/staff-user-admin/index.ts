import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.95.0";
const cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Headers":"authorization, x-client-info, apikey, content-type","Access-Control-Allow-Methods":"POST, OPTIONS","Content-Type":"application/json; charset=utf-8"};
const json=(body:unknown,status=200)=>new Response(JSON.stringify(body),{status,headers:cors});
const normId=(v:unknown)=>String(v??"").trim().toLowerCase().replace(/[^a-z0-9._-]/g,"");
const internalEmail=(id:string)=>`${id}@staff.internal`;
Deno.serve(async(req)=>{
 if(req.method==="OPTIONS")return new Response("ok",{headers:cors});
 if(req.method!=="POST")return json({error:"POST only"},405);
 try{
  const token=(req.headers.get("Authorization")||"").replace(/^Bearer\s+/i,"");
  if(!token)return json({error:"로그인이 필요합니다."},401);
  const secretKeys=JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS")||"{}");
  const secret=secretKeys.default||Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!secret)throw new Error("서버 관리자 키가 없습니다.");
  const admin=createClient(Deno.env.get("SUPABASE_URL")!,secret,{auth:{persistSession:false,autoRefreshToken:false}});
  const {data:userData,error:userError}=await admin.auth.getUser(token);
  if(userError||!userData.user)return json({error:"유효하지 않은 로그인입니다."},401);
  const publicKey=Deno.env.get("SUPABASE_ANON_KEY") || req.headers.get("apikey");
  if(!publicKey)throw new Error("공개 API 키가 없습니다.");
  const caller=createClient(Deno.env.get("SUPABASE_URL")!,publicKey,{
   accessToken:async()=>token
  });
  const gate=await caller.rpc("staff_device_access_v397");
  if(gate.error || gate.data!==true)return json({error:"등록된 기기에서 다시 로그인해 주세요."},403);
  const {data:actor,error:actorError}=await admin.from("pjt_profiles").select("id,role,approved,can_use_staff_portal,can_manage_staff_users").eq("id",userData.user.id).maybeSingle();
  if(actorError)throw actorError;
  if(!actor)return json({error:"등록된 직원 정보를 찾을 수 없습니다."},403);
  const body=await req.json(); const action=String(body.action||"create");
  const canAdminManage=!!actor.approved&&actor.role==="admin"&&!!actor.can_use_staff_portal&&!!actor.can_manage_staff_users;

  if(action==="reset_password"){
   const targetId=String(body.user_uuid||"").trim(); if(!targetId)return json({error:"대상 사용자가 없습니다."},400);
   const selfTarget=targetId===userData.user.id;
   if(!selfTarget&&!canAdminManage)return json({error:"비밀번호는 본인 또는 관리자만 변경할 수 있습니다."},403);
   const password=String(body.password||""); if(password.length<8)return json({error:"비밀번호는 8자 이상 입력하세요."},400);
   const {error}=await admin.auth.admin.updateUserById(targetId,{password}); if(error)throw error;
   return json({ok:true,self:selfTarget});
  }

  if(!canAdminManage)return json({error:"사용자 관리 권한이 필요합니다."},403);

  if(action==="create"){
   const employeeId=normId(body.employee_id), password=String(body.password||""), name=String(body.name||"").trim(), phone=String(body.phone||"").trim();
   const role=body.role==="admin"?"admin":"viewer"; const approved=body.approved!==false; const p=body.permissions||{};
   if(employeeId.length<3)return json({error:"ID는 영문/숫자 기준 3자 이상 입력하세요."},400);
   if(password.length<8)return json({error:"비밀번호는 8자 이상 입력하세요."},400);
   if(!name)return json({error:"사원명을 입력하세요."},400);
   const email=internalEmail(employeeId);
   const {data:created,error:createError}=await admin.auth.admin.createUser({email,password,email_confirm:true,user_metadata:{employee_id:employeeId,name,phone}});
   if(createError)return json({error:createError.message},400);
   const all=role==="admin";
   const moneyCreate=all||!!p.can_create_money, moneyEdit=all||!!p.can_edit_money;
   const moneyView=all||!!p.can_view_money||moneyCreate||moneyEdit;
   const siteCreate=all||!!p.can_create_staff_sites||moneyCreate, siteEdit=all||!!p.can_edit_staff_sites||moneyEdit;
   const siteView=all||p.can_view_staff_sites!==false||siteCreate||siteEdit||moneyView;
   const profile={id:created.user.id,user_id:employeeId,role,approved,name,phone,email,
    can_use_staff_portal:all?true:p.can_use_staff_portal!==false,
    can_view_staff_sites:siteView,
    can_view_staff_unwritten:all||!!p.can_view_staff_unwritten,
    can_create_staff_sites:siteCreate,
    can_edit_staff_sites:siteEdit,
    can_export_staff_sites:all?true:!!p.can_export_staff_sites,
    can_view_money:moneyView,
    can_create_money:moneyCreate,
    can_edit_money:moneyEdit,
    can_import_staff_sites:all?true:!!p.can_import_staff_sites,
    can_manage_staff_users:all?true:!!p.can_manage_staff_users,
    can_view_staff_sales:all?true:!!p.can_view_staff_sales,
    can_export_staff_sales:all?true:!!p.can_export_staff_sales,
    can_print_staff_sales:all?true:!!p.can_print_staff_sales,
    can_view_report:all?true:p.can_view_report!==false,
    can_view_sales:all,can_print_sales:all,
    can_view_sales_work:all?true:!!p.can_view_sales_work,can_create_sales_work:all?true:!!p.can_create_sales_work,can_edit_sales_work:all?true:!!p.can_edit_sales_work,
    can_view_inspection:all?true:!!p.can_view_inspection,can_create_inspection:all?true:!!p.can_create_inspection,can_edit_inspection:all?true:!!p.can_edit_inspection,
    can_view_management:all?true:!!p.can_view_management,can_create_management:all?true:!!p.can_create_management,can_edit_management:all?true:!!p.can_edit_management,
    updated_at:new Date().toISOString()};
   const {error:profileError}=await admin.from("pjt_profiles").upsert(profile,{onConflict:"id"});
   if(profileError){await admin.auth.admin.deleteUser(created.user.id);throw profileError}
   return json({ok:true,id:created.user.id,employee_id:employeeId,name,role});
  }

  const targetId=String(body.user_uuid||"").trim(); if(!targetId)return json({error:"대상 사용자가 없습니다."},400);
  if(action==="delete"){
   if(targetId===userData.user.id)return json({error:"현재 로그인한 관리자 계정은 삭제할 수 없습니다."},400);
   const {error}=await admin.auth.admin.deleteUser(targetId); if(error)throw error; return json({ok:true});
  }
  return json({error:"지원하지 않는 작업입니다."},400);
 }catch(error){console.error(error);return json({error:error instanceof Error?error.message:String(error)},500)}
});
