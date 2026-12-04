///|
/// Blackbox tests for the public pm3 API.
/// Run `moon test` to execute and `moon test --update` to refresh snapshots.

///|
test "parse_size handles units" {
  assert_eq(@pm3.parse_size("10M"), Some(10L * 1024L * 1024L))
  assert_eq(@pm3.parse_size("1G"), Some(1024L * 1024L * 1024L))
  assert_eq(@pm3.parse_size("512K"), Some(512L * 1024L))
  assert_eq(@pm3.parse_size("1024"), Some(1024L))
  assert_eq(@pm3.parse_size("1.5M"), Some(1572864L))
  assert_eq(@pm3.parse_size("  2 gb "), Some(2L * 1024L * 1024L * 1024L))
  assert_eq(@pm3.parse_size("0"), Some(0L))
}

///|
test "parse_size rejects garbage" {
  assert_eq(@pm3.parse_size(""), None)
  assert_eq(@pm3.parse_size("M"), None)
  assert_eq(@pm3.parse_size("abc"), None)
  assert_eq(@pm3.parse_size("10X"), None)
  assert_eq(@pm3.parse_size("1.2.3M"), None)
}

///|
test "parse_size_or falls back" {
  assert_eq(@pm3.parse_size_or("", 42L), 42L)
  assert_eq(@pm3.parse_size_or("bad", 42L), 42L)
  assert_eq(@pm3.parse_size_or("1K", 42L), 1024L)
}

///|
test "format_size" {
  assert_eq(@pm3.format_size(512L), "512 B")
  assert_eq(@pm3.format_size(1024L), "1.00 KB")
  assert_eq(@pm3.format_size(1536L), "1.50 KB")
  assert_eq(@pm3.format_size(10L * 1024L * 1024L), "10.00 MB")
}

///|
test "format_timestamp" {
  // 2021-01-01T00:00:00Z
  assert_eq(
    @pm3.format_timestamp(1609459200L, 0, "YYYY-MM-DD_HH-mm-ss"),
    "2021-01-01_00-00-00",
  )
  // 2021-01-01 was a Friday.
  assert_eq(@pm3.weekday_from_days(18628), 5)
  // Offset is applied before formatting.
  assert_eq(@pm3.format_timestamp(1609459200L, 3600, "HH"), "01")
  // Named days and months plus the GMT offset, the shape the daemon's
  // startup banner uses; `[GMT]` is dayjs's literal escape.
  assert_eq(
    @pm3.format_timestamp(1609459200L, 0, "ddd MMM DD YYYY HH:mm:ss [GMT]ZZ"),
    "Fri Jan 01 2021 00:00:00 GMT+0000",
  )
  assert_eq(
    @pm3.format_timestamp(1609459200L, -18000, "ddd MMM DD HH:mm ZZ"),
    "Thu Dec 31 19:00 -0500",
  )
  assert_eq(@pm3.format_timestamp(1609459200L, 19800, "Z"), "+05:30")
}

///|
test "next_cron_fire basic schedules" {
  // Daily at midnight, from 2021-01-01T00:00:00Z.
  let daily = @pm3.parse_cron("0 0 * * *").unwrap()
  assert_eq(@pm3.next_cron_fire(daily, 1609459200L, 0), Some(1609545600L))
  // Yearly on Jan 1st.
  let yearly = @pm3.parse_cron("@yearly").unwrap()
  assert_eq(@pm3.next_cron_fire(yearly, 1609459200L, 0), Some(1640995200L))
  // Every 15 minutes.
  let quarter = @pm3.parse_cron("*/15 * * * *").unwrap()
  assert_eq(@pm3.next_cron_fire(quarter, 1609459200L, 0), Some(1609460100L))
  // 02:30 every day.
  let at_230 = @pm3.parse_cron("30 2 * * *").unwrap()
  assert_eq(@pm3.next_cron_fire(at_230, 1609459200L, 0), Some(1609468200L))
}

///|
test "next_cron_fire with seconds" {
  let every_ten = @pm3.parse_cron("*/10 * * * * *").unwrap()
  assert_eq(@pm3.next_cron_fire(every_ten, 1609459205L, 0), Some(1609459210L))
  assert_eq(@pm3.next_cron_fire(every_ten, 1609459210L, 0), Some(1609459220L))
}

///|
test "cron rejects impossible and malformed schedules" {
  assert_eq(@pm3.parse_cron("not a cron"), None)
  assert_eq(@pm3.parse_cron("0 0 * *"), None)
  let feb31 = @pm3.parse_cron("0 0 31 2 *").unwrap()
  assert_eq(@pm3.next_cron_fire(feb31, 1609459200L, 0), None)
}

///|
test "civil date round trip" {
  assert_eq(@pm3.days_from_civil(2021, 1, 1), 18628)
  assert_eq(@pm3.civil_from_days(18628), (2021, 1, 1))
  assert_eq(@pm3.civil_from_days(0), (1970, 1, 1))
}

///|
test "rotated_path" {
  assert_eq(
    @pm3.rotated_path("/var/log/api-out.log", "2021-01-01_00-00-00", false),
    "/var/log/api-out__2021-01-01_00-00-00.log",
  )
  assert_eq(
    @pm3.rotated_path("/var/log/api-out.log", "2021-01-01_00-00-00", true),
    "/var/log/api-out__2021-01-01_00-00-00.log.gz",
  )
}

///|
test "parse_rotated_stamp is exact" {
  let log = "/var/log/api-out.log"
  assert_eq(
    @pm3.parse_rotated_stamp(log, "api-out__2021-01-01_00-00-00.log"),
    Some("2021-01-01_00-00-00"),
  )
  assert_eq(
    @pm3.parse_rotated_stamp(log, "api-out__2021-01-01_00-00-00.log.gz"),
    Some("2021-01-01_00-00-00"),
  )
  // The original indexOf()-based check would wrongly match these.
  assert_eq(@pm3.parse_rotated_stamp(log, "api-out-backup.log"), None)
  assert_eq(@pm3.parse_rotated_stamp(log, "other-api-out__x.log"), None)
  assert_eq(@pm3.parse_rotated_stamp(log, "api-out__x.txt"), None)
}

