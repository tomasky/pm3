///|
/// `cron_restart` values: a pattern that cannot fire is refused, so nothing can store a promise
/// nothing keeps. PM2 measured the same way: `pm2 start x --cron-restart 'not a cron'` exits 1
/// without creating a record.
test "cron_value_problem" {
  assert_eq(@pm3.cron_value_problem(""), None)
  assert_eq(@pm3.cron_value_problem("0 3 * * *"), None)
  assert_eq(@pm3.cron_value_problem("*/1 * * * *"), None)
  for bad in ["not a cron", "0 3 * *", "61 * * * *", "* * * * * * *"] {
    match @pm3.cron_value_problem(bad) {
      Some(problem) => {
        assert_true(problem.contains("Cron pattern error"))
        assert_true(problem.contains(bad))
      }
      None => fail("'{bad}' was accepted as a cron pattern")
    }
  }
}
