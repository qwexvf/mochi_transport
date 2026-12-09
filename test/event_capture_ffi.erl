-module(event_capture_ffi).
-export([store/1, take/0]).

%% Subscription callbacks run synchronously in the publishing process, so
%% the process dictionary is enough to hand a result back to the test.
store(Value) ->
    put(mochi_transport_test_event, Value),
    nil.

take() ->
    case erase(mochi_transport_test_event) of
        undefined -> {error, nil};
        Value -> {ok, Value}
    end.
