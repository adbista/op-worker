%%%-------------------------------------------------------------------
%%% @author Adam Bista
%%% @copyright (C) 2026 ACK CYFRONET AGH
%%% This software is released under the MIT license
%%% cited in 'LICENSE.txt'.
%%% @end
%%%-------------------------------------------------------------------
%%% @doc
%%% Aggregates an exportable RO-Crate JSON-LD document for a shared
%%% file/directory tree. Per-file/per-folder fragments are stored as
%%% JSON xattrs (?JSON_METADATA_KEY) and merged into a single crate.
%%%
%%% Each fragment is expected to be a small standalone RO-Crate that
%%% describes the file/folder it lives on. Its `@graph' typically
%%% contains:
%%%
%%%   * the `ro-crate-metadata.json' descriptor and a `./' root
%%%     Dataset listing the materialized entity — both describe the
%%%     wrapper crate and are DISCARDED here (our aggregated crate
%%%     gets its own descriptor + root Dataset emitted at the end);
%%%
%%%   * the "materialized" entity (typically `@type: File' or
%%%     `Dataset') whose `@id' equals the Onedata objectid of the
%%%     file/folder this fragment describes — this is the entity
%%%     representing the actual content within Onedata;
%%%
%%%   * accompanying entities (provenance sources, CreateActions,
%%%     SoftwareApplications, Organizations, etc.) referenced from
%%%     the materialized entity or from each other.
%%%
%%% Per-fragment rewriting:
%%%
%%%   * the materialized entity's `@id' is rewritten from the bare
%%%     objectid to the OZ-routed URL `<OzData>/<ObjectId>';
%%%   * its `contentUrl' (when it pointed back to the objectid)
%%%     becomes the downloadable URL `<OzData>/<ObjectId>/content';
%%%   * every reference to the old objectid found anywhere in the
%%%     fragment (e.g. `CreateAction.result.@id') is rewritten via
%%%     the same rename map;
%%%   * all other entities are preserved verbatim (their original
%%%     `@id's — usually external URLs — are kept).
%%%
%%% Aggregation rules:
%%%
%%%   * traversal: DFS over the share starting at RootFileGuid;
%%%     each filesystem node is visited once (visited-by-guid set);
%%%   * accumulator: map keyed by node `@id', so the same JSON-LD
%%%     entity referenced from multiple files (e.g. a publisher
%%%     Organization) is included only once (first-seen wins);
%%%   * `hasPart' on each folder's materialized entity is
%%%     auto-populated with the children's materialized `@id's
%%%     (append + dedup — user-declared entries are preserved);
%%%   * a missing per-file fragment falls back to a synthetic node
%%%     built from file attributes;
%%%   * a missing root fragment falls back to the detached RO-Crate
%%%     cached on the corresponding od_handle (synced from Onezone
%%%     via Graph Sync; see od_handle.detached_ro_crate).
%%% @end
%%%-------------------------------------------------------------------
-module(ro_crate_assembler).
-author("Adam Bista").

-include("middleware/middleware.hrl").
-include("modules/datastore/datastore_models.hrl").
-include("modules/fslogic/fslogic_common.hrl").
-include("modules/fslogic/metadata.hrl").
-include("modules/logical_file_manager/lfm.hrl").
-include_lib("ctool/include/logging.hrl").

-export([
    export_ro_crate/2
]).

-define(RO_CRATE_CONTEXT, [
    <<"https://w3id.org/ro/crate/1.2/context">>,
    #{<<"prov">> => <<"http://www.w3.org/ns/prov#">>}
]).
-define(RO_CRATE_CONFORMS_TO, <<"https://w3id.org/ro/crate/1.2">>).
-define(METADATA_DESCRIPTOR_ID, <<"ro-crate-metadata.json">>).

%% Single-shot listing of all children of a directory.
-define(MAX_CHILDREN_LISTING, 16#FFFFFFFF).

%% Internal accumulator carried through the DFS.
%%   nodes        : #{NodeId :: binary() => Node :: map()}
%%   visited_guid : sets:set(file_id:file_guid())
%%   guid_to_id   : #{file_id:file_guid() => binary()}
%%                  caches the canonical (rewritten) primary @id
%%                  per file/folder so revisits return the same id
%%   guid_to_path : #{file_id:file_guid() => binary()}
%%                  caches the export localPath for each file/folder
%%   user_supplied: sets:set(NodeId :: binary())
%%                  ids of nodes whose payload came from the user
%%                  (vs. synthesized fallback) - used to decide
%%                  whether `hasPart' may be auto-populated
%%   session      : session:id()
%%   oz_data_prefix : <OzUrl>/api/v3/onezone/shares/data/
%%   root_guid    : file_id:file_guid() of the share root
-type state() :: #{
    nodes := #{binary() => map()},
    visited_guid := sets:set(file_id:file_guid()),
    guid_to_id := #{file_id:file_guid() => binary()},
    guid_to_path := #{file_id:file_guid() => binary()},
    user_supplied := sets:set(binary()),
    session := session:id(),
    oz_data_prefix := binary(),
    root_guid := file_id:file_guid()
}.


%%%===================================================================
%%% API
%%%===================================================================

-spec export_ro_crate(session:id(), file_id:file_guid()) -> json_utils:json_map().
export_ro_crate(SessionId, RootFileGuid) ->
    {ok, RootAttr} = ?lfm_check(lfm:stat(SessionId, ?FILE_REF(RootFileGuid),
        [guid, name, type, size, mtime, creation_time])),
    HandleId = get_share_handle_id(RootFileGuid),
    OzUrl = oneprovider:get_oz_url(),
    OzDataPrefix = <<OzUrl/binary, "/api/v3/onezone/shares/data/">>,
    State0 = #{
        nodes => #{}, visited_guid => sets:new(),
        guid_to_id => #{},
        guid_to_path => #{},
        user_supplied => sets:new(), session => SessionId,
        oz_data_prefix => OzDataPrefix,
        root_guid => RootFileGuid
    },
    %% Each file/folder gets a canonical, OZ-routed `@id' computed
    %% from its objectid: `<OzData>/<ObjectId>' for Dataset entities
    %% (folders/datasets are not directly downloadable), or
    %% `<OzData>/<ObjectId>/content' for File / DataDownload 
    {RootPrimaryId0, State1} = traverse(RootAttr, <<"">>, State0),

    %% Root-level fallback: if nothing user-supplied was found at the
    %% dataset root, treat the detached RO-Crate cached on the handle
    %% (synchronized from Onezone via Graph Sync) as the root's fragment.
    {RootPrimaryId, FinalState} =
        case sets:is_element(RootPrimaryId0, maps:get(user_supplied, State1)) of
            true ->
                {RootPrimaryId0, State1};
            false ->
                apply_handle_fallback(HandleId, RootAttr, RootPrimaryId0, State1)
        end,

    Nodes = maps:get(nodes, FinalState),

    %% Build final @graph: descriptor + root + remaining nodes
    %% (deduplicated by @id).
    Descriptor = build_metadata_descriptor(RootPrimaryId),
    RootNode = maps:get(RootPrimaryId, Nodes,
        default_root_node(RootPrimaryId, RootAttr)),
    OtherNodes = maps:values(maps:remove(RootPrimaryId, Nodes)),
    Graph = [Descriptor, RootNode | OtherNodes],

    #{
        <<"@context">> => ?RO_CRATE_CONTEXT,
        <<"@graph">>   => Graph
    }.


%%%===================================================================
%%% Internal - traversal
%%%===================================================================

%% @private
-spec get_share_handle_id(file_id:file_guid()) -> od_handle:id() | undefined.
get_share_handle_id(FileGuid) ->
    ShareId = file_id:guid_to_share_id(FileGuid),
    case share_logic:get_handle(?GUEST_SESS_ID, ShareId) of
        {ok, HandleId} -> HandleId;
        {error, _} -> undefined
    end.


%% @private
%% @doc DFS step. Returns the (rewritten) `@id' that represents this
%% file/folder — the parent's `hasPart' auto-fill uses it.
%% ParentPath is the current path relative to the exported crate root.
-spec traverse(#file_attr{}, binary(), state()) -> {binary(), state()}.
traverse(#file_attr{guid = Guid} = Attr, ParentPath,
         #{visited_guid := V, guid_to_id := G2I} = State) ->
    case sets:is_element(Guid, V) of
        true ->
            {maps:get(Guid, G2I), State};
        false ->
            State1 = State#{visited_guid => sets:add_element(Guid, V)},
            LocalPath = build_local_path(Attr, ParentPath, State1),
            State2 = State1#{
                guid_to_path => (maps:get(guid_to_path, State1))#{Guid => LocalPath}
            },
            UserFragment = read_user_fragment(maps:get(session, State2), Guid),
            {PrimaryId, State3} = ingest_fragment(Attr, UserFragment, State2),
            State4 = State3#{
                guid_to_id => (maps:get(guid_to_id, State3))#{Guid => PrimaryId}
            },
            ChildrenParentPath = children_parent_path(Attr, LocalPath, State4),
            State5 = recurse_children(Attr, PrimaryId, ChildrenParentPath, State4),
            {PrimaryId, State5}
    end.


%% @private
%% @doc Builds RO-Crate localPath values relative to the exported crate root.
%% The root node keeps its display name, while descendants omit that prefix.
-spec build_local_path(#file_attr{}, binary(), state()) -> binary().
build_local_path(#file_attr{guid = RootGuid, name = Name}, _ParentPath, #{root_guid := RootGuid}) ->
    Name;
build_local_path(#file_attr{name = Name}, <<>>, _State) ->
    Name;
build_local_path(#file_attr{name = Name}, ParentPath, _State) ->
    <<ParentPath/binary, "/", Name/binary>>.


%% @private
-spec children_parent_path(#file_attr{}, binary(), state()) -> binary().
children_parent_path(#file_attr{guid = RootGuid}, _LocalPath, #{root_guid := RootGuid}) ->
    <<>>;
children_parent_path(_Attr, LocalPath, _State) ->
    LocalPath.


%% @private
-spec recurse_children(#file_attr{}, binary(), binary(), state()) -> state().
recurse_children(#file_attr{type = ?DIRECTORY_TYPE, guid = DirGuid},
                 ParentPrimaryId, ParentPath, #{session := SessionId} = State) ->
    {ok, Children, _Token} = ?lfm_check(lfm:get_children_attrs(
        SessionId, ?FILE_REF(DirGuid),
        #{offset => 0, limit => ?MAX_CHILDREN_LISTING,
          tune_for_large_continuous_listing => false},
        [guid, name, type, size, mtime, creation_time]
    )),
    {ChildIds, StateAfterChildren} = lists:foldl(
        fun(#file_attr{type = T} = ChildAttr, {Acc, SAcc})
              when T =:= ?DIRECTORY_TYPE; T =:= ?REGULAR_FILE_TYPE ->
                {ChildPrimary, SAcc2} = traverse(ChildAttr, ParentPath, SAcc),
                {[ChildPrimary | Acc], SAcc2};
           (_, AccPair) ->
                AccPair
        end, {[], State}, Children),
    maybe_auto_fill_has_part(ParentPrimaryId, lists:reverse(ChildIds),
        StateAfterChildren);
recurse_children(_NonDir, _PrimaryId, _ParentPath, State) ->
    State.


%%%===================================================================
%%% Internal - fragment ingestion
%%%===================================================================

%% @private
%% @doc Reads the JSON xattr fragment. Returns:
%%   * `none' if no fragment / unreadable / empty,
%%   * `{single, Map}',
%%   * `{graph, [Map, ...]}' (for both `@graph' and bare lists).
-spec read_user_fragment(session:id(), file_id:file_guid()) ->
    none | {single, map()} | {graph, [map()]}.
read_user_fragment(SessionId, FileGuid) ->
    try
        Value = mi_file_metadata:get_custom_metadata(
            SessionId, ?FILE_REF(FileGuid), json, [], false
        ),
        normalize_fragment(Value)
    catch
        _:_ -> none
    end.


%% @private
-spec normalize_fragment(term()) -> none | {single, map()} | {graph, [map()]}.
normalize_fragment(#{<<"@graph">> := Graph}) when is_list(Graph) ->
    case [N || N <- Graph, is_map(N)] of
        [] -> none;
        Ns -> {graph, Ns}
    end;
normalize_fragment(List) when is_list(List) ->
    case [N || N <- List, is_map(N)] of
        [] -> none;
        Ns -> {graph, Ns}
    end;
normalize_fragment(Map) when is_map(Map), map_size(Map) > 0 ->
    {single, Map};
normalize_fragment(_) ->
    none.


%% @private
%% @doc Ingests a fragment for a single file/folder.
%%
%% The "materialized entity" is the node whose `@id' equals the
%% file's Onedata objectid (as binary). That entity represents the
%% file/folder itself within the user-supplied crate; its `@id'
%% gets rewritten to the OZ-routed URL `<OzData>/<ObjectId>' and
%% its `contentUrl' (if it pointed back to the objectid) is rewritten
%% to the downloadable URL `<OzData>/<ObjectId>/content'.
%%
%% Every other reference to the old objectid found anywhere in the
%% fragment (e.g. `CreateAction.result.@id') is rewritten via the
%% same rename map.
%%
%% Skipped entities:
%%   * the `ro-crate-metadata.json' descriptor (we emit our own);
%%   * the `./' root Dataset (it describes the wrapper crate, not
%%     the materialized entity — our aggregated dataset becomes the
%%     new root via the descriptor we emit at the end).
%%
%% All remaining entities are merged into the global accumulator,
%% deduplicated by `@id' (first-seen wins — see {@link upsert_node/3}).
-spec ingest_fragment(#file_attr{},
    none | {single, map()} | {graph, [map()]}, state()) ->
    {binary(), state()}.
ingest_fragment(#file_attr{guid = Guid} = Attr, none, State) ->
    %% No user fragment — synthesize a minimal node from filesystem attrs.
    NewId = canonical_id(Attr, State),
    LocalPath = maps:get(Guid, maps:get(guid_to_path, State), Attr#file_attr.name),
    Fallback = build_fallback_node(NewId, Attr, LocalPath),
    {NewId, upsert_node(NewId, Fallback, State)};

ingest_fragment(Attr, {single, Node}, State) ->
    ingest_fragment(Attr, {graph, [Node]}, State);

ingest_fragment(#file_attr{guid = Guid} = Attr, {graph, Nodes}, State) ->
    {ok, ObjectIdBin} = file_id:guid_to_objectid(Guid),
    NewId = canonical_id(Attr, State),
    DownloadUrl = download_url(Attr, State),
    LocalPath = maps:get(Guid, maps:get(guid_to_path, State), Attr#file_attr.name),
    %% Drop wrapper-crate metadata: the descriptor and the `./' Dataset.
    Filtered = [N || N <- Nodes, not is_skipped_node(N)],
    %% Pull out the materialized entity (if present in the fragment).
    {MaterializedOpt, OtherNodes} = take_materialized(Filtered, ObjectIdBin),
    Materialized = case MaterializedOpt of
        undefined ->
            %% Fragment didn't include the materialized entity itself
            %% — synthesize one so the file is still anchored.
            build_fallback_node(NewId, Attr, LocalPath);
        Node ->
            rewrite_materialized(Node, NewId, DownloadUrl, LocalPath, ObjectIdBin)
    end,
    %% Deep-rewrite every remaining entity's references via the rename map.
    Rename = #{ObjectIdBin => NewId},
    RewrittenOthers = [rewrite_references_with_map(N, Rename) || N <- OtherNodes],
    State1 = upsert_user_node(NewId, Materialized, State),
    State2 = lists:foldl(
        fun(N, S) ->
            case maps:get(<<"@id">>, N, undefined) of
                undefined -> S;  %% anonymous node — cannot dedup
                Id -> upsert_node(Id, N, S)
            end
        end, State1, RewrittenOthers),
    {NewId, State2}.


%% @private
%% @doc Skips wrapper-crate metadata: the RO-Crate metadata
%% descriptor and the `./' root Dataset. Everything else is kept.
-spec is_skipped_node(map()) -> boolean().
is_skipped_node(#{<<"@id">> := ?METADATA_DESCRIPTOR_ID}) -> true;
is_skipped_node(#{<<"@id">> := <<"./">>}) -> true;
is_skipped_node(#{<<"conformsTo">> := #{<<"@id">> := ?RO_CRATE_CONFORMS_TO}}) -> true;
is_skipped_node(_) -> false.


%% @private
%% @doc Picks the node whose `@id' equals the file's objectid (the
%% "materialized" entity) and returns it together with the remaining
%% list. When no such node exists, returns `{undefined, Nodes}'.
-spec take_materialized([map()], binary()) ->
    {map() | undefined, [map()]}.
take_materialized(Nodes, ObjectIdBin) ->
    take_materialized(Nodes, ObjectIdBin, []).

take_materialized([], _ObjectIdBin, Acc) ->
    {undefined, lists:reverse(Acc)};
take_materialized([#{<<"@id">> := Id} = N | Rest], Id, Acc) ->
    {N, lists:reverse(Acc, Rest)};
take_materialized([N | Rest], Id, Acc) ->
    take_materialized(Rest, Id, [N | Acc]).


%% @private
%% @doc Rewrites the materialized entity:
%%   * `@id' becomes the OZ-routed URL (NewId);
%%   * `contentUrl' that pointed back to the objectid becomes the
%%     downloadable URL (`NewId/content'); other `contentUrl' values
%%     (e.g. an external URL) are preserved as-is.
%%   * `localPath' is added for re-import disambiguation.
%% Other fields (name, encodingFormat, prov:*, etc.) are carried
%% over verbatim.
-spec rewrite_materialized(map(), binary(), binary(), binary(), binary()) -> map().
rewrite_materialized(Node, NewId, DownloadUrl, LocalPath, OldObjectId) ->
    N1 = Node#{<<"@id">> => NewId},
    N2 = case maps:get(<<"contentUrl">>, N1, undefined) of
        OldObjectId -> N1#{<<"contentUrl">> => DownloadUrl};
        _           -> N1
    end,
    N2#{<<"localPath">> => LocalPath}.


%% @private
%% @doc Canonical OZ-routed `@id' for the file/folder. Both files
%% and folders use the bare `<OzData>/<ObjectId>' form — the
%% `/content' suffix expresses the downloadable representation and
%% lives in `contentUrl' (see {@link download_url/2}).
-spec canonical_id(#file_attr{}, state()) -> binary().
canonical_id(#file_attr{guid = Guid}, #{oz_data_prefix := OzDataPrefix}) ->
    {ok, ObjectId} = file_id:guid_to_objectid(Guid),
    <<OzDataPrefix/binary, ObjectId/binary>>.


%% @private
-spec download_url(#file_attr{}, state()) -> binary().
download_url(#file_attr{guid = Guid}, #{oz_data_prefix := OzDataPrefix}) ->
    {ok, ObjectId} = file_id:guid_to_objectid(Guid),
    <<OzDataPrefix/binary, ObjectId/binary, "/content">>.

%% @private
%% @doc Deep-walk: replace every nested map's `@id' value found in
%% the rename map with the corresponding new id. All other fields
%% and values are preserved verbatim.
-spec rewrite_references_with_map(term(), #{binary() => binary()}) -> term().
rewrite_references_with_map(M, Rename) when is_map(M) ->
    M1 = case maps:get(<<"@id">>, M, undefined) of
             undefined -> M;
             Id ->
                 case maps:get(Id, Rename, undefined) of
                     undefined -> M;
                     NewId -> M#{<<"@id">> => NewId}
                 end
         end,
    maps:map(fun(_K, V) -> rewrite_references_with_map(V, Rename) end, M1);
rewrite_references_with_map(L, Rename) when is_list(L) ->
    [rewrite_references_with_map(E, Rename) || E <- L];
rewrite_references_with_map(Other, _Rename) ->
    Other.


%%%===================================================================
%%% Internal - hasPart auto-fill
%%%===================================================================

%% @private
%% @doc Adds children's primary ids to the parent's `hasPart'. If the
%% parent already declares its own `hasPart' (e.g. from a user
%% fragment), the new ids are appended after the existing ones,
%% deduplicated by `@id' — we never drop user-declared entries.
-spec maybe_auto_fill_has_part(binary(), [binary()], state()) -> state().
maybe_auto_fill_has_part(_ParentId, [], State) ->
    State;
maybe_auto_fill_has_part(ParentId, ChildIds,
                         #{nodes := Nodes} = State) ->
    Parent = maps:get(ParentId, Nodes, #{<<"@id">> => ParentId}),
    Existing = case maps:get(<<"hasPart">>, Parent, undefined) of
                   undefined -> [];
                   L when is_list(L) -> L;
                   Single -> [Single]
               end,
    ExistingIds = [Id || #{<<"@id">> := Id} <- Existing],
    NewRefs = [#{<<"@id">> => Id} || Id <- ChildIds,
                                     not lists:member(Id, ExistingIds)],
    case NewRefs of
        [] -> State;
        _ ->
            Updated = Parent#{<<"hasPart">> => Existing ++ NewRefs},
            State#{nodes => Nodes#{ParentId => Updated}}
    end.


%%%===================================================================
%%% Internal - root-level handle fallback
%%%===================================================================

%% @private
%% @doc If the dataset root has no user-supplied metadata, treat the
%% detached RO-Crate cached on the corresponding od_handle as if it
%% were the root file's fragment (parsed via {@link ingest_fragment/3}).
%%
%% Children's `hasPart' entries computed by the DFS for the synthetic
%% root are preserved and re-attached to the handle-derived materialized
%% root entity (which replaces the synthetic one).
-spec apply_handle_fallback(od_handle:id() | undefined, #file_attr{},
    binary(), state()) -> {binary(), state()}.
apply_handle_fallback(undefined, _RootAttr, RootId, State) ->
    {RootId, State};
apply_handle_fallback(HandleId, RootAttr, RootId, State) ->
    case fetch_detached_ro_crate(HandleId) of
        none ->
            {RootId, State};
        {ok, Map} ->
            case normalize_fragment(Map) of
                none ->
                    {RootId, State};
                Fragment ->
                    Nodes = maps:get(nodes, State),
                    %% Capture hasPart computed by the DFS for the
                    %% synthetic root before discarding it.
                    OldRootHasPart = case maps:find(RootId, Nodes) of
                        {ok, OldRoot} -> maps:get(<<"hasPart">>, OldRoot, undefined);
                        error -> undefined
                    end,
                    %% Drop the synthetic root so the handle-derived
                    %% materialized entity wins on upsert.
                    State1 = State#{nodes => maps:remove(RootId, Nodes)},
                    {NewRootId, State2} = ingest_fragment(RootAttr, Fragment, State1),
                    State3 = inject_has_part_if_absent(NewRootId, OldRootHasPart, State2),
                    {NewRootId, State3}
            end
    end.


%% @private
%% @doc Re-attaches the synthetic root's `hasPart' (children of the
%% share's root folder) onto the new root entity coming from the
%% detached crate. If that entity already declares its own
%% `hasPart', the new ids are appended (deduplicated by `@id').
-spec inject_has_part_if_absent(binary(), undefined | term(), state()) -> state().
inject_has_part_if_absent(_NewRootId, undefined, State) ->
    State;
inject_has_part_if_absent(NewRootId, NewHasPart, #{nodes := Nodes} = State) ->
    Node = maps:get(NewRootId, Nodes, #{<<"@id">> => NewRootId}),
    Existing = case maps:get(<<"hasPart">>, Node, undefined) of
                   undefined -> [];
                   L when is_list(L) -> L;
                   Single -> [Single]
               end,
    ExistingIds = [Id || #{<<"@id">> := Id} <- Existing],
    NewRefs0 = case NewHasPart of
                   L2 when is_list(L2) -> L2;
                   Other -> [Other]
               end,
    NewRefs = [Ref || #{<<"@id">> := Id} = Ref <- NewRefs0,
                      not lists:member(Id, ExistingIds)],
    case NewRefs of
        [] -> State;
        _ ->
            Updated = Node#{<<"hasPart">> => Existing ++ NewRefs},
            State#{nodes => Nodes#{NewRootId => Updated}}
    end.


%% @private
-spec fetch_detached_ro_crate(od_handle:id()) -> none | {ok, map()}.
fetch_detached_ro_crate(HandleId) ->
    try
        case handle_logic:get_public_data(?GUEST_SESS_ID, HandleId) of
            {ok, #document{value = #od_handle{detached_ro_crate = Bin}}}
              when is_binary(Bin), Bin =/= <<>> ->
                case json_utils:decode(Bin) of
                    Map when is_map(Map) -> {ok, Map};
                    _ -> none
                end;
            _ ->
                none
        end
    catch _:_ ->
        none
    end.


%%%===================================================================
%%% Internal - node accumulator helpers
%%%===================================================================

%% @private
%% @doc Inserts a node into the accumulator, keyed by `@id'. When a
%% node with the same `@id' already exists (e.g. an Organization or
%% Person referenced from multiple per-file fragments), the two are
%% merged — fields of the FIRST-seen node win and only previously
%% missing keys from the new payload are added. Identical entities
%% therefore collapse into a single graph vertex with no data loss
%% even if subsequent fragments enrich the entity with extra fields.
-spec upsert_node(binary(), map(), state()) -> state().
upsert_node(Id, Node, #{nodes := Nodes} = State) ->
    Updated = case maps:find(Id, Nodes) of
        {ok, Existing} ->
            %% maps:merge(M1, M2) — keys from M2 win on conflict; we
            %% want existing to win, so put it on the right.
            maps:merge(Node, Existing);
        error -> Node
    end,
    State#{nodes => Nodes#{Id => Updated}}.


%% @private
%% @doc Like upsert_node/3 but also marks the id as "user-supplied".
-spec upsert_user_node(binary(), map(), state()) -> state().
upsert_user_node(Id, Node, #{user_supplied := US} = State) ->
    State1 = upsert_node(Id, Node, State),
    State1#{user_supplied => sets:add_element(Id, US)}.


%%%===================================================================
%%% Internal - fallbacks & helpers
%%%===================================================================

%% @private
-spec build_metadata_descriptor(binary()) -> map().
build_metadata_descriptor(RootId) ->
    #{
        <<"@id">> => ?METADATA_DESCRIPTOR_ID,
        <<"@type">> => <<"CreativeWork">>,
        <<"conformsTo">> => #{<<"@id">> => ?RO_CRATE_CONFORMS_TO},
        <<"about">> => #{<<"@id">> => RootId}
    }.


%% @private
-spec default_root_node(binary(), #file_attr{}) -> map().
default_root_node(RootId, #file_attr{name = Name} = Attr) ->
    Node = build_fallback_node(RootId, Attr, Name),
    Node#{<<"@type">> => <<"Dataset">>}.


%% @private
%% @doc Synthetic node from raw file attributes (used when no
%% user fragment is present for the file/folder).
-spec build_fallback_node(binary(), #file_attr{}, binary()) -> map().
build_fallback_node(NodeId, #file_attr{
    type = Type, name = Name, size = Size,
    mtime = MTime, creation_time = CreationTime
}, LocalPath) ->
    Base = #{
        <<"@id">> => NodeId,
        <<"@type">> => fallback_type(Type),
        <<"name">> => Name,
        <<"localPath">> => LocalPath
    },
    Base1 = maybe_put(<<"contentSize">>, format_size(Size), Base),
    Base2 = maybe_put(<<"dateModified">>, format_timestamp(MTime), Base1),
    Base3 = maybe_put(<<"dateCreated">>, format_timestamp(CreationTime), Base2),
    case Type of
        ?REGULAR_FILE_TYPE ->
            {MimeT, MimeS, _} = cow_mimetypes:all(Name),
            DownloadUrl = <<NodeId/binary, "/content">>,
            Base3#{
                <<"encodingFormat">> => <<MimeT/binary, "/", MimeS/binary>>,
                <<"contentUrl">>     => DownloadUrl
            };
        _ ->
            Base3
    end.


%% @private
-spec fallback_type(onedata_file:type()) -> binary().
fallback_type(?DIRECTORY_TYPE)    -> <<"Dataset">>;
fallback_type(?REGULAR_FILE_TYPE) -> <<"File">>;
fallback_type(_)                  -> <<"CreativeWork">>.


%% @private
-spec maybe_put(binary(), term(), map()) -> map().
maybe_put(_K, undefined, M) -> M;
maybe_put(_K, null, M) -> M;
maybe_put(K, V, M) -> M#{K => V}.


%% @private
-spec format_timestamp(undefined | non_neg_integer()) -> undefined | binary().
format_timestamp(undefined) -> undefined;

format_timestamp(Ts) ->
    list_to_binary(calendar:system_time_to_rfc3339(Ts, [{unit, second}])).


%% @private
-spec format_size(undefined | non_neg_integer()) -> undefined | binary().
format_size(undefined) -> undefined;
format_size(Size) -> integer_to_binary(Size).
