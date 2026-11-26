# Saxlama və imzalama planı: 1 NVMe + 500 GB S3

Tarix: 2026-11-17. Status: layihə, sahibin düzəlişini gözləyir.
Bütün rəqəmlər 2026-11-17 günü prod serverdə (169.58.29.19) ölçülüb.

## 1. Məqsəd

Sistem yalnız bir NVMe (145 GB) və bir 500 GB S3 bucket ilə işləməlidir. Köhnə hesabdakı bucket istifadə olunmur.

Üç nəticə tələb olunur:

1. NVMe bir daha dolmur və biznes dayanmır, kataloq və müştəri sayı artdıqca da.
2. Hər müştəri delta build alır və «4 mərhələli hazırlıq»ı gözləmir: basanda build artıq hazırdır.
3. Keçid canlı sistemdə, fasiləsiz aparılır. Hər addım geri qaytarıla bilir.

Məqsəd olmayanlar:

- Yeni server, ikinci disk və ya ikinci bucket almaq.
- Contabo-dan kənar ikinci nüsxə. Sahib bu riski qəbul edib (bax §9).

Uğursuzluq sayılan hallar, plan texniki işləsə belə:

- Müştəri əvvəlkindən çox gözləyir.
- Bir orijinal IPA heç bir yerdə qalmır.
- Disk yenə əl ilə təmizlənir.

## 2. Hazırkı vəziyyət

### 2.1 NVMe: 130 / 145 GB dolu (90%), 15 GB boş

| Qovluq | Həcm | Nədir |
|---|---|---|
| `artifacts/originals` | 83 GB | Kataloq orijinalları; delta quraşdırma bunları lokal fayl kimi oxuyur |
| `private/delta-cores` | 13 GB | Core-ların lokal nüsxəsi (217 fayl) |
| Docker volume-ları | 9.6 GB | İki runner-in mənbə keşi, ayrı-ayrı |
| MySQL | ~7 GB | `signing_profiles` 47 692 sətir, 2.2 GB |
| `private/artifact-cache` | 3.4 GB | Pack və full build keşi (limit 15 GiB) |
| `artifacts/artifacts` | 2.2 GB | Köhnə yolla saxlanan bir neçə IPA |
| Qalan (sistem, log, image, backup) | ~10 GB | |

### 2.2 500 GB S3 (`SIGNED_S3_*`): ~124 GB dolu

| Prefiks | Həcm | Nədir |
|---|---|---|
| `originals/` | 89 GB, 459 fayl | 31 oktyabra qədərki kopya. İçində artıq silinmiş köhnə versiyalar da var. Heç bir kod bunu oxumur və təmizləmir |
| `signed/` | 16.3 GB | Hazır build-lər (janitor idarə edir) |
| `cores/` | 15.1 GB | Delta core-lar (250 core) |
| `device-test/` | 3.5 GB | 8 noyabr testindən qalan 2 fayl |

### 2.3 Köhnə bucket-dən asılılıq (hələ kəsilməyib)

`.env`-dəki `AWS_*` açarları köhnə hesaba baxır və üç şey onlardan istifadə edir:

| Nə | Harada | Köhnə bucket itsə nə olar |
|---|---|---|
| Soyuq saxlama (`artifacts_cold` diski) | `config/filesystems.php` | NVMe-də olmayan 45 orijinal (12.9 GB) geri gətirilə bilməz, həmin app-lar quraşdırılmaz |
| Gecəlik orijinal backup-ı | `/root/backup-originals.sh`, 03:30 | Backup dayanar |
| DB dump-ı | `/root/db-backup.sh`, 02:20 | Dump yalnız serverin öz diskində qalar |

Bu gün görülən iş: yalnız köhnə bucket-də olan 45 orijinal 500 GB S3-ə eyni açarlarla kopyalandı. `rclone check`: 45 fayl uyğun, 0 fərq. Skript: `/root/rescue-cold-to-500.sh`. Heç nə silinməyib.

### 2.4 Yük və artım

