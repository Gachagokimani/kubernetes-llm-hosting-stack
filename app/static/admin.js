"use strict";
const $=id=>document.getElementById(id);
let challenge=null,source=null,timer=null,active=false;
async function api(url,data){
 const options={cache:"no-store",credentials:"same-origin"};
 if(data!==undefined){options.method="POST";options.headers={"Content-Type":"application/json"};options.body=JSON.stringify(data);}
 const res=await fetch(url,options);
 let j={};try{j=await res.json();}catch{}
 if(!res.ok){const e=new Error(typeof j.detail==="string"?j.detail:"Request failed ("+res.status+")");e.status=res.status;throw e;}
 return j;
}
const div=(cls,text)=>{let e=document.createElement("div");e.className=cls||"";if(text!==undefined)e.textContent=text;return e};
const value=(n,unit="")=>n===null||n===undefined?"—":Number(n).toLocaleString(undefined,{maximumFractionDigits:1})+unit;
function set(id,text){$(id).textContent=text;}
function close(){active=false;source?.close();source=null;clearInterval(timer);timer=null;$("console").hidden=true;$("gate").hidden=false;$("pin-form").hidden=false;$("otp-form").hidden=true;challenge=null;}
function start(){
 if(active)return;active=true;$("gate").hidden=true;$("console").hidden=false;
 source=new EventSource("/api/admin/stream");
 source.onopen=()=>set("stream-state","Live event stream");
 source.onmessage=e=>{try{engagement(JSON.parse(e.data));}catch{}};
 source.onerror=async()=>{set("stream-state","Stream reconnecting");try{await api("/api/admin/me");}catch(e){if(e.status===401)close();}};
 Promise.allSettled([resources(),calendar()]);
 timer=setInterval(()=>{resources();calendar();},15000);
}
function engagement(d){
 set("total",d.total);set("sessions",d.sessions);set("latency",value(d.avg_ms," ms"));
 const bars=$("hour-chart");bars.replaceChildren();
 const maximum=Math.max(1,...d.timeline.map(x=>x.count));
 bars.setAttribute("aria-label",d.timeline.map(x=>new Date(x.hour*1000).toISOString().slice(11,16)+" UTC: "+x.count).join(", "));
 for(const h of d.timeline){const b=div("bar");b.style.height=Math.max(2,h.count/maximum*100)+"%";b.title=new Date(h.hour*1000).toISOString().slice(11,16)+" UTC · "+h.count;bars.append(b);}
 const modes=$("mode-chart");modes.replaceChildren();
 for(const m of d.modes){const wrap=div("mode"),l=div("mode-label"),name=div("",m.mode),n=div("",String(m.count));l.append(name,n);const track=div("track"),fill=div("fill");fill.style.width=(m.count/Math.max(1,d.total)*100)+"%";track.append(fill);wrap.append(l,track);modes.append(wrap);}
 if(!d.modes.length)modes.textContent="No recorded engagements yet.";
 $("feed").textContent=d.events.map(e=>`${new Date(e.ts*1000).toISOString()}  ${e.mode.padEnd(10)}  HTTP ${e.status}  ${e.latency_ms}ms  rev=${e.revision??"-"}  sources=${e.sources}  session=${e.session}`).join("\n")||"Waiting for ILA requests…";
}
function bar(label,current,limit,unit){
 const out=div("mode"),l=div("mode-label");l.append(div("",label),div("",value(current,unit)+" / "+value(limit,unit)));const tr=div("track"),f=div("fill");f.style.width=current!=null&&limit>0?Math.min(100,current/limit*100)+"%":"0%";tr.append(f);out.append(l,tr);return out;
}
async function resources(){
 if(!active)return;
 try{
  const d=await api("/api/admin/resources");
  set("ready",d.pods.filter(p=>p.ready).length+" / "+d.pods.length);
  set("metrics-status",d.metrics_available?"Metrics API available. Usage is measured; request/limit are configured.":"Metrics API unavailable. Requests, limits and node allocatable values are shown; actual usage is not measured.");
  const nodes=$("nodes");nodes.replaceChildren();
  for(const n of d.nodes){const card=div("node"),h=document.createElement("h3");h.textContent=n.name+" · "+(n.ready?"Ready":"Not ready");card.append(h,bar("Memory",n.usage_mib,n.allocatable_mib," MiB"),bar("CPU",n.usage_cpu_m,n.allocatable_cpu_m," m"));nodes.append(card);}
  set("workload-summary",d.deployments.map(x=>x.name+" "+x.ready+"/"+x.desired).join(" · ")+" | "+d.services.map(x=>x.name+" "+x.type).join(" · "));
  const rows=$("pods");rows.replaceChildren();
  for(const p of d.pods)for(const c of p.containers){const tr=document.createElement("tr");for(const val of [p.name+" / "+c.name,p.node,p.phase+(p.ready?" · Ready":""),value(c.cpu_m," m"),value(c.memory_mib," MiB"),value(c.memory_request_mib," MiB")+" / "+value(c.memory_limit_mib," MiB"),p.restarts]){const td=document.createElement("td");td.textContent=val;tr.append(td);}rows.append(tr);}
  const claims=$("claims");claims.replaceChildren();for(const p of d.pvcs){const el=div("claim");el.append(div("",p.name),div("",[p.phase,p.storage,p.storage_class].filter(Boolean).join(" · ")));claims.append(el);}
 }catch(e){set("metrics-status",e.message);if(e.status===401)close();}
}
async function calendar(){
 if(!active)return;
 try{const d=await api("/api/admin/calendar");set("calendar-status",!d.configured?"OAuth client not configured. Set up Google Cloud and rerun the deployment configuration.":d.token_stored?"Linked locally. Check the visitor calendar to verify current provider access.":"Ready for Google authorization.");$("connect").disabled=!d.configured;}
 catch(e){set("calendar-status",e.message);$("connect").disabled=true;}
}
$("pin-form").addEventListener("submit",async e=>{
 e.preventDefault();const btn=e.target.querySelector("button");btn.disabled=true;
 try{const d=await api("/api/admin/challenge",{pin:$("pin").value});challenge=d.challenge;$("pin").value="";$("pin-form").hidden=true;$("otp-form").hidden=false;set("login-status","Check your owner email. Code expires in five minutes.");$("otp").focus();}
 catch(e){set("login-status",e.message);}finally{btn.disabled=false;}
});
$("otp-form").addEventListener("submit",async e=>{
 e.preventDefault();const btn=e.target.querySelector("button");btn.disabled=true;
 try{await api("/api/admin/verify",{challenge,otp:$("otp").value});$("otp").value="";challenge=null;set("login-status","");start();}catch(e){set("login-status",e.message);}finally{btn.disabled=false;}
});
$("reset-code").onclick=()=>{challenge=null;$("otp").value="";$("otp-form").hidden=true;$("pin-form").hidden=false;};
$("logout").onclick=async()=>{try{await api("/api/admin/logout",{});}finally{close();$("otp-form").hidden=true;$("pin-form").hidden=false;}};
$("refresh-resources").onclick=resources;
$("connect").onclick=async()=>{try{const r=await api("/api/admin/calendar/connect",{});const u=new URL(r.url);if(u.origin!=="https://accounts.google.com")throw Error("Invalid authorization destination");location.assign(u.href);}catch(e){set("calendar-status",e.message);}};
api("/api/admin/me").then(start).catch(()=>{});