///|
/// The daemon's own log joins the rotation scheme with its own base name, so
/// the same sizing and retention rules cover `pm3.log`.
test "daemon log rotates under the same naming" {
  let path = @pm3.pm3_daemon_log_path()
  assert_eq(
    @pm3.rotated_path(path, "2026-01-01_00-00-00", false),
    @pm3.path_join(@pm3.pm3_home(), "pm3__2026-01-01_00-00-00.log"),
  )
  assert_eq(
    @pm3.rotated_path(path, "2026-01-01_00-00-00", true),
    @pm3.path_join(@pm3.pm3_home(), "pm3__2026-01-01_00-00-00.log.gz"),
  )
  assert_eq(
    @pm3.parse_rotated_stamp(path, "pm3__2026-01-01_00-00-00.log"),
    Some("2026-01-01_00-00-00"),
  )
  assert_eq(@pm3.parse_rotated_stamp(path, "pm3.log"), None)
  assert_eq(@pm3.parse_rotated_stamp(path, "pm3-other.log"), None)
  assert_true(@pm3.is_daemon_log_path(path))
  assert_false(
    @pm3.is_daemon_log_path(@pm3.path_join(@pm3.pm3_log_dir(), "web-out.log")),
  )
}

///|
test "rotation_due respects limits" {
  let config = @pm3.default_logrotate_config()
  ignore(config.set_field("max_size", "1K"))
  assert_true(@pm3.rotation_due(2048L, config))
  assert_false(@pm3.rotation_due(512L, config))
  assert_false(@pm3.rotation_due(0L, config))
  ignore(config.set_field("min_size", "4K"))
  assert_false(@pm3.rotation_due(2048L, config))
  ignore(config.set_field("max_size", "0"))
  assert_false(@pm3.rotation_due(999999L, config))
}

///|
test "select_for_deletion keeps newest and prunes by age" {
  let now = 1_000_000_000L * 1_000_000_000L
  let day = 86400L * 1_000_000_000L
  let files : Array[@pm3.RotatedFile] = [
    { name: "a", mtime: now - 3L * day, },
    { name: "b", mtime: now - 1L * day, },
    { name: "c", mtime: now - 2L * day, },
  ]
  // Keep two newest: c and b survive, a is deleted.
  assert_eq(@pm3.select_for_deletion(files, 2, 0, now), ["a"])
  // Age cap of one day also removes the three-day-old file.
  assert_eq(@pm3.select_for_deletion(files, 3, 2, now), ["a"])
}

///|
/// Sub-second modification times must order newer files first. Whole-second
/// precision used to collapse a whole burst of rotations onto one timestamp,
/// letting retention delete the newest file of the burst.
test "select_for_deletion orders by sub-second mtime" {
  let base = 1_000_000_000L * 1_000_000_000L
  let files : Array[@pm3.RotatedFile] = [
    { name: "oldest", mtime: base + 1_000_000L, },
    { name: "newest", mtime: base + 9_000_000L, },
    { name: "middle", mtime: base + 5_000_000L, },
  ]
  assert_eq(@pm3.select_for_deletion(files, 1, 0, base + 9_000_000L), [
    "middle", "oldest",
  ])
}

///|
test "logrotate set_field validates" {
  let config = @pm3.default_logrotate_config()
  assert_true(config.set_field("max_size", "2M") is Ok(_))
  assert_eq(config.max_size, 2L * 1024L * 1024L)
  assert_true(config.set_field("retain", "7") is Ok(_))
  assert_eq(config.retain, 7)
  assert_true(config.set_field("compress", "true") is Ok(_))
  assert_true(config.compress)
  assert_true(config.set_field("retain", "-1") is Err(_))
  assert_true(config.set_field("compression_level", "12") is Err(_))
  assert_true(config.set_field("rotate_interval", "nope") is Err(_))
  assert_true(config.set_field("nope", "1") is Err(_))
  // pm2-logrotate's camelCase spellings are accepted as aliases.
  assert_true(config.set_field("dateFormat", "YYYY-MM") is Ok(_))
  assert_eq(config.date_format, "YYYY-MM")
  assert_true(config.set_field("workerInterval", "45") is Ok(_))
  assert_eq(config.worker_interval, 45)
  assert_true(config.set_field("rotateInterval", "0 4 * * *") is Ok(_))
  assert_eq(config.rotate_interval, "0 4 * * *")
  assert_true(config.set_field("rotateModule", "false") is Ok(_))
  assert_false(config.rotate_module)
  assert_true(config.set_field("TZ", "UTC+8") is Ok(_))
  assert_eq(config.tz, "UTC+8")
}

///|
test "cron day-of-week names" {
  let mondays = @pm3.parse_cron("0 0 * * MON").unwrap()
  // From Friday 2021-01-01, next Monday is 2021-01-04.
  assert_eq(@pm3.next_cron_fire(mondays, 1609459200L, 0), Some(1609718400L))
}

///|
test "text helpers" {
  assert_eq(@pm3.pad_right("ab", 5, '.'), "ab...")
  assert_eq(@pm3.pad_right("abcdef", 3, '.'), "abcdef")
  assert_eq(@pm3.pad_left_text("ab", 5, '0'), "000ab")
  assert_eq(@pm3.truncate_text("abcdefgh", 6), "abc...")
  assert_eq(@pm3.truncate_text("abc", 6), "abc")
  assert_eq(@pm3.truncate_text("abcdefgh", 3), "abc")
}

///|
test "format_duration" {
  assert_eq(@pm3.format_duration(0L), "-")
  assert_eq(@pm3.format_duration(5_000L), "5s")
  assert_eq(@pm3.format_duration(90_000L), "1m")
  assert_eq(@pm3.format_duration(3_600_000L), "1h0m")
  assert_eq(@pm3.format_duration(90_000_000L), "1d1h")
}

