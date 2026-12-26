# ThinkPad Test Aracı

İkinci el alınan ThinkPad'leri (ve istediğiniz zaman kendi bilgisayarlarınızı) kapsamlı test eder, sonucu rapor ve envanter tablosu olarak kaydeder. Lenovo dışı Windows dizüstülerde de çalışır; Lenovo'ya özel kontroller atlanır.

## Kullanım

1. `test-araci` klasörünü bir USB belleğe kopyalayın.
2. Test edilecek bilgisayarda **TEST.bat**'a çift tıklayın, yönetici iznini onaylayın.
3. Açılan pencerede testleri seçin (varsayılan: hepsi), isterseniz etiket/not yazın (stok no, satıcı, fiyat), **Başlat**.
4. Bitince rapor tarayıcıda açılır. Raporlar USB'deki `Raporlar\` klasöründe birikir; `Raporlar\envanter.csv` her makine için bir satır tutar (Excel'de açılır).

Şarj adaptörünü takılı tutun (disk hız testi ve doğru yük testi için).

## Ne test edilir

| Otomatik | Etkileşimli (sizin onayınızla) |
|---|---|
| Model, seri, işlemci, RAM, Windows | Ekran: ölü piksel, leke, ışık sızması (tam ekran renkler) |
| BIOS şifresi, Computrace, Autopilot/şirket kaydı, TPM, BitLocker, lisans | Klavye: tüm tuşlar tek tek |
| SSD ömrü, yazılan veri, çalışma saati, hatalar (NVMe ve SATA) | Touchpad / TrackPoint / tuşlar / kaydırma |
| Pil sağlığı, döngü sayısı, kapasite geçmişi (+ Windows pil raporu) | Hoparlörler (sol/sağ, cızırtı taraması) |
| Wi-Fi, Ethernet, Bluetooth, internet | Mikrofon (kayıt, seviye ölçümü, geri dinleme) |
| Sürücüsü olmayan/hatalı aygıtlar, kamera ve mikrofon varlığı | Kamera |
| Son 30 gün: mavi ekran, donanım hatası, beklenmeyen kapanma, disk hatası | USB portları (takma/çıkarma kaydı) |
| Disk hız testi, kısa RAM testi | Şarj adaptörü ve portu (gevşeklik) |
| İşlemci yük testi: puan, sıcaklık, ısıl kısma (throttling) | Fiziksel kontrol listesi (yük testi sırasında doldurulur) |

**Sonuç:** TEMİZ / DİKKAT / SORUNLU. "Sorun" çıkan maddeler raporun başında listelenir.

İşlemci puanını aynı modeldeki diğer makinelerle karşılaştırın: belirgin düşük puan fan/termal macun sorununa işaret eder.

## Soru sormadan çalıştırma (kendi bilgisayarlarınız)

```
powershell -ExecutionPolicy Bypass -File thinkpad-test.ps1 -Otomatik -YukSuresi 2
```

Yalnız otomatik testleri yapar (`-YukSuresi 0` yük testini kapatır). Yönetici olarak çalıştırın.

## Notlar

- Kısa RAM testi kesin değildir; şüphede Windows Bellek Tanılama veya MemTest86 kullanın.
- Autopilot kaydı yalnızca Windows kurulumunda internete bağlanıldıysa görülür; "bulunamadı" kesin temiz demek değildir.
- `TPTest.cs` ilk açılışta derlenir (birkaç saniye). Derlenemezse araç otomatik testlerle devam eder.
