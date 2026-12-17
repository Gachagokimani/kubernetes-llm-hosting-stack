"""Gateway routes for the internal .NET calendar provider. No credentials enter the browser."""
import json
import os
import time
from threading import Lock
from collections import deque
import urllib.error
import urllib.parse
import urllib.request
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import RedirectResponse
from pydantic import BaseModel, Field
from ops import owner, same_origin

router=APIRouter()
URL=os.getenv("ILA_BOOKING_URL","http://ila-booking-dotnet:8080")
KEY=os.getenv("ILA_INTERNAL_KEY","")
reserve_times=deque()
rate_lock=Lock()

def forward(path,body=None):
    if len(KEY)<24: raise HTTPException(503,"Booking service is not configured")
    req=urllib.request.Request(URL+path,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"X-ILA-Internal-Key":KEY,"Content-Type":"application/json"})
    try:
        with urllib.request.urlopen(req,timeout=65) as resp: return json.loads(resp.read(250_000))
    except urllib.error.HTTPError as exc:
        try: detail=json.loads(exc.read(4096)).get("detail","Calendar request failed.")
        except Exception: detail="Calendar request failed."
        raise HTTPException(exc.code if exc.code in (400,401,403,409,429,503) else 503,str(detail)[:240])
    except Exception: raise HTTPException(503,"Booking service is unavailable.")

@router.get("/api/admin/calendar")
def status(_:str=Depends(owner)):
    return forward("/status")

@router.post("/api/admin/calendar/connect")
def connect(session:str=Depends(owner)):
    return forward("/oauth/start",{"session":session})

@router.get("/api/booking/google/callback")
def google_callback(request:Request, session:str=Depends(owner), code:str="", state:str="", error:str=""):
    # State + session binding + PKCE are verified by the .NET service.
    if error: return RedirectResponse("/admin?calendar=denied",status_code=303)
    try:
        forward("/oauth/callback",{"code":code,"state":state,"session":session})
    except HTTPException:
        return RedirectResponse("/admin?calendar=failed",status_code=303)
    return RedirectResponse("/admin?calendar=connected",status_code=303)

@router.get("/api/booking/availability")
def availability(date:str=""):
    return forward("/availability?"+urllib.parse.urlencode({"date":date}) if date else "/availability")

class Reservation(BaseModel):
    start:str=Field(max_length=64)
    name:str=Field(min_length=1,max_length=100)
    email:str=Field(min_length=3,max_length=254)
    request_id:str=Field(min_length=36,max_length=36)
class Cancel(BaseModel):
    booking_id:str=Field(max_length=100)
    cancel_token:str=Field(max_length=128)

@router.post("/api/booking/reserve")
def reserve(data:Reservation,request:Request):
    same_origin(request)
    with rate_lock:
        now=time.monotonic()
        while reserve_times and reserve_times[0]<now-600: reserve_times.popleft()
        if len(reserve_times)>=8: raise HTTPException(429,"Booking rate limit reached; try again later.")
        reserve_times.append(now)
    return forward("/reserve",{"start":data.start,"name":data.name,"email":data.email,"requestId":data.request_id})

@router.post("/api/booking/cancel")
def cancel(data:Cancel,request:Request):
    same_origin(request)
    return forward("/cancel",{"bookingId":data.booking_id,"cancelToken":data.cancel_token})