| Göstərici | Dəyər |
|---|---|
| Dərc olunmuş app | 450 (orijinallar cəmi 111.5 GB) |
| Yeni orijinal, son 3 tam həftə | 25, 40, 32 GB (134, 91, 118 fayl) |
| Quraşdırma | gündə 530–1 040, 140–220 cihaz |
| Yeni cihaz | həftədə 190–340 |
| Komandalar | 18 aktiv, 30 xarici (ani sertifikat) |

Son N gündə quraşdırılan orijinalların həcmi:

| Müddət | Fayl | Həcm |
|---|---|---|
| 1 gün | 114 | 27 GB |
| 3 gün | 216 | 54 GB |
| 7 gün | 291 | 69 GB |
| 14 gün | 389 | 98.5 GB |
| 30 gün | 566 | 137 GB |

Nəticə: kataloq NVMe-yə bütöv sığmır və hər həftə fərq böyüyür. NVMe yalnız isti hissəni saxlaya bilər.

### 2.5 Müştəri nə qədər gözləyir (son 7 gün, 5 050 quraşdırma)

| Gözləmə | Quraşdırma | Pay |
|---|---|---|
| 5 saniyəyə qədər (build hazır idi) | 1 865 | 37% |
| 5–30 saniyə | 1 175 | 23% |
| 30 saniyə – 2 dəqiqə | 1 438 | 28% |
| 2–10 dəqiqə | 508 | 10% |
| 10 dəqiqədən çox | 64 | 1% |

- Delta quraşdırmaların yalnız 45%-i hazır build tapıb.
- Səbəb: `STOREFRONT_SIGNING_WARMUP_ENABLED=false` və `STOREFRONT_SIGNING_DELTA_V2_MIGRATE_PER_RUN=0`. Qabaqcadan imzalama söndürülüb, pack müştəri basanda imzalanır.
- Hazır komanda pack-ləri: 1 180 ədəd, 4.2 GB, orta 3.5 MB.

Build növünə görə quraşdırmalar (7 gün):

| Növ | Say |
|---|---|
| Delta, komanda üzrə | 2 188 |
| Delta, cihaz üzrə (xarici komandalar) | 1 035 |
| Full, cihaz üzrə | 1 947 |
| Full, komanda üzrə | 236 |

Full quraşdırmaların əsas hissəsi üç app-dır: Ru App Store (1 023, 3 MB), MAX (517, 54 MB), VK (349, 246 MB).

### 2.6 Load average araşdırması

Load average gündüz 10–47, gecə 2–6 olur (8 vCPU). Buna baxmayaraq CPU-nun 40–60%-i boşdur. Yük imzalamadan gəlmir. İki səbəb var:

**Səbəb 1: relay-lərin thread sayı.**

| Proses | Thread | CPU |
|---|---|---|
| `mxrelay.py` | ~1 090 | 170–260% |
| `vk_mirror.py` | ~490 | 70–100% |
| `mysqld` | 59 | 35–50% |
| runner (əsas) | 22 | 10–45% |

Hər istifadəçi üçün ayrı thread açılır. Linux load average-ə işləməyə hazır thread-ləri sayır, ona görə rəqəm şişir. Python eyni anda bir thread işlətdiyi üçün thread-lər CPU növbəsində gözləyir: CPU təzyiqi (PSI `some`) 48–54%. Kernel vaxtı da yüksəkdir (13–24%).

**Səbəb 2: diskin fsync gecikməsi.**

- 200 sinxron 4 KB yazı 6.7 saniyə çəkdi: bir fsync təxminən 33 ms. Lokal NVMe üçün bu 1 ms-dən az olmalıdır.
- Disk saniyədə cəmi 170 KB yazarkən 61% məşğul görünür, yazı gözləməsi 40 ms.
- MySQL hər commit-də iki dəfə fsync edir (`innodb_flush_log_at_trx_commit=1`, `sync_binlog=1`). 4.5 milyon commit cəmi 23 988 saniyə çəkib, orta 5.3 ms.
- Queue `database` sürücüsündədir, yəni 8 worker işləri MySQL-dən çəkir. Sətir kilidi gözləmələri: 122 193.
- 15–16 noyabrda disk dolanda MySQL-in «waiting for handler commit»də ilişməsi də bu darboğazdan keçir.