///|
test "format_uptime_pm2" {
  // Below a minute: plain seconds.
  assert_eq(@pm3.format_uptime_pm2(0L), "0s")
  assert_eq(@pm3.format_uptime_pm2(59_000L), "59s")
  // The largest unit is only used once it would be used more than once,
  // which is what PM2's `timeSince` does: 60s..119m stay in the unit below.
  assert_eq(@pm3.format_uptime_pm2(60_000L), "60s")
  assert_eq(@pm3.format_uptime_pm2(119_000L), "119s")
  assert_eq(@pm3.format_uptime_pm2(120_000L), "2m")
  assert_eq(@pm3.format_uptime_pm2(3_599_000L), "59m")
  assert_eq(@pm3.format_uptime_pm2(3_600_000L), "60m")
  assert_eq(@pm3.format_uptime_pm2(7_199_000L), "119m")
  assert_eq(@pm3.format_uptime_pm2(7_200_000L), "2h")
  assert_eq(@pm3.format_uptime_pm2(172_800_000L), "2D")
  assert_eq(@pm3.format_uptime_pm2(5_184_000_000L), "2M")
  assert_eq(@pm3.format_uptime_pm2(63_072_000_000L), "2Y")
}

///|
test "parse_bool_value and parse_non_negative_int" {
  assert_eq(@pm3.parse_bool_value("TRUE"), Some(true))
  assert_eq(@pm3.parse_bool_value("0"), Some(false))
  assert_eq(@pm3.parse_bool_value("yes"), Some(true))
  assert_eq(@pm3.parse_bool_value("maybe"), None)
  assert_eq(@pm3.parse_non_negative_int(" 42 "), Some(42))
  assert_eq(@pm3.parse_non_negative_int("-1"), None)
  assert_eq(@pm3.parse_non_negative_int("4x"), None)
}

///|
test "cron month and weekday names" {
  // JAN is month 1, not 0.
  let jan_first = @pm3.parse_cron("0 0 1 JAN *").unwrap()
  assert_eq(@pm3.next_cron_fire(jan_first, 1609459200L, 0), Some(1640995200L))
  // DEC is month 12.
  let dec = @pm3.parse_cron("0 0 25 DEC *").unwrap()
  assert_eq(@pm3.next_cron_fire(dec, 1609459200L, 0), Some(1640390400L))
}

///|
test "render_box draws PM2's borders" {
  let table = @pm3.render_box(Some(["id", "name"]), [
    ["0", "worker"],
    ["1", "digest"],
  ])
  assert_eq(
    table,
    "┌────┬────────┐\n" +
    "│ id │ name   │\n" +
    "├────┼────────┤\n" +
    "│ 0  │ worker │\n" +
    "│ 1  │ digest │\n" +
    "└────┴────────┘\n",
  )
}

///|
test "render_box without a header is the shape `pm3 show` prints" {
  let table = @pm3.render_box(None, [["status", "online"], ["name", "worker"]])
  assert_eq(
    table,
    "┌────────┬────────┐\n" +
    "│ status │ online │\n" +
    "│ name   │ worker │\n" +
    "└────────┴────────┘\n",
  )
}

///|
test "render_box pads short rows and survives empty input" {
  // A row with fewer cells than there are columns is padded, not shifted.
  let ragged = @pm3.render_box(Some(["a", "b", "c"]), [["1"], ["1", "2"]])
  assert_eq(
    ragged,
    "┌───┬───┬───┐\n" +
    "│ a │ b │ c │\n" +
    "├───┼───┼───┤\n" +
    "│ 1 │   │   │\n" +
    "│ 1 │ 2 │   │\n" +
    "└───┴───┴───┘\n",
  )
  assert_eq(@pm3.render_box(None, []), "")
  assert_eq(@pm3.render_box(Some([]), []), "")
  // A single column still gets both vertical borders.
  assert_eq(
    @pm3.render_box(Some(["x"]), [["1"]]),
    "┌───┐\n│ x │\n├───┤\n│ 1 │\n└───┘\n",
  )
}

///|
test "format_cpu_percent matches PM2's Math.round(cpu * 10) / 10" {
  // Every expectation below is what node prints for
  // `Math.round(v * 10) / 10 + '%'`, so the two tools report the same number.
  let cases : Array[(Double, String)] = [
    (0.0, "0%"),
    (0.04, "0%"),
    (0.05, "0.1%"),
    (0.44, "0.4%"),
    (0.45, "0.5%"),
    (1.0, "1%"),
    (12.34, "12.3%"),
    (12.35, "12.4%"),
    (85.44, "85.4%"),
    (85.45, "85.5%"),
    (99.94, "99.9%"),
    (99.95, "100%"),
    (100.0, "100%"),
    (1234.5, "1234.5%"),
  ]
  for case in cases {
    let (value, expected) = case
    assert_eq(@pm3.format_cpu_percent(value), expected)
  }
}

///|
test "format_size_pm2 matches PM2's bytesToSize(bytes, 1)" {
  // Expectations are node's `bytesToSize(b, 1)`, minus the trailing space PM2
  // appends. Note that 1048575 stays in `kb`: PM2 picks the unit by comparing
  // against the next threshold, so it prints `1024.0kb` rather than `1.0mb`.
  let cases : Array[(Int64, String)] = [
    (0L, "0b"),
    (1L, "1b"),
    (512L, "512b"),
    (1023L, "1023b"),
    (1024L, "1.0kb"),
    (1025L, "1.0kb"),
    (1536L, "1.5kb"),
    (1048575L, "1024.0kb"),
    (1048576L, "1.0mb"),
    (1572864L, "1.5mb"),
    (10485760L, "10.0mb"),
    (1073741824L, "1.0gb"),
    (1610612736L, "1.5gb"),
    (1099511627776L, "1.0tb"),
    (-5L, "-5b"),
  ]
  for case in cases {
    let (value, expected) = case
    assert_eq(@pm3.format_size_pm2(value), expected)
  }
  assert_eq(@pm3.format_size_pm2(1536L, precision=0), "2kb")
}

