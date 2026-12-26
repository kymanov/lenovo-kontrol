// ThinkPad Test Aracı — yerel yardımcılar ve test pencereleri.
// PowerShell 5.1 Add-Type ile derlenir: yalnızca C# 5 sözdizimi kullanın.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Management;
using System.Media;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

namespace TPTest
{
    // ------------------------------------------------------------------
    // NVMe SMART / Health günlüğü (IOCTL_STORAGE_QUERY_PROPERTY)
    // ------------------------------------------------------------------
    public class NvmeHealth
    {
        public int CriticalWarning { get; set; }
        public int TemperatureC { get; set; }
        public int AvailableSpare { get; set; }
        public int SpareThreshold { get; set; }
        public int PercentUsed { get; set; }
        public double ReadTB { get; set; }
        public double WrittenTB { get; set; }
        public long PowerCycles { get; set; }
        public long PowerOnHours { get; set; }
        public long UnsafeShutdowns { get; set; }
        public long MediaErrors { get; set; }
        public long ErrorLogEntries { get; set; }
        public long WarnTempMinutes { get; set; }
        public long CritTempMinutes { get; set; }
    }

    public static class Nvme
    {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(SafeFileHandle h, uint code, byte[] inBuf, int inSize, byte[] outBuf, int outSize, out int returned, IntPtr ov);

        const uint IOCTL_STORAGE_QUERY_PROPERTY = 0x002D1400;

        static void Put(byte[] b, int o, uint v) { BitConverter.GetBytes(v).CopyTo(b, o); }

        static byte[] ReadLog(int drive)
        {
            uint[] modes = { 0xC0000000u, 0u };
            uint[] props = { 50u, 49u };          // StorageDevice / StorageAdapter ProtocolSpecificProperty
            uint[] subs = { 0u, 0xFFFFFFFFu };
            foreach (uint mode in modes)
            {
                using (SafeFileHandle h = CreateFile("\\\\.\\PhysicalDrive" + drive, mode, 3, IntPtr.Zero, 3, 0, IntPtr.Zero))
                {
                    if (h.IsInvalid) continue;
                    foreach (uint prop in props)
                    {
                        foreach (uint sub in subs)
                        {
                            byte[] buf = new byte[48 + 512];
                            Put(buf, 0, prop);   // PropertyId
                            Put(buf, 4, 0);      // PropertyStandardQuery
                            Put(buf, 8, 3);      // ProtocolTypeNvme
                            Put(buf, 12, 2);     // NVMeDataTypeLogPage
                            Put(buf, 16, 2);     // Log sayfası 2: SMART / Health
                            Put(buf, 20, sub);
                            Put(buf, 24, 40);    // ProtocolDataOffset
                            Put(buf, 28, 512);   // ProtocolDataLength
                            int ret;
                            if (!DeviceIoControl(h, IOCTL_STORAGE_QUERY_PROPERTY, buf, buf.Length, buf, buf.Length, out ret, IntPtr.Zero)) continue;
                            int off = BitConverter.ToInt32(buf, 24);
                            int len = BitConverter.ToInt32(buf, 28);
                            if (off < 40 || len < 512 || 8 + off + 512 > buf.Length) continue;
                            byte[] log = new byte[512];
                            Buffer.BlockCopy(buf, 8 + off, log, 0, 512);
                            return log;
                        }
                    }
                }
            }
            return null;
        }

        public static NvmeHealth ReadHealth(int drive)
        {
            byte[] log;
            try { log = ReadLog(drive); } catch { return null; }
            if (log == null) return null;
            NvmeHealth h = new NvmeHealth();
            int kelvin = BitConverter.ToUInt16(log, 1);
            h.CriticalWarning = log[0];
            h.TemperatureC = kelvin > 0 ? kelvin - 273 : 0;
            h.AvailableSpare = log[3];
            h.SpareThreshold = log[4];
            h.PercentUsed = log[5];
            h.ReadTB = BitConverter.ToUInt64(log, 32) * 512000.0 / 1e12;
            h.WrittenTB = BitConverter.ToUInt64(log, 48) * 512000.0 / 1e12;
            h.PowerCycles = (long)BitConverter.ToUInt64(log, 112);
            h.PowerOnHours = (long)BitConverter.ToUInt64(log, 128);
            h.UnsafeShutdowns = (long)BitConverter.ToUInt64(log, 144);
            h.MediaErrors = (long)BitConverter.ToUInt64(log, 160);
            h.ErrorLogEntries = (long)BitConverter.ToUInt64(log, 176);
            h.WarnTempMinutes = BitConverter.ToUInt32(log, 192);
            h.CritTempMinutes = BitConverter.ToUInt32(log, 196);
            if (kelvin == 0 && h.PowerOnHours == 0 && h.PowerCycles == 0) return null;
            return h;
        }
    }

    // ------------------------------------------------------------------
    // İşlemci yük testi (tüm çekirdekler) + 2 sn'de bir ölçüm
    // ------------------------------------------------------------------
    public class StressSample
    {
        public double T { get; set; }
        public double Ops { get; set; }
        public double FreqMHz { get; set; }
        public double UtilPct { get; set; }
        public double TempC { get; set; }
        public double BatteryPct { get; set; }
        public double DischargeW { get; set; }
        public bool OnAC { get; set; }
    }

    public static class Stress
    {
        static volatile bool running;
        static long[] counters = new long[0];
        static List<Thread> workers = new List<Thread>();
        static Thread sampler;
        static readonly object sync = new object();
        static List<StressSample> samples = new List<StressSample>();
        static double duration;
        static readonly Stopwatch clock = new Stopwatch();
        public static double Sink;

        public static bool Running { get { return running; } }
        public static double Elapsed { get { return clock.Elapsed.TotalSeconds; } }
        public static double Duration { get { return duration; } }

        public static void Start(int threads, double seconds)
        {
            Stop();
            lock (sync) { samples = new List<StressSample>(); }
            duration = seconds;
            counters = new long[(threads + 1) * 16];
            running = true;
            clock.Reset();
            clock.Start();
            workers = new List<Thread>();
            for (int i = 0; i < threads; i++)
            {
                int idx = i * 16;
                Thread t = new Thread(() => Work(idx));
                t.IsBackground = true;
                t.Priority = ThreadPriority.BelowNormal;
                workers.Add(t);
                t.Start();
            }
            sampler = new Thread(Sample);
            sampler.IsBackground = true;
            sampler.Start();
        }

        public static void RequestStop() { running = false; }

        public static void Stop()
        {
            running = false;
            foreach (Thread t in workers) t.Join(1000);
            if (sampler != null) sampler.Join(3000);
            workers = new List<Thread>();
            sampler = null;
            clock.Stop();
        }

        static void Work(int idx)
        {
            double a = 1.0, b = 0.0, c = 0.5, d = 0.25;
            long[] cnt = counters;
            try
            {
                while (running)
                {
                    for (int k = 1; k < 100000; k++)
                    {
                        a = Math.Sqrt(a + k) * 0.999;
                        b += a * 1.0000001;
                        c = c * 0.9999999 + a * 1e-7;
                        d = Math.Sin(d + c);
                    }
                    if (b > 1e200) b = 0;
                    Interlocked.Increment(ref cnt[idx]);
                }
            }
            catch { }
            Sink = a + b + c + d;
        }

        static long Total()
        {
            long s = 0;
            long[] c = counters;
            for (int i = 0; i < c.Length; i += 16) s += Interlocked.Read(ref c[i]);
            return s;
        }

