% SPDX-License-Identifier: Apache-2.0
-module(pooka_entry_ffi).
-export([run/1]).

%% An abnormal exit from the CLI, including an untrappable kill, must reach
%% the shell as a failure even when the escript launcher returns normally.
run(Command) ->
    {Pid, Monitor} = spawn_monitor(Command),
    receive
        {'DOWN', Monitor, process, Pid, normal} ->
            nil;
        {'DOWN', Monitor, process, Pid, Reason} ->
            io:format(standard_error, "error: compiler terminated: ~tp~n", [Reason]),
            erlang:halt(1)
    end.
