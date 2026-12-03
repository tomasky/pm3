///|
/// Decoding helpers for the `App` records the CLI and the daemon exchange.
///
/// The daemon answering a request may have been built from a different pm3
/// than the client: it writes the fields its own build knew about, so a
/// record written before a field existed simply lacks it. Failing on that
/// would turn one missing key into "the daemon manages nothing", so missing
/// fields are backfilled from a default record before decoding. Fields this
/// build does not know are ignored by the decoder, which keeps the other
/// direction — a new daemon answering an older client — working too.

///|
/// Fill in the fields a record written by another pm3 build did not have.
pub fn with_app_defaults(json : Json) -> Json {
  match json {
    Json::Object(members) =>
      match @json.to_json(App::new("", "", [])) {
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
/// The fields one app record carries that this build does not know.
///
/// The known set is asked of a default record rather than written down, so it
/// cannot drift from the struct the way a hand-kept list would. An empty answer
/// means this build understands the whole record.
///
/// This exists because of what a save does to the answer: a dump written by a
/// newer pm3, loaded here and saved back, keeps only the fields this build knows.
/// That is the same bookkeeping `with_app_defaults` does in the other direction —
/// a missing field is filled in, an unknown one is dropped — but the drop is
/// silent and permanent, and a user who upgrades, rolls back and runs any command
/// that saves has lost the newer build's settings without being told.
pub fn unknown_app_fields(json : Json) -> Array[String] {
  let unknown : Array[String] = []
  match json {
    Json::Object(members) =>
      match @json.to_json(App::new("", "", [])) {
        Json::Object(known) =>
          for key, _ in members {
            if !known.contains(key) {
              unknown.push(key)
            }
          }
        _ => ()
      }
    _ => ()
  }
  unknown
}

///|
/// The unknown fields across a whole dump, deduplicated and sorted, so one line
/// can name them all instead of one line per app.
pub fn unknown_app_fields_in_list(json : Json) -> Array[String] {
  let names : Array[String] = []
  match json {
    Json::Array(items) =>
      for item in items {
        for name in unknown_app_fields(item) {
          if !names.contains(name) {
            names.push(name)
          }
        }
      }
    _ => ()
  }
  // `names.sort()` would be shortlex — MoonBit's `Compare for String` orders by
  // length first and only then by charcodes (`builtin/string.mbt:329`). For a
  // list a person reads, that puts `aa` before `b` and looks broken rather than
  // ordered. `lexical_compare` is the ordering they expect.
  names.sort_by((a, b) => a.lexical_compare(b))
  names
}

///|
/// This build's view of `app`, written back into the record it was loaded from.
///
/// The raw record is the *base* and only the names this build owns are
/// overwritten, so a field a newer pm3 added survives a load and a save instead of
/// being dropped. The reverse would be to encode `app` alone and lose them — which
/// is what this file did until `unknown_app_fields` named the loss: a downgrade
/// then any command that saves, and the newer build's settings were gone with
/// nothing said.
///
/// Overwriting rather than merging deeply is deliberate: a known field is this
/// build's to define, and half of `env` from here with half from a newer build
/// would be a record neither build wrote.
pub fn merge_app_into(app : App, raw : Json) -> Json {
  match (raw, @json.to_json(app)) {
    (Json::Object(members), Json::Object(fields)) => {
      for key, value in fields {
        members.set(key, value)
      }
      // The same map the caller passed in: `Json::Object` is a view, so there is
      // nothing to copy back and nothing to construct.
      raw
    }
    // A raw item that is not an object (a dump someone hand-edited into an array
    // of strings) is not a base worth keeping.
    _ => @json.to_json(app)
  }
}

///|
/// Decode a JSON list of `App` records as one daemon reported them. `None`
/// means the payload is not a list of apps this build can read, so a caller
/// can report a real error instead of showing an empty process list.
pub fn app_records_from_json(json : Json) -> Array[App]? {
  match json {
    Json::Array(items) => {
      let apps : Array[App] = []
      for item in items {
        let app : App = @json.from_json(with_app_defaults(item)) catch {
          _ => return None
        }
        // A record is not trusted just because it decodes: the name it carries
        // decides where this build would build log paths from, and a record
        // written by another build could name `../..`. One unusable record
        // makes the list unusable, which leaves the file untouched instead of
        // acting on a path that escapes the state directory.
        guard app_name_problem(app.name) is None else { return None }
        apps.push(app)
      }
      Some(apps)
    }
    _ => None
  }
}
