using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Mail;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

var builder = WebApplication.CreateBuilder(args);
builder.Logging.SetMinimumLevel(LogLevel.Warning);
builder.Services.AddSingleton<GoogleCalendar>();
builder.Services.AddSingleton<ICalendarProvider>(s => s.GetRequiredService<GoogleCalendar>());
var app = builder.Build();
var internalKey = Environment.GetEnvironmentVariable("ILA_INTERNAL_KEY") ?? "";
app.Use(async (ctx, next) =>
{
    if (ctx.Request.Path != "/health" &&
        (internalKey.Length < 24 || !CryptographicOperations.FixedTimeEquals(
            Encoding.UTF8.GetBytes(internalKey),
            Encoding.UTF8.GetBytes(ctx.Request.Headers["X-ILA-Internal-Key"].ToString()))))
    { ctx.Response.StatusCode = 401; return; }
    try { await next(ctx); }
    catch (CalendarError e)
    {
        ctx.Response.StatusCode = e.Status;
        await ctx.Response.WriteAsJsonAsync(new { detail = e.Message });
    }
    catch (Exception)
    {
        ctx.Response.StatusCode = 503;
        await ctx.Response.WriteAsJsonAsync(new { detail = "Calendar provider is temporarily unavailable." });
    }
});
app.MapGet("/health", () => Results.Ok(new { status = "healthy" }));
app.MapGet("/status", (GoogleCalendar g) => Results.Ok(g.Status()));
app.MapPost("/oauth/start", (OwnerRequest r, GoogleCalendar g) => Results.Ok(new { url = g.Start(r.Session) }));
app.MapPost("/oauth/callback", async (OAuthCallback r, GoogleCalendar g) =>
{
    await g.Connect(r); return Results.Ok(new { connected = true });
});
app.MapGet("/availability", async (string? date, ICalendarProvider provider) =>
    Results.Ok(await provider.Availability(date)));
app.MapPost("/reserve", async (Reservation r, ICalendarProvider provider) =>
    Results.Ok(await provider.Reserve(r)));
app.MapPost("/cancel", async (Cancellation r, ICalendarProvider provider) =>
    Results.Ok(await provider.Cancel(r)));
app.Run();

record OwnerRequest(string Session);
record OAuthCallback(string Code, string State, string Session);
record Reservation(string Start, string Name, string Email, string RequestId);
record Cancellation(string BookingId, string CancelToken);
record Slot(string Start, string End, string Status);
record Busy(DateTimeOffset Start, DateTimeOffset End);
record PendingAuth(string Verifier, string Session, DateTimeOffset Expires);
class CalendarError(int status, string message) : Exception(message) { public int Status { get; } = status; }

// Outlook will be an additional implementation of this provider boundary.
interface ICalendarProvider
{
    Task<object> Availability(string? date);
    Task<object> Reserve(Reservation request);
    Task<object> Cancel(Cancellation request);
}

sealed class GoogleCalendar : ICalendarProvider
{
    private readonly HttpClient http = new() { Timeout = TimeSpan.FromSeconds(12) };
    private readonly SemaphoreSlim gate = new(1,1);
    private readonly ConcurrentDictionary<string,PendingAuth> pending = new();
    private readonly string clientId = Env("GOOGLE_CLIENT_ID");
    private readonly string clientSecret = Env("GOOGLE_CLIENT_SECRET");
    private readonly string redirect = Env("GOOGLE_REDIRECT_URI");
    private readonly string dataDir = Env("ILA_BOOKING_DIR","/booking");
    private readonly string key = Env("ILA_INTERNAL_KEY");
    private readonly string calendar = Env("GOOGLE_CALENDAR_ID","primary");
    private readonly int startHour = IntEnv("ILA_START_HOUR",9,0,23);
    private readonly int endHour = IntEnv("ILA_END_HOUR",17,1,24);
    private readonly int duration = IntEnv("ILA_SESSION_MINUTES",30,15,120);
    private readonly int buffer = IntEnv("ILA_BUFFER_MINUTES",0,0,60);
    private readonly int horizon = IntEnv("ILA_HORIZON_DAYS",14,1,30);
    private readonly int notice = IntEnv("ILA_NOTICE_MINUTES",30,0,1440);
    private readonly TimeZoneInfo zone = TimeZoneInfo.FindSystemTimeZoneById("Africa/Nairobi");
    private string? access;
    private DateTimeOffset accessExpiry;
    private const string TokenEndpoint = "https://oauth2.googleapis.com/token";
    private const string CalendarEndpoint = "https://www.googleapis.com/calendar/v3";
    private string TokenPath => Path.Combine(dataDir,"google-refresh.enc");
    private bool Configured => clientId.Length>0 && clientSecret.Length>0 &&
        redirect.StartsWith("https://",StringComparison.Ordinal) && key.Length>=24;