Qeyd: ölçmə vaxtı (12:29–12:30) hər iki relay yenidən başladılmışdı və bir dəqiqədə 485 yenidən qoşulma gedirdi. Amma 11:40-da, relay 10 saat işlədikdən sonra da load 47 idi, yəni vəziyyət daimidir.

Plan üçün nəticə: hamıya qabaqcadan imzalamağa CPU çatır. Məhdudlaşdıran disk yazısı, relay-lərin CPU növbəsi və runner-in hər iş üçün IPA-nı yenidən açmasıdır.

## 3. Baxılan yollar

| | Yol | Qərar |
|---|---|---|
| A | S3 bütün qalıcı baytların əsl nüsxəsidir; NVMe GB büdcəsi ilə məhdud keşdir | Seçildi |
| B | Orijinal lokalda heç saxlanmır, hər delta S3-dən yığılır | Rədd: hər quraşdırma Contabo S3-ün sürətindən asılı olur. Oktyabrda məhz S3-ün boğulması import və imzalama nasazlıqlarına səbəb olmuşdu. Yalnız soyuq app-lar üçün ehtiyat yol kimi istifadə olunur (§6.4) |
| C | Hər şey NVMe-də, daha böyük disk | Rədd: şərtə ziddir, həftədə 25–40 GB artımla yenə dolar |

A yolu mövcud kodun üzərində qurulur: `ColdStorage`, `ArtifactFileCache`, `StorageJanitor`, `StoredDeltaCoreLocator` artıq var. Dəyişən əsasən kimin əsl nüsxə olması və keşlərin necə məhdudlanmasıdır.

## 4. Hədəf quruluş

Qayda: NVMe-də MySQL-dən başqa heç nə yeganə nüsxə deyil. Qalan hər şey S3-dən bərpa oluna bilən keşdir və istənilən vaxt silinə bilər.

```
                    500 GB S3 (əsl nüsxə)
   originals/   cores/   signed/   db/
        ▲          ▲        ▲        ▲
 import │    runner│  runner│  gecə  │
 zamanı │          │        │  dump  │
        ▼          ▼        ▼        │
   ┌─────────────── NVMe (keş) ──────┴──────┐
   │ orijinal keşi   core keşi   pack keşi  │
   │ runner keşi     uploads     MySQL      │
   └────────────────────────────────────────┘
        │ lokal fayl kimi oxunur
        ▼
   ComposedPlan::stream → iPhone
```

### 4.1 NVMe büdcəsi (145 GB)

| Bölmə | Büdcə | İndi | Necə məhdudlanır |
|---|---|---|---|
| Orijinal keşi | 70 GB | 83 GB | Ən az istifadə olunan əvvəl silinir |
| Delta core keşi | 12 GB | 13 GB | Ən az istifadə olunan əvvəl silinir |
| Pack/full keşi | 8 GB | limit 15 GiB | `STOREFRONT_ARTIFACT_CACHE_MAX_BYTES` |
| Runner keşi | 8 GB | 9.6 GB | İki runner bir ortaq volume işlədir |
| MySQL | 10 GB | ~7 GB | `signing_profiles` təmizlənir, binlog 3 gün |
| Import yükləmələri | 8 GB | 0.1–3 GB | Mövcud limit və 24 saatlıq müddət |
| Sistem, log, image, lokal dump | 8 GB | ~10 GB | Log müddətləri |
| Həmişə boş | ən azı 21 GB (14%) | 15 GB | Alert 85%-də |

70 GB son 7 günün isti dəstini (69 GB) tutur. Kataloq böyüdükcə bu büdcə dəyişmir; sadəcə daha çox app soyuq olur və ilk quraşdırmada §6.4-dəki yolla gəlir.

### 4.2 S3 büdcəsi (500 GB)

| Prefiks | Büdcə | İndi |
|---|---|---|
| `originals/` | 250 GB | 89 GB (köhnəlmiş) → təmizləndikdən sonra ~112 GB |
| `signed/` | 100 GB | 16.3 GB |
| `cores/` | 40 GB | 15.1 GB |
| `db/` | 15 GB | 0 (köhnə bucket-də 6.8 GB) |
| Ehtiyat | ~95 GB | |

