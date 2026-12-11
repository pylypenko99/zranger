//! MIME type detection by file name and content (replaces `file --mime-type`).
const std = @import("std");
const util = @import("util.zig");
const unicode = @import("unicode.zig");

pub const Flags = packed struct(u8) {
    video: bool = false,
    audio: bool = false,
    image: bool = false,
    media: bool = false,
    document: bool = false,
    container: bool = false,
    text: bool = false,
    _pad: u1 = 0,
};

const ext_table = std.StaticStringMap([]const u8).initComptime(.{
    // text / code
    .{ "txt", "text/plain" },            .{ "text", "text/plain" },              .{ "log", "text/plain" },
    .{ "md", "text/markdown" },          .{ "markdown", "text/markdown" },       .{ "rst", "text/x-rst" },
    .{ "org", "text/x-org" },            .{ "tex", "text/x-tex" },               .{ "sty", "text/x-tex" },
    .{ "bib", "text/x-bibtex" },         .{ "csv", "text/csv" },                 .{ "tsv", "text/tab-separated-values" },
    .{ "html", "text/html" },            .{ "htm", "text/html" },                .{ "xhtml", "application/xhtml+xml" },
    .{ "css", "text/css" },              .{ "scss", "text/x-scss" },             .{ "sass", "text/x-sass" },
    .{ "less", "text/x-less" },          .{ "js", "text/javascript" },           .{ "mjs", "text/javascript" },
    .{ "cjs", "text/javascript" },       .{ "jsx", "text/javascript" },          .{ "ts", "text/x-typescript" },
    .{ "tsx", "text/x-typescript" },     .{ "json", "application/json" },       .{ "jsonc", "application/json" },
    .{ "json5", "application/json" },    .{ "geojson", "application/json" },    .{ "ipynb", "application/json" },
    .{ "xml", "text/xml" },              .{ "xsl", "text/xml" },                 .{ "xsd", "text/xml" },
    .{ "svg", "image/svg+xml" },         .{ "yaml", "text/x-yaml" },             .{ "yml", "text/x-yaml" },
    .{ "toml", "text/x-toml" },          .{ "ini", "text/x-ini" },               .{ "cfg", "text/plain" },
    .{ "conf", "text/plain" },           .{ "desktop", "text/plain" },           .{ "service", "text/plain" },
    .{ "env", "text/plain" },            .{ "properties", "text/plain" },        .{ "lock", "text/plain" },
    .{ "c", "text/x-c" },                .{ "h", "text/x-c" },                   .{ "cc", "text/x-c++" },
    .{ "cpp", "text/x-c++" },            .{ "cxx", "text/x-c++" },               .{ "hpp", "text/x-c++" },
    .{ "hh", "text/x-c++" },             .{ "hxx", "text/x-c++" },               .{ "ino", "text/x-c++" },
    .{ "m", "text/x-objc" },             .{ "mm", "text/x-objc" },               .{ "cs", "text/x-csharp" },
    .{ "java", "text/x-java" },          .{ "kt", "text/x-kotlin" },             .{ "kts", "text/x-kotlin" },
    .{ "scala", "text/x-scala" },        .{ "groovy", "text/x-groovy" },         .{ "gradle", "text/x-groovy" },
    .{ "go", "text/x-go" },              .{ "rs", "text/x-rust" },               .{ "zig", "text/x-zig" },
    .{ "zon", "text/x-zig" },            .{ "py", "text/x-python" },             .{ "pyw", "text/x-python" },
    .{ "pyi", "text/x-python" },         .{ "rb", "text/x-ruby" },               .{ "gemspec", "text/x-ruby" },
    .{ "pl", "text/x-perl" },            .{ "pm", "text/x-perl" },               .{ "php", "text/x-php" },
    .{ "lua", "text/x-lua" },            .{ "sh", "text/x-shellscript" },        .{ "bash", "text/x-shellscript" },
    .{ "zsh", "text/x-shellscript" },    .{ "fish", "text/x-shellscript" },      .{ "ksh", "text/x-shellscript" },
    .{ "ps1", "text/x-powershell" },     .{ "bat", "text/x-msdos-batch" },       .{ "cmd", "text/x-msdos-batch" },
    .{ "awk", "text/x-awk" },            .{ "sed", "text/x-sed" },               .{ "vim", "text/x-vim" },
    .{ "el", "text/x-elisp" },           .{ "lisp", "text/x-lisp" },             .{ "cl", "text/x-lisp" },
    .{ "scm", "text/x-scheme" },         .{ "clj", "text/x-clojure" },           .{ "cljs", "text/x-clojure" },
    .{ "hs", "text/x-haskell" },         .{ "lhs", "text/x-haskell" },           .{ "ml", "text/x-ocaml" },
    .{ "mli", "text/x-ocaml" },          .{ "fs", "text/x-fsharp" },             .{ "fsx", "text/x-fsharp" },
    .{ "erl", "text/x-erlang" },         .{ "ex", "text/x-elixir" },             .{ "exs", "text/x-elixir" },
    .{ "jl", "text/x-julia" },           .{ "r", "text/x-r" },                   .{ "dart", "text/x-dart" },
    .{ "swift", "text/x-swift" },        .{ "nim", "text/x-nim" },               .{ "d", "text/x-d" },
    .{ "v", "text/x-verilog" },          .{ "sv", "text/x-verilog" },            .{ "vhd", "text/x-vhdl" },
    .{ "vhdl", "text/x-vhdl" },          .{ "asm", "text/x-asm" },               .{ "s", "text/x-asm" },
    .{ "f", "text/x-fortran" },          .{ "f90", "text/x-fortran" },           .{ "pas", "text/x-pascal" },
    .{ "sql", "text/x-sql" },            .{ "graphql", "text/plain" },           .{ "proto", "text/plain" },
    .{ "cmake", "text/x-cmake" },        .{ "mk", "text/x-makefile" },           .{ "mak", "text/x-makefile" },
    .{ "diff", "text/x-diff" },          .{ "patch", "text/x-diff" },            .{ "nix", "text/x-nix" },
    .{ "tf", "text/plain" },             .{ "hcl", "text/plain" },               .{ "dockerfile", "text/plain" },
    .{ "srt", "text/plain" },            .{ "sub", "text/plain" },               .{ "ass", "text/plain" },
    .{ "vue", "text/html" },             .{ "svelte", "text/html" },             .{ "pod", "text/x-pod" },
    .{ "1", "text/troff" },              .{ "man", "text/troff" },               .{ "nfo", "text/plain" },
    .{ "eml", "message/rfc822" },        .{ "ics", "text/calendar" },            .{ "vcf", "text/vcard" },
    // documents
    .{ "pdf", "application/pdf" },       .{ "ps", "application/postscript" },    .{ "eps", "application/postscript" },
    .{ "djvu", "image/vnd.djvu" },       .{ "epub", "application/epub+zip" },    .{ "mobi", "application/x-mobipocket-ebook" },
    .{ "fb2", "application/x-fictionbook+xml" }, .{ "doc", "application/msword" }, .{ "docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document" },
    .{ "xls", "application/vnd.ms-excel" }, .{ "xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" }, .{ "ppt", "application/vnd.ms-powerpoint" },
    .{ "pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation" }, .{ "odt", "application/vnd.oasis.opendocument.text" }, .{ "ods", "application/vnd.oasis.opendocument.spreadsheet" },
    .{ "odp", "application/vnd.oasis.opendocument.presentation" }, .{ "odg", "application/vnd.oasis.opendocument.graphics" }, .{ "rtf", "application/rtf" },
    .{ "cbz", "application/vnd.comicbook+zip" }, .{ "cbr", "application/vnd.comicbook-rar" },
    // images
    .{ "png", "image/png" },             .{ "jpg", "image/jpeg" },               .{ "jpeg", "image/jpeg" },
    .{ "jpe", "image/jpeg" },            .{ "jfif", "image/jpeg" },              .{ "gif", "image/gif" },
    .{ "bmp", "image/bmp" },             .{ "dib", "image/bmp" },                .{ "ico", "image/vnd.microsoft.icon" },
    .{ "webp", "image/webp" },           .{ "tif", "image/tiff" },               .{ "tiff", "image/tiff" },
    .{ "ppm", "image/x-portable-pixmap" }, .{ "pgm", "image/x-portable-graymap" }, .{ "pbm", "image/x-portable-bitmap" },
    .{ "pnm", "image/x-portable-anymap" }, .{ "pam", "image/x-portable-arbitrarymap" }, .{ "qoi", "image/qoi" },
    .{ "tga", "image/x-tga" },           .{ "xpm", "image/x-xpixmap" },          .{ "xbm", "image/x-xbitmap" },
    .{ "heic", "image/heic" },           .{ "heif", "image/heif" },              .{ "avif", "image/avif" },
    .{ "jxl", "image/jxl" },             .{ "psd", "image/vnd.adobe.photoshop" }, .{ "xcf", "image/x-xcf" },
    .{ "raw", "image/x-raw" },           .{ "cr2", "image/x-canon-cr2" },        .{ "nef", "image/x-nikon-nef" },
    .{ "dng", "image/x-adobe-dng" },     .{ "exr", "image/x-exr" },              .{ "hdr", "image/vnd.radiance" },
    // audio
    .{ "mp3", "audio/mpeg" },            .{ "ogg", "audio/ogg" },                .{ "oga", "audio/ogg" },
    .{ "opus", "audio/ogg" },            .{ "flac", "audio/flac" },              .{ "wav", "audio/x-wav" },
    .{ "m4a", "audio/mp4" },             .{ "aac", "audio/aac" },                .{ "wma", "audio/x-ms-wma" },
    .{ "mid", "audio/midi" },            .{ "midi", "audio/midi" },              .{ "ape", "audio/x-ape" },
    .{ "aiff", "audio/x-aiff" },         .{ "aif", "audio/x-aiff" },             .{ "mka", "audio/x-matroska" },
    .{ "wv", "audio/x-wavpack" },        .{ "ac3", "audio/ac3" },                .{ "dts", "audio/vnd.dts" },
    .{ "m3u", "audio/x-mpegurl" },       .{ "m3u8", "audio/x-mpegurl" },         .{ "pls", "audio/x-scpls" },
    // video
    .{ "mp4", "video/mp4" },             .{ "m4v", "video/mp4" },                .{ "mkv", "video/x-matroska" },
    .{ "webm", "video/webm" },           .{ "avi", "video/x-msvideo" },          .{ "mov", "video/quicktime" },
    .{ "wmv", "video/x-ms-wmv" },        .{ "flv", "video/x-flv" },              .{ "mpg", "video/mpeg" },
    .{ "mpeg", "video/mpeg" },           .{ "m2ts", "video/mp2t" },              .{ "mts", "video/mp2t" },
    .{ "ogv", "video/ogg" },             .{ "3gp", "video/3gpp" },               .{ "vob", "video/mpeg" },
    .{ "divx", "video/x-msvideo" },      .{ "rm", "application/vnd.rn-realmedia" }, .{ "rmvb", "application/vnd.rn-realmedia" },
    .{ "ts", "text/x-typescript" },
    // archives
    .{ "zip", "application/zip" },       .{ "jar", "application/java-archive" }, .{ "war", "application/java-archive" },
    .{ "apk", "application/vnd.android.package-archive" }, .{ "xpi", "application/x-xpinstall" }, .{ "whl", "application/zip" },
    .{ "tar", "application/x-tar" },     .{ "gz", "application/gzip" },          .{ "tgz", "application/x-compressed-tar" },
    .{ "bz", "application/x-bzip" },     .{ "bz2", "application/x-bzip2" },      .{ "tbz", "application/x-bzip-compressed-tar" },
    .{ "tbz2", "application/x-bzip-compressed-tar" }, .{ "xz", "application/x-xz" }, .{ "txz", "application/x-xz-compressed-tar" },
    .{ "lzma", "application/x-lzma" },   .{ "zst", "application/zstd" },         .{ "tzst", "application/x-zstd-compressed-tar" },
    .{ "7z", "application/x-7z-compressed" }, .{ "rar", "application/vnd.rar" }, .{ "iso", "application/x-iso9660-image" },
    .{ "img", "application/x-raw-disk-image" }, .{ "dmg", "application/x-apple-diskimage" }, .{ "deb", "application/vnd.debian.binary-package" },
    .{ "rpm", "application/x-rpm" },     .{ "cab", "application/vnd.ms-cab-compressed" }, .{ "cpio", "application/x-cpio" },
    .{ "ar", "application/x-archive" },  .{ "a", "application/x-archive" },      .{ "lz", "application/x-lzip" },
    .{ "lzo", "application/x-lzop" },    .{ "lz4", "application/x-lz4" },        .{ "z", "application/x-compress" },
    .{ "ace", "application/x-ace" },     .{ "arc", "application/x-arc" },        .{ "arj", "application/x-arj" },
    .{ "cpt", "application/mac-compactpro" }, .{ "shar", "application/x-shar" }, .{ "xar", "application/x-xar" },
    .{ "msi", "application/x-msi" },     .{ "pkg", "application/octet-stream" }, .{ "dgc", "application/x-dgc-compressed" },
    .{ "zpaq", "application/x-zpaq" },   .{ "squashfs", "application/x-squashfs" }, .{ "appimage", "application/x-iso9660-appimage" },
    // binaries & misc
    .{ "exe", "application/x-msdos-program" }, .{ "dll", "application/x-msdownload" }, .{ "so", "application/x-sharedlib" },
    .{ "o", "application/x-object" },    .{ "ko", "application/x-object" },      .{ "wasm", "application/wasm" },
    .{ "class", "application/java-vm" }, .{ "pyc", "application/x-python-code" }, .{ "sqlite", "application/vnd.sqlite3" },
    .{ "sqlite3", "application/vnd.sqlite3" }, .{ "db", "application/x-sqlite3" }, .{ "ttf", "font/ttf" },
    .{ "otf", "font/otf" },              .{ "woff", "font/woff" },               .{ "woff2", "font/woff2" },
    .{ "torrent", "application/x-bittorrent" }, .{ "gpg", "application/pgp-encrypted" }, .{ "asc", "application/pgp-signature" },
    .{ "pem", "application/x-pem-file" }, .{ "crt", "application/x-x509-ca-cert" }, .{ "key", "application/x-pem-file" },
    .{ "gguf", "application/octet-stream" }, .{ "bin", "application/octet-stream" }, .{ "dat", "application/octet-stream" },
    .{ "elf", "application/x-executable" }, .{ "blend", "application/x-blender" }, .{ "kdbx", "application/x-keepass2" },
});

