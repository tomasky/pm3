///|
/// The tiny line-delimited JSON protocol spoken between the CLI and the
/// daemon over a loopback TCP socket.
///
/// Using TCP (rather than a Unix socket) keeps the transport portable and
/// available in `moonbitlang/async` without extra FFI. The socket is bound to
/// `127.0.0.1` only and the daemon publishes its ephemeral port in
/// `~/.pm3/daemon.port`.

///|
/// Command names understood by the daemon.
pub let cmd_ping : String = "ping"

///|
/// Answered with the daemon's build; a client older than this command gets
/// "unknown command" back, which also means the daemon is not its build.
pub let cmd_version : String = "version"

///|
pub let cmd_list : String = "list"

///|
pub let cmd_start : String = "start"

///|
/// Start every app declared in a config file. `args[0]` is a JSON array of
/// `App` records, already resolved by the client.
pub let cmd_start_apps : String = "start_apps"

///|
pub let cmd_stop : String = "stop"

///|
pub let cmd_restart : String = "restart"

///|
pub let cmd_delete : String = "delete"

///|
pub let cmd_describe : String = "describe"

///|
pub let cmd_flush : String = "flush"

///|
pub let cmd_reload_logs : String = "reloadLogs"

///|
pub let cmd_save : String = "save"

///|
pub let cmd_resurrect : String = "resurrect"

///|
pub let cmd_kill : String = "kill"

///|
pub let cmd_get_logrotate : String = "get_logrotate"

///|
pub let cmd_get_config = "get_config"

///|
pub let cmd_set_logrotate : String = "set_logrotate"

///|
pub let cmd_reset : String = "reset"

///|
/// A request from the CLI. Kept deliberately generic so new commands do not
/// require protocol version bumps.
#derive(Eq, Debug, ToJson, FromJson)
pub(all) struct Request {
  cmd : String
  args : Array[String]
  opts : Map[String, String]
  flags : Map[String, Bool]
  /// The secret from `daemon.token`. Empty on a request built before the
  /// daemon published one, which the daemon refuses like any other bad token.
  mut token : String
}

///|
/// A reply from the daemon. `data` carries an optional JSON payload.
#derive(Debug, ToJson, FromJson)
pub(all) struct Response {
  ok : Bool
  msg : String
  data : Json
}

///|
/// A request with a command name and no arguments.
pub fn Request::new(cmd : String) -> Request {
  { cmd, args: [], opts: Map([]), flags: Map([]), token: "", }
}

///|
/// A request with positional arguments.
pub fn Request::with_args(cmd : String, args : Array[String]) -> Request {
  { cmd, args, opts: Map([]), flags: Map([]), token: "", }
}

///|
/// A successful response with no payload.
pub fn Response::success(msg : String) -> Response {
  { ok: true, msg, data: Json::null(), }
}

///|
/// A successful response carrying a JSON payload.
pub fn Response::success_data(msg : String, data : Json) -> Response {
  { ok: true, msg, data, }
}

///|
/// A failed response.
pub fn Response::failure(msg : String) -> Response {
  { ok: false, msg, data: Json::null(), }
}

///|
/// Fill in the fields a request written by another pm3 build did not have.
///
/// A client and a daemon on one machine can be different builds — `pm3
/// update` restarts the daemon from the new binary, and until then an old one
/// answers. A missing `token` has to decode to the empty string the daemon
/// rejects, not to "this request is malformed", so the version handshake in
/// `pm3 list` still gets far enough to say so.
pub fn with_request_defaults(json : Json) -> Json {
  match json {
    Json::Object(members) =>
      match @json.to_json(Request::new("")) {
        Json::Object(defaults) =>
          for key, value in defaults {
            if !members.contains(key) {
              members.set(key, value)
            }
          }
        _ => ()
      }
    _ => ()
  }
  json
}

///|
/// Lowercase hex, the form the token is written in.
pub fn hex_encode(bytes : Bytes) -> String {
  let digits = "0123456789abcdef"
  let buf = StringBuilder()
  for i in 0..<bytes.length() {
    let b = bytes[i].to_int()
    match digits.get_char((b >> 4) & 0xF) {
      Some(c) => buf.write_char(c)
      None => ()
    }
    match digits.get_char(b & 0xF) {
      Some(c) => buf.write_char(c)
      None => ()
    }
  }
  buf.to_string()
}

///|
/// Compare two secrets without leaking where they differ through timing.
///
/// A per-byte early return would let a local process learn the token one byte
/// at a time from the daemon's response time. The comparison is over every
/// byte of the longer string, so the work does not depend on the match.
pub fn token_matches(expected : String, given : String) -> Bool {
  if expected.length() == 0 || given.length() == 0 {
    return false
  }
  // Length is public — the token is always 64 hex characters — so refusing a
  // different length up front leaks nothing. Reading on would turn the request
  // line's 8 MiB cap into an 8 MiB compare per connection, which is CPU a local
  // process gets to spend for the price of one write.
  if expected.length() != given.length() {
    return false
  }
  let mut diff = 0
  for i in 0..<expected.length() {
    let a = match expected.get_char(i) {
      Some(c) => c.to_int()
      None => 0
    }
    let b = match given.get_char(i) {
      Some(c) => c.to_int()
      None => 0
    }
    // No early return: where the strings differ must not show in the time.
    diff = diff | (a ^ b)
  }
  diff == 0
}

///|
/// Encode a request as a single newline-terminated line.
pub fn encode_request(request : Request) -> String {
  @json.to_json(request).stringify() + "\n"
}

///|
/// Encode a response as a single newline-terminated line.
pub fn encode_response(response : Response) -> String {
  @json.to_json(response).stringify() + "\n"
}

///|
/// Decode one request line.
pub fn decode_request(line : String) -> Request? {
  Some(@json.from_json(with_request_defaults(@json.parse(line)))) catch {
    _ => None
  }
}

///|
/// Decode one response line.
pub fn decode_response(line : String) -> Response? {
  Some(@json.from_json(@json.parse(line))) catch {
    _ => None
  }
}
