# BookmarksManager.ps1
# Двухпанельный менеджер закладок (в стиле Total Commander).
# Слева — закладки браузеров (рабочая копия в памяти), справа — папки и файлы на диске.
# Работает на встроенном в Windows 10/11 PowerShell 5.1, ничего устанавливать не нужно.

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Epoch = [DateTime]::SpecifyKind([DateTime]'1970-01-01', [DateTimeKind]::Utc)
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

# --------------------------------------------------------------------------
# Чтение SQLite (для Firefox) через системную winsqlite3.dll (Windows 10 1809+ / 11)
# --------------------------------------------------------------------------
$script:SqliteErr = $null
try {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class WinSqlite
{
    const string Lib = "winsqlite3.dll";

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_close(IntPtr db);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr tail);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_step(IntPtr stmt);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_bytes(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_type(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern long sqlite3_column_int64(IntPtr stmt, int col);

    static byte[] Utf8Z(string s)
    {
        byte[] b = Encoding.UTF8.GetBytes(s);
        byte[] r = new byte[b.Length + 1];
        Buffer.BlockCopy(b, 0, r, 0, b.Length);
        return r;
    }

    static string Str(IntPtr stmt, int col)
    {
        if (sqlite3_column_type(stmt, col) == 5) return null;
        IntPtr p = sqlite3_column_text(stmt, col);
        if (p == IntPtr.Zero) return null;
        int n = sqlite3_column_bytes(stmt, col);
        byte[] buf = new byte[n];
        Marshal.Copy(p, buf, 0, n);
        return Encoding.UTF8.GetString(buf);
    }

    public static object[][] Query(string path)
    {
        IntPtr db;
        int rc = sqlite3_open_v2(Utf8Z(path), out db, 2, IntPtr.Zero);
        if (rc != 0)
        {
            if (db != IntPtr.Zero) sqlite3_close(db);
            throw new Exception("sqlite open failed, code " + rc);
        }
        try
        {
            string sql = "SELECT b.id, b.parent, b.type, b.title, p.url, b.dateAdded, b.guid " +
                         "FROM moz_bookmarks b LEFT JOIN moz_places p ON b.fk = p.id " +
                         "ORDER BY b.parent, b.position";
            IntPtr stmt;
            rc = sqlite3_prepare_v2(db, Utf8Z(sql), -1, out stmt, IntPtr.Zero);
            if (rc != 0) throw new Exception("sqlite prepare failed, code " + rc);
            List<object[]> rows = new List<object[]>();
            try
            {
                while (sqlite3_step(stmt) == 100)
                {
                    rows.Add(new object[] {
                        sqlite3_column_int64(stmt, 0),
                        sqlite3_column_int64(stmt, 1),
                        sqlite3_column_int64(stmt, 2),
                        Str(stmt, 3),
                        Str(stmt, 4),
                        sqlite3_column_int64(stmt, 5),
                        Str(stmt, 6)
                    });
                }
            }
            finally
            {
                sqlite3_finalize(stmt);
            }
            return rows.ToArray();
        }
        finally
        {
            sqlite3_close(db);
        }
    }
}
'@
} catch {
    $script:SqliteErr = $_.Exception.Message
}

# --------------------------------------------------------------------------
# Иконки сайтов: фоновая загрузка favicon.ico прямо с сайта закладки + дисковый кэш.
# Работает в отдельных потоках на C#, интерфейс только опрашивает готовые результаты.
# --------------------------------------------------------------------------
$script:IconsOk = $true
try {
    Add-Type -ReferencedAssemblies @('System.dll', 'System.Core.dll', 'System.Drawing.dll') -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class FaviconService
{
    const string Lib = "winsqlite3.dll";

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_close(IntPtr db);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr tail);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_step(IntPtr stmt);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_finalize(IntPtr stmt);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr sqlite3_column_blob(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_bytes(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int sqlite3_column_type(IntPtr stmt, int col);
    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern long sqlite3_column_int64(IntPtr stmt, int col);

    public static volatile bool Enabled;
    static string cacheDir;
    static bool started;
    static int localJobs;
    static int localErrors;
    static string lastError = "";
    static readonly object gate = new object();
    static readonly HashSet<string> known = new HashSet<string>();
    static readonly HashSet<string> deferredSet = new HashSet<string>();
    static readonly List<string> deferred = new List<string>();
    static readonly Dictionary<string, byte[]> localRaw = new Dictionary<string, byte[]>();
    static readonly Dictionary<string, int> localScore = new Dictionary<string, int>();
    static readonly BlockingCollection<string> queue = new BlockingCollection<string>();
    static readonly ConcurrentQueue<string> done = new ConcurrentQueue<string>();

    public static void Init(string dir, bool enabled)
    {
        lock (gate)
        {
            Enabled = enabled;
            if (started) return;
            cacheDir = dir;
            Directory.CreateDirectory(dir);
            try
            {
                ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | SecurityProtocolType.Tls11 | SecurityProtocolType.Tls;
            }
            catch { }
            for (int i = 0; i < 6; i++)
            {
                Thread t = new Thread(Worker);
                t.IsBackground = true;
                t.Start();
            }
            started = true;
        }
    }

    // ---- состояние локального импорта (для строки состояния) ----
    public static bool LocalBusy { get { lock (gate) { return localJobs > 0; } } }
    public static int LocalCount { get { lock (gate) { return localRaw.Count; } } }
    public static int LocalErrors { get { lock (gate) { return localErrors; } } }
    public static string LastLocalError { get { lock (gate) { return lastError; } } }

    // Фоновое чтение иконок из локальной базы браузера.
    // kind: "chrome" (файл Favicons) или "firefox" (favicons.sqlite)
    public static void ImportLocal(string kind, string dbPath)
    {
        if (!started) return;
        lock (gate) { localJobs++; }
        ThreadPool.QueueUserWorkItem(JobProc, new string[] { kind, dbPath });
    }

    static void JobProc(object state)
    {
        string[] a = (string[])state;
        try { DoImport(a[0], a[1]); }
        catch (Exception ex)
        {
            lock (gate) { localErrors++; lastError = ex.Message; }
        }
        FinishLocalJob();
    }

    static void FinishLocalJob()
    {
        List<string> pending = null;
        lock (gate)
        {
            localJobs--;
            if (localJobs <= 0)
            {
                localJobs = 0;
                pending = new List<string>(deferred);
                deferred.Clear();
                deferredSet.Clear();
            }
        }
        if (pending != null)
        {
            foreach (string host in pending)
            {
                if (File.Exists(PathFor(host, ".png"))) done.Enqueue(host);
                else Resolve(host);
            }
        }
    }

    static void DoImport(string kind, string dbPath)
    {
        string tmpDir = Path.Combine(Path.GetTempPath(), "bmx_ico_" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tmpDir);
        try
        {
            string tmpDb = Path.Combine(tmpDir, "icons.sqlite");
            CopyShared(dbPath, tmpDb);
            string wal = dbPath + "-wal";
            if (File.Exists(wal))
            {
                try { CopyShared(wal, tmpDb + "-wal"); } catch { }
            }
            string sql;
            if (kind == "chrome")
            {
                sql = "SELECT m.page_url, b.width, b.image_data FROM icon_mapping m " +
                      "JOIN favicon_bitmaps b ON b.icon_id = m.icon_id WHERE b.image_data IS NOT NULL";
            }
            else
            {
                sql = "SELECT p.page_url, i.width, i.data FROM moz_pages_w_icons p " +
                      "JOIN moz_icons_to_pages ip ON ip.page_id = p.id " +
                      "JOIN moz_icons i ON i.id = ip.icon_id WHERE i.data IS NOT NULL AND i.width < 60000";
            }
            Dictionary<string, byte[]> bytes = new Dictionary<string, byte[]>();
            Dictionary<string, int> scores = new Dictionary<string, int>();
            ReadIcons(tmpDb, sql, bytes, scores);
            lock (gate)
            {
                foreach (KeyValuePair<string, byte[]> kv in bytes)
                {
                    int old;
                    int sc = scores[kv.Key];
                    if (localScore.TryGetValue(kv.Key, out old) && old <= sc) continue;
                    localRaw[kv.Key] = kv.Value;
                    localScore[kv.Key] = sc;
                }
            }
        }
        finally
        {
            try { Directory.Delete(tmpDir, true); } catch { }
        }
    }

    static void CopyShared(string src, string dst)
    {
        using (FileStream fi = new FileStream(src, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        using (FileStream fo = new FileStream(dst, FileMode.Create, FileAccess.Write))
        {
            fi.CopyTo(fo);
        }
    }

    static byte[] Utf8Z(string s)
    {
        byte[] b = Encoding.UTF8.GetBytes(s);
        byte[] r = new byte[b.Length + 1];
        Buffer.BlockCopy(b, 0, r, 0, b.Length);
        return r;
    }

    static string ColText(IntPtr stmt, int col)
    {
        if (sqlite3_column_type(stmt, col) == 5) return null;
        IntPtr p = sqlite3_column_text(stmt, col);
        if (p == IntPtr.Zero) return null;
        int n = sqlite3_column_bytes(stmt, col);
        byte[] buf = new byte[n];
        Marshal.Copy(p, buf, 0, n);
        return Encoding.UTF8.GetString(buf);
    }

    static int Score(long w)
    {
        if (w <= 0) w = 32;
        if (w >= 16) return (int)Math.Min(w - 16, 100000);
        return 1000 + (int)(16 - w);
    }

    static string HostFromUrl(string url)
    {
        if (string.IsNullOrEmpty(url)) return null;
        Uri u;
        if (!Uri.TryCreate(url, UriKind.Absolute, out u)) return null;
        if (u.Scheme != "http" && u.Scheme != "https") return null;
        return u.Authority.ToLowerInvariant();
    }

    static void ReadIcons(string dbPath, string sql, Dictionary<string, byte[]> bestBytes, Dictionary<string, int> bestScore)
    {
        IntPtr db;
        int rc = sqlite3_open_v2(Utf8Z(dbPath), out db, 2, IntPtr.Zero);
        if (rc != 0)
        {
            if (db != IntPtr.Zero) sqlite3_close(db);
            throw new Exception("sqlite open failed, code " + rc);
        }
        try
        {
            IntPtr stmt;
            rc = sqlite3_prepare_v2(db, Utf8Z(sql), -1, out stmt, IntPtr.Zero);
            if (rc != 0) throw new Exception("sqlite prepare failed, code " + rc);
            try
            {
                while (sqlite3_step(stmt) == 100)
                {
                    if (sqlite3_column_type(stmt, 0) == 5) continue;
                    string host = HostFromUrl(ColText(stmt, 0));
                    if (host == null) continue;
                    int score = Score(sqlite3_column_int64(stmt, 1));
                    int old;
                    if (bestScore.TryGetValue(host, out old) && old <= score) continue;
                    IntPtr p = sqlite3_column_blob(stmt, 2);
                    int n = sqlite3_column_bytes(stmt, 2);
                    if (p == IntPtr.Zero || n < 16 || n > 131072) continue;
                    byte[] buf = new byte[n];
                    Marshal.Copy(p, buf, 0, n);
                    bestBytes[host] = buf;
                    bestScore[host] = score;
                    if (bestBytes.Count > 200000) return;
                }
            }
            finally
            {
                sqlite3_finalize(stmt);
            }
        }
        finally
        {
            sqlite3_close(db);
        }
    }

    // ---- запросы иконок ----
    // 1 = иконка есть в кэше, 0 = будет позже (появится в очереди готовых), -1 = иконки не будет
    public static int Request(string host)
    {
        if (string.IsNullOrEmpty(host) || !started) return -1;
        host = host.ToLowerInvariant();
        if (File.Exists(PathFor(host, ".png"))) return 1;
        lock (gate)
        {
            if (localJobs > 0)
            {
                // локальные базы ещё читаются: сначала ждём их, потом интернет
                if (deferredSet.Add(host)) deferred.Add(host);
                return 0;
            }
        }
        return Resolve(host);
    }

    static int Resolve(string host)
    {
        bool hasLocal;
        lock (gate) { hasLocal = localRaw.ContainsKey(host); }
        if (!hasLocal)
        {
            string none = PathFor(host, ".none");
            if (File.Exists(none) && (DateTime.UtcNow - File.GetLastWriteTimeUtc(none)).TotalDays < 7) return -1;
            if (!Enabled) return -1;
            if (!IsPublicHost(HostOnly(host))) return -1;
        }
        lock (gate)
        {
            if (!known.Add(host)) return 0;
        }
        queue.Add(host);
        return 0;
    }

    public static string TryDequeueDone()
    {
        string h;
        if (done.TryDequeue(out h)) return h;
        return null;
    }

    public static Bitmap Load(string host)
    {
        try
        {
            string p = PathFor(host.ToLowerInvariant(), ".png");
            if (!File.Exists(p)) return null;
            byte[] b = File.ReadAllBytes(p);
            using (MemoryStream ms = new MemoryStream(b))
            using (Image img = Image.FromStream(ms))
            {
                return new Bitmap(img);
            }
        }
        catch { return null; }
    }

    static void Worker()
    {
        foreach (string host in queue.GetConsumingEnumerable())
        {
            try { Fetch(host); } catch { }
        }
    }

    static void SavePng(Bitmap bmp, string png)
    {
        string tmp = png + "." + Thread.CurrentThread.ManagedThreadId + ".tmp";
        bmp.Save(tmp, ImageFormat.Png);
        if (File.Exists(png)) File.Delete(png);
        File.Move(tmp, png);
    }

    static void Fetch(string host)
    {
        string png = PathFor(host, ".png");
        string none = PathFor(host, ".none");
        bool ok = false;
        byte[] raw = null;
        lock (gate) { localRaw.TryGetValue(host, out raw); }
        try
        {
            // 1) локальная база браузера
            if (raw != null)
            {
                Bitmap lb = Decode(raw);
                if (lb != null)
                {
                    SavePng(lb, png);
                    lb.Dispose();
                    ok = true;
                }
            }
            // 2) интернет (если разрешён)
            if (!ok)
            {
                if (!Enabled || !IsPublicHost(HostOnly(host)))
                {
                    lock (gate) { known.Remove(host); }
                    return;
                }
                byte[] data = TryDownload("https://" + host + "/favicon.ico");
                if (data == null) data = TryDownload("http://" + host + "/favicon.ico");
                Bitmap bmp = Decode(data);
                if (bmp != null)
                {
                    SavePng(bmp, png);
                    bmp.Dispose();
                    ok = true;
                }
            }
        }
        catch { }
        if (!ok)
        {
            try { File.WriteAllText(none, ""); } catch { }
        }
        done.Enqueue(host);
    }

    static byte[] TryDownload(string url)
    {
        try { return Download(url); }
        catch { return null; }
    }

    static byte[] Download(string url)
    {
        for (int hop = 0; hop < 4; hop++)
        {
            Uri u;
            if (!Uri.TryCreate(url, UriKind.Absolute, out u)) return null;
            if (u.Scheme != "http" && u.Scheme != "https") return null;
            if (!IsPublicHost(u.Host)) return null;
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(u);
            req.Method = "GET";
            req.Timeout = 6000;
            req.ReadWriteTimeout = 6000;
            req.AllowAutoRedirect = false;
            req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) BookmarksManager/1.0";
            req.Accept = "image/*,*/*;q=0.5";
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            {
                int code = (int)resp.StatusCode;
                if (code >= 300 && code < 400)
                {
                    string loc = resp.Headers["Location"];
                    if (string.IsNullOrEmpty(loc)) return null;
                    Uri next;
                    if (!Uri.TryCreate(u, loc, out next)) return null;
                    url = next.AbsoluteUri;
                    continue;
                }
                if (code != 200) return null;
                if (resp.ContentLength > 262144) return null;
                using (Stream s = resp.GetResponseStream())
                {
                    MemoryStream ms = new MemoryStream();
                    byte[] buf = new byte[8192];
                    int n;
                    while ((n = s.Read(buf, 0, buf.Length)) > 0)
                    {
                        ms.Write(buf, 0, n);
                        if (ms.Length > 262144) return null;
                    }
                    return ms.ToArray();
                }
            }
        }
        return null;
    }

    static Bitmap Decode(byte[] data)
    {
        if (data == null || data.Length < 8) return null;
        Bitmap src = null;
        try
        {
            if (data[0] == 0 && data[1] == 0 && data[2] == 1 && data[3] == 0)
            {
                try
                {
                    using (MemoryStream ms = new MemoryStream(data))
                    using (Icon ico = new Icon(ms, 16, 16))
                    {
                        src = ico.ToBitmap();
                    }
                }
                catch { src = null; }
            }
            if (src == null)
            {
                using (MemoryStream ms2 = new MemoryStream(data))
                using (Image img = Image.FromStream(ms2))
                {
                    src = new Bitmap(img);
                }
            }
            Bitmap res = new Bitmap(16, 16, PixelFormat.Format32bppArgb);
            using (Graphics g = Graphics.FromImage(res))
            {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                g.SmoothingMode = SmoothingMode.HighQuality;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.Clear(Color.Transparent);
                g.DrawImage(src, new Rectangle(0, 0, 16, 16));
            }
            src.Dispose();
            return res;
        }
        catch
        {
            if (src != null) src.Dispose();
            return null;
        }
    }

    static string HostOnly(string authority)
    {
        if (authority.StartsWith("["))
        {
            int e = authority.IndexOf(']');
            if (e > 0) return authority.Substring(0, e + 1);
            return authority;
        }
        int c = authority.LastIndexOf(':');
        if (c > 0) return authority.Substring(0, c);
        return authority;
    }

    // Только публичные адреса: локальная сеть, localhost и т.п. не опрашиваются
    static bool IsPublicHost(string host)
    {
        if (string.IsNullOrEmpty(host)) return false;
        host = host.Trim('[', ']').ToLowerInvariant();
        if (host == "localhost" || host.EndsWith(".local") || host.EndsWith(".lan") || host.EndsWith(".home") ||
            host.EndsWith(".internal") || host.EndsWith(".localdomain") || host.EndsWith(".intranet")) return false;
        IPAddress ip;
        if (IPAddress.TryParse(host, out ip))
        {
            if (IPAddress.IsLoopback(ip)) return false;
            byte[] b = ip.GetAddressBytes();
            if (b.Length == 4)
            {
                if (b[0] == 0 || b[0] == 10) return false;
                if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return false;
                if (b[0] == 192 && b[1] == 168) return false;
                if (b[0] == 169 && b[1] == 254) return false;
                if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false;
                return true;
            }
            if (ip.IsIPv6LinkLocal || ip.IsIPv6SiteLocal) return false;
            if (b.Length == 16 && (b[0] & 0xFE) == 0xFC) return false;
            return true;
        }
        return host.IndexOf('.') > 0;
    }

    static string PathFor(string host, string ext)
    {
        StringBuilder sb = new StringBuilder();
        bool replaced = false;
        uint hash = 2166136261;
        foreach (char c in host)
        {
            unchecked { hash = (hash ^ (uint)c) * 16777619u; }
            if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-') sb.Append(c);
            else { sb.Append('_'); replaced = true; }
        }
        string name = sb.ToString();
        if (name.Length > 100) { name = name.Substring(0, 100); replaced = true; }
        if (replaced) name = name + "_" + hash.ToString("x8");
        return Path.Combine(cacheDir, name + ext);
    }
}
'@
} catch {
    $script:IconsOk = $false
    $script:IconErr = $_.Exception.Message
}

# --------------------------------------------------------------------------
# Модель: узел = хэш-таблица. Папка: Url = $null, Children = список. Ссылка: Url задан.
# У узла-источника (браузер) дополнительно Loader (откуда читать) и Loaded.
# --------------------------------------------------------------------------
function New-BmFolder($title, $added) {
    return @{ Title = [string]$title; Url = $null; Added = $added; Children = (New-Object System.Collections.ArrayList) }
}
function New-BmLink($title, $url, $added) {
    return @{ Title = [string]$title; Url = [string]$url; Added = $added; Children = $null }
}
function Test-HasLinks($node) {
    if ($null -ne $node.Url) { return $true }
    foreach ($c in $node.Children) { if (Test-HasLinks $c) { return $true } }
    return $false
}
function Measure-Links($node) {
    if ($null -ne $node.Url) { return 1 }
    $n = 0
    foreach ($c in $node.Children) { $n += (Measure-Links $c) }
    return $n
}

function Read-TextShared($path) {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite,Delete')
    try {
        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
        try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
    } finally { $fs.Dispose() }
}
function Copy-Shared($src, $dst) {
    $in = [IO.File]::Open($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite,Delete')
    try {
        $out = [IO.File]::Create($dst)
        try { $in.CopyTo($out) } finally { $out.Dispose() }
    } finally { $in.Dispose() }
}

# Адрес из файла-закладки (.url или .md)
function Get-LinkUrl($path) {
    try {
        $fi = New-Object IO.FileInfo($path)
        if ($fi.Length -gt 65536) { return $null }
        $t = Read-TextShared $path
        if ($fi.Extension -ieq '.url') {
            $m = [regex]::Match($t, '(?im)^\s*URL\s*=\s*(\S.*?)\s*$')
            if ($m.Success) { return $m.Groups[1].Value }
            return $null
        }
        $m = [regex]::Match($t, '<([a-zA-Z][a-zA-Z0-9+.\-]*:[^>\s]+)>')
        if ($m.Success) { return $m.Groups[1].Value }
        $m = [regex]::Match($t, 'https?://\S+')
        if ($m.Success) { return $m.Value }
    } catch { }
    return $null
}

function Format-Size($b) {
    if ($b -ge 1MB) { return ('{0:N1} МБ' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N1} КБ' -f ($b / 1KB)) }
    return ('{0} Б' -f $b)
}
function Format-Added($ts) {
    if ($null -eq $ts) { return '' }
    try {
        if ([double]$ts -le 86400) { return '' }
        return $script:Epoch.AddSeconds([double]$ts).ToLocalTime().ToString('yyyy-MM-dd')
    } catch { return '' }
}

# --------------------------------------------------------------------------
# Парсеры закладок браузеров
# --------------------------------------------------------------------------
function ConvertFrom-ChromeTime($v) {
    try {
        $x = [double]$v
        if ($x -gt 0) { return ($x / 1e6) - 11644473600 }
    } catch { }
    return $null
}

function Convert-ChromiumNode($n) {
    $added = ConvertFrom-ChromeTime $n.date_added
    if ($n.type -eq 'url') { return (New-BmLink $n.name $n.url $added) }
    $f = New-BmFolder $n.name $added
    if ($n.children) {
        foreach ($c in $n.children) { [void]$f.Children.Add((Convert-ChromiumNode $c)) }
    }
    return $f
}

function Read-Chromium($path) {
    $json = (Read-TextShared $path) | ConvertFrom-Json
    $root = New-BmFolder '' $null
    foreach ($p in $json.roots.PSObject.Properties) {
        $v = $p.Value
        if (($v -is [System.Management.Automation.PSCustomObject]) -and $v.type -eq 'folder') {
            [void]$root.Children.Add((Convert-ChromiumNode $v))
        }
    }
    return $root
}

$script:FFRoots = @{
    'menu________' = 'Bookmarks Menu'
    'toolbar_____' = 'Bookmarks Toolbar'
    'unfiled_____' = 'Other Bookmarks'
    'mobile______' = 'Mobile Bookmarks'
}

function Add-FFChildren($byParent, $parentId, $target) {
    if (-not $byParent.ContainsKey($parentId)) { return }
    foreach ($r in $byParent[$parentId]) {
        $type = [long]$r[2]
        $title = $r[3]
        $url = $r[4]
        $guid = $r[6]
        $ts = $null
        if ([long]$r[5] -gt 0) { $ts = [double]([long]$r[5]) / 1e6 }
        if ($type -eq 2) {
            if ($guid -eq 'tags________') { continue }
            $name = $title
            if ($guid -and $script:FFRoots.ContainsKey($guid)) { $name = $script:FFRoots[$guid] }
            $f = New-BmFolder $name $ts
            Add-FFChildren $byParent ([long]$r[0]) $f
            [void]$target.Children.Add($f)
        } elseif ($type -eq 1 -and $url -and (-not $url.StartsWith('place:'))) {
            [void]$target.Children.Add((New-BmLink $title $url $ts))
        }
    }
}

function Read-Firefox($db) {
    if ($script:SqliteErr) {
        throw ('Не удалось подготовить чтение Firefox: ' + $script:SqliteErr)
    }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('bmx_' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($tmp)
    $rows = $null
    try {
        foreach ($suf in @('', '-wal')) {
            $src = $db + $suf
            if (Test-Path -LiteralPath $src) { Copy-Shared $src (Join-Path $tmp ('places.sqlite' + $suf)) }
        }
        try {
            $rows = [WinSqlite]::Query((Join-Path $tmp 'places.sqlite'))
        } catch {
            throw ('Не удалось прочитать базу Firefox (' + $_.Exception.Message + '). ' +
                   'Экспортируйте закладки Firefox в HTML (Ctrl+Shift+O → Импорт и резервные копии → Экспорт закладок в HTML) ' +
                   'и добавьте файл кнопкой «Добавить файл…».')
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }

    $byParent = @{}
    $rootId = [long]1
    foreach ($r in $rows) {
        $p = [long]$r[1]
        if (-not $byParent.ContainsKey($p)) { $byParent[$p] = New-Object System.Collections.ArrayList }
        [void]$byParent[$p].Add($r)
        if ($r[6] -eq 'root________') { $rootId = [long]$r[0] }
    }
    $root = New-BmFolder '' $null
    Add-FFChildren $byParent $rootId $root
    return $root
}

function Read-Html($path) {
    $text = Read-TextShared $path
    $root = New-BmFolder '' $null
    $stack = New-Object System.Collections.ArrayList
    [void]$stack.Add($root)
    $pending = $null
    $first = $true
    $pattern = '(?is)<h3[^>]*>(.*?)</h3>|<a\s([^>]*)>(.*?)</a>|<dl\b|</dl\b'
    foreach ($m in [regex]::Matches($text, $pattern)) {
        $top = $stack[$stack.Count - 1]
        if ($m.Groups[1].Success) {
            $t = [regex]::Replace($m.Groups[1].Value, '<[^>]+>', '')
            $pending = New-BmFolder ([System.Net.WebUtility]::HtmlDecode($t).Trim()) $null
        } elseif ($m.Groups[2].Success) {
            $attrs = $m.Groups[2].Value
            $hm = [regex]::Match($attrs, '(?i)\bhref\s*=\s*"([^"]*)"')
            if ($hm.Success) {
                $url = [System.Net.WebUtility]::HtmlDecode($hm.Groups[1].Value)
                $ts = $null
                $dm = [regex]::Match($attrs, '(?i)\badd_date\s*=\s*"(\d+)"')
                if ($dm.Success) { $ts = [double]$dm.Groups[1].Value }
                $t = [regex]::Replace($m.Groups[3].Value, '<[^>]+>', '')
                [void]$top.Children.Add((New-BmLink ([System.Net.WebUtility]::HtmlDecode($t).Trim()) $url $ts))
            }
        } elseif ($m.Value.StartsWith('</')) {
            if ($stack.Count -gt 1) { $stack.RemoveAt($stack.Count - 1) }
        } else {
            if ($first) { $first = $false }
            elseif ($null -ne $pending) {
                [void]$top.Children.Add($pending)
                [void]$stack.Add($pending)
                $pending = $null
            } else {
                [void]$stack.Add($top)
            }
        }
    }
    return $root
}

function Read-Source($s) {
    if ($s.Kind -eq 'firefox') { return (Read-Firefox $s.Path) }
    if ($s.Kind -eq 'html') { return (Read-Html $s.Path) }
    return (Read-Chromium $s.Path)
}

# --------------------------------------------------------------------------
# Поиск браузеров
# --------------------------------------------------------------------------
function Find-Sources {
    $local = $env:LOCALAPPDATA
    $roam = $env:APPDATA

    $chromium = [ordered]@{
        'Chrome'   = (Join-Path $local 'Google\Chrome\User Data')
        'Edge'     = (Join-Path $local 'Microsoft\Edge\User Data')
        'Brave'    = (Join-Path $local 'BraveSoftware\Brave-Browser\User Data')
        'Vivaldi'  = (Join-Path $local 'Vivaldi\User Data')
        'Chromium' = (Join-Path $local 'Chromium\User Data')
        'Yandex'   = (Join-Path $local 'Yandex\YandexBrowser\User Data')
        'Opera'    = (Join-Path $roam 'Opera Software\Opera Stable')
        'Opera GX' = (Join-Path $roam 'Opera Software\Opera GX Stable')
    }
    foreach ($name in $chromium.Keys) {
        $root = $chromium[$name]
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { continue }
        $dirs = @(Get-Item -LiteralPath $root) + @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)
        foreach ($d in $dirs) {
            $f = Join-Path $d.FullName 'Bookmarks'
            if (Test-Path -LiteralPath $f -PathType Leaf) {
                [pscustomobject]@{ Browser = $name; Profile = $d.Name; Path = $f; Kind = 'chromium' }
            }
        }
    }

    $gecko = [ordered]@{
        'Firefox'   = 'Mozilla\Firefox'
        'Waterfox'  = 'Waterfox'
        'LibreWolf' = 'librewolf'
        'Floorp'    = 'Floorp'
        'Zen'       = 'zen'
    }
    foreach ($name in $gecko.Keys) {
        $pat = Join-Path $roam ($gecko[$name] + '\Profiles\*\places.sqlite')
        foreach ($f in @(Get-ChildItem -Path $pat -ErrorAction SilentlyContinue)) {
            [pscustomobject]@{ Browser = $name; Profile = $f.Directory.Name; Path = $f.FullName; Kind = 'firefox' }
        }
    }
}

function New-FileSource($path) {
    $ext = [IO.Path]::GetExtension($path).ToLowerInvariant()
    $leaf = [IO.Path]::GetFileName($path)
    if ($ext -eq '.html' -or $ext -eq '.htm') { $kind = 'html' }
    elseif ($ext -eq '.sqlite') { $kind = 'firefox' }
    else { $kind = 'chromium' }
    if ($leaf -eq 'Bookmarks') {
        $label = 'Файл ' + [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($path))
    } else {
        $label = 'Файл ' + [IO.Path]::GetFileNameWithoutExtension($path)
    }
    return [pscustomobject]@{ Browser = $label; Profile = ''; Path = $path; Kind = $kind }
}

# --------------------------------------------------------------------------
# Запись закладок на диск (левая панель → правая)
# --------------------------------------------------------------------------
function Get-SafeName($s, $max) {
    $s = [regex]::Replace([string]$s, '[<>:"/\\|?*\x00-\x1f]', '_')
    $s = [regex]::Replace($s, '\s+', ' ').Trim()
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max) }
    if ($s.Length -gt 0 -and [char]::IsHighSurrogate($s[$s.Length - 1])) { $s = $s.Substring(0, $s.Length - 1) }
    $s = $s.TrimEnd('.', ' ')
    if ($s -match '(?i)^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\..*)?$') { $s = '_' + $s }
    if ($s.Length -eq 0) { $s = 'untitled' }
    return $s
}

function New-ExportCtx($fmt, $keepEmpty) {
    return @{
        Fmt = $fmt; KeepEmpty = [bool]$keepEmpty
        Seen = @{}; Names = @{}
        Written = 0; Dups = 0; Failed = 0; Counter = 0; LastErr = ''
        Enc = $script:Utf8; Epoch = $script:Epoch
    }
}

function Write-Nodes($nodes, $dir, $ctx) {
    foreach ($n in $nodes) {
        if ($null -eq $n.Url) {
            if (-not ($ctx.KeepEmpty -or (Test-HasLinks $n))) { continue }
            $ft = $n.Title
            if ([string]::IsNullOrWhiteSpace($ft)) { $ft = 'Без названия' }
            $sub = Join-Path $dir (Get-SafeName $ft 80)
            if ($ctx.KeepEmpty) { try { [void][IO.Directory]::CreateDirectory($sub) } catch { } }
            Write-Nodes $n.Children $sub $ctx
            continue
        }

        $url = ([string]$n.Url).Trim() -replace '[\r\n]', ''
        if ($url.Length -eq 0) { continue }

        $key = $dir.ToLowerInvariant()
        if (-not $ctx.Seen.ContainsKey($key)) {
            # учитываем то, что уже лежит в папке: не перезаписываем и не плодим дубликаты
            $seenSet = New-Object 'System.Collections.Generic.HashSet[string]'
            $nameSet = New-Object 'System.Collections.Generic.HashSet[string]'
            if ([IO.Directory]::Exists($dir)) {
                try {
                    foreach ($ef in [IO.Directory]::GetFiles($dir)) {
                        [void]$nameSet.Add([IO.Path]::GetFileName($ef).ToLowerInvariant())
                        $x = [IO.Path]::GetExtension($ef).ToLowerInvariant()
                        if ($x -eq '.url' -or $x -eq '.md') {
                            $eu = Get-LinkUrl $ef
                            if ($eu) { [void]$seenSet.Add($eu) }
                        }
                    }
                } catch { }
            }
            $ctx.Seen[$key] = $seenSet
            $ctx.Names[$key] = $nameSet
        }
        if (-not $ctx.Seen[$key].Add($url)) { $ctx.Dups++; continue }

        $title = ([string]$n.Title).Trim()
        if ($title.Length -eq 0) {
            try { $title = ([Uri]$url).Host } catch { $title = '' }
            if ($title.Length -eq 0) { $title = $url }
        }
        $ext = '.url'
        if ($ctx.Fmt -eq 'md') { $ext = '.md' }
        $base = Get-SafeName $title 100
        $name = $base + $ext
        $i = 2
        while (-not $ctx.Names[$key].Add($name.ToLowerInvariant())) {
            $name = $base + ' (' + $i + ')' + $ext
            $i++
        }

        if ($ctx.Fmt -eq 'md') {
            $mdTitle = $title -replace '[\r\n]+', ' '
            $content = "# $mdTitle`r`n`r`n<$url>`r`n"
        } else {
            $content = "[InternetShortcut]`r`nURL=$url`r`n"
        }

        $path = Join-Path $dir $name
        try {
            [void][IO.Directory]::CreateDirectory($dir)
            [IO.File]::WriteAllText($path, $content, $ctx.Enc)
            $ctx.Written++
            if ($null -ne $n.Added -and [double]$n.Added -gt 86400) {
                try { [IO.File]::SetLastWriteTimeUtc($path, $ctx.Epoch.AddSeconds([double]$n.Added)) } catch { }
            }
        } catch {
            $ctx.Failed++
            $ctx.LastErr = $_.Exception.Message
        }
        $ctx.Counter++
        if (($ctx.Counter % 100) -eq 0) { [System.Windows.Forms.Application]::DoEvents() }
    }
}

# --------------------------------------------------------------------------
# Чтение с диска в узлы (правая панель → левая) и экспорт в HTML
# --------------------------------------------------------------------------
function Convert-DiskItem($fsi, $stats, $depth) {
    if ($depth -gt 30) { return $null }
    if ($fsi -is [IO.DirectoryInfo]) {
        if (([int]$fsi.Attributes -band 1024) -ne 0) { $stats.Skipped++; return $null }   # ссылки/junction
        $folder = New-BmFolder $fsi.Name $null
        try {
            foreach ($e in @($fsi.GetDirectories() | Sort-Object Name)) {
                $c = Convert-DiskItem $e $stats ($depth + 1)
                if ($null -ne $c) { [void]$folder.Children.Add($c) }
            }
            foreach ($e in @($fsi.GetFiles() | Sort-Object Name)) {
                $c = Convert-DiskItem $e $stats ($depth + 1)
                if ($null -ne $c) { [void]$folder.Children.Add($c) }
            }
        } catch { $stats.Skipped++ }
        return $folder
    }
    $ext = $fsi.Extension.ToLowerInvariant()
    $added = ($fsi.LastWriteTimeUtc - $script:Epoch).TotalSeconds
    if ($ext -eq '.url' -or $ext -eq '.md') {
        $u = Get-LinkUrl $fsi.FullName
        if (-not $u) { $stats.Skipped++; return $null }
        return (New-BmLink ([IO.Path]::GetFileNameWithoutExtension($fsi.Name)) $u $added)
    }
    if ($ext -eq '.html' -or $ext -eq '.htm') {
        try {
            $r = Read-Html $fsi.FullName
            $folder = New-BmFolder ([IO.Path]::GetFileNameWithoutExtension($fsi.Name)) $added
            $folder.Children = $r.Children
            return $folder
        } catch { $stats.Skipped++; return $null }
    }
    $stats.Skipped++
    return $null
}

# Слияние узла в папку-приёмник: одноимённые папки объединяются, одинаковые адреса пропускаются
function Merge-Node($target, $node, $stats) {
    if ($null -eq $node.Url) {
        $existing = $null
        foreach ($c in $target.Children) {
            if ($null -eq $c.Url -and $c.Title -ieq $node.Title) { $existing = $c; break }
        }
        if ($null -eq $existing) {
            [void]$target.Children.Add($node)
            $stats.Folders++
            $stats.Links += (Measure-Links $node)
        } else {
            foreach ($k in @($node.Children)) { Merge-Node $existing $k $stats }
        }
    } else {
        $dup = $false
        foreach ($c in $target.Children) {
            if ($null -ne $c.Url -and $c.Url -ceq $node.Url) { $dup = $true; break }
        }
        if ($dup) { $stats.Dups++ } else { [void]$target.Children.Add($node); $stats.Links++ }
    }
}

function Add-NetscapeNode($sb, $n) {
    $t = [System.Net.WebUtility]::HtmlEncode([string]$n.Title)
    if ($null -eq $n.Url) {
        [void]$sb.AppendLine('<DT><H3>' + $t + '</H3>')
        [void]$sb.AppendLine('<DL><p>')
        foreach ($c in $n.Children) { Add-NetscapeNode $sb $c }
        [void]$sb.AppendLine('</DL><p>')
    } else {
        $u = [System.Net.WebUtility]::HtmlEncode([string]$n.Url)
        $d = ''
        if ($null -ne $n.Added -and [double]$n.Added -gt 86400) { $d = ' ADD_DATE="' + [long][math]::Floor([double]$n.Added) + '"' }
        [void]$sb.AppendLine('<DT><A HREF="' + $u + '"' + $d + '>' + $t + '</A>')
    }
}
function ConvertTo-NetscapeHtml($nodes) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!DOCTYPE NETSCAPE-Bookmark-file-1>')
    [void]$sb.AppendLine('<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">')
    [void]$sb.AppendLine('<TITLE>Bookmarks</TITLE>')
    [void]$sb.AppendLine('<H1>Bookmarks</H1>')
    [void]$sb.AppendLine('<DL><p>')
    foreach ($n in $nodes) { Add-NetscapeNode $sb $n }
    [void]$sb.AppendLine('</DL><p>')
    return $sb.ToString()
}

# --------------------------------------------------------------------------
# Вспомогательные элементы интерфейса
# --------------------------------------------------------------------------
function New-Ctl($type, $x, $y, $w, $h, $text) {
    $c = New-Object $type
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, $h)
    if ($null -ne $text) { $c.Text = $text }
    return $c
}

function Show-Error($err) {
    try {
        Add-Content -Path (Join-Path $env:TEMP 'BookmarksManager.log') -Value ((Get-Date).ToString('s') + ' ' + ($err | Out-String))
    } catch { }
    [void][System.Windows.Forms.MessageBox]::Show([string]$err.Exception.Message, 'Ошибка', 'OK', 'Error')
}
function Show-Info($msg) {
    [void][System.Windows.Forms.MessageBox]::Show([string]$msg, 'Менеджер закладок', 'OK', 'Information')
}
function Confirm-Action($msg) {
    return ([System.Windows.Forms.MessageBox]::Show([string]$msg, 'Подтверждение', 'YesNo', 'Question') -eq 'Yes')
}

# Диалог с несколькими текстовыми полями. Возвращает массив строк или $null при отмене.
function Show-InputDialog($title, $fields) {
    $fields = @($fields)
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $title
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.StartPosition = 'CenterParent'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(480, (16 + 54 * $fields.Count + 50))
    $boxes = @()
    $y = 12
    foreach ($f in $fields) {
        $dlg.Controls.Add((New-Ctl 'System.Windows.Forms.Label' 12 $y 456 18 $f.Label))
        $tb = New-Ctl 'System.Windows.Forms.TextBox' 12 ($y + 20) 456 24 $f.Value
        $dlg.Controls.Add($tb)
        $boxes += $tb
        $y += 54
    }
    $ok = New-Ctl 'System.Windows.Forms.Button' 296 ($y + 6) 84 28 'OK'
    $ok.DialogResult = 'OK'
    $cancel = New-Ctl 'System.Windows.Forms.Button' 388 ($y + 6) 84 28 'Отмена'
    $cancel.DialogResult = 'Cancel'
    $dlg.Controls.Add($ok)
    $dlg.Controls.Add($cancel)
    $dlg.AcceptButton = $ok
    $dlg.CancelButton = $cancel
    $dlg.ActiveControl = $boxes[0]
    if ($dlg.ShowDialog($form) -eq 'OK') {
        $res = @()
        foreach ($b in $boxes) { $res += $b.Text }
        return , $res
    }
    return $null
}

function New-IconBitmap($kind) {
    $bmp = New-Object System.Drawing.Bitmap(16, 16)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = 'AntiAlias'
        if ($kind -eq 'folder') {
            $b1 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 214, 160, 40))
            $b2 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 247, 202, 84))
            $g.FillRectangle($b1, 1, 2, 6, 4)
            $g.FillRectangle($b2, 1, 4, 14, 10)
        } elseif ($kind -eq 'link') {
            $b1 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 58, 120, 200))
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 1)
            $g.FillEllipse($b1, 1, 1, 14, 14)
            $g.DrawEllipse($pen, 5, 1, 6, 13)
            $g.DrawLine($pen, 1, 8, 15, 8)
        } elseif ($kind -eq 'up') {
            $b1 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 60, 150, 70))
            $pts = [System.Drawing.Point[]]@(
                (New-Object System.Drawing.Point(8, 2)), (New-Object System.Drawing.Point(14, 9)),
                (New-Object System.Drawing.Point(10, 9)), (New-Object System.Drawing.Point(10, 14)),
                (New-Object System.Drawing.Point(6, 14)), (New-Object System.Drawing.Point(6, 9)),
                (New-Object System.Drawing.Point(2, 9)))
            $g.FillPolygon($b1, $pts)
        } else {
            $b1 = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 120, 120, 120), 1)
            $g.FillRectangle($b1, 3, 1, 10, 14)
            $g.DrawRectangle($pen, 3, 1, 10, 14)
        }
    } finally { $g.Dispose() }
    return $bmp
}