        static void Sample()
        {
            long last = 0;
            double lastT = 0;
            bool perfOk = true, tempOk = true, batOk = true;
            ManagementScope wmi = null;
            try { wmi = new ManagementScope("root\\wmi"); wmi.Connect(); }
            catch { tempOk = false; batOk = false; }
            while (running)
            {
                Thread.Sleep(2000);
                try
                {
                    double t = clock.Elapsed.TotalSeconds;
                    long total = Total();
                    StressSample s = new StressSample();
                    s.T = Math.Round(t, 1);
                    s.Ops = (total - last) / Math.Max(0.001, t - lastT);
                    last = total;
                    lastT = t;
                    s.TempC = -1; s.FreqMHz = -1; s.UtilPct = -1; s.BatteryPct = -1; s.DischargeW = -1;
                    if (perfOk)
                    {
                        try
                        {
                            using (ManagementObjectSearcher q = new ManagementObjectSearcher("SELECT PercentProcessorPerformance, ProcessorFrequency, PercentProcessorUtility FROM Win32_PerfFormattedData_Counters_ProcessorInformation WHERE Name='_Total'"))
                            {
                                foreach (ManagementBaseObject o in q.Get())
                                {
                                    double perf = Convert.ToDouble(o["PercentProcessorPerformance"]);
                                    double freq = Convert.ToDouble(o["ProcessorFrequency"]);
                                    if (perf > 0 && freq > 0) s.FreqMHz = Math.Round(perf * freq / 100.0);
                                    s.UtilPct = Convert.ToDouble(o["PercentProcessorUtility"]);
                                }
                            }
                        }
                        catch { perfOk = false; }
                    }
                    if (tempOk)
                    {
                        try
                        {
                            double max = -1;
                            using (ManagementObjectSearcher q = new ManagementObjectSearcher(wmi, new ObjectQuery("SELECT CurrentTemperature FROM MSAcpi_ThermalZoneTemperature")))
                            {
                                foreach (ManagementBaseObject o in q.Get())
                                {
                                    double c = Convert.ToDouble(o["CurrentTemperature"]) / 10.0 - 273.15;
                                    if (c > 0 && c < 150 && c > max) max = c;
                                }
                            }
                            if (max < 0) tempOk = false; else s.TempC = Math.Round(max, 1);
                        }
                        catch { tempOk = false; }
                    }
                    if (batOk)
                    {
                        try
                        {
                            double dis = 0; int n = 0;
                            using (ManagementObjectSearcher q = new ManagementObjectSearcher(wmi, new ObjectQuery("SELECT DischargeRate FROM BatteryStatus")))
                            {
                                foreach (ManagementBaseObject o in q.Get()) { dis += Convert.ToDouble(o["DischargeRate"]); n++; }
                            }
                            if (n == 0) batOk = false; else s.DischargeW = Math.Round(dis / 1000.0, 1);
                        }
                        catch { batOk = false; }
                    }
                    PowerStatus ps = SystemInformation.PowerStatus;
                    s.OnAC = ps.PowerLineStatus != PowerLineStatus.Offline;
                    if (ps.BatteryLifePercent <= 1.0f) s.BatteryPct = Math.Round(ps.BatteryLifePercent * 100.0);
                    lock (sync) { samples.Add(s); }
                    if (t >= duration) running = false;
                }
                catch { }
            }
        }

        public static StressSample[] GetSamples() { lock (sync) { return samples.ToArray(); } }

        public static StressSample Last()
        {
            lock (sync) { return samples.Count > 0 ? samples[samples.Count - 1] : null; }
        }
    }

    // ------------------------------------------------------------------
    // Kısa RAM testi: boş belleğin bir kısmına desen yazıp doğrular
    // ------------------------------------------------------------------
    public static class MemTest
    {
        public static volatile int Progress;
        public static volatile bool Done = true;
        public static long TestedMB;
        public static long Errors;
        public static string Error;

        public static void Start(int targetMB)
        {
            Progress = 0; Done = false; TestedMB = 0; Errors = 0; Error = null;
            Thread t = new Thread(() => Run(targetMB));
            t.IsBackground = true;
            t.Start();
        }

        static ulong Seed(int p, int c)
        {
            return unchecked(((ulong)(c + 1) * 0x9E3779B97F4A7C15UL) ^ ((ulong)(p + 1) * 0xC2B2AE3D27D4EB4FUL)) | 1UL;
        }

        static void Run(int targetMB)
        {
            List<long[]> chunks = new List<long[]>();
            try
            {
                try { for (int mb = 32; mb <= targetMB; mb += 32) chunks.Add(new long[4 * 1024 * 1024]); }
                catch (OutOfMemoryException) { }
                TestedMB = chunks.Count * 32L;
                const int Passes = 3;
                long total = (long)Passes * chunks.Count * 2, step = 0, errors = 0;
                for (int p = 0; p < Passes; p++)
                {
                    for (int c = 0; c < chunks.Count; c++) { Fill(chunks[c], p, c); step++; Progress = (int)(step * 100 / Math.Max(1L, total)); }
                    for (int c = 0; c < chunks.Count; c++) { errors += Check(chunks[c], p, c); step++; Progress = (int)(step * 100 / Math.Max(1L, total)); }
                }
                Errors = errors;
            }
            catch (Exception ex) { Error = ex.Message; }
            finally { chunks.Clear(); GC.Collect(); Progress = 100; Done = true; }
        }

        static void Fill(long[] a, int p, int c)
        {
            if (p == 0) { for (int i = 0; i < a.Length; i++) a[i] = 0x5555555555555555L; }
            else if (p == 1) { long v = unchecked((long)0xAAAAAAAAAAAAAAAAUL); for (int i = 0; i < a.Length; i++) a[i] = v; }
            else
            {
                ulong x = Seed(p, c);
                for (int i = 0; i < a.Length; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; a[i] = unchecked((long)x); }
            }
        }

        static long Check(long[] a, int p, int c)
        {
            long bad = 0;
            if (p == 0) { for (int i = 0; i < a.Length; i++) if (a[i] != 0x5555555555555555L) bad++; }
            else if (p == 1) { long v = unchecked((long)0xAAAAAAAAAAAAAAAAUL); for (int i = 0; i < a.Length; i++) if (a[i] != v) bad++; }
            else
            {
                ulong x = Seed(p, c);
                for (int i = 0; i < a.Length; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; if (a[i] != unchecked((long)x)) bad++; }
            }
            return bad;
        }
    }

    // ------------------------------------------------------------------
    // Ses: test tonu üretme, mikrofon kaydı (MCI), seviye ölçümü
    // ------------------------------------------------------------------
    public static class Audio
    {
        [DllImport("winmm.dll", CharSet = CharSet.Unicode, EntryPoint = "mciSendStringW")]
        static extern int mciSendString(string command, StringBuilder ret, int retLen, IntPtr callback);
        [DllImport("winmm.dll")] public static extern int waveInGetNumDevs();
        [DllImport("winmm.dll")] public static extern int waveOutGetNumDevs();

        static SoundPlayer player;

        public static int Mci(string cmd)
        {
            StringBuilder sb = new StringBuilder(256);
            return mciSendString(cmd, sb, sb.Capacity, IntPtr.Zero);
        }

        public static bool StartRecord()
        {
            Mci("close tprec");
            if (Mci("open new type waveaudio alias tprec") != 0) return false;
            if (Mci("set tprec bitspersample 16 channels 1 samplespersec 44100 bytespersec 88200 alignment 2") != 0)
                Mci("set tprec bitspersample 16");
            return Mci("record tprec") == 0;
        }