///|
test "split_shell_words splits interpreter arguments like PM2" {
  assert_eq(@pm3.split_shell_words(""), [])
  assert_eq(@pm3.split_shell_words("   "), [])
  assert_eq(
    @pm3.split_shell_words("--trace-warnings --max-old-space-size=4096"),
    ["--trace-warnings", "--max-old-space-size=4096"],
  )
  // Quotes group a run of spaces into one argument, and are not kept.
  assert_eq(@pm3.split_shell_words("--require \"lib/setup file.js\" -x"), [
    "--require", "lib/setup file.js", "-x",
  ])
  assert_eq(@pm3.split_shell_words("'one two'"), ["one two"])
  assert_eq(@pm3.split_shell_words("--title=\"my app\""), ["--title=my app"])
  // Tabs and newlines separate like spaces.
  assert_eq(@pm3.split_shell_words("a\tb\nc"), ["a", "b", "c"])
}

///|
test "script_extension follows node's path.extname" {
  assert_eq(@pm3.script_extension("app.js"), ".js")
  assert_eq(@pm3.script_extension("/srv/app/worker.py"), ".py")
  assert_eq(@pm3.script_extension("archive.tar.gz"), ".gz")
  // A leading dot is part of the name, not an extension.
  assert_eq(@pm3.script_extension(".bashrc"), "")
  assert_eq(@pm3.script_extension("/srv/.hidden"), "")
  assert_eq(@pm3.script_extension("Makefile"), "")
  assert_eq(@pm3.script_extension("dir/"), "")
  assert_eq(@pm3.script_extension("file."), ".")
}

///|
test "interpreter_for_extension is PM2's interpreter.json" {
  assert_eq(@pm3.interpreter_for_extension(".sh"), Some("bash"))
  assert_eq(@pm3.interpreter_for_extension(".py"), Some("python"))
  assert_eq(@pm3.interpreter_for_extension(".rb"), Some("ruby"))
  assert_eq(@pm3.interpreter_for_extension(".php"), Some("php"))
  assert_eq(@pm3.interpreter_for_extension(".pl"), Some("perl"))
  assert_eq(@pm3.interpreter_for_extension(".js"), Some("node"))
  assert_eq(@pm3.interpreter_for_extension(".coffee"), Some("coffee"))
  assert_eq(@pm3.interpreter_for_extension(".ls"), Some("lsc"))
  assert_eq(@pm3.interpreter_for_extension(".ts"), Some("bun"))
  assert_eq(@pm3.interpreter_for_extension(".tsx"), Some("bun"))
  assert_eq(@pm3.interpreter_for_extension(".txt"), None)
  assert_eq(@pm3.interpreter_for_extension(""), None)
}

///|
test "is_binary_content follows isbinaryfile's rule" {
  assert_false(@pm3.is_binary_content(b""))
  assert_false(@pm3.is_binary_content(b"#!/bin/sh\necho hi\n"))
  // UTF-8 text, with or without a BOM, is text.
  assert_false(@pm3.is_binary_content(b"h\xc3\xa9llo w\xc3\xb6rld"))
  assert_false(@pm3.is_binary_content(b"\xef\xbb\xbfhello"))
  // A NUL byte is a decision, not a ratio.
  assert_true(@pm3.is_binary_content(b"abc\x00def"))
  // An ELF header.
  assert_true(@pm3.is_binary_content(b"\x7fELF\x02\x01\x01\x00"))
  // More than 10% of the sample being non-text decides, too.
  let mostly_text = b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\x01"
  assert_false(@pm3.is_binary_content(mostly_text))
  let mostly_bytes : Bytes = b"\x01".repeat(40)
  assert_true(@pm3.is_binary_content(mostly_bytes))
}

///|
test "is_python_interpreter sees through paths" {
  assert_true(@pm3.is_python_interpreter("python"))
  assert_true(@pm3.is_python_interpreter("python3"))
  assert_true(@pm3.is_python_interpreter("/usr/bin/python3.11"))
  assert_false(@pm3.is_python_interpreter("node"))
  assert_false(@pm3.is_python_interpreter(""))
}

///|
test "visible_width does not count ANSI escapes" {
  assert_eq(@pm3.visible_width("abc"), 3)
  assert_eq(@pm3.visible_width(""), 0)
  assert_eq(@pm3.visible_width("\u{1b}[1m\u{1b}[36mabc\u{1b}[39m\u{1b}[22m"), 3)
  assert_eq(@pm3.visible_width("a\u{1b}[90m│\u{1b}[39mb"), 3)
}

///|
test "pad_visible pads on visible width" {
  assert_eq(@pm3.pad_visible("ab", 4, ' '), "ab  ")
  assert_eq(@pm3.pad_visible("abcd", 2, ' '), "abcd")
  let colored = "\u{1b}[32mab\u{1b}[39m"
  assert_eq(@pm3.pad_visible(colored, 4, ' '), colored + "  ")
}