# --------------------------------------------------------------------------
# Построение окна
# --------------------------------------------------------------------------
$script:Active = 'L'
$script:IconItemsL = @{}
$script:IconItemsR = @{}
$script:LocalWasBusy = $false
$script:Dirty = $false
$script:Extra = New-Object System.Collections.ArrayList
$script:LRoot = $null
$script:LStack = New-Object System.Collections.ArrayList
$docs = [Environment]::GetFolderPath('MyDocuments')
$script:RPath = $docs
$script:RStart = $docs
if (Test-Path -LiteralPath (Join-Path $docs 'Bookmarks') -PathType Container) { $script:RStart = Join-Path $docs 'Bookmarks' }

$imgs = New-Object System.Windows.Forms.ImageList
$imgs.ColorDepth = 'Depth32Bit'
$imgs.ImageSize = New-Object System.Drawing.Size(16, 16)
foreach ($k in @('folder', 'link', 'up', 'file')) { $imgs.Images.Add($k, (New-IconBitmap $k)) }

$form = New-Ctl 'System.Windows.Forms.Form' 0 0 1140 700 'Менеджер закладок'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(900, 540)
$form.KeyPreview = $true

function New-PaneList($cols) {
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = 'Details'
    $lv.FullRowSelect = $true
    $lv.MultiSelect = $true
    $lv.HideSelection = $false
    $lv.Dock = 'Fill'
    $lv.SmallImageList = $imgs
    foreach ($c in $cols) { [void]$lv.Columns.Add($c[0], $c[1]) }
    return $lv
}
function New-PaneHeader($text) {
    $h = New-Object System.Windows.Forms.Label
    $h.Text = $text
    $h.Dock = 'Top'
    $h.Height = 22
    $h.TextAlign = 'MiddleLeft'
    $h.Padding = New-Object System.Windows.Forms.Padding(4, 0, 0, 0)
    $h.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
    return $h
}