const container_exts = [_][]const u8{ "7z", "ace", "ar", "arc", "bz", "bz2", "cab", "cpio", "cpt", "deb", "dgc", "dmg", "gz", "iso", "jar", "msi", "pkg", "rar", "shar", "tar", "tbz", "tgz", "txz", "xar", "xpi", "xz", "zip", "zst", "tzst", "lz", "lzma", "rpm", "apk", "whl" };
const document_exts = [_][]const u8{ "cbr", "cbz", "cfg", "css", "cvs", "djvu", "doc", "docx", "gnm", "gnumeric", "htm", "html", "md", "odf", "odg", "odp", "ods", "odt", "pdf", "pod", "ps", "rtf", "sxc", "txt", "xls", "xlw", "xml", "xslx", "epub", "xlsx", "pptx" };
const document_basenames = [_][]const u8{ "bugs", "changelog", "copying", "credits", "hacking", "help", "install", "license", "readme", "todo" };

const name_table = std.StaticStringMap([]const u8).initComptime(.{
    .{ "makefile", "text/x-makefile" },   .{ "gnumakefile", "text/x-makefile" }, .{ "dockerfile", "text/plain" },
    .{ "containerfile", "text/plain" },   .{ "cmakelists.txt", "text/x-cmake" }, .{ "pkgbuild", "text/x-shellscript" },
    .{ "readme", "text/plain" },          .{ "license", "text/plain" },          .{ "copying", "text/plain" },
    .{ "changelog", "text/plain" },       .{ "authors", "text/plain" },          .{ "todo", "text/plain" },
    .{ ".bashrc", "text/x-shellscript" }, .{ ".zshrc", "text/x-shellscript" },   .{ ".profile", "text/x-shellscript" },
    .{ ".gitignore", "text/plain" },      .{ ".gitconfig", "text/plain" },       .{ "vagrantfile", "text/x-ruby" },
    .{ "gemfile", "text/x-ruby" },        .{ "rakefile", "text/x-ruby" },        .{ "justfile", "text/x-makefile" },
});