///|
test "styles emit PM2's escape sequences" {
  let before = @pm3.colors_enabled()
  @pm3.set_colors_enabled(true)
  assert_eq(@pm3.bold_cyan("id"), "\u{1b}[1m\u{1b}[36mid\u{1b}[39m\u{1b}[22m")
  assert_eq(
    @pm3.green_bold("online"),
    "\u{1b}[1m\u{1b}[32monline\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.red_bold("errored"),
    "\u{1b}[1m\u{1b}[31merrored\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.blue_bold("launching"),
    "\u{1b}[1m\u{1b}[34mlaunching\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.yellow_bold("restarting"),
    "\u{1b}[1m\u{1b}[33mrestarting\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.bold_gray("[TAILING]"),
    "\u{1b}[1m\u{1b}[90m[TAILING]\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.bold_inverse(" Describing process "),
    "\u{1b}[1m\u{1b}[7m Describing process \u{1b}[27m\u{1b}[22m",
  )
  assert_eq(@pm3.style_gray("│"), "\u{1b}[90m│\u{1b}[39m")
  assert_eq(@pm3.style_green("out"), "\u{1b}[32mout\u{1b}[39m")
  assert_eq(@pm3.style_red("err"), "\u{1b}[31merr\u{1b}[39m")
  assert_eq(@pm3.style_blue("PM3"), "\u{1b}[34mPM3\u{1b}[39m")
  // Turning colours off leaves the text alone.
  @pm3.set_colors_enabled(false)
  assert_eq(@pm3.bold_cyan("id"), "id")
  assert_eq(@pm3.style_gray("│"), "│")
  assert_eq(@pm3.bold_gray("[TAILING]"), "[TAILING]")
  @pm3.set_colors_enabled(before)
}

///|
test "colorized_metric follows PM2's thresholds" {
  let before = @pm3.colors_enabled()
  @pm3.set_colors_enabled(true)
  // `value == 0` is PM2's plain branch, whatever the colour state.
  assert_eq(@pm3.colorized_metric(0.0, 40.0, 70.0, "0%"), "0%")
  // Green below warn.
  assert_eq(
    @pm3.colorized_metric(12.5, 40.0, 70.0, "12.5%"),
    "\u{1b}[32m12.5%\u{1b}[39m",
  )
  // Bold yellow from warn through alert, bold red above.
  assert_eq(
    @pm3.colorized_metric(40.0, 40.0, 70.0, "40%"),
    "\u{1b}[1m\u{1b}[33m40%\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.colorized_metric(70.0, 40.0, 70.0, "70%"),
    "\u{1b}[1m\u{1b}[33m70%\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(
    @pm3.colorized_metric(90.0, 40.0, 70.0, "90%"),
    "\u{1b}[1m\u{1b}[31m90%\u{1b}[39m\u{1b}[22m",
  )
  assert_eq(@pm3.colorized_metric(0.0 / 0.0, 40.0, 70.0, "x"), "N/A")
  @pm3.set_colors_enabled(before)
}

///|
test "render_box colors borders, header and keys the way PM2 does" {
  let before = @pm3.colors_enabled()
  @pm3.set_colors_enabled(true)
  let gray = fn(text : String) { "\u{1b}[90m" + text + "\u{1b}[39m" }
  let head = fn(text : String) {
    "\u{1b}[1m\u{1b}[36m" + text + "\u{1b}[39m\u{1b}[22m"
  }
  assert_eq(
    @pm3.render_box(Some(["id", "name"]), [["0", "worker"]], style=true),
    gray("┌────┬────────┐") +
    "\n" +
    gray("│") +
    head(" id ") +
    gray("│") +
    head(" name   ") +
    gray("│") +
    "\n" +
    gray("├────┼────────┤") +
    "\n" +
    gray("│") +
    " 0  " +
    gray("│") +
    " worker " +
    gray("│") +
    "\n" +
    gray("└────┴────────┘") +
    "\n",
  )
  // The headerless shape colours its key column instead of a header row.
  assert_eq(
    @pm3.render_box(None, [["status", "online"]], style=true),
    gray("┌────────┬────────┐") +
    "\n" +
    gray("│") +
    head(" status ") +
    gray("│") +
    " online " +
    gray("│") +
    "\n" +
    gray("└────────┴────────┘") +
    "\n",
  )
  // With colours off, `style` changes nothing.
  @pm3.set_colors_enabled(false)
  assert_eq(
    @pm3.render_box(Some(["id"]), [["0"]], style=true),
    @pm3.render_box(Some(["id"]), [["0"]]),
  )
  @pm3.set_colors_enabled(before)
}

///|
/// The version column follows PM2: the `version` of the nearest package.json
/// at or above the script, and `N/A` when there is none.
test "find_package_version walks up to package.json" {
  let base = "/tmp/pm3-find-version"
  @fs.create_dir(base) catch {
    _ => ()
  }
  @fs.create_dir(base + "/with") catch {
    _ => ()
  }
  @fs.create_dir(base + "/with/sub") catch {
    _ => ()
  }
  @fs.write_string_to_file(
    base + "/with/package.json",
    "{\"version\": \"1.2.3\"}",
  ) catch {
    _ => ()
  }
  assert_eq(@pm3.find_package_version(base + "/with/app.js", ""), "1.2.3")
  assert_eq(@pm3.find_package_version(base + "/with/sub/app.js", ""), "1.2.3")
  // A relative script is resolved against the app's cwd.
  assert_eq(@pm3.find_package_version("app.js", base + "/with"), "1.2.3")
  // A package.json without a version stops the walk with `N/A`, the way
  // PM2's finder does.
  @fs.create_dir(base + "/nover") catch {
    _ => ()
  }
  @fs.write_string_to_file(base + "/nover/package.json", "{\"name\": \"x\"}") catch {
    _ => ()
  }
  assert_eq(@pm3.find_package_version(base + "/nover/app.js", ""), "N/A")
  // An unparsable package.json is skipped, so a valid one further up wins.
  @fs.create_dir(base + "/broken") catch {
    _ => ()
  }
  @fs.create_dir(base + "/broken/inner") catch {
    _ => ()
  }
  @fs.write_string_to_file(
    base + "/broken/package.json",
    "{\"version\": \"9.9.9\"}",
  ) catch {
    _ => ()
  }
  @fs.write_string_to_file(base + "/broken/inner/package.json", "{not json") catch {
    _ => ()
  }
  assert_eq(
    @pm3.find_package_version(base + "/broken/inner/app.js", ""),
    "9.9.9",
  )
  // Nothing above the script at all.
  @fs.create_dir(base + "/none") catch {
    _ => ()
  }
  assert_eq(@pm3.find_package_version(base + "/none/app.js", ""), "N/A")
}

