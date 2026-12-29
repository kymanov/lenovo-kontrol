# Lenovo Kontrol

İşletmedeki Windows bilgisayarları (25 Lenovo PC) tek bir ana bilgisayardan izlemek ve yönetmek için hafif bir sistem.

**Her bilgisayarda (ajan):**
- Bilgisayar açılır açılmaz (oturum açılmadan önce) SYSTEM olarak çalışmaya başlar.
- **TeamViewer** ve **UltraViewer** servislerini otomatik başlatmaya alır ve çalışır tutar. Biri kapanırsa 30 saniye içinde yeniden açar. UltraViewer arayüzünü oturum açılışında başlatır, kapatılırsa yeniden açar.
- TeamViewer ID'sini (ve bulabilirse UltraViewer ID'sini) panele bildirir.
- **Açık programlar:** kullanıcının gördüğü pencereler ve tüm işlemler (CPU, bellek, kullanıcı, başlama zamanı).
- **Batarya:** şarj yüzdesi, prizde/şarjda, kalan süre, güç çekişi, **batarya sağlığı** (tasarım kapasitesine göre %), şarj döngüsü ve 90 günlük şarj geçmişi.
- **Kullanım istatistikleri:** hangi programın ön planda ne kadar kullanıldığı, günlük aktif ve boşta geçen süre, ilk ve son etkinlik saati, bilgisayarın açılış zamanları.

**Ana bilgisayarda (panel):**
- Tüm bilgisayarların tek ekranda durumu: açık/kapalı, kullanıcı, batarya, uzak bağlantı ID'leri (kopyala düğmesiyle), şu an kullanılan program.
- Filtreler: kapalı olanlar, TeamViewer/UltraViewer sorunu olanlar, düşük ya da yıpranmış bataryalar.
- Tek ya da toplu komutlar: mesaj gönder, ekranı kilitle, program çalıştır, işlem kapat, TeamViewer/UltraViewer'ı yeniden başlat, yeniden başlat/kapat (iptal edilebilir), ajanı uzaktan güncelle.
- Tarih aralığına göre kullanım raporu ve CSV dışa aktarma.

```
 Lenovo PC (x25)                                   Ana bilgisayar
 ┌─────────────────────────────┐   her 30 sn      ┌───────────────────────┐
 │ LenovoControl Agent (SYSTEM)│ ── HTTP rapor ─▶ │ server.py  (Python)   │
 │  · sistem/batarya/işlemler  │ ◀─ komutlar ──── │  · SQLite veritabanı  │
 │  · TeamViewer/UltraViewer   │                  │  · web paneli :8765   │
 │ LenovoControl Tracker (kul.)│                  └───────────────────────┘
 │  · ön plandaki program      │                     tarayıcıdan panel
 └─────────────────────────────┘
```

---

## 1. Ana bilgisayara sunucuyu kurma

Gereken tek şey **Python 3.7 veya sonrası** (hangi sürüm olursa olur). Ek paket gerekmez.

