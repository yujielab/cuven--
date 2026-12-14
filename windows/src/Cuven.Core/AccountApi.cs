using System.Security.Cryptography;
using System.Text.Json;

namespace Cuven.Core;

// 账户后端：security.cuven.us（2026-12-14 起；App、网页版、这台电脑同一个后端，旧的 check.cuven.us 下线）。
// · 登录名只用电子邮件；账户只从早期访问申请审批通过后开（不能自己建）。旧账户不迁移（用户选了「全新开始」）。
// · 两张令牌：访问令牌 15 分钟，只在内存；刷新令牌加密存在 auth.bin（Settings.Protector：Windows 上是 DPAPI），
//   每用一次换新的（旧的再用 = 被偷，后端整条登出）。同一时间只换一次；换之前先把随机数 nonce 存好再发——
//   回复丢了（断网、电脑睡着），下次拿同一张旧令牌、同一个 nonce 重试，后端原样再给一次。
// · 后端说这台电脑已经登出（别处登出了它、改了密码、账户停用）：本机也退出，回到登录页。

/// <summary>登录拿到的一套令牌</summary>
public sealed record AuthTokens(string AccessToken, string RefreshToken, string SessionId, int ExpiresIn);

/// <summary>登录成功拿到的东西：账户编号、姓名（显示用）、电子邮件、怎么登录的、令牌</summary>
public sealed record LoginResult(string UserId, string Username, string Email, string Method, AuthTokens? Tokens = null);

public enum LoginError { None, Wrong, NoAccount, NoPassword, Throttled, Offline, Server }

public sealed class LoginFailure : Exception
{
    public LoginError Kind { get; }
    public LoginFailure(LoginError kind, string message) : base(message) { Kind = kind; }
}

/// <summary>账户后端（https://security.cuven.us）</summary>
public static class AccountApi
{
    public const string Base = "https://security.cuven.us";
    static string U(string path) => Base + path;

    public static string AppVersion => "Cuven for Windows " + (typeof(AccountApi).Assembly.GetName().Version?.ToString(3) ?? "1.0.0");

    /// <summary>登录时报给后端的这台电脑（App「登录的设备」、新设备登录提醒、光学配对的确认卡上显示）</summary>
    public static object Device(string? name = null) =>
        new { name = name ?? "Windows · " + Environment.MachineName, platform = "windows", app = AppVersion };