///|
/// A fresh record carries the namespace, version and user columns of the
/// table.
test "a new app starts in the default namespace" {
  let app = @pm3.App::new("worker", "/srv/worker.js", [])
  assert_eq(app.app_namespace, "default")
  assert_eq(app.version, "N/A")
  assert_true(app.username.length() > 0)
}

///|
/// A process that stopped does not report the memory it held while running:
/// PM2's monitor answers `0` for anything that is not up.
test "mark_exited clears the resource samples" {
  let app = @pm3.App::new("worker", "/srv/worker.js", [])
  app.desired_state = @pm3.status_online
  app.status = @pm3.status_online
  app.pid = 4242
  app.memory = 10L * 1024L * 1024L
  app.cpu = 12.5
  app.pid_start = 1234567L
  app.mark_exited(3)
  assert_eq(app.pid, 0)
  // The pid's identity goes with it: a dead process must never be signalled
  // through a number the kernel may hand to someone else.
  assert_eq(app.pid_start, 0L)
  assert_eq(app.memory, 0L)
  assert_eq(app.cpu, 0.0)
  assert_eq(app.exit_code, 3)
  assert_eq(app.status, "errored")
}

///|
/// `list` and `describe` show the pid of a running process only. A record
/// loaded from a dump keeps its last pid for `resurrect` to clear an orphan,
/// but presenting it as live would be a lie.
test "display_pid hides the pid of a stopped app" {
  let app = @pm3.App::new("worker", "/srv/worker.js", [])
  app.pid = 4242
  app.pid_start = 99L
  app.status = @pm3.status_stopped
  assert_eq(app.display_pid(), 0)
  app.status = @pm3.status_online
  assert_eq(app.display_pid(), 4242)
}

///|
/// PM2's runtime detection (`lib/tools/interpreter.js`): only the last path
/// segment, an optional Windows extension and an optional trailing version
/// are looked at, and the match is anchored on the end of the name.
test "runtime_of recognises node and bun under all their names" {
  for
    name in [
      "node", "/usr/bin/node", "nodejs", "node.exe", "node64.exe", "node@18", "node18",
      "node-v20.1.0", "C:\\nvm\\v18.0.0\\node.exe",
    ] {
    assert_eq(@pm3.runtime_of(name), Some("node"))
  }
  for name in ["bun", "/home/ubuntu/.bun/bin/bun", "bun.exe", "bun-1.1"] {
    assert_eq(@pm3.runtime_of(name), Some("bun"))
  }
  // The letters alone do not make a runtime (#5990).
  for name in ["bundle", "bunx", "/home/ubuntu/.venvs/bin/python", "python", ""] {
    assert_eq(@pm3.runtime_of(name), None)
  }
}

///|
/// Type stripping, on PM2's schedule: `--experimental-strip-types` from
/// 22.6, on by default from 22.18 in the 22 line and from 23.6.
test "type_strip_support follows node's own schedule" {
  assert_eq(@pm3.type_strip_support("v22.5.1"), @pm3.TsSupport::Unsupported)
  assert_eq(@pm3.type_strip_support("v22.6.0"), @pm3.TsSupport::Flag)
  assert_eq(@pm3.type_strip_support("v22.17.9"), @pm3.TsSupport::Flag)
  assert_eq(@pm3.type_strip_support("v22.18.0"), @pm3.TsSupport::Native)
  assert_eq(@pm3.type_strip_support("v23.5.0"), @pm3.TsSupport::Flag)
  assert_eq(@pm3.type_strip_support("v23.6.0"), @pm3.TsSupport::Native)
  assert_eq(@pm3.type_strip_support("24.1.0"), @pm3.TsSupport::Native)
  assert_eq(@pm3.type_strip_support("v22"), @pm3.TsSupport::Unsupported)
  assert_eq(@pm3.type_strip_support(""), @pm3.TsSupport::Unsupported)
  assert_eq(@pm3.type_strip_support("nonsense"), @pm3.TsSupport::Unsupported)
}

///|
/// A log path that names the null device is thrown away, not opened: the
/// rotation would otherwise rename `/dev/null` and leave a regular file there.
test "is_discard_log_path knows the null device" {
  assert_true(@pm3.is_discard_log_path("/dev/null"))
  assert_true(@pm3.is_discard_log_path(" /dev/NULL "))
  assert_true(@pm3.is_discard_log_path(""))
  assert_false(@pm3.is_discard_log_path("/var/log/app-out.log"))
  assert_false(@pm3.is_discard_log_path("/dev/null2"))
}

///|
/// The version is written down in three places: `moon.mod` (what the
/// registry and `moon publish` see), `version.mbt` (what the binary and the
/// daemon report) and `npmjs/package.json` (what npm installs). MoonBit
/// cannot read `moon.mod` at compile time, so a release has to update all
/// three by hand — and forgetting one ships a binary that claims to be the
/// previous release. This test is the reminder that fails loudly instead.
test "the release version is the same in moon.mod, version.mbt and package.json" {
  let from_mod = read_first_version("moon.mod") catch {
    _ => abort("cannot read moon.mod")
  }
  let from_pkg = read_first_version("npmjs/package.json") catch {
    _ => abort("cannot read npmjs/package.json")
  }
  assert_eq(from_mod, @pm3.pm3_version)
  assert_eq(from_pkg, @pm3.pm3_version)
}

///|
/// The `"version": "x.y.z"` of a JSON file, or the `version = "x.y.z"` of a
/// `moon.mod`, whichever the text contains.
fn read_first_version(path : String) -> String raise {
  let text = @fs.read_file_to_string(path)
  let needle = if path.has_suffix(".json") {
    "\"version\": \""
  } else {
    "version = \""
  }
  match text.find(needle) {
    None => fail("no version in \{path}")
    Some(index) => {
      let start = index + needle.length()
      let rest = text.clamped_view(start~)
      match rest.find("\"") {
        None => fail("unterminated version in \{path}")
        Some(end) => rest.exact_view(start=0, end~).to_owned()
      }
    }
  }
}

