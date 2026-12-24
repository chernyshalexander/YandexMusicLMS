#### Яндекс Музыка для Lyrion Music Server
Плагин для прослушивания Яндекс Музыки на Lyrion Music Server (LMS).

**Для работы плагина необходима действующая подписка Яндекс Плюс.**

##### Возможности
- Доступ к вашей коллекции: треки, альбомы, исполнители и плейлисты.
- Раздел «Для вас»: персональные рекомендации, «Моя волна» и персональные плейлисты.
- Радиостанции по жанрам, настроениям, действиям и эпохам.
- **Build My Vibe** (Создай свою волну) — гибкая настройка радиопотока с фильтрами по настроению/активности, жанру, эпохе и языку.
- **My Vibe by Artist** — персональное радио в стиле выбранного исполнителя.
- **My Vibe Wheel** (Колесо настроения) — Персонализированный подбор радиоволн на основе ИИ Яндекса. Показывает набор волн, подобранных специально под ваш вкус.
- Умные плейлисты и миксы. Поиск по трекам, альбомам, исполнителям, подкастам и аудиокнигам.
- Интеграция с **Don't Stop The Music**: когда очередь воспроизведения заканчивается, музыка продолжается автоматически — «Моей волной» или радиостанцией по мотивам текущего плейлиста.
- Гибкая настройка главного меню (показывать/скрывать по желанию): «Горячие треки», «Новые релизы», «Новые плейлисты», «История прослушивания», кнопка быстрого возобновления аудиокниги «[▶] Продолжить»; отдельно включаются/отключаются аудиокниги в «Моей коллекции» и конструктор волны в разделе «Радиостанции».
- Поддержка высококачественного аудио: **FLAC** (включая FLAC-in-MP4) и **AAC** (включая AAC-MP4 и HE-AAC).
- Поддержка потоков MP3 (до 320 кбит/с).
- Передача обратной связи (feedback) для улучшения персональных рекомендаций.
- Работа с несколькими учётными записями.
- Интеграция онлайн билиотеки Яндекс Музыки с локальной библиотекой.

##### Настройка и получение токена
Требуется OAuth-авторизация. Откройте настройки плагина и используйте один из способов ниже — рекомендуется вход по QR-коду или коду устройства.