$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'

# --- левая панель
$lvL = New-PaneList @(@('Название', 270), @('Адрес', 330), @('Добавлено', 90))
$txtL = New-Object System.Windows.Forms.TextBox
$txtL.Dock = 'Top'
$txtL.ReadOnly = $true
$hdrL = New-PaneHeader 'Закладки браузеров — рабочая копия в памяти (браузеры не затрагиваются)'
$split.Panel1.Controls.Add($lvL)
$split.Panel1.Controls.Add($txtL)
$split.Panel1.Controls.Add($hdrL)

# --- правая панель
$lvR = New-PaneList @(@('Имя', 250), @('Ссылка', 300), @('Размер', 80), @('Изменён', 120))
$pnlR = New-Object System.Windows.Forms.Panel
$pnlR.Dock = 'Top'
$pnlR.Height = 24
$txtR = New-Object System.Windows.Forms.TextBox
$txtR.Dock = 'Fill'
$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = 'Обзор…'
$btnBrowse.Dock = 'Right'
$btnBrowse.Width = 70
$pnlR.Controls.Add($txtR)
$pnlR.Controls.Add($btnBrowse)
$hdrR = New-PaneHeader 'Диск — файлы и папки'
$split.Panel2.Controls.Add($lvR)
$split.Panel2.Controls.Add($pnlR)
$split.Panel2.Controls.Add($hdrR)

