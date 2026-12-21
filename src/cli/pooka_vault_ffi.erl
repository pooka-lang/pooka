%% SPDX-License-Identifier: Apache-2.0

%% Keep a Hex API key between publishes without ever writing it in the clear.
%%
%% The key is sealed with AES-256-GCM under a key derived from the author's
%% local password by PBKDF2-SHA256. GCM's tag rejects a wrong password and a
%% file altered on disk alike, so neither can yield a different key.
%%
%% ```erlang
%% Sealed = seal(<<"hex-key">>, <<"local password">>, 600000),
%% {ok, <<"hex-key">>} = open(Sealed, <<"local password">>),
%% {error, nil} = open(Sealed, <<"wrong">>).
%% ```
-module(pooka_vault_ffi).
-export([seal/3, open/2, path/0, read/1, write/2, delete/1]).

-define(MAGIC, "POOKAHEXKEY1").
-define(AAD, <<"pooka hex api key v1">>).
%% Bound what a damaged file can make us compute.
-define(MAX_ITERATIONS, 10000000).

seal(Key, Password, Iterations) ->
    Salt = crypto:strong_rand_bytes(16),
    IV = crypto:strong_rand_bytes(12),
    {Cipher, Tag} = crypto:crypto_one_time_aead(aes_256_gcm,
        derive(Password, Salt, Iterations), IV, Key, ?AAD, true),
    <<?MAGIC, Iterations:32, Salt/binary, IV/binary, Tag/binary, Cipher/binary>>.

open(<<?MAGIC, Iterations:32, Salt:16/binary, IV:12/binary, Tag:16/binary, Cipher/binary>>, Password)
        when Iterations > 0, Iterations =< ?MAX_ITERATIONS ->
    try crypto:crypto_one_time_aead(aes_256_gcm,
            derive(Password, Salt, Iterations), IV, Cipher, ?AAD, Tag, false) of
        Plain when is_binary(Plain) -> {ok, Plain};
        _ -> {error, nil}
    catch _:_ -> {error, nil}
    end;
open(_, _) -> {error, nil}.

derive(Password, Salt, Iterations) ->
    crypto:pbkdf2_hmac(sha256, Password, Salt, Iterations, 32).

%% The user's own config folder, outside every project.
path() ->
    unicode:characters_to_binary(filename:join(filename:basedir(user_config, "pooka"), "hex-key")).

read(Path) ->
    case file:read_file(Path) of
        {ok, Bytes} -> {ok, Bytes};
        {error, _} -> {error, nil}
    end.

%% Create the file empty and private before the sealed key goes in, then move
%% it into place, so no reader ever sees a partial or world-readable file.
write(Path, Bytes) ->
    Temporary = <<Path/binary, ".tmp">>,
    try
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Temporary, <<>>),
        _ = file:change_mode(Temporary, 8#600),
        ok = file:write_file(Temporary, Bytes),
        ok = file:rename(Temporary, Path),
        {ok, nil}
    catch _:_ ->
        _ = file:delete(Temporary),
        {error, <<"Could not save the key in ", Path/binary, ".">>}
    end.

delete(Path) ->
    case file:delete(Path) of
        ok -> {ok, true};
        {error, enoent} -> {ok, false};
        {error, _} -> {error, <<"Could not remove ", Path/binary, ".">>}
    end.
