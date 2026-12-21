%% SPDX-License-Identifier: Apache-2.0

%%% Store checked reports in a closed drawer.
%%%
%%% Read and write versioned cache terms with failure-tolerant filesystem
%%% operations. Cached compiler state is an optimization, not an authority over
%%% fresh source.
%%%
%%% ```text
%%% cache key -> saved report, or a cache miss
%%% ```

-module(pooka_analysis_cache_ffi).
-export([key/2,load/4,enqueue/4,with_writer/3,load_details/1,structure_key/3,load_structure/3,enqueue_structure/4,
         remember/3,recall/2]).
key(Source,Imports) -> crypto:hash(sha256,term_to_binary({analysis_v2,pooka_beam_ffi:build_fingerprint(),Source,Imports},[deterministic])).
path(Directory,Identity) ->
    Name=binary:encode_hex(crypto:hash(sha256,Identity),lowercase),
    filename:join(unicode:characters_to_list(Directory),binary_to_list(Name) ++ ".cache").


%% Verify the cache version, requested key and payload hash before decoding a typed report.
%% Any read/shape failure is an ordinary cache miss.
load(<<>>,_,_,_) -> {error,nil};
load(Directory,Identity,Key,ForBuild) ->
    try
        {ok,Bytes}=file:read_file(path(Directory,Identity)),
        {pooka_analysis_v3,Key,Hash,Atoms,Metadata,Details,ExpressionKey}=binary_to_term(Bytes,[safe]),
        true=crypto:hash(sha256,term_to_binary({Atoms,Metadata,Details,ExpressionKey}))=:=Hash,
        _=[binary_to_atom(Atom,utf8) || Atom <- Atoms],
        Packed=binary_to_term(Metadata,[safe]),
        {module,_,_,_,_}=Packed,
        case {ForBuild,Details} of
            {_,<<>>} -> {ok,{Packed,none}};
            {true,_} -> {ok,{Packed,{some,{Details,ExpressionKey}}}};
            {false,_} ->
                {ok,State}=load_details(Details),
                {ok,{setelement(4,Packed,State),none}}
        end
    catch _:_ -> {error,nil} end.

%% Restore expression state only when a cached module needs lowering.
load_details(Details) ->
    try
        State = binary_to_term(Details,[safe]),
        true = is_tuple(State) andalso tuple_size(State) =:= 12
            andalso element(1,State) =:= state,
        {ok,State}
    catch _:_ -> {error,nil} end.

%% A single writer overlaps report preparation, encoding and writes with inference.
%% Limit the number of pending reports so a large project cannot queue every
%% module's type state. The cache is optional even if the writer exits early.
with_writer(<<>>,_,Run) -> Run(no_writer);
with_writer(Cache,false,Run) -> Run({sync,Cache});
with_writer(Cache,true,Run) ->
    Ref = make_ref(),
    Parent = self(),
    {Pid,Monitor} = spawn_monitor(fun() ->
        Owner = erlang:monitor(process,Parent),
        write_loop(Cache,Parent,Ref,Owner)
    end),
    put(Ref,0),
    try Run({async,Pid,Monitor,Ref})
    after
        Pid ! {Ref,stop},
        receive {'DOWN',Monitor,process,Pid,_} -> ok end,
        erase(Ref),
        flush_writer(Ref)
    end.

enqueue(Writer,Identity,Key,Prepare) ->
    enqueue_write(Writer, fun(Cache) ->
        {Value,Trimmed} = Prepare(),
        save(Cache,Identity,Key,Value,Trimmed)
    end).

enqueue_structure(Writer,Identity,Key,Value) ->
    enqueue_write(Writer, fun(Cache) -> save_structure(Cache,Identity,Key,Value) end).

enqueue_write(no_writer,_) -> nil;
enqueue_write({sync,Cache},Write) -> Write(Cache);
enqueue_write({async,Pid,Monitor,Ref}=Writer,Write) ->
    case get(Ref) of
        stopped -> nil;
        Count when Count < 8 ->
            Pid ! {Ref,save,Write},
            put(Ref,Count+1),
            nil;
        Count ->
            receive
                {Ref,written} ->
                    put(Ref,Count-1),
                    enqueue_write(Writer,Write);
                {'DOWN',Monitor,process,Pid,_}=Down ->
                    self() ! Down,
                    put(Ref,stopped),
                    nil
            end
    end.

