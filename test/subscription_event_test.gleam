import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleeunit/should
import mochi/executor.{type ExecutionResult}
import mochi/query
import mochi/schema
import mochi/types
import mochi_transport/subscription
import mochi_transport/subscription_executor.{
  SubscriptionError, SubscriptionResult,
}

@external(erlang, "event_capture_ffi", "store")
fn store(result: ExecutionResult) -> Nil

@external(erlang, "event_capture_ffi", "take")
fn take() -> Result(ExecutionResult, Nil)

type Msg {
  Msg(id: String, body: String)
}

fn decode_msg(value: Dynamic) -> Result(Msg, String) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use body <- decode.field("body", decode.string)
    decode.success(Msg(id, body))
  }
  decode.run(value, decoder) |> result_to_string
}

fn result_to_string(r: Result(a, b)) -> Result(a, String) {
  case r {
    Ok(v) -> Ok(v)
    Error(_) -> Error("bad message")
  }
}

fn test_schema() -> schema.Schema {
  let secret =
    query.field("secret", schema.string_type(), fn(_) { Ok(Nil) }, fn(_, _) {
      Ok("top-secret")
    })
    |> query.with_guard(fn(_) { Error("Unauthorized") })
  let msg_type =
    types.object("Msg")
    |> types.id("id", fn(m: Msg) { m.id })
    |> types.string("body", fn(m: Msg) { m.body })
    |> types.build(decode_msg)
    |> schema.field(query.to_field_def(secret))
  let on_msg =
    query.subscription(
      name: "onMsg",
      returns: schema.named_type("Msg"),
      topic: "msgs",
    )
  query.new()
  |> query.add_query(
    query.query(name: "dummy", returns: schema.string_type(), resolve: fn(_) {
      Ok("dummy")
    }),
  )
  |> query.add_subscription(on_msg)
  |> query.add_type(msg_type)
  |> query.build
}

fn context() {
  subscription_executor.SubscriptionContext(
    schema: test_schema(),
    pubsub: subscription.new_pubsub(),
    execution_context: schema.execution_context(types.to_dynamic(dict.new())),
    variable_values: dict.new(),
  )
}

fn event() -> Dynamic {
  types.to_dynamic(
    dict.from_list([
      #("id", "1"),
      #("body", "hello"),
      #("internal_hash", "do-not-leak"),
    ]),
  )
}

fn deliver(query_text: String) -> ExecutionResult {
  let assert SubscriptionResult(pubsub: pubsub, ..) =
    subscription_executor.subscribe(context(), query_text, store)
  subscription.publish(pubsub, "msgs", event())
  let assert Ok(result) = take()
  result
}

fn payload(result: ExecutionResult) -> dict.Dict(String, Dynamic) {
  let assert Some(data) = result.data
  let assert Ok(msg) =
    decode.run(
      data,
      decode.at(["onMsg"], decode.dict(decode.string, decode.dynamic)),
    )
  msg
}

pub fn event_contains_only_selected_fields_test() {
  let result = deliver("subscription { onMsg { body } }")
  result.errors |> should.equal([])
  dict.keys(payload(result)) |> should.equal(["body"])
}

pub fn event_honours_fragments_test() {
  let result =
    deliver("subscription { onMsg { ...F } } fragment F on Msg { id body }")
  result.errors |> should.equal([])
  list.sort(dict.keys(payload(result)), string.compare)
  |> should.equal(["body", "id"])
}

pub fn guarded_field_in_event_is_not_resolved_test() {
  let result = deliver("subscription { onMsg { id secret } }")
  list.is_empty(result.errors) |> should.be_false
  let assert Some(data) = result.data
  decode.run(data, decode.at(["onMsg", "secret"], decode.string))
  |> should.not_equal(Ok("top-secret"))
}

pub fn invalid_subscription_is_rejected_test() {
  let assert SubscriptionError(_) =
    subscription_executor.subscribe(
      context(),
      "subscription { onMsg { nope } }",
      store,
    )
  let assert SubscriptionError(_) =
    subscription_executor.subscribe(
      context(),
      "subscription { onMsg { ...A } } fragment A on Msg { id ...A }",
      store,
    )
  Nil
}

pub fn operation_name_selects_the_subscription_test() {
  let query_text =
    "subscription A { onMsg { id } } subscription B { onMsg { body } }"
  let assert SubscriptionResult(pubsub: pubsub, ..) =
    subscription_executor.subscribe_with_operation_name(
      context(),
      query_text,
      Some("B"),
      store,
    )
  subscription.publish(pubsub, "msgs", event())
  let assert Ok(result) = take()
  dict.keys(payload(result)) |> should.equal(["body"])
}
