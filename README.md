# zranger

Порт консольного файлового менеджера [ranger](https://github.com/ranger/ranger)
на Zig. Той самий вигляд, ті самі клавіші, команди та конфігурація
(`rc.conf`, `rifle.conf`), але це один статичний бінарник без зовнішніх
залежностей (навіть без libc), який працює в кілька разів швидше й
займає менше пам'яті.

```
nobody@vm /tmp/zt/demo/zranger/src/fm.zig
 src        console.zig               17.5 k //! The file manager: state shared by every par
 build.zig  dir.zig                   33.2 k //! actions of ranger (core/actions.py, core/ta
 buil~.zon  direction.zig             6.05 k //!
 LICENSE    docs.zig                  17.9 k //! Everything here runs on the UI thread. Slow
 README.md  fileops.zig               30.3 k //! entry counting, previews, file operations)
            fm.zig                    92.9 k //! and comes back through `loader.Pool` / `fil
            highlight.zig             50.7 k const std = @import("std");
            history.zig               5.62 k const sys = @import("sys.zig");
            image.zig                 72.3 k const util = @import("util.zig");
            imgview.zig               26.3 k const unicode = @import("unicode.zig");
-rw-r--r-- 1 nobody root 92.9k 2026-12-13 22:50            1.18M sum, 62.8G free  13/39  24%
```

## Збірка

Потрібен [Zig](https://ziglang.org) 0.17.1.

```sh
zig build -Drelease -Dstrip=true      # zig-out/bin/zranger, ≈ 3,5 МБ
zig build test                        # модульні тести
```

Працює на Linux (перевірено на x86_64; крос-збірка
`-Dtarget=aarch64-linux` теж проходить). Бінарник статичний, тож його
можна просто скопіювати на іншу машину.

## Використання

```sh
zranger [опції] [шлях]
zranger --help
```

Опції ті самі, що й у ranger: `--clean`, `--confdir`, `--datadir`,
`--cachedir`, `--copy-config`, `--choosefile(s)`, `--choosedir`,
`--selectfile`, `--show-only-dirs`, `--list-unused-keys`,
`--list-tagged-files`, `--cmd`, `--profile`, `--logfile`, `--debug`.

Клавіші та команди відповідають ranger (`?` показує довідку, список клавіш,
команд і налаштувань). Підтримуються вкладки, закладки, мітки й теги,
візуальний режим, фільтри (`zf`, `.n`, `.d` … стек фільтрів), flat-режим,
`scout`, `travel`, `bulkrename`, `chain`, `eval`, `alias`, `cmap`/`pmap`/`tmap`,
`setlocal`/`setintag`, linemode, макроси `%s %f %d %p %c %t %any`, вибір
файлів для інших програм (`--choosefile`) тощо.

## Конфігурація

| Файл | Де шукається |
|---|---|
| `rc.conf` | `~/.config/zranger/`, потім `~/.config/ranger/`; `/etc/zranger/` |
| `rifle.conf` | `~/.config/zranger/`, `/etc/zranger/`, потім `~/.config/ranger/` |
| `scope.sh` | `preview_script` або `~/.config/zranger/scope.sh` (необов'язково) |
| закладки, теги, історія, вкладки | `~/.local/share/zranger/` |

Враховуються `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME`.
Наявні конфіги ranger підхоплюються без змін. Стандартний `rc.conf`
вбудовано в бінарник і завантажується перед вашим, як у ranger
(`RANGER_LOAD_DEFAULT_RC=FALSE` або `ZRANGER_LOAD_DEFAULT_RC=FALSE`
вимикають це). Копію стандартних файлів можна отримати через
`zranger --copy-config=all`.

Кольорові схеми: `default`, `jungle`, `snow`, `solarized`.

## Попередній перегляд

Усе вбудовано, зовнішні програми не потрібні:

- **текст** із підсвічуванням синтаксису (~50 мов: C/C++, Zig, Rust, Go,
  Python, shell, JS/TS, Java, …, JSON, YAML, TOML, Markdown, diff);
- **зображення**: PNG, JPEG, GIF, BMP, ICO, PPM/PGM/PBM, QOI, farbfeld.
  Протокол визначається автоматично: kitty, iTerm2, sixel або кольорові
  півблоки Unicode в будь-якому терміналі (`set preview_images_method`).
  У ranger для цього потрібні w3m, ueberzug, ImageMagick чи Pillow;
- **архіви**: zip (і jar/apk/docx/odt…), tar, tar.gz/xz/zst, gzip/xz/zstd,
  ar і .deb (опис пакета та список файлів), список файлів rar5,
  короткий опис 7z/bzip2/lz4/iso;
- **ELF**-файли: короткий опис заголовка;
- **двійкові файли**: hexdump;
- **каталоги**: вміст, як у ranger.

Якщо задано `preview_script` (або в теці конфігурації є виконуваний
`scope.sh`), він працює за протоколом ranger: ті самі коди виходу 0–7 і
змінні середовища.

## Що виправлено порівняно з ranger

**Швидкодія.** Каталог зі 100 000 файлів, псевдотермінал 120×40, одна й та
сама машина:

| | ranger (Python 3.13) | zranger |
|---|---|---|
| від запуску до повного першого екрана | ≈ 2,3 с | ≈ 0,3 с |
| пам'ять (RSS) | ≈ 308 МБ | ≈ 52 МБ |
| реверс сортування (`or`) | ≈ 0,13 с | ≈ 0,01 с |

**Архітектура.**

- Без curses: власний двобуферний екран надсилає в термінал лише змінені
  клітинки, кадр загорнуто в synchronized output (без мерехтіння).
- Каталоги й прев'ю завантажуються у пулі робочих потоків, інтерфейс ніколи
  не блокується; непотрібні вже завдання скасовуються, готові прев'ю
  кешуються.
- Один цикл подій на `poll()`: термінал, робочі потоки, inotify, сигнали
  (через eventfd). Жодного опитування в холосту: процес спить, доки нічого
  не відбувається.
- Зміни на диску видно одразу завдяки inotify (раз на секунду ще
  перевіряється mtime для файлових систем без inotify).
- Копіювання, переміщення, видалення та кошик працюють в окремому потоці
  з прогресом, паузою й керуванням через taskview (`w`).
- Кошик за специфікацією XDG Trash реалізовано всередині (у ranger потрібен
  trash-cli), MIME-типи визначаються без `file`.
- Рядки `eval` у `rc.conf` виконує вбудований інтерпретатор підмножини Python,
  тож стандартний конфіг ranger працює без Python.
- `du`/`dU` у стандартному `rc.conf` ranger рахують виділений файл замість
  поточного каталогу (макрос `%s` з'їдає `printf '%s'`); тут виправлено.

## Обмеження та відмінності

- Немає Python-плагінів, `commands.py` і колірних схем на Python.
- `eval` підтримує підмножину Python: без `lambda`/`def`/`class`/`try`/`with`,
  блоки лише в один рядок, множини подано списками, цілі числа 64-бітні.
  Змінні не зберігаються між викликами, власних атрибутів у `fm` немає.
- Немає інтеграції з VCS (git та ін.): налаштування `vcs_*` приймаються, але
  нічого не роблять.
- linemode `fileinfo` використовує вбудоване визначення MIME замість `file`.
- Методи прев'ю зображень w3m, ueberzug, urxvt, terminology працюють як `auto`.
  WebP/AVIF не декодуються; вміст 7z, rar4 і bzip2 не показується.
- Теги прив'язані до шляху, символ тегу лише ASCII.
- `yank` додатково копіює в буфер обміну через OSC 52 (працює і по ssh).
- `print()` в `eval` пише в рядок повідомлень.
- `ranger.RANGERDIR` указує на каталог бінарника.
- stdin може не бути терміналом: використовується `/dev/tty`.
- `Ctrl-Z` призупиняє програму, якщо клавішу не перевизначено.
- `--copy-config` підтримує `rc`, `rifle` і `all` (`commands`/`scope`
  не мають сенсу без Python).
- `--profile` друкує статистику rusage замість cProfile.
- Автодоповнення екранує `%` як `%%` лише у вставленій частині для команд,
  що розкривають макроси (`shell` робить це сам).

## Ліцензія

GNU General Public License версії 3 (див. [LICENSE](LICENSE)), як і в ranger.

zranger є портом ranger: логіка, команди, стандартні `rc.conf` і
`rifle.conf` та документація походять з ranger.
Copyright © 2009–2026 Roman Zimbelmann та автори ranger
(див. [AUTHORS](https://github.com/ranger/ranger/blob/master/AUTHORS)).