# --- нижняя панель: кнопки и статус
$bar = New-Object System.Windows.Forms.FlowLayoutPanel
$bar.Dock = 'Bottom'
$bar.Height = 44
$bar.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 0)
function New-BarButton($text, $w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Size = New-Object System.Drawing.Size($w, 30)
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
    $bar.Controls.Add($b)
    return $b
}
$btnRename = New-BarButton 'F2 Правка' 90
$btnCopy = New-BarButton 'F5 Копировать →' 140
$btnMkdir = New-BarButton 'F7 Папка' 80
$btnNewBm = New-BarButton 'Shift+F4 Закладка' 130
$btnDelete = New-BarButton 'F8 Удалить' 90
$btnSave = New-BarButton 'F9 Сохранить в HTML…' 160
$btnAddFile = New-BarButton 'Добавить файл…' 120
$btnRefresh = New-BarButton 'Обновить' 80
$lblFmt = New-Object System.Windows.Forms.Label
$lblFmt.Text = 'Формат на диске:'
$lblFmt.AutoSize = $true
$lblFmt.Margin = New-Object System.Windows.Forms.Padding(10, 8, 4, 0)
$bar.Controls.Add($lblFmt)
$cmbFmt = New-Object System.Windows.Forms.ComboBox
$cmbFmt.DropDownStyle = 'DropDownList'
$cmbFmt.Width = 130
[void]$cmbFmt.Items.Add('.url (ярлыки)')
[void]$cmbFmt.Items.Add('.md (заметки)')
$cmbFmt.SelectedIndex = 0
$cmbFmt.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 0)
$bar.Controls.Add($cmbFmt)
$chkIcons = New-Object System.Windows.Forms.CheckBox
$chkIcons.Text = 'Докачивать недостающие иконки из интернета'
$chkIcons.AutoSize = $true
$chkIcons.Checked = $true
$chkIcons.Margin = New-Object System.Windows.Forms.Padding(12, 6, 0, 0)
$bar.Controls.Add($chkIcons)
$iconTimer = New-Object System.Windows.Forms.Timer
$iconTimer.Interval = 400

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Dock = 'Bottom'
$lblStatus.Height = 22
$lblStatus.TextAlign = 'MiddleLeft'
$lblStatus.Padding = New-Object System.Windows.Forms.Padding(6, 0, 0, 0)
$lblStatus.BorderStyle = 'Fixed3D'