    static string Env(string name,string fallback="") => Environment.GetEnvironmentVariable(name) ?? fallback;
    static int IntEnv(string name,int fallback,int min,int max) =>
        int.TryParse(Env(name),out var n) && n>=min && n<=max ? n : fallback;
    static string B64(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+','-').Replace('/','_');
    static string Escape(string s) => Uri.EscapeDataString(s);
    static string ISO(DateTimeOffset d) => d.ToUniversalTime().ToString("o",CultureInfo.InvariantCulture);
    private string EventUrl => CalendarEndpoint+"/calendars/"+Escape(calendar)+"/events";

    public object Status() => new {
        provider="google", configured=Configured, token_stored=File.Exists(TokenPath),
        timezone=zone.Id, duration_minutes=duration, start_hour=startHour,end_hour=endHour,
        buffer_minutes=buffer,horizon_days=horizon,notice_minutes=notice
    };

    public string Start(string session)
    {
        if(!Configured) throw new CalendarError(503,"Configure the Google Cloud OAuth web client first.");
        if(session.Length!=64) throw new CalendarError(401,"Owner session required.");
        var now=DateTimeOffset.UtcNow;
        foreach(var item in pending)
            if(item.Value.Expires<now) pending.TryRemove(item.Key,out _);
        if(pending.Count>16) throw new CalendarError(429,"Too many pending connections.");
        var state=B64(RandomNumberGenerator.GetBytes(32));
        var verifier=B64(RandomNumberGenerator.GetBytes(48));
        pending[state]=new(verifier,session,now.AddMinutes(10));
        var fields=new Dictionary<string,string>{
            ["client_id"]=clientId,["redirect_uri"]=redirect,["response_type"]="code",
            ["scope"]="https://www.googleapis.com/auth/calendar.freebusy https://www.googleapis.com/auth/calendar.events",
            ["access_type"]="offline",["prompt"]="consent",["state"]=state,
            ["code_challenge"]=B64(SHA256.HashData(Encoding.ASCII.GetBytes(verifier))),["code_challenge_method"]="S256"
        };
        return "https://accounts.google.com/o/oauth2/v2/auth?"+string.Join("&",fields.Select(x=>Escape(x.Key)+"="+Escape(x.Value)));
    }

    public async Task Connect(OAuthCallback r)
    {
        if(!Configured || !pending.TryRemove(r.State,out var auth) ||
           auth.Expires<DateTimeOffset.UtcNow || auth.Session!=r.Session)
            throw new CalendarError(400,"Expired or invalid Google callback. Reconnect from the owner panel.");
        if(r.Code.Length<1 || r.Code.Length>4096) throw new CalendarError(400,"Invalid authorization response.");
        await gate.WaitAsync();
        try
        {
            var token=await Exchange(new Dictionary<string,string>{
                ["code"]=r.Code,["client_id"]=clientId,["client_secret"]=clientSecret,
                ["redirect_uri"]=redirect,["grant_type"]="authorization_code",["code_verifier"]=auth.Verifier
            });
            if(!token.TryGetProperty("refresh_token",out var refresh) || string.IsNullOrEmpty(refresh.GetString()))
                throw new CalendarError(409,"Google did not supply offline access. Reconnect and grant consent.");
            SaveRefresh(refresh.GetString()!);
            SetAccess(token);
        }
        finally{gate.Release();}
    }

    private byte[] EncryptionKey() => SHA256.HashData(Encoding.UTF8.GetBytes("google-refresh:"+key));
    private void SaveRefresh(string refresh)
    {
        Directory.CreateDirectory(dataDir);
        var nonce=RandomNumberGenerator.GetBytes(12); var plain=Encoding.UTF8.GetBytes(refresh);
        var cipher=new byte[plain.Length]; var tag=new byte[16];
        using(var aes=new AesGcm(EncryptionKey(),16)) aes.Encrypt(nonce,plain,cipher,tag);
        var temp=TokenPath+".tmp";
        File.WriteAllBytes(temp,nonce.Concat(tag).Concat(cipher).ToArray());
        File.Move(temp,TokenPath,true);
        CryptographicOperations.ZeroMemory(plain);
    }
    private string ReadRefresh()
    {
        if(!Configured || !File.Exists(TokenPath)) throw new CalendarError(503,"Google Calendar is not connected.");
        try{
            var bytes=File.ReadAllBytes(TokenPath);
            if(bytes.Length<29) throw new CryptographicException();
            var plain=new byte[bytes.Length-28];
            using(var aes=new AesGcm(EncryptionKey(),16)) aes.Decrypt(bytes.AsSpan(0,12),bytes.AsSpan(28),bytes.AsSpan(12,16),plain);
            var result=Encoding.UTF8.GetString(plain);
            CryptographicOperations.ZeroMemory(plain); return result;
        }catch(Exception){throw new CalendarError(503,"Stored Google authorization is unusable. Reconnect from the owner panel.");}
    }
    private async Task<JsonElement> Exchange(Dictionary<string,string> fields)
    {
        using var response=await http.PostAsync(TokenEndpoint,new FormUrlEncodedContent(fields));
        if(!response.IsSuccessStatusCode) throw new CalendarError(503,"Google authorization failed or expired; reconnect.");
        using var doc=JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        return doc.RootElement.Clone();
    }
    private void SetAccess(JsonElement token)
    {
        access=token.GetProperty("access_token").GetString();
        accessExpiry=DateTimeOffset.UtcNow.AddSeconds(token.TryGetProperty("expires_in",out var exp)?exp.GetInt32():3600);
    }
    private async Task<string> Access()
    {
        if(access!=null && accessExpiry>DateTimeOffset.UtcNow.AddMinutes(1)) return access;
        var token=await Exchange(new Dictionary<string,string>{
            ["refresh_token"]=ReadRefresh(),["client_id"]=clientId,["client_secret"]=clientSecret,["grant_type"]="refresh_token"
        });
        SetAccess(token);
        return access ?? throw new CalendarError(503,"Google returned no access token.");
    }
    private async Task<(HttpStatusCode Status,JsonElement Body)> Google(HttpMethod method,string url,object? body=null)
    {
        using var req=new HttpRequestMessage(method,url);
        req.Headers.Authorization=new AuthenticationHeaderValue("Bearer",await Access());
        if(body!=null) req.Content=JsonContent.Create(body);
        using var resp=await http.SendAsync(req);
        var raw=await resp.Content.ReadAsStringAsync();
        if(resp.StatusCode==HttpStatusCode.Unauthorized) access=null;
        JsonElement result=default;
        if(raw.Length>0){
            using var doc=JsonDocument.Parse(raw);
            result=doc.RootElement.Clone();
        }
        return(resp.StatusCode,result);
    }
    private DateTimeOffset Local(DateOnly date,int minute)
    {
        var t=date.ToDateTime(TimeOnly.MinValue).AddMinutes(minute);
        return new DateTimeOffset(t,zone.GetUtcOffset(t));
    }
    private DateOnly Today()=>DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(DateTimeOffset.UtcNow,zone).DateTime);
    private DateOnly ParseDate(string? s)
    {
        var today=Today();
        if(s==null) return today;
        if(!DateOnly.TryParseExact(s,"yyyy-MM-dd",CultureInfo.InvariantCulture,DateTimeStyles.None,out var date) ||
            date<today || date>=today.AddDays(horizon)) throw new CalendarError(400,"Choose a date within the booking horizon.");
        return date;
    }
    private IEnumerable<(DateTimeOffset Start,DateTimeOffset End)> CandidateSlots(DateOnly day)
    {
        int end=endHour*60;
        for(int i=startHour*60;i+duration<=end;i+=duration)
            yield return(Local(day,i),Local(day,i+duration));
    }
    private async Task<List<Busy>> BusyBetween(DateTimeOffset begin,DateTimeOffset end)
    {
        var (status,body)=await Google(HttpMethod.Post,CalendarEndpoint+"/freeBusy",
            new {timeMin=ISO(begin),timeMax=ISO(end),timeZone=zone.Id,items=new[]{new{id=calendar}}});
        if(status!=HttpStatusCode.OK || !body.TryGetProperty("calendars",out var calendars))
            throw new CalendarError(503,"Could not retrieve live calendar availability.");
        var list=new List<Busy>(); bool found=false;
        foreach(var entry in calendars.EnumerateObject()){
            found=true; var v=entry.Value;
            if(v.TryGetProperty("errors",out var errors) && errors.GetArrayLength()>0)
                throw new CalendarError(503,"Google Calendar availability is unavailable.");
            if(v.TryGetProperty("busy",out var busy))
                foreach(var e in busy.EnumerateArray()) list.Add(new(DateTimeOffset.Parse(e.GetProperty("start").GetString()!),DateTimeOffset.Parse(e.GetProperty("end").GetString()!)));
        }
        if(!found) throw new CalendarError(503,"No calendar availability returned.");
        return list;
    }
    private string SlotStatus(DateTimeOffset start,DateTimeOffset end,List<Busy> busy)
    {
        if(start<DateTimeOffset.UtcNow.AddMinutes(notice)) return "past";
        return busy.Any(b=>b.Start<end.AddMinutes(buffer)&&b.End>start.AddMinutes(-buffer))?"occupied":"available";
    }
    public async Task<object> Availability(string? date)
    {
        var day=ParseDate(date);
        await gate.WaitAsync();
        try{
            var busy=await BusyBetween(Local(day,0).AddMinutes(-buffer),Local(day.AddDays(horizon),0).AddMinutes(buffer));
            var slots=CandidateSlots(day).Select(s=>new Slot(ISO(s.Start),ISO(s.End),SlotStatus(s.Start,s.End,busy))).ToArray();
            // Return future dates with genuinely free slots, never private event titles.
            var future=new List<object>();
            for(int i=0; i<horizon && day.AddDays(i)<Today().AddDays(horizon);i++){
                var d=day.AddDays(i);
                var count=CandidateSlots(d).Count(s=>SlotStatus(s.Start,s.End,busy)=="available");
                if(count>0) future.Add(new {date=d.ToString("yyyy-MM-dd"),available=count});
            }
            return new{date=day.ToString("yyyy-MM-dd"),timezone=zone.Id,slots,future,provider="google",duration_minutes=duration};
        }finally{gate.Release();}
    }
    private string Digest(string input)=>Convert.ToHexString(HMACSHA256.HashData(Encoding.UTF8.GetBytes(key),Encoding.UTF8.GetBytes(input))).ToLowerInvariant();
    private object Receipt(string id,DateTimeOffset start,DateTimeOffset end)=>new{
        confirmed=true,booking_id=id,start=ISO(start),end=ISO(end),cancel_token=Digest("cancel:"+id)
    };
    private bool IsSame(JsonElement eventBody,string fingerprint)
    {
        return eventBody.TryGetProperty("extendedProperties",out var ep) &&
            ep.TryGetProperty("private",out var pr) && pr.TryGetProperty("ilaRequest",out var f) && f.GetString()==fingerprint
            && (!eventBody.TryGetProperty("status",out var status)||status.GetString()!="cancelled");
    }
    public async Task<object> Reserve(Reservation r)
    {
        if(!Guid.TryParse(r.RequestId,out var requestId) || r.Name.Trim().Length is <1 or >100 ||
           r.Email.Length>254 || !MailAddress.TryCreate(r.Email,out var mail) || mail.Address!=r.Email.Trim() ||
           !DateTimeOffset.TryParse(r.Start,CultureInfo.InvariantCulture,DateTimeStyles.None,out var start))
            throw new CalendarError(400,"Enter a valid name, email and selected slot.");
        var day=DateOnly.FromDateTime(TimeZoneInfo.ConvertTime(start,zone).DateTime);
        if(day<Today()|| day>=Today().AddDays(horizon)|| !CandidateSlots(day).Any(s=>s.Start==start))
            throw new CalendarError(400,"Selected slot is outside the booking policy.");
        var end=start.AddMinutes(duration);
        var id="ila"+Digest("event:"+requestId.ToString("D"));
        var fingerprint=Digest("request:"+ISO(start)+":"+mail.Address.ToLowerInvariant());
        await gate.WaitAsync();
        try{
            var (existingStatus,existing)=await Google(HttpMethod.Get,EventUrl+"/"+id);
            if(existingStatus==HttpStatusCode.OK){
                if(!IsSame(existing,fingerprint)) throw new CalendarError(409,"Booking reference is already used.");
                return Receipt(id,start,end);
            }
            if(existingStatus!=HttpStatusCode.NotFound && existingStatus!=HttpStatusCode.Gone)
                throw new CalendarError(503,"Could not verify booking reference with Google.");
            var busy=await BusyBetween(start.AddMinutes(-buffer),end.AddMinutes(buffer));
            if(SlotStatus(start,end,busy)!="available") throw new CalendarError(409,"That time is occupied or no longer bookable. Refresh availability.");
            var payload=new {
                id, summary="ILA professional session",description="Requested through Brighton Kimani's ILA concierge.",
                start=new{dateTime=ISO(start),timeZone=zone.Id},end=new{dateTime=ISO(end),timeZone=zone.Id},
                attendees=new[]{new{email=mail.Address,displayName=r.Name.Trim()}},
                extendedProperties=new{@private=new{ilaRequest=fingerprint}}
            };
            var (status,result)=await Google(HttpMethod.Post,EventUrl+"?sendUpdates=all",payload);
            if(status==HttpStatusCode.Conflict){
                var (s,existingAgain)=await Google(HttpMethod.Get,EventUrl+"/"+id);
                if(s==HttpStatusCode.OK && IsSame(existingAgain,fingerprint)) return Receipt(id,start,end);
            }
            if((int)status<200||(int)status>=300) throw new CalendarError(503,"Google did not confirm the booking.");
            if(!result.TryGetProperty("id",out var confirmedId)||confirmedId.GetString()!=id)
                throw new CalendarError(503,"Google did not return a confirmed event reference.");
            return Receipt(id,start,end);
        }finally{gate.Release();}
    }
    public async Task<object> Cancel(Cancellation r)
    {
        if(!System.Text.RegularExpressions.Regex.IsMatch(r.BookingId??"","^ila[0-9a-f]{64}$") ||
           !CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(Digest("cancel:"+r.BookingId)),Encoding.UTF8.GetBytes(r.CancelToken??"")))
            throw new CalendarError(403,"Invalid cancellation reference.");
        await gate.WaitAsync();
        try{
            var (status,_)=await Google(HttpMethod.Delete,EventUrl+"/"+r.BookingId+"?sendUpdates=all");
            if((int)status>=200&&(int)status<300 || status==HttpStatusCode.NotFound || status==HttpStatusCode.Gone)
                return new {cancelled=true,booking_id=r.BookingId};
            throw new CalendarError(503,"Google did not confirm cancellation.");
        }finally{gate.Release();}
    }
}