### Ana bilgisayar Windows ise (önerilen yol)
1. Python'u ayrıca kurmanız gerekmez. Kurulum betiği `Program Files` altında Python bulamazsa python.org'dan en yeni sürümü indirir, imzasının Python Software Foundation'a ait olduğunu doğrular ve "tüm kullanıcılar için" kurar. Bunun için internet bağlantısı gerekir.

   Betik yalnızca `Program Files` altındaki Python'u kabul eder. Sunucu servis hesabıyla çalıştığı için kullanıcı klasöründeki bir Python, o kullanıcıya yetki yükseltme yolu açardı. Windows 11'deki `python` kısayolu (Microsoft Store'a yönlendiren sahte `python.exe`) Python sayılmaz.
2. Projeyi GitHub'dan indirip (*Code → Download ZIP*) herhangi bir klasöre açın.
3. Klasördeki **`KURULUM.bat`** dosyasına çift tıklayın, yönetici iznini onaylayın ve *Ana bilgisayar* sekmesinde **Sunucuyu kur / güncelle** düğmesine basın. (Penceresiz kurulum için: `server\KUR-SUNUCU.bat` → sağ tık → **Yönetici olarak çalıştır**.) Kurulum şunları yapar:
   - dosyaları `C:\Program Files\LenovoKontrol` klasörüne kopyalar; bu klasörü normal kullanıcılar değiştiremez,
   - şifreyi, ajan anahtarını ve veritabanını yalnızca yöneticilerin okuyabildiği `...\LenovoKontrol\data` klasöründe tutar,
   - sunucuyu, bilgisayar açılınca düşük yetkili **LOCAL SERVICE** hesabıyla başlatır,
   - güvenlik duvarında 8765 portunu yalnızca yerel ağa ve *Özel/Etki alanı* ağlarına açar (ağınız "Genel" görünüyorsa uyarır),
   - panel adresini ve şifresini gösterir.
4. Tarayıcıda panel adresini açın.

Aynı pencerenin diğer sekmelerinden bir bilgisayara ajan kurabilir ya da kaldırabilir, ThinkPad donanım testini başlatabilirsiniz.

Güncellemek için yeni sürümü indirip kurulumu yeniden çalıştırın; kurulu sunucunun şifresi ve verileri (`data` klasörü) korunur. `BASLAT.bat` denemesinden kalan şifre ve veriler ise bilerek içeri alınmaz.

Kalıcı kurulum yerine elle denemek isterseniz `server\BASLAT.bat` dosyasına çift tıklayın. Sunucu, pencere açık kaldığı sürece çalışır.
Sunucu günlüğü: `C:\Program Files\LenovoKontrol\data\server.log`

### Ana bilgisayar Linux ise
```bash
cd server
python3 server.py
```

İlk çalıştırmada `server/config.json` oluşturulur ve ekrana panel kullanıcı adı ile şifresi yazılır:

| Alan | Anlamı |
|---|---|
| `admin_user` / `admin_password` | Panel girişi. İstediğiniz gibi değiştirip sunucuyu yeniden başlatın. |
| `agent_token` | Ajanların sunucuya bağlanırken kullandığı gizli anahtar. Değiştirirseniz ajanları yeniden kurmanız gerekir. |
| `public_url` | Boş bırakılabilir. Kurulum paketine yazılacak sunucu adresini sabitlemek için, ör. `http://192.168.1.115:8765` |

Panel: `http://<ana-bilgisayar-ip>:8765/`

**Güvenlik duvarı (Linux):** `sudo ufw allow from 192.168.1.0/24 to any port 8765 proto tcp`

**Sunucuyu kalıcı çalıştırma (Linux, systemd):** `/etc/systemd/system/lenovo-kontrol.service`
```ini
[Unit]
Description=Lenovo Kontrol
After=network-online.target

[Service]
WorkingDirectory=/home/KULLANICI/lenovo_control/server
ExecStart=/usr/bin/python3 server.py
Restart=always
User=KULLANICI

[Install]
WantedBy=multi-user.target
```
`sudo systemctl enable --now lenovo-kontrol`

> Ana bilgisayara sabit bir IP verin (modemden DHCP rezervasyonu yaparak). Ajanlar bu adrese bağlanır.

## 2. Lenovo bilgisayarlara ajanı kurma

1. Bilgisayarda **TeamViewer (tam sürüm)** ve **UltraViewer** kurulu olsun.
2. O bilgisayardan (ya da USB ile) panelde **Kurulum → LenovoKontrol.zip indir**. Paket sunucu adresi ve anahtarla hazır gelir.
   Panel ana bilgisayarda `localhost` ile açıldıysa paketi "Bu adresle indir" kutusuna ağ adresini yazarak indirin.
3. Zip'i açın, **`KUR.bat` → sağ tık → Yönetici olarak çalıştır**.
4. Bilgisayar 1 dakika içinde panelde görünür. Program kullanım ölçümü için **bir kez oturumu kapatıp açın** (ya da yeniden başlatın).

Aynı zip'i 25 bilgisayarda da kullanabilirsiniz. Her bilgisayar `MachineGuid` ile kendini tanıtır; adı değişse de kaydı korunur.

Elle kurulum: `install.ps1 -Server http://192.168.1.115:8765 -Token <agent_token>`

Kaldırma: `KALDIR.bat → Yönetici olarak çalıştır` (TeamViewer ve UltraViewer'a dokunmaz).

### Kurulum ne yapar?
- Dosyaları `C:\ProgramData\LenovoControl` klasörüne kopyalar. Bu klasörü normal kullanıcılar değiştiremez; ajan anahtarını içeren `config.json` dosyasını yalnızca SYSTEM ve yöneticiler okuyabilir.
- İki zamanlanmış görev oluşturur:
  - **LenovoControl Agent:** bilgisayar açılınca SYSTEM olarak çalışır ve raporları gönderir.
  - **LenovoControl Tracker:** her oturum açılışında kullanıcı adına, pencere göstermeden çalışır ve program kullanımını ölçer.
- TeamViewer ve UltraViewer servislerini **Otomatik** başlatmaya alır ve başlatır. UltraViewer'ı oturum açılışında başlayacak şekilde ayarlar.

## 3. Bağlantı isteklerini onaysız kabul etme (her bilgisayarda bir kez)

Ajan iki programı her zaman açık tutar. Ancak bağlantının **ekrandaki kullanıcı onaylamadan** kurulabilmesi, programların kendi ayarlarına bağlıdır. Bu ayarları güvenilir biçimde değiştiren, belgelenmiş bir komut satırı yolu bulamadım. Bu yüzden her bilgisayarda bir kez elle yapılması gerekir:

**TeamViewer** (birini seçin):
- *Ekstralar → Seçenekler → Güvenlik → Kişisel parola* belirleyin. Bu parolayla bağlanınca karşı tarafta onay sorulmaz.
- Ya da cihazı TeamViewer hesabınıza atayın (*Seçenekler → Genel → Hesap ataması*) ve **Kolay erişim**'i açın. Parolasız ve onaysız bağlanırsınız, 25 cihaz için en rahat yol budur.
- Deneysel: `install.ps1 -TeamViewerPassword "parola"` TeamViewer'ın `passwd` komutunu dener. Bu komut her sürümde çalışmayabilir; kurulumdan sonra TeamViewer'dan kontrol edin.

**UltraViewer:**
- *Ayarlar* bölümünden **sabit (kalıcı) parola** belirleyin ve gelen bağlantıların otomatik kabul edilmesi seçeneğini açın.
- UltraViewer ID'si ayar dosyasından otomatik okunamazsa panelde bilgisayarın **Genel** sekmesinden elle girin. Bir kez girmeniz yeter.

## 4. Panel kullanımı

- **Bilgisayarlar:** üstteki sayaçlara tıklayınca liste filtrelenir. Karta tıklayınca ayrıntılar açılır:
  - *Genel:* donanım, seri no, disk, uzak bağlantı durumu, görünen ad ve not
  - *Batarya:* sağlık ve şarj grafiği
  - *Kullanım:* gün gün programlar
  - *Açık programlar:* pencereler ve işlemler; buradan işlem kapatabilirsiniz
  - *Komutlar*, *Olaylar*
- **Toplu komut:** kartlardaki kutucukları işaretleyin; altta komut çubuğu açılır.
- **Kullanım raporu:** tüm ya da tek bir bilgisayar için tarih aralığı seçin, CSV indirin. CSV Excel'de doğrudan açılır.
- Komutlar en geç 30 saniye içinde uygulanır. Kapalı bilgisayara gönderilen komut, bilgisayar açılınca uygulanır.
- **Ajanı güncelle:** `agent/` klasöründeki dosyaları değiştirdikten sonra bu komutla 25 bilgisayarı yerinde güncellersiniz. Yeniden kurulum gerekmez.

## 5. Teknik notlar

- Ölçüm: kullanıcı 2 dakikadan uzun süre klavye/fareye dokunmazsa süre "boşta" sayılır (`config.json` → `idle_limit`).
- Veri saklama: batarya geçmişi 90 gün, olaylar 180 gün, kullanım istatistikleri 400 gün.
- Veritabanı: `lenovo_control.db` (SQLite). Windows kurulumunda `C:\Program Files\LenovoKontrol\data\` klasöründe, elle çalıştırmada `server/` klasöründe durur. Yedeklemek için bu dosyayı kopyalamanız yeterli.
- Ajan günlükleri: `C:\ProgramData\LenovoControl\log-service.txt` ve `...\state\log-tracker-*.txt`.
- Trafik yerel ağda HTTP ile gider. Ağ dışından erişim gerekirse sunucuyu bir VPN (ör. Tailscale/WireGuard) arkasına alın; portu internete açmayın.
- Batarya sağlığı ve döngü sayısı `root\wmi` sınıflarından okunur. Bazı modellerde döngü sayısı 0 ya da boş gelebilir.

## 6. Yasal uyarı (KVKK)

Bu yazılım çalışanların kullandığı programları ve pencere başlıklarını kaydeder. Bunlar kişisel veri sayılabilir. Kullanmadan önce:
- çalışanları yazılı olarak bilgilendirin (aydınlatma metni),
- izlemeyi şirket bilgisayarları ve iş amaçlarıyla sınırlayın,
- verilere yalnızca yetkili kişilerin erişmesini sağlayın.

Gerekirse bir hukuk danışmanından görüş alın.

## ThinkPad test aracı

İkinci el ThinkPad'leri ve kendi bilgisayarlarınızı kapsamlı test etmek için ayrı bir araç: [test-araci/README.md](test-araci/README.md)
