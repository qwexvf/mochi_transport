// mochi_websocket/subscription_executor.gleam
// Executes GraphQL subscription operations
//
// Subscriptions work differently from queries/mutations:
// 1. Client sends subscription operation
// 2. Server resolves the topic from arguments
// 3. Server registers the subscription with PubSub
// 4. When events are published, the selection set is executed
// 5. Results are sent to the subscriber

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mochi/args as args_mod
import mochi/executor.{type ExecutionResult}
import mochi/internal/ast
import mochi/schema
import mochi/types
import mochi_transport/subscription.{
  type PubSub, type SubscriptionId, type Topic,
}

// ============================================================================
// Types
// ============================================================================

/// Result of starting a subscription
pub type SubscriptionResult {
  SubscriptionResult(
    subscription_id: SubscriptionId,
    topic: Topic,
    pubsub: PubSub,
  )
  SubscriptionError(message: String)
}

/// Subscription context for execution
pub type SubscriptionContext {
  SubscriptionContext(
    schema: schema.Schema,
    pubsub: PubSub,
    execution_context: schema.ExecutionContext,
    variable_values: Dict(String, Dynamic),
  )
}

/// Callback type for subscription events
pub type SubscriptionCallback =
  fn(ExecutionResult) -> Nil

// ============================================================================
// Main API
// ============================================================================

/// Subscribe to a GraphQL subscription operation
/// Returns the subscription ID and updated PubSub, or an error
pub fn subscribe(
  context: SubscriptionContext,
  query: String,
  callback: SubscriptionCallback,
) -> SubscriptionResult {
  subscribe_with_operation_name(context, query, None, callback)
}

/// Like `subscribe`, but picks the subscription operation by name when the
/// document holds several (the request's `operationName`).
pub fn subscribe_with_operation_name(
  context: SubscriptionContext,
  query: String,
  operation_name: Option(String),
  callback: SubscriptionCallback,
) -> SubscriptionResult {
  case executor.prepare(context.schema, query) {
    Ok(document) ->
      subscribe_checked(context, document, operation_name, callback)
    Error(result) -> SubscriptionError(errors_message(result.errors))
  }
}

/// Subscribe with a pre-parsed document
pub fn subscribe_document(
  context: SubscriptionContext,
  document: ast.Document,
  callback: SubscriptionCallback,
) -> SubscriptionResult {
  case executor.check_document(context.schema, document) {
    Ok(document) -> subscribe_checked(context, document, None, callback)
    Error(errors) -> SubscriptionError(errors_message(errors))
  }
}

// The document has passed the schema's limits and validation.
fn subscribe_checked(
  context: SubscriptionContext,
  document: ast.Document,
  operation_name: Option(String),
  callback: SubscriptionCallback,
) -> SubscriptionResult {
  case find_subscription_operation(document, operation_name) {
    Some(operation) ->
      execute_subscription(context, document, operation, callback)
    None ->
      SubscriptionError("Document does not contain a subscription operation")
  }
}

/// Unsubscribe from a subscription
pub fn unsubscribe(pubsub: PubSub, subscription_id: SubscriptionId) -> PubSub {
  subscription.unsubscribe(pubsub, subscription_id)
}

/// Publish an event to subscribers
/// This will execute the selection set for each subscriber and call their callbacks
pub fn publish_event(
  context: SubscriptionContext,
  topic: Topic,
  event_data: Dynamic,
) -> Nil {
  subscription.publish(context.pubsub, topic, event_data)
}

// ============================================================================
// Internal Implementation
// ============================================================================