`STOREFRONT_SIGNED_BUILD_BUDGET_GB` indi 320-dir. 100-ə endirilməlidir, yoxsa orijinallarla birlikdə 500 GB-a sığmır.

## 5. Mərhələ 0: köhnə bucket-dən ayrılmaq

Kod dəyişikliyi tələb etmir. Hər iki bucket-in adı (`ruappstore-artifacts`) və endpoint-i eynidir, fərq yalnız açarlardadır.

| # | Addım | Yoxlama |
|---|---|---|
| 0.1 | Yalnız köhnə bucket-də olan 45 orijinalı 500 GB S3-ə kopyalamaq | Görülüb: 45 uyğun, 0 fərq |
| 0.2 | NVMe-dəki `originals/` və `artifacts/` qovluqlarını 500 GB S3-ə `rclone copy` ilə yükləmək. Gecə, `--transfers 2` ilə, S3-ü boğmamaq üçün | `rclone check --one-way --size-only`: 0 fərq |
| 0.3 | DB-dəki hər silinməmiş `app_artifacts.storage_path` üçün 500 GB S3-də eyni ölçülü obyektin olduğunu yoxlamaq | Əskik siyahısı boş |
| 0.4 | `.env` nüsxəsini götürmək, `AWS_ACCESS_KEY_ID` və `AWS_SECRET_ACCESS_KEY`-i 500 GB hesabınkı ilə əvəz etmək, `config:cache`, `queue:restart`, php-fpm reload | `artifacts:cold --status` xətasız işləyir |
| 0.5 | Bir soyuq orijinalı geri gətirmək: `artifacts:cold --hydrate=<id>` | Logda `artifact.hydrated`, sha256 uyğun |
| 0.6 | `backup-originals.sh` və `db-backup.sh`-ı əl ilə bir dəfə işlətmək (ikisi də `AWS_*` oxuyur, dəyişiklik lazım deyil) | Hər iki logda `OK`, `db/` prefiksi 500 GB S3-də yaranıb |
| 0.7 | `STOREFRONT_SIGNED_BUILD_BUDGET_GB=100`, `config:cache` | `storage:janitor --dry-run` heç nə silmək istəmir (indi 16 GB) |
| 0.8 | 500 GB S3-dən `device-test/` (3.5 GB) silmək | |
| 0.9 | 3 gün müşahidə, sonra köhnə bucket-i və hesabı bağlamaq | Loglarda köhnə açarla sorğu yoxdur |

Addım 0.4-dən əvvəl yoxlanmalı: `AWS_*` açarlarını başqa nə oxuyur (`s3` diski, `/root/*.sh`, bot, relay-lər).

Geri qaytarma: `.env` nüsxəsini bərpa etmək və `config:cache`. Köhnə bucket 0.9-a qədər toxunulmaz qalır.

## 6. Mərhələ 1: NVMe büdcə ilə idarə olunur

### 6.1 Import zamanı S3-ə yazmaq

İndi yeni orijinal S3-ə yalnız gecə 03:30-da düşür. O vaxta qədər NVMe yeganə nüsxədir və fayl soyuğa keçə bilmir.

Dəyişiklik: orijinal yığılıb sha256-sı yoxlanan kimi `files` növbəsində S3-ə yüklənir, ölçüsü yoxlanır. Gecəlik `backup-originals.sh` qalır, amma artıq yalnız nəyinsə əskik qaldığını tutan yoxlama rolundadır.

### 6.2 Orijinal keşini GB büdcəsi ilə məhdudlamaq

İndi `artifacts:cold` gün sayına görə işləyir (14 gün) və yalnız gündə bir dəfə, 05:00-da. Bu, diskin dolmasına görə yox, təqvimə görə qərar verir.

Dəyişiklik:

- Yeni ayar `ARTIFACTS_LOCAL_BUDGET_GB=70`.
- `artifacts:cold` hər 10 dəqiqədə işləyir. Lokal orijinalların cəmi büdcədən çoxdursa, ən çoxdan istifadə olunmayandan başlayaraq büdcənin 90%-inə düşənə qədər silir.
- «Son istifadə» mövcud qaydadır: son quraşdırma, son imzalama, yaradılma tarixi.
- Silinməyənlər dəyişmir: bucket nüsxəsi ölçü ilə təsdiqlənməyib, imzalaması gedir, son 30 dəqiqədə oxunub.