///|
/// A name is not only a label: `default_log_path` builds a path out of it.
///
/// `--name ../../../tmp/x` had pm3 create `/tmp/x-out.log` — outside
/// `PM3_HOME/logs`, as the daemon's user, truncatable by `pm3 flush`. PM2
/// shipped two advisories for this shape once a name reached a path
/// (GHSA-wg6h-79r6-hmj7, GHSA-47x5-53jc-g6m5).
test "a name cannot walk out of the log directory" {
  assert_eq(@pm3.app_name_problem("s1"), None)
  assert_eq(@pm3.app_name_problem("my-api.v2"), None)
  assert_eq(@pm3.app_name_problem("a b"), None)
  assert_eq(@pm3.app_name_problem("-x"), None)
  assert_true(@pm3.app_name_problem("") is Some(_))
  assert_true(@pm3.app_name_problem(".") is Some(_))
  assert_true(@pm3.app_name_problem("..") is Some(_))
  assert_true(@pm3.app_name_problem("a/b") is Some(_))
  assert_true(@pm3.app_name_problem("../../../tmp/x") is Some(_))
  assert_true(@pm3.app_name_problem("/abs") is Some(_))
  assert_true(@pm3.app_name_problem("a\\b") is Some(_))
  assert_true(@pm3.app_name_problem("a\nb") is Some(_))
  assert_true(@pm3.app_name_problem("a\u{7f}") is Some(_))
  assert_true(@pm3.app_name_problem("x".repeat(65)) is Some(_))
  // The boundary is 64, not 63.
  assert_eq(@pm3.app_name_problem("x".repeat(64)), None)
  // Whatever a name contains, the path stays under the log directory.
  for name in ["a", "a.b", "a_-1", "x".repeat(64)] {
    assert_eq(@pm3.app_name_problem(name), None)
    let path = @pm3.default_log_path(name, "out")
    assert_true(path.has_prefix(@pm3.pm3_log_dir()))
    // No component of the built path can climb out of it.
    assert_false(path.contains("/../"))
  }
}

///|
/// A name that was just rejected is printed back, so it must not carry a
/// control character into the terminal: `\r` would rewrite the line that says
/// what went wrong.
test "a rejected name is echoed without control characters" {
  assert_eq(@pm3.display_name("ok"), "ok")
  assert_eq(@pm3.display_name("a\rb"), "a?b")
  assert_eq(@pm3.display_name("a\nb"), "a?b")
  assert_eq(@pm3.display_name("a\u{7f}b"), "a?b")
  assert_eq(@pm3.display_name("../../../x"), "../../../x")
  // Multi-byte UTF-8 is left alone; only ASCII control bytes are replaced.
  assert_eq(@pm3.display_name("héllo"), "héllo")
}

///|
test "a number too large for an id is rejected, not wrapped" {
  assert_eq(@pm3.parse_non_negative_int("0"), Some(0))
  assert_eq(@pm3.parse_non_negative_int("2147483647"), Some(2147483647))
  // One past Int32::max must not wrap into a usable id.
  assert_eq(@pm3.parse_non_negative_int("2147483648"), None)
  assert_eq(@pm3.parse_non_negative_int("4294967297"), None)
  assert_eq(@pm3.parse_non_negative_int("99999999999999999999"), None)
}

///|
/// Sizes come from command lines and config files, so a value too large for
/// `Int64` must be refused rather than wrapped into a threshold nothing reaches.
test "parse_size refuses what Int64 cannot hold" {
  assert_eq(@pm3.parse_size("10mb"), Some(10485760L))
  assert_eq(@pm3.parse_size("1gb"), Some(1073741824L))
  assert_eq(@pm3.parse_size("-1mb"), None)
  assert_eq(@pm3.parse_size("10xb"), None)
  // 2^63 bytes; one past what the field can hold.
  assert_eq(@pm3.parse_size("9223372036854775808"), None)
  assert_eq(@pm3.parse_size("99999999tb"), None)
  // 8000 TB is just under 2^63 and still parses; anything at or past 2^63 is
  // refused rather than saturated, so a typo cannot read as "never rotate".
  assert_eq(
    @pm3.parse_size("8000tb"),
    Some(8000L * 1024L * 1024L * 1024L * 1024L),
  )
  assert_eq(@pm3.parse_size("8388608tb"), None)
}

///|
/// The token is the thing standing between a local user and a root daemon that
/// spawns processes, so its comparison must not leak where the strings differ.
test "a token is compared whole, and never matches empty" {
  assert_true(@pm3.token_matches("abc123", "abc123"))
  assert_false(@pm3.token_matches("abc123", "abc124"))
  assert_false(@pm3.token_matches("abc123", "abc12"))
  assert_false(@pm3.token_matches("abc123", "abc1234"))
  assert_false(@pm3.token_matches("abc123", ""))
  // A daemon with no token must refuse, not accept everything.
  assert_false(@pm3.token_matches("", ""))
  assert_false(@pm3.token_matches("", "whatever"))
  // A longer `given` is refused by the length check, not walked byte by byte:
  // the request line is capped at 8 MiB, and comparing all of it per connection
  // is CPU a local process would get to spend for the price of one write.
  assert_false(@pm3.token_matches("abc123", "abc123" + "x".repeat(4096)))
}

///|
/// The token is hex so it survives being written to a file and read back by a
/// shell or a `pm3 logs` on the same line.
test "a 32-byte token is 64 bytes of lowercase hex" {
  let bytes : Bytes = b"0123456789abcdef0123456789abcdef"
  assert_eq(
    @pm3.hex_encode(bytes),
    "3031323334353637383961626364656630313233343536373839616263646566",
  )
  assert_eq(@pm3.hex_encode(b""), "")
  let all : Bytes = b"\x00\x0f\x10\xff"
  assert_eq(@pm3.hex_encode(all), "000f10ff")
}

