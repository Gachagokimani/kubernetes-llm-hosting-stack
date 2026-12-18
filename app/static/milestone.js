/* ILA milestone: accessible, structured responses and real Google availability. */
"use strict";
function ilaSessionId(){
 try{let id=sessionStorage.getItem("ila_sid");if(!id){id=crypto.randomUUID().replaceAll("-","");sessionStorage.setItem("ila_sid",id);}return id;}catch{return "";}
}
function safeInline(parent,content){
 const chunks=String(content).split(/(\*\*[^*\n]+\*\*|`[^`\n]+`)/g);
 for(const part of chunks){
  if(part.startsWith("**")&&part.endsWith("**")){const b=document.createElement("strong");b.textContent=part.slice(2,-2);parent.append(b);}
  else if(part.startsWith("`")&&part.endsWith("`")){const c=document.createElement("code");c.textContent=part.slice(1,-1);parent.append(c);}
  else parent.append(document.createTextNode(part));
 }
}
function structuredResponse(el,role,text,meta){
 if(role==="user"){el.textContent="You: "+text;return;}
 el.classList.add("ila-response");
 const author=document.createElement("div");author.className="ila-response-author";author.textContent="ILA";el.append(author);
 if(!meta){const p=document.createElement("p");p.textContent=text;el.append(p);return;}
 if(meta.startsWith("reference")){
  const heading=document.createElement("h4");heading.textContent="Technical reference";el.append(heading);
  const pieces=String(text).match(/^[^.]+\.(?:\s+|$)/);
  const p=document.createElement("p");
  if(pieces){const strong=document.createElement("strong");strong.textContent=pieces[0].trim();p.append(strong);el.append(p);const rest=document.createElement("p");safeInline(rest,text.slice(pieces[0].length));el.append(rest);}
  else{safeInline(p,text);el.append(p);}return;
 }
 if(meta.startsWith("profile")&&String(text).includes("\n")){
  for(const section of String(text).split(/\n\n+/)){
   const lines=section.split("\n"),title=document.createElement("h4");
   if(lines.length>1){title.textContent=lines.shift();el.append(title);}
   const p=document.createElement("p");safeInline(p,lines.join("\n"));el.append(p);
  }
  return;
 }
 let list=null,code=null;
 for(let line of String(text).split("\n")){
  if(line.startsWith("```")){if(code){code=null;}else{code=document.createElement("pre");el.append(code);}list=null;continue;}
  if(code){code.textContent+=line+"\n";continue;}
  if(/^\s*[-*]\s+/.test(line)){
   if(!list){list=document.createElement("ul");el.append(list);}
   const li=document.createElement("li");safeInline(li,line.replace(/^\s*[-*]\s+/,""));list.append(li);continue;
  }
  list=null;if(!line.trim())continue;
  const h=/^#{1,4}\s+/.test(line);
  const p=document.createElement(h?"h4":"p");safeInline(p,line.replace(/^#{1,4}\s+/,""));el.append(p);
 }
}
const bookingState={slot:null,receipt:null,key:null};
const B=id=>document.getElementById(id);
const Nairobi="Africa/Nairobi";
function localDate(d){const parts=Object.fromEntries(new Intl.DateTimeFormat("en-CA",{timeZone:Nairobi,year:"numeric",month:"2-digit",day:"2-digit"}).formatToParts(d).map(p=>[p.type,p.value]));return parts.year+"-"+parts.month+"-"+parts.day;}
function clock(s){return new Intl.DateTimeFormat("en-GB",{timeZone:Nairobi,hour:"2-digit",minute:"2-digit",hour12:false}).format(new Date(s));}
async function bookingApi(path,data){
 const opts={cache:"no-store"};
 if(data!==undefined){opts.method="POST";opts.headers={"Content-Type":"application/json"};opts.body=JSON.stringify(data);}
 const res=await fetch(path,opts),j=await res.json();
 if(!res.ok)throw Error(typeof j.detail==="string"?j.detail:"Calendar request failed.");
 return j;
}
function status(text){B("booking-status").textContent=text;}
function clearSlot(){bookingState.slot=null;bookingState.key=null;B("reserve").disabled=true;B("selected-slot").textContent="Select a free future slot.";}
async function loadCalendar(){
 clearSlot();B("slots").replaceChildren();B("future-dates").replaceChildren();status("Checking live Google Calendar…");
 try{
  const r=await bookingApi("/api/booking/availability?date="+encodeURIComponent(B("booking-date").value));
  status("Live Google Calendar · "+r.timezone+" · "+r.duration_minutes+" minute sessions");
  for(const s of r.slots){
   const btn=document.createElement("button");btn.type="button";btn.className="slot "+s.status;
   btn.textContent=clock(s.start)+"–"+clock(s.end)+" · "+(s.status==="available"?"Free":s.status==="occupied"?"Occupied":"Unavailable");
   btn.disabled=s.status!=="available";
   btn.onclick=()=>{
    bookingState.slot=s;bookingState.key=crypto.randomUUID();B("reserve").disabled=false;
    for(const b of B("slots").children)b.setAttribute("aria-pressed",String(b===btn));
    B("selected-slot").textContent=r.date+" · "+clock(s.start)+"–"+clock(s.end)+" Nairobi time";
   };
   B("slots").append(btn);
  }
  for(const d of r.future.filter(d=>d.date!==r.date)){
   const btn=document.createElement("button");btn.type="button";btn.className="future-date";btn.textContent=d.date+" · "+d.available+" free";
   btn.onclick=()=>{B("booking-date").value=d.date;loadCalendar();};B("future-dates").append(btn);
  }
  if(!r.slots.some(s=>s.status==="available"))status("No bookable time on this date. Choose a future date below.");
 }catch(e){status(e.message);}
}
document.addEventListener("DOMContentLoaded",()=>{
 const today=localDate(new Date());const date=B("booking-date");
 if(!date)return;
 date.value=today;date.min=today;
 date.onchange=loadCalendar;B("calendar-load").onclick=loadCalendar;
 B("booking-form").onsubmit=async e=>{
  e.preventDefault();if(!bookingState.slot||!bookingState.key)return;
  B("reserve").disabled=true;status("Rechecking your selected time and creating the calendar event…");
  try{
   const r=await bookingApi("/api/booking/reserve",{start:bookingState.slot.start,name:B("booking-name").value.trim(),email:B("booking-email").value.trim(),request_id:bookingState.key});
   if(!r.confirmed)throw Error("Google did not confirm the booking.");
   bookingState.receipt=r;B("cancel-booking").hidden=false;status("Confirmed: "+localDate(new Date(r.start))+" · "+clock(r.start)+"–"+clock(r.end)+" Nairobi time. An invitation was requested.");
   B("booking-name").value="";B("booking-email").value="";clearSlot();
  }catch(e){status(e.message);B("reserve").disabled=false;}
 };
 B("cancel-booking").onclick=async()=>{
  if(!bookingState.receipt||!confirm("Cancel this confirmed calendar session?"))return;
  try{const r=await bookingApi("/api/booking/cancel",{booking_id:bookingState.receipt.booking_id,cancel_token:bookingState.receipt.cancel_token});
   if(r.cancelled){bookingState.receipt=null;B("cancel-booking").hidden=true;status("Session cancelled.");}
  }catch(e){status(e.message);}
 };
 const trigger=B("ila-book-trigger");if(trigger)trigger.onclick=()=>{if(typeof closeBlowout==="function")closeBlowout();B("book-session").scrollIntoView({behavior:"smooth"});loadCalendar();};
 // Profile editor now uses the authenticated cookie; never solicit the previous bearer token.
 fetch("/api/admin/me",{cache:"no-store"}).then(r=>{
  const editor=B("profile-editor");if(editor&&r.ok)editor.querySelector(".ila-editor")?.removeAttribute("hidden");
 }).catch(()=>{});
});


/* ILA_OWNER_VISIBILITY */
window.addEventListener("pageshow", async () => {
    const editor = document.getElementById("profile-editor");
    if (!editor) return;

    editor.hidden = true;

    try {
        const response = await fetch("/api/admin/me", {
            cache: "no-store",
            credentials: "same-origin"
        });

        if (!response.ok) return;

        const identity = await response.json();

        if (identity.authenticated === true && identity.role === "owner") {
            editor.hidden = false;
            editor.querySelector(".ila-editor")?.removeAttribute("hidden");
        }
    } catch {
        editor.hidden = true;
    }
});


/* ILA_TRANSCRIPT_ACTION */
document.addEventListener("DOMContentLoaded", () => {
    const anchor = document.getElementById("clear-chat");
    if (!anchor || document.getElementById("download-chat-pdf")) return;

    const button = document.createElement("button");
    button.type = "button";
    button.id = "download-chat-pdf";
    button.className = "expand-btn";
    button.textContent = "Download chat PDF";
    anchor.after(button);

    button.onclick = async () => {
        let messages = [];
        const chat = document.getElementById("chat");

        if (typeof history !== "undefined" && Array.isArray(history)) {
            messages = history;
        } else if (chat) {
            messages = Array.from(chat.children).map(el => ({
                role: /^You:/i.test(el.textContent.trim()) ? "user" : "assistant",
                text: el.textContent.trim()
            }));
        }

        messages = messages.filter(m =>
            ["user","assistant"].includes(m.role) && m.text
        ).slice(-20).map(m => ({
            role:m.role,text:String(m.text).slice(0,8000)
        }));

        if (!messages.length) return;

        button.disabled = true;
        button.textContent = "Preparing PDF...";

        try {
            const response = await fetch("/api/transcript/pdf", {
                method:"POST",
                headers:{"Content-Type":"application/json"},
                body:JSON.stringify({messages})
            });

            if (!response.ok) throw Error("PDF generation failed");

            const url = URL.createObjectURL(await response.blob());
            const link = document.createElement("a");
            link.href = url;
            link.download = "ILA-transcript.pdf";
            link.click();
            setTimeout(() => URL.revokeObjectURL(url),1000);
            button.textContent = "Download chat PDF";
        } catch {
            button.textContent = "Retry PDF download";
        } finally {
            button.disabled = false;
        }
    };
});