$form.Controls.Add($split)
$form.Controls.Add($bar)
$form.Controls.Add($lblStatus)

function Set-Status($msg) { $lblStatus.Text = [string]$msg }

# --- иконки сайтов в списках
function Get-HostKey($url) {
    $u = $null
    if ([Uri]::TryCreate([string]$url, [UriKind]::Absolute, [ref]$u)) {
        if ($u.Scheme -eq 'http' -or $u.Scheme -eq 'https') { return $u.Authority.ToLowerInvariant() }
    }
    return $null
}
function Add-SiteImage($key) {
    if ($imgs.Images.ContainsKey($key)) { return }
    $bmp = [FaviconService]::Load($key)
    if ($null -ne $bmp) {
        $imgs.Images.Add($key, $bmp)
        $bmp.Dispose()
    }
}
function Set-SiteIcon($item, $url, $store) {
    if (-not $script:IconsOk) { return }
    $key = Get-HostKey $url
    if ($null -eq $key) { return }
    if (-not $imgs.Images.ContainsKey($key)) {
        $r = [FaviconService]::Request($key)
        if ($r -eq 1) {
            Add-SiteImage $key
        } elseif ($r -eq 0) {
            if (-not $store.ContainsKey($key)) { $store[$key] = New-Object System.Collections.ArrayList }
            [void]$store[$key].Add($item)
            return
        }
    }
    if ($imgs.Images.ContainsKey($key)) { $item.ImageKey = $key }
}
# Запустить фоновое чтение иконок из локальной базы браузера (Chrome/Edge/... — Favicons, Firefox — favicons.sqlite)
function Start-LocalIcons($s) {
    if (-not $script:IconsOk) { return }
    try {
        $dir = Split-Path -Parent $s.Path
        if ($s.Kind -eq 'chromium') {
            $db = Join-Path $dir 'Favicons'
            $kind = 'chrome'
        } elseif ($s.Kind -eq 'firefox') {
            $db = Join-Path $dir 'favicons.sqlite'
            $kind = 'firefox'
        } else { return }
        if (Test-Path -LiteralPath $db -PathType Leaf) {
            [FaviconService]::ImportLocal($kind, $db)
            $script:LocalWasBusy = $true
        }
    } catch { }
}
function Receive-Icons {
    if (-not $script:IconsOk) { return }
    $busy = [FaviconService]::LocalBusy
    if ($script:LocalWasBusy -and (-not $busy)) {
        $msg = 'Иконки из баз браузеров загружены: ' + [FaviconService]::LocalCount + ' сайтов'
        if ([FaviconService]::LocalErrors -gt 0) {
            $msg += '. Часть баз прочитать не удалось (если браузер открыт — закройте его и нажмите «Обновить»)'
        }
        Set-Status $msg
    }
    $script:LocalWasBusy = $busy
    $n = 0
    while ($n -lt 30) {
        $h = [FaviconService]::TryDequeueDone()
        if ($null -eq $h) { break }
        $n++
        Add-SiteImage $h
        if ($imgs.Images.ContainsKey($h)) {
            foreach ($store in @($script:IconItemsL, $script:IconItemsR)) {
                if ($store.ContainsKey($h)) {
                    foreach ($it in $store[$h]) { $it.ImageKey = $h }
                    $store.Remove($h)
                }
            }
        }
    }
}
# Повторно проставить иконки уже показанным элементам (например, после включения галочки)
function Update-ItemIcons {
    $script:IconItemsL = @{}
    $script:IconItemsR = @{}
    foreach ($it in $lvL.Items) {
        if (($it.Tag -is [hashtable]) -and ($null -ne $it.Tag.Url)) { Set-SiteIcon $it $it.Tag.Url $script:IconItemsL }
    }
    foreach ($it in $lvR.Items) {
        if (($it.Tag -isnot [string]) -and $it.SubItems.Count -gt 1 -and $it.SubItems[1].Text) {
            Set-SiteIcon $it $it.SubItems[1].Text $script:IconItemsR
        }
    }
}