    /// <summary>登录 / 换令牌的回包 → LoginResult（不是这个样子 → null）</summary>
    public static LoginResult? FromTokens(JsonElement e, string method)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;
        if (e.Str("accessToken") is not { Length: > 0 } at || e.Str("refreshToken") is not { Length: > 0 } rt || e.Get("user") is not { } u) return null;
        if (u.Str("id") is not { Length: > 0 } id) return null;
        return new LoginResult(id, u.Str("name") ?? "", (u.Str("email") ?? "").ToLowerInvariant(), method,
            new AuthTokens(at, rt, e.Str("sessionId") ?? "", e.Int("expiresIn") ?? 900));
    }

    /// <summary>电子邮件 + 密码登录（密码经 TLS 交给后端核对；后端加胡椒再 PBKDF2）</summary>
    public static async Task<LoginResult> PasswordLoginAsync(string email, string password, CancellationToken ct = default)
    {
        email = email.Trim().ToLowerInvariant();
        if (!email.Contains('@')) throw new LoginFailure(LoginError.NoAccount, "请输入账户的电子邮件地址");
        Http.Reply r;
        try { r = await Http.PostAsync(U("/v1/auth/login"), new { email, password, device = Device() }, TimeSpan.FromSeconds(20), ct); }
        catch (CuvenException) { throw new LoginFailure(LoginError.Offline, "连不上账户服务，请检查网络后重试"); }
        using var d = r.Json();
        var root = d?.RootElement;
        if (r.Ok && root is { } ok && FromTokens(ok, "password") is { } res) return res;
        var err = root?.Str("error");
        throw err switch
        {
            "wrong_credentials" => new LoginFailure(LoginError.Wrong, "电子邮件或密码不正确，请重试"),
            "account_disabled" => new LoginFailure(LoginError.NoAccount, "此账户已停用"),
            "bad_email" => new LoginFailure(LoginError.NoAccount, "请输入账户的电子邮件地址"),
            "rate_limited" => new LoginFailure(LoginError.Throttled, root?.Str("message") ?? "尝试太多次了，请稍后再试"),
            _ when r.Status == 0 || r.Status >= 500 => new LoginFailure(LoginError.Offline, "账户服务暂时不可用，请稍后再试"),
            _ => new LoginFailure(LoginError.Server, root?.Str("message") ?? "登录失败，请稍后再试"),
        };
    }

    /// <summary>要登录的接口：带上访问令牌；令牌过期（unauthorized）换一张再试一次；这台电脑已被登出 → 本机也退出。连不上 → null</summary>
    public static async Task<Http.Reply?> AuthedAsync(HttpMethod method, string path, object? json = null, CancellationToken ct = default)
    {
        for (var i = 0; i < 2; i++)
        {
            var tok = await TokenStore.AccessAsync(i > 0, ct);
            if (tok is null) return null;
            Http.Reply r;
            try
            {
                r = await Http.SendAsync(method, U(path), json, TimeSpan.FromSeconds(20),
                    new[] { new KeyValuePair<string, string>("Authorization", "Bearer " + tok) }, ct);
            }
            catch (CuvenException) { return null; }
            if (r.Status == 401)
            {
                using var d = r.Json();
                var err = d?.RootElement.Str("error");
                if (err == "unauthorized" && i == 0) continue;
                if (err is "signed_out" or "account_disabled") TokenStore.EndedRemotely(err);
            }
            return r;
        }
        return null;
    }

    /// <summary>退出登录：后端登出这台电脑（失败不管，本机照样清掉）</summary>
    public static void Logout()
    {
        var taken = TokenStore.Take();
        if (taken is null) return;
        _ = Task.Run(async () =>
        {
            try
            {
                var tok = taken.Value.access;
                if (tok is null)
                {
                    var s = taken.Value.state;
                    var r = await Http.PostAsync(U("/v1/auth/refresh"), new { refreshToken = s.RefreshToken, nonce = s.Nonce ?? TokenStore.NewNonce() }, TimeSpan.FromSeconds(15));
                    using var d = r.Json();
                    if (r.Ok && d is not null) tok = d.RootElement.Str("accessToken");
                }
                if (tok is not null)
                    await Http.SendAsync(HttpMethod.Post, U("/v1/auth/logout"), "{}", TimeSpan.FromSeconds(15),
                        new[] { new KeyValuePair<string, string>("Authorization", "Bearer " + tok) });
            }
            catch { }
        });
    }

    /// <summary>头像：资料（R2 的 profile 集合）里选的默认头像（/v1/avatars/1…7），或自己的照片（要登录：存到本机再给地址）</summary>
    public static async Task<string?> AvatarAsync(CancellationToken ct = default)
    {
        try
        {
            var r = await AuthedAsync(HttpMethod.Get, "/v1/data/profile", null, ct);
            if (r is null || !r.Ok) return null;
            using var d = r.Json();
            var av = d?.RootElement.Get("value")?.Get("avatar");
            if (av?.Str("type") == "custom")
            {
                var img = await AuthedAsync(HttpMethod.Get, "/v1/me/avatar", null, ct);
                if (img is { Ok: true } && img.Body.Length > 0)
                {
                    var name = "avatar-" + Convert.ToHexString(SHA256.HashData(img.Body))[..12].ToLowerInvariant();
                    var p = Path.Combine(Storage.Dir("cache"), name);
                    if (!File.Exists(p)) Storage.WriteAtomic(p, img.Body);
                    return new Uri(p).AbsoluteUri;
                }
            }
            var id = av?.Int("id") ?? 4;
            return U("/v1/avatars/" + Math.Clamp(id, 1, 7));
        }
        catch { return null; }
    }
}

/// <summary>令牌：刷新令牌加密存在 auth.bin，访问令牌只在内存。换令牌一次只换一个</summary>
public static class TokenStore
{
    public sealed record State(string RefreshToken, string? Nonce, string SessionId, string UserId);

    static readonly SemaphoreSlim Gate = new(1, 1);
    static readonly object Lock = new();
    static string? _access;
    static DateTime _accessUntil;