        public static bool StopRecord(string path)
        {
            Mci("stop tprec");
            int r = Mci("save tprec \"" + path + "\"");
            Mci("close tprec");
            return r == 0 && File.Exists(path);
        }

        // Dönüş: { tepe, ortalama(RMS) } 0..1 aralığında; okunamazsa null
        public static double[] Analyze(string path)
        {
            byte[] d = File.ReadAllBytes(path);
            if (d.Length < 44 || Encoding.ASCII.GetString(d, 0, 4) != "RIFF") return null;
            int pos = 12, bits = 16, rate = 44100, align = 2, dataPos = -1, dataLen = 0;
            while (pos + 8 <= d.Length)
            {
                string id = Encoding.ASCII.GetString(d, pos, 4);
                int len = BitConverter.ToInt32(d, pos + 4);
                if (len < 0) break;
                if (id == "fmt " && pos + 24 <= d.Length)
                {
                    rate = BitConverter.ToInt32(d, pos + 12);
                    align = Math.Max(1, (int)BitConverter.ToInt16(d, pos + 20));
                    bits = BitConverter.ToInt16(d, pos + 22);
                }
                else if (id == "data") { dataPos = pos + 8; dataLen = Math.Min(len, d.Length - dataPos); break; }
                pos += 8 + len + (len & 1);
            }
            if (dataPos < 0) return null;
            int skip = (int)(rate * 0.2) * align;   // ilk 0,2 sn'deki tıkırtıyı atla
            int start = dataPos + Math.Min(skip, dataLen), end = dataPos + dataLen;
            double peak = 0, sum = 0; long n = 0;
            if (bits == 16)
            {
                for (int i = start; i + 1 < end; i += 2)
                {
                    double v = Math.Abs(BitConverter.ToInt16(d, i) / 32768.0);
                    if (v > peak) peak = v; sum += v * v; n++;
                }
            }
            else if (bits == 8)
            {
                for (int i = start; i < end; i++)
                {
                    double v = Math.Abs((d[i] - 128) / 128.0);
                    if (v > peak) peak = v; sum += v * v; n++;
                }
            }
            return new double[] { peak, Math.Sqrt(sum / Math.Max(1, n)) };
        }

        // mode 0: sol, 1: sağ, 2: iki kanal frekans taraması (100 Hz → 8 kHz)
        public static byte[] MakeWav(int mode)
        {
            const int rate = 44100;
            double secs = mode == 2 ? 5.0 : 1.5;
            int n = (int)(rate * secs);
            MemoryStream ms = new MemoryStream();
            BinaryWriter w = new BinaryWriter(ms);
            int dataLen = n * 4;
            w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write(36 + dataLen); w.Write(Encoding.ASCII.GetBytes("WAVE"));
            w.Write(Encoding.ASCII.GetBytes("fmt ")); w.Write(16); w.Write((short)1); w.Write((short)2);
            w.Write(rate); w.Write(rate * 4); w.Write((short)4); w.Write((short)16);
            w.Write(Encoding.ASCII.GetBytes("data")); w.Write(dataLen);
            double phase = 0;
            for (int i = 0; i < n; i++)
            {
                double t = (double)i / rate;
                double f = mode == 2 ? 100.0 * Math.Pow(80.0, t / secs) : (mode == 0 ? 440.0 : 660.0);
                phase += 2 * Math.PI * f / rate;
                double env = Math.Min(1.0, Math.Min(t, secs - t) / 0.05);
                short s = (short)(Math.Sin(phase) * 0.5 * env * 32767);
                w.Write(mode == 1 ? (short)0 : s);
                w.Write(mode == 0 ? (short)0 : s);
            }
            w.Flush();
            return ms.ToArray();
        }

        public static void Play(byte[] wav) { StopPlay(); player = new SoundPlayer(new MemoryStream(wav)); player.Play(); }
        public static void PlayFile(string path) { StopPlay(); player = new SoundPlayer(path); player.Play(); }
        public static void StopPlay()
        {
            if (player == null) return;
            try { player.Stop(); } catch { }
            player.Dispose();
            player = null;
        }
    }

    // ------------------------------------------------------------------
    // Ortak test penceresi: altta not kutusu + Çalışıyor / Sorunlu / Atla
    // ------------------------------------------------------------------
    public class TestForm : Form
    {
        public string Result = "SKIP";
        public string Note = "";
        protected TextBox NoteBox;
        protected Panel BottomBar;

        public static readonly Color Green = Color.FromArgb(22, 140, 70);
        public static readonly Color Red = Color.FromArgb(200, 40, 40);

        public TestForm(string title, int w, int h, bool simple)
        {
            Text = title;
            Font = new Font("Segoe UI", 10f);
            StartPosition = FormStartPosition.CenterScreen;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            ClientSize = new Size(w, h + 92);

            BottomBar = new Panel();
            BottomBar.SetBounds(0, h, w, 92);
            BottomBar.BackColor = Color.FromArgb(240, 242, 245);
            Controls.Add(BottomBar);

            Label nl = new Label();
            nl.Text = "Not:";
            nl.AutoSize = true;
            nl.Location = new Point(12, 13);
            BottomBar.Controls.Add(nl);
            NoteBox = new TextBox();
            NoteBox.SetBounds(60, 10, w - 75, 26);
            BottomBar.Controls.Add(NoteBox);

            if (simple) AddButton("Tamam", "OK", Color.FromArgb(37, 99, 235), w - 142);
            else
            {
                AddButton("Atla", "SKIP", Color.FromArgb(120, 120, 120), w - 142 - 280);
                AddButton("Sorunlu", "FAIL", Red, w - 142 - 140);
                AddButton("Çalışıyor", "OK", Green, w - 142);
            }
            FormClosing += delegate(object o, FormClosingEventArgs ev)
            {
                string auto = "";
                try { if (Result != "SKIP") auto = AutoNote(); } catch { }
                Note = Combine(NoteBox.Text, auto);
            };
            Shown += delegate(object o, EventArgs ev) { TopMost = true; Activate(); TopMost = false; };
        }

        void AddButton(string text, string code, Color color, int x)
        {
            Button b = new Button();
            b.Text = text;
            b.SetBounds(x, 46, 130, 36);
            b.FlatStyle = FlatStyle.Flat;
            b.FlatAppearance.BorderSize = 0;
            b.BackColor = color;
            b.ForeColor = Color.White;
            b.Click += delegate(object o, EventArgs ev) { Result = code; Close(); };
            BottomBar.Controls.Add(b);
        }

        protected virtual string AutoNote() { return ""; }

        static string Combine(string a, string b)
        {
            a = (a ?? "").Trim();
            b = (b ?? "").Trim();
            if (a.Length == 0) return b;
            if (b.Length == 0) return a;
            return a + " | " + b;
        }

        protected Label AddText(string text, int x, int y, int w, int h)
        {
            Label l = new Label();
            l.Text = text;
            l.SetBounds(x, y, w, h);
            Controls.Add(l);
            return l;
        }

        protected Button AddBtn(string text, int x, int y, int w, EventHandler click)
        {
            Button b = new Button();
            b.Text = text;
            b.SetBounds(x, y, w, 36);
            b.Click += click;
            Controls.Add(b);
            return b;
        }
    }

    // Açıklama + isteğe bağlı eylem düğmesi + işaretlenebilir sorun listesi (ekran, kamera)
    public class CheckForm : TestForm
    {
        readonly List<CheckBox> boxes = new List<CheckBox>();
        readonly string kind;

        static int CalcHeight(string[] issues, string actionText)
        {
            return 104 + (string.IsNullOrEmpty(actionText) ? 0 : 48) + issues.Length * 30;
        }