**Основные способы:**
1. **По QR-коду:** нажмите «Войти по QR-коду», отсканируйте появившийся динамический QR-код камерой телефона или приложением Яндекса и подтвердите вход. QR-код действует 5 минут.
2. **По коду устройства:** нажмите «Войти по коду устройства», откройте [ya.ru/device](https://ya.ru/device) на компьютере, телефоне или ТВ, авторизуйтесь в Яндексе (при необходимости) и введите показанный код подтверждения.

**Резервные способы** (если основные недоступны — раздел «Альтернативные методы входа» в настройках):
3. **Захват через браузер:** перетащите кнопку "Capture token" на панель закладок браузера, нажмите «Login to yandex», в открывшемся окне авторизуйтесь в Яндексе, затем нажмите "Capture token" на панели закладок.
4. **Drag-and-Drop:** нажмите «Login to yandex», в открывшемся окне авторизуйтесь в Яндексе и перетащите URL с токеном из адресной строки браузера в поле настройки.
5. **Вручную:** используйте [yandex-music-token](https://github.com/MarshalX/yandex-music-token) и вставьте токен в поле настроек.



###### Необязательные компоненты

Дополнительно могут потребоваться **Crypt::Rijndael** и **ffmpeg**.


| Компонент | Для чего нужен | Если не установлен |
|---|---|---|
| **Crypt::Rijndael** | Быстрое AES-расшифрование зашифрованных потоков (encraw) | Плагин продолжает работать на встроенном pure-Perl AES — медленнее, выше нагрузка на CPU (заметно на слабых/ARM-машинах).  |
| **ffmpeg** | Извлечение FLAC/AAC из MP4-контейнера (режим демукса «FFmpeg») | Работает встроенный pure-Perl демуксер; если ffmpeg не найден, настройка демукса принудительно «Internal».  |

<details>
<summary><b>Установка компонентов на разных платформах</b></summary>

**Linux (Debian/Ubuntu)** — команды из таблицы выше:

```bash
sudo apt install libcrypt-rijndael-perl ffmpeg
```

**Windows.** Crypt::Rijndael на 64-битной Windows при стандартной установке Lyrion Music Server появляется в системе автоматически вместе с распакованным Strawberry Perl — отдельно ставить не нужно. ffmpeg проще всего установить через встроенный менеджер пакетов:

```powershell
winget install Gyan.FFmpeg
```

Либо скачать готовый архив (сборки от Gyan или BtbN), распаковать и добавить путь к папке `bin` в системную переменную `PATH`.

**macOS** — удобнее всего через пакетный менеджер Homebrew:

```bash
brew install ffmpeg cpanminus
cpanm Crypt::Rijndael
```

**Raspberry Pi**

- Raspberry Pi OS / DietPi: используются стандартные команды `apt`, как в обычном Debian/Ubuntu (см. Linux выше).
- piCorePlayer (Tiny Core Linux): система работает в оперативной памяти и использует собственный менеджер пакетов `tce-load`.
  1. **ffmpeg**: устанавливается через веб-интерфейс piCorePlayer (вкладка *LMS → Install additional packages* или через *Extensions* → выбрать `ffmpeg.tcz`).
  2. **Crypt::Rijndael**: готового `.tcz`-пакета может не быть в базовом репозитории. Потребуется установить компилятор (`compiletc.tcz` и `perl5.tcz` через `tce-load -wi`), собрать модуль через `cpan Crypt::Rijndael` и сохранить изменения в энергонезависимую память командой `filetool.sh -b`.

</details>

##### Качество звука и бэкенды

В настройках плагина можно выбрать максимальное качество аудио. Категории полностью соответствуют официальным клиентам Yandex Music
Важно понимать, что настройка задаёт именно **максимальное запрошенное** качество. Что будет возвращено фактически — зависит от самого сервиса.

<details>
<summary><b>Дополнительные сведения про кодеки и качество</b></summary>




| Настройка (pref) | `quality=` | `codecs=` (в порядке приоритета) | Типичный результат |
|---|---|---|---|
| Экономичное (efficient) | `lq` | `he-aac-mp4,he-aac,aac,mp3` | HE-AAC / AAC, ≈64 кбит/с |
| Оптимальное (balanced) | `nq` | `aac-mp4,aac,mp3,he-aac,he-aac-mp4` | AAC / MP3, ≈128–256 кбит/с (типично ~192) |
| Высокое (high) | `lossless` | `mp3` | MP3 до 320 кбит/с |
| Превосходное (superb) | `lossless` | `flac-mp4,flac,aac-mp4,aac,he-aac,mp3,he-aac-mp4` | FLAC (FLAC-in-MP4, ≈700–1100 кбит/с); если FLAC недоступен — первый доступный из списка |

Список `codecs` передаётся серверу как приоритетный: возвращается первый доступный кодек, поэтому при «Превосходном» на треках/аккаунтах без FLAC ответ деградирует вниз по списку вплоть до mp3. Битрейт в запросе не участвует — только категория `quality`; фактический битрейт возвращается в ответе.

###### Транспорт потока

- **Незашифрованный (raw) — включён по умолчанию.** Ссылка запрашивается с идентификацией десктоп-клиента, поток идёт с CDN без шифрования. AES-дешифрование не используется вовсе — минимальная нагрузка на CPU. Если Яндекс отклоняет raw (HTTP 401/403), плагин автоматически переключается на encraw на 10 минут.
- **Зашифрованный (encraw).** Ссылка запрашивается как Android-клиент, поток шифрован AES-128-CTR. Включается автоматически при недоступности raw либо вручную (снять галочку raw). Используется выбранный AES-бэкенд.

###### AES-бэкенд (расшифровка encraw)

| Вариант | Описание |
|---|---|
| Crypt::Rijndael | Быстрый, по умолчанию при наличии модуля |
| Internal (pure Perl) | Без внешних модулей; медленнее, возможны задержки на старте трека |

###### Демукс-бэкенд (извлечение FLAC/AAC из MP4)

| Вариант | Описание |
|---|---|
| FFmpeg (external) | Внешний ffmpeg; stream-copy FLAC/AAC из MP4 без перекодирования (FLAC → raw FLAC, AAC → ADTS) |
| Internal (pure Perl) | Встроенный демуксер, ffmpeg не требуется |

###### Как это складывается вместе

- **raw включён (по умолчанию):** AES-бэкенд не участвует вообще — независимо от его настройки. Для FLAC нужен только демукс (FLAC приходит в MP4-контейнере).
- **raw выключен или заблокирован:** поток encraw → расшифровка выбранным AES-бэкендом + демукс.
- **Если трек/аккаунт не даёт FLAC** при «Превосходном» — Яндекс вернёт лучший доступный вариант (AAC/MP3), и в интерфейсе отобразится фактический формат.
- **AAC-треки при FFmpeg-демуксе:** SqueezePlay-плееры (Touch, Radio, SqueezePlay) декодируют AAC нативно — сервер делает только remux в ADTS (stream-copy). Плееры без нативного AAC (Classic, Transporter, Boom) получают перекодирование в FLAC, SB1/SLIMP3, если у кого-то сохранился рабочий экземпляр, — в MP3, как и раньше.

###### Что реально используется — смотреть в `server.log`

- `YANDEX: get-file-info OK … transport=… codec=…` — качество, транспорт и кодек;
- `Matched: yma->aac` / `Matched: yma->flc` — какой путь выбран для AAC-трека (нативный ADTS или перекодирование в FLAC);
- `MP4Demux … enabled` — какой демукс-бэкенд работает;
- `YANDEX: Set content_type=…` — формат, записанный в БД;
- `YANDEX: Streaming decryption … (aes_backend=…)` — AES-бэкенд.

</details>

##### В планах (TODO)
 - Интеграция с протоколом Ynison

##### Благодарности
За идеи и вдохновение: [MarshalX](https://github.com/MarshalX), [philippe44](https://github.com/philippe44), [Michael Herger](https://github.com/michaelherger).

##### Установка
Плагин доступен в стандартном списке плагинов Lyrion Music Server. Перейдите в настройки сервера → **Управление плагинами** (Manage Plugins), найдите **Yandex Music** и установите его. После установки перезапустите Lyrion Music Server.

Чтобы добавить репозиторий вручную:  
В настройках LMS (Plugins → Additional Repositories) добавьте ссылку:  
Стабильная версия: `https://chernyshalexander.github.io/YandexMusicLMS/public.xml`  
Версия в разработке: `https://chernyshalexander.github.io/YandexMusicLMS/dev.xml`

##### Лицензия
Лицензия MIT. Подробности в LICENSE. Яндекс Музыка и логотип являются товарными знаками ООО «Яндекс». Данный плагин не связан с компанией Яндекс.

---


#### Yandex Music for Lyrion Music Server
A plugin to play Yandex Music on Lyrion Music Server (LMS).

**An active Yandex Plus subscription is required for the plugin to work.**

##### Features
- Access to your personal collection: tracks, albums, artists, and playlists.
- "For You" section: personal recommendations, **My Vibe**, and personal playlists.
- Radio stations by genre, mood, activity, and era.
- **Build My Vibe** — fine-grained control over the radio stream with filters for mood/activity, genre, era, and language.
- **My Vibe by Artist** — start a personalized radio station based on any chosen artist’s style.
- **My Vibe Wheel** — A personalized radio picker powered by Yandex AI. Displays a curated set of wave stations tailored to your taste.
- Smart playlists and mixes. Search for tracks, albums, artists, podcasts, and audiobooks.
- **Don't Stop The Music** integration: when the playback queue runs out, music continues automatically — with My Wave or a station based on the current playlist.
- Flexible main menu customization (show/hide toggles): "Hot Tracks", "New Releases", "New Playlists", "Listening History", the quick-resume audiobook item "[▶] Resume"; audiobooks in My Collection and the Build My Vibe wizard in Radio Stations can also be toggled separately.
- High-quality audio support: **FLAC** (including FLAC-in-MP4) and **AAC** (including AAC-MP4 & HE-AAC).
- MP3 streaming up to 320 kbps.
- Interactive feedback to improve personal recommendations.
- Multiple account support.
- Deeper integration with local library.

##### Configuration & Token
OAuth authorization is required. Open the plugin settings and use one of the methods below — QR code or Device Code sign-in is recommended.

**Primary methods:**
1. **QR code:** click "Log in with QR Code", scan the dynamic QR code with your phone camera or the Yandex app and confirm the sign-in. The QR code is valid for 5 minutes.
2. **Device code:** click "Sign in with Device Code", open [ya.ru/device](https://ya.ru/device) on any computer, phone or TV, sign in to your Yandex account (if needed) and enter the shown confirmation code.

**Backup methods** (if the primary ones are unavailable — the "Alternative Login Methods" section in the settings):
3. **Browser capture:** drag the "Capture token" button to your browser's bookmark bar, click "Login to yandex", authenticate in the opened window, then click "Capture token" on the bookmark bar.
4. **Drag-and-drop:** click "Login to yandex", authenticate in the opened window, and drag the URL with the token from the browser's address bar into the settings field.
5. **Manual:** use [yandex-music-token](https://github.com/MarshalX/yandex-music-token) and paste the token manually.



###### Optional Components

Additionally, **Crypt::Rijndael** and **ffmpeg** may be required.

| Component | What it is for | If not installed |
|---|---|---|
| **Crypt::Rijndael** | Fast AES decryption of encrypted (encraw) streams | The plugin keeps working on the built-in pure-Perl AES — slower, higher CPU load (noticeable on weak/ARM machines). Install (Linux): `sudo apt install libcrypt-rijndael-perl` |
| **ffmpeg** | Extracting FLAC/AAC from the MP4 container ("FFmpeg" demux mode) | The built-in pure-Perl demuxer is used; if ffmpeg is not found, the demux setting is forced to "Internal". Install (Linux): `sudo apt install ffmpeg` |

<details>
<summary><b>Installing the components on different platforms</b></summary>

**Linux (Debian/Ubuntu)** — the commands from the table above:

```bash
sudo apt install libcrypt-rijndael-perl ffmpeg
```

**Windows.** On 64-bit Windows with a standard Lyrion Music Server installation, Crypt::Rijndael appears in the system automatically together with the bundled Strawberry Perl — no separate installation needed. ffmpeg is easiest to install via the built-in package manager:

```powershell
winget install Gyan.FFmpeg
```

Alternatively, download a ready-made archive (Gyan or BtbN builds), unpack it and add the `bin` folder path to the system `PATH` variable.

**macOS** — most convenient via the Homebrew package manager:

```bash
brew install ffmpeg cpanminus
cpanm Crypt::Rijndael
```

**Raspberry Pi**

- Raspberry Pi OS / DietPi: the standard `apt` commands are used, as in regular Debian/Ubuntu (see Linux above).
- piCorePlayer (Tiny Core Linux): the system runs in RAM and uses its own package manager, `tce-load`.
  1. **ffmpeg**: installed via the piCorePlayer web interface (*LMS → Install additional packages* tab, or via *Extensions* → select `ffmpeg.tcz`).
  2. **Crypt::Rijndael**: a ready-made `.tcz` package may be missing from the base repository. You will need to install the compiler (`compiletc.tcz` and `perl5.tcz` via `tce-load -wi`), build the module via `cpan Crypt::Rijndael`, and persist the changes to non-volatile storage with `filetool.sh -b`.

</details>

##### Audio Quality and Backends

In the plugin settings you can select the maximum audio quality. The categories exactly match the official Yandex Music clients.
It is important to understand that the setting defines the **maximum requested** quality — what is actually returned depends on the service itself.

<details>
<summary><b>More on codecs and quality</b></summary>

| Setting (pref) | `quality=` | `codecs=` (in priority order) | Typical result |
|---|---|---|---|
| Efficient | `lq` | `he-aac-mp4,he-aac,aac,mp3` | HE-AAC / AAC, ≈64 kbps |
| Balanced | `nq` | `aac-mp4,aac,mp3,he-aac,he-aac-mp4` | AAC / MP3, ≈128–256 kbps (typically ~192) |
| High | `lossless` | `mp3` | MP3 up to 320 kbps |
| Superb | `lossless` | `flac-mp4,flac,aac-mp4,aac,he-aac,mp3,he-aac-mp4` | FLAC (FLAC-in-MP4, ≈700–1100 kbps); if FLAC is unavailable — the first available codec from the list |

The `codecs` list is sent to the server as a priority list: the first available codec is returned, so at "Superb" tracks/accounts without FLAC degrade down the list as far as mp3. Bitrate is not part of the request — only the `quality` category; the actual bitrate comes back in the response.

###### Stream Transport

- **Unencrypted (raw) — enabled by default.** The link is requested with the Desktop client identity; the stream comes from the CDN unencrypted. No AES decryption is involved at all — minimal CPU load. If Yandex rejects raw (HTTP 401/403), the plugin automatically switches to encraw for 10 minutes.
- **Encrypted (encraw).** The link is requested as an Android client; the stream is encrypted with AES-128-CTR. Used automatically when raw is unavailable, or manually (uncheck raw). Uses the selected AES backend.

###### AES Backend (encraw decryption)

| Option | Description |
|---|---|
| Crypt::Rijndael | Fast, default when the module is available |
| Internal (pure Perl) | No external modules; slower, possible delays on track start |

###### Demux Backend (FLAC/AAC extraction from MP4)

| Option | Description |
|---|---|
| FFmpeg (external) | External ffmpeg; stream-copy of FLAC/AAC out of MP4 without re-encoding (FLAC → raw FLAC, AAC → ADTS) |
| Internal (pure Perl) | Built-in demuxer, no ffmpeg required |

###### How It All Fits Together

- **raw enabled (default):** the AES backend is not involved at all — regardless of its setting. FLAC only needs a demuxer (FLAC arrives in an MP4 container).
- **raw disabled or blocked:** encraw stream → decryption via the selected AES backend + demuxing.
- **If the track/account does not provide FLAC** at "Superb" — Yandex returns the best available option (AAC/MP3), and the actual format is shown in the UI.
- **AAC tracks with the FFmpeg demux backend:** SqueezePlay players (Touch, Radio, SqueezePlay) decode AAC natively — the server only remuxes to ADTS (stream-copy). Players without native AAC (Classic, Transporter, Boom) keep the FLAC transcoding; SB1/SLIMP3, for anyone who still has a working unit, get MP3, as before.

###### What Is Actually Used — Check `server.log`

- `YANDEX: get-file-info OK … transport=… codec=…` — quality, transport and codec;
- `Matched: yma->aac` / `Matched: yma->flc` — which path an AAC track takes (native ADTS or FLAC transcoding);
- `MP4Demux … enabled` — which demux backend is running;
- `YANDEX: Set content_type=…` — the format written to the DB;
- `YANDEX: Streaming decryption … (aes_backend=…)` — the AES backend.

</details>

##### Roadmap (TODO)
 - Ynison protocol integration

##### Credits
For ideas and inspiration: [MarshalX](https://github.com/MarshalX), [philippe44](https://github.com/philippe44), [Michael Herger](https://github.com/michaelherger).

##### Installation
The plugin is available in the official plugin directory of Lyrion Music Server. Go to the server settings, click **Manage Plugins**, search for **Yandex Music** and install it. Restart Lyrion Music Server after installation.

To add the plugin repository manually:  
In LMS settings (Plugins → Additional Repositories) add:  
Stable: `https://chernyshalexander.github.io/YandexMusicLMS/public.xml`  
Dev: `https://chernyshalexander.github.io/YandexMusicLMS/dev.xml`

##### License
MIT License. See LICENSE for details. Yandex Music is a trademark of Yandex LLC. This plugin is not affiliated with Yandex.