    /// <summary>后端说这台电脑已经登出 / 账户停用（参数是错误码）：UI 回到登录页</summary>
    public static event Action<string>? SignedOutRemotely;
    /// <summary>换令牌时带回来的账户（别的设备上改了姓名、电子邮件）</summary>
    public static event Action<LoginResult>? AccountRefreshed;

    static string FilePath => Path.Combine(Storage.Root, "auth.bin");

    public static State? Read()
    {
        try
        {
            if (!File.Exists(FilePath)) return null;
            var b = Settings.Protector.Unprotect(File.ReadAllBytes(FilePath));
            return b is null ? null : JsonSerializer.Deserialize<State>(b);
        }
        catch { return null; }
    }

    static void Write(State? s)
    {
        try
        {
            if (s is null) { if (File.Exists(FilePath)) File.Delete(FilePath); return; }
            Storage.WriteAtomic(FilePath, Settings.Protector.Protect(JsonSerializer.SerializeToUtf8Bytes(s)));
        }
        catch { }
    }

    public static string NewNonce() => Convert.ToBase64String(RandomNumberGenerator.GetBytes(18)).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    /// <summary>登录成功：刷新令牌存好，访问令牌留在内存</summary>
    public static void Install(LoginResult r)
    {
        if (r.Tokens is not { } t) return;
        lock (Lock)
        {
            Write(new State(t.RefreshToken, null, t.SessionId, r.UserId));
            _access = t.AccessToken;
            _accessUntil = DateTime.UtcNow.AddSeconds(Math.Max(30, t.ExpiresIn - 60));
        }
    }

    /// <summary>退出登录：拿走（并清掉）现在的令牌，交给后端登出用</summary>
    public static (State state, string? access)? Take()
    {
        lock (Lock)
        {
            var s = Read();
            var a = _access is not null && _accessUntil > DateTime.UtcNow ? _access : null;
            Write(null);
            _access = null;
            return s is null ? null : (s, a);
        }
    }

    public static void Clear()
    {
        lock (Lock) { Write(null); _access = null; }
    }

    public static void EndedRemotely(string code)
    {
        Clear();
        SignedOutRemotely?.Invoke(code);
    }

    /// <summary>现在能用的访问令牌；快过期了（或 force）先换一张。没登录 / 被登出 / 连不上 → null</summary>
    public static async Task<string?> AccessAsync(bool force = false, CancellationToken ct = default)
    {
        lock (Lock) { if (!force && _access is { } a && _accessUntil > DateTime.UtcNow) return a; }
        await Gate.WaitAsync(ct);
        try
        {
            var s = Read();
            if (s is null) return null;
            lock (Lock) { if (!force && _access is { } a2 && _accessUntil > DateTime.UtcNow) return a2; }
            if (s.Nonce is null) { s = s with { Nonce = NewNonce() }; Write(s); }   // 先存再发
            for (var tries = 0; ; tries++)
            {
                Http.Reply r;
                try
                {
                    r = await Http.PostAsync(AccountApi.Base + "/v1/auth/refresh", new { refreshToken = s.RefreshToken, nonce = s.Nonce },
                        TimeSpan.FromSeconds(20), ct);
                }
                catch (CuvenException) { return null; }        // 断网：留着（带 nonce），下次再试
                using var d = r.Json();
                var root = d?.RootElement;
                if (r.Ok && root is { } ok && AccountApi.FromTokens(ok, "refresh") is { Tokens: { } t } res)
                {
                    lock (Lock)
                    {
                        if (Read()?.SessionId != s.SessionId) return null;     // 换到一半退出登录了：这张不要了
                        Write(new State(t.RefreshToken, null, t.SessionId, res.UserId));
                        _access = t.AccessToken;
                        _accessUntil = DateTime.UtcNow.AddSeconds(Math.Max(30, t.ExpiresIn - 60));
                    }
                    AccountRefreshed?.Invoke(res);
                    return t.AccessToken;
                }
                if (root?.Str("error") == "refresh_race" && tries < 2) { await Task.Delay(400, ct); continue; }
                if (r.Status == 401) EndedRemotely(root?.Str("error") ?? "signed_out");
                return null;
            }
        }
        finally { Gate.Release(); }
    }
}