        public CheckForm(string title, string text, string[] issues, string actionText, string actionKind)
            : base(title, 640, CalcHeight(issues, actionText), false)
        {
            kind = actionKind;
            AddText(text, 16, 12, 608, 88);
            int y = 104;
            if (!string.IsNullOrEmpty(actionText))
            {
                Button a = AddBtn(actionText, 16, y, 300, delegate(object o, EventArgs ev) { RunAction(); });
                a.Height = 38;
                y += 48;
            }
            foreach (string it in issues)
            {
                CheckBox c = new CheckBox();
                c.Text = it;
                c.SetBounds(20, y, 600, 26);
                Controls.Add(c);
                boxes.Add(c);
                y += 30;
            }
        }

        void RunAction()
        {
            try
            {
                if (kind == "display") { using (DisplayForm d = new DisplayForm()) { d.ShowDialog(this); } }
                else if (kind == "camera") { Process.Start("microsoft.windows.camera:"); }
            }
            catch (Exception ex) { MessageBox.Show(this, "Açılamadı: " + ex.Message, Text); }
        }

        protected override string AutoNote()
        {
            List<string> list = new List<string>();
            foreach (CheckBox c in boxes) if (c.Checked) list.Add(c.Text);
            return list.Count > 0 ? "İşaretlenen sorunlar: " + string.Join(", ", list.ToArray()) : "";
        }
    }

    // Tam ekran renk/geçiş ekranları
    public class DisplayForm : Form
    {
        int step;
        const int Steps = 10;

        public DisplayForm()
        {
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            Bounds = Screen.PrimaryScreen.Bounds;
            TopMost = true;
            DoubleBuffered = true;
            BackColor = Color.Black;
            KeyPreview = true;
            ShowInTaskbar = false;
            KeyDown += delegate(object o, KeyEventArgs ev)
            {
                if (ev.KeyCode == Keys.Escape) Close();
                else if (ev.KeyCode == Keys.Left || ev.KeyCode == Keys.Back) Go(-1);
                else Go(1);
            };
            MouseUp += delegate(object o, MouseEventArgs ev) { Go(ev.Button == MouseButtons.Right ? -1 : 1); };
            Shown += delegate(object o, EventArgs ev) { Activate(); Cursor.Hide(); };
            FormClosed += delegate(object o, FormClosedEventArgs ev) { Cursor.Show(); };
        }

        void Go(int d)
        {
            step += d;
            if (step < 0) step = 0;
            if (step >= Steps) { Close(); return; }
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            Rectangle r = ClientRectangle;
            switch (step)
            {
                case 0:
                    g.Clear(Color.FromArgb(32, 32, 32));
                    using (Font f = new Font("Segoe UI", 18f))
                    using (StringFormat sf = new StringFormat())
                    {
                        sf.Alignment = StringAlignment.Center;
                        sf.LineAlignment = StringAlignment.Center;
                        g.DrawString("EKRAN TESTİ\n\nSırayla siyah, beyaz, kırmızı, yeşil, mavi, gri ve geçiş ekranları gelecek.\n" +
                            "Siyah ekranda: kenarlardan ışık sızması ve parlak (takılı) pikseller.\n" +
                            "Beyaz ve renkli ekranlarda: ölü (siyah) pikseller, lekeler, sarı/pembe bölgeler.\n" +
                            "Geçişlerde: bantlanma ve renk kayması.\n\n" +
                            "İleri: tıklama veya herhangi bir tuş     Geri: sağ tık / ←     Çık: Esc\n\n" +
                            "Parlaklığı en yükseğe alın, ışık sızması için ortamı karartın.", f, Brushes.White, r, sf);
                    }
                    break;
                case 1: g.Clear(Color.Black); break;
                case 2: g.Clear(Color.White); break;
                case 3: g.Clear(Color.FromArgb(255, 0, 0)); break;
                case 4: g.Clear(Color.FromArgb(0, 255, 0)); break;
                case 5: g.Clear(Color.FromArgb(0, 0, 255)); break;
                case 6: g.Clear(Color.FromArgb(128, 128, 128)); break;
                case 7:
                    using (LinearGradientBrush b = new LinearGradientBrush(r, Color.Black, Color.White, LinearGradientMode.Horizontal))
                        g.FillRectangle(b, r);
                    break;
                case 8:
                    for (int i = 0; i < 16; i++)
                    {
                        int v = i * 17;
                        using (SolidBrush b = new SolidBrush(Color.FromArgb(v, v, v)))
                            g.FillRectangle(b, r.Width * i / 16, 0, r.Width / 16 + 1, r.Height);
                    }
                    break;
                default:
                    Color[] cols = { Color.Red, Color.Lime, Color.Blue, Color.White };
                    int bh = r.Height / 4;
                    for (int i = 0; i < 4; i++)
                    {
                        Rectangle band = new Rectangle(0, i * bh, r.Width, bh + 1);
                        using (LinearGradientBrush b = new LinearGradientBrush(band, Color.Black, cols[i], LinearGradientMode.Horizontal))
                            g.FillRectangle(b, band);
                    }
                    break;
            }
        }
    }

    // Klavye: düşük seviye kanca ile her tuşu tarama koduyla yakalar
    public class KeyboardForm : TestForm
    {
        delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll", SetLastError = true)] static extern IntPtr SetWindowsHookEx(int idHook, HookProc fn, IntPtr hMod, uint threadId);
        [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr hook);
        [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);

        [StructLayout(LayoutKind.Sequential)]
        struct KbdHook { public uint Vk; public uint Scan; public uint Flags; public uint Time; public IntPtr Extra; }

        class Key { public int Code; public string Text; public RectangleF Box; public bool Down; public bool Seen; }

        // kod:etiket[:genişlik]   "_:genişlik" boşluk, "-:etiket" Windows'a görünmeyen tuş
        static readonly string[] Layout = {
            "01:Esc _:0.25 3B:F1:0.9 3C:F2:0.9 3D:F3:0.9 3E:F4:0.9 _:0.25 3F:F5:0.9 40:F6:0.9 41:F7:0.9 42:F8:0.9 _:0.25 43:F9:0.9 44:F10:0.9 57:F11:0.9 58:F12:0.9 _:0.25 E047:Home:0.9 E04F:End:0.9 E052:Ins:0.9 E053:Del:0.9",
            "29:\" 02:1 03:2 04:3 05:4 06:5 07:6 08:7 09:8 0A:9 0B:0 0C:* 0D:- 0E:Geri:2",
            "0F:Tab:1.5 10:Q 11:W 12:E 13:R 14:T 15:Y 16:U 17:I 18:O 19:P 1A:Ğ 1B:Ü 1C:Enter:1.5",
            "3A:Caps:1.75 1E:A 1F:S 20:D 21:F 22:G 23:H 24:J 25:K 26:L 27:Ş 28:İ 2B:,",
            "2A:Shift:1.25 56:< 2C:Z 2D:X 2E:C 2F:V 30:B 31:N 32:M 33:Ö 34:Ç 35:. 36:Shift:1.45 E049:PgUp:0.9 E048:↑:0.9 E051:PgDn:0.9",
            "-:Fn 1D:Ctrl E05B:Win 38:Alt 39:Boşluk:5.5 E038:AltGr E037:PrtSc E01D:Ctrl _:1.2 E04B:←:0.9 E050:↓:0.9 E04D:→:0.9"
        };

        readonly List<Key> keys = new List<Key>();
        readonly Dictionary<int, Key> map = new Dictionary<int, Key>();
        readonly List<string> extras = new List<string>();
        HookProc proc;
        IntPtr hook = IntPtr.Zero;
        readonly Label info;