///|
/// A record from a newer pm3 is read for the fields we know and counted for the
/// ones we do not.
///
/// The known set comes from a default record rather than a list kept in sync by
/// hand, so adding a field to `App` needs no change here and a field removed from
/// `App` stops counting as known on its own.
test "unknown fields are the ones a default record does not have" {
  // Nothing to report about a record this build wrote itself.
  assert_eq(
    @pm3.unknown_app_fields(
      @json.to_json(@pm3.App::new("s1", "/bin/sleep", [])),
    ).length(),
    0,
  )
  // Names this build knows are not reported; a newer build's are.
  let partial = @json.parse(
    "{\"name\":\"s1\",\"script\":\"/bin/sleep\",\"future_field\":\"keep\",\"future_flag\":true}",
  ) catch {
    _ => abort("cannot parse the record")
  }
  let unknown = @pm3.unknown_app_fields(partial)
  // `sort()` alone is shortlex (`future_flag` is shorter), so the
  // expectation below would be order-dependent in a way that reads as a typo.
  unknown.sort_by((a, b) => a.lexical_compare(b))
  assert_eq(unknown, ["future_field", "future_flag"])
  // Not a record at all: nothing to say about it, and no exception.
  assert_eq(@pm3.unknown_app_fields(Json::null()).length(), 0)
  assert_eq(@pm3.unknown_app_fields(Json::string("nope")).length(), 0)
}

///|
/// One line names every unknown field across a dump, deduplicated and sorted.
///
/// Alphabetically, not shortlex: `["aa", "b"]` must read as `aa, b`. The default
/// `Compare for String` is shortlex, so `sort()` here would need a case that has
/// both a short name and a long one to catch the difference — this test has one,
/// and the pair is ordered wrong in a way a reader would notice.
///
/// The reason is the report: a dump where ten apps all carry `future_field` is one
/// thing to fix, and a line per app would bury it.
test "unknown fields across a dump are deduplicated and sorted" {
  let make = (name : String, extra : String) => {
    let text = "{\"name\":\"" +
      name +
      "\",\"script\":\"/bin/sleep\",\"" +
      extra +
      "\":true}"
    @json.parse(text) catch {
      _ => abort("cannot parse the record")
    }
  }
  let dump = @json.to_json([
    make("a", "zeta"),
    make("b", "alpha"),
    make("c", "zeta"),
  ])
  assert_eq(@pm3.unknown_app_fields_in_list(dump), ["alpha", "zeta"])
  // A dump this build wrote in full says nothing.
  let clean = @json.to_json([
    @json.to_json(@pm3.App::new("a", "/bin/sleep", [])),
    @json.to_json(@pm3.App::new("b", "/bin/sleep", [])),
  ])
  assert_eq(@pm3.unknown_app_fields_in_list(clean).length(), 0)
  // Not a list: nothing to say, no exception.
  assert_eq(
    @pm3.unknown_app_fields_in_list(
      @json.to_json(@pm3.App::new("a", "/bin/sleep", [])),
    ).length(),
    0,
  )
}

///|
/// A record from a newer pm3 keeps its unknown fields when this build saves.
///
/// The raw record is the base and only the names this build owns are overwritten,
/// so a field a newer pm3 added survives a load and a save instead of being
/// dropped — a user who upgrades, rolls back and runs any command that saves still
/// has the newer build's settings when they upgrade again.
test "merging a record keeps fields it does not know and replaces ones it does" {
  let raw = @json.parse(
    "{\"name\":\"s1\",\"script\":\"/bin/sleep\",\"future_field\":{\"keep\":\"me\"},\"env\":{\"A\":\"old\"}}",
  ) catch {
    _ => abort("cannot parse the record")
  }
  let app = @pm3.App::new("s1", "/bin/sleep", [])
  app.env.set("A", "new")
  app.env.set("B", "added")
  app.restarts = 3
  let merged = @pm3.merge_app_into(app, raw)
  match merged {
    Json::Object(members) => {
      // The unknown field is still there, with the value the newer build gave it.
      assert_true(members.contains("future_field"))
      // A known field takes the current value, not the loaded one: preserving the
      // record is not the same as never writing to it.
      assert_true(members.contains("restarts"))
      let env = match members.get("env") {
        Some(Json::Object(env)) => env
        _ => abort("env is not an object after the merge")
      }
      assert_eq(env.get("A"), Some(Json::string("new")))
      assert_eq(env.get("B"), Some(Json::string("added")))
    }
    _ => abort("merge did not return an object")
  }
  // A record that is not an object is not a base worth keeping.
  let not_a_record = @json.parse("\"nope\"") catch {
    _ => abort("cannot parse the record")
  }
  match @pm3.merge_app_into(app, not_a_record) {
    Json::Object(_) => ()
    _ => abort("a non-object raw record was used as a base")
  }
}

///|
/// The two forms a user writes for "every minute", and the hour between them.
///
/// `rotate_interval` takes 5 or 6 fields. `0 * * * *` is the usual cron and means
/// *hourly* — from 00:00:30 the next fire is 01:00:00, 3570s away — while the 6-field
/// `0 * * * * *` adds a seconds column and means every minute, 30s away. Measured both,
/// because the difference is a factor of sixty in how often logs are rotated and the
/// two expressions differ by one character.
test "five fields and six fields are different clocks" {
  let hourly = match @pm3.parse_cron("0 * * * *") {
    Some(spec) => spec
    None => abort("parse_cron rejected '0 * * * *'")
  }
  // 2024-01-01T00:00:30Z
  let now = 1704067230L
  match @pm3.next_cron_fire(hourly, now, 0) {
    Some(next) => assert_eq(next - now, 3570L)
    None => abort("'0 * * * *' never fires")
  }
  let minutely = match @pm3.parse_cron("0 * * * * *") {
    Some(spec) => spec
    None => abort("parse_cron rejected '0 * * * * *'")
  }
  match @pm3.next_cron_fire(minutely, now, 0) {
    Some(next) => assert_eq(next - now, 30L)
    None => abort("'0 * * * * *' never fires")
  }
}