/// <summary>
/// 光学配对（要登录的这台电脑这一边）：/v1/pair/open → 显示粒子云 → /v1/pair/wait 长轮询 → iPhone 扫到、面容 ID 批准 → wait 里拿到一套登录令牌。
/// 快到期还没人扫：先开好下一团换上，再关掉旧的；wait 回 pending / peeked / approved 以外的（过期 / 取消 / 不认识）→ 马上不画旧码，再开一团。
/// Stop 时 /v1/pair/cancel
/// </summary>
public sealed class PairLogin : IDisposable
{
    public sealed record Opened(uint Id, uint Secret, string Poll, string Code, int Ttl);

    public event Action<Opened>? CodeChanged;          // 换了一团码（UI 线程外）
    public event Action? CodeCleared;                  // 旧码作废了、新的还没到：别再画它（UI 线程外）
    public event Action<string>? StatusChanged;        // "" = 不写字
    public event Action<LoginResult>? Approved;

    const int MaxWaitMs = 20_000;      // 服务端一次最多挂 20 秒
    const int RotateMs = 8_000;        // 离到期不到 8 秒、还没人扫：换下一团
    // wait 的客户端超时 = 挂的时间 + 这么多（服务端读写、网络往返）
    const int SlackMs = 6_000;
    const int RedeliverMs = 35_000;    // 过期以后一直连不上：再试这么久，之后另开一团

    readonly CancellationTokenSource _cts = new();
    readonly string _device;
    readonly string _base;
    Opened? _cur;                      // 正显示的那一团（Stop 时要关掉它）；Interlocked 读写
    /// <param name="baseUrl">只给测试用（本机假的账户后端，路径直接是 /pair/…）；默认 security.cuven.us/v1</param>
    public PairLogin(string deviceName, string? baseUrl = null) { _device = deviceName; _base = baseUrl ?? AccountApi.Base + "/v1"; }

    public void Start()
    {
        _ = Task.Run(PairCodec.Prepare);   // 码纹理的稀疏基底和 /pair/open 的往返一起算
        _ = Task.Run(LoopAsync);
    }

    static long Now => Environment.TickCount64;

    /// <summary>开出来的一团 + 本机（单调时钟）上的到期时刻：服务端的 exp 按开出来那一刻的时差换算，不怕电脑的钟不准</summary>
    sealed class Live
    {
        public required Opened O { get; init; }
        public long ExpAt;          // Environment.TickCount64
        public long? Offset;        // 服务端毫秒 → 本机；不回 exp 时为 null（只按 ttl 算）
        public bool Peeked;         // 上一次 wait 说有人扫到了（服务端已经延了期，别换掉它）
        public bool RotateTried;    // 提前换过一次（没开出来就等它过期）
        public void Update(long? serverExp) { if (Offset is { } off && serverExp is > 0 and { } e) ExpAt = e + off; }
    }

    async Task LoopAsync()
    {
        var ct = _cts.Token;
        try
        {
            while (!ct.IsCancellationRequested)
            {
                StatusChanged?.Invoke("正在准备…");
                var l = await OpenAsync(false, ct);
                if (l is null) { await Delay(5000, ct); continue; }
                if (!Show(l)) return;
                if (await WatchAsync(l, ct)) return;
            }
        }
        catch (OperationCanceledException) { }
    }