        public KeyboardForm() : base("Klavye testi", 940, 470, false)
        {
            DoubleBuffered = true;
            AddText("Tüm tuşlara sırayla basın; basılan tuş yeşile döner. Bu pencere açıkken tuşlar Windows'a gitmez (yazmak için Not kutusuna tıklayın). " +
                    "Fn tuşu Windows'a görünmez. F tuşları ses/parlaklık gibi çalışıyorsa aşağıda 'Diğer tuşlar'da görünür (Fn+Esc FnLock'u değiştirir). Klavye ışığı: Fn+Boşluk.",
                    16, 8, 908, 58);
            info = AddText("", 16, 408, 908, 58);
            BuildLayout();
            UpdateInfo();
        }

        void BuildLayout()
        {
            const float u = 55f, gap = 4f;
            float y = 70f;
            System.Globalization.CultureInfo inv = System.Globalization.CultureInfo.InvariantCulture;
            foreach (string row in Layout)
            {
                float x = 16f;
                foreach (string tok in row.Split(' '))
                {
                    if (tok.Length == 0) continue;
                    string[] p = tok.Split(':');
                    if (p[0] == "_") { x += float.Parse(p[1], inv) * u; continue; }
                    float wu = p.Length > 2 ? float.Parse(p[2], inv) : 1f;
                    Key k = new Key();
                    k.Code = p[0] == "-" ? -1 : Convert.ToInt32(p[0], 16);
                    k.Text = p[1];
                    k.Box = new RectangleF(x, y, wu * u - gap, u - gap);
                    keys.Add(k);
                    if (k.Code > 0) map[k.Code] = k;
                    x += wu * u;
                }
                y += u;
            }
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            proc = OnHook;
            hook = SetWindowsHookEx(13, proc, GetModuleHandle(null), 0);
            if (hook == IntPtr.Zero) info.Text = "Klavye kancası kurulamadı; tuşlar algılanamıyor.";
        }

        protected override void OnFormClosed(FormClosedEventArgs e)
        {
            if (hook != IntPtr.Zero) UnhookWindowsHookEx(hook);
            hook = IntPtr.Zero;
            base.OnFormClosed(e);
        }

        IntPtr OnHook(int code, IntPtr wParam, IntPtr lParam)
        {
            try
            {
                if (code >= 0)
                {
                    KbdHook k = (KbdHook)Marshal.PtrToStructure(lParam, typeof(KbdHook));
                    int msg = wParam.ToInt32();
                    bool down = msg == 0x100 || msg == 0x104;
                    bool injected = (k.Flags & 0x10) != 0;
                    int id = (int)k.Scan | ((k.Flags & 1) != 0 ? 0xE000 : 0);
                    if (k.Vk == 0x2C) id = 0xE037;
                    if (k.Vk == 0x5B) id = 0xE05B;
                    if (k.Vk == 0xA1) id = 0x36;
                    if (!injected && id != 0xE02A && id != 0xE036 && k.Vk != 0xFF)
                    {
                        Key key;
                        if (map.TryGetValue(id, out key)) { key.Down = down; if (down) key.Seen = true; }
                        else if (down)
                        {
                            string n = ((Keys)(int)k.Vk).ToString();
                            if (!extras.Contains(n)) extras.Add(n);
                        }
                        Invalidate();
                        UpdateInfo();
                    }
                    if (!NoteBox.Focused && GetForegroundWindow() == Handle) return (IntPtr)1;
                }
            }
            catch { }
            return CallNextHookEx(hook, code, wParam, lParam);
        }

        List<string> Missing()
        {
            List<string> left = new List<string>();
            foreach (Key k in keys) if (k.Code > 0 && !k.Seen) left.Add(k.Text);
            return left;
        }

        void UpdateInfo()
        {
            int total = 0;
            foreach (Key k in keys) if (k.Code > 0) total++;
            List<string> left = Missing();
            string s = "Basılan: " + (total - left.Count) + " / " + total;
            if (left.Count > 0 && left.Count <= 30) s += "     Kalan: " + string.Join(" ", left.ToArray());
            if (extras.Count > 0) s += "\nDiğer tuşlar: " + string.Join(", ", extras.ToArray());
            info.Text = s;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);
            Graphics g = e.Graphics;
            using (StringFormat sf = new StringFormat())
            using (Font f = new Font("Segoe UI", 9.5f))
            {
                sf.Alignment = StringAlignment.Center;
                sf.LineAlignment = StringAlignment.Center;
                foreach (Key k in keys)
                {
                    Color fill = k.Code < 0 ? Color.FromArgb(225, 225, 225) : k.Down ? Green : k.Seen ? Color.FromArgb(170, 225, 185) : Color.White;
                    using (SolidBrush b = new SolidBrush(fill)) g.FillRectangle(b, k.Box);
                    g.DrawRectangle(Pens.Gray, k.Box.X, k.Box.Y, k.Box.Width, k.Box.Height);
                    g.DrawString(k.Text, f, k.Down ? Brushes.White : (k.Code < 0 ? Brushes.Gray : Brushes.Black), k.Box, sf);
                }
            }
        }

