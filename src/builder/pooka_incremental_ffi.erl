%% SPDX-License-Identifier: Apache-2.0

%%% Remember exactly which ingredients changed.
%%%
%%% Hash source trees and toolchain inputs for incremental builds. Manifest files
%%% such as pooka.toml belong to the key alongside the language sources.
%%%
%%% ```text
%%% changed pooka.toml -> invalidate affected build key
%%% ```

-module(pooka_incremental_ffi).
-export([snapshot/2, snapshot_with_sources/2, read_report/3, write_report/4, snapshot_outputs/1, foreign/3, native/6, digest/1, load_codegen/2, save_codegen/3, enclosing_archive/1, fingerprinted_environment/2]).
-include_lib("kernel/include/file.hrl").

%% Hash the package inputs used to decide whether its prior build can be reused.
snapshot(Graph,Mode) ->
    case snapshot(Graph,Mode,false) of
        {ok,{Key,_}} -> {ok,Key};
        Error -> Error
    end.

snapshot_with_sources(Graph,Mode) -> snapshot(Graph,Mode,true).

snapshot({graph,Root,Packages},Mode,KeepSources) ->
    try
        Projects = maps:from_list([{element(3,P),P} || P <- Packages]),
        Applications = maps:from_list([{application_name(P),chars(element(2,P))} || P <- Packages]),
        Toolchain = toolchain(),
        Inputs = maps:map(fun(_,P) ->
            IsRoot = element(3,P) =:= element(3,Root),
            inputs(P,IsRoot andalso Mode =:= <<"dev">>,Applications,
                   chars(element(2,Root)),Toolchain,KeepSources)
        end,Projects),
        InputSets = maps:map(fun(_, {Files,_}) -> Files end,Inputs),
        Own = maps:map(fun(Name,P) -> digest({P,Mode,Toolchain,project_environment(P),maps:get(Name,InputSets)}) end,Projects),
        
        
        KeyMap = lists:foldl(fun(P,Acc) ->
            Name = element(3,P),
            Deps = element(5,P) ++ case P =:= Root andalso Mode =:= <<"dev">> of true -> element(6,P); false -> [] end,
            Children = lists:sort([{element(2,D),maps:get(element(2,D),Acc)} || D <- Deps,maps:is_key(element(2,D),Projects)]),
            maps:put(Name,digest({maps:get(Name,Own),Children}),Acc)
        end,#{},Packages),
        Keys = lists:sort(maps:to_list(KeyMap)),
        Foreign = [{Name,digest({P,Mode,Toolchain,project_environment(P),
            [F || F={Path,_,_} <- maps:get(Name,InputSets), foreign_input(P,Path)],
            [{element(2,D),proplists:get_value(element(2,D),Keys)} || D <- element(5,P),maps:is_key(element(2,D),Projects)]})}
            || {Name,P} <- lists:sort(maps:to_list(Projects))],
        Sources = maps:from_list(lists:append([Data || {_,Data} <- maps:values(Inputs)])),
        {ok,{{snapshot,digest({incremental_v1,Root,Mode,Keys}),Keys,Foreign},Sources}}
    catch _:_ -> {error,nil} end.

foreign_input(P,Path) ->
    Root = chars(element(2,P)),
    File = chars(Path),
    filename:extension(File) =/= ".pooka" andalso
    (not lists:prefix(filename:join(Root,"test") ++ "/",File) orelse
     lists:prefix(filename:join([Root,"test","ffi"]) ++ "/",File)) andalso
    not lists:prefix(filename:join(Root,"native") ++ "/",File).

%% Collect relevant package configuration and source inputs, including pooka.toml.
%% Generated output is not a source substitute.
inputs(P,Tests,Applications,Workspace,Toolchain,KeepSources) ->
    Root = chars(element(2,P)),
    %% Evaluate dynamic configuration before reading source trees: a script may
    %% generate sources or choose include paths. Its returned value is an input.
    {ExtraDirs,Defines,ResolvedConfig} = case element(8,P) of
        {beam,_,_} -> include_options(Root);
        pooka -> {[],[],[]}
    end,
    Directories = ["src","lib","config","ffi","include","priv"] ++ case Tests of true -> ["test"]; false -> [] end,
    Config = ["pooka.toml","gleam.toml","rebar.config","rebar.config.script","mix.exs","mix.lock","manifest.toml"],
    Scanned = lists:append([tree(filename:join(Root,D), KeepSources andalso
                               (D =:= "src" orelse D =:= "test")) || D <- Directories]),
    {Files0,SourceBytes} = case KeepSources of
        false -> {Scanned,[]};
        true ->
            lists:mapfoldl(fun
                ({source, Entry = {Path,_,_}, Bytes}, Found) -> {Entry,[{Path,Bytes}|Found]};
                (Entry, Found) -> {Entry,Found}
            end, [], Scanned)
    end,
    Files = Files0 ++
            native_tree(filename:join(Root,"native")) ++
            lists:append([tree(filename:join(Root,C)) || C <- Config]),
    
    
    IncludeDirs = [filename:join(Root,"include"),filename:join(Root,"src")] ++ ExtraDirs,
    Sources = [chars(Path) || {Path,_,_} <- Files, filename:extension(chars(Path)) =:= ".erl"],
    Includes = cached_includes(Sources,IncludeDirs,Defines,Applications,Files,
                               Root,Workspace,Toolchain),
    {lists:usort(Files ++ Includes ++ [{unicode:characters_to_binary(filename:join(Root, "$resolved_rebar_config")), configuration, digest(ResolvedConfig)}]), SourceBytes}.

cached_includes([],_,_,_,_,_,_,_) -> [];
cached_includes(Sources,Dirs,Defines,Apps,Files,Root,Workspace,Toolchain) ->
    Discover = fun() ->
        {ok,ByFile} = pooka_beam_ffi:compile_jobs([
            fun() -> {ok,erlang_includes(Source,Dirs,Defines,Apps)} end
            || Source <- Sources]),
        lists:usort(lists:append(ByFile))
    end,
    %% A Rebar script may change external state when evaluated. Always run
    %% the original discovery path for dynamically configured packages.
    case filelib:is_regular(filename:join(Root,"rebar.config.script")) of
        true -> Discover();
        false ->
            Known = maps:from_list([{chars(Path),Entry} || {Path,_,_}=Entry <- Files]),
            Name = binary_to_list(binary:encode_hex(digest(Root),lowercase)),
            Cache = filename:join([Workspace,"build","header-dependencies",Name]),
            Key = digest({header_plan_v1,Toolchain,Files,Dirs,Defines,Apps,code:get_path()}),
            case reuse_header_plan(Cache,Key,Known) of
                {ok,Entries} -> Entries;
                miss ->
                    create_header_plan(Cache,Key,Known,Sources,Dirs,Apps,Discover)
            end
    end.

create_header_plan(Cache,Key,Known,Sources,Dirs,Apps,Discover) ->
    %% Read the candidate inputs before and after epp so a concurrent edit
    %% cannot turn an old discovery result into a reusable plan.
    Plan = try
        Probes = lists:foldl(fun(Source,Seen) ->
            include_probes(Source,Dirs,Apps,Seen)
        end,#{},Sources),
        Paths = lists:sort(maps:keys(Probes)),
        {Paths,header_stamp(Paths,#{})}
    catch _:_ -> miss end,
    Entries = Discover(),
    _ = try
        {Tracked,Expected} = Plan,
        true = Expected =:= header_stamp(Tracked,#{}),
        true = lists:all(fun({Path,_,_}=Entry) ->
            lists:member(Entry,tree(chars(Path)))
        end,Entries),
        PathsWithAliases = lists:usort(Tracked ++ [chars(P) || {P,_,_} <- Entries]),
        write_cache(Cache,Key,{PathsWithAliases,header_stamp(PathsWithAliases,Known),Entries})
    catch _:_ -> miss end,
    Entries.

reuse_header_plan(Cache,Key,Known) ->
    try
        {ok,{Paths,Expected,Entries}} = read_cache(Cache,Key),
        true = Expected =:= header_stamp(Paths,Known),
        {ok,Entries}
    catch _:_ -> miss end.

header_stamp(Paths,Known) ->
    digest(lists:map(fun(Path) ->
        case maps:find(Path,Known) of
            {ok,Entry} -> [Entry];
            error -> tree(Path)
        end
    end,Paths)).

%% Mirror epp's relative lookup, but walk all conditional branches and keep
%% both the ordinary paths and the library candidates. The original epp
%% result remains authoritative. Unrecognised directives disable reuse.
%% https://www.erlang.org/doc/apps/stdlib/epp.html#open/3
include_probes(Path,Dirs,Apps,Seen) ->
    case maps:is_key(Path,Seen) of
        true -> Seen;
        false ->
            Tracked = maps:put(Path,true,Seen),
            case file:read_link_info(Path) of
                {error,enoent} -> Tracked;
                {error,enotdir} -> Tracked;
                {ok,#file_info{type=regular}} ->
                    {ok,Bytes} = file:read_file(Path),
                    {ok,Tokens,_} = erl_scan:string(unicode:characters_to_list(Bytes)),
                    lists:foldl(fun({Kind,File},Acc) ->
                        true = filename:pathtype(File) =:= relative,
                        false = lists:member($$,File),
                        false = lists:member("..",filename:split(File)),
                        Candidates = [filename:absname(File,Dir) || Dir <- [filename:dirname(Path)|Dirs]],
                        lists:foldl(fun(Candidate,Inner) ->
                            include_probes(Candidate,Dirs,Apps,Inner)
                        end,Acc,Candidates ++ lib_probes(Kind,File,Apps))
                    end,Tracked,include_directives(Tokens));
                _ -> erlang:error(unsupported_header_path)
            end
    end.

lib_probes(include,_,_) -> [];
lib_probes(include_lib,File,Apps) ->
    [App|Rest] = filename:split(File),
    Graph = case maps:find(App,Apps) of {ok,Root} -> [Root]; error -> [] end,
    Runtime = case code:lib_dir(list_to_atom(App)) of
        {error,bad_name} -> [];
        Directory -> [Directory]
    end,
    [filename:join([Directory|Rest]) || Directory <- Graph ++ Runtime].

include_options(Root) ->
    case pooka_package_ffi:rebar_config(unicode:characters_to_binary(Root)) of
        {ok,Config} ->
            Options = proplists:get_value(erl_opts,Config,[]),
            {[filename:absname(Path,Root) || {i,Path} <- Options],
             lists:append([case O of {d,N} -> [N]; {d,N,V} -> [{N,V}]; _ -> [] end || O <- Options]), Config};
        _ -> erlang:error(invalid_rebar_config)
    end.

%% A dependency header may not have a compiled application directory yet.
%% Resolve that case from the source graph instead of forgetting the snapshot.
%% Ordinary preprocessing remains authoritative when it can see every header.
%%
%% ```erlang
%% -include_lib("shared_headers/include/constants.hrl").
%% ```
erlang_includes(Path,Dirs,Defines,Applications) ->
    {ok,Forms} = epp:parse_file(Path,Dirs,Defines),
    Errors = [Reason || {error,Reason} <- Forms],
    case Errors of
        [] -> lists:append([tree(File) || {attribute,_,file,{File,_}} <- Forms]);
        _ ->
            Missing = [File || {_,epp,{include,lib,File}} <- Errors],
            true = Missing =/= [],
            true = lists:all(fun(File) -> tracked_library(File,Applications) end,Missing),
            true = lists:all(fun recoverable_include_error/1,Errors),
            %% Missing definitions can hide conditional includes from epp. Walk
            %% every literal include, including inactive branches, rather than
            %% trusting the partial file attributes. Dynamic include names stay
            %% uncacheable; compilation still decides whether the code is valid.
            Paths = literal_includes(Path,Dirs,Applications,sets:new()),
            lists:append([tree(File) || File <- sets:to_list(Paths)])
    end.

application_name(P) ->
    case element(8,P) of
        {beam,App,_} -> chars(App);
        pooka -> chars(element(3,P))
    end.

tracked_library(File,Applications) ->
    case filename:split(File) of
        [App|_] -> maps:is_key(App,Applications);
        _ -> false
    end.

recoverable_include_error({_,epp,{include,lib,_}}) -> true;
recoverable_include_error({_,epp,{undefined,_,_}}) -> true;
recoverable_include_error(_) -> false.

%% A complete lexical walk sees headers inside conditionals even when an
%% unavailable dependency macro prevents epp from entering that branch. Unknown
%% paths disable caching rather than making an incomplete promise.
%%
%% ```erlang
%% -ifdef(FROM_DEPENDENCY).
%% -include("../extra/local.hrl").
%% -endif.
%% ```
literal_includes(Path0,Dirs,Applications,Seen) ->
    Path = normalise(Path0),
    case sets:is_element(Path,Seen) of
        true -> Seen;
        false ->
            {ok,Bytes} = file:read_file(Path),
            {ok,Tokens,_} = erl_scan:string(unicode:characters_to_list(Bytes)),
            Includes = include_directives(Tokens),
            lists:foldl(fun({Kind,File},Acc) ->
                Header = include_path(Kind,File,Path,Dirs,Applications),
                literal_includes(Header,Dirs,Applications,Acc)
            end,sets:add_element(Path,Seen),Includes)
    end.

include_directives([{'-',_},{atom,_,Kind},{'(',_},{string,_,File},{')',_},{dot,_}|Rest])
  when Kind =:= include; Kind =:= include_lib ->
    [{Kind,File}|include_directives(Rest)];
include_directives([{'-',_},{atom,_,Kind}|_])
  when Kind =:= include; Kind =:= include_lib ->
    erlang:error(dynamic_include);
include_directives([_|Rest]) -> include_directives(Rest);
include_directives([]) -> [].

include_path(Kind,File,Source,Dirs,Applications) ->
    case Kind of
        include -> find_header(File,[filename:dirname(Source)|Dirs]);
        include_lib ->
            %% epp tries ordinary include directories before application lookup.
            %% Keep that order when a different dependency triggered recovery.
            case find_header_optional(File,[filename:dirname(Source)|Dirs]) of
                {ok,Path} -> Path;
                missing -> library_header(File,Applications)
            end
    end.

library_header(File,Applications) ->
    [App|Tail] = filename:split(File),
    case maps:find(App,Applications) of
        {ok,Root} -> find_header(filename:join(Tail),[Root]);
        error ->
            %% Runtime library headers are outside the graph, but their
            %% actual contents still become explicit snapshot inputs.
            case code:lib_dir(list_to_atom(App)) of
                {error,_} -> erlang:error(unknown_include_library);
                Root -> find_header(filename:join(Tail),[Root])
            end
    end.

find_header(File,Directories) ->
    case find_header_optional(File,Directories) of
        {ok,Path} -> Path;
        missing -> erlang:error(missing_include)
    end.

find_header_optional(File,[Directory|Rest]) ->
    Path = normalise(filename:absname(File,Directory)),
    case filelib:is_regular(Path) of
        true -> {ok,Path};
        false -> find_header_optional(File,Rest)
    end;
find_header_optional(_,[]) -> missing.



native_tree(Path) ->
    case file:read_link_info(Path) of
        {error,enoent} -> [];
        {ok,#file_info{type=directory}} ->
            {ok,Names} = file:list_dir(Path),
            [{unicode:characters_to_binary(Path),directory,<<>>} |
             lists:append([native_tree(filename:join(Path,N)) || N <- lists:sort(Names),
                           not native_output(N)])];
        {ok,#file_info{type=regular,mode=Mode}} ->
            {ok,Bytes} = file:read_file(Path),
            [{unicode:characters_to_binary(Path),Mode band 8#777,digest(Bytes)}];
        _ -> erlang:error(uncacheable_path)
    end.
native_output([$.|_]) -> true;
native_output(Name) -> lists:member(Name,["target","zig-out","build","_build"]).



tree(Path) -> tree(Path,false).

tree(Path,KeepSources) ->
    case file:read_link_info(Path) of
        {error,enoent} -> [{unicode:characters_to_binary(Path),missing,<<>>}];
        {ok,#file_info{type=directory}} ->
            {ok,Names} = file:list_dir(Path),
            [{unicode:characters_to_binary(Path),directory,<<>>} |
             lists:append([tree(filename:join(Path,N),KeepSources) || N <- lists:sort(Names)])];
        {ok,#file_info{type=regular,mode=Mode}} ->
            {ok,Bytes} = file:read_file(Path),
            Entry = {unicode:characters_to_binary(Path),Mode band 8#777,digest(Bytes)},
            case KeepSources andalso filename:extension(Path) =:= ".pooka" of
                true -> [{source,Entry,Bytes}];
                false -> [Entry]
            end;
        _ -> erlang:error(uncacheable_path)
    end.

toolchain() ->
    
    
    
    Beams = compiler_beams(),
    
    
    Env = fingerprinted_environment(os:getenv(), false),
    Tools = [{P,executable(P)} || P <- ["gleam","erl","erlc","elixirc","mix","lfec"]],
    digest({erlang:system_info(otp_release),erlang:system_info(version),
            compile:module_info(md5),Beams,Env,Tools}).

%% Ordinary compiler stages have a defined environment contract. Shell/editor
%% metadata and credentials do not change emitted code. Opaque user commands
%% and rebar scripts may read anything, so keep their conservative full key.
project_environment(P) ->
    Root = chars(element(2, P)),
    Opaque = element(9, P) =/= [] orelse
        filelib:is_regular(filename:join(Root, "rebar.config.script")) orelse
        filelib:is_regular(filename:join(Root,"mix.exs")),
    case Opaque of
        true -> fingerprinted_environment(os:getenv(), true);
        false -> []
    end.

%% This pure policy is also used by tests with invented environment values;
%% no test needs to collect the author's real environment or credentials.
fingerprinted_environment(Entries, Opaque) ->
    lists:sort([unicode:characters_to_binary(E) || E <- Entries,
        relevant_environment(chars(E), Opaque)]).

relevant_environment(Entry, true) -> not volatile_environment(Entry);
relevant_environment(Entry, false) ->
    Name = string:uppercase(lists:takewhile(fun(C) -> C =/= $= end, Entry)),
    lists:member(Name, ["PATH", "PATHEXT", "SYSTEMROOT", "WINDIR", "COMSPEC",
        "HOME", "USERPROFILE", "XDG_CONFIG_HOME", "TMPDIR", "TMP", "TEMP",
        "ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS", "ERL_ROOTDIR",
        "ROOTDIR", "BINDIR", "EMU", "PROGNAME", "ERL_COMPILER_OPTIONS",
        "ELIXIR_ERL_OPTIONS", "ELIXIR_ERL_COMPILER_OPTIONS", "ELIXIR_COMPILER_OPTIONS",
        "MIX_ENV", "MIX_TARGET", "LFE_COMPILER_OPTIONS", "LFE_PATH",
        "GLEAM_ERLANG_PATH", "GLEAM_TARGET", "SOURCE_DATE_EPOCH"]).

volatile_environment(E) ->
    lists:any(fun(Prefix) -> lists:prefix(Prefix,E) end,["_=","SHLVL=","PWD=","OLDPWD="]).

%% Identify the running compiler. A source build loads its modules from
%% build/<target>/erlang/*/ebin, so each BEAM file is hashed. An installed
%% compiler is one escript archive: code:which/1 then names a path inside the
%% archive, and the nearest ancestor that is a regular file is the escript
%% itself, which is hashed instead. Without this, a rebuilt compiler with an
%% unchanged version number would reuse stale package runtimes and generated
%% code.
compiler_beams() ->
    Directory = normalise(filename:dirname(code:which(?MODULE))),
    case enclosing_archive(Directory) of
        {ok,Archive} -> [{escript,unicode:characters_to_binary(Archive),digest(read_required(Archive))}];
        none ->
            Parent = filename:dirname(filename:dirname(Directory)),
            Files = lists:sort(filelib:wildcard(filename:join([Parent,"*","ebin","*.beam"]))),
            [{unicode:characters_to_binary(F),digest(read_required(F))} || F <- Files]
    end.

enclosing_archive(Path) when is_binary(Path) ->
    case enclosing_archive(chars(Path)) of
        {ok,Archive} -> {ok,unicode:characters_to_binary(Archive)};
        none -> {error,nil}
    end;
enclosing_archive(Path) ->
    case filelib:is_regular(Path) of
        true -> {ok,Path};
        false ->
            case filename:dirname(Path) of
                Path -> none;
                Parent -> enclosing_archive(Parent)
            end
    end.


normalise(Path) ->
    normalise_segments(filename:split(filename:absname(Path)), []).
normalise_segments([], Kept) -> filename:join(lists:reverse(Kept));
normalise_segments(["." | Rest], Kept) -> normalise_segments(Rest, Kept);
normalise_segments([".." | Rest], [Root]) -> normalise_segments(Rest, [Root]);
normalise_segments([".." | Rest], [_ | Kept]) -> normalise_segments(Rest, Kept);
normalise_segments([Segment | Rest], Kept) -> normalise_segments(Rest, [Segment | Kept]).

executable(Program) ->
    case os:find_executable(Program) of
        false -> missing;
        Path -> {Path,digest(read_required(Path))}
    end.

%% Read the previous reusable build report while checking its expected cache
%% representation.
read_report(Path,Key,Packages) ->
    try
        {ok,{StoredOutput,Report}} = read_cache(chars(Path),Key),
        true = StoredOutput =:= output(Packages),
        true = is_tuple(Report) andalso tuple_size(Report) =:= 12 andalso element(1,Report) =:= report,
        {ok,Report}
    catch _:_ -> {error,nil} end.

snapshot_outputs(Packages) ->
    try {ok,output(Packages)}
    catch _:_ -> {error,nil} end.

%% Persist the reusable report at the cache boundary after successful work.
write_report(Path,Key,Outputs,Report) ->
    try write_cache(chars(Path),Key,{Outputs,Report})
    catch _:_ -> {error,nil} end.

output(Packages) ->
    Trees = lists:append([[{regular, filename:join(chars(P),D)} || D <- ["ebin","include","priv","native"]] ++
         [{artefacts,filename:join(chars(P),"_pooka_artefacts")}] || P <- Packages]),
    {ok,Entries} = pooka_beam_ffi:compile_jobs([fun() ->
        case Kind of
            regular -> {ok,tree(Path)};
            artefacts -> {ok,artifact_tree(Path)}
        end
    end || {Kind,Path} <- Trees]),
    lists:append(Entries) ++
    module_inputs(lists:flatmap(fun foreign_output_beams/1,Packages)) ++
    case Packages of
        [P|_] ->
            Target = filename:dirname(chars(P)),
            tree(filename:join(Target,"fingerprint")) ++
            tree(filename:join(filename:dirname(filename:dirname(Target)),"erlang"));
        [] -> []
    end.

%% Generated modules have only the source file locations already covered by
%% the project snapshot. Native modules may refer to other files.
foreign_output_beams(Package) ->
    Root = chars(Package),
    Manifest = filename:join([Root,"_pooka_artefacts","modules"]),
    Generated = case file:read_file(Manifest) of
        {ok,Names} -> sets:from_list(binary:split(Names,<<"\n">>,[global]),[{version,2}]);
        _ -> sets:new([{version,2}])
    end,
    [{<<>>,read_required(File)} ||
        File <- filelib:wildcard(filename:join([Root,"ebin","*.beam"])),
        not sets:is_element(unicode:characters_to_binary(filename:basename(File,".beam")),Generated)].

%% Describe generated artifacts used by output validation without treating their timestamps
%% as source truth.
artifact_tree(Directory) ->
    case file:list_dir(Directory) of
        %% Report caches describe outputs; they are not outputs themselves.
        {ok,Names} -> lists:append([tree(filename:join(Directory,N)) || N <- lists:sort(Names),N =/= "build.cache",N =/= "entry.cache",filename:extension(N) =/= ".codegen"]);
        {error,enoent} -> tree(Directory);
        _ -> erlang:error(unreadable_artifacts)
    end.




foreign(Path,Key,Run) ->
    case load_package(Path,Key) of
        {ok,{Modules,Inputs}} ->
            case valid_modules(Modules) andalso Inputs =:= module_inputs(Modules) of
                true -> {ok,{Modules,false}};
                false -> build_foreign(Path,Key,Run)
            end;
        _ -> build_foreign(Path,Key,Run)
    end.
build_foreign(Path,Key,Run) ->
    case Run() of
        {ok,Modules} ->
            _ = save_package(Path,Key,{Modules,module_inputs(Modules)}),
            {ok,{Modules,true}};
        Error -> Error
    end.

native(Path,Key,Library,Application,Retain,Run) ->
    Destination = filename:join(chars(Library),chars(Application)),
    Retained = retained_native_path(Path,Retain),
    case load_package(Path,Key) of
        {ok,Value} -> restore_native(Value,Path,Retained,Key,Destination,Run);
        {error,nil} ->
            case file:read_link_info(chars(Path)) of
                {error,enoent} -> restore_retained(Path,Retained,Key,Destination,Run);
                _ -> build_native(Path,Retained,Key,Destination,Run)
            end
    end.

restore_retained(Path,Retained,Key,Destination,Run) ->
    case load_package(Retained,Key) of
        {ok,Value} ->
            case restore_native(Value,Path,Retained,Key,Destination,Run) of
                {ok,{_,false}} = Hit ->
                    _ = copy_native_cache(Retained,Path),
                    Hit;
                Result -> Result
            end;
        {error,nil} -> build_native(Path,Retained,Key,Destination,Run)
    end.

%% An absolute workspace identity keeps source locations, parse transforms,
%% and other path-sensitive native inputs scoped to the original checkout.
%% Retain one record per workspace/application target, replacing old keys.
retained_native_path(Path,true) ->
    try
        Cache = filename:basedir(user_cache,"pooka"),
        Name = binary_to_list(binary:encode_hex(digest(Path),lowercase)),
        unicode:characters_to_binary(filename:join([Cache,"native-v1",Name]))
    catch _:_ -> <<>> end;
retained_native_path(_,false) -> <<>>.

restore_native(Value,Path,Retained,Key,Destination,Run) ->
    Library = filename:dirname(Destination),
    case Value of
        {native_inputs_v2,Modules,Resource,Files,Inputs,OriginalLibrary} ->
            try
                true = valid_modules(Modules),true = is_binary(Resource),
                true = is_list(OriginalLibrary),
                %% Own headers live in this archive; dependency headers have
                %% already been staged in graph order. Restore before checking
                %% either set through the new library directory.
                restore(Destination,Files),
                true = Inputs =:= native_inputs(Modules,OriginalLibrary,Library),
                {ok,{{Modules,Resource},false}}
            catch _:_ -> build_native(Path,Retained,Key,Destination,Run) end;
        _ -> build_native(Path,Retained,Key,Destination,Run)
    end.
build_native(Path,Retained,Key,Destination,Run) ->
    case Run() of
        {ok,{Modules,Resource}} ->
            Library = filename:dirname(Destination),
            _ = try
                Value = {native_inputs_v2,Modules,Resource,archive(Destination,""),
                         native_inputs(Modules,Library,Library),Library},
                case save_package(Path,Key,Value) of
                    {ok,nil} when Retained =/= <<>> ->
                        %% Keep the identical archive without compressing it again.
                        copy_native_cache(Path,Retained);
                    Other -> Other
                end
            catch _:_ -> {error,nil} end,
            {ok,{{Modules,Resource},true}};
        Error -> Error
    end.

copy_native_cache(Source,Destination) ->
    try
        {ok,Bytes} = file:read_file(chars(Source)),
        ok = filelib:ensure_dir(chars(Destination)),
        pooka_package_ffi:write_atomic(Destination,Bytes)
    catch _:_ -> {error,nil} end.

%% Check cached module artifacts before accepting a package reuse decision.
valid_modules(Modules) when is_list(Modules) ->
    lists:all(fun({Name,Bytes}) when is_binary(Name),is_binary(Bytes) -> pooka_beam_ffi:valid_module(Bytes,Name); (_) -> false end,Modules);
valid_modules(_) -> false.




%% Debug information remembers the first staging directory, which disappears
%% after the build. Give those paths a library-relative identity and resolve them
%% against today's staging directory when validating the cache. Source files and
%% external resources outside the library retain their ordinary absolute paths.
%%
%% ```text
%% old-stage/headers/include/value.hrl -> {staged,["headers","include","value.hrl"]}
%% validate using new-stage/headers/include/value.hrl
%% ```
native_inputs(Modules,OriginalLibrary,Library) ->
    Original = filename:split(normalise(OriginalLibrary)),
    Current = filename:split(normalise(Library)),
    Paths = lists:usort(lists:append([beam_inputs(Bytes) || {_,Bytes} <- Modules])),
    Entries = lists:append([tree(relocate_input(Path,Original,Current)) || Path <- Paths]),
    lists:usort([{native_input_identity(chars(Path),Current),Mode,Hash} || {Path,Mode,Hash} <- Entries]).

relocate_input(Path,Original,Current) ->
    Parts = filename:split(normalise(Path)),
    case lists:prefix(Original,Parts) of
        true -> filename:join(Current ++ lists:nthtail(length(Original),Parts));
        false -> Path
    end.

native_input_identity(Path,Library) ->
    Parts = filename:split(normalise(Path)),
    case lists:prefix(Library,Parts) of
        true -> {staged,lists:nthtail(length(Library),Parts)};
        false -> unicode:characters_to_binary(Path)
    end.

module_inputs(Modules) ->
    Paths = lists:usort(lists:append([beam_inputs(Bytes) || {_,Bytes} <- Modules])),
    lists:append([tree(Path) || Path <- Paths]).
beam_inputs(Bytes) ->
    Attributes = case beam_lib:chunks(Bytes,[attributes]) of
        {ok,{_,[{attributes,Attrs}]}} -> external_resources(proplists:get_all_values(external_resource,Attrs));
        _ -> []
    end,
    Includes = case beam_lib:chunks(Bytes,[abstract_code]) of
        {ok,{_,[{abstract_code,{raw_abstract_v1,Forms}}]}} ->
            [F || {attribute,_,file,{F,_}} <- Forms];
        _ -> []
    end,
    [case P of B when is_binary(B) -> chars(B); L -> L end || P <- Attributes ++ Includes].

%% Attribute values may be one character-list path or a list of paths. Keep
%% each filename whole; flattening a character list would hash single integers.
external_resources([]) -> [];
external_resources([First|_]=Path) when is_integer(First) -> [Path];
external_resources([Head|Tail]) -> external_resources(Head) ++ external_resources(Tail);
external_resources(Path) when is_binary(Path) -> [chars(Path)];
external_resources(_) -> erlang:error(invalid_external_resource).

archive(Root,Relative) ->
    Path = filename:join(Root,Relative),
    case file:read_link_info(Path) of
        {ok,#file_info{type=directory}} ->
            {ok,Names} = file:list_dir(Path),
            [{Relative,directory,<<>>} | lists:append([archive(Root,case Relative of "" -> N; _ -> filename:join(Relative,N) end) || N <- lists:sort(Names)])];
        {ok,#file_info{type=regular,mode=Mode}} -> [{Relative,Mode band 8#777,read_required(Path)}];
        _ -> erlang:error(unsafe_native_artifact)
    end.
restore(Root,Files) ->
    
    true = is_list(Files),
    true = lists:all(fun({Name,Mode,Bytes}) ->
        is_list(Name) andalso filename:pathtype(Name) =:= relative andalso
        not lists:member("..",filename:split(Name)) andalso
        (Mode =:= directory orelse is_integer(Mode)) andalso is_binary(Bytes)
    end,Files),
    case file:read_link_info(Root) of {ok,_} -> ok = file:del_dir_r(Root); {error,enoent} -> ok end,
    lists:foreach(fun({Name,directory,_}) -> ok = filelib:ensure_dir(filename:join([Root,Name,"placeholder"]));
                     ({Name,Mode,Bytes}) ->
                         Path = filename:join(Root,Name),ok = filelib:ensure_dir(Path),
                         ok = file:write_file(Path,Bytes),ok = file:change_mode(Path,Mode)
                  end,Files).

load_package(<<>>,_) -> {error,nil};
load_package(_,<<>>) -> {error,nil};
load_package(Path,Key) -> read_cache(chars(Path),Key).
save_package(_,<<>>,_) -> {error,nil};
save_package(Path,Key,Value) -> write_cache(chars(Path),Key,Value).





load_codegen(Path, Key) -> read_cache(chars(Path), Key).
save_codegen(Path, Key, Metadata) ->
    _ = write_cache(chars(Path), Key, Metadata),
    nil.

read_cache(Path,Key) ->
    try
        {ok,Bytes} = file:read_file(Path),
        {pooka_incremental_v2,Key,Hash,Atoms,Payload} = binary_to_term(Bytes,[safe]),
        true = digest({Atoms,Payload}) =:= Hash,
        _ = [binary_to_atom(Atom,utf8) || Atom <- Atoms],
        {ok,binary_to_term(Payload,[safe])}
    catch _:_ -> {error,nil} end.
write_cache(Path,Key,Value) ->
    try
        ok = filelib:ensure_dir(Path),
        Payload = term_to_binary(Value,[compressed]),
        Atoms = [atom_to_binary(Atom,utf8) || Atom <- sets:to_list(atoms(Value,sets:new([{version,2}])))],
        Bytes = term_to_binary({pooka_incremental_v2,Key,digest({Atoms,Payload}),Atoms,Payload}),
        pooka_package_ffi:write_atomic(unicode:characters_to_binary(Path),Bytes)
    catch _:_ -> {error,nil} end.
atoms(Value,Found) when is_atom(Value) -> sets:add_element(Value,Found);
atoms(Value,Found) when is_tuple(Value) -> atoms(tuple_to_list(Value),Found);
atoms([Head|Tail],Found) -> atoms(Tail,atoms(Head,Found));
atoms(Value,Found) when is_map(Value) -> atoms(maps:to_list(Value),Found);
atoms(_,Found) -> Found.

read_required(Path) -> {ok,Bytes} = file:read_file(Path),Bytes.
digest(Value) when is_binary(Value) -> crypto:hash(sha256,Value);
digest(Value) -> crypto:hash(sha256,term_to_binary(Value,[deterministic])).
chars(B) -> unicode:characters_to_list(B).