function Set-Active($which) {
    $script:Active = $which
    $hi = [System.Drawing.SystemColors]::Highlight
    $hiText = [System.Drawing.SystemColors]::HighlightText
    $ctl = [System.Drawing.SystemColors]::Control
    $ctlText = [System.Drawing.SystemColors]::ControlText
    if ($which -eq 'L') {
        $hdrL.BackColor = $hi; $hdrL.ForeColor = $hiText
        $hdrR.BackColor = $ctl; $hdrR.ForeColor = $ctlText
        $btnCopy.Text = 'F5 Копировать →'
    } else {
        $hdrR.BackColor = $hi; $hdrR.ForeColor = $hiText
        $hdrL.BackColor = $ctl; $hdrL.ForeColor = $ctlText
        $btnCopy.Text = '← F5 Копировать'
    }
}

# --------------------------------------------------------------------------
# Левая панель: рабочая копия закладок
# --------------------------------------------------------------------------
function Initialize-Left {
    $root = New-BmFolder 'Закладки' $null
    $all = New-Object System.Collections.ArrayList
    foreach ($s in @(Find-Sources)) { [void]$all.Add($s) }
    foreach ($s in $script:Extra) { [void]$all.Add($s) }
    $per = @{}
    foreach ($s in $all) { $per[$s.Browser] = 1 + [int]$per[$s.Browser] }
    foreach ($s in $all) {
        $label = [string]$s.Browser
        if ($per[$s.Browser] -gt 1 -and $s.Profile) { $label = $s.Browser + ' - ' + $s.Profile }
        $node = New-BmFolder $label $null
        $node.Loader = $s
        $node.Loaded = $false
        [void]$root.Children.Add($node)
    }
    $col = New-BmFolder 'Моя коллекция' $null
    $col.Loaded = $true
    [void]$root.Children.Add($col)
    $script:LRoot = $root
    $script:LStack = New-Object System.Collections.ArrayList
    [void]$script:LStack.Add($root)
    $script:Dirty = $false
    return $all.Count
}

function Ensure-Loaded($node) {
    if ($node.Loader -and (-not $node.Loaded)) {
        $form.UseWaitCursor = $true
        try {
            $r = Read-Source $node.Loader
            $node.Children = $r.Children
            $node.Loaded = $true
        } catch {
            Show-Info ('Не удалось прочитать «' + $node.Title + '»: ' + $_.Exception.Message)
            return $false
        } finally {
            $form.UseWaitCursor = $false
        }
    }
    return $true
}

function Update-Left($focusNode = $null, $fallbackIndex = -1) {
    $cur = $script:LStack[$script:LStack.Count - 1]
    $script:IconItemsL = @{}
    $lvL.BeginUpdate()
    try {
        $lvL.Items.Clear()
        if ($script:LStack.Count -gt 1) {
            $it = New-Object System.Windows.Forms.ListViewItem('..')
            $it.Tag = '..'
            $it.ImageKey = 'up'
            [void]$it.SubItems.Add('')
            [void]$it.SubItems.Add('')
            [void]$lvL.Items.Add($it)
        }
        foreach ($n in $cur.Children) {
            $title = [string]$n.Title
            if ($title.Length -eq 0) { $title = '(без названия)' }
            $it = New-Object System.Windows.Forms.ListViewItem($title)
            if ($null -eq $n.Url) {
                $it.ImageKey = 'folder'
                if ($n.Loader -and (-not $n.Loaded)) { $info = '<браузер>' } else { $info = '<папка>  (' + $n.Children.Count + ')' }
                [void]$it.SubItems.Add($info)
            } else {
                $it.ImageKey = 'link'
                [void]$it.SubItems.Add([string]$n.Url)
                Set-SiteIcon $it $n.Url $script:IconItemsL
            }
            [void]$it.SubItems.Add((Format-Added $n.Added))
            $it.Tag = $n
            [void]$lvL.Items.Add($it)
        }
    } finally { $lvL.EndUpdate() }
    # курсор: на папке, из которой вышли (если задана), иначе на первом элементе
    $target = $null
    if ($null -ne $focusNode) {
        foreach ($it in $lvL.Items) {
            if (($it.Tag -is [hashtable]) -and [object]::ReferenceEquals($it.Tag, $focusNode)) { $target = $it; break }
        }
    }
    if ($null -eq $target -and $lvL.Items.Count -gt 0) {
        $idx = 0
        if ($fallbackIndex -ge 0) { $idx = [math]::Min([int]$fallbackIndex, $lvL.Items.Count - 1) }
        $target = $lvL.Items[$idx]
    }
    if ($null -ne $target) {
        $target.Selected = $true
        $target.Focused = $true
        $target.EnsureVisible()
    }
    $parts = @()
    foreach ($n in $script:LStack) { $parts += [string]$n.Title }
    $txtL.Text = ($parts -join ' \ ')
}

function Get-LeftSelection {
    foreach ($it in $lvL.SelectedItems) { if ($it.Tag -isnot [string]) { $it.Tag } }
}
function Test-LeftEditable {
    if ($script:LStack.Count -le 1) {
        Show-Info 'Это список браузеров. Откройте браузер или «Мою коллекцию» (двойной щелчок), затем выполните действие.'
        return $false
    }
    return $true
}
function Move-LeftUp {
    if ($script:LStack.Count -gt 1) {
        $from = $script:LStack[$script:LStack.Count - 1]
        $script:LStack.RemoveAt($script:LStack.Count - 1)
        Update-Left $from
    }
}
function Open-Url($u) {
    if ($u -match '(?i)^(https?|ftp)://') { Start-Process $u }
    else { Show-Info ('Открытие ссылок такого типа отключено: ' + $u) }
}
function Open-LeftItem {
    if ($lvL.SelectedItems.Count -eq 0) { return }
    $it = $lvL.SelectedItems[0]
    if ($it.Tag -is [string]) { Move-LeftUp; return }
    $n = $it.Tag
    if ($null -eq $n.Url) {
        if (-not (Ensure-Loaded $n)) { return }
        [void]$script:LStack.Add($n)
        Update-Left
    } else {
        Open-Url $n.Url
    }
}