        protected override string AutoNote()
        {
            List<string> left = Missing();
            string s = left.Count == 0 ? "Tüm tuşlar algılandı" : "Basılmayan tuşlar: " + string.Join(" ", left.ToArray());
            if (extras.Count > 0) s += "; diğer: " + string.Join(", ", extras.ToArray());
            return s;
        }
    }

    // Touchpad / TrackPoint / tıklama / kaydırma
    public class PointerForm : TestForm
    {
        class Pad : Panel
        {
            public PointerForm Host;
            public Pad()
            {
                DoubleBuffered = true;
                SetStyle(ControlStyles.Selectable, true);
                TabStop = true;
                BackColor = Color.White;
                BorderStyle = BorderStyle.FixedSingle;
            }
            protected override void WndProc(ref Message m)
            {
                if ((m.Msg == 0x020A || m.Msg == 0x020E) && Host != null)
                    Host.OnWheel(m.Msg == 0x020E);
                base.WndProc(ref m);
            }
        }

        static readonly string[] Names = { "Sol tık", "Sağ tık", "Orta tuş", "Dikey kaydırma", "Yatay kaydırma", "Çift tık" };
        readonly int[] counts = new int[6];
        readonly Label[] labels = new Label[7];
        readonly List<Point> trail = new List<Point>();
        readonly List<KeyValuePair<Point, Color>> dots = new List<KeyValuePair<Point, Color>>();
        double moved;
        readonly Pad pad;

        public PointerForm() : base("Touchpad ve TrackPoint testi", 900, 420, false)
        {
            AddText("İmleci bu alanda gezdirin. Touchpad ve TrackPoint ile ayrı ayrı: sol tık, sağ tık, orta tuş, iki parmakla kaydırma, " +
                    "TrackPoint + orta tuşla kaydırma ve dokunarak tıklamayı deneyin. İmleç kendiliğinden kayıyorsa Sorunlu seçin.", 16, 8, 868, 56);
            pad = new Pad();
            pad.Host = this;
            pad.SetBounds(16, 70, 560, 340);
            pad.MouseEnter += delegate(object o, EventArgs ev) { pad.Focus(); };
            pad.MouseDown += delegate(object o, MouseEventArgs ev)
            {
                pad.Focus();
                Color c = Color.Blue;
                if (ev.Button == MouseButtons.Left) counts[0]++;
                else if (ev.Button == MouseButtons.Right) { counts[1]++; c = Color.Red; }
                else if (ev.Button == MouseButtons.Middle) { counts[2]++; c = Color.Green; }
                dots.Add(new KeyValuePair<Point, Color>(ev.Location, c));
                if (dots.Count > 100) dots.RemoveAt(0);
                Refresh2();
            };
            pad.MouseDoubleClick += delegate(object o, MouseEventArgs ev) { counts[5]++; Refresh2(); };
            pad.MouseMove += delegate(object o, MouseEventArgs ev)
            {
                if (trail.Count > 0)
                {
                    Point p = trail[trail.Count - 1];
                    moved += Math.Sqrt((double)(ev.X - p.X) * (ev.X - p.X) + (double)(ev.Y - p.Y) * (ev.Y - p.Y));
                }
                trail.Add(ev.Location);
                if (trail.Count > 600) trail.RemoveAt(0);
                Refresh2();
            };
            pad.Paint += delegate(object o, PaintEventArgs ev)
            {
                Graphics g = ev.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                if (trail.Count > 1) g.DrawLines(Pens.Silver, trail.ToArray());
                foreach (KeyValuePair<Point, Color> d in dots)
                    using (SolidBrush b = new SolidBrush(d.Value)) g.FillEllipse(b, d.Key.X - 5, d.Key.Y - 5, 10, 10);
            };
            Controls.Add(pad);
            for (int i = 0; i < 7; i++)
            {
                labels[i] = AddText("", 596, 74 + i * 44, 288, 36);
                labels[i].TextAlign = ContentAlignment.MiddleLeft;
                labels[i].Padding = new Padding(8, 0, 0, 0);
            }
            Refresh2();
        }

        public void OnWheel(bool horizontal)
        {
            counts[horizontal ? 4 : 3]++;
            Refresh2();
        }

        void Refresh2()
        {
            for (int i = 0; i < 6; i++)
            {
                labels[i].Text = Names[i] + ": " + counts[i];
                labels[i].BackColor = counts[i] > 0 ? Color.FromArgb(200, 235, 210) : Color.FromArgb(245, 245, 245);
            }
            labels[6].Text = "Hareket: " + (int)moved + " px";
            labels[6].BackColor = moved > 500 ? Color.FromArgb(200, 235, 210) : Color.FromArgb(245, 245, 245);
            pad.Invalidate();
        }

        protected override string AutoNote()
        {
            List<string> p = new List<string>();
            for (int i = 0; i < 6; i++) p.Add(Names[i].ToLower() + " " + counts[i]);
            return string.Join(", ", p.ToArray()) + ", hareket " + (int)moved + " px";
        }
    }

    // Hoparlörler
    public class SpeakerForm : TestForm
    {
        readonly CheckBox left, right, noise;

        public SpeakerForm() : base("Hoparlör testi", 560, 240, false)
        {
            string txt = "Sesi %50 veya üstüne açın. Sol ve sağ hoparlörü ayrı ayrı dinleyin. Frekans taraması pesten tize çıkar; cızırtı veya titreşime dikkat edin. Kulaklık girişini de deneyebilirsiniz.";
            if (Audio.waveOutGetNumDevs() == 0) txt = "UYARI: Ses çıkış aygıtı bulunamadı (sürücü eksik olabilir).\n" + txt;
            AddText(txt, 16, 10, 528, 80);
            AddBtn("▶ Sol hoparlör", 16, 94, 170, delegate(object o, EventArgs ev) { Audio.Play(Audio.MakeWav(0)); });
            AddBtn("▶ Sağ hoparlör", 195, 94, 170, delegate(object o, EventArgs ev) { Audio.Play(Audio.MakeWav(1)); });
            AddBtn("▶ Frekans taraması", 374, 94, 170, delegate(object o, EventArgs ev) { Audio.Play(Audio.MakeWav(2)); });
            left = AddCheck("Sol hoparlör duyuldu", 142);
            right = AddCheck("Sağ hoparlör duyuldu", 172);
            noise = AddCheck("Cızırtı, titreşim veya bozulma var", 202);
            FormClosed += delegate(object o, FormClosedEventArgs ev) { Audio.StopPlay(); };
        }

        CheckBox AddCheck(string t, int y)
        {
            CheckBox c = new CheckBox();
            c.Text = t;
            c.SetBounds(20, y, 500, 26);
            Controls.Add(c);
            return c;
        }

        protected override string AutoNote()
        {
            return "Sol: " + (left.Checked ? "duyuldu" : "duyulmadı") + ", sağ: " + (right.Checked ? "duyuldu" : "duyulmadı") + (noise.Checked ? ", cızırtı var" : "");
        }
    }

    // Mikrofon: 5 sn kayıt, seviye ölçümü, geri çalma
    public class MicForm : TestForm
    {
        readonly Button rec, replay;
        readonly ProgressBar bar;
        readonly Label res;
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
        readonly Stopwatch sw = new Stopwatch();
        // Tahmin edilemeyen ad: önceden yerleştirilmiş bağlantı/dosya üzerine yazılamasın; pencere kapanınca silinir
        readonly string path = Path.Combine(Path.GetTempPath(), "tptest_mic_" + Guid.NewGuid().ToString("N") + ".wav");
        double peak = -1, rms = -1;

        public MicForm() : base("Mikrofon testi", 560, 250, false)
        {
            AddText("'Kaydet'e basın ve 5 saniye normal sesle konuşun. Kayıt bitince kendiliğinden çalınır; sesinizi net duyuyorsanız mikrofon çalışıyor demektir.", 16, 10, 528, 60);
            rec = AddBtn("● Kaydet (5 sn)", 16, 74, 170, delegate(object o, EventArgs ev) { StartRec(); });
            replay = AddBtn("▶ Tekrar dinle", 196, 74, 170, delegate(object o, EventArgs ev) { if (File.Exists(path)) Audio.PlayFile(path); });
            replay.Enabled = false;
            bar = new ProgressBar();
            bar.SetBounds(16, 120, 528, 18);
            Controls.Add(bar);
            res = AddText("", 16, 146, 528, 96);
            if (Audio.waveInGetNumDevs() == 0)
            {
                res.Text = "Kayıt aygıtı (mikrofon) bulunamadı. Sürücü eksik ya da mikrofon BIOS'ta kapalı olabilir.";
                res.ForeColor = Red;
                rec.Enabled = false;
            }
            timer.Interval = 100;
            timer.Tick += delegate(object o, EventArgs ev) { OnTick(); };
            FormClosed += delegate(object o, FormClosedEventArgs ev) { timer.Stop(); Audio.Mci("close tprec"); Audio.StopPlay(); try { File.Delete(path); } catch { } };
        }

        void StartRec()
        {
            Audio.StopPlay();
            try { if (File.Exists(path)) File.Delete(path); }
            catch { res.Text = "Eski kayıt silinemedi, kayıt başlatılmadı."; res.ForeColor = Red; return; }
            if (!Audio.StartRecord()) { res.Text = "Kayıt başlatılamadı (mikrofon kullanılamıyor)."; res.ForeColor = Red; return; }
            rec.Enabled = false;
            replay.Enabled = false;
            res.Text = "Kayıt yapılıyor... konuşun";
            res.ForeColor = Color.Black;
            sw.Reset();
            sw.Start();
            timer.Start();
        }

        void OnTick()
        {
            long ms = sw.ElapsedMilliseconds;
            bar.Value = (int)Math.Min(100L, ms / 50);
            if (ms < 5000) return;
            timer.Stop();
            rec.Enabled = true;
            if (!Audio.StopRecord(path)) { res.Text = "Kayıt kaydedilemedi."; res.ForeColor = Red; return; }
            double[] a = null;
            try { a = Audio.Analyze(path); } catch { }
            if (a == null) { res.Text = "Kayıt çözümlenemedi."; res.ForeColor = Red; return; }
            peak = a[0];
            rms = a[1];
            string lvl = "Tepe seviye: %" + Math.Round(peak * 100) + "    Ortalama: %" + Math.Round(rms * 100, 1);
            if (peak < 0.02)
            {
                res.Text = lvl + "\nSes algılanmadı. Mikrofon kapalı olabilir (F4 mikrofon tuşunun ışığına bakın), arızalı olabilir " +
                           "ya da Ayarlar > Gizlilik > Mikrofon'da masaüstü uygulamalarına izin verilmemiştir.";
                res.ForeColor = Red;
            }
            else if (peak < 0.1) { res.Text = lvl + "\nSes çok zayıf. Daha yakından konuşup tekrar deneyin."; res.ForeColor = Color.DarkOrange; }
            else { res.Text = lvl + "\nSes alındı. Kaydı dinleyip netliğini kontrol edin."; res.ForeColor = Green; }
            replay.Enabled = true;
            Audio.PlayFile(path);
        }

        public double Peak { get { return peak; } }

        protected override string AutoNote()
        {
            return peak < 0 ? "kayıt yapılmadı" : "tepe seviye %" + Math.Round(peak * 100) + ", ortalama %" + Math.Round(rms * 100, 1);
        }
    }

    // USB portları: takılan/çıkarılan aygıtları kaydeder
    public class UsbForm : TestForm
    {
        Dictionary<string, string> known;
        readonly ListBox log = new ListBox();
        readonly Label count;
        readonly List<string> names = new List<string>();
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
        int events;

        public UsbForm() : base("USB port testi", 620, 340, false)
        {
            AddText("Her USB portuna (USB-A ve USB-C) sırayla bir USB bellek, fare veya telefon takın, birkaç saniye bekleyip çıkarın. " +
                    "Her takışta aşağıya bir satır eklenir. Satır eklenmeyen port sorunludur.", 16, 10, 588, 66);
            log.SetBounds(16, 80, 588, 210);
            Controls.Add(log);
            count = AddText("Takma olayı: 0", 16, 298, 588, 26);
            known = Snapshot() ?? new Dictionary<string, string>();
            timer.Interval = 1500;
            timer.Tick += delegate(object o, EventArgs ev) { Poll(); };
            timer.Start();
            FormClosed += delegate(object o, FormClosedEventArgs ev) { timer.Stop(); };
        }

        static Dictionary<string, string> Snapshot()
        {
            try
            {
                Dictionary<string, string> d = new Dictionary<string, string>();
                using (ManagementObjectSearcher q = new ManagementObjectSearcher("SELECT DeviceID, Name FROM Win32_PnPEntity WHERE DeviceID LIKE 'USB%'"))
                {
                    foreach (ManagementBaseObject o in q.Get())
                    {
                        string id = Convert.ToString(o["DeviceID"]);
                        if (!d.ContainsKey(id)) d[id] = Convert.ToString(o["Name"]);
                    }
                }
                return d;
            }
            catch { return null; }
        }

        static string Join(List<string> l)
        {
            List<string> u = new List<string>();
            foreach (string s in l) if (!string.IsNullOrEmpty(s) && !u.Contains(s)) u.Add(s);
            return string.Join(", ", u.ToArray());
        }

        void Poll()
        {
            Dictionary<string, string> now = Snapshot();
            if (now == null) return;
            List<string> added = new List<string>(), removed = new List<string>();
            foreach (KeyValuePair<string, string> kv in now) if (!known.ContainsKey(kv.Key)) added.Add(kv.Value);
            foreach (KeyValuePair<string, string> kv in known) if (!now.ContainsKey(kv.Key)) removed.Add(kv.Value);
            string t = DateTime.Now.ToString("HH:mm:ss");
            if (added.Count > 0)
            {
                events++;
                log.Items.Insert(0, t + "   + Takıldı: " + Join(added));
                foreach (string n in added) if (!string.IsNullOrEmpty(n) && !names.Contains(n)) names.Add(n);
            }
            if (removed.Count > 0) log.Items.Insert(0, t + "   - Çıkarıldı: " + Join(removed));
            known = now;
            count.Text = "Takma olayı: " + events;
            if (events > 0) count.ForeColor = Green;
        }

        protected override string AutoNote()
        {
            return events + " takma olayı" + (names.Count > 0 ? " (" + string.Join(", ", names.GetRange(0, Math.Min(6, names.Count)).ToArray()) + ")" : "");
        }
    }

    // Şarj adaptörü ve şarj portu
    public class ChargerForm : TestForm
    {
        readonly Label status, summary;
        readonly ListBox log = new ListBox();
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
        ManagementScope wmi;
        int lastOnline = -1, changes;
        bool sawOff, sawOn, wmiOk = true;
        double maxCharge;

        public ChargerForm() : base("Şarj adaptörü ve şarj portu testi", 620, 360, false)
        {
            AddText("1) Şarj adaptörünü çıkarın.  2) Tekrar takın.  3) Takılıyken fişi ve kabloyu hafifçe oynatın: bağlantı gidip geliyorsa port veya kablo sorunludur. " +
                    "USB-C şarjlı modellerde diğer USB-C portunu da deneyin. Pil %100 doluysa şarj gücü 0 görünebilir.", 16, 10, 588, 84);
            status = AddText("", 16, 98, 588, 52);
            status.Font = new Font("Segoe UI", 12f, FontStyle.Bold);
            log.SetBounds(16, 154, 588, 150);
            Controls.Add(log);
            summary = AddText("", 16, 310, 588, 46);
            try { wmi = new ManagementScope("root\\wmi"); wmi.Connect(); } catch { wmiOk = false; }
            Poll();
            timer.Interval = 1000;
            timer.Tick += delegate(object o, EventArgs ev) { Poll(); };
            timer.Start();
            FormClosed += delegate(object o, FormClosedEventArgs ev) { timer.Stop(); };
        }

        void Rates(out double charge, out double dis)
        {
            charge = 0; dis = 0;
            if (!wmiOk) return;
            try
            {
                using (ManagementObjectSearcher q = new ManagementObjectSearcher(wmi, new ObjectQuery("SELECT ChargeRate, DischargeRate FROM BatteryStatus")))
                {
                    foreach (ManagementBaseObject o in q.Get())
                    {
                        charge += Convert.ToDouble(o["ChargeRate"]) / 1000.0;
                        dis += Convert.ToDouble(o["DischargeRate"]) / 1000.0;
                    }
                }
            }
            catch { wmiOk = false; }
        }

        void Poll()
        {
            PowerStatus ps = SystemInformation.PowerStatus;
            int online = ps.PowerLineStatus == PowerLineStatus.Online ? 1 : ps.PowerLineStatus == PowerLineStatus.Offline ? 0 : -1;
            double charge, dis;
            Rates(out charge, out dis);
            if (online >= 0 && lastOnline >= 0 && online != lastOnline)
            {
                changes++;
                log.Items.Insert(0, DateTime.Now.ToString("HH:mm:ss") + (online == 1 ? "   Adaptör takıldı" : "   Adaptör çıkarıldı"));
                if (online == 0) sawOff = true; else sawOn = true;
            }
            if (online >= 0) lastOnline = online;
            if (charge > maxCharge) maxCharge = charge;
            string pct = ps.BatteryLifePercent <= 1f ? "%" + Math.Round(ps.BatteryLifePercent * 100) : "?";
            status.Text = "Adaptör: " + (online == 1 ? "TAKILI" : online == 0 ? "ÇIKARILDI" : "bilinmiyor") + "     Pil: " + pct + "\n" +
                          (charge > 0 ? "Şarj gücü: " + charge.ToString("N1") + " W" : dis > 0 ? "Tüketim: " + dis.ToString("N1") + " W" : "Şarj / deşarj yok");
            status.ForeColor = online == 1 ? Green : Color.DarkOrange;
            summary.Text = "Çıkarma algılandı: " + (sawOff ? "evet" : "hayır") + "     Takma algılandı: " + (sawOn ? "evet" : "hayır") +
                           "\nBağlantı değişimi: " + changes + "     En yüksek şarj gücü: " + maxCharge.ToString("N1") + " W";
        }

        protected override string AutoNote()
        {
            return "çıkarma " + (sawOff ? "algılandı" : "algılanmadı") + ", takma " + (sawOn ? "algılandı" : "algılanmadı") +
                   ", " + changes + " bağlantı değişimi, en yüksek şarj " + maxCharge.ToString("N1") + " W";
        }
    }

    // Fiziksel kontrol listesi
    public class ChecklistForm : TestForm
    {
        readonly List<RadioButton[]> rows = new List<RadioButton[]>();

        public ChecklistForm(string[] items) : base("Fiziksel kontrol listesi", 780, 470, true)
        {
            AddText("Cihazı inceleyip her madde için seçim yapın. Yük testi arka planda sürüyorsa fan sesini de dinleyin.", 16, 10, 750, 40);
            Panel p = new Panel();
            p.SetBounds(0, 52, 780, 418);
            p.AutoScroll = true;
            Controls.Add(p);
            int y = 4;
            for (int i = 0; i < items.Length; i++)
            {
                Panel r = new Panel();
                r.SetBounds(8, y, 740, 44);
                if (i % 2 == 0) r.BackColor = Color.FromArgb(246, 247, 249);
                Label l = new Label();
                l.Text = items[i];
                l.SetBounds(6, 3, 430, 38);
                l.TextAlign = ContentAlignment.MiddleLeft;
                r.Controls.Add(l);
                RadioButton a = Radio("Sorun yok", 444), b = Radio("Sorun var", 554), c = Radio("Bakılmadı", 664);
                c.Checked = true;
                r.Controls.Add(a);
                r.Controls.Add(b);
                r.Controls.Add(c);
                rows.Add(new RadioButton[] { a, b, c });
                p.Controls.Add(r);
                y += 46;
            }
        }

        static RadioButton Radio(string t, int x)
        {
            RadioButton rb = new RadioButton();
            rb.Text = t;
            rb.SetBounds(x, 10, 105, 24);
            return rb;
        }

        public string[] GetAnswers()
        {
            string[] a = new string[rows.Count];
            for (int i = 0; i < rows.Count; i++) a[i] = rows[i][0].Checked ? "OK" : rows[i][1].Checked ? "FAIL" : "SKIP";
            return a;
        }
    }

    // Başlangıç penceresi: test seçimi
    public class LauncherForm : Form
    {
        public bool Started;
        public string DeviceLabel = "";
        public int StressMinutes = 5;
        public string[] Selected = new string[0];

        static readonly string[] Codes = { "display", "keyboard", "pointer", "speaker", "mic", "camera", "usb", "charger", "checklist", "disk", "ram", "stress" };
        static readonly string[] Names = {
            "Ekran (ölü piksel, ışık sızması)", "Klavye", "Touchpad / TrackPoint", "Hoparlörler", "Mikrofon", "Kamera",
            "USB portları", "Şarj adaptörü ve şarj portu", "Fiziksel kontrol listesi (kasa, menteşe, pil şişmesi...)",
            "Disk hız testi (~1 dk)", "RAM testi (~1 dk)", "İşlemci yük testi" };
        const int InteractiveCount = 9;
        static readonly int[] Minutes = { 2, 3, 5, 10, 15, 30 };

        readonly CheckedListBox list = new CheckedListBox();
        readonly ComboBox dur = new ComboBox();
        readonly TextBox label = new TextBox();

        public LauncherForm(string model, string serial, bool admin)
        {
            Text = "ThinkPad Test Aracı";
            Font = new Font("Segoe UI", 10f);
            StartPosition = FormStartPosition.CenterScreen;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            ClientSize = new Size(600, 610);

            Label t = Lbl(model, 16, 10, 568, 34);
            t.Font = new Font("Segoe UI", 15f, FontStyle.Bold);
            Label s = Lbl("Seri no: " + serial + (admin ? "" : "\nYönetici olarak çalışmıyor: SSD, sıcaklık ve güvenlik bilgileri eksik kalabilir."), 16, 46, 568, 42);
            s.ForeColor = admin ? Color.DimGray : Color.Firebrick;
            Lbl("Etiket / not (isteğe bağlı; ör. stok no, satıcı, fiyat):", 16, 92, 568, 22);
            label.SetBounds(16, 116, 568, 26);
            Controls.Add(label);
            Lbl("Yapılacak testler:", 16, 152, 568, 22);
            list.CheckOnClick = true;
            list.SetBounds(16, 176, 568, 270);
            for (int i = 0; i < Names.Length; i++) list.Items.Add(Names[i], true);
            Controls.Add(list);
            Lbl("Yük testi süresi:", 16, 458, 130, 24);
            dur.DropDownStyle = ComboBoxStyle.DropDownList;
            dur.SetBounds(150, 455, 120, 26);
            foreach (int m in Minutes) dur.Items.Add(m + " dakika");
            dur.SelectedIndex = 2;
            Controls.Add(dur);
            Lbl("Sistem, SSD ömrü, pil geçmişi, güvenlik/sahiplik, ağ, aygıt ve olay günlüğü kontrolleri her zaman yapılır. Şarj adaptörünü takılı tutun.", 16, 490, 568, 44)
                .ForeColor = Color.DimGray;

            Btn("Yalnız otomatik", 16, 160, delegate(object o, EventArgs ev) { for (int i = 0; i < InteractiveCount; i++) list.SetItemChecked(i, false); });
            Btn("Hepsi", 184, 90, delegate(object o, EventArgs ev) { for (int i = 0; i < list.Items.Count; i++) list.SetItemChecked(i, true); });
            Btn("İptal", 376, 96, delegate(object o, EventArgs ev) { Close(); });
            Button go = Btn("Başlat", 480, 104, delegate(object o, EventArgs ev) { Go(); });
            go.BackColor = Color.FromArgb(37, 99, 235);
            go.ForeColor = Color.White;
            go.FlatStyle = FlatStyle.Flat;
            AcceptButton = go;
            Shown += delegate(object o, EventArgs ev) { TopMost = true; Activate(); TopMost = false; };
        }

        Label Lbl(string text, int x, int y, int w, int h)
        {
            Label l = new Label();
            l.Text = text;
            l.SetBounds(x, y, w, h);
            Controls.Add(l);
            return l;
        }

        Button Btn(string text, int x, int w, EventHandler click)
        {
            Button b = new Button();
            b.Text = text;
            b.SetBounds(x, 552, w, 40);
            b.Click += click;
            Controls.Add(b);
            return b;
        }

        void Go()
        {
            List<string> sel = new List<string>();
            for (int i = 0; i < Codes.Length; i++) if (list.GetItemChecked(i)) sel.Add(Codes[i]);
            Selected = sel.ToArray();
            StressMinutes = Minutes[Math.Max(0, dur.SelectedIndex)];
            DeviceLabel = label.Text.Trim();
            Started = true;
            Close();
        }
    }
}