fn lowerExt(buf: []u8, name: []const u8) []const u8 {
    var base = name;
    // ranger: strip a trailing ".part"
    if (std.ascii.endsWithIgnoreCase(base, ".part") and base.len > 5) base = base[0 .. base.len - 5];
    const ext = util.extension(base);
    if (ext.len == 0 or ext.len > buf.len) return "";
    return std.ascii.lowerString(buf, ext);
}

/// MIME type guessed from the file name only (like Python's mimetypes).
pub fn guessFromName(name: []const u8) ?[]const u8 {
    var lb: [256]u8 = undefined;
    if (name.len <= lb.len) {
        const lower = std.ascii.lowerString(&lb, name);
        if (name_table.get(lower)) |m| return m;
    }
    var eb: [32]u8 = undefined;
    const ext = lowerExt(&eb, name);
    if (ext.len == 0) return null;
    return ext_table.get(ext);
}

/// Flags used by the color scheme (ranger's mimetype_tuple).
pub fn classify(name: []const u8) Flags {
    var f: Flags = .{};
    const m = guessFromName(name) orelse "";
    f.video = std.mem.startsWith(u8, m, "video");
    f.image = std.mem.startsWith(u8, m, "image");
    f.audio = std.mem.startsWith(u8, m, "audio");
    f.media = f.video or f.image or f.audio;
    f.text = std.mem.startsWith(u8, m, "text") or std.mem.eql(u8, m, "application/json");
    var eb: [32]u8 = undefined;
    const ext = lowerExt(&eb, name);
    f.document = std.mem.startsWith(u8, m, "text");
    if (!f.document) {
        for (document_exts) |e| if (std.mem.eql(u8, e, ext)) {
            f.document = true;
            break;
        };
    }
    if (!f.document) {
        var lb: [64]u8 = undefined;
        if (name.len <= lb.len) {
            const lower = std.ascii.lowerString(&lb, name);
            for (document_basenames) |b| if (std.mem.eql(u8, b, lower)) {
                f.document = true;
                break;
            };
        }
    }
    for (container_exts) |e| if (std.mem.eql(u8, e, ext)) {
        f.container = true;
        break;
    };
    return f;
}