write_loop(Cache,Parent,Ref,Owner) ->
    receive
        {Ref,save,Write} ->
            %% Cache failures must never drop an acknowledgement or stop inference.
            _ = try Write(Cache) catch _:_ -> nil end,
            Parent ! {Ref,written},
            write_loop(Cache,Parent,Ref,Owner);
        {Ref,stop} -> ok;
        {'DOWN',Owner,process,Parent,_} -> ok
    end.

flush_writer(Ref) ->
    receive {Ref,written} -> flush_writer(Ref) after 0 -> ok end.

save(<<>>,_,_,_,_) -> nil;
save(Directory,Identity,Key,Value,Trimmed) ->
    try
        Path=path(Directory,Identity),ok=filelib:ensure_dir(Path),
        {Metadata,Details,ExpressionKey}=case Trimmed of
            none -> {term_to_binary(Value,[compressed]),<<>>,<<>>};
            {some,{Light,KeyForExpressions}} ->
                {term_to_binary(Light,[compressed]),term_to_binary(element(4,Value),[compressed]),KeyForExpressions}
        end,
        Atoms=[atom_to_binary(Atom,utf8) || Atom <- sets:to_list(atoms(Value,sets:new([{version,2}])))],
        Bytes=term_to_binary({pooka_analysis_v3,Key,crypto:hash(sha256,term_to_binary({Atoms,Metadata,Details,ExpressionKey})),Atoms,Metadata,Details,ExpressionKey}),
        _=pooka_package_ffi:write_atomic(unicode:characters_to_binary(Path),Bytes),nil
    catch _:_ -> nil end.

%% Parse results are keyed by the exact source and its logical path. Cached
%% syntax contains atoms from the compiler only. If a VM hasn't loaded one
%% of them yet, the safe decoder fails and the caller parses the file normally.
structure_key(Path,Source,Tests) ->
    crypto:hash(sha256,term_to_binary({pooka_structure_v1,pooka_beam_ffi:build_fingerprint(),Path,Source,Tests})).

load_structure(Directory,Identity,Key) ->
    try
        {ok,Bytes} = file:read_file(path(Directory,Identity)),
        {pooka_structure_v1,Key,Digest,Payload} = binary_to_term(Bytes,[safe]),
        true = crypto:hash(sha256,Payload) =:= Digest,
        {{module,_,_,_,_},Diagnostics} = Value = binary_to_term(Payload,[safe]),
        true = is_list(Diagnostics),
        {ok,Value}
    catch _:_ -> {error,nil} end.

save_structure(Directory,Identity,Key,Value) ->
    try
        Path = path(Directory,Identity),
        ok = filelib:ensure_dir(Path),
        Payload = term_to_binary(Value),
        Digest = crypto:hash(sha256,Payload),
        Bytes = term_to_binary({pooka_structure_v1,Key,Digest,Payload}),
        _ = pooka_package_ffi:write_atomic(unicode:characters_to_binary(Path),Bytes),
        nil
    catch _:_ -> nil end.

atoms(Value,Found) when is_atom(Value) -> sets:add_element(Value,Found);
atoms(Value,Found) when is_tuple(Value) -> atoms(tuple_to_list(Value),Found);
atoms([Head|Tail],Found) -> atoms(Tail,atoms(Head,Found));
atoms(Value,Found) when is_map(Value) -> atoms(maps:to_list(Value),Found);
atoms(_,Found) -> Found.

%% The language server checks the same project after every edit. Its analysis
%% worker keeps the last report for each module in its own process dictionary,
%% one entry per module path, and never on disk: editor buffers must not reach
%% the build cache. A key that no longer matches is simply a miss.
remember(Path,Key,Report) ->
    put({pooka_editor_types,Path},{Key,Report}),
    nil.

recall(Path,Key) ->
    case get({pooka_editor_types,Path}) of
        {Key,Report} -> {ok,Report};
        _ -> {error,nil}
    end.