### 6.3 Core keşi və runner keşi

- Core-lar üçün eyni büdcə qaydası: 12 GB, ən az istifadə olunan əvvəl silinir. Əsl nüsxə S3-dəki `cores/`-dur.
- İki runner bir volume-u paylaşır. İndi ikinci runner eyni mənbə IPA-ları ayrıca saxlayır. Paylaşılan keşdə eyni vaxtda yazma üçün kilid lazımdır; bu, runner kodunda yoxlanmalıdır.
- `runner-cache-trim.sh` limiti 8 GB (ortaq volume üçün).

### 6.4 Soyuq app-da gözləməmək

İndi orijinal lokalda yoxdursa, `ColdStorage::ensureLocal` onu bütöv endirir və müştəri bu müddətdə gözləyir.

Dəyişiklik iki hissədir:

1. **Niyyətdən qabaq gətirmə.** `ColdStorage::prefetch` artıq var. App səhifəsi açılanda və ya «Quraşdır» basılanda çağırılır, yəni fayl imzalama və manifest hazırlanarkən paralel enir.
2. **Axın zamanı gətirmə.** Fayl hələ enməyibsə, `ComposedPlan` orijinalın lazım olan hissələrini S3-dən Range sorğusu ilə oxuyub dərhal göndərir, fon işi isə faylı keşə yazır. Növbəti quraşdırma artıq lokaldan gedir.

İkinci hissə `ComposedPlan`-ın lokal fayl əvəzinə Range mənbəyi qəbul etməsini tələb edir. Mümkünlüyü və sürəti kiçik sınaqla yoxlanmalıdır: bir dəfə ölçülmüş S3 endirmə sürəti 3 MB/s idi (13 MB fayl), bu nümunə çox kiçikdir.

### 6.5 S3-dəki orijinalların təmizlənməsi

İndi iki boşluq var:

- `StorageJanitor::purgeSupersededOriginals` yalnız lokal faylı silir, bucket nüsxəsi qalır.
- `sweepObjects` `originals/` prefiksini yalnız lokal diskdə yoxlayır, bucket-də yox.

Nəticədə S3-dəki `originals/` yalnız böyüyür. 459 faylın bir hissəsi artıq silinmiş versiyalardır.

Dəyişiklik: hər iki funksiya `artifacts_cold` diskində də işləyir. Qayda eynidir: silinməmiş `app_artifacts` sətri olmayan və 1 gündən köhnə obyekt silinir. İlk işlətmə `--dry-run` ilə, siyahı gözlə yoxlanır.

Əlavə: yeni versiya dərc olunanda köhnə versiyanın orijinalı 7 gün sonra silinir (`superseded_original_days`). Hazırkı dəyəri yoxlanmalıdır.

### 6.6 Son sığorta

`/root/disk-autoclean.sh` qalır, 95%-də işə düşür. Büdcələr düzgün işləyirsə, heç vaxt işə düşməməlidir. Hər işə düşməsi araşdırılmalı hadisədir, ona görə Telegram-a bir sətir yazmalıdır.

## 7. Mərhələ 2: hamıya delta, gözləməsiz

### 7.1 Hər app × hər komanda üçün hazır pack

- 450 app × 18 komanda = 8 100 pack × 3.5 MB ≈ 28 GB S3. Büdcəyə sığır.
- İndi 1 180-i hazırdır. Qalan ~6 900 pack saatda ~170 sürətlə təxminən 40 saat çəkir; runner boş olanda, aşağı prioritetlə getməlidir.
- Sonra yalnız dəyişiklik imzalanır: yeni app 18 pack, yeni komanda 450 pack.
- Müştərinin öz istəyi həmişə növbənin önünə keçir (`promote()` artıq belə işləyir).

Əvvəl həll edilməli maneələr:

