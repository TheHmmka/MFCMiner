<img src="icon.png" width="96" height="96" alt="">

# MFC Miner

Нативный майнер MFCoin Main Net для строки меню macOS, области уведомлений Windows и системного трея Linux. Узел и всё необходимое для работы входят в комплект. На Mac с Apple Silicon доступны Metal и CPU, на Windows x64 и Linux AMD64 — CUDA и CPU. Интерфейс приложений на английском.

[Инструкция для macOS](#macos) · [Инструкция для Windows](#windows) · [Тестовая версия Linux](#тестовая-сборка-linux) · [English README](../README.md) · [Все релизы](https://github.com/TheHmmka/MFCMiner/releases)

## Скачать

### macOS на Apple Silicon

[Скачать MFC-Miner-1.9.3-macOS-arm64.dmg](https://github.com/TheHmmka/MFCMiner/releases/download/v1.9.3/MFC-Miner-1.9.3-macOS-arm64.dmg)

### Windows x64

[Скачать MFC Miner 1.10.2 для Windows](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-windows/MFC-Miner-1.10.2-windows-x64.zip) · [SHA256SUMS.txt](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-windows/SHA256SUMS.txt) · [Страница Windows-релиза](https://github.com/TheHmmka/MFCMiner/releases/tag/v1.10.2-windows)

### Тестовая версия Linux

[Скачать Linux AMD64](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-linux-preview/MFC-Miner-1.10.2-linux-amd64.deb) · [Скачать Linux ARM64](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-linux-preview/MFC-Miner-1.10.2-linux-arm64.deb) · [SHA256SUMS.txt](https://github.com/TheHmmka/MFCMiner/releases/download/v1.10.2-linux-preview/SHA256SUMS.txt) · [Страница Linux-релиза](https://github.com/TheHmmka/MFCMiner/releases/tag/v1.10.2-linux-preview)

## macOS

### Требования macOS

- Mac с Apple Silicon, M1 или новее
- macOS 11 Big Sur или новее
- Интернет для синхронизации с Main Net и майнинга

Минимальная версия сборки — macOS 11. Работу релиза проверяли на M4 Max с macOS 26.

### Установка и первый запуск на macOS

1. Откройте DMG и перетащите **MFC Miner** в папку **Applications**.
2. Запустите приложение из Applications. В строке меню появится значок молотка.
3. Откройте **Wallet**. Выберите **Create wallet…**, чтобы создать кошелёк, или **Connect wallet…**, чтобы ввести публичный адрес для наград `mfcx1…`.
4. Выберите **Metal (GPU)** или **CPU**. Для GPU можно установить нагрузку от 25% до 100%, для CPU — число потоков.
5. В меню значка нажмите **Start mining**. Там же отображаются текущие хешрейт, баланс и найденные за сессию блоки.

После первого нажатия **Start mining** встроенный узел синхронизируется с Main Net. Как только он догонит сеть, начнётся майнинг.

#### Первое открытие и Gatekeeper

macOS может запросить подтверждение, поскольку релиз не подписан сертификатом Developer ID. Подтвердите запуск этого приложения один раз.

1. Один раз откройте **MFC Miner** и закройте предупреждение.
2. Откройте **Системные настройки → Конфиденциальность и безопасность**.
3. Прокрутите до сообщения о **MFC Miner** и нажмите **Открыть всё равно**.
4. Подтвердите **Открыть** в диалоге.

В macOS Big Sur и Monterey этот пункт находится в **Системные настройки → Защита и безопасность → Основные → Открыть всё равно**. Разрешение относится только к этому приложению. [Инструкция Apple](https://support.apple.com/en-us/102445)

### Кошелёк и данные на macOS

При создании кошелька 12 слов восстановления генерируются локально. Они показываются один раз, поэтому сохраните их в надёжном месте до закрытия окна. Для подключения существующего кошелька, получения наград и просмотра баланса достаточно публичного адреса `mfcx1…`. Никому не передавайте слова восстановления и приватные ключи.

Настройки, публичный адрес для наград, база Main Net и журналы хранятся в `~/Library/Application Support/MFC Miner`. Баланс приложение получает из публичного обозревателя MFCoin.

### Режимы и мониторинг на macOS

- майнинг через Metal GPU или CPU
- ограничение нагрузки GPU от 25% до 100%
- настраиваемое число потоков CPU
- необязательное расписание день/ночь с редактируемым временем и дневной нагрузкой
- живые хешрейт, баланс и число блоков текущей сессии
- температура GPU и тепловое состояние macOS, если система предоставляет эти датчики
- **MFCoin links** открывает в браузере официальный сайт, руководство по майнингу, обозреватель Main Net и исходники MFCoin

Расписание использует локальное время Mac. Если оно выключено, действуют выбранные вручную режим и нагрузка.

Награды зависят от состояния Main Net. Хешрейт и время работы не гарантируют получение награды. Майнинг потребляет электричество и может повысить нагрев и шум вентиляторов.

### Сборка из исходников на macOS

Для сборки на Mac с Apple Silicon нужны Xcode со Swift 6, Rustup и компилятор Protobuf `protoc`. Выполните в каталоге репозитория.

```sh
rustup toolchain install 1.93.0 --profile minimal
./Scripts/build-release.sh
```

Скрипт собирает узел из указанного коммита, проверяет архив Python и сохраняет DMG и контрольные суммы компонентов в `dist/`. Используйте `cargo` из Rustup или укажите его путь в `MFC_CARGO`. Для побайтовой проверки узла есть отдельное [руководство по воспроизводимой сборке](REPRODUCIBLE-BUILD.md).

В релизе есть отдельный неподписанный узел для независимой сверки, отчёт с точными версиями инструментов и входными хешами, а также список контрольных сумм файлов приложения. `SHA256SUMS.txt` позволяет проверить скачанные файлы, включая DMG.

Встроенный CPython от Astral сохраняет исходные байты и подписи из проверенного архива. Бинарники MFC Miner и пакет приложения используют ad hoc-подпись.

## Windows

### Требования Windows

- Windows x64 и интернет для синхронизации с Main Net и майнинга.
- Для CUDA-майнинга нужен совместимый драйвер NVIDIA. В ZIP входит готовый код для GeForce RTX серий 20, 30, 40 и 50 и PTX для других совместимых видеокарт NVIDIA с compute capability от 7.5. [Совместимость CUDA и руководство по сборке](BUILD-WINDOWS.md)

### Установка и первый запуск на Windows

Скачайте ZIP для Windows и `SHA256SUMS.txt`. Выполните эту команду в PowerShell из папки загрузок и сравните результат со строкой ZIP в `SHA256SUMS.txt`.

```powershell
Get-FileHash .\MFC-Miner-1.10.2-windows-x64.zip -Algorithm SHA256
```

1. Полностью распакуйте ZIP в одну папку и откройте из неё `MFCMiner.exe`.
2. Щёлкните правой кнопкой по значку молотка в области уведомлений. В меню **Wallet** выберите **Create wallet…** или **Connect wallet…**, чтобы ввести существующий публичный адрес `mfcx1…`.
3. В меню **Device** выберите **CPU** или **CUDA (NVIDIA GPU)**, затем нажмите **Start mining**. При первом запуске майнинг начнётся после того, как встроенный узел догонит Main Net.

Файл `MFCMiner.exe` без цифровой подписи. При первом запуске Microsoft Defender SmartScreen может показать предупреждение. [Документация Microsoft SmartScreen](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)

### Кошелёк и данные на Windows

При создании кошелька 12 слов восстановления показываются один раз. Сохраните их до закрытия окна. Для подключения существующего кошелька достаточно публичного адреса для наград.

Настройки, публичный адрес, база узла и журналы хранятся в `%LOCALAPPDATA%\MFC Miner`. Журнал текущей сессии открывается через **Open mining log** в меню значка.

### Режимы и мониторинг на Windows

- **CPU threads** задаёт число потоков CPU.
- **GPU schedule** задаёт дневную нагрузку GPU и время переключения. По умолчанию нагрузка составляет 75% с 08:00 до 22:00 по локальному времени Windows и 100% ночью. Выключите расписание, чтобы задать **Manual GPU load** от 25% до 100%.
- **Hashrate** показывает статус синхронизации, а после начала майнинга — измеренный хешрейт в МХ/с. **Balance** и **Blocks this session** обновляются во время работы.
- **Stop mining** завершает текущую сессию. После остановки можно сменить устройство или подключить другой кошелёк.

### Сборка из исходников на Windows

Используйте x64 Developer PowerShell для Visual Studio 2022 и установите [нужные версии Windows SDK, .NET, CUDA, LLVM и Rust](BUILD-WINDOWS.md#build-on-windows). Выполните команды из каталога репозитория.

```powershell
rustup toolchain install 1.93.0-x86_64-pc-windows-msvc --profile minimal
.\Scripts\build-windows.ps1
```

Скрипт сохраняет в `dist\` ZIP, отдельный `mfc-node.exe`, отчёт о версиях инструментов и контрольные суммы. [Проверка воспроизводимости Windows-сборки](BUILD-WINDOWS.md#check-the-build)

MFC Miner подключается к MFCoin Main Net. Исходный код узла и описание протокола доступны в [репозитории MFCoin](https://github.com/PavelMuntyan/mfcoin-2).

## Тестовая сборка Linux

Это нативный пакет Debian для Debian 12 или новее. ARM64 поддерживает CPU-майнинг и подходит для Linux-виртуалки на Apple Silicon, включая UTM. AMD64 поддерживает CPU-майнинг и содержит помощник NVIDIA CUDA. Пакет использует системный Python из Debian. Реальный прогон CUDA на физической NVIDIA ещё не выполнялся, поэтому перед длительным майнингом проверьте его на своём компьютере.

Проверьте архитектуру командой `dpkg --print-architecture`, скачайте соответствующий `.deb` и сверяйте его с `SHA256SUMS.txt` из релиза до установки. Пакет и отдельный CUDA-помощник не подписаны. Если в рабочем столе нет AppIndicator, приложение показывает отдельное окно с теми же элементами управления.

```sh
sha256sum --ignore-missing --strict --check SHA256SUMS.txt
sudo apt install ./MFC-Miner-1.10.2-linux-arm64.deb
```

Для x86_64 используйте имя файла `amd64`. Запустите **MFC Miner** из меню приложений, создайте или подключите публичный адрес `mfcx1…` и включите майнинг. В GNOME можно установить `gnome-shell-extension-appindicator`, чтобы значок появился в верхней панели. [Инструкция по установке и воспроизводимой сборке Linux](BUILD-LINUX.md)

## Лицензия

MFC Miner распространяется по лицензии MIT. [Лицензия](../LICENSE) · [Включённое ПО](../ThirdParty/README.md)