    /// <summary>开一团；quiet = 提前换的那次，失败不写字</summary>
    async Task<Live?> OpenAsync(bool quiet, CancellationToken ct)
    {
        try
        {
            var r = await Http.PostAsync(_base + "/pair/open", new { device = AccountApi.Device(_device) }, TimeSpan.FromSeconds(15), ct);
            var at = Now;
            using var d = r.Json();
            var e = d?.RootElement;
            if (e?.Bool("ok") == true && e.Value.UInt("id") is { } id && e.Value.UInt("secret") is { } sec && e.Value.Str("poll") is { Length: > 0 } poll)
            {
                var ttl = Math.Clamp(e.Value.Int("ttl") ?? 120, 10, 600);
                var l = new Live { O = new Opened(id, sec, poll, e.Value.Str("code") ?? "", ttl), ExpAt = at + ttl * 1000L };
                if (e.Value.Long("exp") is > 0 and { } exp) l.Offset = l.ExpAt - exp;
                return l;
            }
            if (!quiet) StatusChanged?.Invoke(e?.Str("message") ?? "暂时连不上，稍后再试");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch { if (!quiet) StatusChanged?.Invoke("暂时连不上，稍后再试"); }
        return null;
    }

    /// <summary>换上这一团；已经停了就顺手关掉它 → false</summary>
    bool Show(Live l)
    {
        Interlocked.Exchange(ref _cur, l.O);
        if (_cts.IsCancellationRequested)
        {
            if (Interlocked.Exchange(ref _cur, null) is { } o) Cancel(o);
            return false;
        }
        CodeChanged?.Invoke(l.O);
        StatusChanged?.Invoke("");
        return true;
    }

    /// <summary>盯着一团：登录了 / 停了 → true；作废了 → false（外面再开一团）</summary>
    async Task<bool> WatchAsync(Live l, CancellationToken ct)
    {
        bool cleared = false;
        while (!ct.IsCancellationRequested)
        {
            var left = l.ExpAt - Now;
            // 快到期、还没人扫：先开好下一团换上，再关掉旧的（只试一次；开不出来就等旧的过期）
            if (!l.Peeked && !l.RotateTried && left < RotateMs)
            {
                l.RotateTried = true;
                var n = await OpenAsync(true, ct);
                if (n is not null)
                {
                    var old = l.O;
                    if (!Show(n)) { Cancel(old); return true; }
                    Cancel(old);
                    l = n;
                    cleared = false;
                    continue;
                }
                left = l.ExpAt - Now;
            }
            // 还没人扫：只挂到该换的时候；扫过了（或者换不成）：挂满，让服务端说什么时候过期
            int waitMs = l.Peeked || l.RotateTried ? MaxWaitMs : (int)Math.Clamp(left - RotateMs, 0, MaxWaitMs);
            Http.Reply r;
            try
            {
                r = await Http.PostAsync(_base + "/pair/wait", new { id = l.O.Id, poll = l.O.Poll, wait = waitMs },
                    TimeSpan.FromMilliseconds(waitMs + SlackMs), ct);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { return true; }
            catch
            {
                if (await Retry()) continue;
                return false;
            }
            using var d = r.Json();
            var e = d?.RootElement;
            var st = e?.Str("status");
            if (st == "approved" && e?.Get("session") is { } session && AccountApi.FromTokens(session, "pair") is { } res)
            {
                Interlocked.CompareExchange(ref _cur, null, l.O);
                if (ct.IsCancellationRequested) return true;     // 已经停了（切到密码页 / 关掉了）：不登录
                Approved?.Invoke(res);
                return true;
            }
            if ((st is "pending" or "peeked") && e is { } op)
            {
                l.Update(op.Long("exp"));
                l.Peeked = st == "peeked";
                continue;
            }
            // 没有 status 的 5xx / 429 / 不是 JSON：算网络问题，同一团接着问
            if (st is null && (d is null || r.Status == 429 || r.Status >= 500))
            {
                if (await Retry()) continue;
                return false;
            }
            // 过期 / 取消 / 已经批准过（登录只交一次，上一次没收到）/ 不认识：马上不画旧码，外面再开一团
            Interlocked.CompareExchange(ref _cur, null, l.O);
            CodeCleared?.Invoke();
            return false;
        }
        return true;

        // 连不上 / 超时：同一团接着问。过了期就先别画它；过期太久还连不上 → false（另开一团）
        async Task<bool> Retry()
        {
            var now = Now;
            if (now > l.ExpAt + RedeliverMs)
            {
                Interlocked.CompareExchange(ref _cur, null, l.O);
                if (!cleared) CodeCleared?.Invoke();
                return false;
            }
            if (now > l.ExpAt && !cleared) { cleared = true; CodeCleared?.Invoke(); }
            await Delay(500, ct);
            return true;
        }
    }

    void Cancel(Opened o) => _ = Task.Run(async () =>
    {
        try { await Http.PostAsync(_base + "/pair/cancel", new { id = o.Id, poll = o.Poll }, TimeSpan.FromSeconds(10)); } catch { }
    });

    static async Task Delay(int ms, CancellationToken ct)
    {
        try { await Task.Delay(ms, ct); } catch (OperationCanceledException) { }
    }

    public void Stop()
    {
        if (_cts.IsCancellationRequested) return;
        _cts.Cancel();
        if (Interlocked.Exchange(ref _cur, null) is { } o) Cancel(o);
    }

    public void Dispose() => Stop();
}