| Maneə | Nə etmək |
|---|---|
| `BuildWarmup::forTeams` full build-i «örtülüb» sayır və delta-ya keçirmir | Yalnız delta pack örtük sayılsın |
| Warmup app səhifəsinə baxışdan da build başladır | Bu tətik söndürülsün, yalnız app × komanda matrisi qalsın |
| `ArtifactFileCache::diskHasRoom` 8% boş yer tələb edir, disk dolu olanda qabaqcadan imzalama səssiz dayanır | §6 büdcələrindən sonra 14% boş qalır; dayanma olsa alert gəlsin |
| Komandaya yeni cihaz qoşulanda profil dəyişir və komandanın pack-ləri həmin cihaz üçün yenidən imzalanmalıdır | Əvvəl ən çox quraşdırılan 50 app, sonra qalanı |

Sonuncu maneə ən bahalısıdır: həftədə 190–340 yeni cihaz var. Bir cihazın qoşulmasının neçə pack-i etibarsız etdiyi kodda yoxlanmalıdır. Əgər bütün komanda pack-ləri etibarsız olursa, həftədə bir neçə min yenidən imzalama deməkdir və §7.3 şərt olur.

### 7.2 Xarici (ani sertifikat) komandalar

30 komanda, hər biri cihaz başına imzalanır; 7 gündə 1 035 quraşdırma. Bunlar üçün bütün kataloqu imzalamaq israfdır.

Qayda: cihaz qoşulan kimi ən çox quraşdırılan 50 app üçün pack hazırlanır. Qalan app-lar istək gələndə imzalanır.

### 7.3 Runner-in sürətləndirilməsi

İndi runner hər iş üçün IPA-nı yenidən açır (unpack). Eyni app-ın 18 komanda üçün pack-i ardıcıl imzalananda bu, eyni işi 18 dəfə təkrarlayır.

Dəyişiklik: runner son istifadə olunan app-ların açılmış ağacını keşdə saxlayır, eyni app-ın növbəti pack-i yalnız imza addımını icra edir. Qabaqcadan imzalama işləri app üzrə qruplaşdırılır ki, keş hər app üçün bir dəfə qızsın.

Gözlənilən qazanc ölçülməyib; əvvəl bir app üçün sınaq edilməlidir.

### 7.4 Full qalan üç app

| App | 7 gündə | Təklif |
|---|---|---|
| Ru App Store | 1 023 | Full qalır: 3 MB-dır, delta qazanc vermir |
| MAX | 517 | Delta-ya keçirmək |
| VK | 349 | Delta-ya keçirmək (246 MB) |

MAX və VK-nın niyə cihaz başına full imzalandığı bu planda yoxlanmayıb. Ehtimal: komanda üzrə push sertifikatı və cihaza xas ayarlar. Əgər cihaza xas hissə kiçikdirsə, o, cihaz pack-inə düşür və core ortaq qalır. Bu, ayrıca araşdırma tələb edir və nəticəsinə görə bu bənd dəyişə bilər.

### 7.5 Ölçü

Hədəf: quraşdırmaların ən azı 90%-i 5 saniyə ərzində hazır build tapır (indi 37%). §2.5-dəki sorğu həftədə bir dəfə işlədilir.

## 8. Mərhələ 3: yük və artım

### 8.1 Disk yazısının yüngülləşdirilməsi

| Dəyişiklik | Təsir | Risk |
|---|---|---|
| Queue-nu `database`-dən Redis-ə keçirmək (Redis artıq prod-dadır) | Worker-lərin MySQL-dəki sorğu və kilid yükü itir | Keçid anında növbədəki işlər boşaldılmalıdır |
| `sync_binlog=100`, `innodb_flush_log_at_trx_commit=2` | fsync sayı kəskin azalır | Server qəfil sönərsə son ~1 saniyənin əməliyyatları itə bilər |
| `signing_profiles`-dan köhnə profilləri silmək | 2.2 GB cədvəl kiçilir, dump sürətlənir | Canlı build-in istinad etdiyi profil silinməməlidir |

İkinci sətir sahibin qərarıdır: ödəniş yazıları da bu bazadadır.

Contabo-ya ayrıca sual verilməlidir: NVMe planında 33 ms fsync normaldırmı. Bu, qonşu yükündən də ola bilər.

### 8.2 Relay-lər