fn find_subscription_operation(
  document: ast.Document,
  operation_name: Option(String),
) -> Option(ast.Operation) {
  document.definitions
  |> list.find_map(fn(def) {
    case def {
      ast.OperationDefinition(
        ast.Operation(operation_type: ast.Subscription, name: name, ..) as op,
      ) ->
        case operation_name {
          None -> Ok(op)
          Some(_) if name == operation_name -> Ok(op)
          Some(_) -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

fn execute_subscription(
  context: SubscriptionContext,
  document: ast.Document,
  operation: ast.Operation,
  callback: SubscriptionCallback,
) -> SubscriptionResult {
  use subscription_type <- require_subscription_type(context.schema)

  let selection_set = get_selection_set(operation)

  use field <- require_single_root_field_result(selection_set)
  use field_def <- require_subscription_field(subscription_type, field.name)

  let args = coerce_arguments(field.arguments, context.variable_values)
  // topic_fn carries the field's guards, so its error must refuse the
  // subscription. Falling back to the field name would subscribe a client
  // that failed authorization.
  use topic <- require_topic(field_def, field.name, args, context)

  let event_callback = fn(event_data: Dynamic) {
    execute_event(
      context,
      document,
      operation,
      subscription_type,
      field_def,
      event_data,
    )
    |> callback
  }

  let result =
    subscription.subscribe(
      context.pubsub,
      topic,
      field.name,
      args,
      event_callback,
    )

  SubscriptionResult(
    subscription_id: result.subscription_id,
    topic: topic,
    pubsub: result.pubsub,
  )
}

fn require_topic(
  field_def: schema.FieldDefinition,
  field_name: String,
  args: Dict(String, Dynamic),
  context: SubscriptionContext,
  next: fn(Topic) -> SubscriptionResult,
) -> SubscriptionResult {
  case field_def.topic_fn {
    None -> next(field_name)
    Some(topic_fn) ->
      case topic_fn(args_mod.from_dict(args), context.execution_context) {
        Ok(topic) -> next(topic)
        Error(message) -> SubscriptionError(message)
      }
  }
}

/// Require the schema defines a subscription type
fn require_subscription_type(
  schema_def: schema.Schema,
  next: fn(schema.ObjectType) -> SubscriptionResult,
) -> SubscriptionResult {
  case schema_def.subscription {
    Some(subscription_type) -> next(subscription_type)
    None -> SubscriptionError("Schema does not define a Subscription type")
  }
}

/// Require exactly one root field in selection set
fn require_single_root_field_result(
  selection_set: ast.SelectionSet,
  next: fn(ast.Field) -> SubscriptionResult,
) -> SubscriptionResult {
  case get_single_root_field(selection_set) {
    Ok(field) -> next(field)
    Error(msg) -> SubscriptionError(msg)
  }
}

/// Require the field exists on the subscription type
fn require_subscription_field(
  subscription_type: schema.ObjectType,
  field_name: String,
  next: fn(schema.FieldDefinition) -> SubscriptionResult,
) -> SubscriptionResult {
  case dict.get(subscription_type.fields, field_name) {
    Ok(field_def) -> next(field_def)
    Error(_) ->
      SubscriptionError(
        "Field '" <> field_name <> "' not found on Subscription type",
      )
  }
}

fn get_selection_set(operation: ast.Operation) -> ast.SelectionSet {
  case operation {
    ast.Operation(selection_set: ss, ..) -> ss
    ast.ShorthandQuery(selection_set: ss) -> ss
  }
}

fn get_single_root_field(
  selection_set: ast.SelectionSet,
) -> Result(ast.Field, String) {
  let fields =
    list.filter_map(selection_set.selections, fn(selection) {
      case selection {
        ast.FieldSelection(field) -> Ok(field)
        _ -> Error(Nil)
      }
    })

  case fields {
    [] -> Error("Subscription must have at least one field")
    [field] -> Ok(field)
    _ -> Error("Subscription must have exactly one root field")
  }
}

fn coerce_arguments(
  ast_args: List(ast.Argument),
  variables: Dict(String, Dynamic),
) -> Dict(String, Dynamic) {
  list.fold(ast_args, dict.new(), fn(acc, arg) {
    dict.insert(acc, arg.name, coerce_value(arg.value, variables))
  })
}

fn coerce_value(value: ast.Value, variables: Dict(String, Dynamic)) -> Dynamic {
  case value {
    ast.IntValue(i) -> types.to_dynamic(i)
    ast.FloatValue(f) -> types.to_dynamic(f)
    ast.StringValue(s) -> types.to_dynamic(s)
    ast.BooleanValue(b) -> types.to_dynamic(b)
    ast.NullValue -> types.to_dynamic(Nil)
    ast.EnumValue(e) -> types.to_dynamic(e)
    ast.VariableValue(name) ->
      dict.get(variables, name) |> result.unwrap(types.to_dynamic(Nil))
    ast.ListValue(values) ->
      types.to_dynamic(list.map(values, coerce_value(_, variables)))
    ast.ObjectValue(fields) ->
      types.to_dynamic(
        list.fold(fields, dict.new(), fn(acc, f) {
          dict.insert(acc, f.name, coerce_value(f.value, variables))
        }),
      )
  }
}

// Each event runs through the core executor with the subscription field
// resolving to the event, so nested resolvers, guards, fragments and the
// client's selection apply exactly as they do for queries.
fn execute_event(
  context: SubscriptionContext,
  document: ast.Document,
  operation: ast.Operation,
  subscription_type: schema.ObjectType,
  field_def: schema.FieldDefinition,
  event_data: Dynamic,
) -> ExecutionResult {
  let root_field =
    schema.FieldDefinition(
      ..field_def,
      resolver: Some(fn(_) { Ok(event_data) }),
      rich_resolver: None,
    )
  let event_type =
    schema.ObjectType(
      ..subscription_type,
      fields: dict.insert(subscription_type.fields, field_def.name, root_field),
    )
  let event_schema =
    schema.Schema(
      ..context.schema,
      subscription: Some(event_type),
      document_cache: None,
    )
  executor.execute_with_operation_name(
    event_schema,
    document,
    None,
    context.execution_context,
    context.variable_values,
    operation_name(operation),
  )
}

fn operation_name(operation: ast.Operation) -> Option(String) {
  case operation {
    ast.Operation(name: name, ..) -> name
    ast.ShorthandQuery(..) -> None
  }
}

fn errors_message(errors: List(executor.ExecutionError)) -> String {
  errors
  |> list.map(fn(error) {
    case error {
      executor.ValidationError(message: m, ..)
      | executor.ResolverError(message: m, ..)
      | executor.TypeError(message: m, ..)
      | executor.NullValueError(message: m, ..) -> m
      executor.RichResolverError(graphql_error: e, ..) -> e.message
    }
  })
  |> string.join("; ")
}
