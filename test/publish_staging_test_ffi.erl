-module(publish_staging_test_ffi).
-export([new/0, put/2, get/1]).

%% A one-cell table lets a test's fake poll answer differently on each read.
new() -> ets:new(staging_answers, [set, public]).

put(Table, Value) ->
    true = ets:insert(Table, {value, Value}),
    nil.

get(Table) ->
    [{value, Value}] = ets:lookup(Table, value),
    Value.