`mxrelay` (~1 090 thread) və `vkrelay` (~490 thread) hər istifadəçiyə bir thread açır. İstifadəçi sayı artdıqca bu xətti böyüyür və CPU növbəsini doldurur.

Təklif: hər ikisini bir neçə thread üzərində asinxron (asyncio) modelə keçirmək. Bu, saxlama planından asılı olmayan ayrı işdir və ayrı planlaşdırılmalıdır. Saxlama planının heç bir mərhələsi bunu gözləmir.

### 8.3 Alertlər

13 noyabrdan söndürülmüş disk alertləri yenidən açılır, amma səs-küysüz:

| Alert | Hədd |
|---|---|
| NVMe | 85% |
| S3 cəmi | 400 GB |
| S3 `originals/` | 220 GB |
| Qabaqcadan imzalama 1 saatdan çox dayanıb | |
| `disk-autoclean.sh` işə düşüb | hər dəfə |
| Gecəlik yoxlamada S3-də əskik orijinal | hər dəfə |

### 8.4 Nə vaxta qədər çatır

- NVMe: büdcələr sabitdir, kataloqun böyüməsi NVMe-ni doldurmur.
- S3: orijinallar ~112 GB-dan başlayır. Həftədə 25–40 GB yeni orijinalın bir hissəsi köhnə versiyanı əvəz edir; xalis artım ölçülməyib. Ən pis halda (heç nə əvəz olunmur) 250 GB büdcə 4–5 həftəyə dolur, ona görə §6.5 şərtdir və xalis artım ilk iki həftədə ölçülməlidir.
- 220 GB alerti gələndə seçim: nadir quraşdırılan app-ları kataloqdan çıxarmaq və ya daha böyük bucket.

## 9. Qəbul edilmiş risk

Bir bucket həm əsl nüsxə, həm backup olur. Contabo hesabında problem olsa, NVMe-də yalnız isti orijinallar (~70 GB) və MySQL qalır; soyuq orijinallar və DB dump-ları itir.

Sahib bu riski 2026-11-17-də qəbul edib. Contabo-dan kənar nüsxə bu plana daxil deyil.

## 10. Sıra və asılılıqlar

| Sıra | İş | Asılıdır | Kod dəyişir |
|---|---|---|---|
| 1 | Mərhələ 0 (§5) | — | Yox |
| 2 | Alertlər (§8.3) | 1 | Yalnız skript |
| 3 | Import zamanı S3-ə yazmaq (§6.1) | 1 | Bəli |
| 4 | Orijinal və core büdcələri (§6.2, §6.3) | 3 | Bəli |
| 5 | S3 təmizliyi (§6.5) | 1 | Bəli |
| 6 | Queue Redis-ə (§8.1) | — | Yalnız ayar |
| 7 | Warmup düzəlişləri və matris (§7.1, §7.2) | 4 | Bəli |
| 8 | Runner ağac keşi (§7.3) | — | Bəli (runner image) |
| 9 | Soyuq app üçün axın (§6.4) | 4 | Bəli |
| 10 | MAX və VK delta (§7.4) | 7 | Araşdırmadan sonra |

1–2 dərhal edilə bilər. 3–5 NVMe problemini bağlayır. 6–8 gözləməni aradan qaldırır.

## 11. Açıq qalan suallar

1. Komandaya yeni cihaz qoşulanda neçə pack etibarsız olur (§7.1)?
2. MAX və VK niyə cihaz başına full imzalanır (§7.4)?
3. `ComposedPlan` S3 Range mənbəyi ilə işləyə bilərmi və sürət kifayətdirmi (§6.4)?
4. İki runner bir keş volume-unu təhlükəsiz paylaşa bilərmi (§6.3)?
5. `AWS_*` açarlarını skriptlərdən başqa nə oxuyur (§5)?
6. Orijinalların xalis həftəlik artımı nə qədərdir (§8.4)?
7. `sync_binlog` və `innodb_flush_log_at_trx_commit` dəyişikliyinə razılıq (§8.1).
8. 33 ms fsync Contabo tərəfində düzələ bilərmi (§8.1)?
9. 12:29–12:30-da relay-ləri kim yenidən başlatdı (§2.6)? Bu sessiya etməyib.