# --------------------------------------------------------------------------
# Правая панель: диск
# --------------------------------------------------------------------------
function Update-Right($focusPath = $null, $fallbackIndex = -1) {
    $p = $script:RPath
    $di = New-Object IO.DirectoryInfo($p)
    $script:IconItemsR = @{}
    $lvR.BeginUpdate()
    try {
        $lvR.Items.Clear()
        if ($di.Parent) {
            $it = New-Object System.Windows.Forms.ListViewItem('..')
            $it.Tag = '..'
            $it.ImageKey = 'up'
            foreach ($i in 1..3) { [void]$it.SubItems.Add('') }
            [void]$lvR.Items.Add($it)
        }
        $dirs = @($di.GetDirectories() | Where-Object { (([int]$_.Attributes) -band 6) -eq 0 } | Sort-Object Name)
        foreach ($d in $dirs) {
            $it = New-Object System.Windows.Forms.ListViewItem($d.Name)
            $it.ImageKey = 'folder'
            [void]$it.SubItems.Add('')
            [void]$it.SubItems.Add('<папка>')
            [void]$it.SubItems.Add($d.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
            $it.Tag = $d
            [void]$lvR.Items.Add($it)
        }
        $files = @($di.GetFiles() | Where-Object { (([int]$_.Attributes) -band 6) -eq 0 } | Sort-Object Name)
        foreach ($f in $files) {
            $it = New-Object System.Windows.Forms.ListViewItem($f.Name)
            $ext = $f.Extension.ToLowerInvariant()
            $u = ''
            if ($ext -eq '.url' -or $ext -eq '.md') {
                $it.ImageKey = 'link'
                $got = Get-LinkUrl $f.FullName
                if ($got) { $u = $got; Set-SiteIcon $it $got $script:IconItemsR }
            } else {
                $it.ImageKey = 'file'
            }
            [void]$it.SubItems.Add($u)
            [void]$it.SubItems.Add((Format-Size $f.Length))
            [void]$it.SubItems.Add($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
            $it.Tag = $f
            [void]$lvR.Items.Add($it)
        }
    } finally { $lvR.EndUpdate() }
    # курсор: на папке, из которой вышли (если задана), иначе на первом элементе
    $target = $null
    if ($focusPath) {
        $want = ([string]$focusPath).TrimEnd('\')
        foreach ($it in $lvR.Items) {
            if (($it.Tag -isnot [string]) -and (([string]$it.Tag.FullName).TrimEnd('\') -ieq $want)) { $target = $it; break }
        }
    }
    if ($null -eq $target -and $lvR.Items.Count -gt 0) {
        $idx = 0
        if ($fallbackIndex -ge 0) { $idx = [math]::Min([int]$fallbackIndex, $lvR.Items.Count - 1) }
        $target = $lvR.Items[$idx]
    }
    if ($null -ne $target) {
        $target.Selected = $true
        $target.Focused = $true
        $target.EnsureVisible()
    }
    $txtR.Text = $p
}

function Set-RightPath($path, $focusPath = $null) {
    try {
        $full = [IO.Path]::GetFullPath(([string]$path).Trim().Trim('"'))
        $di = New-Object IO.DirectoryInfo($full)
        if (-not $di.Exists) {
            Show-Info ('Папка не найдена: ' + $full)
            $txtR.Text = $script:RPath
            return
        }
        [void]$di.GetFileSystemInfos()
        $script:RPath = $di.FullName
        Update-Right $focusPath
    } catch {
        Show-Info ('Не удалось открыть папку: ' + $_.Exception.Message)
        $txtR.Text = $script:RPath
    }
}
function Move-RightUp {
    $parent = [IO.Directory]::GetParent($script:RPath)
    if ($parent) { Set-RightPath $parent.FullName $script:RPath }
}
function Get-RightSelection {
    foreach ($it in $lvR.SelectedItems) { if ($it.Tag -isnot [string]) { $it.Tag } }
}
function Open-RightItem {
    if ($lvR.SelectedItems.Count -eq 0) { return }
    $it = $lvR.SelectedItems[0]
    if ($it.Tag -is [string]) { Move-RightUp; return }
    $f = $it.Tag
    if ($f -is [IO.DirectoryInfo]) { Set-RightPath $f.FullName; return }
    $ext = $f.Extension.ToLowerInvariant()
    if ($ext -eq '.url' -or $ext -eq '.md') {
        $u = Get-LinkUrl $f.FullName
        if ($u) { Open-Url $u } else { Show-Info 'В файле не найден адрес.' }
    } elseif ($ext -eq '.txt' -or $ext -eq '.html' -or $ext -eq '.htm') {
        Invoke-Item -LiteralPath $f.FullName
    } else {
        Show-Info 'Открытие файлов этого типа из менеджера закладок отключено.'
    }
}

# --------------------------------------------------------------------------
# Операции (действуют на активную панель)
# --------------------------------------------------------------------------
function Rename-Left {
    $sel = @(Get-LeftSelection)
    if ($sel.Count -ne 1) { Show-Info 'Выделите один элемент.'; return }
    if (-not (Test-LeftEditable)) { return }
    $n = $sel[0]
    if ($null -eq $n.Url) {
        $r = Show-InputDialog 'Переименовать папку' @(@{ Label = 'Название:'; Value = $n.Title })
    } else {
        $r = Show-InputDialog 'Изменить закладку' @(@{ Label = 'Название:'; Value = $n.Title }, @{ Label = 'Адрес (URL):'; Value = $n.Url })
    }
    if ($null -eq $r) { return }
    $r = @($r)
    $n.Title = $r[0].Trim()
    if ($null -ne $n.Url) {
        $u = $r[1].Trim()
        if ($u.Length -eq 0) { Show-Info 'Адрес не может быть пустым.'; return }
        $n.Url = $u
    }
    $script:Dirty = $true
    Update-Left $n
}

function Rename-Right {
    $sel = @(Get-RightSelection)
    if ($sel.Count -ne 1) { Show-Info 'Выделите один элемент.'; return }
    $f = $sel[0]
    $isUrl = ($f -is [IO.FileInfo]) -and ($f.Extension -ieq '.url')
    if ($isUrl) {
        $r = Show-InputDialog 'Изменить закладку' @(
            @{ Label = 'Имя файла (без .url):'; Value = $f.Name.Substring(0, $f.Name.Length - 4) },
            @{ Label = 'Адрес (URL):'; Value = (Get-LinkUrl $f.FullName) })
    } else {
        $r = Show-InputDialog 'Переименовать' @(@{ Label = 'Новое имя:'; Value = $f.Name })
    }
    if ($null -eq $r) { return }
    $r = @($r)
    $newName = Get-SafeName $r[0] 150
    if ($isUrl) { $newName += '.url' }
    $parent = [IO.Path]::GetDirectoryName($f.FullName)
    $newPath = Join-Path $parent $newName
    if (-not ($newPath -ceq $f.FullName)) {
        $caseOnly = ($newPath -ieq $f.FullName)
        if ((-not $caseOnly) -and (Test-Path -LiteralPath $newPath)) {
            Show-Info 'Элемент с таким именем уже существует.'
            return
        }
        $tmp = $newPath
        if ($caseOnly) { $tmp = Join-Path $parent ([Guid]::NewGuid().ToString('N')) }
        if ($f -is [IO.DirectoryInfo]) {
            [IO.Directory]::Move($f.FullName, $tmp)
            if ($caseOnly) { [IO.Directory]::Move($tmp, $newPath) }
        } else {
            [IO.File]::Move($f.FullName, $tmp)
            if ($caseOnly) { [IO.File]::Move($tmp, $newPath) }
        }
    }
    if ($isUrl) {
        $u = ([string]$r[1]).Trim() -replace '[\r\n]', ''
        if ($u.Length -gt 0) { [IO.File]::WriteAllText($newPath, "[InternetShortcut]`r`nURL=$u`r`n", $script:Utf8) }
    }
    Update-Right $newPath
}

function New-FolderLeft {
    if (-not (Test-LeftEditable)) { return }
    $r = Show-InputDialog 'Новая папка' @(@{ Label = 'Название папки:'; Value = '' })
    if ($null -eq $r) { return }
    $name = ([string]@($r)[0]).Trim()
    if ($name.Length -eq 0) { return }
    $cur = $script:LStack[$script:LStack.Count - 1]
    $nf = New-BmFolder $name $null
    [void]$cur.Children.Add($nf)
    $script:Dirty = $true
    Update-Left $nf
}
function New-FolderRight {
    $r = Show-InputDialog 'Новая папка' @(@{ Label = 'Название папки:'; Value = '' })
    if ($null -eq $r) { return }
    $name = ([string]@($r)[0]).Trim()
    if ($name.Length -eq 0) { return }
    $created = ([IO.Directory]::CreateDirectory((Join-Path $script:RPath (Get-SafeName $name 120)))).FullName
    Update-Right $created
}

function New-BookmarkLeft {
    if (-not (Test-LeftEditable)) { return }
    $r = Show-InputDialog 'Новая закладка' @(@{ Label = 'Название:'; Value = '' }, @{ Label = 'Адрес (URL):'; Value = 'https://' })
    if ($null -eq $r) { return }
    $r = @($r)
    $url = $r[1].Trim()
    if ($url.Length -eq 0 -or $url -eq 'https://') { Show-Info 'Укажите адрес.'; return }
    $title = $r[0].Trim()
    if ($title.Length -eq 0) { try { $title = ([Uri]$url).Host } catch { $title = $url } }
    $cur = $script:LStack[$script:LStack.Count - 1]
    $now = ([DateTime]::UtcNow - $script:Epoch).TotalSeconds
    $nb = New-BmLink $title $url $now
    [void]$cur.Children.Add($nb)
    $script:Dirty = $true
    Update-Left $nb
}
function New-BookmarkRight {
    $r = Show-InputDialog 'Новая закладка (файл .url)' @(@{ Label = 'Название:'; Value = '' }, @{ Label = 'Адрес (URL):'; Value = 'https://' })
    if ($null -eq $r) { return }
    $r = @($r)
    $url = ($r[1].Trim()) -replace '[\r\n]', ''
    if ($url.Length -eq 0 -or $url -eq 'https://') { Show-Info 'Укажите адрес.'; return }
    $title = $r[0].Trim()
    if ($title.Length -eq 0) { try { $title = ([Uri]$url).Host } catch { $title = 'bookmark' } }
    $base = Get-SafeName $title 100
    $path = Join-Path $script:RPath ($base + '.url')
    $i = 2
    while (Test-Path -LiteralPath $path) {
        $path = Join-Path $script:RPath ($base + ' (' + $i + ').url')
        $i++
    }
    [IO.File]::WriteAllText($path, "[InternetShortcut]`r`nURL=$url`r`n", $script:Utf8)
    Update-Right $path
}

function Remove-Left {
    $sel = @(Get-LeftSelection)
    if ($sel.Count -eq 0) { Show-Info 'Ничего не выделено.'; return }
    if (-not (Test-LeftEditable)) { return }
    if (-not (Confirm-Action ('Удалить из рабочей копии элементов: ' + $sel.Count + '?' + "`r`n`r`n" +
            'В самом браузере закладки останутся — изменяется только копия в этой программе.'))) { return }
    $idx = -1
    foreach ($it in $lvL.SelectedItems) { if ($idx -lt 0 -or $it.Index -lt $idx) { $idx = $it.Index } }
    $cur = $script:LStack[$script:LStack.Count - 1]
    foreach ($n in $sel) { $cur.Children.Remove($n) }
    $script:Dirty = $true
    Update-Left $null $idx
}
function Remove-Right {
    $sel = @(Get-RightSelection)
    if ($sel.Count -eq 0) { Show-Info 'Ничего не выделено.'; return }
    if (-not (Confirm-Action ('Переместить в Корзину элементов: ' + $sel.Count + '?'))) { return }
    $idx = -1
    foreach ($it in $lvR.SelectedItems) { if ($idx -lt 0 -or $it.Index -lt $idx) { $idx = $it.Index } }
    $failed = 0
    $lastErr = ''
    foreach ($f in $sel) {
        try {
            if ($f -is [IO.DirectoryInfo]) {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($f.FullName, 'OnlyErrorDialogs', 'SendToRecycleBin')
            } else {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($f.FullName, 'OnlyErrorDialogs', 'SendToRecycleBin')
            }
        } catch { $failed++; $lastErr = $_.Exception.Message }
    }
    Update-Right $null $idx
    if ($failed -gt 0) { Show-Info ('Не удалось удалить: ' + $failed + "`r`n" + $lastErr) }
}

function Copy-LeftToRight {
    $sel = @(Get-LeftSelection)
    if ($sel.Count -eq 0) { Show-Info 'Выделите слева закладки или папки (Ctrl+A — всё).'; return }
    if (-not [IO.Directory]::Exists($script:RPath)) { Show-Info 'Целевая папка справа недоступна.'; return }
    $fmt = 'url'
    if ($cmbFmt.SelectedIndex -eq 1) { $fmt = 'md' }
    $ctx = New-ExportCtx $fmt $true
    $form.UseWaitCursor = $true
    try {
        foreach ($n in $sel) { if (-not (Ensure-Loaded $n)) { return } }
        Write-Nodes $sel $script:RPath $ctx
    } finally { $form.UseWaitCursor = $false }
    Update-Right
    Update-Left
    $msg = 'На диск: записано файлов ' + $ctx.Written + ', пропущено дубликатов ' + $ctx.Dups
    if ($ctx.Failed -gt 0) {
        $msg += ', ошибок ' + $ctx.Failed
        Show-Info ('Не удалось записать файлов: ' + $ctx.Failed + "`r`n" + $ctx.LastErr)
    }
    Set-Status $msg
}

function Copy-RightToLeft {
    if (-not (Test-LeftEditable)) { return }
    $sel = @(Get-RightSelection)
    if ($sel.Count -eq 0) { Show-Info 'Выделите справа файлы закладок (.url, .md, .html) или папки.'; return }
    $target = $script:LStack[$script:LStack.Count - 1]
    $stats = @{ Links = 0; Folders = 0; Dups = 0; Skipped = 0 }
    $form.UseWaitCursor = $true
    try {
        foreach ($f in $sel) {
            $node = Convert-DiskItem $f $stats 0
            if ($null -ne $node) { Merge-Node $target $node $stats }
            [System.Windows.Forms.Application]::DoEvents()
        }
    } finally { $form.UseWaitCursor = $false }
    $script:Dirty = $true
    Update-Left
    Set-Status ('В рабочую копию добавлено закладок ' + $stats.Links + ', папок ' + $stats.Folders +
        ', пропущено дубликатов ' + $stats.Dups + ', пропущено файлов (не закладки) ' + $stats.Skipped)
}

function Save-LeftToHtml {
    $sel = @(Get-LeftSelection)
    $cur = $script:LStack[$script:LStack.Count - 1]
    if ($sel.Count -gt 0) { $nodes = $sel } else { $nodes = @($cur.Children) }
    if ($nodes.Count -eq 0) { Show-Info 'Нечего сохранять.'; return }
    foreach ($n in $nodes) { if (-not (Ensure-Loaded $n)) { return } }
    $dlg = New-Object System.Windows.Forms.SaveFileDialog
    $dlg.Title = 'Сохранить закладки в HTML (для импорта в браузер)'
    $dlg.Filter = 'HTML-файл закладок|*.html'
    $dlg.FileName = 'bookmarks.html'
    if ($dlg.ShowDialog() -ne 'OK') { return }
    $html = ConvertTo-NetscapeHtml $nodes
    [IO.File]::WriteAllText($dlg.FileName, $html, $script:Utf8)
    $script:Dirty = $false
    Set-Status ('Сохранено: ' + $dlg.FileName + '. Импорт в браузере: Закладки → Импорт → HTML-файл.')
}

function Invoke-Rename { if ($script:Active -eq 'L') { Rename-Left } else { Rename-Right } }
function Invoke-Copy { if ($script:Active -eq 'L') { Copy-LeftToRight } else { Copy-RightToLeft } }
function Invoke-NewFolder { if ($script:Active -eq 'L') { New-FolderLeft } else { New-FolderRight } }
function Invoke-NewBookmark { if ($script:Active -eq 'L') { New-BookmarkLeft } else { New-BookmarkRight } }
function Invoke-Delete { if ($script:Active -eq 'L') { Remove-Left } else { Remove-Right } }

function Invoke-ListKey($which, $e) {
    $lv = $lvL
    if ($which -eq 'R') { $lv = $lvR }
    if ($e.KeyCode -eq 'Delete') {
        Invoke-Delete
    } elseif ($e.KeyCode -eq 'Back') {
        if ($which -eq 'L') { Move-LeftUp } else { Move-RightUp }
    } elseif ($e.KeyCode -eq 'A' -and $e.Control) {
        foreach ($it in $lv.Items) { $it.Selected = ($it.Tag -isnot [string]) }
    } else {
        return
    }
    $e.Handled = $true
    $e.SuppressKeyPress = $true
}

# --------------------------------------------------------------------------
# События
# --------------------------------------------------------------------------
$lvL.Add_Enter({ Set-Active 'L' })
$lvR.Add_Enter({ Set-Active 'R' })
$txtR.Add_Enter({ Set-Active 'R' })
$lvL.Add_ItemActivate({ try { Open-LeftItem } catch { Show-Error $_ } })
$lvR.Add_ItemActivate({ try { Open-RightItem } catch { Show-Error $_ } })
$lvL.Add_KeyDown({ param($s, $e) try { Invoke-ListKey 'L' $e } catch { Show-Error $_ } })
$lvR.Add_KeyDown({ param($s, $e) try { Invoke-ListKey 'R' $e } catch { Show-Error $_ } })

$txtR.Add_KeyDown({
    param($s, $e)
    if ($e.KeyCode -eq 'Return') {
        $e.Handled = $true
        $e.SuppressKeyPress = $true
        try { Set-RightPath $txtR.Text; $lvR.Focus() | Out-Null } catch { Show-Error $_ }
    }
})
$btnBrowse.Add_Click({
    try {
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Выберите папку'
        if ([IO.Directory]::Exists($script:RPath)) { $dlg.SelectedPath = $script:RPath }
        if ($dlg.ShowDialog() -eq 'OK') { Set-RightPath $dlg.SelectedPath }
    } catch { Show-Error $_ }
})

$btnRename.Add_Click({ try { Invoke-Rename } catch { Show-Error $_ } })
$btnCopy.Add_Click({ try { Invoke-Copy } catch { Show-Error $_ } })
$btnMkdir.Add_Click({ try { Invoke-NewFolder } catch { Show-Error $_ } })
$btnNewBm.Add_Click({ try { Invoke-NewBookmark } catch { Show-Error $_ } })
$btnDelete.Add_Click({ try { Invoke-Delete } catch { Show-Error $_ } })
$btnSave.Add_Click({ try { Save-LeftToHtml } catch { Show-Error $_ } })

$btnAddFile.Add_Click({
    try {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Title = 'Файл с закладками'
        $dlg.Multiselect = $true
        $dlg.Filter = 'Закладки|*.html;*.htm;*.json;*.sqlite;Bookmarks|Все файлы|*.*'
        if ($dlg.ShowDialog() -eq 'OK') {
            foreach ($p in $dlg.FileNames) {
                $s = New-FileSource $p
                Start-LocalIcons $s
                [void]$script:Extra.Add($s)
                $node = New-BmFolder $s.Browser $null
                $node.Loader = $s
                $node.Loaded = $false
                [void]$script:LRoot.Children.Insert($script:LRoot.Children.Count - 1, $node)
            }
            Update-Left
        }
    } catch { Show-Error $_ }
})

$btnRefresh.Add_Click({
    try {
        if ($script:Dirty -and -not (Confirm-Action 'Изменения рабочей копии будут потеряны. Перечитать закладки из браузеров?')) { return }
        foreach ($src in @(Find-Sources)) { Start-LocalIcons $src }
        foreach ($src in $script:Extra) { Start-LocalIcons $src }
        $cnt = Initialize-Left
        Update-Left
        Set-Status ('Источников закладок: ' + $cnt)
    } catch { Show-Error $_ }
})

$form.Add_KeyDown({
    param($s, $e)
    try {
        $handled = $true
        if ($e.KeyCode -eq 'F2') { Invoke-Rename }
        elseif ($e.KeyCode -eq 'F5') { Invoke-Copy }
        elseif ($e.KeyCode -eq 'F7') { Invoke-NewFolder }
        elseif ($e.KeyCode -eq 'F4' -and $e.Shift) { Invoke-NewBookmark }
        elseif ($e.KeyCode -eq 'F8') { Invoke-Delete }
        elseif ($e.KeyCode -eq 'F9') { Save-LeftToHtml }
        else { $handled = $false }
        if ($handled) { $e.Handled = $true; $e.SuppressKeyPress = $true }
    } catch { Show-Error $_ }
})

$form.Add_FormClosing({
    param($s, $e)
    if ($script:Dirty) {
        if (-not (Confirm-Action 'В левой панели есть изменения, не сохранённые в HTML (F9). Закрыть программу?')) { $e.Cancel = $true }
    }
})

$iconTimer.Add_Tick({ try { Receive-Icons } catch { } })
$chkIcons.Add_CheckedChanged({
    try {
        if ($script:IconsOk) {
            [FaviconService]::Enabled = [bool]$chkIcons.Checked
            if ($chkIcons.Checked) { Update-ItemIcons }
        }
    } catch { Show-Error $_ }
})

$form.Add_Shown({
    try {
        $split.SplitterDistance = [int]($split.Width / 2)
        if ($script:IconsOk) {
            [FaviconService]::Init((Join-Path $env:LOCALAPPDATA 'BookmarksManager\icons'), [bool]$chkIcons.Checked)
            foreach ($src in @(Find-Sources)) { Start-LocalIcons $src }
            $iconTimer.Start()
        } else {
            $chkIcons.Checked = $false
            $chkIcons.Enabled = $false
        }
        $cnt = Initialize-Left
        Update-Left
        Set-RightPath $script:RStart
        Set-Active 'L'
        [void]$lvL.Focus()
        Set-Status ('Найдено источников закладок: ' + $cnt + '.  Двойной щелчок — открыть, Ctrl+A — выделить всё, F5 — копировать в другую панель.')
    } catch { Show-Error $_ }
})

try {
    [void]$form.ShowDialog()
} catch {
    Show-Error $_
    exit 1
}
