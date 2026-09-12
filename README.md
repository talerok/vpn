# AwgRoute

Личный macOS-клиент для AmneziaWG с продвинутым роутингом (домены, GeoIP, rule-sets)
поверх AWG-обфускации. Использует [`amnezia-box`](https://github.com/hoaxisr/amnezia-box)
(форк sing-box) как backend.

## Требования

- macOS 13+ (Apple Silicon — основная цель)
- Xcode 16+ (Swift 6)
- Go 1.25+ для сборки backend'а (`brew install go`) — требование `amneziawg-go/v3`
- `.conf`-файл сервера AmneziaWG (из родного клиента AmneziaVPN или self-hosted)

Поддерживается AmneziaWG вплоть до 3.1: обфускация `Jc/Jmin/Jmax`, `S1-S4`, `H1-H4`,
`I1-I5`, header protection (`HeaderProtectionKey`) и диапазонные тайминги
(`RekeyAfterTime = 100-120`, `PersistentKeepalive = 25-35`). Диапазоны передаются в
backend дословно — устройство само выбирает значение внутри интервала на каждом
взводе таймера, в этом и смысл параметра.

> `HeaderProtectionKey` требует `S1`-`S4` не меньше 12, иначе backend не стартует.
> Парсер предупреждает об этом при импорте профиля.

## Архитектура

```
┌─ AwgRoute.app ─────────────────┐        ┌─ awgroute-engine (LaunchDaemon, root) ──┐
│  SwiftUI                       │        │                                          │
│    ProfileStore   RulesStore   │        │   TunnelReconciler                       │
│    TunnelStore    EngineStore  │◄──────►│     желаемое ⇄ фактическое               │
│    LogViewModel   Telemetry    │ сокет  │     повторы, сон, смена сети             │
│                                │  v4    │                                          │
│  профили, секреты, правила     │        │   SingBoxConfig → конфиг backend'а       │
└────────────────────────────────┘        │   SystemDNS     → scutil Setup:          │
                                          │   BackendProcess→ amnezia-box            │
                                          └──────────────────────────────────────────┘
```

**Желаемое состояние живёт в движке, а не в приложении.** Приложение задаёт «хочу
такой туннель» и наблюдает снимки состояния; сведением желаемого с фактическим
занимается цикл внутри демона. Поэтому переподключение после сна и смены сети
работает при закрытом окне, повторные попытки не заканчиваются, а смена профиля на
живом туннеле его перезапускает — движок видит, что применённое поколение устарело.

**Конфиг для backend'а собирает движок.** Приложение присылает профиль и правила
роутинга, а не готовый JSON. Проверить подпись клиента без Developer ID невозможно,
поэтому граница привилегий держится не на том, КТО просит, а на том, ЧТО можно
попросить: правила — типизированное значение, в котором путь в файловой системе или
адрес управляющего API не выразимы, а весь конфиг до последнего ключа собирает
движок.

Почему выбраны именно такие решения — в [DECISIONS.md](DECISIONS.md).
От чего программа защищает, а от чего нет, — в [THREAT-MODEL.md](THREAT-MODEL.md).

### Структура

```
shared/     AwgDomain (сущности, порты, сценарии) — ни от чего не зависит
            AwgProtocol (контракт приложение ⇄ движок, говорит типами домена)
            AwgConfig (.conf → сущность, сущность → JSON backend'а, проверка правил)
engine/     AwgEngineCore (цикл сверки, адаптеры, транспорт) + тонкий запускающий файл
app/        Modules/AwgInfrastructure (Keychain, файлы, сокет, установщик)
            Modules/AwgPresentation (наблюдаемое состояние и вью)
            Sources/Composition (корень композиции)
backend/    сборка amnezia-box (Go)
resources/  JSON-пресеты правил роутинга
tests/      тестовые .conf и JSON (БЕЗ реальных ключей)
```

Направление зависимостей проверяет компилятор: `AwgPresentation` не линкует
`AwgInfrastructure`, поэтому обратиться из вью к Keychain, сокету или пути на диске
не получится. Настройки и ресурсы бандла тоже идут через порты — `UserDefaults.standard`
и `Bundle.main` живут в Foundation, и граф модулей их не ловит.

## Сборка

```sh
backend/build.sh             # клонирует hoaxisr/amnezia-box (пин на коммит) и собирает
FORCE=1 backend/build.sh     # переклонировать src
REF=main backend/build.sh    # другой git ref

engine/build.sh              # собирает движок (вызывается build phase'ом Xcode)

cd app && xcodegen generate  # .xcodeproj генерится из project.yml и не коммитится
xcodebuild -project app/AwgRoute.xcodeproj -scheme AwgRoute -configuration Release \
           -derivedDataPath app/build-release CODE_SIGN_IDENTITY="-"
```

## Тесты

Ни один тест не требует root, сети или установленного демона — включая тесты цикла
сверки и машины системного DNS.

```sh
swift test --package-path shared        # домен, протокол, парсер, рендерер, перевод правил
swift test --package-path engine        # цикл сверки, DNS, backoff
swift test --package-path app/Modules   # зеркало состояния, конвейер логов, транспорт

scripts/mutate.sh                       # проверка самих проверок
```

`mutate.sh` по очереди снимает каждый инвариант из `scripts/invariants.txt` и
гоняет тесты: набор обязан упасть. Зелёный набор при снятой защите означает, что
защита не проверяется ничем — так были найдены семь тестов, проходивших при
сломанном поведении.

## Правила роутинга

Вкладка **Rules** редактирует `~/Library/Application Support/AwgRoute/rules.json`.
Файл — список правил, список наборов и итоговый выход:

```jsonc
{
  "rules": [
    { "matchers": [{ "kind": "privateAddress" }], "decision": "direct" },
    { "matchers": [{ "kind": "domainSuffix", "values": [".ru"] }], "decision": "direct" },
    { "matchers": [{ "kind": "ruleSet", "values": ["geoip-ru"] }], "decision": "direct" }
  ],
  "ruleSets": [
    { "tag": "geoip-ru",
      "url": "https://github.com/SagerNet/sing-geoip/raw/rule-set/geoip-ru.srs",
      "updateIntervalDays": 7 }
  ],
  "fallback": "vpn"
}
```

Условия правила соединяются по И; срабатывает первое совпавшее правило.

| `kind` | значение |
|---|---|
| `privateAddress` | адреса частных сетей |
| `domainSuffix` | домен кончается на |
| `domainKeyword` | домен содержит |
| `domainExact` | домен ровно |
| `ruleSet` | входит в набор из `ruleSets` |
| `port` | порт назначения |

`decision` и `fallback` — `vpn`, `direct` или `reject`.

Что важно знать:

- Файл старого формата (сырой JSON sing-box) переводится автоматически при первом
  чтении; прежний сохраняется рядом с расширением `.legacy`, а потери перевода
  редактор показывает списком.
- `sniff` и `hijack-dns` добавляются рендерером всегда: без первого не виден домен
  в TLS/HTTP, без второго DNS уходит мимо sing-box. Задать их нельзя.
- Постоянная часть набора правил (`type: remote`, формат по расширению адреса,
  `http_client.domain_resolver: local`) проставляется рендерером. Резолвер здесь
  системный не для красоты: иначе набор качается через DNS туннеля, которого в
  момент старта ещё нет.
- Адрес набора — только `https`. По http его подменяет кто угодно по дороге, а
  решает он, какой трафик пойдёт мимо туннеля.
- Ссылка на необъявленный набор отвергается редактором. Раньше о ней сообщал
  backend отказом при старте туннеля.

## Безопасность

- Реальные `.conf` и приватные ключи не коммитятся (см. `.gitignore`).
- В приложении приватные ключи лежат в Keychain
  (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, без синхронизации), на диск пишется
  только плейсхолдер.
- Собранный конфиг с распакованным ключом живёт в `/var/db/awgroute-engine/` (0700,
  root) ровно столько, сколько работает туннель, и стирается при остановке.
- Backend устанавливается в `/Library/PrivilegedHelperTools/` и запускается только
  оттуда: каталог доступен на запись только root, поэтому подменить исполняемый файл,
  который запускает демон, нельзя.
- Движок принимает команды только от процессов владельца (`LOCAL_PEERCRED`) и
  записывает в лог путь каждого подключившегося.

**Чего здесь нет.** Без подписи Developer ID нельзя проверить, что с движком
говорит именно это приложение: ad-hoc подпись даёт cdhash, меняющийся при каждой
пересборке. Поэтому любой процесс пользователя может отдавать движку команды — и
в том числе поднять туннель со своим профилем, уведя трафик на свой сервер.
Проверка правил и типизированная спецификация сужают доступ root к файловой
системе и к управляющему API; назначение трафика они не ограничивают и не могут.

Подробно, включая незакрытые пробелы, — в [THREAT-MODEL.md](THREAT-MODEL.md).

## Smoke-тест backend'а без GUI

```sh
swift run --package-path shared awgconfgen tests/conf-samples/example.conf > /tmp/cfg.json
backend/amnezia-box check -c /tmp/cfg.json     # парсинг и валидация, без root
sudo backend/amnezia-box run -c /tmp/cfg.json  # реальный запуск (нужен живой сервер)
```

При работающем туннеле:

```sh
curl -s http://127.0.0.1:9090/version    # Clash API (нужен токен из снимка состояния)
curl -s ifconfig.me                      # должен показать IP сервера
```

`tests/configs/test.json` содержит **placeholder-ключи** — настоящего туннеля он не
поднимет.