/// Detects a MIME type from file content (magic numbers), like `file -b --mime-type`.
pub fn sniff(head: []const u8) []const u8 {
    const h = head;
    const starts = struct {
        fn f(b: []const u8, p: []const u8) bool {
            return std.mem.startsWith(u8, b, p);
        }
    }.f;
    if (h.len == 0) return "inode/x-empty";
    if (starts(h, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (starts(h, "\xff\xd8\xff")) return "image/jpeg";
    if (starts(h, "GIF87a") or starts(h, "GIF89a")) return "image/gif";
    if (starts(h, "BM") and h.len > 14) return "image/bmp";
    if (starts(h, "qoif")) return "image/qoi";
    if (h.len >= 12 and starts(h, "RIFF") and std.mem.eql(u8, h[8..12], "WEBP")) return "image/webp";
    if (h.len >= 12 and starts(h, "RIFF") and std.mem.eql(u8, h[8..12], "WAVE")) return "audio/x-wav";
    if (h.len >= 12 and starts(h, "RIFF") and std.mem.eql(u8, h[8..12], "AVI ")) return "video/x-msvideo";
    if (starts(h, "II*\x00") or starts(h, "MM\x00*")) return "image/tiff";
    if (h.len >= 2 and h[0] == 'P' and h[1] >= '1' and h[1] <= '7' and h.len > 2 and (h[2] == '\n' or h[2] == ' ' or h[2] == '\r' or h[2] == '\t')) return "image/x-portable-anymap";
    if (starts(h, "\x00\x00\x01\x00")) return "image/vnd.microsoft.icon";
    if (starts(h, "8BPS")) return "image/vnd.adobe.photoshop";
    if (starts(h, "%PDF")) return "application/pdf";
    if (starts(h, "%!PS")) return "application/postscript";
    if (starts(h, "PK\x03\x04") or starts(h, "PK\x05\x06")) return "application/zip";
    if (starts(h, "\x1f\x8b")) return "application/gzip";
    if (starts(h, "\xfd7zXZ\x00")) return "application/x-xz";
    if (starts(h, "\x28\xb5\x2f\xfd")) return "application/zstd";
    if (starts(h, "BZh")) return "application/x-bzip2";
    if (starts(h, "7z\xbc\xaf\x27\x1c")) return "application/x-7z-compressed";
    if (starts(h, "Rar!\x1a\x07")) return "application/vnd.rar";
    if (starts(h, "!<arch>\n")) return "application/x-archive";
    if (h.len > 262 and std.mem.eql(u8, h[257..262], "ustar")) return "application/x-tar";
    if (starts(h, "\x7fELF")) {
        if (h.len > 17) {
            const typ = h[16];
            if (typ == 3) return "application/x-sharedlib";
            if (typ == 1) return "application/x-object";
            if (typ == 4) return "application/x-coredump";
        }
        return "application/x-executable";
    }
    if (starts(h, "MZ")) return "application/x-dosexec";
    if (starts(h, "\xca\xfe\xba\xbe")) return "application/java-vm";
    if (starts(h, "\x00asm")) return "application/wasm";
    if (starts(h, "SQLite format 3\x00")) return "application/vnd.sqlite3";
    if (starts(h, "GGUF")) return "application/x-gguf";
    if (starts(h, "ID3") or (h.len > 1 and h[0] == 0xff and (h[1] & 0xe0) == 0xe0)) return "audio/mpeg";
    if (starts(h, "fLaC")) return "audio/flac";
    if (starts(h, "OggS")) return "audio/ogg";
    if (starts(h, "MThd")) return "audio/midi";
    if (starts(h, "\x1a\x45\xdf\xa3")) return "video/x-matroska";
    if (h.len >= 12 and std.mem.eql(u8, h[4..8], "ftyp")) {
        const brand = h[8..12];
        if (std.mem.eql(u8, brand, "M4A ")) return "audio/mp4";
        if (std.mem.eql(u8, brand, "qt  ")) return "video/quicktime";
        if (std.mem.eql(u8, brand, "heic") or std.mem.eql(u8, brand, "heix") or std.mem.eql(u8, brand, "mif1")) return "image/heic";
        if (std.mem.eql(u8, brand, "avif")) return "image/avif";
        return "video/mp4";
    }
    if (starts(h, "\x00\x01\x00\x00\x00") or starts(h, "OTTO")) return "font/ttf";
    if (starts(h, "wOFF")) return "font/woff";
    if (starts(h, "wOF2")) return "font/woff2";
    if (starts(h, "-----BEGIN PGP")) return "application/pgp-encrypted";
    // text heuristics
    if (unicode.looksLikeText(h)) {
        const t = std.mem.trimStart(u8, h, " \t\r\n\xef\xbb\xbf");
        if (starts(t, "#!")) {
            const line_end = std.mem.findScalar(u8, t, '\n') orelse t.len;
            const line = t[0..line_end];
            if (std.mem.find(u8, line, "python") != null) return "text/x-python";
            if (std.mem.find(u8, line, "perl") != null) return "text/x-perl";
            if (std.mem.find(u8, line, "ruby") != null) return "text/x-ruby";
            if (std.mem.find(u8, line, "node") != null) return "text/javascript";
            if (std.mem.find(u8, line, "lua") != null) return "text/x-lua";
            if (std.mem.find(u8, line, "awk") != null) return "text/x-awk";
            return "text/x-shellscript";
        }
        if (starts(t, "<?xml")) {
            if (std.mem.find(u8, t[0..@min(t.len, 512)], "<svg") != null) return "image/svg+xml";
            return "text/xml";
        }
        if (starts(t, "<svg")) return "image/svg+xml";
        if (std.ascii.startsWithIgnoreCase(t, "<!doctype html") or std.ascii.startsWithIgnoreCase(t, "<html")) return "text/html";
        if (t.len > 0 and (t[0] == '{' or t[0] == '[')) {
            if (std.mem.findAny(u8, t[0..@min(t.len, 64)], "\":") != null) return "application/json";
        }
        if (starts(t, "From ") or starts(t, "Return-Path:")) return "message/rfc822";
        return "text/plain";
    }
    return "application/octet-stream";
}

/// Combined detection: name first, then content for unknown types.
pub fn detect(name: []const u8, head: ?[]const u8) []const u8 {
    if (guessFromName(name)) |m| return m;
    if (head) |h| return sniff(h);
    return "application/octet-stream";
}

test "mime" {
    try std.testing.expectEqualStrings("image/png", guessFromName("a.PNG").?);
    try std.testing.expectEqualStrings("text/x-makefile", guessFromName("Makefile").?);
    const f = classify("movie.mkv");
    try std.testing.expect(f.video and f.media);
    try std.testing.expect(classify("x.tar.gz").container);
    try std.testing.expect(classify("README").document);
    try std.testing.expectEqualStrings("image/png", sniff("\x89PNG\r\n\x1a\nxxxx"));
    try std.testing.expectEqualStrings("text/x-python", sniff("#!/usr/bin/env python3\nprint(1)\n"));
    try std.testing.expectEqualStrings("application/octet-stream", sniff("\x00\x01\x02\x03"));
}
