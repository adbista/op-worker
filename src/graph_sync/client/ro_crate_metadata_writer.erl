%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2025 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Writes RO-Crate 1.2 metadata (ro-crate-metadata.json) into the
%%% root directory of a shared dataset.
%%%
%%% Triggered by Graph Sync push updates for od_handle with IMO.
%%% Pipeline:
%%%   1. Decode base64 IMO binary -> #imo_record{}
%%%   2. Resolve share -> root file GUID
%%%   3. Verify root is a directory
%%%   4. Convert IMO to RO-Crate 1.2 JSON
%%%   5. Write ro-crate-metadata.json
%%% @end
%%%-------------------------------------------------------------------
-module(ro_crate_metadata_writer).
-author("Adam Bista").

-include("modules/datastore/datastore_models.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/fslogic/imo.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").
-include_lib("ctool/include/errors.hrl").
-include_lib("ctool/include/onedata_file.hrl").

-define(RO_CRATE_FILENAME, <<"ro-crate-metadata.json">>).

%% API
-export([handle_imo_update/2]).

%%%===================================================================
%%% API
%%%===================================================================

%%--------------------------------------------------------------------
%% @doc
%% Handles an od_handle update that carries a non-empty IMO.
%% Decodes the IMO, resolves the share's root directory, converts
%% the IMO to RO-Crate 1.2 JSON, and writes it as
%% ro-crate-metadata.json inside that directory.
%% @end
%%--------------------------------------------------------------------
-spec handle_imo_update(od_handle:id(), datastore:doc()) -> ok.
handle_imo_update(_HandleId, #document{value = #od_handle{imo = <<>>}}) ->
    ok;
handle_imo_update(_HandleId, #document{value = #od_handle{imo = undefined}}) ->
    ok;
handle_imo_update(HandleId, #document{value = #od_handle{
    imo = _ImoBin,
    resource_id = undefined
}}) ->
    ?warning("[RO-Crate] Received IMO update for handle ~ts but "
             "resource_id (ShareId) is undefined - skipping.", [HandleId]),
    ok;
handle_imo_update(HandleId, #document{value = #od_handle{
    imo = ImoBin,
    resource_id = ShareId
}}) ->
    ?info("[RO-Crate] IMO update for handle ~ts (share ~ts), "
          "starting RO-Crate generation.", [HandleId, ShareId]),

    %% Step 1: Decode IMO binary
    ImoRecord = decode_imo_binary(HandleId, ImoBin),

    %% Step 2: Resolve share -> root file GUID
    {ok, #document{value = #od_share{root_file = ShareRootGuid}}} =
        share_logic:get(?ROOT_SESS_ID, ShareId),
    RootFileGuid = file_id:share_guid_to_guid(ShareRootGuid),

    %% Step 3: Verify root is a directory (RO-Crate attached mode)
    case lfm:stat(?ROOT_SESS_ID, ?FILE_REF(RootFileGuid)) of
        {ok, #file_attr{type = ?DIRECTORY_TYPE}} ->
            ok;
        {ok, #file_attr{type = OtherType}} ->
            ?warning("[RO-Crate] Share root for handle ~ts is type ~tp, "
                     "not a directory - skipping.", [HandleId, OtherType]),
            throw({error, root_not_directory});
        {error, StatErr} ->
            ?warning("[RO-Crate] Cannot stat share root for handle ~ts: "
                     "~tp - skipping.", [HandleId, StatErr]),
            throw({error, {cannot_stat_root, StatErr}})
    end,

    %% Step 4: Convert IMO -> RO-Crate JSON
    RoCrateJson = imo_to_ro_crate_metadata:convert(ImoRecord),
    RoCrateBin = json_utils:encode(RoCrateJson, [pretty]),

    %% Step 5: Write ro-crate-metadata.json into the root directory
    write_ro_crate_file(HandleId, RootFileGuid, ?RO_CRATE_FILENAME, RoCrateBin),

    ?info("[RO-Crate] Successfully wrote ~ts for handle ~ts.",
          [?RO_CRATE_FILENAME, HandleId]),
    ok.

%%%===================================================================
%%% Internal functions
%%%===================================================================

%%--------------------------------------------------------------------
%% @private
%% @doc
%% Decodes the IMO binary received from oz-worker via Graph Sync.
%% The binary is base64-encoded erlang:term_to_binary output.
%% @end
%%--------------------------------------------------------------------
-spec decode_imo_binary(od_handle:id(), binary()) -> #imo_record{} | no_return().
decode_imo_binary(HandleId, ImoBin) ->
    try
        Decoded = base64:decode(ImoBin),
        erlang:binary_to_term(Decoded)
    catch _:_ ->
        ?error("[RO-Crate] Cannot decode IMO for handle ~ts (size=~B).",
               [HandleId, byte_size(ImoBin)]),
        throw({error, bad_imo_binary})
    end.


%%--------------------------------------------------------------------
%% @private
%% @doc
%% Writes (or overwrites) the ro-crate-metadata.json file inside the
%% given parent directory.  If the file already exists it is deleted
%% first and recreated with fresh content.
%% @end
%%--------------------------------------------------------------------
-spec write_ro_crate_file(od_handle:id(), file_id:file_guid(),
    file_meta:name(), binary()) -> ok.
write_ro_crate_file(HandleId, ParentGuid, FileName, Content) ->
    SessionId = ?ROOT_SESS_ID,

    %% Remove existing file if present
    case lfm:get_child_attr(SessionId, ParentGuid, FileName) of
        {ok, #file_attr{guid = ExistingGuid}} ->
            ok = lfm:unlink(SessionId, ?FILE_REF(ExistingGuid), false);
        {error, ?ENOENT} ->
            ok;
        {error, Reason} ->
            ?warning("[RO-Crate] Could not check existing ~ts for handle ~ts: ~tp",
                     [FileName, HandleId, Reason])
    end,

    %% Create, write, fsync, release
    {ok, {_NewGuid, Handle}} = lfm:create_and_open(
        SessionId, ParentGuid, FileName, ?DEFAULT_FILE_PERMS, rdwr),
    {ok, Handle2, _BytesWritten} = lfm:write(Handle, 0, Content),
    ok = lfm:fsync(Handle2),
    ok = lfm:release(Handle2).
